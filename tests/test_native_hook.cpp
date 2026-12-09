#include <windows.h>
#include <assert.h>
#include <limits.h>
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
    uint64_t slots[18]; // +0x00 .. +0x88 (q[2]=Node, q[3]=Object, q[4]=Code, q[5]=Locals, q[16]=OutParms)
};

typedef int (*FnLuaCmd)(void*);
typedef int32_t (__cdecl* FnEvalFrame)(void* ctx, void* frame_ptr, void* res);
typedef const char* (__cdecl* FnGetSha)();

struct DllApi {
    HMODULE hDll;
    FnLuaCmd cfg;
    FnLuaCmd sync;
    FnLuaCmd reset;
    FnLuaCmd stats;
    FnLuaCmd disable;
    FnLuaCmd ensure;
    FnEvalFrame eval_frame;
    FnEvalFrame eval_cb;
    FnGetSha get_sha;
};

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

static void write_file_utf8(const wchar_t* path, const char* content) {
    FILE* f = nullptr;
    _wfopen_s(&f, path, L"w");
    assert(f != nullptr);
    fputs(content, f);
    fclose(f);
}

static void write_checked_ipc(const wchar_t* path, const char* body_without_checksum) {
    uint32_t cs = fnv1a_text_lines(body_without_checksum);
    char full[4096];
    sprintf_s(full, "%schecksum=%08x\n", body_without_checksum, cs);
    write_file_utf8(path, full);
}

static void read_file_str(const wchar_t* path, char* buf, size_t cap) {
    FILE* f = nullptr;
    _wfopen_s(&f, path, L"r");
    assert(f != nullptr);
    size_t n = fread(buf, 1, cap - 1, f);
    buf[n] = '\0';
    fclose(f);
}

static DllApi load_dll(const wchar_t* dll_path) {
    DllApi api = {};
    api.hDll = LoadLibraryW(dll_path);
    assert(api.hDll != nullptr);
    api.cfg = (FnLuaCmd)GetProcAddress(api.hDll, "CmdConfigure");
    api.sync = (FnLuaCmd)GetProcAddress(api.hDll, "CmdSyncMultipliers");
    api.reset = (FnLuaCmd)GetProcAddress(api.hDll, "CmdResetStats");
    api.stats = (FnLuaCmd)GetProcAddress(api.hDll, "CmdWriteStats");
    api.disable = (FnLuaCmd)GetProcAddress(api.hDll, "CmdDisable");
    api.ensure = (FnLuaCmd)GetProcAddress(api.hDll, "CmdEnsureHook");
    api.eval_frame = (FnEvalFrame)GetProcAddress(api.hDll, "SizeScoreTestEvaluateFrame");
    api.eval_cb = (FnEvalFrame)GetProcAddress(api.hDll, "SizeScoreTestInvokeCallback");
    api.get_sha = (FnGetSha)GetProcAddress(api.hDll, "SizeScoreGetSourceSha256");
    assert(api.cfg && api.sync && api.reset && api.stats && api.disable && api.ensure && api.eval_frame && api.eval_cb && api.get_sha);
    return api;
}

static void unload_dll(DllApi& api) {
    if (api.hDll) {
        FreeLibrary(api.hDll);
        api.hDll = nullptr;
    }
}

struct StressCtx {
    DllApi* api;
    const wchar_t* cfg_path;
    const wchar_t* mult_path;
    void* fake_fn;
    void* fake_ps_prop;
    void* fake_pts_prop;
    void* fake_ps05;
    volatile LONG stop_flag;
    volatile LONG failures;
};

