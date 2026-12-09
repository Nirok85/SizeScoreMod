#include <windows.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include <functional>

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

static SRWLOCK g_lock = SRWLOCK_INIT;
static wchar_t g_mod_root[MAX_PATH] = {0};

static volatile uint64_t g_hunter_fn = 0;
static volatile uint64_t g_ps_prop = 0;
static volatile uint64_t g_pts_prop = 0;
static volatile LONG g_enabled = 0;
static volatile LONG g_registered = 0;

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

static void make_runtime_path(wchar_t* out, size_t cap, const wchar_t* filename) {
    swprintf_s(out, cap, L"%ls\\runtime\\%ls", g_mod_root, filename);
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

static void OnPreProcessLocalScript(void* ctx, void*& frame_ref, void* res) {
    (void)ctx;
    (void)res;
    if (!g_enabled) return;

    uint64_t target_fn = g_hunter_fn;
    if (!target_fn) return;

    uint64_t* q = (uint64_t*)&frame_ref;
    if (q[2] != target_fn) return; // Fast pointer compare (+0x10 = UFunction* Node)

    uint8_t* locals = (uint8_t*)q[5];       // +0x28 = Locals
    FOutParmRec* out = (FOutParmRec*)q[16]; // +0x80 = OutParms

    FScriptArray* ps_arr = nullptr;
    FScriptArray* pts_arr = nullptr;

    uint64_t ps_prop = g_ps_prop;
    uint64_t pts_prop = g_pts_prop;

    int idx = 0;
    for (FOutParmRec* cur = out; cur && idx < 4 && !IsBadReadPtr(cur, sizeof(FOutParmRec)); cur = cur->Next, idx++) {
        if (!cur->PropAddr || IsBadReadPtr(cur->PropAddr, sizeof(FScriptArray))) continue;
        if (ps_prop && (uint64_t)cur->Property == ps_prop) {
            ps_arr = (FScriptArray*)cur->PropAddr;
        } else if (pts_prop && (uint64_t)cur->Property == pts_prop) {
            pts_arr = (FScriptArray*)cur->PropAddr;
        } else if (idx == 0 && !ps_arr) {
            ps_arr = (FScriptArray*)cur->PropAddr;
        } else if (idx == 1 && !pts_arr) {
            pts_arr = (FScriptArray*)cur->PropAddr;
        }
    }

    if ((!ps_arr || !pts_arr) && locals && !IsBadReadPtr(locals, 0x20)) {
        if (!ps_arr) ps_arr = (FScriptArray*)(locals + 0x00);
        if (!pts_arr) pts_arr = (FScriptArray*)(locals + 0x10);
    }

    if (!ps_arr || !pts_arr) return;
    int32_t n = pts_arr->Num;
    if (n <= 0 || n > 64 || ps_arr->Num != n) return;
    if (!ps_arr->Data || !pts_arr->Data) return;
    if (IsBadReadPtr(ps_arr->Data, sizeof(uint64_t) * n)) return;
    if (IsBadWritePtr(pts_arr->Data, sizeof(int32_t) * n)) return;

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
}

typedef void (*FnRegPLS)(std::function<void(void*, void*&, void*)>);

__declspec(dllexport) int CmdEnsureHook(void* L) {
    (void)L;
    if (InterlockedCompareExchange(&g_registered, 1, 0) != 0) {
        return 0;
    }
    HMODULE ue4ss = GetModuleHandleA("UE4SS.dll");
    if (!ue4ss) {
        InterlockedExchange(&g_registered, 0);
        return 0;
    }
    FnRegPLS reg_pls = (FnRegPLS)GetProcAddress(
        ue4ss,
        "?RegisterProcessLocalScriptFunctionPreCallback@Hook@Unreal@RC@@YAXV?$function@$$A6AXPEAVUObject@Unreal@RC@@AEAUFFrame@23@PEAX@Z@std@@@Z"
    );
    if (!reg_pls) {
        InterlockedExchange(&g_registered, 0);
        return 0;
    }
    reg_pls(std::function<void(void*, void*&, void*)>(OnPreProcessLocalScript));
    return 0;
}

__declspec(dllexport) int CmdConfigure(void* L) {
    (void)L;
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

__declspec(dllexport) int CmdWriteStats(void* L) {
    (void)L;
    wchar_t path[MAX_PATH];
    make_runtime_path(path, MAX_PATH, L"stats.txt");

    FILE* f = nullptr;
    _wfopen_s(&f, path, L"w");
    if (!f) return 0;

    AcquireSRWLockShared(&g_lock);
    fprintf(f, "hook_registered=%ld\n", g_registered);
    fprintf(f, "enabled=%ld\n", g_enabled);
    fprintf(f, "round_token=%llu\n", (unsigned long long)g_round_token);
    fprintf(f, "sync_gen=%llu\n", (unsigned long long)g_sync_gen);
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
