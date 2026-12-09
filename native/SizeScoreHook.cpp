#include <windows.h>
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
// *exact* same std::function signature as UE4SS removes the former unsafe
// type-punning between void*& and FFrame& (undefined behaviour that only worked
// by accident of the MSVC ABI).
namespace RC { namespace Unreal {
    class UObject;
    struct FFrame;
}}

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

// ---------------------------------------------------------------------------
// UE 5.6 FFrame slot offsets (verified live). Kept as named constants instead of
// magic q[N] indices. These are still engine-version coupled: the q[..] values
// are validated at runtime (q[OFF_NODE] == target UFunction and
// q[OFF_OBJECT] == Context) and any mismatch fails closed before mutation.
// ---------------------------------------------------------------------------
static_assert(sizeof(void*) == 8, "SizeScoreHook requires a 64-bit build");
static const int FFRAME_OFF_NODE    = 2;   // +0x10 : UFunction* Node
static const int FFRAME_OFF_OBJECT  = 3;   // +0x18 : UObject* Object
static const int FFRAME_OFF_CODE    = 4;   // +0x20 : uint8* Code
static const int FFRAME_OFF_LOCALS  = 5;   // +0x28 : uint8* Locals
static const int FFRAME_OFF_OUTPARMS = 16; // +0x80 : FOutParmRec* OutParms
static const int FFRAME_MIN_BYTES   = 0x88; // 17 slots are read

// Out-parameter resolution mode for diagnostics (see extract_and_validate...).
// 0 = unset, 1 = matched by FProperty*, 2 = positional fallback (first two
// resolvable out params, validated later by pointer/alignment checks).
static volatile LONG g_outparam_mode = 0;

static SRWLOCK g_lock = SRWLOCK_INIT;
static wchar_t g_mod_root[MAX_PATH] = {0};

static volatile uint64_t g_hunter_fn = 0;
static volatile uint64_t g_ps_prop = 0;
static volatile uint64_t g_pts_prop = 0;
static volatile LONG g_enabled = 0;
static volatile LONG g_registered = 0;
static volatile LONG g_abi_ok = 0;
static volatile LONG g_abi_errors = 0;
static char g_abi_status[64] = "not_initialized";
static char g_ue4ss_version[64] = "unknown";

static int g_round_mode = ROUND_CARRY;
static int32_t g_min_points = 0;
static uint64_t g_round_token = 0;
static uint64_t g_sync_gen = 0;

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

static void set_abi_status(const char* status, LONG ok_flag) {
    AcquireSRWLockExclusive(&g_lock);
    strncpy_s(g_abi_status, sizeof(g_abi_status), status, _TRUNCATE);
    ReleaseSRWLockExclusive(&g_lock);
    InterlockedExchange(&g_abi_ok, ok_flag);
}

static void make_runtime_path(wchar_t* out, size_t cap, const wchar_t* filename) {
    swprintf_s(out, cap, L"%ls\\runtime\\%ls", g_mod_root, filename);
}

// Guarantee the mod's runtime directory exists before any config/stats I/O.
// Previously it was created only in DllMain, so a manual install (or a failed
// DLL attach) made the Lua->native config push fail silently.
static void ensure_runtime_dir() {
    if (g_mod_root[0] == L'\0') return;
    wchar_t rt[MAX_PATH] = {0};
    make_runtime_path(rt, MAX_PATH, L"");
    size_t n = wcslen(rt);
    if (n > 0 && rt[n - 1] == L'\\') rt[n - 1] = L'\0';
    if (rt[0] != L'\0') CreateDirectoryW(rt, nullptr);
}

static uint64_t parse_hex_u64(const char* s) {
    if (!s) return 0;
    while (*s == ' ' || *s == '\t') s++;
    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s += 2;
    return _strtoui64(s, nullptr, 16);
}

static void trim_crlf(char* s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r' || s[n - 1] == ' ' || s[n - 1] == '\t')) {
        s[--n] = '\0';
    }
}

