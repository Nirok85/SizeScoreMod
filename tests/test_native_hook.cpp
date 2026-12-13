// Native hook test harness (v1.1.4).
//
// L7: the production DLL (Mod\SizeScoreMod\bin\SizeScoreHook.dll) no longer
// exports the SizeScoreTest* helpers. This test therefore compiles the hook
// source into the test executable under SIZESCORE_TEST_EXPORTS, which is the
// documented way to reach the internal frame evaluator, and ADDITIONALLY loads
// the shipped production DLL to assert the exported ABI surface and to smoke
// test stats.txt writing from a real DLL host.
//
// AUDIT_v3 HIGH-8: every executed in-process scenario increments a runtime
// counter; the final line prints the REAL count and run_tests.py requires exact
// equality with NATIVE_SCENARIOS_EXPECTED (a fixed literal can no longer hide a
// silently shrinking suite).
//
// Run: test_native_hook.exe <temp_mod_dir> [golden_config_path]
//      <temp_mod_dir>\bin\SizeScoreHook.dll must contain the production DLL.
//      <golden_config_path> is the canonical-IPC-checksum round-trip payload
//      written by run_tests.py (Lua <-> C++ checksum equivalence, MED-22(c)).
#define SIZESCORE_TEST_EXPORTS 1
// CROSS-FILE CONTRACT #1: the version is a single macro in the .cpp (build.bat
// passes it for the shipped DLL). run_tests.py passes the same value from
// SIZESCORE_MOD_VERSION in native/build.bat, so the harness never carries its own
// copy that a version bump would silently leave behind.
#ifndef SIZESCORE_MOD_VERSION
#error "SIZESCORE_MOD_VERSION must be defined by the build (tests/run_tests.py reads it from native/build.bat)."
#endif
#define SIZESCORE_EXPECTED_STATS_VERSION "version=" SIZESCORE_MOD_VERSION
#pragma comment(lib, "version.lib")

#include "../native/SizeScoreHook.cpp"

#include <assert.h>
#include <locale.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

// ---------------------------------------------------------------------------
// Hard fail helpers (not <assert>: they print a useful message and always abort,
// even if a future build defines NDEBUG).
// ---------------------------------------------------------------------------
static int g_scenario_count = 0;

static void require_true(bool cond, const char* what) {
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", what);
        fflush(stderr);
        abort();
    }
}

static void require_int(long long actual, long long expected, const char* what) {
    if (actual != expected) {
        fprintf(stderr, "FAIL: %s (expected %lld, got %lld)\n", what, expected, actual);
        fflush(stderr);
        abort();
    }
}

static void require_str_contains(const char* haystack, const char* needle, const char* what) {
    if (!haystack || !needle || !strstr(haystack, needle)) {
        fprintf(stderr, "FAIL: %s (did not find '%s')\n", what, needle ? needle : "(null)");
        if (haystack) fprintf(stderr, "--- buffer ---\n%s\n", haystack);
        fflush(stderr);
        abort();
    }
}

#define SCENARIO(label)                                                     \
    do {                                                                    \
        g_scenario_count++;                                                 \
        printf("SCENARIO %d: %s\n", g_scenario_count, (label));             \
        fflush(stdout);                                                     \
    } while (0)

struct MockFFrame {
    uint64_t slots[18]; // +0x00 .. +0x88 (q[2]=Node, q[3]=Object, q[4]=Code, q[5]=Locals, q[16]=OutParms)
};

typedef const char* (__cdecl* FnGetSha)();
typedef int32_t (*FnGetOffsetValue)(uint64_t prop_addr);

