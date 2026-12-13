// UE4SS registration tests (v1.1.4).
//
// The registration test hosts the SHIPPED production DLL in a fake UE4SS
// environment. Since v1.1.3 every mod IPC file lives in the per-process runtime
// directory <mod_dir>\runtime\i_<token>\ (finding 12): the DLL derives a stable
// 8-hex token from pid + process creation time and exposes it through
// CmdGetInstanceId (L == nullptr -> signed int32; L != nullptr -> 0 because a
// non-zero package.loadlib return value is a Lua result count).
//
// config.cfg / multipliers.cfg MUST carry `instance_id=<token>`; a missing or
// foreign token is rejected as `foreign_config_instance` and resets the
// effective enablement.
//
// Modes:
//   1: full happy path (registration, configure, roster, callbacks, data/ABI
//      classes, CmdReenable semantics, CmdCommitStatus, v1.1.3 stats fields).
//   2: unsupported UE4SS file version -> registration refused.
//   3: only the incompatible prefix export -> must never be called.
//   4: registration export faults -> register_seh_fault, not latched.
//   5: missing IsInGameThread export -> registration refused (M7).

#include <windows.h>
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

// CROSS-FILE CONTRACT #1: the release version is the single macro defined by
// native/build.bat. tests/run_tests.py reads it from there and passes it to this
// harness, so a version bump cannot leave a stale copy behind in a test.
#ifndef SIZESCORE_MOD_VERSION
#error "SIZESCORE_MOD_VERSION must be defined by the build (tests/run_tests.py reads it from native/build.bat)."
#endif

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

struct MockFFrame {
    uint64_t slots[18];
};

typedef int (*FnLuaCmd)(void*);
typedef void (__cdecl* FnSetInt)(int);
typedef void (__cdecl* FnSetPtr)(void*);
typedef void* (__cdecl* FnGetPtr)();
typedef int (__cdecl* FnGetInt)();
typedef int (__cdecl* FnInvokeCb)(void*, void*, void*);

static uint32_t fnv1a_text_lines(const char* text) {
    uint32_t h = 2166136261u;
    const char* p = text;
    while (*p) {
        char line[512];
        size_t len = 0;
        while (*p && *p != '\n' && *p != '\r' && len + 1 < sizeof(line)) {
            line[len++] = *p++;
        }
        while (*p == '\r' || *p == '\n') p++;
        line[len] = '\0';
        if (len == 0 || strncmp(line, "checksum=", 9) == 0) continue;
        for (size_t i = 0; i < len; i++) {
            h ^= (uint32_t)(unsigned char)line[i];
            h *= 16777619u;
        }
        h ^= (uint32_t)'\n';
        h *= 16777619u;
    }
    return h;
}

static void write_checked_ipc(const wchar_t* path, const char* body_without_checksum) {
    uint32_t cs = fnv1a_text_lines(body_without_checksum);
    char full[4096];
    sprintf_s(full, "%schecksum=%08x\n", body_without_checksum, cs);
    FILE* f = nullptr;
    _wfopen_s(&f, path, L"w");
    assert(f != nullptr);
    fputs(full, f);
    fclose(f);
}

static void write_raw_text(const wchar_t* path, const char* text) {
    FILE* f = nullptr;
    _wfopen_s(&f, path, L"w");
    assert(f != nullptr);
    fputs(text, f);
    fclose(f);
}

static void read_file_str(const wchar_t* path, char* buf, size_t cap) {
    FILE* f = nullptr;
    _wfopen_s(&f, path, L"r");
    assert(f != nullptr);
    size_t n = fread(buf, 1, cap - 1, f);
    buf[n] = '\0';
    fclose(f);
}

// Fails with the native diagnostics (stats.txt) attached when a Cmd* call
// unexpectedly returns non-zero; makes a broken registration scenario debuggable.
static void require_cmd_ok(int rc, const wchar_t* stats_path, const char* what) {
    if (rc == 0) return;
    char stats[32768] = {0};
    FILE* f = nullptr;
    _wfopen_s(&f, stats_path, L"r");
    if (f) {
        size_t n = fread(stats, 1, sizeof(stats) - 1, f);
        stats[n] = '\0';
        fclose(f);
    }
    fprintf(stderr, "FAIL: %s returned %d\n--- stats.txt ---\n%s\n", what, rc, stats);
    fflush(stderr);
    abort();
}

