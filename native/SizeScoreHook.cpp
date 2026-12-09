#include <windows.h>
#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include <functional>

// UE4SS v4 declares hook types as RC::Unreal::UObject / RC::Unreal::FFrame.
// We only need forward declarations: the callback receives references/pointers
// and never touches their members, so no engine headers are required. Using the
// exact std::function signature of UE4SS v4 avoids undefined behaviour.
namespace RC { namespace Unreal {
    class UObject;
    struct FFrame;
}}

#ifndef SIZESCORE_SOURCE_SHA256
#define SIZESCORE_SOURCE_SHA256 "unknown"
#endif

extern "C" {

struct FScriptArray {
    void* Data;
    int32_t Num;
    int32_t Max;
};

struct FOutParmRec {
    void* Property;
    uint8_t* PropAddr;
    FOutParmRec* Next;
};

enum RoundMode {
    ROUND_CARRY = 0,
    ROUND_NEAREST = 1,
    ROUND_FLOOR = 2,
    ROUND_CEIL = 3
};

struct PlayerEntry {
    uint64_t ps_addr;
    double mult;
    double size_val;
    double carry;
    int64_t base_total;
    int64_t scaled_total;
    int32_t hits;
    char label[40];
};

struct RecentEvent {
    uint64_t ps_addr;
    int32_t base_pts;
    int32_t scaled_pts;
    double mult;
    double carry_after;
};

struct RuntimeConfig {
    uint64_t hunter_fn;
    uint64_t ps_prop;
    uint64_t pts_prop;
    int32_t ps_offset;
    int32_t pts_offset;
    int round_mode;
    int32_t min_points;
    uint64_t config_gen;
    bool enabled;
};

// ---------------------------------------------------------------------------
// UE 5.6 FFrame slot offsets (verified live). Named constants instead of magic
// indices; values are validated at runtime (q[OFF_NODE] == target UFunction
// and q[OFF_OBJECT] == Context) and any mismatch fails closed before mutation.
// ---------------------------------------------------------------------------
static_assert(sizeof(void*) == 8, "SizeScoreHook requires a 64-bit build");
static const int FFRAME_OFF_NODE     = 2;    // +0x10 : UFunction* Node
static const int FFRAME_OFF_OBJECT   = 3;    // +0x18 : UObject* Object
static const int FFRAME_OFF_CODE     = 4;    // +0x20 : uint8* Code
static const int FFRAME_OFF_LOCALS   = 5;    // +0x28 : uint8* Locals
static const int FFRAME_OFF_OUTPARMS = 16;   // +0x80 : FOutParmRec* OutParms
static const int FFRAME_MIN_BYTES    = 0x88; // 17 slots are read

// Explicit supported maximum for a single base point event (protects against
// int32 overflow / UB and catches ABI layout drift that interprets pointers
// or garbage as huge point integers).
static const int32_t MAX_BASE_POINTS = 1000000;
static const int MAX_OUTPARM_NODES   = 32;

// Exact MSVC-mangled UE4SS v4 export for void RegisterProcessLocalScriptFunctionPreCallback(
//     std::function<void(RC::Unreal::UObject*, RC::Unreal::FFrame&, void*)>).
static const char* const kExactPrePlsExport =
    "?RegisterProcessLocalScriptFunctionPreCallback@Hook@Unreal@RC@@YAXV?$function@$$A6AXPEAVUObject@Unreal@RC@@AEAUFFrame@23@PEAX@Z@std@@@Z";
static const char* const kPrePlsPrefix = "RegisterProcessLocalScriptFunctionPreCallback@";
static const char* const kIsInGameThreadExport = "?IsInGameThread@Unreal@RC@@YA_NXZ";
static const char* const kFNameCtorExport = "??0FName@Unreal@RC@@QEAA@PEB_WW4EFindName@12@PEAX@Z";
static const char* const kFindPropertyExport = "?FindProperty@UStruct@Unreal@RC@@QEAAPEAVFProperty@23@VFName@23@@Z";
static const char* const kGetOffsetInternalExport = "?GetOffset_Internal@FProperty@Unreal@RC@@QEBAAEBHXZ";

// Explicit allowlist of verified UE4SS file versions.
static const char* const kSupportedUe4ssVersions[] = {
    "4.0.0.0",
};

// Embedded source SHA-256 stamp (checked by installer and test suite without
// executing the DLL). Exported getter prevents dead-stripping by the linker.
static const char kSourceStampMarker[] = "SIZESCORE_SOURCE_SHA256=" SIZESCORE_SOURCE_SHA256;

__declspec(dllexport) const char* __cdecl SizeScoreGetSourceSha256() {
    return kSourceStampMarker + 24;
}

typedef void (*FnRegPLS)(std::function<void(RC::Unreal::UObject*, RC::Unreal::FFrame&, void*)>);
typedef bool (*FnIsInGameThread)();
typedef void* (*FnFNameCtor)(uint64_t* out_fname, const wchar_t* name, int find_type, void* unused);
typedef void* (*FnFindProperty)(void* ustruct_ptr, uint64_t fname_val);
typedef const int32_t& (*FnGetOffsetInternal)(const void* fprop_ptr);

// Out-parameter resolution mode for diagnostics:
// 0 = unset, 1 = matched by FProperty*, 2 = verified FProperty::Offset_Internal locals
static volatile LONG g_outparam_mode = 0;

static SRWLOCK g_lock = SRWLOCK_INIT;
static wchar_t g_mod_root[MAX_PATH] = {0};

static RuntimeConfig g_config = {
    0ULL, 0ULL, 0ULL, -1, -1, ROUND_CARRY, 0, 0ULL, false
};

static volatile LONG g_registered = 0;
static volatile LONG g_abi_ok = 0;
static volatile LONG g_abi_errors = 0;
static bool g_restart_required = false;
static char g_abi_status[64] = "not_initialized";
static char g_last_cmd_status[64] = "not_initialized";
static char g_ue4ss_version[64] = "unknown";
static uint64_t g_instance_id = 0;

static FnIsInGameThread g_is_in_game_thread = nullptr;

static uint64_t g_round_token = 0;
static uint64_t g_mult_gen = 0;
static uint64_t g_sync_gen = 0;
static uint64_t g_stats_seq = 0;

static PlayerEntry g_entries[128];
static int g_entry_count = 0;

static int64_t g_total_events = 0;
static int64_t g_total_base = 0;
static int64_t g_total_scaled = 0;
static RecentEvent g_recent[16];
static int g_recent_head = 0;
static int g_recent_count = 0;

static bool is_canonical_ptr(const void* p) {
    uint64_t a = (uint64_t)p;
    return a >= 0x10000ULL && a <= 0x00007FFFFFFFFFFFULL;
}

// VirtualQuery is strictly a memory readability/writability check for validating
// foreign frame/array pointers on the UE GameThread; it is NOT a cross-thread
// synchronization primitive.
static bool is_valid_mem(const void* ptr, size_t bytes, bool need_write) {
    if (!is_canonical_ptr(ptr) || bytes == 0) return false;
    uint64_t start = (uint64_t)ptr;
    uint64_t end = start + bytes;
    if (end < start || end > 0x00007FFFFFFFFFFFULL) return false;

    uint64_t cur = start;
    while (cur < end) {
        MEMORY_BASIC_INFORMATION mbi;
        if (VirtualQuery((LPCVOID)cur, &mbi, sizeof(mbi)) == 0) return false;
        if (mbi.State != MEM_COMMIT) return false;
        DWORD prot = mbi.Protect;
        if ((prot & (PAGE_NOACCESS | PAGE_GUARD)) != 0) return false;
        DWORD base_prot = prot & 0xFF;
        if (need_write) {
            if (base_prot != PAGE_READWRITE && base_prot != PAGE_WRITECOPY &&
                base_prot != PAGE_EXECUTE_READWRITE && base_prot != PAGE_EXECUTE_WRITECOPY) {
                return false;
            }
        } else {
            if (base_prot != PAGE_READONLY && base_prot != PAGE_READWRITE && base_prot != PAGE_WRITECOPY &&
                base_prot != PAGE_EXECUTE_READ && base_prot != PAGE_EXECUTE_READWRITE && base_prot != PAGE_EXECUTE_WRITECOPY) {
                return false;
            }
        }
        uint64_t region_end = (uint64_t)mbi.BaseAddress + (uint64_t)mbi.RegionSize;
        if (region_end <= cur) return false;
        cur = region_end;
    }
    return true;
}

static void init_instance_id_locked() {
    if (g_instance_id == 0) {
        LARGE_INTEGER qpc;
        qpc.QuadPart = 0;
        QueryPerformanceCounter(&qpc);
        uint64_t pid = (uint64_t)GetCurrentProcessId();
        g_instance_id = (pid << 32) ^ ((uint64_t)qpc.QuadPart & 0xFFFFFFFFULL);
        if (g_instance_id == 0) g_instance_id = 1;
    }
}

static void set_abi_status(const char* status, LONG ok_flag, bool restart_req) {
    AcquireSRWLockExclusive(&g_lock);
    strncpy_s(g_abi_status, sizeof(g_abi_status), status ? status : "unknown", _TRUNCATE);
    if (restart_req) {
        g_restart_required = true;
        g_config.enabled = false;
    }
    ReleaseSRWLockExclusive(&g_lock);
    InterlockedExchange(&g_abi_ok, ok_flag);
}

static void set_last_cmd_status(const char* status) {
    AcquireSRWLockExclusive(&g_lock);
    strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), status ? status : "unknown", _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);
}