// Canonical IPC checksum helper used to WRITE test config/multiplier files.
// It implements the CROSS-FILE CONTRACT v1.1.3 rule (same as size_math.lua and
// the production verifier): FNV1a-32 over trimmed, non-comment, non-empty lines.
static uint32_t fnv1a_32_lines_canonical(const char* text) {
    uint32_t h = 2166136261u;
    const char* p = text;
    while (p && *p) {
        const char* line_start = p;
        while (*p && *p != '\n') p++;
        size_t len = (size_t)(p - line_start);
        if (len > 0 && line_start[len - 1] == '\r') len--;
        while (len > 0 && (line_start[len - 1] == ' ' || line_start[len - 1] == '\t')) len--;
        if (*p == '\n') p++;
        // EOF newline adds no line; a trailing newline is simply consumed.
        if (len == 0) continue;
        if (line_start[0] == '#') continue;
        if (len >= 9 && strncmp(line_start, "checksum=", 9) == 0) continue;
        for (size_t i = 0; i < len; i++) {
            h ^= (uint32_t)(unsigned char)line_start[i];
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
    require_true(f != nullptr, "write_file_utf8: fopen failed");
    fputs(content, f);
    fclose(f);
}

static void write_checked_ipc(const wchar_t* path, const char* body_without_checksum) {
    uint32_t cs = fnv1a_32_lines_canonical(body_without_checksum);
    char full[8192];
    int written = _snprintf_s(full, sizeof(full), _TRUNCATE, "%schecksum=%08x\n", body_without_checksum, cs);
    require_true(written >= 0, "write_checked_ipc: buffer too small");
    write_file_utf8(path, full);
}

static void read_file_str(const wchar_t* path, char* buf, size_t cap) {
    FILE* f = nullptr;
    _wfopen_s(&f, path, L"r");
    require_true(f != nullptr, "read_file_str: fopen failed");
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

static void require_stats_str(const char* stats, const char* key, const char* expected, const char* what) {
    char actual[128];
    require_true(stats_value(stats, key, actual, sizeof(actual)), what);
    if (strcmp(actual, expected) != 0) {
        fprintf(stderr, "FAIL: %s (key '%s': expected '%s', got '%s')\n", what, key, expected, actual);
        fflush(stderr);
        abort();
    }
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

// Addresses of the fake FArrayProperty objects, captured for the captureless
// CmdTestSetOffsetResolver function pointer (a capturing lambda cannot convert
// to a plain function pointer).
static uint64_t g_test_ps_prop_addr = 0;
static uint64_t g_test_pts_prop_addr = 0;

// v1.1.3 per-process instance identity: filled from CmdTestGetInstanceToken()
// after CmdTestSetModRoot(). Every IPC payload must carry instance_id=<token>.
static uint32_t g_test_instance_token = 0;

// Prepends `instance_id=<token>` and keeps every other byte of `body` intact
// (used for near-miss payloads whose deliberately wrong checksum must stay).
static void prepend_instance_line_only(const char* body, char* out, size_t cap) {
    // Always use the LIVE native token: CmdTestSetInstanceToken() simulates a
    // different process identity within one test process.
    const uint32_t token = CmdTestGetInstanceToken();
    int n = _snprintf_s(out, cap, _TRUNCATE, "instance_id=%08x\n", token);
    require_true(n > 0, "prepend_instance_line_only: buffer too small");
    size_t used = (size_t)n;
    const size_t body_len = strlen(body ? body : "");
    require_true(used + body_len + 1 < cap, "prepend_instance_line_only: payload too large");
    memcpy(out + used, body, body_len);
    out[used + body_len] = '\0';
}

// Prepends `instance_id=<token>` and DROPS any existing instance_id=/checksum=
// lines (the caller then recomputes the canonical checksum), used for the
// Lua/Python golden payload round trip.
static void compose_instance_body(const char* body, char* out, size_t cap) {
    const uint32_t token = CmdTestGetInstanceToken();
    int n = _snprintf_s(out, cap, _TRUNCATE, "instance_id=%08x\n", token);
    require_true(n > 0, "compose_instance_body: buffer too small");
    size_t used = (size_t)n;
    const char* p = body ? body : "";
    while (*p) {
        const char* line = p;
        while (*p && *p != '\n') p++;
        const size_t len = (size_t)(p - line);
        const bool drop =
            (len >= 12 && strncmp(line, "instance_id=", 12) == 0) ||
            (len >= 9 && strncmp(line, "checksum=", 9) == 0);
        if (!drop) {
            require_true(used + len + 2 < cap, "compose_instance_body: payload too large");
            memcpy(out + used, line, len);
            used += len;
            // Always terminate a copied line: the golden payload has no final
            // newline, while write_checked_ipc appends the checksum line.
            out[used++] = '\n';
        }
        if (*p == '\n') p++;
    }
    out[used] = '\0';
}

static void write_ipc_with_instance_raw(const wchar_t* path, const char* body) {
    char composed[8192];
    prepend_instance_line_only(body, composed, sizeof(composed));
    write_file_utf8(path, composed);
}

static void write_ipc_with_instance_checked(const wchar_t* path, const char* body) {
    char composed[8192];
    compose_instance_body(body, composed, sizeof(composed));
    write_checked_ipc(path, composed);
}

// ---------------------------------------------------------------------------
int wmain(int argc, wchar_t** argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: test_native_hook.exe <temp_mod_dir> [golden_config_path]\n");
        return 2;
    }

    const wchar_t* mod_dir = argv[1];
    const wchar_t* golden_config_path = (argc >= 3) ? argv[2] : nullptr;

    wchar_t dll_path[MAX_PATH], prod_dll_path[MAX_PATH], prod_dir[MAX_PATH];
    wchar_t cfg_path[MAX_PATH], mult_path[MAX_PATH], stats_path[MAX_PATH];
    wchar_t instance_dir[MAX_PATH];
    _snwprintf_s(dll_path, MAX_PATH, _TRUNCATE, L"%ls\\bin\\SizeScoreHook.dll", mod_dir);
    _snwprintf_s(prod_dir, MAX_PATH, _TRUNCATE, L"%ls\\prod", mod_dir);
    _snwprintf_s(prod_dll_path, MAX_PATH, _TRUNCATE, L"%ls\\bin\\SizeScoreHook.dll", prod_dir);

    // ---- In-process host setup -------------------------------------------------
    CmdTestSetModRoot(mod_dir);
    CmdTestSetGameThreadGuard(1);
    // v1.1.3: all IPC files live in <mod_root>\runtime\i_<token>.
    g_test_instance_token = CmdTestGetInstanceToken();
    require_true(g_test_instance_token != 0, "CmdTestGetInstanceToken returns a non-zero token");
    _snwprintf_s(instance_dir, MAX_PATH, _TRUNCATE, L"%ls\\runtime\\i_%08x", mod_dir, g_test_instance_token);
    _snwprintf_s(cfg_path, MAX_PATH, _TRUNCATE, L"%ls\\config.cfg", instance_dir);
    _snwprintf_s(mult_path, MAX_PATH, _TRUNCATE, L"%ls\\multipliers.cfg", instance_dir);
    _snwprintf_s(stats_path, MAX_PATH, _TRUNCATE, L"%ls\\stats.txt", instance_dir);
    {
        // Production identity channel: the DLL publishes the token to the
        // process environment block (Lua reads os.getenv, not the export result).
        wchar_t tok[64] = {0};
        wchar_t dir_env[MAX_PATH] = {0};
        require_int(CmdGetInstanceId(nullptr), (long long)(int32_t)g_test_instance_token,
                    "CmdGetInstanceId(nullptr) returns the process token");
        require_int(CmdGetInstanceId((void*)(uintptr_t)1), 0,
                    "CmdGetInstanceId(L!=nullptr) returns 0 (safe zero-result Lua ABI)");
        require_true(GetEnvironmentVariableW(L"SIZESCORE_INSTANCE_TOKEN", tok, 64) > 0,
                     "SIZESCORE_INSTANCE_TOKEN published to the process environment");
        wchar_t tok_expected[16];
        _snwprintf_s(tok_expected, 16, _TRUNCATE, L"%08x", g_test_instance_token);
        require_true(wcscmp(tok, tok_expected) == 0, "published token matches CmdGetInstanceId");
        require_true(GetEnvironmentVariableW(L"SIZESCORE_INSTANCE_DIR", dir_env, MAX_PATH) > 0,
                     "SIZESCORE_INSTANCE_DIR published to the process environment");
        require_true(wcscmp(dir_env, instance_dir) == 0, "published instance dir is <mod>\\runtime\\i_<token>");
        require_true(GetFileAttributesW(instance_dir) != INVALID_FILE_ATTRIBUTES,
                     "per-process instance directory exists");
    }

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
    g_test_ps_prop_addr = (uint64_t)(uintptr_t)fake_ps_prop;
    g_test_pts_prop_addr = (uint64_t)(uintptr_t)fake_pts_prop;

    char cfg_buf[2048];
    char mult_buf[2048];
    static char stats_buf[65536];
    int32_t st = 0;

    // Config generation counter. Monotonic by construction so the LOW-14a
    // config_gen_stale guard can never make an unrelated scenario fail.
    static uint64_t g_gen_counter = 2;
    static uint64_t g_mult_gen_counter = 1;

    auto configure_full = [&](bool enabled, int32_t min_points, const char* extra_lines) {
        g_gen_counter++;
        _snprintf_s(
            cfg_buf,
            sizeof(cfg_buf),
            _TRUNCATE,
            "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=%d\nrounding=carry\nmin_points=%d\n%s",
            (unsigned long long)g_gen_counter,
            (unsigned long long)(uintptr_t)fake_fn,
            (unsigned long long)(uintptr_t)fake_ps_prop,
            (unsigned long long)(uintptr_t)fake_pts_prop,
            enabled ? 1 : 0,
            min_points,
            extra_lines ? extra_lines : ""
        );
        write_ipc_with_instance_checked(cfg_path, cfg_buf);
        return CmdConfigure(nullptr);
    };

    auto configure_default = [&](void) {
        return configure_full(true, 0, nullptr);
    };

    auto write_multipliers = [&](const char* body) {
        g_mult_gen_counter++;
        char composed[2048];
        _snprintf_s(composed, sizeof(composed), _TRUNCATE, "mult_gen=%llu\n%s",
                    (unsigned long long)g_mult_gen_counter, body);
        write_ipc_with_instance_checked(mult_path, composed);
        return CmdSyncMultipliers(nullptr);
    };

    auto snapshot_stats = [&]() {
        require_int(CmdWriteStats(nullptr), 0, "CmdWriteStats returns 0");
        read_file_str(stats_path, stats_buf, sizeof(stats_buf));
    };

    auto clear_latches = [&]() {
        CmdTestResetLatch();
        CmdTestSetGameThreadGuard(1);
    };

    // =======================================================================
    // 1. Canonical IPC checksum round trip: the payload written by run_tests.py
    //    was hashed by the LUA canonical M.fnv1a_32_lines over the same bytes;
    //    the native verifier must accept it (and reject two near-miss files).
    //    MED-22(c): golden vectors checked against BOTH implementations.
    // =======================================================================
    SCENARIO("canonical IPC checksum golden payload (Lua<->native round trip)");
    require_true(golden_config_path != nullptr, "golden config payload path was provided by the runner");
    {
        char golden[8192];
        read_file_str(golden_config_path, golden, sizeof(golden));
        require_str_contains(golden, "checksum=9a22503b",
                             "golden payload carries the Lua/Python golden checksum");
        // v1.1.3: instance_id is MANDATORY in config.cfg. The cross-language
        // golden payload predates a process token, so inject the current token
        // and recompute the checksum with the SAME canonical rule. The assertion
        // above already proved the Lua/Python hash over the original bytes; the
        // accepted configure below proves the native verifier agrees on the new
        // line set (including the instance line).
        char golden_with_instance[8192];
        compose_instance_body(golden, golden_with_instance, sizeof(golden_with_instance));
        write_checked_ipc(cfg_path, golden_with_instance);
        require_int(CmdConfigure(nullptr), 0,
                    "canonical golden config (comments/CRLF/trailing spaces/tabs) is accepted");
        snapshot_stats();
        require_stats_str(stats_buf, "last_cmd_status", "ok", "golden config accepted with last_cmd_status=ok");
        require_str_contains(stats_buf, "config_gen=1", "golden config generation applied");
        require_str_contains(stats_buf, SIZESCORE_EXPECTED_STATS_VERSION, "stats.txt reports version=" SIZESCORE_MOD_VERSION);
        require_int(stats_int(stats_buf, "restart_required"), 0, "golden config does not latch a restart");
        // A checksum computed WITHOUT the canonical normalization (trailing
        // spaces/tabs kept, CR stripped) must be rejected: proves the verifier
        // really normalizes instead of hashing raw bytes. 39c7eea3 is the naive
        // value; the canonical value over the identical data lines is 9a22503b.
        // NOTE: write_file_utf8 opens in text mode, so "\n" becomes CRLF; do not
        // write an explicit "\r" here (it would become "\r\r" and trip the
        // control-byte guard before the checksum is even compared).
        write_ipc_with_instance_raw(
            cfg_path,
            "# SizeScoreMod canonical IPC checksum round-trip payload\n"
            "\n"
            "config_gen=1\n"
            "hu_fn=1234  \n"
            "  \t\n"
            "# comment with trailing spaces   \n"
            "ps_prop=0\n"
            "pts_prop=0\n"
            "enabled=0\t\t\n"
            "rounding=carry\n"
            "checksum=39c7eea3\n"
            "min_points=1 \t"
        );
        require_int(CmdConfigure(nullptr), -1, "non-canonical checksum is rejected");
        snapshot_stats();
        require_stats_str(stats_buf, "last_cmd_status", "config_checksum_mismatch",
                          "non-canonical checksum rejected as config_checksum_mismatch");
        require_int(stats_int(stats_buf, "restart_required"), 0, "checksum mismatch is not an ABI latch");
        // A corrupt checksum is also rejected.
        write_ipc_with_instance_raw(
            cfg_path,
            "config_gen=2\nhu_fn=12345\nps_prop=0\npts_prop=0\nenabled=0\nrounding=carry\n"
            "min_points=0\nchecksum=deadbeef\n"
        );
        require_int(CmdConfigure(nullptr), -1, "corrupt checksum is rejected");
        snapshot_stats();
        require_stats_str(stats_buf, "last_cmd_status", "config_checksum_mismatch",
                          "corrupt checksum rejected as config_checksum_mismatch");
    }

    // =======================================================================
    // 2. OutParms path with EXTRA and REORDERED OutParms matched strictly by
    //    FProperty* (+ v1.1.2 stats contract: roster_rows / entry_misses /
    //    last_miss_status / version).
    // =======================================================================
    SCENARIO("OutParms matched strictly by FProperty identity (extra + reordered nodes)");
    require_int(configure_default(), 0, "CmdConfigure(default) returns 0");
    {
        _snprintf_s(
            mult_buf,
            sizeof(mult_buf),
            _TRUNCATE,
            "mult_gen=%llu\nenabled=1\nround_token=1\n"
            "ps=%llX|0.5000|0.5000|Hider05\n"
            "ps=%llX|1.5000|1.5000|Hider15\n"
            "ps=%llX|1.7000|1.7000|Hider17\n",
            (unsigned long long)(g_mult_gen_counter + 1),
            (unsigned long long)(uintptr_t)fake_ps05,
            (unsigned long long)(uintptr_t)fake_ps15,
            (unsigned long long)(uintptr_t)fake_ps17
        );
        g_mult_gen_counter++;
        write_ipc_with_instance_checked(mult_path, mult_buf);
        require_int(CmdSyncMultipliers(nullptr), 0, "CmdSyncMultipliers(3 rows) returns 0");
    }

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

    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                "first frame with reordered/extra OutParms scales");
    require_true(pts_items[0] == 22 && pts_items[1] == 67 && pts_items[2] == 76,
                 "frame 1 scales 45@0.5->22, 45@1.5->67, 45@1.7->76");
    require_true(decoy_items[0] == 999 && decoy_items[1] == 888 && decoy_items[2] == 777,
                 "decoy OutParms are never mutated");

    pts_items[0] = 45; pts_items[1] = 45; pts_items[2] = 45;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                "second frame with reordered/extra OutParms scales");
    require_true(pts_items[0] == 23 && pts_items[1] == 68 && pts_items[2] == 77,
                 "frame 2 carries 45@0.5->23, 45@1.5->68, 45@1.7->77");

    snapshot_stats();
    require_str_contains(stats_buf, "total_events=6", "total_events=6");
    require_str_contains(stats_buf, "total_base=270", "total_base=270");
    require_str_contains(stats_buf, "total_scaled=333", "total_scaled=333");
    require_str_contains(stats_buf, "outparam_mode=1", "outparam_mode=1 (OutParms path)");
    require_str_contains(stats_buf, "param_types_ok=1", "param_types_ok=1 (M8 verified widths)");
    require_str_contains(stats_buf, "param_sizes=8,4", "param_sizes=8,4");
    require_str_contains(stats_buf, "target_matches=2", "target_matches=2");
    require_str_contains(stats_buf, "last_skip_status=none", "last_skip_status=none");
    require_str_contains(stats_buf, "warn_count=0", "warn_count=0");
    require_str_contains(stats_buf, "restart_kind=none", "restart_kind=none");
    require_str_contains(stats_buf, "toolset=msvc", "toolset=msvc");
    require_str_contains(stats_buf, SIZESCORE_EXPECTED_STATS_VERSION, "stats version=" SIZESCORE_MOD_VERSION);
    // CROSS-FILE CONTRACT #7: additive observability fields.
    require_str_contains(stats_buf, "entry_misses=0", "entry_misses=0 with a full roster");
    require_str_contains(stats_buf, "last_miss_status=none", "last_miss_status=none with a full roster");
    require_str_contains(stats_buf, "roster_rows=3", "roster_rows=3 from the last multipliers.cfg");
    require_str_contains(stats_buf, "abi_ok=1", "abi_ok=1 after a successful configure");
    // v1.1.3 additive stats fields (identity, lease, counters).
    require_str_contains(stats_buf, "hunter_fn=", "stats hunter_fn= present after configure");
    require_str_contains(stats_buf, "reenable_count=0", "stats reenable_count starts at 0");
    require_str_contains(stats_buf, "lease_expired=0", "stats lease_expired=0 while freshly accepted");
    require_str_contains(stats_buf, "match_epoch=", "stats match_epoch= present");
    {
        wchar_t tmp_glob[MAX_PATH];
        _snwprintf_s(tmp_glob, MAX_PATH, _TRUNCATE, L"%ls\\stats.*.tmp", instance_dir);
        WIN32_FIND_DATAW find_data;
        HANDLE find_handle = FindFirstFileW(tmp_glob, &find_data);
        require_true(find_handle == INVALID_HANDLE_VALUE, "per-process stats temp file cleaned up");
        if (find_handle != INVALID_HANDLE_VALUE) FindClose(find_handle);
    }

    // =======================================================================
    // 3. Round token change resets carry; carry survives an unchanged row.
    // =======================================================================
    SCENARIO("round-token change resets carry, unchanged row keeps carry");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=2\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "round-token reset sync accepted");
    }
    pts_items[0] = 45;
    ps_arr.Num = 1;
    pts_arr.Num = 1;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                "round-token reset frame scales");
    require_int(pts_items[0], 22, "round-token reset clears stale carry (45@0.5 -> 22)");
    // Same multiplier: carry is kept across IPC syncs.
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=2\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "carry-preserving sync accepted");
    }
    pts_items[0] = 45;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                "carry-preserving frame scales");
    require_int(pts_items[0], 23, "unchanged row keeps the 0.5 carry (45@0.5 -> 23)");

    // =======================================================================
    // 4. M10: target matches are counted while scaling is disarmed.
    // =======================================================================
    SCENARIO("M10 target_matches counted while scaling is disarmed");
    require_int(configure_full(false, 0, nullptr), 0, "disabled configure accepted");
    snapshot_stats();
    {
        const int64_t matches_before_disable = stats_int(stats_buf, "target_matches");
        const int64_t skips_before_disable = stats_int(stats_buf, "target_skips");
        require_true(matches_before_disable >= 0 && skips_before_disable >= 0,
                     "target counters readable");
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_SKIP,
                    "disarmed frame skips");
        require_int(pts_items[0], 45, "disarmed frame does not mutate points");
        snapshot_stats();
        require_int(stats_int(stats_buf, "target_matches"), matches_before_disable + 1,
                    "target_matches increments while disarmed");
        require_int(stats_int(stats_buf, "target_skips"), skips_before_disable,
                    "target_skips unchanged while disarmed");
    }
    require_int(configure_default(), 0, "re-enable after M10 scenario");

    // =======================================================================
    // 5. MED-7/8 + CONTRACT #4: file-provided ps_offset/pts_offset are accepted
    //    for compatibility but NEVER committed. Only the injected
    //    FnGetOffsetInternal resolver makes the Locals fallback work.
    // =======================================================================
    SCENARIO("file ps_offset/pts_offset accepted but ignored (no ABI latch)");
    {
        require_int(
            configure_full(true, 0, "ps_offset=0\npts_offset=16\n"),
            0,
            "configure with file offsets is accepted (compat keys ignored)"
        );
        snapshot_stats();
        require_stats_str(stats_buf, "last_warn_status", "offset_override_ignored",
                          "file offsets reported as offset_override_ignored");
        require_int(stats_int(stats_buf, "restart_required"), 0,
                    "offset_override_ignored is non-latching");
        require_str_contains(stats_buf, "abi_ok=1", "offset_override_ignored keeps abi_ok=1");
        CmdReenable(nullptr); // clear the data diagnostic for the next assertions
        // CONTRACT #9: CmdReenable always leaves the hook DISARMED; re-arm with a
        // fresh configure before exercising the armed extraction path.
        require_int(configure_default(), 0, "re-arm after CmdReenable (v1.1.3 contract #9)");
        // Locals-only frame (OutParms == 0) with NO resolver injected: the Locals
        // fallback must stay OFF (data-class skip, never an ABI latch).
        struct LocalsBuf {
            uint8_t pad[0x40];
            FScriptArray ps;
            FScriptArray pts;
            uint8_t tail[16];
        } locals_buf;
        memset(&locals_buf, 0, sizeof(locals_buf));
        locals_buf.ps = { ps_items, 1, 4 };
        locals_buf.pts = { pts_items, 1, 4 };
        pts_items[0] = 45;
        frame.slots[5] = (uint64_t)(uintptr_t)&locals_buf;
        frame.slots[16] = 0;
        const int32_t locals_status = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
        require_int(locals_status, FRAME_STATUS_ERR_OUTPARM_UNAVAILABLE,
                    "Locals fallback is OFF without FnGetOffsetInternal (-14)");
        require_int(pts_items[0], 45, "no Locals mutation without a verified offset");
        snapshot_stats();
        require_int(stats_int(stats_buf, "restart_required"), 0,
                    "missing OutParms/Locals is DATA-class: no restart latch");
        require_str_contains(stats_buf, "abi_ok=1", "missing OutParms keeps abi_ok=1");
        {
            char last_warn[64];
            require_true(stats_value(stats_buf, "last_warn_status", last_warn, sizeof(last_warn)),
                         "last_warn_status present");
            require_true(
                strcmp(last_warn, "missing_outparms") == 0 ||
                    strcmp(last_warn, "outparms_unreadable") == 0 ||
                    strcmp(last_warn, "locals_unreadable") == 0,
                "missing OutParms reports a data-class warning token"
            );
        }
    }

    // =======================================================================
    // 6. MED-7 injection: with a test FnGetOffsetInternal returning 0x40/0x50
    //    the Locals fallback works (proves resolver offsets are used and the
    //    file-supplied 0/16 values are NOT).
    // =======================================================================
    SCENARIO("injected FnGetOffsetInternal makes the Locals fallback work");
    {
        CmdTestSetOffsetResolver([](uint64_t prop_addr) -> int32_t {
            if (prop_addr == g_test_ps_prop_addr) return 0x40;
            if (prop_addr == g_test_pts_prop_addr) return 0x50;
            return -1;
        });
        require_int(
            configure_full(true, 0, "ps_offset=0\npts_offset=16\n"),
            0,
            "configure with resolver + ignored file offsets accepted"
        );
        struct LocalsBuf {
            uint8_t pad[0x40];
            FScriptArray ps;
            FScriptArray pts;
            uint8_t tail[16];
        } locals_buf;
        memset(&locals_buf, 0, sizeof(locals_buf));
        locals_buf.ps = { ps_items, 1, 4 };
        locals_buf.pts = { pts_items, 1, 4 };
        pts_items[0] = 45;
        frame.slots[5] = (uint64_t)(uintptr_t)&locals_buf;
        frame.slots[16] = 0;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "Locals fallback scales with resolver offsets 0x40/0x50");
        require_int(pts_items[0], 22, "Locals fallback 45@0.5 -> 22");
        snapshot_stats();
        require_str_contains(stats_buf, "outparam_mode=2", "outparam_mode=2 (Locals path)");
        require_int(stats_int(stats_buf, "restart_required"), 0, "Locals success does not latch");
        // Removing the resolver turns the same frame back into a data-class skip.
        CmdTestSetOffsetResolver(nullptr);
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                    FRAME_STATUS_ERR_OUTPARM_UNAVAILABLE,
                    "resolver removal disables the Locals fallback again (-14)");
        snapshot_stats();
        require_int(stats_int(stats_buf, "restart_required"), 0, "resolver removal does not latch");
        CmdReenable(nullptr);
        frame.slots[5] = 0;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    }

    // =======================================================================
    // 7. Other UFunction skips cleanly and is counted as a target skip (M10)
    // =======================================================================
    SCENARIO("other UFunction skips cleanly (not_target_node)");
    require_int(configure_default(), 0, "configure for target-skip scenario");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=3\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "sync for target-skip scenario");
    }
    pts_items[0] = 45;
    ps_arr.Num = 1;
    pts_arr.Num = 1;
    frame.slots[2] = (uint64_t)(uintptr_t)fake_other_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_SKIP,
                "other UFunction skips");
    require_int(pts_items[0], 45, "other UFunction does not mutate points");
    snapshot_stats();
    require_str_contains(stats_buf, "last_skip_status=not_target_node", "last_skip_status=not_target_node");

    // =======================================================================
    // 8. ABI safety: FFrame::Object mismatch auto-disables and latches restart
    // =======================================================================
    SCENARIO("FFrame::Object mismatch latches restart_required (ABI class)");
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_ps05;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    pts_items[0] = 45;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                FRAME_STATUS_ERR_OBJECT_MISMATCH, "FFrame object mismatch detected");
    require_int(pts_items[0], 45, "FFrame object mismatch does not mutate points");
    snapshot_stats();
    require_str_contains(stats_buf, "abi_ok=0", "ABI latch clears abi_ok");
    require_int(stats_int(stats_buf, "restart_required"), 1, "ABI latch sets restart_required=1");
    require_str_contains(stats_buf, "abi_status=fframe_object_mismatch", "abi_status=fframe_object_mismatch");
    require_int(CmdConfigure(nullptr), -1, "CmdConfigure blocked while ABI latched");
    clear_latches();
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    require_int(configure_default(), 0, "successful configure after latch reset");

    // =======================================================================
    // 9. CONTRACT #2/#4(c): unreadable OutParms head is a DATA-class skip
    //    (used to latch a false ABI restart).
    // =======================================================================
    SCENARIO("unreadable OutParms head is data-class (no ABI latch)");
    pts_items[0] = 45;
    frame.slots[16] = 0x1234ULL;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                FRAME_STATUS_ERR_OUTPARM_UNAVAILABLE, "unreadable OutParms -> -14");
    require_int(pts_items[0], 45, "unreadable OutParms does not mutate points");
    snapshot_stats();
    require_int(stats_int(stats_buf, "restart_required"), 0, "unreadable OutParms does not latch");
    require_str_contains(stats_buf, "abi_ok=1", "unreadable OutParms keeps abi_ok=1");
    require_str_contains(stats_buf, "last_warn_status=outparms_unreadable",
                         "last_warn_status=outparms_unreadable");
    require_int(CmdReenable(nullptr), 0, "CmdReenable clears the data-class warning");
    snapshot_stats();
    require_str_contains(stats_buf, "warn_count=0", "CmdReenable clears warn_count");
    require_str_contains(stats_buf, "last_warn_status=none", "CmdReenable clears last_warn_status");
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;

    // =======================================================================
    // 10. M6: unaligned/garbage PlayerState pointer is per-entry sanitization
    //     (data class): skipped, counted, no restart latch, no mutation.
    // =======================================================================
    SCENARIO("M6 garbage PlayerState pointer is data-class sanitized");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=4\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "sync for garbage-ps scenario");
    }
    ps_items[0] = 0xDEADBEEFULL;
    st = process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
    require_int(st, FRAME_STATUS_OK, "garbage PlayerState does not fail the whole frame");
    require_int(pts_items[0], 45, "garbage PlayerState does not mutate points");
    snapshot_stats();
    require_int(stats_int(stats_buf, "restart_required"), 0, "garbage PlayerState does not latch");
    require_str_contains(stats_buf, "restart_kind=none", "garbage PlayerState keeps restart_kind=none");
    require_str_contains(stats_buf, "warn_count=1", "garbage PlayerState counts one warning");
    require_str_contains(stats_buf, "last_warn_status=bad_playerstate_ptr",
                         "last_warn_status=bad_playerstate_ptr");
    require_str_contains(stats_buf, "abi_ok=1", "garbage PlayerState keeps abi_ok=1");
    require_int(CmdReenable(nullptr), 0, "CmdReenable clears the data warning");
    snapshot_stats();
    require_str_contains(stats_buf, "warn_count=0", "warn_count cleared");
    ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;

    // =======================================================================
    // 11. REAL callback path through the exact std::function signature (L3)
    // =======================================================================
    SCENARIO("real callback path through the std::function signature");
    require_int(configure_default(), 0, "configure for callback scenario");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=5\n"
                    "ps=%llX|0.5000|0.5000|Hider05\n"
                    "ps=%llX|1.5000|1.5000|Hider15\n"
                    "ps=%llX|1.7000|1.7000|Hider17\n",
                    (unsigned long long)(uintptr_t)fake_ps05,
                    (unsigned long long)(uintptr_t)fake_ps15,
                    (unsigned long long)(uintptr_t)fake_ps17);
        require_int(write_multipliers(body), 0, "sync for callback scenario");
    }
    ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
    ps_items[1] = (uint64_t)(uintptr_t)fake_ps15;
    ps_items[2] = (uint64_t)(uintptr_t)fake_ps17;
    ps_arr.Num = 3; ps_arr.Max = 4;
    pts_arr.Num = 3; pts_arr.Max = 4;
    pts_items[0] = 45; pts_items[1] = 45; pts_items[2] = 45;
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    require_int(SizeScoreTestInvokeCallback(fake_hunter, &frame, nullptr), FRAME_STATUS_OK,
                "callback path scales");
    require_true(pts_items[0] == 22 && pts_items[1] == 67 && pts_items[2] == 76,
                 "callback path scales 22/67/76");
    frame.slots[2] = 0;
    require_int(SizeScoreTestInvokeCallback(fake_hunter, &frame, nullptr), FRAME_STATUS_SKIP,
                "callback path with null Node skips");
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    ps_arr.Num = 0; pts_arr.Num = 0;
    require_int(SizeScoreTestInvokeCallback(fake_hunter, &frame, nullptr), FRAME_STATUS_OK_EMPTY,
                "callback path with empty arrays reports OK_EMPTY");
    frame.slots[16] = 0x1234ULL;
    require_int(SizeScoreTestInvokeCallback(fake_hunter, &frame, nullptr),
                FRAME_STATUS_ERR_OUTPARM_UNAVAILABLE, "callback path unreadable OutParms is data-class");
    require_true(pts_items[0] == 22 && pts_items[1] == 67 && pts_items[2] == 76,
                 "callback path unreadable OutParms does not mutate points");
    clear_latches();
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;

    // =======================================================================
    // 12. Point overflow / UB prevention & valid large multiplier boundary
    // =======================================================================
    SCENARIO("point overflow and boundary safety");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=6\nps=%llX|100.0000|100.0000|Giant\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "sync for overflow scenario");
    }
    ps_arr.Num = 1; pts_arr.Num = 1;
    ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
    pts_items[0] = 1000000;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                "valid max boundary scales");
    require_int(pts_items[0], 100000000, "1,000,000 * 100.0 = 100,000,000");
    pts_items[0] = INT32_MAX;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                "INT32_MAX points are per-entry data anomaly");
    require_int(pts_items[0], INT32_MAX, "INT32_MAX points not mutated");
    snapshot_stats();
    require_str_contains(stats_buf, "last_warn_status=points_out_of_range",
                         "last_warn_status=points_out_of_range");
    require_int(stats_int(stats_buf, "restart_required"), 0, "out-of-range points do not latch");
    require_int(CmdReenable(nullptr), 0, "CmdReenable clears out-of-range warning");
    // CONTRACT #9: CmdReenable leaves the hook disarmed; re-arm before continuing.
    require_int(configure_default(), 0, "re-arm after CmdReenable in the boundary scenario");
    pts_items[0] = 1000001;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                "MAX_BASE_POINTS+1 rejected as data anomaly");
    require_int(pts_items[0], 1000001, "MAX_BASE_POINTS+1 not mutated");
    pts_items[0] = INT32_MIN;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                "negative points are not an event");
    require_int(pts_items[0], INT32_MIN, "negative points not mutated");
    clear_latches();

    // =======================================================================
    // 13. Missing / unmatched FProperty* identity fails closed (config reject)
    // =======================================================================
    SCENARIO("missing FProperty identity rejects the configure without latching");
    g_gen_counter++;
    _snprintf_s(
        cfg_buf,
        sizeof(cfg_buf),
        _TRUNCATE,
        "config_gen=%llu\nhu_fn=%llX\nps_prop=0\npts_prop=0\nenabled=1\nrounding=carry\nmin_points=0\n",
        (unsigned long long)g_gen_counter,
        (unsigned long long)(uintptr_t)fake_fn
    );
    write_ipc_with_instance_checked(cfg_path, cfg_buf);
    require_int(CmdConfigure(nullptr), -1, "configure without FProperty identity is rejected");
    snapshot_stats();
    require_str_contains(stats_buf, "last_cmd_status=missing_prop_identity",
                         "last_cmd_status=missing_prop_identity");
    require_str_contains(stats_buf, "restart_kind=none", "missing prop identity is not an ABI latch");

    // =======================================================================
    // 14. MED-8 negative + CONTRACT #8: a param-type mismatch is non-latching;
    //     a successful CmdConfigure restores abi_ok=1.
    // =======================================================================
    SCENARIO("M8 param-type mismatch is non-latching; configure restores abi_ok=1");
    {
        alignas(16) uint8_t bad_ps_prop[0x90] = {0};
        alignas(16) uint8_t bad_pts_prop[0x90] = {0};
        alignas(16) uint8_t bad_ps_inner[0x48] = {0};
        alignas(16) uint8_t bad_pts_inner[0x48] = {0};
        init_fake_array_property(bad_ps_prop, sizeof(bad_ps_prop), bad_ps_inner, 4);
        init_fake_array_property(bad_pts_prop, sizeof(bad_pts_prop), bad_pts_inner, 8);
        g_gen_counter++;
        _snprintf_s(
            cfg_buf,
            sizeof(cfg_buf),
            _TRUNCATE,
            "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=1\nrounding=carry\nmin_points=0\n",
            (unsigned long long)g_gen_counter,
            (unsigned long long)(uintptr_t)fake_fn,
            (unsigned long long)(uintptr_t)bad_ps_prop,
            (unsigned long long)(uintptr_t)bad_pts_prop
        );
        write_ipc_with_instance_checked(cfg_path, cfg_buf);
        require_int(CmdConfigure(nullptr), -1, "wrong inner element widths reject the configure");
        snapshot_stats();
        require_str_contains(stats_buf, "last_cmd_status=param_type_mismatch",
                             "last_cmd_status=param_type_mismatch");
        require_str_contains(stats_buf, "param_sizes=4,8", "param_sizes=4,8 reported");
        require_str_contains(stats_buf, "abi_status=param_type_mismatch", "abi_status=param_type_mismatch");
        require_int(stats_int(stats_buf, "restart_required"), 0, "param-type mismatch does not latch");
        // CONTRACT #8: abi_ok=0 after the failure, restored to 1 by a good configure.
        require_str_contains(stats_buf, "abi_ok=0", "param-type mismatch clears abi_ok");
        require_int(configure_default(), 0, "valid configure after param-type mismatch");
        snapshot_stats();
        require_str_contains(stats_buf, "abi_ok=1", "successful CmdConfigure restores abi_ok=1");
        require_int(stats_int(stats_buf, "restart_required"), 0, "restored configure is not latched");
    }

    // =======================================================================
    // 15. OutParms carries wrong/unrelated FProperty* -> -9 ABI latch
    // =======================================================================
    SCENARIO("unrelated OutParms FProperty pointers latch the ABI (missing_prop_identity)");
    require_int(configure_default(), 0, "configure for unrelated-OutParms scenario");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=7\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "sync for unrelated-OutParms scenario");
    }
    {
        FOutParmRec rec_bad2 = { fake_decoy_prop2, (uint8_t*)&pts_arr, nullptr };
        FOutParmRec rec_bad1 = { fake_decoy_prop1, (uint8_t*)&ps_arr, &rec_bad2 };
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_bad1;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                    FRAME_STATUS_ERR_MISSING_PROP_ID, "unrelated OutParms identified");
        require_int(pts_items[0], 45, "unrelated OutParms do not mutate points");
        clear_latches();
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    }

    // =======================================================================
    // 16. HIGH-1: enabled=1 must never arm with param_types_ok=0.
    // =======================================================================
    SCENARIO("HIGH-1 enabled=1 with unverified param types never arms scaling");
    {
        // Configure disabled with WRONG property widths: accepted (enabled=0), but
        // param_types_ok stays false. Then push enabled=1 through the multipliers
        // file: CmdSyncMultipliers must accept the roster while forcing the hook
        // disarmed (last_warn_status=mult_param_types_pending), with no ABI latch.
        alignas(16) uint8_t bad_ps_prop[0x90] = {0};
        alignas(16) uint8_t bad_pts_prop[0x90] = {0};
        alignas(16) uint8_t bad_ps_inner[0x48] = {0};
        alignas(16) uint8_t bad_pts_inner[0x48] = {0};
        init_fake_array_property(bad_ps_prop, sizeof(bad_ps_prop), bad_ps_inner, 4);
        init_fake_array_property(bad_pts_prop, sizeof(bad_pts_prop), bad_pts_inner, 8);
        g_gen_counter++;
        _snprintf_s(
            cfg_buf,
            sizeof(cfg_buf),
            _TRUNCATE,
            "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=0\nrounding=carry\nmin_points=0\n",
            (unsigned long long)g_gen_counter,
            (unsigned long long)(uintptr_t)fake_fn,
            (unsigned long long)(uintptr_t)bad_ps_prop,
            (unsigned long long)(uintptr_t)bad_pts_prop
        );
        write_ipc_with_instance_checked(cfg_path, cfg_buf);
        require_int(CmdConfigure(nullptr), 0, "disabled configure with unverified widths accepted");
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=8\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0,
                    "multipliers with enabled=1 accepted but disarmed (param_types_pending)");
        snapshot_stats();
        require_str_contains(stats_buf, "last_warn_status=mult_param_types_pending",
                             "last_warn_status=mult_param_types_pending");
        require_str_contains(stats_buf, "enabled=0", "hook stays disarmed despite enabled=1 IPC");
        require_int(stats_int(stats_buf, "restart_required"), 0, "param_types_pending does not latch");
        require_str_contains(stats_buf, "abi_ok=1", "param_types_pending keeps abi_ok=1");
        // Frame is skipped (no scaling) while pending.
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        ps_arr.Num = 1; pts_arr.Num = 1;
        pts_items[0] = 45;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_SKIP,
                    "unarmed hook skips the frame");
        require_int(pts_items[0], 45, "unarmed hook does not mutate points");
        require_int(CmdReenable(nullptr), 0, "CmdReenable clears the pending diagnostic");
        require_int(configure_default(), 0, "restore a fully verified configure");
    }

    // =======================================================================
    // 17. IPC error paths preserve prior valid state and return nonzero errors.
    // =======================================================================
    SCENARIO("IPC errors preserve the previous valid state");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=9\nps=%llX|0.5000|0.5000|Good\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "baseline sync accepted");
    }
    snapshot_stats();
    {
        // CONTRACT #7: multipliers owned by another process instance are rejected
        // with the non-latching foreign_config_instance AND reset the effective
        // enablement: the hook never scales with a file it cannot prove belongs
        // to this process. The previous roster table itself is kept.
        char instance_id[64];
        require_true(stats_value(stats_buf, "instance_id", instance_id, sizeof(instance_id)),
                     "instance_id present in stats");
        char foreign_mult[1024];
        g_mult_gen_counter++;
        _snprintf_s(
            foreign_mult,
            sizeof(foreign_mult),
            _TRUNCATE,
            "mult_gen=%llu\nenabled=1\nround_token=9\ninstance_id=DEADBEEF\nps=%llX|2.0000|2.0000|Foreign\n",
            (unsigned long long)g_mult_gen_counter,
            (unsigned long long)(uintptr_t)fake_ps05
        );
        write_checked_ipc(mult_path, foreign_mult); // deliberately foreign token
        require_int(CmdSyncMultipliers(nullptr), -1, "foreign-instance multipliers rejected");
        snapshot_stats();
        require_str_contains(stats_buf, "last_cmd_status=foreign_config_instance",
                             "last_cmd_status=foreign_config_instance");
        require_int(stats_int(stats_buf, "restart_required"), 0, "foreign instance does not latch");
        require_str_contains(stats_buf, "abi_ok=1", "foreign instance keeps abi_ok=1");
        require_str_contains(stats_buf, "mult=0.5000", "previous roster table stays visible");
        require_str_contains(stats_buf, "label=Good", "previous label stays visible");
        require_int(stats_int(stats_buf, "enabled"), 0,
                    "foreign instance resets effective enablement (never scale with that file)");
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        pts_items[0] = 45;
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_SKIP,
                    "foreign file never scales points");
        require_int(pts_items[0], 45, "foreign file leaves points untouched");
        // Re-arm with a current-instance configure + roster commit.
        require_int(configure_default(), 0, "configure after the foreign rejection");
    }
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=9\nps=%llX|0.5000|0.5000|Good\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "current-instance roster accepted after foreign rejection");
        snapshot_stats();
        require_str_contains(stats_buf, "enabled=1", "current-instance roster re-arms scaling");
    }
    // Malformed multiplier row -> rejected, prior multiplier remains active.
    {
        char malformed[512];
        g_mult_gen_counter++;
        _snprintf_s(malformed, sizeof(malformed), _TRUNCATE,
                    "mult_gen=%llu\nenabled=1\nround_token=9\nps=NOT_HEX|0.5|0.5|Bad\n",
                    (unsigned long long)g_mult_gen_counter);
        write_ipc_with_instance_raw(mult_path, malformed); // corrupt on purpose: no checksum
        require_int(CmdSyncMultipliers(nullptr), -1, "malformed multiplier row rejected");
        snapshot_stats();
        require_str_contains(stats_buf, "last_cmd_status=mult_unreadable",
                             "malformed multipliers report the data-class mult_unreadable status");
        require_str_contains(stats_buf, "last_warn_status=mult_bad_row",
                             "specific parse detail stays in last_warn_status");
        require_int(stats_int(stats_buf, "round_token"), 9,
                    "malformed multipliers do not advance the round token");
        require_int(stats_int(stats_buf, "restart_required"), 0,
                    "mult_unreadable is non-latching");
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        pts_items[0] = 45;
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "prior roster still scales after malformed IPC");
        require_int(pts_items[0], 22, "prior roster 45@0.5 still scales to 22");
    }
    // M14: absurd `size` is rejected instead of overflowing the formatter.
    {
        char body[1024];
        g_mult_gen_counter++;
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "mult_gen=%llu\nenabled=1\nround_token=9\nps=%llX|0.5000|1e300|Huge\n",
                    (unsigned long long)g_mult_gen_counter,
                    (unsigned long long)(uintptr_t)fake_ps05);
        write_ipc_with_instance_checked(mult_path, body);
        require_int(CmdSyncMultipliers(nullptr), -1, "absurd size rejected");
        snapshot_stats();
        require_str_contains(stats_buf, "last_cmd_status=mult_unreadable",
                             "absurd size is mult_unreadable (data class)");
        require_str_contains(stats_buf, "last_warn_status=mult_size_out_of_range",
                             "last_warn_status=mult_size_out_of_range");
    }
    // M14: an over-long IPC line is rejected instead of overflowing a buffer.
    {
        char long_line[2048];
        memset(long_line, 'a', sizeof(long_line) - 1);
        long_line[sizeof(long_line) - 1] = '\0';
        write_ipc_with_instance_raw(mult_path, long_line);
        require_int(CmdSyncMultipliers(nullptr), -1, "over-long IPC line rejected");
        snapshot_stats();
        require_str_contains(stats_buf, "last_cmd_status=mult_unreadable",
                             "over-long line is mult_unreadable (data class)");
        require_str_contains(stats_buf, "last_warn_status=mult_line_too_long",
                             "last_warn_status=mult_line_too_long");
    }
    // L5: control bytes in an IPC label are rejected.
    {
        char body[1024];
        g_mult_gen_counter++;
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "mult_gen=%llu\nenabled=1\nround_token=9\nps=%llX|0.5000|0.5000|Bad\x01Label\n",
                    (unsigned long long)g_mult_gen_counter,
                    (unsigned long long)(uintptr_t)fake_ps05);
        write_ipc_with_instance_checked(mult_path, body);
        require_int(CmdSyncMultipliers(nullptr), -1, "control byte in label rejected");
        snapshot_stats();
        require_str_contains(stats_buf, "last_cmd_status=mult_unreadable",
                             "control byte is mult_unreadable (data class)");
        require_str_contains(stats_buf, "last_warn_status=control_byte_in_label",
                             "last_warn_status=control_byte_in_label");
    }
    // M6 data class: an out-of-range multiplier is clamped and counted as
    // `mult_invalid` without latching a restart.
    {
        char body[1024];
        g_mult_gen_counter++;
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "mult_gen=%llu\nenabled=1\nround_token=10\nps=%llX|250.0000|0.5000|Big\n",
                    (unsigned long long)g_mult_gen_counter,
                    (unsigned long long)(uintptr_t)fake_ps05);
        write_ipc_with_instance_checked(mult_path, body);
        require_int(CmdSyncMultipliers(nullptr), 0, "clamped multiplier accepted");
        snapshot_stats();
        require_str_contains(stats_buf, "last_warn_status=mult_invalid", "last_warn_status=mult_invalid");
        require_int(stats_int(stats_buf, "restart_required"), 0, "clamped multiplier does not latch");
        require_str_contains(stats_buf, "abi_ok=1", "clamped multiplier keeps abi_ok=1");
        require_int(CmdReenable(nullptr), 0, "CmdReenable clears clamped-multiplier warning");
    }

    // =======================================================================
    // 18. L2: a host process locale with a comma separator must not break
    //     parsing. LOW-17(a): the skip is machine-readable for the runner.
    // =======================================================================
    SCENARIO("L2 comma-locale parsing (optional gate)");
    {
        const char* old_numeric = setlocale(LC_NUMERIC, nullptr);
        char saved[128];
        strncpy_s(saved, sizeof(saved), old_numeric ? old_numeric : "C", _TRUNCATE);
        if (setlocale(LC_NUMERIC, "German_Germany.1252") != nullptr) {
            char body[1024];
            g_mult_gen_counter++;
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "mult_gen=%llu\nenabled=1\nround_token=11\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)g_mult_gen_counter,
                        (unsigned long long)(uintptr_t)fake_ps05);
            write_ipc_with_instance_checked(mult_path, body);
            require_int(CmdSyncMultipliers(nullptr), 0, "comma-locale sync accepted");
            frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
            ps_arr.Num = 1;
            pts_arr.Num = 1;
            ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
            pts_items[0] = 45;
            require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                        "comma-locale frame scales");
            require_int(pts_items[0], 22, "comma-locale 45@0.5 -> 22");
        } else {
            printf("SKIP: native L2 comma-locale test\n");
            fflush(stdout);
        }
        setlocale(LC_NUMERIC, saved);
    }

    // =======================================================================
    // 19. Unwritable stats.txt (directory collision) -> CmdWriteStats returns -1
    // =======================================================================
    SCENARIO("unwritable stats.txt (directory collision) returns -1");
    DeleteFileW(stats_path);
    require_true(CreateDirectoryW(stats_path, nullptr) != 0, "stats.txt path converted to a directory");
    require_int(CmdWriteStats(nullptr), -1, "CmdWriteStats returns -1 on unwritable stats path");
    RemoveDirectoryW(stats_path);
    require_int(CmdWriteStats(nullptr), 0, "CmdWriteStats succeeds after the collision is removed");

    // =======================================================================
    // 20. Contract v1.1.3 #8: CmdDisable is a NON-LATCHING terminal revoke. It
    //     clears enabled+lease, reports `disabled` and never latches the ABI, so
    //     Lua's revoke-recovery path (CmdReenable + fresh config + roster)
    //     re-arms without a game restart. A genuine ABI fault still latches.
    // =======================================================================
    SCENARIO("CmdDisable is a non-latching revoke; a genuine ABI fault still latches");
    clear_latches();
    require_int(configure_default(), 0, "configure before CmdDisable");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=93\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "roster before CmdDisable");
    }
    require_int(CmdDisable(nullptr), 0, "CmdDisable returns 0");
    snapshot_stats();
    require_str_contains(stats_buf, "abi_ok=0", "CmdDisable clears abi_ok");
    require_str_contains(stats_buf, "abi_status=disabled_by_lua", "abi_status=disabled_by_lua");
    require_int(stats_int(stats_buf, "restart_required"), 0, "CmdDisable never latches the ABI");
    require_str_contains(stats_buf, "restart_kind=none", "CmdDisable keeps restart_kind=none");
    require_str_contains(stats_buf, "enabled=0", "CmdDisable disarms enabled");
    require_str_contains(stats_buf, "last_cmd_status=disabled",
                         "CmdDisable reports last_cmd_status=disabled");
    require_int(stats_int(stats_buf, "lease_expired"), 0, "CmdDisable clears the lease state");
    require_str_contains(stats_buf, "param_types_ok=0",
                         "CmdDisable invalidates the verified parameter snapshot");
    // A stray enabling sync alone must not resurrect scaling after a revoke.
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=93\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "stray enabling sync accepted but disarmed");
    }
    ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
    ps_arr.Num = 1;
    pts_arr.Num = 1;
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    pts_items[0] = 45;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_SKIP,
                "a sync alone does not re-arm after CmdDisable");
    require_int(pts_items[0], 45, "revoked hook does not mutate points");
    // Lua revoke recovery: CmdReenable + a fresh config + roster must re-arm.
    require_int(CmdReenable(nullptr), 0, "CmdReenable after a CmdDisable revoke succeeds");
    require_int(configure_default(), 0, "configure after the revoke");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=93\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "roster after the revoke");
    }
    ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
    ps_arr.Num = 1;
    pts_arr.Num = 1;
    frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    pts_items[0] = 45;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                "revoke recovery scales again after reenable + fresh sync");
    require_int(pts_items[0], 22, "revoke recovery 45@0.5 -> 22");
    // A genuine ABI-class fault still latches the process restart.
    frame.slots[3] = (uint64_t)(uintptr_t)fake_ps05; // FFrame::Object mismatch
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                FRAME_STATUS_ERR_OBJECT_MISMATCH, "genuine ABI fault detected");
    snapshot_stats();
    require_int(stats_int(stats_buf, "restart_required"), 1,
                "genuine ABI fault latches restart_required=1");
    require_int(CmdConfigure(nullptr), -1, "genuine ABI latch blocks CmdConfigure");
    snapshot_stats();
    require_str_contains(stats_buf, "last_cmd_status=restart_required",
                         "last_cmd_status=restart_required");
    require_int(CmdReenable(nullptr), -1, "CmdReenable must not clear a genuine ABI latch");
    clear_latches();
    frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;

    // =======================================================================
    // 21. M7 belt-and-braces: no GameThread guard => hard fail closed, no mutation
    // =======================================================================
    SCENARIO("M7 missing GameThread guard fails closed and latches");
    require_int(configure_default(), 0, "configure for M7 scenario");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=12\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "sync for M7 scenario");
    }
    CmdTestSetGameThreadGuard(0);
    frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    ps_arr.Num = 1;
    pts_arr.Num = 1;
    pts_items[0] = 45;
    require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                FRAME_STATUS_ERR_NOT_GAME_THREAD, "missing GameThread guard fails closed");
    require_int(pts_items[0], 45, "missing GameThread guard does not mutate points");
    snapshot_stats();
    require_str_contains(stats_buf, "abi_status=missing_is_in_game_thread_export",
                         "abi_status=missing_is_in_game_thread_export");
    require_int(stats_int(stats_buf, "restart_required"), 1, "missing GameThread guard latches");
    clear_latches();

    // =======================================================================
    // 22. CONTRACT #3: successful CmdConfigure restores abi_ok=1 (current-state
    //     semantics, not history) and never re-latches by itself.
    // =======================================================================
    SCENARIO("CONTRACT #3 abi_ok reflects CURRENT ability, restored by CmdConfigure");
    {
        // Put the process into a soft-disarmed state: data diagnostics + a
        // non-latching abort, then a good configure must report abi_ok=1.
        for (int i = 0; i < 3; i++) {
            frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
            ps_items[0] = 0xDEADBEEFULL;
            ps_arr.Num = 1;
            pts_arr.Num = 1;
            pts_items[0] = 45;
            process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
            CmdReenable(nullptr);
        }
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        require_int(configure_default(), 0, "good configure after data anomalies");
        snapshot_stats();
        require_str_contains(stats_buf, "abi_ok=1", "good configure restores abi_ok=1");
        require_int(stats_int(stats_buf, "restart_required"), 0, "good configure does not latch");
    }

    // =======================================================================
    // 23. CONTRACT #2 non-latching: outparm scan limit (-12).
    // =======================================================================
    SCENARIO("outparm scan limit is data-class and non-latching (-12)");
    require_int(configure_default(), 0, "configure for scan-limit scenario");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=13\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "sync for scan-limit scenario");
    }
    {
        FOutParmRec scan_nodes[MAX_OUTPARM_NODES + 8];
        alignas(16) uint8_t scan_props[MAX_OUTPARM_NODES + 8][64] = {};
        for (int i = 0; i < MAX_OUTPARM_NODES + 8; i++) {
            scan_nodes[i].Property = (void*)scan_props[i];
            scan_nodes[i].PropAddr = (uint8_t*)&pts_arr;
            scan_nodes[i].Next = (i + 1 < MAX_OUTPARM_NODES + 8) ? &scan_nodes[i + 1] : nullptr;
        }
        frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
        frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        frame.slots[16] = (uint64_t)(uintptr_t)&scan_nodes[0];
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                    FRAME_STATUS_ERR_OUTPARM_SCAN_LIMIT, "over-long OutParm chain hits the scan limit (-12)");
        require_int(pts_items[0], 45, "scan-limit skip does not mutate points");
        snapshot_stats();
        require_str_contains(stats_buf, "last_warn_status=outparm_scan_limit",
                             "last_warn_status=outparm_scan_limit");
        require_int(stats_int(stats_buf, "restart_required"), 0, "scan limit is non-latching");
        require_str_contains(stats_buf, "abi_ok=1", "scan limit keeps abi_ok=1");
        require_int(CmdReenable(nullptr), 0, "CmdReenable clears the scan-limit warning");
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
    }

    // =======================================================================
    // 24. CONTRACT #3: duplicate ps= rows are accepted with a diagnostic.
    // =======================================================================
    SCENARIO("duplicate ps= rows accepted with mult_duplicate_row diagnostic");
    {
        char body[1024];
        g_mult_gen_counter++;
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "mult_gen=%llu\nenabled=1\nround_token=14\n"
                    "ps=%llX|0.5000|0.5000|Hider05\n"
                    "ps=%llX|2.0000|2.0000|HiderDup\n",
                    (unsigned long long)g_mult_gen_counter,
                    (unsigned long long)(uintptr_t)fake_ps05,
                    (unsigned long long)(uintptr_t)fake_ps05);
        write_ipc_with_instance_checked(mult_path, body);
        require_int(CmdSyncMultipliers(nullptr), 0, "duplicate-row multipliers accepted");
        snapshot_stats();
        require_str_contains(stats_buf, "last_warn_status=mult_duplicate_row",
                             "last_warn_status=mult_duplicate_row");
        require_int(stats_int(stats_buf, "restart_required"), 0, "duplicate row is non-latching");
        require_int(stats_int(stats_buf, "roster_rows"), 2, "roster_rows counts the ps= rows in the file");
        require_int(CmdReenable(nullptr), 0, "CmdReenable clears the duplicate-row warning");
    }

    // =======================================================================
    // 25. CONTRACT #3: mult_empty_roster keeps the previous roster + carry and
    //     reports roster_rows=0.
    // =======================================================================
    SCENARIO("empty roster keeps previous roster and carry (mult_empty_roster)");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=15\nps=%llX|0.5000|0.5000|Hider05\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "sync before the empty roster");
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "frame before the empty roster");
        require_int(pts_items[0], 22, "carry started (45@0.5 -> 22)");
        // Empty-roster multipliers file (rows == 0) while enabled.
        {
            char empty_body[512];
            g_mult_gen_counter++;
            _snprintf_s(empty_body, sizeof(empty_body), _TRUNCATE,
                        "mult_gen=%llu\nenabled=1\nround_token=15\n",
                        (unsigned long long)g_mult_gen_counter);
            write_ipc_with_instance_checked(mult_path, empty_body);
            require_int(CmdSyncMultipliers(nullptr), 0, "empty roster sync accepted");
            snapshot_stats();
            require_str_contains(stats_buf, "last_warn_status=mult_empty_roster",
                                 "last_warn_status=mult_empty_roster");
            require_int(stats_int(stats_buf, "roster_rows"), 0, "roster_rows=0 for an empty-roster file");
            require_int(stats_int(stats_buf, "restart_required"), 0, "empty roster is non-latching");
            // The previous roster (and its 0.5 carry) must still be active.
            pts_items[0] = 45;
            require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                        "previous roster still scales after empty-roster sync");
            require_int(pts_items[0], 23, "carry preserved across mult_empty_roster (45@0.5 -> 23)");
        }
        require_int(CmdReenable(nullptr), 0, "CmdReenable clears the empty-roster warning");
    }

    // =======================================================================
    // 26. CONTRACT #3 / LOW-14a: stale generations are rejected non-latching.
    // =======================================================================
    SCENARIO("stale config_gen/mult_gen rejected without latching");
    {
        require_int(configure_default(), 0, "fresh configure before stale-generation test");
        // A config with an OLDER config_gen must be rejected, not applied.
        uint64_t stale_gen = g_gen_counter - 2;
        _snprintf_s(
            cfg_buf,
            sizeof(cfg_buf),
            _TRUNCATE,
            "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=1\nrounding=carry\nmin_points=0\n",
            (unsigned long long)stale_gen,
            (unsigned long long)(uintptr_t)fake_fn,
            (unsigned long long)(uintptr_t)fake_ps_prop,
            (unsigned long long)(uintptr_t)fake_pts_prop
        );
        write_ipc_with_instance_checked(cfg_path, cfg_buf);
        require_int(CmdConfigure(nullptr), -1, "stale config_gen rejected");
        snapshot_stats();
        require_str_contains(stats_buf, "last_cmd_status=config_gen_stale",
                             "last_cmd_status=config_gen_stale");
        require_int(stats_int(stats_buf, "restart_required"), 0, "stale config_gen is non-latching");
        require_str_contains(stats_buf, "abi_ok=1", "stale config_gen keeps abi_ok=1");
        require_int(CmdReenable(nullptr), 0, "CmdReenable clears config_gen_stale warning");
        // Same for an older mult_gen.
        {
            char body[1024];
            char stale_mult[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=16\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "fresh mult sync before stale test");
            _snprintf_s(stale_mult, sizeof(stale_mult), _TRUNCATE,
                        "mult_gen=1\nenabled=1\nround_token=16\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            write_ipc_with_instance_checked(mult_path, stale_mult);
            require_int(CmdSyncMultipliers(nullptr), -1, "stale mult_gen rejected");
            snapshot_stats();
            require_str_contains(stats_buf, "last_cmd_status=mult_gen_stale",
                                 "last_cmd_status=mult_gen_stale");
            require_int(stats_int(stats_buf, "restart_required"), 0, "stale mult_gen is non-latching");
        }
        require_int(CmdReenable(nullptr), 0, "CmdReenable clears mult_gen_stale warning");
        require_int(configure_default(), 0, "fresh configure after stale-generation test");
    }

    // =======================================================================
    // 27. MED-22(a): min_points end-to-end through config -> IPC -> native, and
    //     carry reset when the multiplier changes (native roster behaviour).
    // =======================================================================
    SCENARIO("MED-22(a) min_points end-to-end + carry reset on multiplier change");
    {
        require_int(configure_full(true, 1, nullptr), 0, "configure with min_points=1");
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=17\nps=%llX|0.5000|0.5000|Tiny\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "sync with 0.5x for min_points");
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        pts_items[0] = 1;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "min_points frame scales");
        require_int(pts_items[0], 1, "min_points=1 clamps 1*0.5=0 up to 1");
        // min_points=0 restores normal rounding.
        require_int(configure_full(true, 0, nullptr), 0, "configure with min_points=0 again");
        pts_items[0] = 1;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "min_points=0 frame scales");
        require_int(pts_items[0], 0, "min_points=0 leaves 1*0.5=0");
        pts_items[0] = 1;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "min_points=0 second frame scales");
        require_int(pts_items[0], 1, "carry from the previous tick makes 1*0.5 -> 1");
        // Carry reset when the multiplier changes: 45@0.5 ticks twice (22+23),
        // then the roster multiplier changes to 1.5 -> fresh carry (45->67, not 68).
        {
            char body05[1024];
            _snprintf_s(body05, sizeof(body05), _TRUNCATE,
                        "enabled=1\nround_token=18\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body05), 0, "sync 0.5x for carry-reset test");
            pts_items[0] = 45;
            require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                        "0.5x frame 1");
            require_int(pts_items[0], 22, "0.5x frame 1 -> 22 (carry 0.5)");
            pts_items[0] = 45;
            require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                        "0.5x frame 2");
            require_int(pts_items[0], 23, "0.5x frame 2 -> 23 (carry 0)");
            char body15[1024];
            _snprintf_s(body15, sizeof(body15), _TRUNCATE,
                        "enabled=1\nround_token=18\nps=%llX|1.5000|1.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body15), 0, "sync 1.5x for carry-reset test");
            pts_items[0] = 45;
            require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                        "multiplier-change frame");
            require_int(pts_items[0], 67, "multiplier change resets carry (45@1.5 -> 67, not 68)");
        }
        require_int(configure_full(true, 0, nullptr), 0, "restore min_points=0 configure");
        require_int(CmdReenable(nullptr), 0, "clear data diagnostics before stress test");
    }

    // =======================================================================
    // 28. CONTRACT #7 / MED-14: entry_misses + last_miss_status=missing_entry
    //     for a frame whose PlayerState has no roster entry.
    // =======================================================================
    SCENARIO("entry_misses/last_miss_status track frames without a roster entry");
    {
        require_int(configure_default(), 0, "configure for entry-misses scenario");
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=19\nps=%llX|0.5000|0.5000|Known\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "single-row roster for entry-misses scenario");
        snapshot_stats();
        const int64_t misses_before = stats_int(stats_buf, "entry_misses");
        require_true(misses_before >= 0, "entry_misses readable");
        // Frame PlayerStates contain a pointer that has no roster row.
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps15; // not in this roster
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        pts_items[0] = 45;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "frame with an unknown PlayerState is data-class");
        snapshot_stats();
        require_int(stats_int(stats_buf, "entry_misses"), misses_before + 1,
                    "entry_misses increments for a missing roster entry");
        require_stats_str(stats_buf, "last_miss_status", "missing_entry", "last_miss_status=missing_entry");
        require_int(stats_int(stats_buf, "restart_required"), 0, "missing roster entry is non-latching");
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        CmdTestResetLatch();
        CmdTestSetGameThreadGuard(1);
        snapshot_stats();
        require_str_contains(stats_buf, "last_miss_status=none", "CmdTestResetLatch clears last_miss_status");
    }

    // =======================================================================
    // 29. Concurrent reload + callback stress test (data-race / torn config)
    //     + NIT-10a: the thread is joined and its stack context stays alive.
    // =======================================================================
    SCENARIO("concurrent reload + callback stress (thread joined)");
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
            write_ipc_with_instance_checked(sc->cfg_path, cfg_buf2);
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
            write_ipc_with_instance_checked(sc->mult_path, mult_buf2);
            if (CmdSyncMultipliers(nullptr) != 0) InterlockedIncrement(&sc->failures);
        }
        return 0;
    };

    require_int(configure_default(), 0, "configure before stress test");
    {
        char body[1024];
        _snprintf_s(body, sizeof(body), _TRUNCATE,
                    "enabled=1\nround_token=20\nps=%llX|0.5000|0.5000|HiderStress\n",
                    (unsigned long long)(uintptr_t)fake_ps05);
        require_int(write_multipliers(body), 0, "sync before stress test");
    }

    {
        HANDLE hThread = CreateThread(nullptr, 0, stress_thread, &sctx, 0, nullptr);
        require_true(hThread != nullptr, "stress thread created");

        ps_arr.Num = 1;
        pts_arr.Num = 1;
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        for (int iter = 0; iter < 1500; iter++) {
            pts_items[0] = 40;
            int32_t cst = SizeScoreTestInvokeCallback(fake_hunter, &frame, nullptr);
            require_true(cst == FRAME_STATUS_OK, "stress callback returns OK");
            // Must strictly match either 0.5x (20) or 2.0x (80), never torn/garbage.
            require_true(pts_items[0] == 20 || pts_items[0] == 80,
                         "stress frame is never torn (0.5x or 2.0x only)");
        }
        InterlockedExchange(&sctx.stop_flag, 1);
        // NIT-10a: check WaitForSingleObject's result and only free the stack
        // context / handle AFTER the thread has definitely terminated.
        DWORD wait_rc = WaitForSingleObject(hThread, 30000);
        require_true(wait_rc == WAIT_OBJECT_0, "stress thread joined within 30 s");
        CloseHandle(hThread);
        require_int((long long)sctx.failures, 0, "stress thread recorded no configure/sync failures");
    }
    snapshot_stats();
    require_str_contains(stats_buf, "abi_errors=0", "stress test has abi_errors=0");
    require_int(stats_int(stats_buf, "restart_required"), 0, "stress test does not latch");

    require_int(CmdResetStats(nullptr), 0, "CmdResetStats returns 0");

    // =======================================================================
    // 30. Finding 06: a negative ABI re-check invalidates the scaling permission
    //     AND the verified parameter snapshot under one lock; the frame handler
    //     re-checks the state before writing and scaling re-arms only after a
    //     successful configure + a current roster commit.
    // =======================================================================
    SCENARIO("finding 06 negative ABI recheck disarms and invalidates the verified snapshot");
    {
        clear_latches();
        require_int(configure_default(), 0, "configure enabled before the ABI recheck");
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=21\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "roster before the ABI recheck");
        }
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
        frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "baseline frame scales while enabled");
        require_int(pts_items[0], 22, "baseline 45@0.5 -> 22");
        {
            // Inject param_type_mismatch with a configure that asks for enabled=1.
            alignas(16) uint8_t bad_ps_prop[0x90] = {0};
            alignas(16) uint8_t bad_pts_prop[0x90] = {0};
            alignas(16) uint8_t bad_ps_inner[0x48] = {0};
            alignas(16) uint8_t bad_pts_inner[0x48] = {0};
            init_fake_array_property(bad_ps_prop, sizeof(bad_ps_prop), bad_ps_inner, 4);
            init_fake_array_property(bad_pts_prop, sizeof(bad_pts_prop), bad_pts_inner, 8);
            g_gen_counter++;
            _snprintf_s(
                cfg_buf,
                sizeof(cfg_buf),
                _TRUNCATE,
                "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\n"
                "enabled=1\nrounding=carry\nmin_points=0\n",
                (unsigned long long)g_gen_counter,
                (unsigned long long)(uintptr_t)fake_fn,
                (unsigned long long)(uintptr_t)bad_ps_prop,
                (unsigned long long)(uintptr_t)bad_pts_prop
            );
            write_ipc_with_instance_checked(cfg_path, cfg_buf);
            require_int(CmdConfigure(nullptr), -1, "param-type mismatch rejects the enabling configure");
        }
        snapshot_stats();
        require_str_contains(stats_buf, "last_cmd_status=param_type_mismatch",
                             "negative ABI recheck reports param_type_mismatch");
        require_str_contains(stats_buf, "abi_ok=0", "negative ABI recheck clears abi_ok");
        require_int(stats_int(stats_buf, "enabled"), 0,
                    "negative ABI recheck invalidates the scaling permission");
        require_str_contains(stats_buf, "param_types_ok=0",
                             "negative ABI recheck invalidates the verified parameter snapshot");
        require_int(stats_int(stats_buf, "restart_required"), 0,
                    "negative ABI recheck does not latch a restart");
        // The frame handler re-checks the invalidated state before writing points.
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_SKIP,
                    "frame skipped after the negative ABI recheck");
        require_int(pts_items[0], 45, "original points preserved after the negative ABI recheck");
        // A successful ABI re-check alone must not re-arm scaling without a
        // current roster commit.
        require_int(configure_default(), 0, "successful ABI recheck (configure) accepted");
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_SKIP,
                    "hook waits for a current roster commit before re-arming");
        require_int(pts_items[0], 45, "no mutation before the roster commit");
        snapshot_stats();
        require_int(stats_int(stats_buf, "enabled"), 0,
                    "enabled stays 0 until the roster commit");
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=22\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "current roster commit after the ABI recheck");
        }
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "recovery: frame scales after recheck + roster commit");
        require_int(pts_items[0], 22, "recovery 45@0.5 -> 22 (fresh round clears carry)");
        snapshot_stats();
        require_str_contains(stats_buf, "abi_ok=1", "recovery restores abi_ok=1");
        require_str_contains(stats_buf, "enabled=1", "recovery re-arms enabled");
        require_int(stats_int(stats_buf, "restart_required"), 0, "recovery does not latch");
    }

    // =======================================================================
    // 31. Contract v1.1.3: lease expiry stops scoring without latching; a sync
    //     alone must not re-arm and a fresh accepted configure does.
    // =======================================================================
    SCENARIO("contract lease expiry stops scoring; a fresh configure re-arms");
    {
        clear_latches();
        require_int(configure_default(), 0, "configure for the lease scenario");
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=30\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "roster for the lease scenario");
        }
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "armed frame scales before the lease expiry");
        require_int(pts_items[0], 22, "45@0.5 -> 22 before the lease expiry");
        CmdTestExpireLease();
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_SKIP,
                    "expired lease stops scoring");
        require_int(pts_items[0], 45, "expired lease preserves the original points");
        snapshot_stats();
        require_int(stats_int(stats_buf, "enabled"), 0, "expired lease disarms enabled");
        require_int(stats_int(stats_buf, "lease_expired"), 1, "stats lease_expired=1");
        require_str_contains(stats_buf, "last_cmd_status=lease_expired",
                             "last_cmd_status=lease_expired");
        require_str_contains(stats_buf, "last_warn_status=lease_expired",
                             "one warning per expiry: last_warn_status=lease_expired");
        require_int(stats_int(stats_buf, "restart_required"), 0, "lease expiry is non-latching");
        // A sync alone must NOT re-arm an expired lease.
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=30\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "sync accepted while the lease is expired");
        }
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_SKIP,
                    "a sync alone does not re-arm an expired lease");
        require_int(pts_items[0], 45, "still no mutation after the sync-only attempt");
        snapshot_stats();
        require_int(stats_int(stats_buf, "enabled"), 0, "enabled still 0 after the sync-only attempt");
        require_int(stats_int(stats_buf, "lease_expired"), 1, "lease_expired still 1");
        // A fresh accepted configure re-arms the lease.
        require_int(configure_default(), 0, "fresh configure re-arms the lease");
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "re-armed frame scales again");
        require_int(pts_items[0], 23, "carry preserved across the lease expiry (45@0.5 + 0.5 -> 23)");
        snapshot_stats();
        require_int(stats_int(stats_buf, "lease_expired"), 0, "fresh configure clears lease_expired");
        require_int(stats_int(stats_buf, "enabled"), 1, "fresh configure re-arms enabled");
    }

    // =======================================================================
    // 32. Finding 10: CmdReenable clears the data quarantine, reports
    //     restart_required=0 / restart_kind=none / reenabled, forces enabled=0
    //     and increments the new reenable_count stats field.
    // =======================================================================
    SCENARIO("CmdReenable clears the data quarantine with enabled=0 and reenable_count++");
    {
        clear_latches();
        require_int(configure_default(), 0, "configure for the reenable scenario");
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=40\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "roster for the reenable scenario");
        }
        snapshot_stats();
        const int64_t reenable_before = stats_int(stats_buf, "reenable_count");
        require_true(reenable_before >= 0, "reenable_count readable");
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
        frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        for (int i = 0; i < DATA_WARN_LATCH_LIMIT; i++) {
            ps_items[0] = 0xDEADBEEFULL;
            pts_items[0] = 45;
            process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr);
        }
        snapshot_stats();
        require_int(stats_int(stats_buf, "restart_required"), 0,
                    "data quarantine never asks for a restart");
        require_str_contains(stats_buf, "restart_kind=data", "data quarantine reports restart_kind=data");
        require_int(stats_int(stats_buf, "enabled"), 0, "data quarantine disarms scaling");
        require_int(CmdReenable(nullptr), 0, "CmdReenable clears the data quarantine");
        snapshot_stats();
        require_int(stats_int(stats_buf, "reenable_count"), reenable_before + 1,
                    "CmdReenable increments reenable_count");
        require_int(stats_int(stats_buf, "restart_required"), 0,
                    "CmdReenable reports restart_required=0");
        require_str_contains(stats_buf, "restart_kind=none", "CmdReenable reports restart_kind=none");
        require_int(stats_int(stats_buf, "enabled"), 0, "CmdReenable leaves the hook disarmed");
        require_str_contains(stats_buf, "last_cmd_status=reenabled",
                             "CmdReenable reports last_cmd_status=reenabled");
        require_str_contains(stats_buf, "warn_count=0", "CmdReenable clears the warning counters");
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_SKIP,
                    "recovery stays disarmed until a fresh configure/roster");
        require_int(pts_items[0], 45, "no mutation before the fresh sync");
        require_int(configure_default(), 0, "configure after CmdReenable");
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=41\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "roster commit after CmdReenable");
        }
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "scaling recovers after CmdReenable + fresh sync");
        require_int(pts_items[0], 22, "recovered 45@0.5 -> 22");
    }

    // =======================================================================
    // 33. Finding 11: a round-token change with an EMPTY roster discards the old
    //     players and all per-player carry (roster_rows=0 acknowledged), and the
    //     next roster of that round starts with zero carry.
    // =======================================================================
    SCENARIO("round-token change with an empty roster clears old players and carry");
    {
        clear_latches();
        require_int(configure_default(), 0, "configure for the round-reset scenario");
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=50\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "old-round roster accepted");
        }
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
        frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "old-round frame scales");
        require_int(pts_items[0], 22, "old-round 45@0.5 -> 22");
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "old-round frame 2 scales");
        require_int(pts_items[0], 23, "old-round carry produces 23");
        snapshot_stats();
        const int64_t misses_before = stats_int(stats_buf, "entry_misses");
        {
            // Authoritative EMPTY roster of a NEW round: accepted, roster_rows=0.
            char body[512];
            _snprintf_s(body, sizeof(body), _TRUNCATE, "enabled=1\nround_token=51\n");
            require_int(write_multipliers(body), 0, "empty roster of a new round is accepted");
        }
        snapshot_stats();
        require_int(stats_int(stats_buf, "roster_rows"), 0, "new-round empty roster acknowledges roster_rows=0");
        require_int(stats_int(stats_buf, "entries"), 0, "new-round empty roster clears all entries");
        require_str_contains(stats_buf, "round_token=51", "new round token applied");
        // The old PlayerState address must no longer receive points.
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "old-round player frame is data-class now");
        require_int(pts_items[0], 45, "old-round player no longer receives scaled points");
        snapshot_stats();
        require_int(stats_int(stats_buf, "entry_misses"), misses_before + 1,
                    "old-round PlayerState is reported as a roster miss");
        {
            // The next roster of the new round starts with zero carry.
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=51\nps=%llX|1.5000|1.5000|Hider15\n",
                        (unsigned long long)(uintptr_t)fake_ps15);
            require_int(write_multipliers(body), 0, "new-round roster accepted");
        }
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps15;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "new-round roster scales");
        require_int(pts_items[0], 67, "new-round roster starts with zero carry (45@1.5 -> 67)");
        snapshot_stats();
        require_int(stats_int(stats_buf, "roster_rows"), 1, "new-round roster_rows=1");
    }

    // =======================================================================
    // 34. Finding 11: an unreadable/malformed multipliers file never advances the
    //     round token and never clears state; it reports mult_unreadable (data
    //     class) with the specific parse detail in last_warn_status.
    // =======================================================================
    SCENARIO("unreadable multipliers preserve state and never advance the round");
    {
        clear_latches();
        require_int(configure_default(), 0, "configure for the unreadable-multipliers scenario");
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=60\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "baseline roster for the unreadable scenario");
        }
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
        frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "baseline frame scales");
        require_int(pts_items[0], 22, "baseline 45@0.5 -> 22 (carry 0.5)");
        {
            // Malformed file that WOULD advance the round token if it parsed.
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=61\nps=NOT_HEX|0.5|0.5|Bad\n");
            write_ipc_with_instance_checked(mult_path, body);
            require_int(CmdSyncMultipliers(nullptr), -1, "malformed multipliers rejected");
        }
        snapshot_stats();
        require_str_contains(stats_buf, "last_cmd_status=mult_unreadable",
                             "malformed multipliers report mult_unreadable");
        require_str_contains(stats_buf, "last_warn_status=mult_bad_row",
                             "specific parse detail stays in last_warn_status");
        require_int(stats_int(stats_buf, "round_token"), 60,
                    "malformed multipliers do not advance the round token");
        require_int(stats_int(stats_buf, "entries"), 1, "malformed multipliers keep the roster");
        require_int(stats_int(stats_buf, "restart_required"), 0, "mult_unreadable is non-latching");
        {
            // Unreadable file (directory collision) is also a data-class refusal.
            DeleteFileW(mult_path);
            require_true(CreateDirectoryW(mult_path, nullptr) != 0,
                         "multipliers.cfg replaced by a directory for the unreadable case");
            require_int(CmdSyncMultipliers(nullptr), -1, "unreadable multipliers rejected");
            RemoveDirectoryW(mult_path);
        }
        snapshot_stats();
        require_str_contains(stats_buf, "last_cmd_status=mult_unreadable",
                             "unreadable multipliers report mult_unreadable");
        require_str_contains(stats_buf, "last_warn_status=mult_open_failed",
                             "unreadable file detail stays in last_warn_status");
        require_int(stats_int(stats_buf, "round_token"), 60,
                    "unreadable multipliers do not advance the round token");
        // State (roster + carry) is preserved: 45@0.5 with 0.5 carry -> 23.
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "prior roster still scales after unreadable files");
        require_int(pts_items[0], 23, "carry preserved across unreadable files (45@0.5 + 0.5 -> 23)");
    }

    // =======================================================================
    // 35. Finding 12: two process identities only read/write their own
    //     <mod>\runtime\i_<token> directories; a config carrying the other
    //     token is rejected as foreign_config_instance without touching the
    //     other instance's files.
    // =======================================================================
    SCENARIO("per-process instance directories isolate two token identities");
    {
        clear_latches();
        const uint32_t token_a = CmdTestGetInstanceToken();
        require_int(configure_default(), 0, "configure instance A");
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=70\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "instance A roster");
        }
        snapshot_stats();
        static char stats_a[65536];
        strncpy_s(stats_a, sizeof(stats_a), stats_buf, _TRUNCATE);
        static char cfg_a[4096];
        read_file_str(cfg_path, cfg_a, sizeof(cfg_a));
        static char mult_a[4096];
        read_file_str(mult_path, mult_a, sizeof(mult_a));

        const uint32_t token_b = token_a ^ 0xA5A5A5A5u;
        require_true(token_b != token_a && token_b != 0, "instance token B differs from A");
        CmdTestSetInstanceToken(token_b);
        require_int(CmdTestGetInstanceToken(), (long long)token_b, "instance token switched to B");
        wchar_t dir_b[MAX_PATH], cfg_b[MAX_PATH], mult_b[MAX_PATH], stats_b[MAX_PATH];
        _snwprintf_s(dir_b, MAX_PATH, _TRUNCATE, L"%ls\\runtime\\i_%08x", mod_dir, token_b);
        _snwprintf_s(cfg_b, MAX_PATH, _TRUNCATE, L"%ls\\config.cfg", dir_b);
        _snwprintf_s(mult_b, MAX_PATH, _TRUNCATE, L"%ls\\multipliers.cfg", dir_b);
        _snwprintf_s(stats_b, MAX_PATH, _TRUNCATE, L"%ls\\stats.txt", dir_b);
        require_true(wcscmp(dir_b, instance_dir) != 0, "instance B directory differs from A");
        require_true(GetFileAttributesW(dir_b) != INVALID_FILE_ATTRIBUTES,
                     "instance B directory was created");
        auto snapshot_into = [&](const wchar_t* path) {
            require_int(CmdWriteStats(nullptr), 0, "CmdWriteStats returns 0");
            read_file_str(path, stats_buf, sizeof(stats_buf));
        };
        snapshot_into(stats_b);
        require_int(stats_int(stats_buf, "entries"), 0, "switching identity invalidates the roster");
        require_int(stats_int(stats_buf, "enabled"), 0, "switching identity invalidates enablement");
        {
            // A config file carrying instance A's token is foreign in B's dir.
            char foreign_cfg[2048];
            g_gen_counter++;
            _snprintf_s(
                foreign_cfg,
                sizeof(foreign_cfg),
                _TRUNCATE,
                "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=1\n"
                "rounding=carry\nmin_points=0\ninstance_id=%08x\n",
                (unsigned long long)g_gen_counter,
                (unsigned long long)(uintptr_t)fake_fn,
                (unsigned long long)(uintptr_t)fake_ps_prop,
                (unsigned long long)(uintptr_t)fake_pts_prop,
                token_a
            );
            write_checked_ipc(cfg_b, foreign_cfg);
            require_int(CmdConfigure(nullptr), -1, "config carrying token A is rejected in instance B");
        }
        snapshot_into(stats_b);
        require_str_contains(stats_buf, "last_cmd_status=foreign_config_instance",
                             "instance mismatch reports foreign_config_instance");
        // A's files are untouched by everything instance B did.
        {
            char cfg_a_after[4096];
            char mult_a_after[4096];
            char stats_a_after[65536];
            read_file_str(cfg_path, cfg_a_after, sizeof(cfg_a_after));
            read_file_str(mult_path, mult_a_after, sizeof(mult_a_after));
            read_file_str(stats_path, stats_a_after, sizeof(stats_a_after));
            require_true(strcmp(cfg_a, cfg_a_after) == 0, "instance A config untouched by instance B");
            require_true(strcmp(mult_a, mult_a_after) == 0, "instance A multipliers untouched by instance B");
            require_true(strcmp(stats_a, stats_a_after) == 0, "instance A stats untouched by instance B");
        }
        // Instance B's own config + roster work and scale independently.
        {
            g_gen_counter++;
            _snprintf_s(
                cfg_buf,
                sizeof(cfg_buf),
                _TRUNCATE,
                "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=1\nrounding=carry\nmin_points=0\n",
                (unsigned long long)g_gen_counter,
                (unsigned long long)(uintptr_t)fake_fn,
                (unsigned long long)(uintptr_t)fake_ps_prop,
                (unsigned long long)(uintptr_t)fake_pts_prop
            );
            write_ipc_with_instance_checked(cfg_b, cfg_buf);
            require_int(CmdConfigure(nullptr), 0, "instance B config accepted");
        }
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=71\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            write_ipc_with_instance_checked(mult_b, body);
            require_int(CmdSyncMultipliers(nullptr), 0, "instance B roster accepted");
        }
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
        frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "instance B scales with its own roster");
        require_int(pts_items[0], 22, "instance B 45@0.5 -> 22");
        snapshot_into(stats_b);
        require_int(stats_int(stats_buf, "enabled"), 1, "instance B stats report enabled=1");
        require_int(stats_int(stats_buf, "roster_rows"), 1, "instance B roster_rows=1");
        // Switch back to A: its files still exist and still work.
        CmdTestSetInstanceToken(token_a);
        require_int(configure_default(), 0, "instance A config accepted after switching back");
        require_int(CmdSyncMultipliers(nullptr), 0, "instance A roster accepted after switching back");
        pts_items[0] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "instance A scales again from its own files");
        require_int(pts_items[0], 22, "instance A 45@0.5 -> 22 after the round trip");
    }

    // =======================================================================
    // 36. Finding 24: invalid frame snapshots are refused with a controlled
    //     data-class refusal and NEVER leave partially modified points.
    // =======================================================================
    SCENARIO("invalid frame snapshots are refused without partial point changes");
    {
        clear_latches();
        require_int(configure_default(), 0, "configure for the snapshot scenario");
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=80\n"
                        "ps=%llX|0.5000|0.5000|Hider05\n"
                        "ps=%llX|1.5000|1.5000|Hider15\n"
                        "ps=%llX|1.7000|1.7000|Hider17\n",
                        (unsigned long long)(uintptr_t)fake_ps05,
                        (unsigned long long)(uintptr_t)fake_ps15,
                        (unsigned long long)(uintptr_t)fake_ps17);
            require_int(write_multipliers(body), 0, "3-row roster for the snapshot scenario");
        }
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        ps_items[1] = (uint64_t)(uintptr_t)fake_ps15;
        ps_items[2] = (uint64_t)(uintptr_t)fake_ps17;
        ps_arr.Num = 3;
        ps_arr.Max = 4;
        pts_arr.Num = 3;
        pts_arr.Max = 4;
        frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
        frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        pts_items[0] = 45;
        pts_items[1] = 45;
        pts_items[2] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "normal 3-element frame scales");
        require_true(pts_items[0] == 22 && pts_items[1] == 67 && pts_items[2] == 76,
                     "normal frame scales 22/67/76");
        void* saved_ps_data = ps_arr.Data;
        void* saved_pts_data = pts_arr.Data;
        // (a) Points array data pointer is not readable/writable.
        pts_items[0] = 45;
        pts_items[1] = 45;
        pts_items[2] = 45;
        pts_arr.Data = (void*)(uintptr_t)0x10;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                    FRAME_STATUS_ERR_ARRAY_DATA, "unreadable points array snapshot refused");
        require_true(pts_items[0] == 45 && pts_items[1] == 45 && pts_items[2] == 45,
                     "no partial point changes on an unreadable points array");
        pts_arr.Data = saved_pts_data;
        // (b) PlayerStates array data pointer is not readable.
        ps_arr.Data = (void*)(uintptr_t)0x10;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                    FRAME_STATUS_ERR_ARRAY_DATA, "unreadable PlayerStates array snapshot refused");
        require_true(pts_items[0] == 45 && pts_items[1] == 45 && pts_items[2] == 45,
                     "no partial point changes on an unreadable PlayerStates array");
        ps_arr.Data = saved_ps_data;
        // (c) Inconsistent header lengths are a data-class refusal.
        pts_arr.Max = 2;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                    FRAME_STATUS_ERR_ARRAY_BOUNDS, "inconsistent array headers refused");
        require_true(pts_items[0] == 45 && pts_items[1] == 45 && pts_items[2] == 45,
                     "no partial point changes on inconsistent headers");
        pts_arr.Max = 4;
        // (d) Consistent but unsupported length is a soft skip without mutations.
        ps_arr.Num = MAX_ARRAY_ELEMENTS + 1;
        ps_arr.Max = MAX_ARRAY_ELEMENTS + 1;
        pts_arr.Num = MAX_ARRAY_ELEMENTS + 1;
        pts_arr.Max = MAX_ARRAY_ELEMENTS + 1;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                    FRAME_STATUS_ERR_ARRAY_TOO_LARGE, "oversized but consistent snapshot skipped");
        require_true(pts_items[0] == 45 && pts_items[1] == 45 && pts_items[2] == 45,
                     "no partial point changes on an oversized snapshot");
        ps_arr.Num = 3;
        ps_arr.Max = 4;
        pts_arr.Num = 3;
        pts_arr.Max = 4;
        // (e) Garbage OutParms head is a data-class refusal without mutations.
        frame.slots[16] = 0x1234ULL;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr),
                    FRAME_STATUS_ERR_OUTPARM_UNAVAILABLE, "garbage OutParms snapshot refused");
        require_true(pts_items[0] == 45 && pts_items[1] == 45 && pts_items[2] == 45,
                     "no partial point changes on a garbage OutParms head");
        // Normal frames still scale after all refusals (carry from the first frame).
        frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        pts_items[0] = 45;
        pts_items[1] = 45;
        pts_items[2] = 45;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&frame, nullptr), FRAME_STATUS_OK,
                    "normal frame still scales after the refusals");
        require_true(pts_items[0] == 23 && pts_items[1] == 68 && pts_items[2] == 77,
                     "normal frame after refusals produces 23/68/77");
        CmdReenable(nullptr);
    }

    // =======================================================================
    // 37. Finding 28: two overlapping CmdConfigure calls completing in reverse
    //     order keep the newer generation; the commit re-checks generation and
    //     command identity under the exclusive lock.
    // =======================================================================
    SCENARIO("overlapping CmdConfigure commits keep the newer generation");
    {
        clear_latches();
        require_int(configure_default(), 0, "baseline configure for the overlap scenario");
        snapshot_stats();
        const uint64_t base_gen = (uint64_t)stats_int(stats_buf, "config_gen");
        require_true(base_gen > 0, "baseline config generation readable");
        struct OverlapCtx {
            wchar_t cfg_path[MAX_PATH];
            HANDLE release_event;
            uint64_t gen;
            void* fake_fn;
            void* ps_prop;
            void* pts_prop;
            volatile LONG done;
            int rc;
        } octx = {};
        wcscpy_s(octx.cfg_path, cfg_path);
        octx.fake_fn = fake_fn;
        octx.ps_prop = fake_ps_prop;
        octx.pts_prop = fake_pts_prop;
        auto overlap_thread = [](LPVOID param) -> DWORD {
            OverlapCtx* oc = (OverlapCtx*)param;
            char body[1024];
            _snprintf_s(
                body,
                sizeof(body),
                _TRUNCATE,
                "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=1\nrounding=carry\nmin_points=0\n",
                (unsigned long long)oc->gen,
                (unsigned long long)(uintptr_t)oc->fake_fn,
                (unsigned long long)(uintptr_t)oc->ps_prop,
                (unsigned long long)(uintptr_t)oc->pts_prop
            );
            write_ipc_with_instance_checked(oc->cfg_path, body);
            oc->rc = CmdConfigure(nullptr);
            InterlockedExchange(&oc->done, 1);
            return 0;
        };
        // --- Generation re-check: older call parks before commit, newer commits.
        octx.gen = base_gen + 1;
        octx.release_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        require_true(octx.release_event != nullptr, "overlap release event created");
        CmdTestArmConfigureGate(octx.release_event);
        HANDLE th = CreateThread(nullptr, 0, overlap_thread, &octx, 0, nullptr);
        require_true(th != nullptr, "older overlapping configure thread created");
        for (int i = 0; i < 5000 && CmdTestConfigureGateReached() == 0; i++) Sleep(1);
        require_int(CmdTestConfigureGateReached(), 1, "older configure parked at the commit gate");
        {
            // Newer generation commits while the older call is still parked.
            uint64_t newer_gen = base_gen + 2;
            if (g_gen_counter < newer_gen) g_gen_counter = newer_gen;
            _snprintf_s(
                cfg_buf,
                sizeof(cfg_buf),
                _TRUNCATE,
                "config_gen=%llu\nhu_fn=%llX\nps_prop=%llX\npts_prop=%llX\nenabled=0\nrounding=carry\nmin_points=0\n",
                (unsigned long long)newer_gen,
                (unsigned long long)(uintptr_t)fake_fn,
                (unsigned long long)(uintptr_t)fake_ps_prop,
                (unsigned long long)(uintptr_t)fake_pts_prop
            );
            write_ipc_with_instance_checked(cfg_path, cfg_buf);
            require_int(CmdConfigure(nullptr), 0, "newer configure commits while the older one is parked");
        }
        SetEvent(octx.release_event);
        require_int(WaitForSingleObject(th, 30000), WAIT_OBJECT_0, "older configure thread joined");
        CloseHandle(th);
        CloseHandle(octx.release_event);
        require_int(octx.rc, -1, "older overlapping configure rejected at commit");
        snapshot_stats();
        require_int(stats_int(stats_buf, "config_gen"), (long long)(base_gen + 2),
                    "newer config generation survives the reverse-order completion");
        require_int(stats_int(stats_buf, "enabled"), 0,
                    "newer config's enabled=0 survives (older enabled=1 did not roll it back)");
        require_str_contains(stats_buf, "last_cmd_status=config_gen_stale",
                             "stale overlapping commit reports config_gen_stale");
        // --- Identity re-check under the commit lock: switch the simulated
        //     process token while an older token-A call is parked, then release.
        clear_latches();
        require_int(configure_default(), 0, "configure before the identity re-check part");
        const uint32_t token_a2 = CmdTestGetInstanceToken();
        const uint32_t token_b2 = token_a2 ^ 0x5A5A5A5Au;
        octx.release_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
        require_true(octx.release_event != nullptr, "identity overlap release event created");
        octx.gen = g_gen_counter + 1;
        octx.rc = 0;
        InterlockedExchange(&octx.done, 0);
        CmdTestArmConfigureGate(octx.release_event);
        th = CreateThread(nullptr, 0, overlap_thread, &octx, 0, nullptr);
        require_true(th != nullptr, "identity overlap thread created");
        for (int i = 0; i < 5000 && CmdTestConfigureGateReached() == 0; i++) Sleep(1);
        require_int(CmdTestConfigureGateReached(), 1, "identity overlap call parked at the commit gate");
        CmdTestSetInstanceToken(token_b2);
        SetEvent(octx.release_event);
        require_int(WaitForSingleObject(th, 30000), WAIT_OBJECT_0, "identity overlap thread joined");
        CloseHandle(th);
        CloseHandle(octx.release_event);
        require_int(octx.rc, -1, "commit re-checks the command identity under the exclusive lock");
        {
            wchar_t dir_b2[MAX_PATH], stats_b2[MAX_PATH];
            _snwprintf_s(dir_b2, MAX_PATH, _TRUNCATE, L"%ls\\runtime\\i_%08x", mod_dir, token_b2);
            _snwprintf_s(stats_b2, MAX_PATH, _TRUNCATE, L"%ls\\stats.txt", dir_b2);
            require_int(CmdWriteStats(nullptr), 0, "CmdWriteStats after the identity re-check");
            read_file_str(stats_b2, stats_buf, sizeof(stats_buf));
            require_str_contains(stats_buf, "last_cmd_status=foreign_config_instance",
                                 "stale identity commit reports foreign_config_instance");
        }
        CmdTestSetInstanceToken(token_a2);
        require_int(configure_default(), 0, "configure after the identity re-check part");
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=99\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "roster after the identity re-check part");
        }
    }

    // =======================================================================
    // 38. Finding 37: match_epoch increments whenever the hooked frame's ctx
    //     UObject pointer changes while target_matches keeps its semantics.
    // =======================================================================
    SCENARIO("match_epoch counts hook context changes; target_matches is unchanged in meaning");
    {
        clear_latches();
        require_int(configure_full(false, 0, nullptr), 0, "disabled configure for match_epoch");
        MockFFrame ctx_frame;
        memset(&ctx_frame, 0, sizeof(ctx_frame));
        ctx_frame.slots[2] = (uint64_t)(uintptr_t)fake_fn;
        ctx_frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        ctx_frame.slots[4] = (uint64_t)(uintptr_t)fake_code;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&ctx_frame, nullptr), FRAME_STATUS_SKIP,
                    "disarmed target frame skips");
        snapshot_stats();
        const int64_t epoch1 = stats_int(stats_buf, "match_epoch");
        const int64_t matches1 = stats_int(stats_buf, "target_matches");
        require_true(epoch1 >= 1, "match_epoch counted the first context");
        require_true(matches1 >= 1, "target_matches counted the disarmed match");
        require_int(process_frame_core(fake_hunter, (uint64_t*)&ctx_frame, nullptr), FRAME_STATUS_SKIP,
                    "second frame with the SAME ctx skips");
        snapshot_stats();
        require_int(stats_int(stats_buf, "match_epoch"), epoch1,
                    "unchanged ctx does not increment match_epoch");
        require_int(stats_int(stats_buf, "target_matches"), matches1 + 1,
                    "target_matches still increments for every match");
        ctx_frame.slots[3] = (uint64_t)(uintptr_t)fake_other_fn;
        require_int(process_frame_core(fake_other_fn, (uint64_t*)&ctx_frame, nullptr), FRAME_STATUS_SKIP,
                    "target frame with a CHANGED ctx skips while disarmed");
        snapshot_stats();
        require_int(stats_int(stats_buf, "match_epoch"), epoch1 + 1,
                    "changed ctx increments match_epoch");
        // The armed path records context changes too.
        require_int(configure_default(), 0, "configure for the armed match_epoch frame");
        {
            char body[1024];
            _snprintf_s(body, sizeof(body), _TRUNCATE,
                        "enabled=1\nround_token=90\nps=%llX|0.5000|0.5000|Hider05\n",
                        (unsigned long long)(uintptr_t)fake_ps05);
            require_int(write_multipliers(body), 0, "roster for the armed match_epoch frame");
        }
        ps_items[0] = (uint64_t)(uintptr_t)fake_ps05;
        ps_arr.Num = 1;
        pts_arr.Num = 1;
        pts_items[0] = 45;
        ctx_frame.slots[3] = (uint64_t)(uintptr_t)fake_hunter;
        ctx_frame.slots[16] = (uint64_t)(uintptr_t)&rec_decoy_before;
        require_int(process_frame_core(fake_hunter, (uint64_t*)&ctx_frame, nullptr), FRAME_STATUS_OK,
                    "armed frame with a new ctx scales");
        require_int(pts_items[0], 22, "armed match_epoch frame 45@0.5 -> 22");
        snapshot_stats();
        require_int(stats_int(stats_buf, "match_epoch"), epoch1 + 2,
                    "armed path also increments match_epoch on ctx change");
        require_int(stats_int(stats_buf, "target_matches"), matches1 + 3,
                    "target_matches counts every matched frame");
    }

    // =======================================================================
    // 39. Finding 30 / contract v1.1.3 #12: CmdCommitStatus atomically replaces
    //     status.txt from status.stage without masking scoring IPC results.
    // =======================================================================
    SCENARIO("CmdCommitStatus atomically replaces status.txt from status.stage");
    {
        wchar_t stage_path[MAX_PATH], status_path[MAX_PATH];
        _snwprintf_s(stage_path, MAX_PATH, _TRUNCATE, L"%ls\\status.stage", instance_dir);
        _snwprintf_s(status_path, MAX_PATH, _TRUNCATE, L"%ls\\status.txt", instance_dir);
        DeleteFileW(status_path);
        DeleteFileW(stage_path);
        set_last_cmd_status("foreign_config_instance");
        write_file_utf8(stage_path, "status=active\nreason=test\n");
        require_int(CmdCommitStatus(nullptr), 0, "CmdCommitStatus commits status.stage");
        require_true(GetFileAttributesW(stage_path) == INVALID_FILE_ATTRIBUTES,
                     "status.stage was consumed by the atomic replace");
        static char status_buf[2048];
        read_file_str(status_path, status_buf, sizeof(status_buf));
        require_str_contains(status_buf, "status=active", "status.txt carries the staged payload");
        require_str_contains(status_buf, "reason=test", "status.txt carries every staged line");
        snapshot_stats();
        require_str_contains(stats_buf, "last_status_commit=status_commit_ok",
                             "successful commit reports status_commit_ok");
        require_str_contains(stats_buf, "last_cmd_status=foreign_config_instance",
                             "successful commit preserves the scoring IPC rejection");
        // A second commit atomically replaces the previous status.
        write_file_utf8(stage_path, "status=disabled\n");
        require_int(CmdCommitStatus(nullptr), 0, "second CmdCommitStatus succeeds");
        read_file_str(status_path, status_buf, sizeof(status_buf));
        require_str_contains(status_buf, "status=disabled", "status.txt was atomically replaced");
        // Missing stage file -> controlled failure.
        DeleteFileW(stage_path);
        require_int(CmdCommitStatus(nullptr), -1, "missing status.stage fails the commit");
        snapshot_stats();
        require_str_contains(stats_buf, "last_status_commit=status_commit_failed",
                             "missing stage reports status_commit_failed");
        // Destination collision (directory) -> controlled failure, no crash.
        DeleteFileW(status_path);
        require_true(CreateDirectoryW(status_path, nullptr) != 0,
                     "status.txt path converted to a directory for the failure case");
        write_file_utf8(stage_path, "status=blocked\n");
        require_int(CmdCommitStatus(nullptr), -1, "unwritable status.txt fails the commit");
        RemoveDirectoryW(status_path);
        DeleteFileW(stage_path);
        snapshot_stats();
        require_str_contains(stats_buf, "last_status_commit=status_commit_failed",
                             "unwritable destination reports status_commit_failed");
        require_str_contains(stats_buf, "last_cmd_status=foreign_config_instance",
                             "failed commit preserves the scoring IPC rejection");
        require_int(stats_int(stats_buf, "restart_required"), 0,
                    "status_commit_failed is non-latching");
    }

    // =======================================================================
    // 40. Production DLL checks (shipped binary).
    // =======================================================================
    // L7: the production DLL must ship Cmd* but never the SizeScoreTest* helpers.
    CreateDirectoryW(prod_dir, nullptr);
    {
        wchar_t prod_bin[MAX_PATH];
        _snwprintf_s(prod_bin, MAX_PATH, _TRUNCATE, L"%ls\\bin", prod_dir);
        CreateDirectoryW(prod_bin, nullptr);
    }
    require_true(CopyFileW(dll_path, prod_dll_path, FALSE) != 0, "production DLL copied");
    HMODULE prod = LoadLibraryW(prod_dll_path);
    require_true(prod != nullptr, "production DLL loads");
    require_true(GetProcAddress(prod, "CmdEnsureHook") != nullptr, "production exports CmdEnsureHook");
    require_true(GetProcAddress(prod, "CmdConfigure") != nullptr, "production exports CmdConfigure");
    require_true(GetProcAddress(prod, "CmdSyncMultipliers") != nullptr, "production exports CmdSyncMultipliers");
    require_true(GetProcAddress(prod, "CmdWriteStats") != nullptr, "production exports CmdWriteStats");
    require_true(GetProcAddress(prod, "CmdResetStats") != nullptr, "production exports CmdResetStats");
    require_true(GetProcAddress(prod, "CmdReenable") != nullptr, "production exports CmdReenable");
    require_true(GetProcAddress(prod, "CmdDisable") != nullptr, "production exports CmdDisable");
    require_true(GetProcAddress(prod, "CmdCommitStatus") != nullptr, "production exports CmdCommitStatus");
    require_true(GetProcAddress(prod, "CmdGetInstanceId") != nullptr, "production exports CmdGetInstanceId");
    require_true(GetProcAddress(prod, "SizeScoreTestEvaluateFrame") == nullptr,
                 "production does NOT export SizeScoreTestEvaluateFrame");
    require_true(GetProcAddress(prod, "SizeScoreTestInvokeCallback") == nullptr,
                 "production does NOT export SizeScoreTestInvokeCallback");
    FnGetSha get_source_sha = (FnGetSha)GetProcAddress(prod, "SizeScoreGetSourceSha256");
    FnGetSha get_script_sha = (FnGetSha)GetProcAddress(prod, "SizeScoreGetBuildScriptSha256");
    require_true(get_source_sha != nullptr && strlen(get_source_sha()) == 64,
                 "production source SHA-256 getter");
    require_true(get_script_sha != nullptr && strlen(get_script_sha()) == 64,
                 "production build-script SHA-256 getter");
    require_true(strcmp(get_source_sha(), "unknown") != 0, "production source SHA-256 is embedded");
    require_true(strcmp(get_script_sha(), "unknown") != 0, "production build-script SHA-256 is embedded");

    // Production DLL smoke test: CmdConfigure without a config file fails closed,
    // and stats.txt still reports the new observability fields.
    {
        typedef int (*FnLuaCmd)(void*);
        FnLuaCmd prod_cfg = (FnLuaCmd)GetProcAddress(prod, "CmdConfigure");
        FnLuaCmd prod_stats = (FnLuaCmd)GetProcAddress(prod, "CmdWriteStats");
        require_true(prod_cfg != nullptr && prod_stats != nullptr, "production Cmd exports resolvable");
        require_int(prod_cfg(nullptr), -1, "production CmdConfigure without config.cfg fails closed");
        require_int(prod_stats(nullptr), 0, "production CmdWriteStats returns 0");
        wchar_t prod_stats_path[MAX_PATH];
        _snwprintf_s(prod_stats_path, MAX_PATH, _TRUNCATE, L"%ls\\runtime\\i_%08x\\stats.txt", prod_dir, g_test_instance_token);
        char prod_stats_buf[65536];
        read_file_str(prod_stats_path, prod_stats_buf, sizeof(prod_stats_buf));
        require_str_contains(prod_stats_buf, "param_sizes=-1,-1", "production stats param_sizes=-1,-1");
        require_str_contains(prod_stats_buf, "target_matches=0", "production stats target_matches=0");
        require_str_contains(prod_stats_buf, "target_skips=0", "production stats target_skips=0");
        require_str_contains(prod_stats_buf, "last_skip_status=none", "production stats last_skip_status=none");
        require_str_contains(prod_stats_buf, "warn_count=0", "production stats warn_count=0");
        require_str_contains(prod_stats_buf, "last_warn_status=none", "production stats last_warn_status=none");
        require_str_contains(prod_stats_buf, "restart_kind=none", "production stats restart_kind=none");
        require_str_contains(prod_stats_buf, "toolset=msvc", "production stats toolset=msvc");
        require_str_contains(prod_stats_buf, "build_script_sha256=", "production stats build_script_sha256=");
        require_str_contains(prod_stats_buf, "build_stamp=hash-based", "production stats build_stamp=hash-based");
        require_str_contains(prod_stats_buf, "instance_id=", "production stats instance_id=");
        require_str_contains(prod_stats_buf, "checksum=", "production stats checksum=");
        // CROSS-FILE CONTRACT #1 / #7: version and the additive fields ship too.
        require_str_contains(prod_stats_buf, SIZESCORE_EXPECTED_STATS_VERSION, "production stats version=" SIZESCORE_MOD_VERSION);
        require_str_contains(prod_stats_buf, "entry_misses=", "production stats entry_misses=");
        require_str_contains(prod_stats_buf, "last_miss_status=", "production stats last_miss_status=");
        require_str_contains(prod_stats_buf, "roster_rows=", "production stats roster_rows=");
        // v1.1.3 additive identity/lease/counter fields.
        require_str_contains(prod_stats_buf, "hunter_fn=", "production stats hunter_fn=");
        require_str_contains(prod_stats_buf, "reenable_count=", "production stats reenable_count=");
        require_str_contains(prod_stats_buf, "match_epoch=", "production stats match_epoch=");
        require_str_contains(prod_stats_buf, "lease_expired=", "production stats lease_expired=");
    }
    FreeLibrary(prod);

    // Leave a stats.txt written by the SHIPPED DLL in <mod_dir>\runtime so the
    // suite's freshness gate can read the embedded source hash. (The in-process
    // host above compiles the source without -DSIZESCORE_SOURCE_SHA256, so its
    // stats would report source_sha256=unknown.)
    {
        HMODULE shipped = LoadLibraryW(dll_path);
        require_true(shipped != nullptr, "shipped DLL loads for the freshness stats write");
        typedef int (*FnLuaCmd2)(void*);
        FnLuaCmd2 shipped_stats = (FnLuaCmd2)GetProcAddress(shipped, "CmdWriteStats");
        require_true(shipped_stats != nullptr, "shipped DLL exports CmdWriteStats");
        require_int(shipped_stats(nullptr), 0, "shipped DLL CmdWriteStats returns 0");
        FreeLibrary(shipped);
    }

    // HIGH-8: print the REAL scenario count so run_tests.py can require exact
    // equality with NATIVE_SCENARIOS_EXPECTED.
    printf("Native hook C++ checks PASSED (%d in-process scenarios + production DLL ABI checks)\n",
           g_scenario_count);
    return 0;
}
