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
    uint64_t slots[18]; // +0x00 .. +0x88 (q[2]=Node, q[3]=Object, q[4]=Code, q[5]=Locals, q[16]=OutParms)
};

typedef int (*FnLuaCmd)(void*);
typedef int32_t (__cdecl* FnEvalFrame)(void* ctx, void* frame_ptr, void* res);

static void write_file_utf8(const wchar_t* path, const char* content) {
    FILE* f = nullptr;
    _wfopen_s(&f, path, L"w");
    assert(f != nullptr);
    fputs(content, f);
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

    HMODULE hDll = LoadLibraryW(dll_path);
    assert(hDll != nullptr);

    FnLuaCmd cmd_cfg = (FnLuaCmd)GetProcAddress(hDll, "CmdConfigure");
    FnLuaCmd cmd_sync = (FnLuaCmd)GetProcAddress(hDll, "CmdSyncMultipliers");
    FnLuaCmd cmd_reset = (FnLuaCmd)GetProcAddress(hDll, "CmdResetStats");
    FnLuaCmd cmd_stats = (FnLuaCmd)GetProcAddress(hDll, "CmdWriteStats");
    FnEvalFrame eval_frame = (FnEvalFrame)GetProcAddress(hDll, "SizeScoreTestEvaluateFrame");
    FnEvalFrame eval_cb = (FnEvalFrame)GetProcAddress(hDll, "SizeScoreTestInvokeCallback");
    assert(cmd_cfg && cmd_sync && cmd_reset && cmd_stats && eval_frame);
    if (!eval_cb) {
        fprintf(stderr, "ERROR: SizeScoreTestInvokeCallback missing - rebuild bin/SizeScoreHook.dll with native/build.bat\n");
        FreeLibrary(hDll);
        return 3;
    }

    // Dummy aligned objects in memory (must satisfy 8-byte alignment & readable 16 bytes)
    alignas(16) uint8_t fake_hunter[64] = {1};
    alignas(16) uint8_t fake_fn[64] = {2};
    alignas(16) uint8_t fake_other_fn[64] = {3};
    alignas(16) uint8_t fake_ps_prop[64] = {4};
    alignas(16) uint8_t fake_pts_prop[64] = {5};
    alignas(16) uint8_t fake_ps05[64] = {6};
    alignas(16) uint8_t fake_ps15[64] = {7};
    alignas(16) uint8_t fake_ps17[64] = {8};
    alignas(16) uint8_t fake_code[16] = {9};

    char cfg_buf[512];
    sprintf_s(
        cfg_buf,
        "hu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=1\nrounding=carry\nmin_points=0\n",
        (unsigned long long)(uintptr_t)fake_fn,
        (unsigned long long)(uintptr_t)fake_ps_prop,
        (unsigned long long)(uintptr_t)fake_pts_prop
    );
    write_file_utf8(cfg_path, cfg_buf);
    cmd_cfg(nullptr);

    char mult_buf[512];
    sprintf_s(
        mult_buf,
        "enabled=1\nround_token=1\n"
        "ps=%llX|0.5000|0.5000|Hider05\n"
        "ps=%llX|1.5000|1.5000|Hider15\n"
        "ps=%llX|1.7000|1.7000|Hider17\n",
        (unsigned long long)(uintptr_t)fake_ps05,
        (unsigned long long)(uintptr_t)fake_ps15,
        (unsigned long long)(uintptr_t)fake_ps17
    );
    write_file_utf8(mult_path, mult_buf);
    cmd_sync(nullptr);

    // 1. OutParms path (reversed OutParm order tested by matching FProperty*!)
    uint64_t ps_items[3] = {
        (uint64_t)(uintptr_t)fake_ps05,
        (uint64_t)(uintptr_t)fake_ps15,
        (uint64_t)(uintptr_t)fake_ps17
    };
    int32_t pts_items[3] = { 45, 45, 45 };
    FScriptArray ps_arr = { ps_items, 3, 4 };
    FScriptArray pts_arr = { pts_items, 3, 4 };
    FOutParmRec rec_pts = { fake_pts_prop, (uint8_t*)&pts_arr, nullptr };
    FOutParmRec rec_ps = { fake_ps_prop, (uint8_t*)&ps_arr, &rec_pts };

    MockFFrame frame;
    memset(&frame, 0, sizeof(frame));
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[4] = (uint64_t)(uintptr_t)fake_code;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_ps;

    // Tick 1
    int32_t st = eval_frame(fake_hunter, &frame, nullptr);
    assert(st == 1);
    assert(pts_items[0] == 22);
    assert(pts_items[1] == 67);
    assert(pts_items[2] == 76);

    // Tick 2 (carry conservation)
    pts_items[0] = 45; pts_items[1] = 45; pts_items[2] = 45;
    st = eval_frame(fake_hunter, &frame, nullptr);
    assert(st == 1);
    assert(pts_items[0] == 23);
    assert(pts_items[1] == 68);
    assert(pts_items[2] == 77);

    // Verify stats.txt output
    cmd_stats(nullptr);
    char stats_buf[4096];
    read_file_str(stats_path, stats_buf, sizeof(stats_buf));
    assert(strstr(stats_buf, "total_events=6") != nullptr);
    assert(strstr(stats_buf, "total_base=270") != nullptr);
    assert(strstr(stats_buf, "total_scaled=333") != nullptr);
    assert(strstr(stats_buf, "label=Hider15") != nullptr);

    // 2. Round token change resets carry cleanly
    sprintf_s(
        mult_buf,
        "enabled=1\nround_token=2\nps=%llX|0.5000|0.5000|Hider05\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_file_utf8(mult_path, mult_buf);
    cmd_sync(nullptr);
    pts_items[0] = 45;
    ps_arr.Num = 1;
    pts_arr.Num = 1;
    st = eval_frame(fake_hunter, &frame, nullptr);
    assert(st == 1);
    assert(pts_items[0] == 22); // carry was reset cleanly

    // 3. Locals fallback path (OutParms = NULL)
    struct {
        FScriptArray ps;
        FScriptArray pts;
    } locals_buf;
    pts_items[0] = 45;
    locals_buf.ps = { ps_items, 1, 4 };
    locals_buf.pts = { pts_items, 1, 4 };
    frame.slots[5] = (uint64_t)(uintptr_t)&locals_buf;
    frame.slots[16] = 0;
    st = eval_frame(fake_hunter, &frame, nullptr);
    assert(st == 1);
    assert(pts_items[0] == 23); // carry 0.5 + 22.5 = 23

    // 4. Other UFunction skips cleanly
    pts_items[0] = 45;
    frame.slots[2] = (uint64_t)(uintptr_t)fake_other_fn;
    st = eval_frame(fake_hunter, &frame, nullptr);
    assert(st == 0);
    assert(pts_items[0] == 45);

    // 5. ABI safety: FFrame::Object mismatch auto-disables and refuses mutation
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_ps05; // wrong ctx!
    pts_items[0] = 45;
    st = eval_frame(fake_hunter, &frame, nullptr);
    assert(st == -2); // FRAME_STATUS_ERR_OBJECT_MISMATCH
    assert(pts_items[0] == 45);
    cmd_stats(nullptr);
    read_file_str(stats_path, stats_buf, sizeof(stats_buf));
    assert(strstr(stats_buf, "abi_ok=0") != nullptr);
    assert(strstr(stats_buf, "abi_errors=1") != nullptr);
    assert(strstr(stats_buf, "abi_status=fframe_object_mismatch") != nullptr);

    // 6. ABI safety: Unreadable OutParms pointer handled cleanly with no crash
    cmd_cfg(nullptr); // re-enable
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[16] = 0x1234ULL; // invalid low pointer!
    st = eval_frame(fake_hunter, &frame, nullptr);
    assert(st == -3); // FRAME_STATUS_ERR_OUTPARMS_MEM
    assert(pts_items[0] == 45);

    // 7. ABI safety: Unaligned bad PlayerState pointer rejected cleanly
    cmd_cfg(nullptr);
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_ps;
    ps_items[0] = 0xDEADBEEFULL;
    st = eval_frame(fake_hunter, &frame, nullptr);
    assert(st == -6); // FRAME_STATUS_ERR_BAD_PS_PTR
    assert(pts_items[0] == 45);

    // 8. REAL callback path: production scales through OnPreProcessLocalScript
    //    (FFrame& reference binding). SizeScoreTestEvaluateFrame bypasses it,
    //    so this scenario closes that coverage gap.
    cmd_cfg(nullptr); // re-enable after the ABI fault in scenario 7
    sprintf_s(
        mult_buf,
        "enabled=1\nround_token=3\n"
        "ps=%llX|0.5000|0.5000|Hider05\n"
        "ps=%llX|1.5000|1.5000|Hider15\n"
        "ps=%llX|1.7000|1.7000|Hider17\n",
        (unsigned long long)(uintptr_t)fake_ps05,
        (unsigned long long)(uintptr_t)fake_ps15,
        (unsigned long long)(uintptr_t)fake_ps17
    );
    write_file_utf8(mult_path, mult_buf);
    cmd_sync(nullptr);

    ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
    ps_items[1] = (uint64_t)(uintptr_t)fake_ps15;
    ps_items[2] = (uint64_t)(uintptr_t)fake_ps17;
    ps_arr.Num = 3; ps_arr.Max = 4;
    pts_arr.Num = 3; pts_arr.Max = 4;
    pts_items[0] = 45; pts_items[1] = 45; pts_items[2] = 45;
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_ps;
    st = eval_cb(fake_hunter, &frame, nullptr);
    assert(st == 1); // FRAME_STATUS_OK
    assert(pts_items[0] == 22);
    assert(pts_items[1] == 67);
    assert(pts_items[2] == 76);

    frame.slots[2] = 0;
    assert(eval_cb(fake_hunter, &frame, nullptr) == 0); // FRAME_STATUS_SKIP
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    ps_arr.Num = 0; pts_arr.Num = 0;
    assert(eval_cb(fake_hunter, &frame, nullptr) == 2); // FRAME_STATUS_OK_EMPTY
    frame.slots[16] = 0x1234ULL;
    assert(eval_cb(fake_hunter, &frame, nullptr) == -3); // FRAME_STATUS_ERR_OUTPARMS_MEM
    assert(pts_items[0] == 22 && pts_items[1] == 67 && pts_items[2] == 76);

    cmd_reset(nullptr);
    FreeLibrary(hDll);
    printf("Native hook C++ checks PASSED (8 scenarios)\n");
    return 0;
}