static void make_runtime_path(wchar_t* out, size_t cap, const wchar_t* filename) {
    swprintf_s(out, cap, L"%ls\\runtime\\%ls", g_mod_root, filename);
}

static void ensure_runtime_dir() {
    if (g_mod_root[0] == L'\0') return;
    wchar_t rt[MAX_PATH] = {0};
    make_runtime_path(rt, MAX_PATH, L"");
    size_t n = wcslen(rt);
    if (n > 0 && rt[n - 1] == L'\\') rt[n - 1] = L'\0';
    if (rt[0] != L'\0') CreateDirectoryW(rt, nullptr);
}

static void trim_crlf(char* s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r' || s[n - 1] == ' ' || s[n - 1] == '\t')) {
        s[--n] = '\0';
    }
}

static uint32_t fnv1a_32_line(uint32_t h, const char* line) {
    const unsigned char* p = (const unsigned char*)line;
    while (*p) {
        h ^= (uint32_t)(*p++);
        h *= 16777619u;
    }
    h ^= (uint32_t)'\n';
    h *= 16777619u;
    return h;
}

static bool parse_hex_u64_strict(const char* s, uint64_t* out) {
    if (!s || !out) return false;
    while (*s == ' ' || *s == '\t') s++;
    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s += 2;
    if (*s == '\0') return false;
    for (const char* c = s; *c; c++) {
        if (!((*c >= '0' && *c <= '9') || (*c >= 'a' && *c <= 'f') || (*c >= 'A' && *c <= 'F'))) {
            return false;
        }
    }
    errno = 0;
    char* end = nullptr;
    uint64_t v = _strtoui64(s, &end, 16);
    if (errno == ERANGE || !end || *end != '\0') return false;
    *out = v;
    return true;
}

static bool parse_u64_dec_strict(const char* s, uint64_t* out) {
    if (!s || !out) return false;
    while (*s == ' ' || *s == '\t') s++;
    if (*s == '\0') return false;
    for (const char* c = s; *c; c++) {
        if (*c < '0' || *c > '9') return false;
    }
    errno = 0;
    char* end = nullptr;
    uint64_t v = _strtoui64(s, &end, 10);
    if (errno == ERANGE || !end || *end != '\0') return false;
    *out = v;
    return true;
}

static bool parse_i32_dec_strict(const char* s, int32_t* out) {
    if (!s || !out) return false;
    while (*s == ' ' || *s == '\t') s++;
    if (*s == '\0') return false;
    const char* p = s;
    if (*p == '-' || *p == '+') p++;
    if (*p == '\0') return false;
    for (const char* c = p; *c; c++) {
        if (*c < '0' || *c > '9') return false;
    }
    errno = 0;
    char* end = nullptr;
    long long v = _strtoi64(s, &end, 10);
    if (errno == ERANGE || !end || *end != '\0' || v < INT32_MIN || v > INT32_MAX) return false;
    *out = (int32_t)v;
    return true;
}

static bool parse_double_strict(const char* s, double* out) {
    if (!s || !out) return false;
    while (*s == ' ' || *s == '\t') s++;
    if (*s == '\0') return false;
    errno = 0;
    char* end = nullptr;
    double v = strtod(s, &end);
    if (errno == ERANGE || !end || *end != '\0' || !isfinite(v)) return false;
    *out = v;
    return true;
}

static double clamp_mult(double m) {
    if (!isfinite(m) || !(m > 0.0)) return 1.0;
    if (m < 0.01) return 0.01;
    if (m > 100.0) return 100.0;
    return m;
}

static bool apply_scale_safe(
    int32_t base_pts,
    double mult,
    int round_mode,
    int32_t min_points,
    double* io_carry,
    int32_t* out_scaled
) {
    if (!out_scaled) return false;
    if (base_pts <= 0) {
        *out_scaled = 0;
        return true;
    }
    if (base_pts > MAX_BASE_POINTS || !isfinite(mult) || mult <= 0.0) {
        return false;
    }

    double c = (io_carry && isfinite(*io_carry)) ? *io_carry : 0.0;
    if (c < 0.0) c = 0.0;
    if (c > 0.999999) c = 0.999999;

    double scaled_d = 0.0;
    double new_carry = c;

    switch (round_mode) {
    case ROUND_NEAREST: {
        double raw = (double)base_pts * mult;
        scaled_d = floor(raw + 0.5 + 1e-9);
        new_carry = 0.0;
        break;
    }
    case ROUND_FLOOR: {
        double raw = (double)base_pts * mult;
        scaled_d = floor(raw + 1e-9);
        new_carry = 0.0;
        break;
    }
    case ROUND_CEIL: {
        double raw = (double)base_pts * mult;
        scaled_d = ceil(raw - 1e-9);
        new_carry = 0.0;
        break;
    }
    case ROUND_CARRY:
    default: {
        double raw = (double)base_pts * mult + c;
        scaled_d = floor(raw + 1e-9);
        new_carry = raw - scaled_d;
        if (new_carry < 1e-9) new_carry = 0.0;
        if (new_carry > 0.999999) new_carry = 0.999999;
        break;
    }
    }

    if (!isfinite(scaled_d) || scaled_d < (double)INT32_MIN || scaled_d > (double)INT32_MAX) {
        return false;
    }
    int32_t scaled = (int32_t)scaled_d;
    if (scaled < 0) scaled = 0;
    if (min_points > 0 && scaled < min_points) {
        scaled = min_points;
        new_carry = 0.0;
    }
    if (io_carry) *io_carry = new_carry;
    *out_scaled = scaled;
    return true;
}