static DWORD WINAPI stress_config_thread(LPVOID param) {
    StressCtx* sc = (StressCtx*)param;
    uint64_t gen = 100;
    while (InterlockedCompareExchange(&sc->stop_flag, 0, 0) == 0) {
        gen++;
        char cfg_buf[512];
        sprintf_s(
            cfg_buf,
            "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=1\nrounding=floor\nmin_points=0\n",
            (unsigned long long)gen,
            (unsigned long long)(uintptr_t)sc->fake_fn,
            (unsigned long long)(uintptr_t)sc->fake_ps_prop,
            (unsigned long long)(uintptr_t)sc->fake_pts_prop
        );
        write_checked_ipc(sc->cfg_path, cfg_buf);
        if (sc->api->cfg(nullptr) != 0) {
            InterlockedIncrement(&sc->failures);
        }

        char mult_buf[512];
        sprintf_s(
            mult_buf,
            "mult_gen=%llu\nenabled=1\nround_token=10\nps=%llX|%.4f|%.4f|HiderStress\n",
            (unsigned long long)gen,
            (unsigned long long)(uintptr_t)sc->fake_ps05,
            (gen % 2 == 0) ? 0.5000 : 2.0000,
            (gen % 2 == 0) ? 0.5000 : 2.0000
        );
        write_checked_ipc(sc->mult_path, mult_buf);
        if (sc->api->sync(nullptr) != 0) {
            InterlockedIncrement(&sc->failures);
        }
    }
    return 0;
}