// Extracts the value of `key=` from a stats.txt snapshot into out (bounded).
static bool stats_value(const char* stats, const char* key, char* out, size_t cap) {
    if (!stats || !key || !out || cap == 0) return false;
    out[0] = '\0';
    const size_t key_len = strlen(key);
    const char* p = stats;
    while (p && *p) {
        if (strncmp(p, key, key_len) == 0 && p[key_len] == '=') {
            const char* v = p + key_len + 1;
            size_t n = 0;
            while (v[n] && v[n] != '\n' && v[n] != '\r' && n + 1 < cap) {
                out[n] = v[n];
                n++;
            }
            out[n] = '\0';
            return true;
        }
        p = strchr(p, '\n');
        if (p) p++;
    }
    return false;
}

static void require_stats_has(const char* stats, const char* needle, const char* what) {
    if (strstr(stats, needle) != nullptr) return;
    fprintf(stderr, "FAIL: %s (missing '%s')\n--- stats.txt ---\n%s\n", what, needle, stats);
    fflush(stderr);
    abort();
}

static void require_stats_value(const char* stats, const char* key, const char* expected, const char* what) {
    char actual[128];
    if (stats_value(stats, key, actual, sizeof(actual)) && strcmp(actual, expected) == 0) return;
    fprintf(stderr, "FAIL: %s (key '%s': expected '%s')\n--- stats.txt ---\n%s\n",
            what, key, expected, stats);
    fflush(stderr);
    abort();
}