static void record_recent(uint64_t ps_addr, int32_t base_pts, int32_t scaled_pts, double mult, double carry_after) {
    RecentEvent& ev = g_recent[g_recent_head];
    ev.ps_addr = ps_addr;
    ev.base_pts = base_pts;
    ev.scaled_pts = scaled_pts;
    ev.mult = mult;
    ev.carry_after = carry_after;
    g_recent_head = (g_recent_head + 1) % 16;
    if (g_recent_count < 16) g_recent_count++;
}

static PlayerEntry* find_entry(uint64_t ps_addr) {
    for (int i = 0; i < g_entry_count; i++) {
        if (g_entries[i].ps_addr == ps_addr) {
            return &g_entries[i];
        }
    }
    return nullptr;
}

enum FrameExtractStatus {
    FRAME_STATUS_SKIP = 0,
    FRAME_STATUS_OK = 1,
    FRAME_STATUS_OK_EMPTY = 2,
    FRAME_STATUS_ERR_FRAME_MEM = -1,
    FRAME_STATUS_ERR_OBJECT_MISMATCH = -2,
    FRAME_STATUS_ERR_OUTPARMS_MEM = -3,
    FRAME_STATUS_ERR_ARRAY_BOUNDS = -4,
    FRAME_STATUS_ERR_ARRAY_DATA = -5,
    FRAME_STATUS_ERR_BAD_PS_PTR = -6,
    FRAME_STATUS_ERR_SEH_FAULT = -7,
    FRAME_STATUS_ERR_BAD_POINTS = -8,
    FRAME_STATUS_ERR_MISSING_PROP_ID = -9,
    FRAME_STATUS_ERR_NOT_GAME_THREAD = -10
};

static int extract_and_validate_frame_seh(
    void* ctx,
    uint64_t* q,
    const RuntimeConfig& cfg,
    FScriptArray** out_ps_arr,
    FScriptArray** out_pts_arr,
    const char** out_err_msg
) {
    __try {
        if (!is_valid_mem(q, FFRAME_MIN_BYTES, false)) {
            *out_err_msg = "fframe_unreadable";
            return FRAME_STATUS_ERR_FRAME_MEM;
        }
        if (q[FFRAME_OFF_NODE] != cfg.hunter_fn) {
            return FRAME_STATUS_SKIP;
        }
        if (!is_canonical_ptr(ctx) || q[FFRAME_OFF_OBJECT] != (uint64_t)ctx) {
            *out_err_msg = "fframe_object_mismatch";
            return FRAME_STATUS_ERR_OBJECT_MISMATCH;
        }
        if (!cfg.ps_prop || !cfg.pts_prop || cfg.ps_prop == cfg.pts_prop) {
            *out_err_msg = "missing_prop_identity";
            return FRAME_STATUS_ERR_MISSING_PROP_ID;
        }

        uint8_t* locals = (uint8_t*)q[FFRAME_OFF_LOCALS];
        FOutParmRec* out = (FOutParmRec*)q[FFRAME_OFF_OUTPARMS];

        FScriptArray* ps_arr = nullptr;
        FScriptArray* pts_arr = nullptr;

        if (out) {
            int idx = 0;
            for (FOutParmRec* cur = out; cur && idx < MAX_OUTPARM_NODES; cur = cur->Next, idx++) {
                if (!is_valid_mem(cur, sizeof(FOutParmRec), false)) {
                    *out_err_msg = "outparms_unreadable";
                    return FRAME_STATUS_ERR_OUTPARMS_MEM;
                }
                if (!cur->PropAddr || !is_valid_mem(cur->PropAddr, sizeof(FScriptArray), false)) continue;
                if ((uint64_t)cur->Property == cfg.ps_prop) {
                    if (ps_arr) {
                        *out_err_msg = "duplicate_ps_outparm";
                        return FRAME_STATUS_ERR_OUTPARMS_MEM;
                    }
                    ps_arr = (FScriptArray*)cur->PropAddr;
                } else if ((uint64_t)cur->Property == cfg.pts_prop) {
                    if (pts_arr) {
                        *out_err_msg = "duplicate_pts_outparm";
                        return FRAME_STATUS_ERR_OUTPARMS_MEM;
                    }
                    pts_arr = (FScriptArray*)cur->PropAddr;
                }
            }
            if (!ps_arr || !pts_arr) {
                *out_err_msg = "unmatched_outparm_props";
                return FRAME_STATUS_ERR_MISSING_PROP_ID;
            }
            InterlockedExchange(&g_outparam_mode, 1);
        } else if (locals && cfg.ps_offset >= 0 && cfg.pts_offset >= 0 &&
                   cfg.ps_offset != cfg.pts_offset &&
                   cfg.ps_offset <= 4096 && cfg.pts_offset <= 4096) {
            int32_t max_off = (cfg.ps_offset > cfg.pts_offset) ? cfg.ps_offset : cfg.pts_offset;
            size_t needed = (size_t)max_off + sizeof(FScriptArray);
            if (!is_valid_mem(locals, needed, false)) {
                *out_err_msg = "locals_unreadable";
                return FRAME_STATUS_ERR_OUTPARMS_MEM;
            }
            ps_arr = (FScriptArray*)(locals + cfg.ps_offset);
            pts_arr = (FScriptArray*)(locals + cfg.pts_offset);
            InterlockedExchange(&g_outparam_mode, 2);
        } else {
            *out_err_msg = "missing_outparms";
            return FRAME_STATUS_ERR_OUTPARMS_MEM;
        }

        int32_t ps_num = ps_arr->Num;
        int32_t ps_max = ps_arr->Max;
        int32_t pt_num = pts_arr->Num;
        int32_t pt_max = pts_arr->Max;

        if (ps_num < 0 || ps_num > ps_max || ps_max > 1024 ||
            pt_num < 0 || pt_num > pt_max || pt_max > 1024 ||
            ps_num != pt_num) {
            *out_err_msg = "array_bounds_mismatch";
            return FRAME_STATUS_ERR_ARRAY_BOUNDS;
        }

        if (pt_num == 0) {
            return FRAME_STATUS_OK_EMPTY;
        }

        if (!is_valid_mem(ps_arr->Data, sizeof(uint64_t) * (size_t)pt_num, false) ||
            !is_valid_mem(pts_arr->Data, sizeof(int32_t) * (size_t)pt_num, true)) {
            *out_err_msg = "array_data_unwritable";
            return FRAME_STATUS_ERR_ARRAY_DATA;
        }

        uint64_t* ps_data = (uint64_t*)ps_arr->Data;
        int32_t* pts_data = (int32_t*)pts_arr->Data;
        for (int32_t i = 0; i < pt_num; i++) {
            uint64_t p = ps_data[i];
            if (p != 0 && ((p & 7ULL) != 0 || !is_valid_mem((const void*)p, 16, false))) {
                *out_err_msg = "bad_playerstate_ptr";
                return FRAME_STATUS_ERR_BAD_PS_PTR;
            }
            int32_t pts = pts_data[i];
            if (pts < 0 || pts > MAX_BASE_POINTS) {
                *out_err_msg = "bad_point_value";
                return FRAME_STATUS_ERR_BAD_POINTS;
            }
        }

        *out_ps_arr = ps_arr;
        *out_pts_arr = pts_arr;
        return FRAME_STATUS_OK;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        *out_err_msg = "seh_exception";
        return FRAME_STATUS_ERR_SEH_FAULT;
    }
}

