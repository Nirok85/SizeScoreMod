# Graph Report - SizeScoreMod  (2026-12-10)

## Corpus Check
- 15 files · ~64,468 words
- Verdict: corpus is large enough that graph structure adds value.
- Unclassified: 6 file(s) not represented in the graph (top: (none) 3, .dll 1, .sha256 1)

## Summary
- 651 nodes · 1068 edges · 48 communities (35 shown, 13 thin omitted)
- Extraction: 94% EXTRACTED · 6% INFERRED · 0% AMBIGUOUS · INFERRED: 64 edges (avg confidence: 0.9)
- Token cost: 32,430 input · 12,903 output

## Graph Freshness
- Built from commit: `5c62e86b`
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
- 2026-12-09 — Full Audit & Fixes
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
- [1.1.0] — 2026-12-09
- parse_multipliers_file
- Live In-Game Verification (cLeon_game?listen)
- Fail-Closed Lobby Policy
- CmdConfigure
- CmdSyncMultipliers
- PlayerEntry
- c_locale
- FFieldLayoutMirror
- invoke_reg_pls_seh
- SkipCode

## God Nodes (most connected - your core abstractions)
1. `sync_state()` - 27 edges
2. `FArrayPropertyLayoutMirrorEditor` - 26 edges
3. `FArrayPropertyLayoutMirrorShipping` - 24 edges
4. `is_valid()` - 23 edges
5. `FPropertyLayoutMirrorEditor` - 23 edges
6. `FPropertyLayoutMirrorShipping` - 21 edges
7. `ParsedConfig` - 20 edges
8. `wmain()` - 19 edges
9. `log()` - 18 edges
10. `process_frame_core()` - 17 edges

## Surprising Connections (you probably didn't know these)
- `Architecture & Security Hardening` --references--> `read_session_info()`  [INFERRED]
  MODLOG.md → Mod/SizeScoreMod/Scripts/main.lua
- `Verification Summary` --references--> `FFrame`  [INFERRED]
  MODLOG.md → native/SizeScoreHook.cpp
- `Сборка DLL и автотесты` --references--> `FFrame`  [INFERRED]
  README.md → native/SizeScoreHook.cpp
- `2026-12-09 — Full Audit & Fixes` --references--> `CmdDisable()`  [INFERRED]
  MODLOG.md → native/SizeScoreHook.cpp
- `Как это работает внутри и гарантии безопасности` --references--> `is_valid_mem()`  [INFERRED]
  README.md → native/SizeScoreHook.cpp

## Import Cycles
- None detected.

## Hyperedges (group relationships)
- **Audit → Review → Modlog Remediation Trail** — audit_report, audit_review_report, modlog_full_audit_fixes [EXTRACTED 1.00]
- **Fail-Closed Session Policy Set** — readme_fail_closed_policy, readme_allow_lan_without_session, readme_searchtag_37_no_mods_gate, readme_allow_degraded_fallback [INFERRED 0.85]
- **Native Pre-Hook ABI/Memory Safety Stack** — readme_native_pre_hook, readme_register_process_local_script_pre_callback, readme_addtoviewdatas_hook, readme_virtualquery_abi_validation [INFERRED 0.85]

## Communities (48 total, 13 thin omitted)

### Community 0 - "SizeScoreHook.cpp"
Cohesion: 0.13
Nodes (15): apply_scale_safe(), check_game_thread_seh(), check_target_frame_node_seh(), clamp_mult(), FnFindProperty, FnFNameCtor, FnIsInGameThread, is_data_class_status() (+7 more)

### Community 1 - "Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll"
Cohesion: 0.15
Nodes (13): Finding 12: classify_popup_tier Threshold Constants, Finding 16: Empty enabled.txt Documented as Marker, BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server) Hook Target, UE4SS Console Commands (sizescore status/toggle/reload/reset), DEGRADED (LookState only) Mode, enabled.txt Empty Marker File, Host-Side HUD Badge, Hunter:ShowEvent(Client) -> NI_LookPointTrail (+5 more)

