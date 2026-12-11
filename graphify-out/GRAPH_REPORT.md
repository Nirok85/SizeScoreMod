# Graph Report - SizeScoreMod  (2026-12-12)

## Corpus Check
- 21 files · ~75,919 words
- Verdict: corpus is large enough that graph structure adds value.
- Unclassified: 7 file(s) not represented in the graph (top: (none) 3, .dll 1, .sha256 1)

## Summary
- 752 nodes · 1195 edges · 60 communities (46 shown, 14 thin omitted)
- Extraction: 93% EXTRACTED · 7% INFERRED · 0% AMBIGUOUS · INFERRED: 84 edges (avg confidence: 0.91)
- Token cost: 32,430 input · 12,903 output

## Graph Freshness
- Built from commit: `c3a6826e`
- Run `git rev-parse HEAD` and compare to check if the graph is stale.
- Run `graphify update .` after code changes (no API cost).

## Community Hubs (Navigation)
- SizeScoreHook.cpp
- Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll
- Lua Runtime Main Loop
- mock_ue4ss.cpp
- run_tests.py
- run_tests.py
- Pure Size Math and Policy
- Frame Validation Status Codes
- DllMain
- Native Point Event Buffer
- Native Rounding Mode Enum
- FArrayPropertyLayoutMirrorEditor
- wmain
- [1.1.0] — 2026-12-09
- RuntimeConfig
- test_main_integration.lua
- FArrayPropertyLayoutMirrorShipping
- FPropertyLayoutMirrorEditor
- FFrameLayoutMirror
- FOutParmRec
- FPropertyLayoutMirrorShipping
- ParsedConfig
- ParsedMultipliers
- Install-SizeScoreMod.ps1
- SizeScoreMod — 观察得分随躲藏者体型缩放
- parse_multipliers_file
- Live In-Game Verification (cLeon_game?listen)
- Fail-Closed Lobby Policy
- is_valid_mem
- CmdSyncMultipliers
- PlayerEntry
- FFieldLayoutMirror
- CmdEnsureHook
- SkipCode
- SizeScoreMod — look points scale with the hider's body size
- CmdDisable
- c_locale
- EFindName
- 内部工作原理
- SizeScoreMod
- CmdReenable
- Finding 14: Config Split and Installer Restore
- How it works internally
- FCallbackOptions
- 2026-12-09 — Full Audit & Fixes
- native/build.bat

## God Nodes (most connected - your core abstractions)
1. `sync_state()` - 29 edges
2. `FArrayPropertyLayoutMirrorEditor` - 26 edges
3. `FArrayPropertyLayoutMirrorShipping` - 24 edges
4. `FPropertyLayoutMirrorEditor` - 23 edges
5. `is_valid()` - 23 edges
6. `FPropertyLayoutMirrorShipping` - 21 edges
7. `ParsedConfig` - 20 edges
8. `wmain()` - 19 edges
9. `log()` - 18 edges
10. `process_frame_core()` - 17 edges

## Surprising Connections (you probably didn't know these)
- `Verification Summary` --references--> `FFrame`  [INFERRED]
  MODLOG.md → native/SizeScoreHook.cpp
- `Сборка DLL и автотесты` --references--> `FFrame`  [INFERRED]
  README.md → native/SizeScoreHook.cpp
- `Architecture & Security Hardening` --references--> `read_session_info()`  [INFERRED]
  MODLOG.md → Mod/SizeScoreMod/Scripts/main.lua
- ``runtime\status.txt` — diagnostics without the console` --references--> `sync_state()`  [INFERRED]
  README.en.md → Mod/SizeScoreMod/Scripts/main.lua
- ``runtime\status.txt` — 无需控制台的诊断` --references--> `sync_state()`  [INFERRED]
  README.zh-CN.md → Mod/SizeScoreMod/Scripts/main.lua

## Import Cycles
- None detected.