static bool check_game_thread_seh(FnIsInGameThread fn, bool* out_in_game_thread) {
    __try {
        *out_in_game_thread = fn();
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        *out_in_game_thread = false;
        return false;
    }
}

static int check_target_frame_node_seh(const uint64_t* q, uint64_t hunter_fn, const char** out_err_msg) {
    __try {
        if (!is_valid_mem(q, FFRAME_MIN_BYTES, false)) {
            *out_err_msg = "fframe_unreadable";
            return FRAME_STATUS_ERR_FRAME_MEM;
        }
        if (q[FFRAME_OFF_NODE] != hunter_fn) {
            return FRAME_STATUS_SKIP;
        }
        return FRAME_STATUS_OK;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        *out_err_msg = "seh_exception";
        return FRAME_STATUS_ERR_SEH_FAULT;
    }
}

static int process_frame_core(void* ctx, uint64_t* q, void* res) {
    (void)res;

    RuntimeConfig cfg;
    AcquireSRWLockShared(&g_lock);
    cfg = g_config;
    ReleaseSRWLockShared(&g_lock);

    if (!cfg.enabled || !cfg.hunter_fn) return FRAME_STATUS_SKIP;

    // Filter unrelated Blueprint calls before enforcing GameThread: UE5 worker
    // threads (e.g. AnimBP / TaskGraph) can execute other UFunctions via
    // ProcessLocalScriptFunction while AddtoViewDatas(Server) runs on GameThread.
    const char* err_msg = nullptr;
    int node_status = check_target_frame_node_seh(q, cfg.hunter_fn, &err_msg);
    if (node_status < 0) {
        InterlockedIncrement(&g_abi_errors);
        set_abi_status(err_msg ? err_msg : "frame_abi_error", 0, true);
        return node_status;
    }
    if (node_status != FRAME_STATUS_OK) {
        return node_status;
    }

    if (g_is_in_game_thread) {
        bool in_gt = false;
        if (!check_game_thread_seh(g_is_in_game_thread, &in_gt) || !in_gt) {
            InterlockedIncrement(&g_abi_errors);
            set_abi_status("non_game_thread_callback", 0, true);
            return FRAME_STATUS_ERR_NOT_GAME_THREAD;
        }
    }

    FScriptArray* ps_arr = nullptr;
    FScriptArray* pts_arr = nullptr;

    int status = extract_and_validate_frame_seh(ctx, q, cfg, &ps_arr, &pts_arr, &err_msg);

    if (status < 0) {
        InterlockedIncrement(&g_abi_errors);
        set_abi_status(err_msg ? err_msg : "frame_abi_error", 0, true);
        return status;
    }
    if (status != FRAME_STATUS_OK) {
        return status;
    }

    int32_t n = pts_arr->Num;
    uint64_t* ps_data = (uint64_t*)ps_arr->Data;
    int32_t* pts_data = (int32_t*)pts_arr->Data;

    AcquireSRWLockExclusive(&g_lock);
    if (!g_config.enabled || g_restart_required ||
        g_config.hunter_fn != cfg.hunter_fn ||
        g_config.ps_prop != cfg.ps_prop ||
        g_config.pts_prop != cfg.pts_prop) {
        ReleaseSRWLockExclusive(&g_lock);
        return FRAME_STATUS_SKIP;
    }
    const int active_round_mode = g_config.round_mode;
    const int32_t active_min_points = g_config.min_points;

    for (int32_t i = 0; i < n; i++) {
        uint64_t ps_addr = ps_data[i];
        int32_t base_pts = pts_data[i];
        if (!ps_addr || base_pts <= 0) continue;
        if (base_pts > MAX_BASE_POINTS) {
            ReleaseSRWLockExclusive(&g_lock);
            InterlockedIncrement(&g_abi_errors);
            set_abi_status("bad_point_value", 0, true);
            return FRAME_STATUS_ERR_BAD_POINTS;
        }

        PlayerEntry* ent = find_entry(ps_addr);
        if (!ent) continue;

        double mult = clamp_mult(ent->mult);
        int32_t scaled_pts = 0;
        if (!apply_scale_safe(base_pts, mult, active_round_mode, active_min_points, &ent->carry, &scaled_pts)) {
            ReleaseSRWLockExclusive(&g_lock);
            InterlockedIncrement(&g_abi_errors);
            set_abi_status("point_scale_overflow", 0, true);
            return FRAME_STATUS_ERR_BAD_POINTS;
        }
        pts_data[i] = scaled_pts;

        ent->base_total += base_pts;
        ent->scaled_total += scaled_pts;
        ent->hits += 1;

        g_total_events += 1;
        g_total_base += base_pts;
        g_total_scaled += scaled_pts;
        record_recent(ps_addr, base_pts, scaled_pts, mult, ent->carry);
    }
    ReleaseSRWLockExclusive(&g_lock);
    return FRAME_STATUS_OK;
}

static int OnPreProcessLocalScript(RC::Unreal::UObject* ctx, RC::Unreal::FFrame& stack, void* res) {
    return process_frame_core((void*)ctx, (uint64_t*)&stack, res);
}

__declspec(dllexport) int32_t __cdecl SizeScoreTestEvaluateFrame(void* ctx, void* frame_ptr, void* res) {
    return (int32_t)process_frame_core(ctx, (uint64_t*)frame_ptr, res);
}

__declspec(dllexport) int32_t __cdecl SizeScoreTestInvokeCallback(void* ctx, void* frame_ptr, void* res) {
    if (!frame_ptr) return FRAME_STATUS_SKIP;
    return OnPreProcessLocalScript((RC::Unreal::UObject*)ctx, *(RC::Unreal::FFrame*)frame_ptr, res);
}

// Diagnostic-only PE export prefix probe: used solely to distinguish a missing
// export from an incompatible signature/overload without ever calling it.
static bool has_export_with_prefix(HMODULE mod, const char* prefix) {
    if (!mod || !prefix) return false;
    BYTE* base = (BYTE*)mod;
    IMAGE_DOS_HEADER* dos = (IMAGE_DOS_HEADER*)base;
    if (dos->e_magic != IMAGE_DOS_SIGNATURE) return false;
    IMAGE_NT_HEADERS* nt = (IMAGE_NT_HEADERS*)(base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) return false;
    if (nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC) return false;
    IMAGE_DATA_DIRECTORY* dir = &nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_EXPORT];
    if (!dir->VirtualAddress || !dir->Size) return false;
    IMAGE_EXPORT_DIRECTORY* exp = (IMAGE_EXPORT_DIRECTORY*)(base + dir->VirtualAddress);
    DWORD* names = (DWORD*)(base + exp->AddressOfNames);
    size_t prefix_len = strlen(prefix);
    for (DWORD i = 0; i < exp->NumberOfNames; i++) {
        const char* nm = (const char*)(base + names[i]);
        if (nm && nm[0] == '?' && strncmp(nm + 1, prefix, prefix_len) == 0) {
            return true;
        }
    }
    return false;
}