### Community 2 - "Lua Runtime Main Loop"
Cohesion: 0.10
Nodes (63): Finding 10: VIS_HIDDEN/VIS_HIT_TEST_INVISIBLE Constants, Исправлено (критичное), absorb_native_stats(), addr_hex(), append_instance_id_line(), apply_mult_hysteresis(), can_attempt_hook(), check_has_authority() (+55 more)

### Community 3 - "mock_ue4ss.cpp"
Cohesion: 0.07
Nodes (22): [1.0.1] — 2026-12-09, EFindName, FNAME_Add, FNAME_Find, FakeLayoutBootstrap, FCallbackOptions, a, b (+14 more)

### Community 4 - "run_tests.py"
Cohesion: 0.13
Nodes (22): native/build.bat, Finding 15: CmdDisable Export (disabled_by_lua), Finding 4: build_stamp=__TIMESTAMP__ and SHA-256 Freshness, Finding 17: Compiled DLL Kept in Source Tree with Freshness Check, Finding 1b: Export Name Prefix-Scan Fallback (find_export_by_prefix), Finding 3: Hardcoded FFrame Offsets and Positional OutParm Fallback, Finding 2: Missing Test of the Real FFrame& Path, AUDIT.txt Project Audit Report (17 findings, all fixed) (+14 more)

### Community 5 - "run_tests.py"
Cohesion: 0.07
Nodes (13): Test Dependency: lupa>=2.0, build_with_msvc(), _decode_partial(), discover_game_dirs(), find_real_ue4ss(), find_vcvars64(), installer_call(), make_fake_game() (+5 more)

### Community 6 - "Pure Size Math and Policy"
Cohesion: 0.23
Nodes (12): Finding 9: Explicit normalize_size_key Condition, Finding 13: Anchored Size Parser Pattern, clamp(), is_finite_number(), M.compute_scale_from_geometry(), M.normalize_size_key(), M.parse_size_from_class_name(), M.parse_size_from_show_text() (+4 more)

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
Cohesion: 0.07
Nodes (30): CmdReenable(), CmdResetStats(), CmdTestResetLatch(), CmdTestSetGameThreadGuard(), fnv1a_text_lines(), init_fake_array_property(), MockFFrame, slots (+22 more)

### Community 16 - "2026-12-09 — Full Audit & Fixes"
Cohesion: 0.16
Nodes (14): 2026-12-09 — Full Audit & Fixes, Architecture & Security Hardening, Environment & Game Facts (Verified), SizeScoreMod — Mod Log, Verification Summary, FFrame, OnPreProcessLocalScript(), SizeScoreTestInvokeCallback() (+6 more)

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
Cohesion: 0.15
Nodes (12): Mod/SizeScoreMod/Scripts/config.lua (user overrides), Review 3: hotkey_toggle = nil Does Not Disable the Hotkey, Assert-GameNotRunning(), Assert-Ue4ssInstalled(), Get-NormalizedSourceSha256(), Get-NormalizedTextFile(), Get-RawFileSha256(), Get-RunningGameProcesses() (+4 more)

### Community 28 - "[1.1.0] — 2026-12-09"
Cohesion: 0.15
Nodes (12): [1.0.0] — 2026-12-09, [1.1.0] — 2026-12-09, [1.1.1] — 2026-12-10, Changelog, Безопасность / надёжность нативной DLL, Добавлено, Добавлено, Документация (+4 more)

### Community 29 - "parse_multipliers_file"
Cohesion: 0.21
Nodes (14): fnv1a_32_bytes(), fnv1a_32_line(), has_control_bytes(), IpcLineCursor, data, len, pos, next_ipc_line() (+6 more)

### Community 30 - "Live In-Game Verification (cLeon_game?listen)"
Cohesion: 0.15
Nodes (7): MODLOG Verified Environment & Game Facts, Live In-Game Verification (cLeon_game?listen), MECCHA CHAMELEON (Steam AppID 4704690, PenguinHotel-Win64-Shipping.exe), Offline + Native C++ Test Suite Verification, UE4SS v4.0.0 (30afe5ff, dwmapi.dll proxy), multiplier_mode = linear_with_overrides, Size-to-Multiplier Scaling Table