int wmain(int argc, wchar_t** argv) {
    if (argc < 4) {
        fprintf(stderr, "Usage: test_ue4ss_registration.exe <mode:1|2|3|4|5> <mock_ue4ss_dll> <mod_dir>\n");
        return 2;
    }

    int mode = _wtoi(argv[1]);
    const wchar_t* ue4ss_path = argv[2];
    const wchar_t* mod_dir = argv[3];

    HMODULE hUe4ss = LoadLibraryW(ue4ss_path);
    assert(hUe4ss != nullptr);

    wchar_t dll_path[MAX_PATH], runtime_dir[MAX_PATH], instance_dir[MAX_PATH];
    wchar_t cfg_path[MAX_PATH], mult_path[MAX_PATH], stats_path[MAX_PATH];
    wchar_t stage_path[MAX_PATH], status_path[MAX_PATH];
    swprintf_s(dll_path, MAX_PATH, L"%ls\\bin\\SizeScoreHook.dll", mod_dir);

    HMODULE hHook = LoadLibraryW(dll_path);
    assert(hHook != nullptr);

    // v1.1.3 per-process instance directory (finding 12). The token is resolved
    // from the shipped DLL itself (L == nullptr -> signed int32 token).
    FnLuaCmd cmd_get_id = (FnLuaCmd)GetProcAddress(hHook, "CmdGetInstanceId");
    assert(cmd_get_id != nullptr);
    unsigned int token = (unsigned int)cmd_get_id(nullptr);
    assert(token != 0);
    char token_hex[16];
    sprintf_s(token_hex, "%08x", token);
    swprintf_s(runtime_dir, MAX_PATH, L"%ls\\runtime", mod_dir);
    swprintf_s(instance_dir, MAX_PATH, L"%ls\\i_%08x", runtime_dir, token);
    CreateDirectoryW(runtime_dir, nullptr);
    CreateDirectoryW(instance_dir, nullptr);
    swprintf_s(cfg_path, MAX_PATH, L"%ls\\config.cfg", instance_dir);
    swprintf_s(mult_path, MAX_PATH, L"%ls\\multipliers.cfg", instance_dir);
    swprintf_s(stats_path, MAX_PATH, L"%ls\\stats.txt", instance_dir);
    swprintf_s(stage_path, MAX_PATH, L"%ls\\status.stage", instance_dir);
    swprintf_s(status_path, MAX_PATH, L"%ls\\status.txt", instance_dir);

    FnLuaCmd cmd_ensure = (FnLuaCmd)GetProcAddress(hHook, "CmdEnsureHook");
    FnLuaCmd cmd_cfg = (FnLuaCmd)GetProcAddress(hHook, "CmdConfigure");
    FnLuaCmd cmd_sync = (FnLuaCmd)GetProcAddress(hHook, "CmdSyncMultipliers");
    FnLuaCmd cmd_stats = (FnLuaCmd)GetProcAddress(hHook, "CmdWriteStats");
    FnLuaCmd cmd_reenable = (FnLuaCmd)GetProcAddress(hHook, "CmdReenable");
    FnLuaCmd cmd_commit = (FnLuaCmd)GetProcAddress(hHook, "CmdCommitStatus");
    assert(cmd_ensure && cmd_cfg && cmd_sync && cmd_stats && cmd_reenable && cmd_commit);

    char stats_buf[32768];

    if (mode == 1) {
        FnSetPtr set_fn = (FnSetPtr)GetProcAddress(hUe4ss, "MockSetExpectedFunction");
        FnSetInt set_gt = (FnSetInt)GetProcAddress(hUe4ss, "MockSetInGameThread");
        FnGetPtr get_ps_prop = (FnGetPtr)GetProcAddress(hUe4ss, "MockGetPsPropPtr");
        FnGetPtr get_pts_prop = (FnGetPtr)GetProcAddress(hUe4ss, "MockGetPtsPropPtr");
        FnGetInt get_calls = (FnGetInt)GetProcAddress(hUe4ss, "MockGetRegisterCalls");
        FnInvokeCb invoke_cb = (FnInvokeCb)GetProcAddress(hUe4ss, "MockInvokeRegisteredCallback");
        assert(set_fn && set_gt && get_ps_prop && get_pts_prop && get_calls && invoke_cb);
        // Mock reflection records shaped like the shipping UE 5.6 layout, so
        // CmdConfigure verifies ElementSize 8/4 through the mock UE4SS exports.
        const uint64_t ps_prop_addr = (uint64_t)(uintptr_t)get_ps_prop();
        const uint64_t pts_prop_addr = (uint64_t)(uintptr_t)get_pts_prop();

        assert(cmd_ensure(nullptr) == 0);
        assert(get_calls() == 1);
        // Second CmdEnsureHook must be idempotent and never register twice.
        assert(cmd_ensure(nullptr) == 0);
        assert(get_calls() == 1);

        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "hook_registered=1", "stats after registration");
        require_stats_has(stats_buf, "abi_ok=1", "stats after registration");
        require_stats_has(stats_buf, "ue4ss_version=4.0.0.0", "stats after registration");
        require_stats_has(stats_buf, "game_thread_guard=1", "stats after registration");
        require_stats_has(stats_buf, "restart_kind=none", "stats after registration");
        require_stats_has(stats_buf, "restart_required=0", "stats after registration");
        // L1: toolset/CRT identity is reported.
        require_stats_has(stats_buf, "toolset=msvc", "stats after registration");
        // M8/L4: build-script hash and unknown param sizes before any configure.
        require_stats_has(stats_buf, "build_script_sha256=", "stats after registration");
        require_stats_has(stats_buf, "param_sizes=-1,-1", "stats after registration");
        // CROSS-FILE CONTRACT v1.1.3 #1/#6: version, per-process identity and
        // the additive observability fields are reported by the shipped DLL.
        require_stats_has(stats_buf, "version=" SIZESCORE_MOD_VERSION, "stats version=" SIZESCORE_MOD_VERSION);
    require_stats_has(stats_buf, "entry_misses=", "stats entry_misses=");
        require_stats_has(stats_buf, "last_miss_status=", "stats last_miss_status=");
        require_stats_has(stats_buf, "roster_rows=", "stats roster_rows=");
        require_stats_value(stats_buf, "instance_id", token_hex,
                             "stats instance_id equals the CmdGetInstanceId token");
        require_stats_value(stats_buf, "hunter_fn", "0", "stats hunter_fn=0 before configure");
        require_stats_value(stats_buf, "reenable_count", "0", "stats reenable_count=0");
        require_stats_value(stats_buf, "match_epoch", "0", "stats match_epoch=0");
        require_stats_value(stats_buf, "lease_expired", "0", "stats lease_expired=0");
        require_stats_value(stats_buf, "enabled", "0", "stats enabled=0 before configure");

        // Finding 30 / contract v1.1.3 #12: CmdCommitStatus atomically replaces
        // status.txt from status.stage and reports status_commit_ok/_failed.
        DeleteFileW(status_path);
        write_raw_text(stage_path, "status=active\nreason=registration-test\n");
        assert(cmd_commit(nullptr) == 0);
        char status_buf[1024];
        read_file_str(status_path, status_buf, sizeof(status_buf));
        require_stats_has(status_buf, "status=active", "status.txt carries the staged payload");
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "last_status_commit=status_commit_ok",
                          "successful CmdCommitStatus reports status_commit_ok");
        DeleteFileW(stage_path);
        assert(cmd_commit(nullptr) == -1);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "last_status_commit=status_commit_failed",
                          "missing status.stage reports status_commit_failed");

        // Configure with ps_prop=0, pts_prop=0: C++ must resolve them via the
        // mock UE4SS.dll FindProperty export. v1.1.3: instance_id is MANDATORY.
        alignas(16) uint8_t fake_fn[0x100] = {1};
        alignas(16) uint8_t fake_hunter[64] = {2};
        alignas(16) uint8_t fake_ps05[64] = {3};
        alignas(16) uint8_t fake_code[16] = {4};
        set_fn(fake_fn);

        char cfg_buf[1200];
        sprintf_s(cfg_buf,
            "config_gen=1\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\n"
            "min_points=0\ninstance_id=%s\n",
            (unsigned long long)(uintptr_t)fake_fn,
            token_hex);
        write_checked_ipc(cfg_path, cfg_buf);
        require_cmd_ok(cmd_cfg(nullptr), stats_path, "CmdConfigure (first configure)");

        char mult_buf[1200];
        sprintf_s(mult_buf,
            "mult_gen=1\nenabled=1\nround_token=1\nps=%llX|0.5000|0.5000|Hider05\n"
            "instance_id=%s\n",
            (unsigned long long)(uintptr_t)fake_ps05,
            token_hex);
        write_checked_ipc(mult_path, mult_buf);
        assert(cmd_sync(nullptr) == 0);

        // M8: the resolved FArrayProperty inner element widths (8 / 4) must be
        // verified and reported; abi_ok stays 1.
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "param_types_ok=1", "param_types_ok=1 after configure");
        require_stats_has(stats_buf, "param_sizes=8,4", "param_sizes=8,4");
        require_stats_has(stats_buf, "abi_ok=1", "abi_ok=1 after configure");
        require_stats_has(stats_buf, "enabled=1", "enabled=1 after configure+roster");
        require_stats_has(stats_buf, "last_cmd_status=ok", "last_cmd_status=ok after sync");
        require_stats_has(stats_buf, "roster_rows=1", "roster_rows=1 after sync");
        require_stats_has(stats_buf, "lease_expired=0", "lease_expired=0 after accepted commands");
        {
            char hunter_hex[32];
            sprintf_s(hunter_hex, "%llX", (unsigned long long)(uintptr_t)fake_fn);
            require_stats_value(stats_buf, "hunter_fn", hunter_hex,
                                "stats hunter_fn reflects the configured UFunction");
        }

        // M9b: a config carrying this process's instance id is accepted ...
        char cfg_with_instance[1400];
        sprintf_s(cfg_with_instance,
            "config_gen=2\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\n"
            "min_points=0\ninstance_id=%s\n",
            (unsigned long long)(uintptr_t)fake_fn,
            token_hex);
        write_checked_ipc(cfg_path, cfg_with_instance);
        assert(cmd_cfg(nullptr) == 0);
        // ... and a config owned by another instance is rejected WITHOUT latching.
        // v1.1.3 #7: the rejection also resets the effective enablement.
        sprintf_s(cfg_with_instance,
            "config_gen=3\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\n"
            "min_points=0\ninstance_id=DEADBEEF\n",
            (unsigned long long)(uintptr_t)fake_fn);
        write_checked_ipc(cfg_path, cfg_with_instance);
        assert(cmd_cfg(nullptr) == -1);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "last_cmd_status=foreign_config_instance",
                          "foreign config reports foreign_config_instance");
        require_stats_has(stats_buf, "restart_required=0", "foreign config does not latch");
        require_stats_has(stats_buf, "abi_ok=1", "foreign config keeps abi_ok=1");
        require_stats_has(stats_buf, "enabled=0",
                          "foreign config resets the effective enablement");

        // Restore the accepted config for the callback scenarios. LOW-14a: the
        // restored file must carry a generation that is not older than the last
        // applied one (equal or newer) AND the mandatory instance id.
        sprintf_s(cfg_with_instance,
            "config_gen=4\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\n"
            "min_points=0\ninstance_id=%s\n",
            (unsigned long long)(uintptr_t)fake_fn,
            token_hex);
        write_checked_ipc(cfg_path, cfg_with_instance);
        require_cmd_ok(cmd_cfg(nullptr), stats_path, "CmdConfigure (restore accepted config)");
        write_checked_ipc(mult_path, mult_buf);
        assert(cmd_sync(nullptr) == 0);

        uint64_t ps_items[1] = { (uint64_t)(uintptr_t)fake_ps05 };
        int32_t pts_items[1] = { 45 };
        FScriptArray ps_arr = { ps_items, 1, 4 };
        FScriptArray pts_arr = { pts_items, 1, 4 };
        FOutParmRec rec_pts = { (void*)(uintptr_t)pts_prop_addr, (uint8_t*)&pts_arr, nullptr };
        FOutParmRec rec_ps = { (void*)(uintptr_t)ps_prop_addr, (uint8_t*)&ps_arr, &rec_pts };

        MockFFrame frame;
        memset(&frame, 0, sizeof(frame));
        frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
        frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        frame.slots[4] = (uint64_t)(uintptr_t)fake_code;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_ps;

        set_gt(1);
        assert(invoke_cb(fake_hunter, &frame, nullptr) == 0);
        assert(pts_items[0] == 22);

        // M10: a matching target call increments target_matches (and v1.1.3's
        // match_epoch counts the first hook context).
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "target_matches=1", "target_matches=1");
        require_stats_has(stats_buf, "total_events=1", "total_events=1");
        require_stats_value(stats_buf, "match_epoch", "1", "match_epoch=1 after the first hook frame");

        // Unrelated worker-thread UFunction callbacks must be skipped without
        // tripping an ABI error, but must be counted as target skips (M10).
        MockFFrame other_frame;
        memset(&other_frame, 0, sizeof(other_frame));
        other_frame.slots[2] = (uint64_t)(uintptr_t)fake_code;
        other_frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        set_gt(0);
        assert(invoke_cb(fake_hunter, &other_frame, nullptr) == 0);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "abi_ok=1", "other UFunction keeps abi_ok=1");
        require_stats_has(stats_buf, "abi_errors=0", "other UFunction has abi_errors=0");
        require_stats_has(stats_buf, "restart_required=0", "other UFunction does not latch");
        require_stats_has(stats_buf, "last_skip_status=not_target_node",
                          "other UFunction reports not_target_node");
        require_stats_has(stats_buf, "target_skips=1", "target_skips=1");

        // M6: a per-call data anomaly (out-of-range points) is skipped WITHOUT
        // latching restart_required and is reported through warn counters.
        set_gt(1);
        pts_items[0] = INT32_MAX;
        assert(invoke_cb(fake_hunter, &frame, nullptr) == 0);
        assert(pts_items[0] == INT32_MAX);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "restart_required=0", "data anomaly does not latch");
        require_stats_has(stats_buf, "restart_kind=none", "data anomaly keeps restart_kind=none");
        require_stats_has(stats_buf, "warn_count=1", "data anomaly counts one warning");
        require_stats_has(stats_buf, "last_warn_status=points_out_of_range",
                          "last_warn_status=points_out_of_range");
        require_stats_has(stats_buf, "abi_ok=1", "data anomaly keeps abi_ok=1");

        // CONTRACT #9 (finding 10): CmdReenable clears the data-class warning
        // state, increments reenable_count and leaves the hook DISARMED
        // (enabled=0) - Lua must resend config + roster before ACTIVE.
        assert(cmd_reenable(nullptr) == 0);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "warn_count=0", "CmdReenable clears warn_count");
        require_stats_has(stats_buf, "last_warn_status=none", "CmdReenable clears last_warn_status");
        require_stats_has(stats_buf, "last_cmd_status=reenabled",
                          "CmdReenable reports last_cmd_status=reenabled");
        require_stats_value(stats_buf, "reenable_count", "1",
                            "CmdReenable increments reenable_count");
        require_stats_value(stats_buf, "enabled", "0", "CmdReenable leaves the hook disarmed");
        require_stats_has(stats_buf, "restart_required=0", "CmdReenable does not latch");

        // Re-arm scaling with a fresh accepted config (equal/newer generation +
        // mandatory instance id) before exercising the ABI-class failure paths.
        sprintf_s(cfg_with_instance,
            "config_gen=5\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\n"
            "min_points=0\ninstance_id=%s\n",
            (unsigned long long)(uintptr_t)fake_fn,
            token_hex);
        write_checked_ipc(cfg_path, cfg_with_instance);
        require_cmd_ok(cmd_cfg(nullptr), stats_path, "CmdConfigure (re-arm after CmdReenable)");
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_value(stats_buf, "enabled", "1", "fresh configure re-arms after CmdReenable");
        require_stats_has(stats_buf, "last_cmd_status=ok", "re-arm configure reports ok");

        // Non-GameThread callback for the target Hunter function must fail closed
        // without mutating points and must latch restart_required.
        set_gt(0);
        pts_items[0] = 45;
        assert(invoke_cb(fake_hunter, &frame, nullptr) == 0);
        assert(pts_items[0] == 45);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "abi_ok=0", "non-GT callback clears abi_ok");
        require_stats_has(stats_buf, "abi_status=non_game_thread_callback",
                          "non-GT callback reports non_game_thread_callback");
        require_stats_has(stats_buf, "restart_required=1", "non-GT callback latches restart_required");
        require_stats_has(stats_buf, "restart_kind=abi", "non-GT callback reports restart_kind=abi");
        require_stats_has(stats_buf, "enabled=0", "non-GT latch disarms enabled");

        // CmdReenable must NEVER clear an ABI-class latch.
        assert(cmd_reenable(nullptr) == -1);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "last_cmd_status=abi_latched",
                          "CmdReenable must not clear an ABI latch");
        require_stats_has(stats_buf, "restart_required=1", "ABI latch survives CmdReenable");
    } else if (mode == 2) {
        FnGetInt get_calls = (FnGetInt)GetProcAddress(hUe4ss, "MockGetRegisterCalls");
        assert(get_calls != nullptr);
        assert(cmd_ensure(nullptr) == -1);
        assert(get_calls() == 0);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "hook_registered=0", "mode2 hook_registered=0");
        require_stats_has(stats_buf, "abi_ok=0", "mode2 abi_ok=0");
        require_stats_has(stats_buf, "abi_status=unsupported_ue4ss_version",
                          "mode2 abi_status=unsupported_ue4ss_version");
    } else if (mode == 3) {
        FnGetInt get_incompat = (FnGetInt)GetProcAddress(hUe4ss, "MockGetIncompatibleCalls");
        assert(get_incompat != nullptr);
        assert(cmd_ensure(nullptr) == -1);
        assert(get_incompat() == 0); // MUST NOT call prefix-matched incompatible export!
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "hook_registered=0", "mode3 hook_registered=0");
        require_stats_has(stats_buf, "abi_ok=0", "mode3 abi_ok=0");
        require_stats_has(stats_buf, "abi_status=incompatible_pre_pls_export",
                          "mode3 abi_status=incompatible_pre_pls_export");
    } else if (mode == 4) {
        FnGetInt get_calls = (FnGetInt)GetProcAddress(hUe4ss, "MockGetRegisterCalls");
        assert(get_calls != nullptr);
        assert(cmd_ensure(nullptr) == -1);
        // The mock counts the entry into the registration export before it
        // faults; the point is that the hook reports the SEH fault instead of
        // crashing and never arms itself.
        assert(get_calls() == 1);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "hook_registered=0", "mode4 hook_registered=0");
        require_stats_has(stats_buf, "abi_ok=0", "mode4 abi_ok=0");
        require_stats_has(stats_buf, "abi_status=register_seh_fault",
                          "mode4 abi_status=register_seh_fault");
        // The registration failure is not latched: CmdEnsureHook may be retried.
        require_stats_has(stats_buf, "restart_required=0", "mode4 does not latch");
        assert(cmd_ensure(nullptr) == -1);
        assert(get_calls() == 2);
    } else if (mode == 5) {
        // M7: missing IsInGameThread export must fail registration closed.
        FnGetInt get_calls = (FnGetInt)GetProcAddress(hUe4ss, "MockGetRegisterCalls");
        assert(get_calls != nullptr);
        assert(cmd_ensure(nullptr) == -1);
        assert(get_calls() == 0);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        require_stats_has(stats_buf, "hook_registered=0", "mode5 hook_registered=0");
        require_stats_has(stats_buf, "abi_ok=0", "mode5 abi_ok=0");
        require_stats_has(stats_buf, "game_thread_guard=0", "mode5 game_thread_guard=0");
        require_stats_has(stats_buf, "abi_status=missing_is_in_game_thread_export",
                          "mode5 abi_status=missing_is_in_game_thread_export");
        require_stats_has(stats_buf, "restart_required=0", "mode5 does not latch");
    } else {
        return 3;
    }

    FreeLibrary(hHook);
    FreeLibrary(hUe4ss);
    return 0;
}