## Hyperedges (group relationships)
- **Audit → Review → Modlog Remediation Trail** — audit_report, audit_review_report, modlog_full_audit_fixes [EXTRACTED 1.00]
- **Fail-Closed Session Policy Set** — readme_fail_closed_policy, readme_allow_lan_without_session, readme_searchtag_37_no_mods_gate, readme_allow_degraded_fallback [INFERRED 0.85]
- **Native Pre-Hook ABI/Memory Safety Stack** — readme_native_pre_hook, readme_register_process_local_script_pre_callback, readme_addtoviewdatas_hook, readme_virtualquery_abi_validation [INFERRED 0.85]

## Communities (60 total, 14 thin omitted)

### Community 0 - "SizeScoreHook.cpp"
Cohesion: 0.13
Nodes (15): apply_scale_safe(), check_game_thread_seh(), check_target_frame_node_seh(), clamp_mult(), FnFindProperty, FnFNameCtor, FnIsInGameThread, is_data_class_status() (+7 more)

### Community 1 - "Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll"
Cohesion: 0.16
Nodes (12): Finding 12: classify_popup_tier Threshold Constants, BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server) Hook Target, UE4SS Console Commands (sizescore status/toggle/reload/reset), DEGRADED (LookState only) Mode, Host-Side HUD Badge, Hunter:ShowEvent(Client) -> NI_LookPointTrail, Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll, UE4SS RegisterProcessLocalScriptFunctionPreCallback (+4 more)

### Community 2 - "Lua Runtime Main Loop"
Cohesion: 0.10
Nodes (63): Finding 10: VIS_HIDDEN/VIS_HIT_TEST_INVISIBLE Constants, Исправлено (критичное), absorb_native_stats(), addr_hex(), append_instance_id_line(), apply_mult_hysteresis(), can_attempt_hook(), check_has_authority() (+55 more)

### Community 3 - "mock_ue4ss.cpp"
Cohesion: 0.12
Nodes (10): FakeLayoutBootstrap, FFrame, slots, init_fake_property_layout(), MockGetPsPropPtr(), MockGetPtsPropPtr(), TCallbackIterationData, dummy (+2 more)

### Community 4 - "run_tests.py"
Cohesion: 0.18
Nodes (16): Finding 15: CmdDisable Export (disabled_by_lua), Finding 4: build_stamp=__TIMESTAMP__ and SHA-256 Freshness, Finding 17: Compiled DLL Kept in Source Tree with Freshness Check, Finding 1b: Export Name Prefix-Scan Fallback (find_export_by_prefix), Finding 3: Hardcoded FFrame Offsets and Positional OutParm Fallback, Finding 2: Missing Test of the Real FFrame& Path, AUDIT.txt Project Audit Report (17 findings, all fixed), Review 7: Minor C++ Notes (g_outparam_mode, find_export_by_prefix) (+8 more)

### Community 5 - "run_tests.py"
Cohesion: 0.07
Nodes (13): Test Dependency: lupa>=2.0, build_with_msvc(), _decode_partial(), discover_game_dirs(), find_real_ue4ss(), find_vcvars64(), installer_call(), make_fake_game() (+5 more)

### Community 6 - "Pure Size Math and Policy"
Cohesion: 0.19
Nodes (14): Finding 16: Empty enabled.txt Documented as Marker, Finding 9: Explicit normalize_size_key Condition, Finding 13: Anchored Size Parser Pattern, clamp(), is_finite_number(), M.compute_scale_from_geometry(), M.normalize_size_key(), M.parse_size_from_class_name() (+6 more)

### Community 7 - "Frame Validation Status Codes"
Cohesion: 0.13
Nodes (15): FrameExtractStatus, FRAME_STATUS_ERR_ARRAY_BOUNDS, FRAME_STATUS_ERR_ARRAY_DATA, FRAME_STATUS_ERR_BAD_POINTS, FRAME_STATUS_ERR_BAD_PS_PTR, FRAME_STATUS_ERR_FRAME_MEM, FRAME_STATUS_ERR_MISSING_PROP_ID, FRAME_STATUS_ERR_NOT_GAME_THREAD (+7 more)

### Community 8 - "DllMain"
Cohesion: 0.18
Nodes (5): DllMain(), has_export_with_prefix(), has_export_with_prefix_impl(), image_rva_to_section(), init_c_locale()