static void read_ue4ss_version(HMODULE ue4ss) {
    wchar_t mod_path[MAX_PATH] = {0};
    AcquireSRWLockExclusive(&g_lock);
    strncpy_s(g_ue4ss_version, sizeof(g_ue4ss_version), "unknown", _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);

    if (!ue4ss || GetModuleFileNameW(ue4ss, mod_path, MAX_PATH) == 0) return;
    DWORD handle = 0;
    DWORD sz = GetFileVersionInfoSizeW(mod_path, &handle);
    if (sz == 0 || sz > 65536) return;
    void* buf = malloc(sz);
    if (!buf) return;
    if (GetFileVersionInfoW(mod_path, 0, sz, buf)) {
        VS_FIXEDFILEINFO* ffi = nullptr;
        UINT len = 0;
        if (VerQueryValueW(buf, L"\\", (LPVOID*)&ffi, &len) && ffi && len >= sizeof(VS_FIXEDFILEINFO)) {
            AcquireSRWLockExclusive(&g_lock);
            sprintf_s(
                g_ue4ss_version,
                sizeof(g_ue4ss_version),
                "%u.%u.%u.%u",
                HIWORD(ffi->dwFileVersionMS),
                LOWORD(ffi->dwFileVersionMS),
                HIWORD(ffi->dwFileVersionLS),
                LOWORD(ffi->dwFileVersionLS)
            );
            ReleaseSRWLockExclusive(&g_lock);
        }
    }
    free(buf);
}

static bool is_supported_ue4ss_version() {
    char ver[64];
    AcquireSRWLockShared(&g_lock);
    strncpy_s(ver, sizeof(ver), g_ue4ss_version, _TRUNCATE);
    ReleaseSRWLockShared(&g_lock);
    for (size_t i = 0; i < sizeof(kSupportedUe4ssVersions) / sizeof(kSupportedUe4ssVersions[0]); i++) {
        if (strcmp(ver, kSupportedUe4ssVersions[i]) == 0) return true;
    }
    return false;
}

__declspec(noinline)
static void invoke_reg_pls_inner(FnRegPLS reg_pls) {
    reg_pls(std::function<void(RC::Unreal::UObject*, RC::Unreal::FFrame&, void*)>(OnPreProcessLocalScript));
}

