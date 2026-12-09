// Native hook test harness.
//
// L7: the production DLL (Mod\SizeScoreMod\bin\SizeScoreHook.dll) no longer
// exports the SizeScoreTest* helpers. This test therefore compiles the hook
// source into the test executable under SIZESCORE_TEST_EXPORTS, which is the
// documented way to reach the internal frame evaluator, and ADDITIONALLY loads
// the shipped production DLL to assert the exported ABI surface and to smoke
// test stats.txt writing from a real DLL host.
//
// Run: test_native_hook.exe <temp_mod_dir>
//      <temp_mod_dir>\bin\SizeScoreHook.dll must contain the production DLL.
#define SIZESCORE_TEST_EXPORTS 1
#pragma comment(lib, "version.lib")

#include "../native/SizeScoreHook.cpp"

#include <assert.h>
#include <locale.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

struct MockFFrame {
    uint64_t slots[18]; // +0x00 .. +0x88 (q[2]=Node, q[3]=Object, q[4]=Code, q[5]=Locals, q[16]=OutParms)
};

typedef const char* (__cdecl* FnGetSha)();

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
    char full[8192];
    int written = _snprintf_s(full, sizeof(full), _TRUNCATE, "%schecksum=%08x\n", body_without_checksum, cs);
    assert(written >= 0);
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

static int64_t stats_int(const char* stats, const char* key) {
    char value[64];
    if (!stats_value(stats, key, value, sizeof(value))) return -1;
    return _strtoi64(value, nullptr, 10);
}

// Fills `storage` with a fake UE 5.6 shipping-layout FArrayProperty whose Inner
// FProperty declares `inner_element_size`. Used to exercise M8 verification.
static void init_fake_array_property(uint8_t* storage, size_t storage_size, uint8_t* inner_storage,
                                     int32_t inner_element_size) {
    memset(storage, 0, storage_size);
    memset(inner_storage, 0, 0x48);
    *(void**)(storage + FPROP_OFF_CLASS_PRIVATE) = (void*)storage;
    *(int32_t*)(storage + FPROP_OFF_ELEMENT_SIZE) = FPROP_ARRAY_ELEMENT_SIZE;
    *(void**)(storage + FPROP_OFF_ARRAY_INNER_SHIPPING) = (void*)inner_storage;
    *(void**)(inner_storage + FPROP_OFF_CLASS_PRIVATE) = (void*)inner_storage;
    *(int32_t*)(inner_storage + FPROP_OFF_ELEMENT_SIZE) = inner_element_size;
}