### Community 9 - "Native Point Event Buffer"
Cohesion: 0.33
Nodes (6): RecentEvent, base_pts, carry_after, mult, ps_addr, scaled_pts

### Community 10 - "Native Rounding Mode Enum"
Cohesion: 0.40
Nodes (5): RoundMode, ROUND_CARRY, ROUND_CEIL, ROUND_FLOOR, ROUND_NEAREST

### Community 11 - "FArrayPropertyLayoutMirrorEditor"
Cohesion: 0.08
Nodes (26): FArrayPropertyLayoutMirrorEditor, array_dim, array_flags, blueprint_replication_condition, class_private, destructor_link_next, element_size, flags_private (+18 more)

### Community 14 - "wmain"
Cohesion: 0.08
Nodes (29): CmdResetStats(), CmdTestResetLatch(), CmdTestSetGameThreadGuard(), fnv1a_text_lines(), init_fake_array_property(), MockFFrame, slots, read_file_str() (+21 more)

### Community 16 - "[1.1.0] — 2026-12-09"
Cohesion: 0.06
Nodes (33): [1.0.0] — 2026-12-09, [1.1.0] — 2026-12-09, [1.1.1] — 2026-12-10, Changelog, [Unreleased], Безопасность / надёжность нативной DLL, Добавлено, Добавлено (+25 more)

### Community 17 - "RuntimeConfig"
Cohesion: 0.18
Nodes (11): RuntimeConfig, config_gen, enabled, hunter_fn, min_points, param_types_ok, ps_offset, ps_prop (+3 more)

### Community 18 - "test_main_integration.lua"
Cohesion: 0.15
Nodes (8): file_checksum_valid(), force_sync_and_reason(), last_policy_reason(), make_array(), make_obj(), read_file(), read_lines(), setup_mock_env()

### Community 19 - "FArrayPropertyLayoutMirrorShipping"
Cohesion: 0.08
Nodes (24): FArrayPropertyLayoutMirrorShipping, array_dim, array_flags, blueprint_replication_condition, class_private, destructor_link_next, element_size, flags_private (+16 more)

### Community 20 - "FPropertyLayoutMirrorEditor"
Cohesion: 0.09
Nodes (23): FPropertyLayoutMirrorEditor, array_dim, blueprint_replication_condition, class_private, destructor_link_next, element_size, flags_private, index_in_owner (+15 more)

### Community 21 - "FFrameLayoutMirror"
Cohesion: 0.10
Nodes (21): FFlowStackLayoutMirror, data, inline_elements, max, num, FFrameLayoutMirror, code, flow_stack (+13 more)

### Community 22 - "FOutParmRec"
Cohesion: 0.50
Nodes (4): FOutParmRec, Next, PropAddr, Property

### Community 23 - "FPropertyLayoutMirrorShipping"
Cohesion: 0.10
Nodes (21): FPropertyLayoutMirrorShipping, array_dim, blueprint_replication_condition, class_private, destructor_link_next, element_size, flags_private, name_private (+13 more)

### Community 24 - "ParsedConfig"
Cohesion: 0.11
Nodes (19): ParsedConfig, config_gen, enabled, file_checksum, hu_fn, instance_id, min_points, ps_offset (+11 more)

### Community 25 - "ParsedMultipliers"
Cohesion: 0.11
Nodes (18): ParsedMultipliers, enabled, file_checksum, instance_id, mult_gen, round_token, row_count, rows (+10 more)

### Community 27 - "Install-SizeScoreMod.ps1"
Cohesion: 0.21
Nodes (9): Assert-GameNotRunning(), Assert-Ue4ssInstalled(), Get-NormalizedSourceSha256(), Get-NormalizedTextFile(), Get-RawFileSha256(), Get-RunningGameProcesses(), Get-Ue4ssFileVersion(), Test-DllManifest() (+1 more)

### Community 28 - "SizeScoreMod — 观察得分随躲藏者体型缩放"
Cohesion: 0.08
Nodes (26): HUD 指示器、热键与控制台, `runtime\status.txt` — 无需控制台的诊断, `runtime\trail.txt` — 最后一次 tick 的轨迹（用于分析崩溃）, SizeScoreMod — 观察得分随躲藏者体型缩放, UE4SS 控制台：默认是关闭的, 仓库结构, 倍率 = 体型尺寸, 全部参数 (+18 more)

