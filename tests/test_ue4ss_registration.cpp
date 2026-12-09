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

int wmain(int argc, wchar_t** argv) {
    if (argc < 4) {
        fprintf(stderr, "Usage: test_ue4ss_registration.exe <mode:1|2|3|4> <mock_ue4ss_dll> <mod_dir>\n");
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
    assert(cmd_ensure && cmd_cfg && cmd_sync && cmd_stats);

    char stats_buf[8192];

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

        // Configure with ps_prop=0, pts_prop=0: C++ must resolve them via UE4SS.dll FindProperty!
        alignas(16) uint8_t fake_fn[0x100] = {1};
        alignas(16) uint8_t fake_hunter[64] = {2};
        alignas(16) uint8_t fake_ps05[64] = {3};
        alignas(16) uint8_t fake_code[16] = {4};
        set_fn(fake_fn);

        char cfg_buf[512];
        sprintf_s(cfg_buf,
            "config_gen=1\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\nmin_points=0\n",
            (unsigned long long)(uintptr_t)fake_fn);
        write_checked_ipc(cfg_path, cfg_buf);
        assert(cmd_cfg(nullptr) == 0);

        char mult_buf[512];
        sprintf_s(mult_buf,
            "mult_gen=1\nenabled=1\nround_token=1\nps=%llX|0.5000|0.5000|Hider05\n",
            (unsigned long long)(uintptr_t)fake_ps05);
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

        // Unrelated worker-thread UFunction callbacks must be skipped without tripping ABI error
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

        // Non-GameThread callback for target Hunter function must fail closed without mutating points
        set_gt(0);
        pts_items[0] = 45;
        assert(invoke_cb(fake_hunter, &frame, nullptr) == 0);
        assert(pts_items[0] == 45);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "abi_ok=0") != nullptr);
        assert(strstr(stats_buf, "abi_status=non_game_thread_callback") != nullptr);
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
        assert(cmd_ensure(nullptr) == -1);
        assert(cmd_stats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
        assert(strstr(stats_buf, "hook_registered=0") != nullptr);
        assert(strstr(stats_buf, "abi_ok=0") != nullptr);
        assert(strstr(stats_buf, "abi_status=register_seh_fault") != nullptr);
    } else {
        return 3;
    }

    FreeLibrary(hHook);
    FreeLibrary(hUe4ss);
    return 0;
}