static bool call_reg_pls_seh(FnRegPLS reg_pls) {
    __try {
        invoke_reg_pls_inner(reg_pls);
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

static bool resolve_props_from_ue4ss_seh(
    uint64_t hu_fn,
    uint64_t* io_ps_prop,
    uint64_t* io_pts_prop,
    int32_t* io_ps_offset,
    int32_t* io_pts_offset
) {
    HMODULE ue4ss = GetModuleHandleA("UE4SS.dll");
    if (!ue4ss || !hu_fn || !is_valid_mem((const void*)hu_fn, 0xE0, false)) return false;

    FnFNameCtor fname_ctor = (FnFNameCtor)GetProcAddress(ue4ss, kFNameCtorExport);
    FnFindProperty find_prop = (FnFindProperty)GetProcAddress(ue4ss, kFindPropertyExport);
    FnGetOffsetInternal get_offset = (FnGetOffsetInternal)GetProcAddress(ue4ss, kGetOffsetInternalExport);
    if (!fname_ctor || !find_prop) return false;

    __try {
        if (*io_ps_prop == 0) {
            uint64_t fn_ps = 0;
            fname_ctor(&fn_ps, L"PlayerStates", 0 /* FNAME_Find */, nullptr);
            if (fn_ps != 0) {
                void* p = find_prop((void*)hu_fn, fn_ps);
                if (is_canonical_ptr(p)) *io_ps_prop = (uint64_t)p;
            }
        }
        if (*io_pts_prop == 0) {
            uint64_t fn_pts = 0;
            fname_ctor(&fn_pts, L"Points", 0 /* FNAME_Find */, nullptr);
            if (fn_pts != 0) {
                void* p = find_prop((void*)hu_fn, fn_pts);
                if (is_canonical_ptr(p)) *io_pts_prop = (uint64_t)p;
            }
        }
        if (get_offset) {
            if (*io_ps_prop && *io_ps_offset < 0 && is_valid_mem((const void*)(*io_ps_prop), 0x48, false)) {
                *io_ps_offset = get_offset((const void*)(*io_ps_prop));
            }
            if (*io_pts_prop && *io_pts_offset < 0 && is_valid_mem((const void*)(*io_pts_prop), 0x48, false)) {
                *io_pts_offset = get_offset((const void*)(*io_pts_prop));
            }
        }
        return (*io_ps_prop != 0 && *io_pts_prop != 0 && *io_ps_prop != *io_pts_prop);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return false;
    }
}

// Note on return convention for all Cmd* exports:
// Lua calls these via package.loadlib(), which treats them as lua_CFunction
// (int fn(lua_State* L)) where the return value is the number of Lua stack
// results pushed! Returning non-zero without pushing onto L corrupts Lua's stack.
// Therefore: when L != nullptr (Lua), Cmd* always returns 0 and communicates
// outcomes via runtime/stats.txt (stats_seq, config_gen, mult_gen, last_cmd_status).
// When L == nullptr (direct native C++ callers/tests), Cmd* returns 0 on success
// and -1 on error.
__declspec(dllexport) int CmdEnsureHook(void* L) {
    AcquireSRWLockExclusive(&g_lock);
    init_instance_id_locked();
    ReleaseSRWLockExclusive(&g_lock);

    if (InterlockedCompareExchange(&g_registered, 1, 0) != 0) {
        AcquireSRWLockExclusive(&g_lock);
        bool restart_req = g_restart_required;
        strncpy_s(
            g_last_cmd_status,
            sizeof(g_last_cmd_status),
            restart_req ? "already_registered_restart_required" : "already_registered",
            _TRUNCATE
        );
        ReleaseSRWLockExclusive(&g_lock);
        return (!L && restart_req) ? -1 : 0;
    }

    HMODULE ue4ss = GetModuleHandleA("UE4SS.dll");
    if (!ue4ss) {
        InterlockedExchange(&g_registered, 0);
        set_abi_status("missing_ue4ss_dll", 0, false);
        set_last_cmd_status("missing_ue4ss_dll");
        return L ? 0 : -1;
    }

    read_ue4ss_version(ue4ss);
    if (!is_supported_ue4ss_version()) {
        InterlockedExchange(&g_registered, 0);
        set_abi_status("unsupported_ue4ss_version", 0, false);
        set_last_cmd_status("unsupported_ue4ss_version");
        return L ? 0 : -1;
    }

    FnRegPLS reg_pls = (FnRegPLS)GetProcAddress(ue4ss, kExactPrePlsExport);
    if (!reg_pls) {
        const char* reason = has_export_with_prefix(ue4ss, kPrePlsPrefix)
            ? "incompatible_pre_pls_export"
            : "missing_pre_pls_export";
        InterlockedExchange(&g_registered, 0);
        set_abi_status(reason, 0, false);
        set_last_cmd_status(reason);
        return L ? 0 : -1;
    }

    g_is_in_game_thread = (FnIsInGameThread)GetProcAddress(ue4ss, kIsInGameThreadExport);

    if (!call_reg_pls_seh(reg_pls)) {
        InterlockedExchange(&g_registered, 0);
        g_is_in_game_thread = nullptr;
        set_abi_status("register_seh_fault", 0, false);
        set_last_cmd_status("register_seh_fault");
        return L ? 0 : -1;
    }

    set_abi_status("ok", 1, false);
    set_last_cmd_status("ok");
    return 0;
}

__declspec(dllexport) int CmdConfigure(void* L) {
    ensure_runtime_dir();
    wchar_t path[MAX_PATH];
    make_runtime_path(path, MAX_PATH, L"config.cfg");

    FILE* f = nullptr;
    _wfopen_s(&f, path, L"r");
    if (!f) {
        set_last_cmd_status("config_open_failed");
        return L ? 0 : -1;
    }

    uint64_t hu_fn = 0;
    uint64_t ps_prop = 0;
    uint64_t pts_prop = 0;
    int32_t ps_offset = -1;
    int32_t pts_offset = -1;
    bool enabled = false;
    int round_mode = ROUND_CARRY;
    int32_t min_pts = 0;
    uint64_t cfg_gen = 0;
    uint64_t file_checksum = 0;

    bool saw_hu_fn = false;
    bool saw_enabled = false;
    bool saw_rounding = false;
    bool saw_min_points = false;
    bool saw_cfg_gen = false;
    bool saw_checksum = false;
    bool parse_err = false;
    const char* err_reason = "config_malformed";
    uint32_t computed_hash = 2166136261u;

    char line[256];
    while (fgets(line, sizeof(line), f)) {
        size_t len = strlen(line);
        if (len == sizeof(line) - 1 && line[len - 1] != '\n') {
            parse_err = true;
            err_reason = "config_line_too_long";
            break;
        }
        trim_crlf(line);
        if (line[0] == '\0' || line[0] == '#') continue;

        if (strncmp(line, "checksum=", 9) == 0) {
            if (!parse_hex_u64_strict(line + 9, &file_checksum) || file_checksum > 0xFFFFFFFFULL) {
                parse_err = true;
                err_reason = "config_bad_checksum_fmt";
                break;
            }
            saw_checksum = true;
            continue;
        }

        computed_hash = fnv1a_32_line(computed_hash, line);

        if (strncmp(line, "config_gen=", 11) == 0) {
            if (!parse_u64_dec_strict(line + 11, &cfg_gen)) {
                parse_err = true;
                break;
            }
            saw_cfg_gen = true;
        } else if (strncmp(line, "hu_fn=", 6) == 0) {
            if (!parse_hex_u64_strict(line + 6, &hu_fn)) {
                parse_err = true;
                break;
            }
            saw_hu_fn = true;
        } else if (strncmp(line, "ps_prop=", 8) == 0) {
            if (!parse_hex_u64_strict(line + 8, &ps_prop)) {
                parse_err = true;
                break;
            }
        } else if (strncmp(line, "pts_prop=", 9) == 0) {
            if (!parse_hex_u64_strict(line + 9, &pts_prop)) {
                parse_err = true;
                break;
            }
        } else if (strncmp(line, "ps_offset=", 10) == 0) {
            if (!parse_i32_dec_strict(line + 10, &ps_offset) || ps_offset < 0 || ps_offset > 4096) {
                parse_err = true;
                break;
            }
        } else if (strncmp(line, "pts_offset=", 11) == 0) {
            if (!parse_i32_dec_strict(line + 11, &pts_offset) || pts_offset < 0 || pts_offset > 4096) {
                parse_err = true;
                break;
            }
        } else if (strncmp(line, "enabled=", 8) == 0) {
            int32_t en_v = 0;
            if (!parse_i32_dec_strict(line + 8, &en_v) || (en_v != 0 && en_v != 1)) {
                parse_err = true;
                break;
            }
            enabled = (en_v == 1);
            saw_enabled = true;
        } else if (strncmp(line, "min_points=", 11) == 0) {
            if (!parse_i32_dec_strict(line + 11, &min_pts) || min_pts < 0 || min_pts > 100) {
                parse_err = true;
                break;
            }
            saw_min_points = true;
        } else if (strncmp(line, "rounding=", 9) == 0) {
            const char* m = line + 9;
            if (strcmp(m, "round") == 0) round_mode = ROUND_NEAREST;
            else if (strcmp(m, "floor") == 0) round_mode = ROUND_FLOOR;
            else if (strcmp(m, "ceil") == 0) round_mode = ROUND_CEIL;
            else if (strcmp(m, "carry") == 0) round_mode = ROUND_CARRY;
            else {
                parse_err = true;
                break;
            }
            saw_rounding = true;
        } else {
            parse_err = true;
            err_reason = "config_unknown_key";
            break;
        }
    }
    fclose(f);

    if (parse_err || !saw_hu_fn || !saw_enabled || !saw_rounding || !saw_min_points) {
        set_last_cmd_status(parse_err ? err_reason : "config_incomplete");
        return L ? 0 : -1;
    }
    if ((saw_cfg_gen && !saw_checksum) || (saw_checksum && (uint32_t)file_checksum != computed_hash)) {
        set_last_cmd_status("config_checksum_mismatch");
        return L ? 0 : -1;
    }

    if (hu_fn != 0 && (ps_prop == 0 || pts_prop == 0)) {
        resolve_props_from_ue4ss_seh(hu_fn, &ps_prop, &pts_prop, &ps_offset, &pts_offset);
    }

    if (enabled) {
        if (!hu_fn || !is_canonical_ptr((const void*)hu_fn)) {
            set_last_cmd_status("config_invalid_hunter_fn");
            return L ? 0 : -1;
        }
        if (!ps_prop || !pts_prop || ps_prop == pts_prop ||
            !is_canonical_ptr((const void*)ps_prop) || !is_canonical_ptr((const void*)pts_prop)) {
            set_last_cmd_status("missing_prop_identity");
            return L ? 0 : -1;
        }
    }

    AcquireSRWLockExclusive(&g_lock);
    init_instance_id_locked();
    if (g_restart_required) {
        g_config.enabled = false;
        strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "restart_required", _TRUNCATE);
        ReleaseSRWLockExclusive(&g_lock);
        return L ? 0 : -1;
    }
    g_config.hunter_fn = hu_fn;
    g_config.ps_prop = ps_prop;
    g_config.pts_prop = pts_prop;
    g_config.ps_offset = ps_offset;
    g_config.pts_offset = pts_offset;
    g_config.round_mode = round_mode;
    g_config.min_points = min_pts;
    g_config.enabled = enabled;
    if (saw_cfg_gen) g_config.config_gen = cfg_gen;
    strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "ok", _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);
    return 0;
}