### Community 29 - "parse_multipliers_file"
Cohesion: 0.21
Nodes (14): fnv1a_32_bytes(), fnv1a_32_line(), has_control_bytes(), IpcLineCursor, data, len, pos, next_ipc_line() (+6 more)

### Community 30 - "Live In-Game Verification (cLeon_game?listen)"
Cohesion: 0.25
Nodes (6): Review Verdict: Lua Tests Pass, Full Test Run Fails on MSVC Discovery, MODLOG Verified Environment & Game Facts, Live In-Game Verification (cLeon_game?listen), MECCHA CHAMELEON (Steam AppID 4704690, PenguinHotel-Win64-Shipping.exe), Offline + Native C++ Test Suite Verification, UE4SS v4.0.0 (30afe5ff, dwmapi.dll proxy)

### Community 31 - "Fail-Closed Lobby Policy"
Cohesion: 0.22
Nodes (8): allow_lan_without_session Config Key, Finding 8: Heavy Game-Thread Work Every 250 ms, read_session_info_cached + State.SessionCache, Review 4: read_session_info_cached Ignores GameState Object Change, Finding 5: Dead supports_mods Field, Policy Fix Summary (supports_mods, LAN opt-in, session cache), allow_lan_without_session Option, VirtualQuery Memory/ABI Validation (is_valid_mem)

### Community 32 - "is_valid_mem"
Cohesion: 0.27
Nodes (11): CmdConfigure(), extract_and_validate_frame_seh(), FScriptArray, Data, Max, Num, is_canonical_ptr(), is_valid_mem() (+3 more)

### Community 33 - "CmdSyncMultipliers"
Cohesion: 0.36
Nodes (11): CmdSyncMultipliers(), CmdTestSetModRoot(), CmdWriteStats(), ensure_runtime_dir(), find_entry(), fmt_path(), make_runtime_path(), make_stats_tmp_path() (+3 more)

### Community 34 - "PlayerEntry"
Cohesion: 0.22
Nodes (9): PlayerEntry, base_total, carry, hits, label, mult, ps_addr, scaled_total (+1 more)

### Community 36 - "FFieldLayoutMirror"
Cohesion: 0.25
Nodes (8): FFieldLayoutMirror, class_private, flags_private, name_private, next, owner, pad, vtable

### Community 37 - "CmdEnsureHook"
Cohesion: 0.24
Nodes (9): call_reg_pls(), CmdEnsureHook(), FnRegPLS, init_instance_id_locked(), invoke_reg_pls_inner(), invoke_reg_pls_seh(), is_supported_ue4ss_version(), set_abi_status() (+1 more)

### Community 38 - "SkipCode"
Cohesion: 0.50
Nodes (4): SkipCode, SKIP_CODE_FRAME_UNREADABLE, SKIP_CODE_NONE, SKIP_CODE_NOT_TARGET_NODE

### Community 48 - "SizeScoreMod — look points scale with the hider's body size"
Cohesion: 0.08
Nodes (26): All parameters, Checking that the mod loaded, Configuration, Decoys (Decoy), HUD indicator, hotkey and console, If something doesn't work, Installation, License (+18 more)

### Community 49 - "CmdDisable"
Cohesion: 0.26
Nodes (9): [1.0.1] — 2026-12-09, CmdDisable(), If the native DLL is unavailable, Solution: native pre-hook, 原生 DLL 不可用时, 解决方案：原生预钩子, FProperty, IsInGameThread() (+1 more)

### Community 50 - "c_locale"
Cohesion: 0.25
Nodes (6): c_locale(), emit_stats_line(), fmt_line(), parse_double_strict(), read_ipc_file(), read_ue4ss_version()

### Community 51 - "EFindName"
Cohesion: 0.29
Nodes (5): EFindName, FNAME_Add, FNAME_Find, FName, data