int wmain(int argc, wchar_t** argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: test_native_hook.exe <temp_mod_dir>\n");
        return 2;
    }

    const wchar_t* mod_dir = argv[1];
    wchar_t dll_path[MAX_PATH], prod_dll_path[MAX_PATH], prod_dir[MAX_PATH];
    wchar_t cfg_path[MAX_PATH], mult_path[MAX_PATH], stats_path[MAX_PATH];
    _snwprintf_s(dll_path, MAX_PATH, _TRUNCATE, L"%ls\\bin\\SizeScoreHook.dll", mod_dir);
    _snwprintf_s(prod_dir, MAX_PATH, _TRUNCATE, L"%ls\\prod", mod_dir);
    _snwprintf_s(prod_dll_path, MAX_PATH, _TRUNCATE, L"%ls\\bin\\SizeScoreHook.dll", prod_dir);
    _snwprintf_s(cfg_path, MAX_PATH, _TRUNCATE, L"%ls\\runtime\\config.cfg", mod_dir);
    _snwprintf_s(mult_path, MAX_PATH, _TRUNCATE, L"%ls\\runtime\\multipliers.cfg", mod_dir);
    _snwprintf_s(stats_path, MAX_PATH, _TRUNCATE, L"%ls\\runtime\\stats.txt", mod_dir);

    // ---- In-process host setup -------------------------------------------------
    CmdTestSetModRoot(mod_dir);
    CmdTestSetGameThreadGuard(1);

    alignas(16) uint8_t fake_hunter[64] = {1};
    alignas(16) uint8_t fake_fn[64] = {2};
    alignas(16) uint8_t fake_other_fn[64] = {3};
    alignas(16) uint8_t fake_ps_prop[0x90] = {4};
    alignas(16) uint8_t fake_pts_prop[0x90] = {5};
    alignas(16) uint8_t fake_ps_prop_inner[0x48] = {6};
    alignas(16) uint8_t fake_pts_prop_inner[0x48] = {7};
    alignas(16) uint8_t fake_decoy_prop1[64] = {10};
    alignas(16) uint8_t fake_decoy_prop2[64] = {11};
    alignas(16) uint8_t fake_decoy_prop3[64] = {12};
    alignas(16) uint8_t fake_ps05[64] = {6};
    alignas(16) uint8_t fake_ps15[64] = {7};
    alignas(16) uint8_t fake_ps17[64] = {8};
    alignas(16) uint8_t fake_code[16] = {9};
    init_fake_array_property(fake_ps_prop, sizeof(fake_ps_prop), fake_ps_prop_inner, EXPECTED_PS_ELEMENT_SIZE);
    init_fake_array_property(fake_pts_prop, sizeof(fake_pts_prop), fake_pts_prop_inner, EXPECTED_PTS_ELEMENT_SIZE);

    char cfg_buf[1024];
    char mult_buf[1024];
    char stats_buf[16384];

    auto configure_default = [&](uint64_t gen) {
        _snprintf_s(
            cfg_buf,
            sizeof(cfg_buf),
            _TRUNCATE,
            "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=1\nrounding=carry\nmin_points=0\n",
            (unsigned long long)gen,
            (unsigned long long)(uintptr_t)fake_fn,
            (unsigned long long)(uintptr_t)fake_ps_prop,
            (unsigned long long)(uintptr_t)fake_pts_prop
        );
        write_checked_ipc(cfg_path, cfg_buf);
        assert(CmdConfigure(nullptr) == 0);
    };

    auto write_stats_and_read = [&]() {
        assert(CmdWriteStats(nullptr) == 0);
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
    };

    configure_default(1);
    _snprintf_s(
        mult_buf,
        sizeof(mult_buf),
        _TRUNCATE,
        "mult_gen=1\nenabled=1\nround_token=1\n"
        "ps=%llX|0.5000|0.5000|Hider05\n"
        "ps=%llX|1.5000|1.5000|Hider15\n"
        "ps=%llX|1.7000|1.7000|Hider17\n",
        (unsigned long long)(uintptr_t)fake_ps05,
        (unsigned long long)(uintptr_t)fake_ps15,
        (unsigned long long)(uintptr_t)fake_ps17
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);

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

    int32_t st = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
    assert(st == FRAME_STATUS_OK);
    assert(pts_items[0] == 22 && pts_items[1] == 67 && pts_items[2] == 76);
    assert(decoy_items[0] == 999 && decoy_items[1] == 888 && decoy_items[2] == 777);

    pts_items[0] = 45; pts_items[1] = 45; pts_items[2] = 45;
    st = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
    assert(st == FRAME_STATUS_OK);
    assert(pts_items[0] == 23 && pts_items[1] == 68 && pts_items[2] == 77);

    write_stats_and_read();
    assert(strstr(stats_buf, "total_events=6") != nullptr);
    assert(strstr(stats_buf, "total_base=270") != nullptr);
    assert(strstr(stats_buf, "total_scaled=333") != nullptr);
    assert(strstr(stats_buf, "outparam_mode=1") != nullptr);
    assert(strstr(stats_buf, "last_cmd_status=ok") != nullptr);
    assert(strstr(stats_buf, "checksum=") != nullptr);
    // M8: verified element widths are reported.
    assert(strstr(stats_buf, "param_types_ok=1") != nullptr);
    assert(strstr(stats_buf, "param_sizes=8,4") != nullptr);
    // M10: two matching target calls were observed.
    assert(strstr(stats_buf, "target_matches=2") != nullptr);
    assert(strstr(stats_buf, "last_skip_status=none") != nullptr);
    // M6: no data-class or ABI warnings for a clean run.
    assert(strstr(stats_buf, "warn_count=0") != nullptr);
    assert(strstr(stats_buf, "restart_kind=none") != nullptr);
    // L1: toolset identity is reported.
    assert(strstr(stats_buf, "toolset=msvc") != nullptr);
    // M9a: the atomic stats temp file is per process and cleaned up on success.
    {
        wchar_t tmp_glob[MAX_PATH];
        _snwprintf_s(tmp_glob, MAX_PATH, _TRUNCATE, L"%ls\\runtime\\stats.*.tmp", mod_dir);
        WIN32_FIND_DATAW find_data;
        HANDLE find_handle = FindFirstFileW(tmp_glob, &find_data);
        assert(find_handle == INVALID_HANDLE_VALUE);
    }

    // 2. Round token change resets carry cleanly
    _snprintf_s(
        mult_buf,
        sizeof(mult_buf),
        _TRUNCATE,
        "mult_gen=2\nenabled=1\nround_token=2\nps=%llX|0.5000|0.5000|Hider05\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);
    pts_items[0] = 45;
    ps_arr.Num = 1;
    pts_arr.Num = 1;
    st = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
    assert(st == FRAME_STATUS_OK);
    assert(pts_items[0] == 22);

    // 2b. M10: target matches are still counted while scaling is disarmed.
    _snprintf_s(
        cfg_buf,
        sizeof(cfg_buf),
        _TRUNCATE,
        "config_gen=3\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=0\nrounding=carry\nmin_points=0\n",
        (unsigned long long)(uintptr_t)fake_fn,
        (unsigned long long)(uintptr_t)fake_ps_prop,
        (unsigned long long)(uintptr_t)fake_pts_prop
    );
    write_checked_ipc(cfg_path, cfg_buf);
    assert(CmdConfigure(nullptr) == 0);
    write_stats_and_read();
    const int64_t matches_before_disable = stats_int(stats_buf, "target_matches");
    const int64_t skips_before_disable = stats_int(stats_buf, "target_skips");
    assert(matches_before_disable >= 0 && skips_before_disable >= 0);
    ps_arr.Num = 1;
    pts_arr.Num = 1;
    pts_items[0] = 45;
    assert(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr) == FRAME_STATUS_SKIP);
    assert(pts_items[0] == 45);
    write_stats_and_read();
    assert(stats_int(stats_buf, "target_matches") == matches_before_disable + 1);
    assert(stats_int(stats_buf, "target_skips") == skips_before_disable);
    configure_default(1);

    // 3. Locals path: fails closed without verified offsets, succeeds with them
    struct {
        FScriptArray ps;
        FScriptArray pts;
    } locals_buf;
    pts_items[0] = 45;
    locals_buf.ps = { ps_items, 1, 4 };
    locals_buf.pts = { pts_items, 1, 4 };
    frame.slots[5] = (uint64_t)(uintptr_t)&locals_buf;
    frame.slots[16] = 0;

    // Without ps_offset/pts_offset -> ABI-class fail closed (-3) and latch
    st = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
    assert(st == FRAME_STATUS_ERR_OUTPARMS_MEM);
    assert(pts_items[0] == 45);
    write_stats_and_read();
    assert(strstr(stats_buf, "restart_required=1") != nullptr);
    assert(strstr(stats_buf, "restart_kind=abi") != nullptr);
    // CmdReenable must not clear an ABI latch.
    assert(CmdReenable(nullptr) == -1);
    CmdTestResetLatch();
    CmdTestSetGameThreadGuard(1);

    // Configure explicit verified offsets (Locals mode)
    _snprintf_s(
        cfg_buf,
        sizeof(cfg_buf),
        _TRUNCATE,
        "config_gen=2\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nps_offset=0\npts_offset=16\n"
        "enabled=1\nrounding=carry\nmin_points=0\n",
        (unsigned long long)(uintptr_t)fake_fn,
        (unsigned long long)(uintptr_t)fake_ps_prop,
        (unsigned long long)(uintptr_t)fake_pts_prop
    );
    write_checked_ipc(cfg_path, cfg_buf);
    assert(CmdConfigure(nullptr) == 0);
    _snprintf_s(
        mult_buf,
        sizeof(mult_buf),
        _TRUNCATE,
        "mult_gen=1\nenabled=1\nround_token=20\nps=%llX|0.5000|0.5000|Hider05\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);
    st = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
    assert(st == FRAME_STATUS_OK);
    assert(pts_items[0] == 22);
    write_stats_and_read();
    assert(strstr(stats_buf, "outparam_mode=2") != nullptr);

    // 4. Other UFunction skips cleanly, but is counted as a target skip (M10)
    pts_items[0] = 45;
    frame.slots[2] = (uint64_t)(uintptr_t)fake_other_fn;
    st = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
    assert(st == FRAME_STATUS_SKIP);
    assert(pts_items[0] == 45);
    write_stats_and_read();
    assert(strstr(stats_buf, "last_skip_status=not_target_node") != nullptr);

    // 5. ABI safety: FFrame::Object mismatch auto-disables and latches restart_required
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_ps05;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    pts_items[0] = 45;
    st = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
    assert(st == FRAME_STATUS_ERR_OBJECT_MISMATCH);
    assert(pts_items[0] == 45);
    write_stats_and_read();
    assert(strstr(stats_buf, "abi_ok=0") != nullptr);
    assert(strstr(stats_buf, "restart_required=1") != nullptr);
    assert(strstr(stats_buf, "abi_status=fframe_object_mismatch") != nullptr);
    // Attempting CmdConfigure after an ABI fault must fail closed
    assert(CmdConfigure(nullptr) == -1);
    CmdTestResetLatch();
    CmdTestSetGameThreadGuard(1);

    // 6. Unreadable OutParms pointer handled cleanly with no crash
    configure_default(1);
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[16] = 0x1234ULL;
    st = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
    assert(st == FRAME_STATUS_ERR_OUTPARMS_MEM);
    assert(pts_items[0] == 45);
    write_stats_and_read();
    assert(strstr(stats_buf, "restart_required=1") != nullptr);
    CmdTestResetLatch();
    CmdTestSetGameThreadGuard(1);

    // 7. M6: unaligned/garbage PlayerState pointer is per-entry sanitization
    //    (data class): skipped, counted, no restart latch, no mutation.
    configure_default(1);
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    ps_items[0] = 0xDEADBEEFULL;
    st = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
    assert(st == FRAME_STATUS_OK);
    assert(pts_items[0] == 45);
    write_stats_and_read();
    assert(strstr(stats_buf, "restart_required=0") != nullptr);
    assert(strstr(stats_buf, "restart_kind=none") != nullptr);
    assert(strstr(stats_buf, "warn_count=1") != nullptr);
    assert(strstr(stats_buf, "last_warn_status=bad_playerstate_ptr") != nullptr);
    assert(strstr(stats_buf, "abi_ok=1") != nullptr);
    assert(CmdReenable(nullptr) == 0);
    write_stats_and_read();
    assert(strstr(stats_buf, "warn_count=0") != nullptr);

    // 8. REAL callback path through the exact std::function signature (L3)
    configure_default(1);
    _snprintf_s(
        mult_buf,
        sizeof(mult_buf),
        _TRUNCATE,
        "mult_gen=1\nenabled=1\nround_token=3\n"
        "ps=%llX|0.5000|0.5000|Hider05\n"
        "ps=%llX|1.5000|1.5000|Hider15\n"
        "ps=%llX|1.7000|1.7000|Hider17\n",
        (unsigned long long)(uintptr_t)fake_ps05,
        (unsigned long long)(uintptr_t)fake_ps15,
        (unsigned long long)(uintptr_t)fake_ps17
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);

    ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
    ps_items[1] = (uint64_t)(uintptr_t)fake_ps15;
    ps_items[2] = (uint64_t)(uintptr_t)fake_ps17;
    ps_arr.Num = 3; ps_arr.Max = 4;
    pts_arr.Num = 3; pts_arr.Max = 4;
    pts_items[0] = 45; pts_items[1] = 45; pts_items[2] = 45;
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    st = SizeScoreTestInvokeCallback(fake_hunter, &frame, nullptr);
    assert(st == FRAME_STATUS_OK);
    assert(pts_items[0] == 22 && pts_items[1] == 67 && pts_items[2] == 76);

    frame.slots[2] = 0;
    assert(SizeScoreTestInvokeCallback(fake_hunter, &frame, nullptr) == FRAME_STATUS_SKIP);
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    ps_arr.Num = 0; pts_arr.Num = 0;
    assert(SizeScoreTestInvokeCallback(fake_hunter, &frame, nullptr) == FRAME_STATUS_OK_EMPTY);
    frame.slots[16] = 0x1234ULL;
    assert(SizeScoreTestInvokeCallback(fake_hunter, &frame, nullptr) == FRAME_STATUS_ERR_OUTPARMS_MEM);
    assert(pts_items[0] == 22 && pts_items[1] == 67 && pts_items[2] == 76);
    CmdTestResetLatch();
    CmdTestSetGameThreadGuard(1);

    // 9. Point overflow / UB prevention & valid large multiplier boundary
    // 9a: Valid max boundary 1,000,000 * 100.0 = 100,000,000 (fits cleanly in int32_t)
    configure_default(1);
    _snprintf_s(
        mult_buf,
        sizeof(mult_buf),
        _TRUNCATE,
        "mult_gen=1\nenabled=1\nround_token=4\nps=%llX|100.0000|100.0000|Giant\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);
    ps_arr.Num = 1; pts_arr.Num = 1;
    ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
    pts_items[0] = 1000000;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    assert(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr) == FRAME_STATUS_OK);
    assert(pts_items[0] == 100000000);

    // 9b: INT32_MAX rejected cleanly as a data-class entry anomaly (no UB, no mutation)
    pts_items[0] = INT32_MAX;
    assert(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr) == FRAME_STATUS_OK);
    assert(pts_items[0] == INT32_MAX);
    write_stats_and_read();
    assert(strstr(stats_buf, "last_warn_status=points_out_of_range") != nullptr);
    assert(strstr(stats_buf, "restart_required=0") != nullptr);
    assert(CmdReenable(nullptr) == 0);

    // 9c: MAX_BASE_POINTS + 1 rejected
    pts_items[0] = 1000001;
    assert(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr) == FRAME_STATUS_OK);
    assert(pts_items[0] == 1000001);

    // 9d: Malformed negative point is skipped (base_pts <= 0 is not an event)
    pts_items[0] = INT32_MIN;
    assert(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr) == FRAME_STATUS_OK);
    assert(pts_items[0] == INT32_MIN);
    CmdTestResetLatch();
    CmdTestSetGameThreadGuard(1);

    // 10. Missing / unmatched FProperty* identity fails closed (ABI class)
    _snprintf_s(
        cfg_buf,
        sizeof(cfg_buf),
        _TRUNCATE,
        "config_gen=1\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\nmin_points=0\n",
        (unsigned long long)(uintptr_t)fake_fn
    );
    write_checked_ipc(cfg_path, cfg_buf);
    assert(CmdConfigure(nullptr) == -1);
    write_stats_and_read();
    assert(strstr(stats_buf, "last_cmd_status=missing_prop_identity") != nullptr);
    assert(strstr(stats_buf, "restart_kind=none") != nullptr);

    // M8 negative: an FArrayProperty whose inner widths are wrong must fail
    // closed with param_type_mismatch and report the garbage sizes.
    {
        alignas(16) uint8_t bad_ps_prop[0x90] = {0};
        alignas(16) uint8_t bad_pts_prop[0x90] = {0};
        alignas(16) uint8_t bad_ps_inner[0x48] = {0};
        alignas(16) uint8_t bad_pts_inner[0x48] = {0};
        init_fake_array_property(bad_ps_prop, sizeof(bad_ps_prop), bad_ps_inner, 4);
        init_fake_array_property(bad_pts_prop, sizeof(bad_pts_prop), bad_pts_inner, 8);
        _snprintf_s(
            cfg_buf,
            sizeof(cfg_buf),
            _TRUNCATE,
            "config_gen=1\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=1\nrounding=carry\nmin_points=0\n",
            (unsigned long long)(uintptr_t)fake_fn,
            (unsigned long long)(uintptr_t)bad_ps_prop,
            (unsigned long long)(uintptr_t)bad_pts_prop
        );
        write_checked_ipc(cfg_path, cfg_buf);
        assert(CmdConfigure(nullptr) == -1);
        write_stats_and_read();
        assert(strstr(stats_buf, "last_cmd_status=param_type_mismatch") != nullptr);
        assert(strstr(stats_buf, "param_sizes=4,8") != nullptr);
        assert(strstr(stats_buf, "abi_status=param_type_mismatch") != nullptr);
        assert(strstr(stats_buf, "restart_required=0") != nullptr);
    }

    // Valid config, but OutParms carries wrong/unrelated FProperty* -> -9 (ABI)
    configure_default(2);
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);
    FOutParmRec rec_bad2 = { fake_decoy_prop2, (uint8_t*)&pts_arr, nullptr };
    FOutParmRec rec_bad1 = { fake_decoy_prop1, (uint8_t*)&ps_arr, &rec_bad2 };
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_bad1;
    pts_items[0] = 45;
    assert(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr) == FRAME_STATUS_ERR_MISSING_PROP_ID);
    assert(pts_items[0] == 45);
    CmdTestResetLatch();
    CmdTestSetGameThreadGuard(1);

    // 11. IPC error paths preserve prior valid state and return nonzero errors
    configure_default(1);
    _snprintf_s(
        mult_buf,
        sizeof(mult_buf),
        _TRUNCATE,
        "mult_gen=1\nenabled=1\nround_token=5\nps=%llX|0.5000|0.5000|Good\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);

    // 11b. M9b: a multipliers.cfg owned by another instance is rejected without
    // latching, and the previously accepted multipliers stay active.
    {
        write_stats_and_read();
        char instance_id[64];
        assert(stats_value(stats_buf, "instance_id", instance_id, sizeof(instance_id)));
        char foreign_mult[1024];
        _snprintf_s(
            foreign_mult,
            sizeof(foreign_mult),
            _TRUNCATE,
            "mult_gen=2\nenabled=1\nround_token=5\ninstance_id=DEADBEEF\nps=%llX|2.0000|2.0000|Foreign\n",
            (unsigned long long)(uintptr_t)fake_ps05
        );
        write_checked_ipc(mult_path, foreign_mult);
        assert(CmdSyncMultipliers(nullptr) == -1);
        write_stats_and_read();
        assert(strstr(stats_buf, "last_cmd_status=foreign_config_instance") != nullptr);
        assert(strstr(stats_buf, "restart_required=0") != nullptr);
        assert(strstr(stats_buf, "abi_ok=1") != nullptr);
        // The previously accepted row (0.5x / label Good) is still the active one.
        assert(strstr(stats_buf, "entry=") != nullptr);
        assert(strstr(stats_buf, "mult=0.5000") != nullptr);
        assert(strstr(stats_buf, "label=Good") != nullptr);
    }

    // Corrupt config checksum -> rejected, prior config remains active
    write_file_utf8(
        cfg_path,
        "config_gen=2\nhu_fn=12345\nps_prop=0\npts_prop=0\nenabled=0\nrounding=carry\nmin_points=0\nchecksum=deadbeef\n"
    );
    assert(CmdConfigure(nullptr) == -1);
    write_stats_and_read();
    assert(strstr(stats_buf, "last_cmd_status=config_checksum_mismatch") != nullptr);
    assert(strstr(stats_buf, "config_gen=1") != nullptr);

    // Malformed multiplier row -> rejected, prior multiplier remains active
    write_file_utf8(mult_path, "mult_gen=2\nenabled=1\nround_token=5\nps=NOT_HEX|0.5|0.5|Bad\n");
    assert(CmdSyncMultipliers(nullptr) == -1);
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    pts_items[0] = 45;
    assert(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr) == FRAME_STATUS_OK);
    assert(pts_items[0] == 22);

    // M14: absurd `size` is rejected instead of overflowing the formatter.
    _snprintf_s(
        mult_buf,
        sizeof(mult_buf),
        _TRUNCATE,
        "mult_gen=2\nenabled=1\nround_token=5\nps=%llX|0.5000|1e300|Huge\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == -1);
    write_stats_and_read();
    assert(strstr(stats_buf, "last_cmd_status=mult_size_out_of_range") != nullptr);
    // Prior multiplier state survived (carry from the previous 45-point event).
    pts_items[0] = 45;
    assert(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr) == FRAME_STATUS_OK);
    assert(pts_items[0] == 23);

    // M14: an over-long IPC line is rejected instead of overflowing a buffer.
    {
        char long_line[2048];
        memset(long_line, 'a', sizeof(long_line) - 1);
        long_line[sizeof(long_line) - 1] = '\0';
        write_file_utf8(mult_path, long_line);
        assert(CmdSyncMultipliers(nullptr) == -1);
        write_stats_and_read();
        assert(strstr(stats_buf, "last_cmd_status=mult_line_too_long") != nullptr);
    }

    // L5: control bytes in an IPC label are rejected.
    _snprintf_s(
        mult_buf,
        sizeof(mult_buf),
        _TRUNCATE,
        "mult_gen=2\nenabled=1\nround_token=5\nps=%llX|0.5000|0.5000|Bad\x01Label\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == -1);
    write_stats_and_read();
    assert(strstr(stats_buf, "last_cmd_status=control_byte_in_label") != nullptr);

    // M6 data class: an out-of-range multiplier is clamped and counted as
    // `mult_invalid` without latching a restart.
    _snprintf_s(
        mult_buf,
        sizeof(mult_buf),
        _TRUNCATE,
        "mult_gen=3\nenabled=1\nround_token=7\nps=%llX|250.0000|0.5000|Big\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);
    write_stats_and_read();
    assert(strstr(stats_buf, "warn_count=1") != nullptr);
    assert(strstr(stats_buf, "last_warn_status=mult_invalid") != nullptr);
    assert(strstr(stats_buf, "restart_required=0") != nullptr);
    assert(strstr(stats_buf, "restart_kind=none") != nullptr);
    assert(strstr(stats_buf, "abi_ok=1") != nullptr);
    assert(CmdReenable(nullptr) == 0);

    // L2: a host process locale with a comma separator must not break parsing.
    {
        const char* old_numeric = setlocale(LC_NUMERIC, nullptr);
        char saved[128];
        strncpy_s(saved, sizeof(saved), old_numeric ? old_numeric : "C", _TRUNCATE);
        if (setlocale(LC_NUMERIC, "German_Germany.1252") != nullptr) {
            _snprintf_s(
                mult_buf,
                sizeof(mult_buf),
                _TRUNCATE,
                "mult_gen=3\nenabled=1\nround_token=6\nps=%llX|0.5000|0.5000|Hider05\n",
                (unsigned long long)(uintptr_t)fake_ps05
            );
            write_checked_ipc(mult_path, mult_buf);
            assert(CmdSyncMultipliers(nullptr) == 0);
            frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
            ps_arr.Num = 1;
            pts_arr.Num = 1;
            pts_items[0] = 45;
            assert(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr) == FRAME_STATUS_OK);
            assert(pts_items[0] == 22);
        } else {
            printf("NOTE: comma-locale unavailable, L2 locale test skipped\n");
        }
        setlocale(LC_NUMERIC, saved);
    }

    // Unwritable stats.txt (directory collision) -> CmdWriteStats returns -1
    DeleteFileW(stats_path);
    assert(CreateDirectoryW(stats_path, nullptr) != 0);
    assert(CmdWriteStats(nullptr) == -1);
    RemoveDirectoryW(stats_path);
    assert(CmdWriteStats(nullptr) == 0);

    // 12. CmdDisable latches restart_required=1 (ABI class) and blocks re-arming
    CmdTestResetLatch();
    CmdTestSetGameThreadGuard(1);
    configure_default(1);
    assert(CmdDisable(nullptr) == 0);
    write_stats_and_read();
    assert(strstr(stats_buf, "abi_ok=0") != nullptr);
    assert(strstr(stats_buf, "abi_status=disabled_by_lua") != nullptr);
    assert(strstr(stats_buf, "restart_required=1") != nullptr);
    assert(strstr(stats_buf, "restart_kind=abi") != nullptr);
    assert(strstr(stats_buf, "enabled=0") != nullptr);
    assert(CmdConfigure(nullptr) == -1);
    write_stats_and_read();
    assert(strstr(stats_buf, "last_cmd_status=restart_required") != nullptr);
    assert(strstr(stats_buf, "enabled=0") != nullptr);
    assert(CmdReenable(nullptr) == -1);
    CmdTestResetLatch();
    CmdTestSetGameThreadGuard(1);

    // 13. M7 belt-and-braces: no GameThread guard => hard fail closed, no mutation
    configure_default(1);
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);
    CmdTestSetGameThreadGuard(0);
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    ps_arr.Num = 1;
    pts_arr.Num = 1;
    pts_items[0] = 45;
    st = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
    assert(st == FRAME_STATUS_ERR_NOT_GAME_THREAD);
    assert(pts_items[0] == 45);
    write_stats_and_read();
    assert(strstr(stats_buf, "abi_status=missing_is_in_game_thread_export") != nullptr);
    assert(strstr(stats_buf, "restart_required=1") != nullptr);
    CmdTestResetLatch();
    CmdTestSetGameThreadGuard(1);

    // 14. Concurrent reload + callback stress test (data-race / torn config protection)
    struct StressCtx {
        const wchar_t* cfg_path;
        const wchar_t* mult_path;
        void* fake_fn;
        void* fake_ps_prop;
        void* fake_pts_prop;
        void* fake_ps05;
        volatile LONG stop_flag;
        volatile LONG failures;
    } sctx = {};

    sctx.cfg_path = cfg_path;
    sctx.mult_path = mult_path;
    sctx.fake_fn = fake_fn;
    sctx.fake_ps_prop = fake_ps_prop;
    sctx.fake_pts_prop = fake_pts_prop;
    sctx.fake_ps05 = fake_ps05;

    auto stress_thread = [](LPVOID param) -> DWORD {
        StressCtx* sc = (StressCtx*)param;
        uint64_t gen = 100;
        while (InterlockedCompareExchange(&sc->stop_flag, 0, 0) == 0) {
            gen++;
            char cfg_buf2[1024];
            _snprintf_s(
                cfg_buf2,
                sizeof(cfg_buf2),
                _TRUNCATE,
                "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=1\nrounding=floor\nmin_points=0\n",
                (unsigned long long)gen,
                (unsigned long long)(uintptr_t)sc->fake_fn,
                (unsigned long long)(uintptr_t)sc->fake_ps_prop,
                (unsigned long long)(uintptr_t)sc->fake_pts_prop
            );
            write_checked_ipc(sc->cfg_path, cfg_buf2);
            if (CmdConfigure(nullptr) != 0) InterlockedIncrement(&sc->failures);

            char mult_buf2[1024];
            _snprintf_s(
                mult_buf2,
                sizeof(mult_buf2),
                _TRUNCATE,
                "mult_gen=%llu\nenabled=1\nround_token=10\nps=%llX|%.4f|%.4f|HiderStress\n",
                (unsigned long long)gen,
                (unsigned long long)(uintptr_t)sc->fake_ps05,
                (gen % 2 == 0) ? 0.5000 : 2.0000,
                (gen % 2 == 0) ? 0.5000 : 2.0000
            );
            write_checked_ipc(sc->mult_path, mult_buf2);
            if (CmdSyncMultipliers(nullptr) != 0) InterlockedIncrement(&sc->failures);
        }
        return 0;
    };

    configure_default(1);
    _snprintf_s(
        mult_buf,
        sizeof(mult_buf),
        _TRUNCATE,
        "mult_gen=1\nenabled=1\nround_token=10\nps=%llX|0.5000|0.5000|HiderStress\n",
        (unsigned long long)(uintptr_t)fake_ps05
    );
    write_checked_ipc(mult_path, mult_buf);
    assert(CmdSyncMultipliers(nullptr) == 0);

    HANDLE hThread = CreateThread(nullptr, 0, stress_thread, &sctx, 0, nullptr);
    assert(hThread != nullptr);

    ps_arr.Num = 1;
    pts_arr.Num = 1;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    for (int iter = 0; iter < 1500; iter++) {
        pts_items[0] = 40;
        int32_t cst = SizeScoreTestInvokeCallback(fake_hunter, &frame, nullptr);
        assert(cst == FRAME_STATUS_OK);
        // Must strictly match either 0.5x (20) or 2.0x (80), never torn/garbage
        assert(pts_items[0] == 20 || pts_items[0] == 80);
    }
    InterlockedExchange(&sctx.stop_flag, 1);
    WaitForSingleObject(hThread, 5000);
    CloseHandle(hThread);
    assert(sctx.failures == 0);
    write_stats_and_read();
    assert(strstr(stats_buf, "abi_errors=0") != nullptr);
    assert(strstr(stats_buf, "restart_required=0") != nullptr);

    assert(CmdResetStats(nullptr) == 0);

    // ---- Production DLL checks (shipped binary) --------------------------------
    // L7: the production DLL must ship Cmd* but never the SizeScoreTest* helpers.
    CreateDirectoryW(prod_dir, nullptr);
    {
        wchar_t prod_bin[MAX_PATH];
        _snwprintf_s(prod_bin, MAX_PATH, _TRUNCATE, L"%ls\\bin", prod_dir);
        CreateDirectoryW(prod_bin, nullptr);
    }
    assert(CopyFileW(dll_path, prod_dll_path, FALSE) != 0);
    HMODULE prod = LoadLibraryW(prod_dll_path);
    assert(prod != nullptr);
    assert(GetProcAddress(prod, "CmdEnsureHook") != nullptr);
    assert(GetProcAddress(prod, "CmdConfigure") != nullptr);
    assert(GetProcAddress(prod, "CmdSyncMultipliers") != nullptr);
    assert(GetProcAddress(prod, "CmdWriteStats") != nullptr);
    assert(GetProcAddress(prod, "CmdResetStats") != nullptr);
    assert(GetProcAddress(prod, "CmdReenable") != nullptr);
    assert(GetProcAddress(prod, "CmdDisable") != nullptr);
    assert(GetProcAddress(prod, "SizeScoreTestEvaluateFrame") == nullptr);
    assert(GetProcAddress(prod, "SizeScoreTestInvokeCallback") == nullptr);
    FnGetSha get_source_sha = (FnGetSha)GetProcAddress(prod, "SizeScoreGetSourceSha256");
    FnGetSha get_script_sha = (FnGetSha)GetProcAddress(prod, "SizeScoreGetBuildScriptSha256");
    assert(get_source_sha != nullptr && strlen(get_source_sha()) == 64);
    assert(get_script_sha != nullptr && strlen(get_script_sha()) == 64);
    assert(strcmp(get_source_sha(), "unknown") != 0);
    assert(strcmp(get_script_sha(), "unknown") != 0);

    // Production DLL smoke test: CmdConfigure without a config file fails closed,
    // and stats.txt still reports the new observability fields.
    {
        typedef int (*FnLuaCmd)(void*);
        FnLuaCmd prod_cfg = (FnLuaCmd)GetProcAddress(prod, "CmdConfigure");
        FnLuaCmd prod_stats = (FnLuaCmd)GetProcAddress(prod, "CmdWriteStats");
        assert(prod_cfg(nullptr) == -1);
        assert(prod_stats(nullptr) == 0);
        wchar_t prod_stats_path[MAX_PATH];
        _snwprintf_s(prod_stats_path, MAX_PATH, _TRUNCATE, L"%ls\\runtime\\stats.txt", prod_dir);
        char prod_stats_buf[16384];
        read_file_str(prod_stats_path, prod_stats_buf, sizeof(prod_stats_buf));
        assert(strstr(prod_stats_buf, "param_sizes=-1,-1") != nullptr);
        assert(strstr(prod_stats_buf, "target_matches=0") != nullptr);
        assert(strstr(prod_stats_buf, "target_skips=0") != nullptr);
        assert(strstr(prod_stats_buf, "last_skip_status=none") != nullptr);
        assert(strstr(prod_stats_buf, "warn_count=0") != nullptr);
        assert(strstr(prod_stats_buf, "last_warn_status=none") != nullptr);
        assert(strstr(prod_stats_buf, "restart_kind=none") != nullptr);
        assert(strstr(prod_stats_buf, "toolset=msvc") != nullptr);
        assert(strstr(prod_stats_buf, "build_script_sha256=") != nullptr);
        // L4: reproducible builds do not embed a wall-clock stamp.
        assert(strstr(prod_stats_buf, "build_stamp=hash-based") != nullptr);
        assert(strstr(prod_stats_buf, "instance_id=") != nullptr);
        assert(strstr(prod_stats_buf, "checksum=") != nullptr);
    }
    FreeLibrary(prod);

    // Leave a stats.txt written by the SHIPPED DLL in <mod_dir>\runtime so the
    // suite's freshness gate can read the embedded source hash. (The in-process
    // host above compiles the source without -DSIZESCORE_SOURCE_SHA256, so its
    // stats would report source_sha256=unknown.)
    {
        HMODULE shipped = LoadLibraryW(dll_path);
        assert(shipped != nullptr);
        typedef int (*FnLuaCmd2)(void*);
        FnLuaCmd2 shipped_stats = (FnLuaCmd2)GetProcAddress(shipped, "CmdWriteStats");
        assert(shipped_stats != nullptr);
        assert(shipped_stats(nullptr) == 0);
        FreeLibrary(shipped);
    }

    printf("Native hook C++ checks PASSED (16 in-process scenarios + production DLL ABI checks)\n");
    return 0;
}