### Community 31 - "Fail-Closed Lobby Policy"
Cohesion: 0.20
Nodes (8): allow_lan_without_session Config Key, Finding 8: Heavy Game-Thread Work Every 250 ms, read_session_info_cached + State.SessionCache, Review 4: read_session_info_cached Ignores GameState Object Change, Finding 5: Dead supports_mods Field, Policy Fix Summary (supports_mods, LAN opt-in, session cache), allow_lan_without_session Option, VirtualQuery Memory/ABI Validation (is_valid_mem)

### Community 32 - "CmdConfigure"
Cohesion: 0.27
Nodes (10): extract_and_validate_frame_seh(), FScriptArray, Data, Max, Num, is_canonical_ptr(), is_valid_mem(), probe_param_property_seh() (+2 more)

### Community 33 - "CmdSyncMultipliers"
Cohesion: 0.21
Nodes (18): CmdConfigure(), CmdDisable(), CmdEnsureHook(), CmdSyncMultipliers(), CmdTestSetModRoot(), CmdWriteStats(), ensure_runtime_dir(), fmt_path() (+10 more)

### Community 34 - "PlayerEntry"
Cohesion: 0.20
Nodes (10): find_entry(), PlayerEntry, base_total, carry, hits, label, mult, ps_addr (+2 more)

### Community 35 - "c_locale"
Cohesion: 0.29
Nodes (5): c_locale(), emit_stats_line(), fmt_line(), parse_double_strict(), read_ue4ss_version()

### Community 36 - "FFieldLayoutMirror"
Cohesion: 0.25
Nodes (8): FFieldLayoutMirror, class_private, flags_private, name_private, next, owner, pad, vtable

### Community 37 - "invoke_reg_pls_seh"
Cohesion: 0.70
Nodes (4): call_reg_pls(), FnRegPLS, invoke_reg_pls_inner(), invoke_reg_pls_seh()

### Community 38 - "SkipCode"
Cohesion: 0.50
Nodes (4): SkipCode, SKIP_CODE_FRAME_UNREADABLE, SKIP_CODE_NONE, SKIP_CODE_NOT_TARGET_NODE

## Knowledge Gaps
- **222 isolated node(s):** `UE4SS Mod Enabled Marker (enabled.txt)`, `ROUND_CARRY`, `ROUND_CEIL`, `ROUND_FLOOR`, `ROUND_NEAREST` (+217 more)
  These have ≤1 connection - possible missing edges or undocumented components. (Counts symbols only; 317 node(s) total have ≤1 connection when file, concept and rationale nodes are included.)
- **13 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll` connect `Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll` to `SizeScoreHook.cpp`, `run_tests.py`, `run_tests.py`, `Install-SizeScoreMod.ps1`, `Live In-Game Verification (cLeon_game?listen)`, `Fail-Closed Lobby Policy`?**
  _High betweenness centrality (0.213) - this node is a cross-community bridge._
- **What connects `UE4SS Mod Enabled Marker (enabled.txt)`, `ROUND_CARRY`, `ROUND_CEIL` to the rest of the system?**
  _222 weakly-connected nodes found - possible documentation gaps or missing edges._
- **Should `SizeScoreHook.cpp` be split into smaller, more focused modules?**
  _Cohesion score 0.13043478260869565 - nodes in this community are weakly interconnected._
- **Why does `Finding 15: CmdDisable Export (disabled_by_lua)` connect `run_tests.py` to `SizeScoreHook.cpp`, `Lua Runtime Main Loop`?**
  _High betweenness centrality (0.191) - this node is a cross-community bridge._
- **Should `Lua Runtime Main Loop` be split into smaller, more focused modules?**
  _Cohesion score 0.0979020979020979 - nodes in this community are weakly interconnected._
- **Why does `FArrayPropertyLayoutMirrorEditor` connect `FArrayPropertyLayoutMirrorEditor` to `SizeScoreHook.cpp`?**
  _High betweenness centrality (0.072) - this node is a cross-community bridge._
- **Should `mock_ue4ss.cpp` be split into smaller, more focused modules?**
  _Cohesion score 0.07058823529411765 - nodes in this community are weakly interconnected._