### Community 52 - "内部工作原理"
Cohesion: 0.50
Nodes (4): 内部工作原理, 取整：为什么是 `+22, +23` 而不是 `+23, +23`, 大厅策略（fail-closed）, 问题：普通 Lua 钩子触发得太晚

### Community 53 - "SizeScoreMod"
Cohesion: 0.18
Nodes (10): ⚠ About the UE4SS build, Configuration, Installation, Links, Manual installation, Mod manager (Thunderstore / r2modman), Requirements, SizeScoreMod (+2 more)

### Community 54 - "CmdReenable"
Cohesion: 0.29
Nodes (7): CmdReenable(), Building from source and tests, Native DLL, Tests, 从源码构建与测试, 原生 DLL, 测试

### Community 55 - "Finding 14: Config Split and Installer Restore"
Cohesion: 0.20
Nodes (5): Mod/SizeScoreMod/Scripts/config.lua (user overrides), Review 3: hotkey_toggle = nil Does Not Disable the Hotkey, Config Split Fix Summary, hotkey_toggle In-Game Hotkey, multiplier_mode = linear_with_overrides

### Community 56 - "How it works internally"
Cohesion: 0.50
Nodes (4): How it works internally, Lobby policy (fail-closed), Problem: a regular Lua hook fires too late, Rounding: why `+22, +23` and not `+23, +23`

### Community 57 - "FCallbackOptions"
Cohesion: 0.67
Nodes (3): FCallbackOptions, a, b

### Community 58 - "2026-12-09 — Full Audit & Fixes"
Cohesion: 0.60
Nodes (5): 2026-12-09 — Full Audit & Fixes, FFrame, OnPreProcessLocalScript(), SizeScoreTestInvokeCallback(), UObject

### Community 59 - "native/build.bat"
Cohesion: 0.67
Nodes (4): native/build.bat, Review 1 (Blocking): VS '18' Path Removal Breaks Build and Tests, Finding 11: VS Path List and Python 3.8+ Compatibility, native/build.bat

## Knowledge Gaps
- **222 isolated node(s):** `UE4SS Mod Enabled Marker (enabled.txt)`, `ROUND_CARRY`, `ROUND_CEIL`, `ROUND_FLOOR`, `ROUND_NEAREST` (+217 more)
  These have ≤1 connection - possible missing edges or undocumented components. (Counts symbols only; 384 node(s) total have ≤1 connection when file, concept and rationale nodes are included.)
- **14 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll` connect `Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll` to `SizeScoreHook.cpp`, `run_tests.py`, `Install-SizeScoreMod.ps1`, `native/build.bat`, `Fail-Closed Lobby Policy`?**
  _High betweenness centrality (0.195) - this node is a cross-community bridge._
- **Are the 2 inferred relationships involving `sync_state()` (e.g. with ``runtime\status.txt` — diagnostics without the console` and ``runtime\status.txt` — 无需控制台的诊断`) actually correct?**
  _`sync_state()` has 2 INFERRED edges - model-reasoned connections that need verification._
- **What connects `UE4SS Mod Enabled Marker (enabled.txt)`, `ROUND_CARRY`, `ROUND_CEIL` to the rest of the system?**
  _222 weakly-connected nodes found - possible documentation gaps or missing edges._
- **Should `SizeScoreHook.cpp` be split into smaller, more focused modules?**
  _Cohesion score 0.13043478260869565 - nodes in this community are weakly interconnected._
- **Why does `Finding 15: CmdDisable Export (disabled_by_lua)` connect `run_tests.py` to `SizeScoreHook.cpp`, `Lua Runtime Main Loop`?**
  _High betweenness centrality (0.146) - this node is a cross-community bridge._
- **Should `Lua Runtime Main Loop` be split into smaller, more focused modules?**
  _Cohesion score 0.0979020979020979 - nodes in this community are weakly interconnected._
- **Why does `SizeScoreMod — 观察得分随躲藏者体型缩放` connect `SizeScoreMod — 观察得分随躲藏者体型缩放` to `[1.1.0] — 2026-12-09`, `内部工作原理`, `CmdReenable`?**
  _High betweenness centrality (0.065) - this node is a cross-community bridge._