int wmain(int argc, wchar_t** argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: test_native_hook.exe <temp_mod_dir>\n");
        return 2;
    }

    const wchar_t* mod_dir = argv[1];
    wchar_t dll_path[MAX_PATH], cfg_path[MAX_PATH], mult_path[MAX_PATH], stats_path[MAX_PATH];
    swprintf_s(dll_path, L"%ls\\bin\\SizeScoreHook.dll", mod_dir);
    swprintf_s(cfg_path, L"%ls\\runtime\\config.cfg", mod_dir);
    swprintf_s(mult_path, L"%ls\\runtime\\multipliers.cfg", mod_dir);
    swprintf_s(stats_path, L"%ls\\runtime\\stats.txt", mod_dir);

    DllApi api = load_dll(dll_path);
    assert(strlen(api.get_sha()) == 64);

    alignas(16) uint8_t fake_hunter[64] = {1};
    alignas(16) uint8_t fake_fn[64] = {2};
    alignas(16) uint8_t fake_other_fn[64] = {3};
    alignas(16) uint8_t fake_ps_prop[64] = {4};
    alignas(16) uint8_t fake_pts_prop[64] = {5};
    alignas(16) uint8_t fake_decoy_prop1[64] = {10};
    alignas(16) uint8_t fake_decoy_prop2[64] = {11};
    alignas(16) uint8_t fake_decoy_prop3[64] = {12};
    alignas(16) uint8_t fake_ps05[64] = {6};
    alignas(16) uint8_t fake_ps15[64] = {7};
    alignas(16) uint8_t fake_ps17[64] = {8};
    alignas(16) uint8_t fake_code[16] = {9};

    char cfg_buf[512];
    char mult_buf[512];
    char stats_buf[8192];

    auto configure_default = [&](DllApi& target, uint64_t gen) {
        sprintf_s(
            cfg_buf,
            "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=1\nrounding=carry\nmin_points=0\n",
            (unsigned long long)gen,
            (unsigned long long)(uintptr_t)fake_fn,
            (unsigned long long)(uintptr_t)fake_ps_prop,
            (unsigned long long)(uintptr_t)fake_pts_prop
        );
        write_checked_ipc(cfg_path, cfg_buf);
        assert(target.cfg(nullptr) == 0);
    };

    configure_default(api, 1);
    sprintf_s(
        mult_buf,
        "mult_gen=1\nenabled=1\nround_token=1\n"
        "ps=%llX|0.5000|0.5000|Hider05\n"
        "ps=%llX|1.5000|1.5000|Hider15\n"
        "ps=%llX|1.7000|1.7000|Hider17\n",
        (unsigned long long)(uintptr_t)fake_ps05,
        (unsigned long long)(uintptr_t)fake_ps15,
        (unsigned long long)(uintptr_t)fake_ps17
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);

    // 1. OutParms path with EXTRA and REORDERED OutParms matched strictly by FProperty*
    uint64_t ps_items[3] = {
        (uint64_t)(uintptr_t)fake_ps05,
        (uint64_t)(uintptr_t)fake_ps15,
        (uint64_t)(uintptr_t)fake_ps17
    };
    int32_t pts_items[3] = { 45, 45, 45 };
    int32_t decoy_items[3] = { 999, 888, 777 };
    FScriptArray ps_arr = { ps_items, 3, 4 };
    FScriptArray pts_arr = { pts_items, 3, 4 };
    FScriptArray decoy_arr = { decoy_items, 3, 4 };
    FOutParmRec rec_decoy_after = { fake_decoy_prop3, (uint8_t*)&decoy_arr, nullptr };
    FOutParmRec rec_ps = { fake_ps_prop, (uint8_t*)&ps_arr, &rec_decoy_after };
    FOutParmRec rec_decoy_mid = { fake_decoy_prop2, (uint8_t*)&decoy_arr, &rec_ps };
    FOutParmRec rec_pts = { fake_pts_prop, (uint8_t*)&pts_arr, &rec_decoy_mid };
    FOutParmRec rec_decoy_before = { fake_decoy_prop1, (uint8_t*)&decoy_arr, &rec_pts };

    MockFFrame frame;
    memset(&frame, 0, sizeof(frame));
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[4] = (uint64_t)(uintptr_t)fake_code;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;

    int32_t st = api.eval_frame(fake_hunter, &frame, nullptr);
    assert(st == 1);
    assert(pts_items[0] == 22 && pts_items[1] == 67 && pts_items[2] == 76);
    assert(decoy_items[0] == 999 && decoy_items[1] == 888 && decoy_items[2] == 777);

    pts_items[0] = 45; pts_items[1] = 45; pts_items[2] = 45;
    st = api.eval_frame(fake_hunter, &frame, nullptr);
    assert(st == 1);
    assert(pts_items[0] == 23 && pts_items[1] == 68 && pts_items[2] == 77);

    assert(api.stats(nullptr) == 0);
    read_file_str(stats_path, stats_buf, sizeof(stats_buf));
    assert(strstr(stats_buf, "total_events=6") != nullptr);
    assert(strstr(stats_buf, "total_base=270") != nullptr);
    assert(strstr(stats_buf, "total_scaled=333") != nullptr);
    assert(strstr(stats_buf, "outparam_mode=1") != nullptr);
    assert(strstr(stats_buf, "last_cmd_status=ok") != nullptr);
    assert(strstr(stats_buf, "checksum=") != nullptr);

    // 2. Round token change resets carry cleanly
    sprintf_s(
        mult_buf,
        "mult_gen=2\nenabled=1\nround_token=2\nps=%llX|0.5000|0.5000|Hider05\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);
    pts_items[0] = 45;
    ps_arr.Num = 1;
    pts_arr.Num = 1;
    st = api.eval_frame(fake_hunter, &frame, nullptr);
    assert(st == 1);
    assert(pts_items[0] == 22);

    // 3. Locals path: fails closed without verified offsets, succeeds with verified offsets
    struct {
        FScriptArray ps;
        FScriptArray pts;
    } locals_buf;
    pts_items[0] = 45;
    locals_buf.ps = { ps_items, 1, 4 };
    locals_buf.pts = { pts_items, 1, 4 };
    frame.slots[5] = (uint64_t)(uintptr_t)&locals_buf;
    frame.slots[16] = 0;

    // Without ps_offset/pts_offset -> fail closed (-3) and latch restart_required
    st = api.eval_frame(fake_hunter, &frame, nullptr);
    assert(st == -3);
    assert(pts_items[0] == 45);
    unload_dll(api);

    // Reload and configure explicit verified offsets
    api = load_dll(dll_path);
    sprintf_s(
        cfg_buf,
        "config_gen=1\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nps_offset=0\npts_offset=16\nenabled=1\nrounding=carry\nmin_points=0\n",
        (unsigned long long)(uintptr_t)fake_fn,
        (unsigned long long)(uintptr_t)fake_ps_prop,
        (unsigned long long)(uintptr_t)fake_pts_prop
    );
    write_checked_ipc(cfg_path, cfg_buf);
    assert(api.cfg(nullptr) == 0);
    sprintf_s(
        mult_buf,
        "mult_gen=1\nenabled=1\nround_token=2\nps=%llX|0.5000|0.5000|Hider05\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);
    st = api.eval_frame(fake_hunter, &frame, nullptr);
    assert(st == 1);
    assert(pts_items[0] == 22);

    // 4. Other UFunction skips cleanly
    pts_items[0] = 45;
    frame.slots[2] = (uint64_t)(uintptr_t)fake_other_fn;
    st = api.eval_frame(fake_hunter, &frame, nullptr);
    assert(st == 0);
    assert(pts_items[0] == 45);

    // 5. ABI safety: FFrame::Object mismatch auto-disables and latches restart_required
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_ps05;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    pts_items[0] = 45;
    st = api.eval_frame(fake_hunter, &frame, nullptr);
    assert(st == -2);
    assert(pts_items[0] == 45);
    assert(api.stats(nullptr) == 0);
    read_file_str(stats_path, stats_buf, sizeof(stats_buf));
    assert(strstr(stats_buf, "abi_ok=0") != nullptr);
    assert(strstr(stats_buf, "abi_errors=1") != nullptr);
    assert(strstr(stats_buf, "restart_required=1") != nullptr);
    assert(strstr(stats_buf, "abi_status=fframe_object_mismatch") != nullptr);
    // Attempting CmdConfigure after ABI fault must fail closed
    assert(api.cfg(nullptr) == -1);
    unload_dll(api);

    // 6. Unreadable OutParms pointer handled cleanly with no crash
    api = load_dll(dll_path);
    configure_default(api, 1);
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[16] = 0x1234ULL;
    st = api.eval_frame(fake_hunter, &frame, nullptr);
    assert(st == -3);
    assert(pts_items[0] == 45);
    unload_dll(api);

    // 7. Unaligned bad PlayerState pointer rejected cleanly
    api = load_dll(dll_path);
    configure_default(api, 1);
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    ps_items[0] = 0xDEADBEEFULL;
    st = api.eval_frame(fake_hunter, &frame, nullptr);
    assert(st == -6);
    assert(pts_items[0] == 45);
    unload_dll(api);

    // 8. REAL callback path: SizeScoreTestInvokeCallback (FFrame& reference binding)
    api = load_dll(dll_path);
    configure_default(api, 1);
    sprintf_s(
        mult_buf,
        "mult_gen=1\nenabled=1\nround_token=3\n"
        "ps=%llX|0.5000|0.5000|Hider05\n"
        "ps=%llX|1.5000|1.5000|Hider15\n"
        "ps=%llX|1.7000|1.7000|Hider17\n",
        (unsigned long long)(uintptr_t)fake_ps05,
        (unsigned long long)(uintptr_t)fake_ps15,
        (unsigned long long)(uintptr_t)fake_ps17
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);

    ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
    ps_items[1] = (uint64_t)(uintptr_t)fake_ps15;
    ps_items[2] = (uint64_t)(uintptr_t)fake_ps17;
    ps_arr.Num = 3; ps_arr.Max = 4;
    pts_arr.Num = 3; pts_arr.Max = 4;
    pts_items[0] = 45; pts_items[1] = 45; pts_items[2] = 45;
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    st = api.eval_cb(fake_hunter, &frame, nullptr);
    assert(st == 1);
    assert(pts_items[0] == 22 && pts_items[1] == 67 && pts_items[2] == 76);

    frame.slots[2] = 0;
    assert(api.eval_cb(fake_hunter, &frame, nullptr) == 0);
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    ps_arr.Num = 0; pts_arr.Num = 0;
    assert(api.eval_cb(fake_hunter, &frame, nullptr) == 2);
    frame.slots[16] = 0x1234ULL;
    assert(api.eval_cb(fake_hunter, &frame, nullptr) == -3);
    assert(pts_items[0] == 22 && pts_items[1] == 67 && pts_items[2] == 76);
    unload_dll(api);

    // 9. Point overflow / UB prevention & valid large multiplier boundary
    // 9a: Valid max boundary 1,000,000 * 100.0 = 100,000,000 (fits cleanly in int32_t)
    api = load_dll(dll_path);
    configure_default(api, 1);
    sprintf_s(
        mult_buf,
        "mult_gen=1\nenabled=1\nround_token=4\nps=%llX|100.0000|100.0000|Giant\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);
    ps_arr.Num = 1; pts_arr.Num = 1;
    ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
    pts_items[0] = 1000000;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    assert(api.eval_frame(fake_hunter, &frame, nullptr) == 1);
    assert(pts_items[0] == 100000000);

    // 9b: INT32_MAX rejected cleanly without UB or mutation
    pts_items[0] = INT32_MAX;
    assert(api.eval_frame(fake_hunter, &frame, nullptr) == -8);
    assert(pts_items[0] == INT32_MAX);
    unload_dll(api);

    // 9c: MAX_BASE_POINTS + 1 rejected
    api = load_dll(dll_path);
    configure_default(api, 1);
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);
    pts_items[0] = 1000001;
    assert(api.eval_frame(fake_hunter, &frame, nullptr) == -8);
    assert(pts_items[0] == 1000001);
    unload_dll(api);

    // 9d: Malformed negative point INT32_MIN rejected
    api = load_dll(dll_path);
    configure_default(api, 1);
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);
    pts_items[0] = INT32_MIN;
    assert(api.eval_frame(fake_hunter, &frame, nullptr) == -8);
    assert(pts_items[0] == INT32_MIN);
    unload_dll(api);

    // 10. Missing / unmatched FProperty* identity fails closed
    api = load_dll(dll_path);
    sprintf_s(
        cfg_buf,
        "config_gen=1\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\nmin_points=0\n",
        (unsigned long long)(uintptr_t)fake_fn
    );
    write_checked_ipc(cfg_path, cfg_buf);
    assert(api.cfg(nullptr) == -1);
    assert(api.stats(nullptr) == 0);
    read_file_str(stats_path, stats_buf, sizeof(stats_buf));
    assert(strstr(stats_buf, "last_cmd_status=missing_prop_identity") != nullptr);
    assert(strstr(stats_buf, "enabled=0") != nullptr);

    // Valid config, but OutParms has wrong/unrelated FProperty* -> returns -9 without touching arrays
    configure_default(api, 2);
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);
    FOutParmRec rec_bad2 = { fake_decoy_prop2, (uint8_t*)&pts_arr, nullptr };
    FOutParmRec rec_bad1 = { fake_decoy_prop1, (uint8_t*)&ps_arr, &rec_bad2 };
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_bad1;
    pts_items[0] = 45;
    assert(api.eval_frame(fake_hunter, &frame, nullptr) == -9);
    assert(pts_items[0] == 45);
    unload_dll(api);

    // 11. IPC error paths preserve prior valid state and return nonzero errors
    api = load_dll(dll_path);
    configure_default(api, 1);
    sprintf_s(
        mult_buf,
        "mult_gen=1\nenabled=1\nround_token=5\nps=%llX|0.5000|0.5000|Good\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);

    // Corrupt config checksum -> rejected, prior config remains active
    write_file_utf8(cfg_path,
        "config_gen=2\nhu_fn=12345\nps_prop=0\npts_prop=0\nenabled=0\nrounding=carry\nmin_points=0\nchecksum=deadbeef\n");
    assert(api.cfg(nullptr) == -1);
    assert(api.stats(nullptr) == 0);
    read_file_str(stats_path, stats_buf, sizeof(stats_buf));
    assert(strstr(stats_buf, "last_cmd_status=config_checksum_mismatch") != nullptr);
    assert(strstr(stats_buf, "config_gen=1") != nullptr);

    // Malformed multiplier row -> rejected, prior multiplier remains active
    write_file_utf8(mult_path,
        "mult_gen=2\nenabled=1\nround_token=5\nps=NOT_HEX|0.5|0.5|Bad\n");
    assert(api.sync(nullptr) == -1);
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    pts_items[0] = 45;
    assert(api.eval_frame(fake_hunter, &frame, nullptr) == 1);
    assert(pts_items[0] == 22);

    // Unwritable stats.txt (directory collision) -> CmdWriteStats returns -1
    DeleteFileW(stats_path);
    assert(CreateDirectoryW(stats_path, nullptr) != 0);
    assert(api.stats(nullptr) == -1);
    RemoveDirectoryW(stats_path);
    assert(api.stats(nullptr) == 0);
    unload_dll(api);

    // 12. CmdDisable latches restart_required=1 and blocks re-arming via CmdConfigure
    api = load_dll(dll_path);
    configure_default(api, 1);
    assert(api.disable(nullptr) == 0);
    assert(api.stats(nullptr) == 0);
    read_file_str(stats_path, stats_buf, sizeof(stats_buf));
    assert(strstr(stats_buf, "abi_ok=0") != nullptr);
    assert(strstr(stats_buf, "abi_status=disabled_by_lua") != nullptr);
    assert(strstr(stats_buf, "restart_required=1") != nullptr);
    assert(strstr(stats_buf, "enabled=0") != nullptr);
    assert(api.cfg(nullptr) == -1);
    assert(api.stats(nullptr) == 0);
    read_file_str(stats_path, stats_buf, sizeof(stats_buf));
    assert(strstr(stats_buf, "last_cmd_status=restart_required") != nullptr);
    assert(strstr(stats_buf, "enabled=0") != nullptr);
    unload_dll(api);

    // 13. Concurrent reload + callback stress test (data-race / torn config protection)
    api = load_dll(dll_path);
    configure_default(api, 1);
    sprintf_s(
        mult_buf,
        "mult_gen=1\nenabled=1\nround_token=10\nps=%llX|0.5000|0.5000|HiderStress\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(api.sync(nullptr) == 0);

    StressCtx sctx = {};
    sctx.api = &api;
    sctx.cfg_path = cfg_path;
    sctx.mult_path = mult_path;
    sctx.fake_fn = fake_fn;
    sctx.fake_ps_prop = fake_ps_prop;
    sctx.fake_pts_prop = fake_pts_prop;
    sctx.fake_ps05 = fake_ps05;
    sctx.stop_flag = 0;
    sctx.failures = 0;

    HANDLE hThread = CreateThread(nullptr, 0, stress_config_thread, &sctx, 0, nullptr);
    assert(hThread != nullptr);

    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    for (int iter = 0; iter < 1500; iter++) {
        pts_items[0] = 40;
        int32_t cst = api.eval_cb(fake_hunter, &frame, nullptr);
        assert(cst == 1);
        // Must strictly match either 0.5x (20) or 2.0x (80), never torn/garbage
        assert(pts_items[0] == 20 || pts_items[0] == 80);
    }
    InterlockedExchange(&sctx.stop_flag, 1);
    WaitForSingleObject(hThread, 5000);
    CloseHandle(hThread);
    assert(sctx.failures == 0);
    assert(api.stats(nullptr) == 0);
    read_file_str(stats_path, stats_buf, sizeof(stats_buf));
    assert(strstr(stats_buf, "abi_errors=0") != nullptr);
    assert(strstr(stats_buf, "restart_required=0") != nullptr);

    api.reset(nullptr);
    unload_dll(api);
    printf("Native hook C++ checks PASSED (13 scenarios)\n");
    return 0;
}