static double clamp_mult(double m) {
    if (!(m > 0.0)) return 1.0;
    if (m < 0.01) return 0.01;
    if (m > 100.0) return 100.0;
    return m;
}

static int32_t apply_scale(int32_t base_pts, double mult, double* io_carry) {
    if (base_pts <= 0) return 0;
    double c = io_carry ? *io_carry : 0.0;
    double scaled_d = 0.0;
    double new_carry = c;

    switch (g_round_mode) {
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

    int32_t scaled = (int32_t)scaled_d;
    if (scaled < 0) scaled = 0;
    if (g_min_points > 0 && base_pts > 0 && scaled < g_min_points) {
        scaled = g_min_points;
        new_carry = 0.0;
    }
    if (io_carry) *io_carry = new_carry;
    return scaled;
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
    FRAME_STATUS_ERR_SEH_FAULT = -7
};

static int extract_and_validate_frame_seh(
    void* ctx,
    uint64_t* q,
    uint64_t target_fn,
    uint64_t ps_prop,
    uint64_t pts_prop,
    FScriptArray** out_ps_arr,
    FScriptArray** out_pts_arr,
    const char** out_err_msg
) {
    __try {
        if (!is_valid_mem(q, FFRAME_MIN_BYTES, false)) {
            *out_err_msg = "fframe_unreadable";
            return FRAME_STATUS_ERR_FRAME_MEM;
        }
        if (q[FFRAME_OFF_NODE] != target_fn) {
            return FRAME_STATUS_SKIP;
        }
        if (!is_canonical_ptr(ctx) || q[FFRAME_OFF_OBJECT] != (uint64_t)ctx) {
            *out_err_msg = "fframe_object_mismatch";
            return FRAME_STATUS_ERR_OBJECT_MISMATCH;
        }

        uint8_t* locals = (uint8_t*)q[FFRAME_OFF_LOCALS];        // +0x28 = Locals
        FOutParmRec* out = (FOutParmRec*)q[FFRAME_OFF_OUTPARMS]; // +0x80 = OutParms

        FScriptArray* ps_arr = nullptr;
        FScriptArray* pts_arr = nullptr;

        // Resolve the two array out-params. When UE4SS exposes real FProperty*
        // addresses (ps_prop / pts_prop) they are matched by identity; otherwise
        // we fall back to positional order (first two resolvable out params).
        // The positional path is self-validating: the "points" array is later
        // treated as int32 and the "PlayerStates" array pointers are alignment
        // and readability checked, so a swapped layout trips
        // FRAME_STATUS_ERR_BAD_PS_PTR and fails closed before any mutation.
        if (out) {
            int idx = 0;
            bool matched_prop = false;
            for (FOutParmRec* cur = out; cur && idx < 8; cur = cur->Next, idx++) {
                if (!is_valid_mem(cur, sizeof(FOutParmRec), false)) {
                    *out_err_msg = "outparms_unreadable";
                    return FRAME_STATUS_ERR_OUTPARMS_MEM;
                }
                if (!cur->PropAddr || !is_valid_mem(cur->PropAddr, sizeof(FScriptArray), false)) continue;
                if (ps_prop && (uint64_t)cur->Property == ps_prop) {
                    ps_arr = (FScriptArray*)cur->PropAddr;
                    matched_prop = true;
                } else if (pts_prop && (uint64_t)cur->Property == pts_prop) {
                    pts_arr = (FScriptArray*)cur->PropAddr;
                    matched_prop = true;
                } else if (!ps_prop && !pts_prop) {
                    if (idx == 0 && !ps_arr) {
                        ps_arr = (FScriptArray*)cur->PropAddr;
                    } else if (idx == 1 && !pts_arr) {
                        pts_arr = (FScriptArray*)cur->PropAddr;
                    }
                }
            }
            InterlockedExchange(&g_outparam_mode, matched_prop ? 1 : 2);
        }

        if ((!ps_arr || !pts_arr) && locals && is_valid_mem(locals, 0x20, false)) {
            if (!ps_arr) ps_arr = (FScriptArray*)(locals + 0x00);
            if (!pts_arr) pts_arr = (FScriptArray*)(locals + 0x10);
        }

        if (!ps_arr || !pts_arr) {
            *out_err_msg = "missing_param_arrays";
            return FRAME_STATUS_ERR_ARRAY_BOUNDS;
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
        int32_t check_count = pt_num < 4 ? pt_num : 4;
        for (int32_t i = 0; i < check_count; i++) {
            uint64_t p = ps_data[i];
            if (p != 0 && ((p & 7ULL) != 0 || !is_valid_mem((const void*)p, 16, false))) {
                *out_err_msg = "bad_playerstate_ptr";
                return FRAME_STATUS_ERR_BAD_PS_PTR;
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

static int process_frame_core(void* ctx, uint64_t* q, void* res) {
    (void)res;
    if (!g_enabled) return FRAME_STATUS_SKIP;

    uint64_t target_fn = g_hunter_fn;
    if (!target_fn) return FRAME_STATUS_SKIP;

    FScriptArray* ps_arr = nullptr;
    FScriptArray* pts_arr = nullptr;
    const char* err_msg = nullptr;

    int status = extract_and_validate_frame_seh(
        ctx, q, target_fn, g_ps_prop, g_pts_prop, &ps_arr, &pts_arr, &err_msg
    );

    if (status < 0) {
        InterlockedIncrement(&g_abi_errors);
        InterlockedExchange(&g_enabled, 0);
        set_abi_status(err_msg ? err_msg : "frame_abi_error", 0);
        return status;
    }
    if (status != FRAME_STATUS_OK) {
        return status;
    }

    int32_t n = pts_arr->Num;
    uint64_t* ps_data = (uint64_t*)ps_arr->Data;
    int32_t* pts_data = (int32_t*)pts_arr->Data;

    AcquireSRWLockExclusive(&g_lock);
    if (g_enabled) {
        for (int32_t i = 0; i < n; i++) {
            uint64_t ps_addr = ps_data[i];
            int32_t base_pts = pts_data[i];
            if (!ps_addr || base_pts <= 0) continue;

            PlayerEntry* ent = find_entry(ps_addr);
            if (!ent) continue;

            double mult = clamp_mult(ent->mult);
            int32_t scaled_pts = apply_scale(base_pts, mult, &ent->carry);
            pts_data[i] = scaled_pts;

            ent->base_total += base_pts;
            ent->scaled_total += scaled_pts;
            ent->hits += 1;

            g_total_events += 1;
            g_total_base += base_pts;
            g_total_scaled += scaled_pts;
            record_recent(ps_addr, base_pts, scaled_pts, mult, ent->carry);
        }
    }
    ReleaseSRWLockExclusive(&g_lock);
    return FRAME_STATUS_OK;
}

// Use UE4SS's exact argument types. The std::function<void(...)> registered
// with UE4SS discards the frame status, which the test export returns.
static int OnPreProcessLocalScript(RC::Unreal::UObject* ctx, RC::Unreal::FFrame& stack, void* res) {
    return process_frame_core((void*)ctx, (uint64_t*)&stack, res);
}

__declspec(dllexport) int32_t __cdecl SizeScoreTestEvaluateFrame(void* ctx, void* frame_ptr, void* res) {
    return (int32_t)process_frame_core(ctx, (uint64_t*)frame_ptr, res);
}

// Test-only entry point that exercises the REAL callback path (FFrame& binding),
// i.e. the `&stack` reinterpretation that production depends on. The regular
// SizeScoreTestEvaluateFrame above bypasses it and only tests frame extraction,
// which previously left the riskiest code untested.
__declspec(dllexport) int32_t __cdecl SizeScoreTestInvokeCallback(void* ctx, void* frame_ptr, void* res) {
    if (!frame_ptr) return FRAME_STATUS_SKIP;
    return OnPreProcessLocalScript((RC::Unreal::UObject*)ctx, *(RC::Unreal::FFrame*)frame_ptr, res);
}

typedef void (*FnRegPLS)(std::function<void(RC::Unreal::UObject*, RC::Unreal::FFrame&, void*)>);

// Resolve an exported symbol whose MSVC-mangled name starts with `prefix`
// (after the leading '?'). This keeps the hook working across UE4SS builds whose
// mangled name may differ from the one hardcoded below, instead of failing with
// "missing_pre_pls_export" on a version change.
static FARPROC find_export_by_prefix(HMODULE mod, const char* prefix) {
    if (!mod || !prefix) return nullptr;
    BYTE* base = (BYTE*)mod;
    IMAGE_DOS_HEADER* dos = (IMAGE_DOS_HEADER*)base;
    if (dos->e_magic != IMAGE_DOS_SIGNATURE) return nullptr;
    IMAGE_NT_HEADERS* nt = (IMAGE_NT_HEADERS*)(base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) return nullptr;
    if (nt->OptionalHeader.Magic != IMAGE_NT_OPTIONAL_HDR64_MAGIC) return nullptr;
    IMAGE_DATA_DIRECTORY* dir = &nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_EXPORT];
    if (!dir->VirtualAddress || !dir->Size) return nullptr;
    IMAGE_EXPORT_DIRECTORY* exp = (IMAGE_EXPORT_DIRECTORY*)(base + dir->VirtualAddress);
    DWORD* names = (DWORD*)(base + exp->AddressOfNames);
    size_t prefix_len = strlen(prefix);
    for (DWORD i = 0; i < exp->NumberOfNames; i++) {
        const char* nm = (const char*)(base + names[i]);
        if (nm && nm[0] == '?' && strncmp(nm + 1, prefix, prefix_len) == 0) {
            // Let the loader resolve the export, including forwarded exports.
            if (FARPROC proc = GetProcAddress(mod, nm)) return proc;
        }
    }
    return nullptr;
}

static void read_ue4ss_version(HMODULE ue4ss) {
    wchar_t mod_path[MAX_PATH] = {0};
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
            sprintf_s(
                g_ue4ss_version,
                sizeof(g_ue4ss_version),
                "%u.%u.%u.%u",
                HIWORD(ffi->dwFileVersionMS),
                LOWORD(ffi->dwFileVersionMS),
                HIWORD(ffi->dwFileVersionLS),
                LOWORD(ffi->dwFileVersionLS)
            );
        }
    }
    free(buf);
}

__declspec(dllexport) int CmdEnsureHook(void* L) {
    (void)L;
    if (InterlockedCompareExchange(&g_registered, 1, 0) != 0) {
        return 0;
    }
    HMODULE ue4ss = GetModuleHandleA("UE4SS.dll");
    if (!ue4ss) {
        InterlockedExchange(&g_registered, 0);
        set_abi_status("missing_ue4ss_dll", 0);
        return 0;
    }
    read_ue4ss_version(ue4ss);
    FnRegPLS reg_pls = (FnRegPLS)GetProcAddress(
        ue4ss,
        "?RegisterProcessLocalScriptFunctionPreCallback@Hook@Unreal@RC@@YAXV?$function@$$A6AXPEAVUObject@Unreal@RC@@AEAUFFrame@23@PEAX@Z@std@@@Z"
    );
    if (!reg_pls) {
        // Fallback for UE4SS builds whose mangled export name differs: scan the
        // DLL export table for the same unmangled API prefix.
        reg_pls = (FnRegPLS)find_export_by_prefix(ue4ss, "RegisterProcessLocalScriptFunctionPreCallback@");
    }
    if (!reg_pls) {
        InterlockedExchange(&g_registered, 0);
        set_abi_status("missing_pre_pls_export", 0);
        return 0;
    }
    reg_pls(std::function<void(RC::Unreal::UObject*, RC::Unreal::FFrame&, void*)>(OnPreProcessLocalScript));
    set_abi_status("ok", 1);
    return 0;
}

__declspec(dllexport) int CmdConfigure(void* L) {
    (void)L;
    ensure_runtime_dir();
    wchar_t path[MAX_PATH];
    make_runtime_path(path, MAX_PATH, L"config.cfg");

    FILE* f = nullptr;
    _wfopen_s(&f, path, L"r");
    if (!f) return 0;

    uint64_t hu_fn = g_hunter_fn;
    uint64_t ps_prop = g_ps_prop;
    uint64_t pts_prop = g_pts_prop;
    LONG enabled = g_enabled;
    int round_mode = g_round_mode;
    int32_t min_pts = g_min_points;

    char line[256];
    while (fgets(line, sizeof(line), f)) {
        trim_crlf(line);
        if (strncmp(line, "hu_fn=", 6) == 0) hu_fn = parse_hex_u64(line + 6);
        else if (strncmp(line, "ps_prop=", 8) == 0) ps_prop = parse_hex_u64(line + 8);
        else if (strncmp(line, "pts_prop=", 9) == 0) pts_prop = parse_hex_u64(line + 9);
        else if (strncmp(line, "enabled=", 8) == 0) enabled = atoi(line + 8) ? 1 : 0;
        else if (strncmp(line, "min_points=", 11) == 0) min_pts = atoi(line + 11);
        else if (strncmp(line, "rounding=", 9) == 0) {
            const char* m = line + 9;
            if (strcmp(m, "round") == 0) round_mode = ROUND_NEAREST;
            else if (strcmp(m, "floor") == 0) round_mode = ROUND_FLOOR;
            else if (strcmp(m, "ceil") == 0) round_mode = ROUND_CEIL;
            else round_mode = ROUND_CARRY;
        }
    }
    fclose(f);

    AcquireSRWLockExclusive(&g_lock);
    g_hunter_fn = hu_fn;
    g_ps_prop = ps_prop;
    g_pts_prop = pts_prop;
    g_round_mode = round_mode;
    g_min_points = (min_pts >= 0 && min_pts <= 100) ? min_pts : 0;
    ReleaseSRWLockExclusive(&g_lock);

    InterlockedExchange(&g_enabled, enabled);
    return 0;
}

__declspec(dllexport) int CmdSyncMultipliers(void* L) {
    (void)L;
    ensure_runtime_dir();
    wchar_t path[MAX_PATH];
    make_runtime_path(path, MAX_PATH, L"multipliers.cfg");

    FILE* f = nullptr;
    _wfopen_s(&f, path, L"r");
    if (!f) return 0;

    LONG new_enabled = g_enabled;
    uint64_t new_token = g_round_token;

    struct ParsedRow {
        uint64_t ps_addr;
        double mult;
        double size_val;
        char label[40];
    } rows[128];
    int row_count = 0;

    char line[256];
    while (fgets(line, sizeof(line), f)) {
        trim_crlf(line);
        if (line[0] == '\0' || line[0] == '#') continue;
        if (strncmp(line, "enabled=", 8) == 0) {
            new_enabled = atoi(line + 8) ? 1 : 0;
        } else if (strncmp(line, "round_token=", 12) == 0) {
            new_token = _strtoui64(line + 12, nullptr, 10);
        } else if (strncmp(line, "ps=", 3) == 0) {
            if (row_count >= 128) continue;
            // Format: ps=<hex>|<mult>|<size>|<label>
            char* p1 = strchr(line + 3, '|');
            if (!p1) continue;
            *p1++ = '\0';
            char* p2 = strchr(p1, '|');
            if (!p2) continue;
            *p2++ = '\0';
            char* p3 = strchr(p2, '|');
            const char* lbl = "";
            if (p3) {
                *p3++ = '\0';
                lbl = p3;
            }
            ParsedRow& r = rows[row_count++];
            r.ps_addr = parse_hex_u64(line + 3);
            r.mult = clamp_mult(atof(p1));
            r.size_val = atof(p2);
            strncpy_s(r.label, sizeof(r.label), lbl, _TRUNCATE);
        }
    }
    fclose(f);

    AcquireSRWLockExclusive(&g_lock);
    bool reset_round = (new_token != g_round_token);
    if (reset_round) {
        g_round_token = new_token;
        g_recent_head = 0;
        g_recent_count = 0;
    }
    g_sync_gen++;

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
    memcpy(g_entries, updated, sizeof(PlayerEntry) * updated_count);
    g_entry_count = updated_count;
    ReleaseSRWLockExclusive(&g_lock);

    InterlockedExchange(&g_enabled, new_enabled);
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
    ReleaseSRWLockExclusive(&g_lock);
    return 0;
}

// Explicitly disarm the hook from Lua. Used when post-load validation fails so
// the process never keeps a "registered but unusable" hook in an ambiguous
// state (previously only g_enabled=0 was relied upon).
__declspec(dllexport) int CmdDisable(void* L) {
    (void)L;
    InterlockedExchange(&g_enabled, 0);
    set_abi_status("disabled_by_lua", 0);
    return 0;
}

__declspec(dllexport) int CmdWriteStats(void* L) {
    (void)L;
    ensure_runtime_dir();
    wchar_t path[MAX_PATH];
    make_runtime_path(path, MAX_PATH, L"stats.txt");

    FILE* f = nullptr;
    _wfopen_s(&f, path, L"w");
    if (!f) return 0;

    AcquireSRWLockShared(&g_lock);
    fprintf(f, "hook_registered=%ld\n", g_registered);
    fprintf(f, "abi_ok=%ld\n", g_abi_ok);
    fprintf(f, "abi_errors=%ld\n", g_abi_errors);
    fprintf(f, "abi_status=%s\n", g_abi_status);
    fprintf(f, "ue4ss_version=%s\n", g_ue4ss_version);
    // MSVC substitutes the source file's modification time at build time.
    fprintf(f, "build_stamp=%s\n", __TIMESTAMP__);
#ifdef SIZESCORE_SOURCE_SHA256
    // The source hash identifies the contents independently of checkout time.
    fprintf(f, "source_sha256=%s\n", SIZESCORE_SOURCE_SHA256);
#endif
    fprintf(f, "enabled=%ld\n", g_enabled);
    fprintf(f, "round_token=%llu\n", (unsigned long long)g_round_token);
    fprintf(f, "sync_gen=%llu\n", (unsigned long long)g_sync_gen);
    fprintf(f, "outparam_mode=%ld\n", InterlockedCompareExchange(&g_outparam_mode, 0, 0));
    fprintf(f, "total_events=%lld\n", (long long)g_total_events);
    fprintf(f, "total_base=%lld\n", (long long)g_total_base);
    fprintf(f, "total_scaled=%lld\n", (long long)g_total_scaled);
    fprintf(f, "entries=%d\n", g_entry_count);
    for (int i = 0; i < g_entry_count; i++) {
        const PlayerEntry& e = g_entries[i];
        fprintf(f, "entry=%llX|mult=%.4f|size=%.4f|carry=%.4f|base=%lld|scaled=%lld|hits=%d|label=%s\n",
            (unsigned long long)e.ps_addr, e.mult, e.size_val, e.carry,
            (long long)e.base_total, (long long)e.scaled_total, e.hits, e.label);
    }
    int start = (g_recent_count < 16) ? 0 : g_recent_head;
    for (int k = 0; k < g_recent_count; k++) {
        int idx = (start + k) % 16;
        const RecentEvent& ev = g_recent[idx];
        fprintf(f, "event=%llX|base=%d|scaled=%d|mult=%.4f|carry=%.4f\n",
            (unsigned long long)ev.ps_addr, ev.base_pts, ev.scaled_pts, ev.mult, ev.carry_after);
    }
    ReleaseSRWLockShared(&g_lock);
    fclose(f);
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