__declspec(dllexport) int CmdSyncMultipliers(void* L) {
    ensure_runtime_dir();
    wchar_t path[MAX_PATH];
    make_runtime_path(path, MAX_PATH, L"multipliers.cfg");

    FILE* f = nullptr;
    _wfopen_s(&f, path, L"r");
    if (!f) {
        set_last_cmd_status("mult_open_failed");
        return L ? 0 : -1;
    }

    bool new_enabled = false;
    uint64_t new_token = 0;
    uint64_t new_mult_gen = 0;
    uint64_t file_checksum = 0;

    bool saw_enabled = false;
    bool saw_token = false;
    bool saw_mult_gen = false;
    bool saw_checksum = false;
    bool parse_err = false;
    const char* err_reason = "mult_malformed";
    uint32_t computed_hash = 2166136261u;

    struct ParsedRow {
        uint64_t ps_addr;
        double mult;
        double size_val;
        char label[40];
    } rows[128];
    int row_count = 0;

    char line[256];
    while (fgets(line, sizeof(line), f)) {
        size_t len = strlen(line);
        if (len == sizeof(line) - 1 && line[len - 1] != '\n') {
            parse_err = true;
            err_reason = "mult_line_too_long";
            break;
        }
        trim_crlf(line);
        if (line[0] == '\0' || line[0] == '#') continue;

        if (strncmp(line, "checksum=", 9) == 0) {
            if (!parse_hex_u64_strict(line + 9, &file_checksum) || file_checksum > 0xFFFFFFFFULL) {
                parse_err = true;
                err_reason = "mult_bad_checksum_fmt";
                break;
            }
            saw_checksum = true;
            continue;
        }

        computed_hash = fnv1a_32_line(computed_hash, line);

        if (strncmp(line, "mult_gen=", 9) == 0) {
            if (!parse_u64_dec_strict(line + 9, &new_mult_gen)) {
                parse_err = true;
                break;
            }
            saw_mult_gen = true;
        } else if (strncmp(line, "enabled=", 8) == 0) {
            int32_t en_v = 0;
            if (!parse_i32_dec_strict(line + 8, &en_v) || (en_v != 0 && en_v != 1)) {
                parse_err = true;
                break;
            }
            new_enabled = (en_v == 1);
            saw_enabled = true;
        } else if (strncmp(line, "round_token=", 12) == 0) {
            if (!parse_u64_dec_strict(line + 12, &new_token)) {
                parse_err = true;
                break;
            }
            saw_token = true;
        } else if (strncmp(line, "ps=", 3) == 0) {
            if (row_count >= 128) {
                parse_err = true;
                err_reason = "mult_too_many_rows";
                break;
            }
            // Format: ps=<hex>|<mult>|<size>|<label>
            char* p1 = strchr(line + 3, '|');
            if (!p1) { parse_err = true; break; }
            *p1++ = '\0';
            char* p2 = strchr(p1, '|');
            if (!p2) { parse_err = true; break; }
            *p2++ = '\0';
            char* p3 = strchr(p2, '|');
            if (!p3) { parse_err = true; break; }
            *p3++ = '\0';

            uint64_t ps_addr = 0;
            double mult_v = 0.0;
            double size_v = 0.0;
            if (!parse_hex_u64_strict(line + 3, &ps_addr) || ps_addr == 0 ||
                !is_canonical_ptr((const void*)ps_addr) ||
                !parse_double_strict(p1, &mult_v) || !(mult_v > 0.0) ||
                !parse_double_strict(p2, &size_v) || !(size_v >= 0.0)) {
                parse_err = true;
                err_reason = "mult_bad_row";
                break;
            }

            ParsedRow& r = rows[row_count++];
            r.ps_addr = ps_addr;
            r.mult = clamp_mult(mult_v);
            r.size_val = size_v;
            strncpy_s(r.label, sizeof(r.label), p3, _TRUNCATE);
        } else {
            parse_err = true;
            err_reason = "mult_unknown_key";
            break;
        }
    }
    fclose(f);

    if (parse_err || !saw_enabled || !saw_token) {
        set_last_cmd_status(parse_err ? err_reason : "mult_incomplete");
        return L ? 0 : -1;
    }
    if ((saw_mult_gen && !saw_checksum) || (saw_checksum && (uint32_t)file_checksum != computed_hash)) {
        set_last_cmd_status("mult_checksum_mismatch");
        return L ? 0 : -1;
    }

    AcquireSRWLockExclusive(&g_lock);
    init_instance_id_locked();
    if (g_restart_required) {
        g_config.enabled = false;
        strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "restart_required", _TRUNCATE);
        ReleaseSRWLockExclusive(&g_lock);
        return L ? 0 : -1;
    }

    bool reset_round = (new_token != g_round_token);
    if (reset_round) {
        g_round_token = new_token;
        g_recent_head = 0;
        g_recent_count = 0;
    }
    g_sync_gen++;
    if (saw_mult_gen) g_mult_gen = new_mult_gen;

    PlayerEntry updated[128];
    int updated_count = 0;
    for (int i = 0; i < row_count && updated_count < 128; i++) {
        PlayerEntry e;
        memset(&e, 0, sizeof(e));
        e.ps_addr = rows[i].ps_addr;
        e.mult = rows[i].mult;
        e.size_val = rows[i].size_val;
        strncpy_s(e.label, sizeof(e.label), rows[i].label, _TRUNCATE);

        if (!reset_round) {
            PlayerEntry* prev = find_entry(e.ps_addr);
            if (prev) {
                if (fabs(prev->size_val - e.size_val) < 1e-4 && fabs(prev->mult - e.mult) < 1e-4) {
                    e.carry = prev->carry;
                }
                e.base_total = prev->base_total;
                e.scaled_total = prev->scaled_total;
                e.hits = prev->hits;
            }
        }
        updated[updated_count++] = e;
    }
    if (updated_count > 0) {
        memcpy(g_entries, updated, sizeof(PlayerEntry) * (size_t)updated_count);
    }
    g_entry_count = updated_count;
    g_config.enabled = new_enabled;
    strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "ok", _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);
    return 0;
}

__declspec(dllexport) int CmdResetStats(void* L) {
    (void)L;
    AcquireSRWLockExclusive(&g_lock);
    g_total_events = 0;
    g_total_base = 0;
    g_total_scaled = 0;
    g_recent_head = 0;
    g_recent_count = 0;
    for (int i = 0; i < g_entry_count; i++) {
        g_entries[i].carry = 0.0;
        g_entries[i].base_total = 0;
        g_entries[i].scaled_total = 0;
        g_entries[i].hits = 0;
    }
    strncpy_s(g_last_cmd_status, sizeof(g_last_cmd_status), "ok", _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);
    return 0;
}

// Explicitly disarm the hook from Lua. Because UE4SS's void-returning
// RegisterProcessLocalScriptFunctionPreCallback provides no unregister API,
// g_registered stays 1 and restart_required latches until process restart.
__declspec(dllexport) int CmdDisable(void* L) {
    (void)L;
    set_abi_status("disabled_by_lua", 0, true);
    set_last_cmd_status("disabled_by_lua");
    return 0;
}

