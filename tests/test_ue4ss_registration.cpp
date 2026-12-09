#include <windows.h>
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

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

static void read_file_str(const wchar_t* path, char* buf, size_t cap) {
    FILE* f = nullptr;
    _wfopen_s(&f, path, L"r");
    assert(f != nullptr);
    size_t n = fread(buf, 1, cap - 1, f);
    buf[n] = '\0';
    fclose(f);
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

    wchar_t dll_path[MAX_PATH], cfg_path[MAX_PATH], mult_path[MAX_PATH], stats_path[MAX_PATH];
    swprintf_s(dll_path, L"%ls\\bin\\SizeScoreHook.dll", mod_dir);
    swprintf_s(cfg_path, L"%ls\\runtime\\config.cfg", mod_dir);
    swprintf_s(mult_path, L"%ls\\runtime\\multipliers.cfg", mod_dir);
    swprintf_s(stats_path, L"%ls\\runtime\\stats.txt", mod_dir);

    HMODULE hHook = LoadLibraryW(dll_path);
    assert(hHook != nullptr);

    FnLuaCmd cmd_ensure = (FnLuaCmd)GetProcAddress(hHook, "CmdEnsureHook");
    FnLuaCmd cmd_cfg = (FnLuaCmd)GetProcAddress(hHook, "CmdConfigure");
    FnLuaCmd cmd_sync = (FnLuaCmd)GetProcAddress(hHook, "CmdSyncMultipliers");
    FnLuaCmd cmd_stats = (FnLuaCmd)GetProcAddress(hHook, "CmdWriteStats");
    FnLuaCmd cmd_reenable = (FnLuaCmd)GetProcAddress(hHook, "CmdReenable");
    assert(cmd_ensure && cmd_cfg && cmd_sync && cmd_stats && cmd_reenable);

    char stats_buf[16384];

    if (mode == 1) {
        FnSetPtr set_fn = (FnSetPtr)GetProcAddress(hUe4ss, "MockSetExpectedFunction");
        FnSetInt set_gt = (FnSetInt)GetProcAddress(hUe4ss, "MockSetInGameThread");
        FnGetPtr get_ps_prop = (FnGetPtr)GetProcAddress(hUe4ss, "MockGetPsPropPtr");
        FnGetPtr get_pts_prop = (FnGetPtr)GetProcAddress(hUe4ss, "MockGetPtsPropPtr");
        FnGetInt get_calls = (FnGetInt)GetProcAddress(hUe4ss, "MockGetRegisterCalls");
        FnInvokeCb invoke_cb = (FnInvokeCb)GetProcAddress(hUe4ss, "MockInvokeRegisteredCallback");
        assert(set_fn && set_gt && get_ps_prop && get_pts_prop && get_calls && invoke_cb);

        assert(cmd_ensure(nullptr) == 0);
        assert(get_calls() == 1);
        // Second CmdEnsureHook must be idempotent and never register twice
        assert(cmd_ensure(nullptr) == 0);
        assert(get_calls() == 1);

        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "hook_registered=1") != nullptr);
        assert(strstr(stats_buf, "abi_ok=1") != nullptr);
        assert(strstr(stats_buf, "ue4ss_version=4.0.0.0") != nullptr);
        assert(strstr(stats_buf, "game_thread_guard=1") != nullptr);
        assert(strstr(stats_buf, "restart_kind=none") != nullptr);
        assert(strstr(stats_buf, "restart_required=0") != nullptr);
        // L1: toolset/CRT identity is reported.
        assert(strstr(stats_buf, "toolset=msvc") != nullptr);
        // M8/L4: build-script hash and unknown param sizes before any configure.
        assert(strstr(stats_buf, "build_script_sha256=") != nullptr);
        assert(strstr(stats_buf, "param_sizes=-1,-1") != nullptr);

        // Configure with ps_prop=0, pts_prop=0: C++ must resolve them via UE4SS.dll FindProperty!
        alignas(16) uint8_t fake_fn[0x100] = {1};
        alignas(16) uint8_t fake_hunter[64] = {2};
        alignas(16) uint8_t fake_ps05[64] = {3};
        alignas(16) uint8_t fake_code[16] = {4};
        set_fn(fake_fn);

        char cfg_buf[1024];
        sprintf_s(cfg_buf,
            "config_gen=1\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\nmin_points=0\n",
            (unsigned long long)(uintptr_t)fake_fn);
        write_checked_ipc(cfg_path, cfg_buf);
        assert(cmd_cfg(nullptr) == 0);

        char mult_buf[1024];
        sprintf_s(mult_buf,
            "mult_gen=1\nenabled=1\nround_token=1\nps=%llX|0.5000|0.5000|Hider05\n",
            (unsigned long long)(uintptr_t)fake_ps05);
        write_checked_ipc(mult_path, mult_buf);
        assert(cmd_sync(nullptr) == 0);

        // M8: the resolved FArrayProperty inner element widths (8 / 4) must be
        // verified and reported; abi_ok stays 1.
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "param_types_ok=1") != nullptr);
        assert(strstr(stats_buf, "param_sizes=8,4") != nullptr);
        assert(strstr(stats_buf, "abi_ok=1") != nullptr);

        // M9b: a config carrying this process's instance id is accepted ...
        char instance_id[64];
        assert(stats_value(stats_buf, "instance_id", instance_id, sizeof(instance_id)));
        char cfg_with_instance[1200];
        sprintf_s(cfg_with_instance,
            "config_gen=2\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\nmin_points=0\ninstance_id=%s\n",
            (unsigned long long)(uintptr_t)fake_fn,
            instance_id);
        write_checked_ipc(cfg_path, cfg_with_instance);
        assert(cmd_cfg(nullptr) == 0);
        // ... and a config owned by another instance is rejected WITHOUT latching.
        sprintf_s(cfg_with_instance,
            "config_gen=3\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\nmin_points=0\ninstance_id=DEADBEEF\n",
            (unsigned long long)(uintptr_t)fake_fn);
        write_checked_ipc(cfg_path, cfg_with_instance);
        assert(cmd_cfg(nullptr) == -1);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "last_cmd_status=foreign_config_instance") != nullptr);
        assert(strstr(stats_buf, "restart_required=0") != nullptr);
        assert(strstr(stats_buf, "abi_ok=1") != nullptr);

        // Restore the accepted config for the callback scenarios.
        write_checked_ipc(cfg_path, cfg_buf);
        assert(cmd_cfg(nullptr) == 0);
        write_checked_ipc(mult_path, mult_buf);
        assert(cmd_sync(nullptr) == 0);

        uint64_t ps_items[1] = { (uint64_t)(uintptr_t)fake_ps05 };
        int32_t pts_items[1] = { 45 };
        FScriptArray ps_arr = { ps_items, 1, 4 };
        FScriptArray pts_arr = { pts_items, 1, 4 };
        FOutParmRec rec_pts = { get_pts_prop(), (uint8_t*)&pts_arr, nullptr };
        FOutParmRec rec_ps = { get_ps_prop(), (uint8_t*)&ps_arr, &rec_pts };

        MockFFrame frame;
        memset(&frame, 0, sizeof(frame));
        frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
        frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        frame.slots[4] = (uint64_t)(uintptr_t)fake_code;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_ps;

        set_gt(1);
        assert(invoke_cb(fake_hunter, &frame, nullptr) == 0);
        assert(pts_items[0] == 22);

        // M10: a matching target call increments target_matches.
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "target_matches=1") != nullptr);
        assert(strstr(stats_buf, "total_events=1") != nullptr);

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
        assert(strstr(stats_buf, "abi_ok=1") != nullptr);
        assert(strstr(stats_buf, "abi_errors=0") != nullptr);
        assert(strstr(stats_buf, "restart_required=0") != nullptr);
        assert(strstr(stats_buf, "last_skip_status=not_target_node") != nullptr);
        assert(strstr(stats_buf, "target_skips=1") != nullptr);

        // M6: a per-call data anomaly (out-of-range points) is skipped WITHOUT
        // latching restart_required and is reported through warn counters.
        set_gt(1);
        pts_items[0] = INT32_MAX;
        assert(invoke_cb(fake_hunter, &frame, nullptr) == 0);
        assert(pts_items[0] == INT32_MAX);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "restart_required=0") != nullptr);
        assert(strstr(stats_buf, "restart_kind=none") != nullptr);
        assert(strstr(stats_buf, "warn_count=1") != nullptr);
        assert(strstr(stats_buf, "last_warn_status=points_out_of_range") != nullptr);
        assert(strstr(stats_buf, "abi_ok=1") != nullptr);
        // CmdReenable clears the data-class warning state (not an ABI latch).
        assert(cmd_reenable(nullptr) == 0);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "warn_count=0") != nullptr);
        assert(strstr(stats_buf, "last_warn_status=none") != nullptr);
        assert(strstr(stats_buf, "last_cmd_status=reenabled") != nullptr);

        // Non-GameThread callback for target Hunter function must fail closed
        // without mutating points and must latch restart_required.
        set_gt(0);
        pts_items[0] = 45;
        assert(invoke_cb(fake_hunter, &frame, nullptr) == 0);
        assert(pts_items[0] == 45);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "abi_ok=0") != nullptr);
        assert(strstr(stats_buf, "abi_status=non_game_thread_callback") != nullptr);
        assert(strstr(stats_buf, "restart_required=1") != nullptr);
        assert(strstr(stats_buf, "restart_kind=abi") != nullptr);

        // CmdReenable must NEVER clear an ABI-class latch.
        assert(cmd_reenable(nullptr) == -1);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "last_cmd_status=abi_latched") != nullptr);
        assert(strstr(stats_buf, "restart_required=1") != nullptr);
    } else if (mode == 2) {
        FnGetInt get_calls = (FnGetInt)GetProcAddress(hUe4ss, "MockGetRegisterCalls");
        assert(get_calls != nullptr);
        assert(cmd_ensure(nullptr) == -1);
        assert(get_calls() == 0);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "hook_registered=0") != nullptr);
        assert(strstr(stats_buf, "abi_ok=0") != nullptr);
        assert(strstr(stats_buf, "abi_status=unsupported_ue4ss_version") != nullptr);
    } else if (mode == 3) {
        FnGetInt get_incompat = (FnGetInt)GetProcAddress(hUe4ss, "MockGetIncompatibleCalls");
        assert(get_incompat != nullptr);
        assert(cmd_ensure(nullptr) == -1);
        assert(get_incompat() == 0); // MUST NOT call prefix-matched incompatible export!
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "hook_registered=0") != nullptr);
        assert(strstr(stats_buf, "abi_ok=0") != nullptr);
        assert(strstr(stats_buf, "abi_status=incompatible_pre_pls_export") != nullptr);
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
        assert(strstr(stats_buf, "hook_registered=0") != nullptr);
        assert(strstr(stats_buf, "abi_ok=0") != nullptr);
        assert(strstr(stats_buf, "abi_status=register_seh_fault") != nullptr);
        // The registration failure is not latched: CmdEnsureHook may be retried.
        assert(strstr(stats_buf, "restart_required=0") != nullptr);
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
        assert(strstr(stats_buf, "hook_registered=0") != nullptr);
        assert(strstr(stats_buf, "abi_ok=0") != nullptr);
        assert(strstr(stats_buf, "game_thread_guard=0") != nullptr);
        assert(strstr(stats_buf, "abi_status=missing_is_in_game_thread_export") != nullptr);
        assert(strstr(stats_buf, "restart_required=0") != nullptr);
    } else {
        return 3;
    }

    FreeLibrary(hHook);
    FreeLibrary(hUe4ss);
    return 0;
}