__declspec(dllexport) int CmdWriteStats(void* L) {
    ensure_runtime_dir();
    wchar_t path[MAX_PATH];
    wchar_t tmp_path[MAX_PATH];
    make_runtime_path(path, MAX_PATH, L"stats.txt");
    make_runtime_path(tmp_path, MAX_PATH, L"stats.txt.tmp");

    struct StatsSnapshot {
        LONG registered;
        LONG abi_ok;
        LONG abi_errors;
        LONG outparam_mode;
        bool restart_required;
        bool enabled;
        bool game_thread_guard;
        char abi_status[64];
        char last_cmd_status[64];
        char ue4ss_version[64];
        uint64_t instance_id;
        uint64_t stats_seq;
        uint64_t config_gen;
        uint64_t mult_gen;
        uint64_t round_token;
        uint64_t sync_gen;
        int64_t total_events;
        int64_t total_base;
        int64_t total_scaled;
        int entry_count;
        PlayerEntry entries[128];
        int recent_count;
        RecentEvent recent[16];
    };

    StatsSnapshot* snap = (StatsSnapshot*)malloc(sizeof(StatsSnapshot));
    if (!snap) {
        set_last_cmd_status("stats_oom");
        return L ? 0 : -1;
    }

    AcquireSRWLockShared(&g_lock);
    snap->registered = InterlockedCompareExchange(&g_registered, 0, 0);
    snap->abi_ok = InterlockedCompareExchange(&g_abi_ok, 0, 0);
    snap->abi_errors = InterlockedCompareExchange(&g_abi_errors, 0, 0);
    snap->outparam_mode = InterlockedCompareExchange(&g_outparam_mode, 0, 0);
    snap->restart_required = g_restart_required;
    snap->enabled = g_config.enabled;
    snap->game_thread_guard = (g_is_in_game_thread != nullptr);
    strncpy_s(snap->abi_status, sizeof(snap->abi_status), g_abi_status, _TRUNCATE);
    strncpy_s(snap->last_cmd_status, sizeof(snap->last_cmd_status), g_last_cmd_status, _TRUNCATE);
    strncpy_s(snap->ue4ss_version, sizeof(snap->ue4ss_version), g_ue4ss_version, _TRUNCATE);
    snap->instance_id = g_instance_id;
    snap->stats_seq = g_stats_seq + 1;
    snap->config_gen = g_config.config_gen;
    snap->mult_gen = g_mult_gen;
    snap->round_token = g_round_token;
    snap->sync_gen = g_sync_gen;
    snap->total_events = g_total_events;
    snap->total_base = g_total_base;
    snap->total_scaled = g_total_scaled;
    snap->entry_count = g_entry_count;
    if (g_entry_count > 0) {
        memcpy(snap->entries, g_entries, sizeof(PlayerEntry) * (size_t)g_entry_count);
    }
    snap->recent_count = g_recent_count;
    int start = (g_recent_count < 16) ? 0 : g_recent_head;
    for (int k = 0; k < g_recent_count; k++) {
        snap->recent[k] = g_recent[(start + k) % 16];
    }
    ReleaseSRWLockShared(&g_lock);

    FILE* f = nullptr;
    _wfopen_s(&f, tmp_path, L"w");
    if (!f) {
        free(snap);
        set_last_cmd_status("stats_open_failed");
        return L ? 0 : -1;
    }

    uint32_t hash = 2166136261u;
    bool write_ok = true;
    auto emit_line = [&](const char* line_buf) {
        if (!write_ok) return;
        hash = fnv1a_32_line(hash, line_buf);
        if (fputs(line_buf, f) == EOF || fputc('\n', f) == EOF) {
            write_ok = false;
        }
    };

    char line[320];
    sprintf_s(line, "instance_id=%llX", (unsigned long long)snap->instance_id); emit_line(line);
    sprintf_s(line, "stats_seq=%llu", (unsigned long long)snap->stats_seq); emit_line(line);
    sprintf_s(line, "config_gen=%llu", (unsigned long long)snap->config_gen); emit_line(line);
    sprintf_s(line, "mult_gen=%llu", (unsigned long long)snap->mult_gen); emit_line(line);
    sprintf_s(line, "last_cmd_status=%s", snap->last_cmd_status); emit_line(line);
    sprintf_s(line, "hook_registered=%ld", snap->registered); emit_line(line);
    sprintf_s(line, "abi_ok=%ld", snap->abi_ok); emit_line(line);
    sprintf_s(line, "abi_errors=%ld", snap->abi_errors); emit_line(line);
    sprintf_s(line, "abi_status=%s", snap->abi_status); emit_line(line);
    sprintf_s(line, "restart_required=%d", snap->restart_required ? 1 : 0); emit_line(line);
    sprintf_s(line, "game_thread_guard=%d", snap->game_thread_guard ? 1 : 0); emit_line(line);
    sprintf_s(line, "ue4ss_version=%s", snap->ue4ss_version); emit_line(line);
    // MSVC substitutes the source file's modification time (source-mtime-at-build).
    sprintf_s(line, "build_stamp=%s", __TIMESTAMP__); emit_line(line);
    sprintf_s(line, "source_sha256=%s", SIZESCORE_SOURCE_SHA256); emit_line(line);
    sprintf_s(line, "enabled=%d", snap->enabled ? 1 : 0); emit_line(line);
    sprintf_s(line, "round_token=%llu", (unsigned long long)snap->round_token); emit_line(line);
    sprintf_s(line, "sync_gen=%llu", (unsigned long long)snap->sync_gen); emit_line(line);
    sprintf_s(line, "outparam_mode=%ld", snap->outparam_mode); emit_line(line);
    sprintf_s(line, "total_events=%lld", (long long)snap->total_events); emit_line(line);
    sprintf_s(line, "total_base=%lld", (long long)snap->total_base); emit_line(line);
    sprintf_s(line, "total_scaled=%lld", (long long)snap->total_scaled); emit_line(line);
    sprintf_s(line, "entries=%d", snap->entry_count); emit_line(line);

    for (int i = 0; i < snap->entry_count; i++) {
        const PlayerEntry& e = snap->entries[i];
        sprintf_s(line, "entry=%llX|mult=%.4f|size=%.4f|carry=%.4f|base=%lld|scaled=%lld|hits=%d|label=%s",
            (unsigned long long)e.ps_addr, e.mult, e.size_val, e.carry,
            (long long)e.base_total, (long long)e.scaled_total, e.hits, e.label);
        emit_line(line);
    }
    for (int k = 0; k < snap->recent_count; k++) {
        const RecentEvent& ev = snap->recent[k];
        sprintf_s(line, "event=%llX|base=%d|scaled=%d|mult=%.4f|carry=%.4f",
            (unsigned long long)ev.ps_addr, ev.base_pts, ev.scaled_pts, ev.mult, ev.carry_after);
        emit_line(line);
    }

    if (write_ok && fprintf(f, "checksum=%08x\n", hash) < 0) {
        write_ok = false;
    }
    if (ferror(f) != 0) write_ok = false;
    if (fflush(f) != 0) write_ok = false;
    if (fclose(f) != 0) write_ok = false;

    if (!write_ok || !MoveFileExW(tmp_path, path, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        DeleteFileW(tmp_path);
        free(snap);
        set_last_cmd_status("stats_write_failed");
        return L ? 0 : -1;
    }

    AcquireSRWLockExclusive(&g_lock);
    if (snap->stats_seq > g_stats_seq) {
        g_stats_seq = snap->stats_seq;
    }
    ReleaseSRWLockExclusive(&g_lock);

    free(snap);
    return 0;
}

BOOL APIENTRY DllMain(HMODULE hModule, DWORD ul_reason_for_call, LPVOID lpReserved) {
    (void)lpReserved;
    if (ul_reason_for_call == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(hModule);
        wchar_t path[MAX_PATH] = {0};
        DWORD len = GetModuleFileNameW(hModule, path, MAX_PATH);
        if (len > 0 && len < MAX_PATH) {
            // Strip \<file> and \bin -> <mod_root>
            wchar_t* slash = wcsrchr(path, L'\\');
            if (slash) {
                *slash = L'\0';
                slash = wcsrchr(path, L'\\');
                if (slash && _wcsicmp(slash, L"\\bin") == 0) {
                    *slash = L'\0';
                }
            }
            wcsncpy_s(g_mod_root, MAX_PATH, path, _TRUNCATE);
            wchar_t rt_dir[MAX_PATH] = {0};
            make_runtime_path(rt_dir, MAX_PATH, L"");
            size_t rlen = wcslen(rt_dir);
            if (rlen > 0 && rt_dir[rlen - 1] == L'\\') rt_dir[rlen - 1] = L'\0';
            CreateDirectoryW(rt_dir, nullptr);
        }
    }
    return TRUE;
}

} // extern "C"
