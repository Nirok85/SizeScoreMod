# Graph Report - SizeScoreMod  (2026-12-09)

## Corpus Check
- 14 files · ~33,891 words
- Verdict: corpus is large enough that graph structure adds value.
- Unclassified: 6 file(s) not represented in the graph (top: (none) 3, .dll 1, .sha256 1)

## Summary
- 392 nodes · 670 edges · 30 communities (23 shown, 7 thin omitted)
- Extraction: 92% EXTRACTED · 8% INFERRED · 0% AMBIGUOUS · INFERRED: 51 edges (avg confidence: 0.9)
- Token cost: 32,430 input · 12,903 output

## Graph Freshness
- Built from commit: `29fbc355`
- Run `git rev-parse HEAD` and compare to check if the graph is stale.
- Run `graphify update .` after code changes (no API cost).

## Community Hubs (Navigation)
- SizeScoreHook.cpp
- Session Policy and Installer
- Lua Runtime Main Loop
- mock_ue4ss.cpp
- run_tests.py
- PlayerEntry
- Pure Size Math and Policy
- Frame Validation Status Codes
- Native Point Event Buffer
- Native Rounding Mode Enum
- Test FOutParmRec Layout
- Test FScriptArray Layout
- test_native_hook.cpp
- DllApi
- StressCtx
- RuntimeConfig
- test_main_integration.lua
- wmain
- SizeScoreMod — Mod Log
- wmain
- FOutParmRec
- FOutParmRec
- FScriptArray
- stress_config_thread

## God Nodes (most connected - your core abstractions)
1. `is_valid()` - 21 edges
2. `sync_state()` - 20 edges
3. `DllApi` - 20 edges
4. `FrameExtractStatus` - 14 edges
5. `CmdSyncMultipliers()` - 14 edges
6. `log()` - 13 edges
7. `StressCtx` - 13 edges
8. `CmdConfigure()` - 12 edges
9. `Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll` - 12 edges
10. `RuntimeConfig` - 11 edges

## Surprising Connections (you probably didn't know these)
- `Verification Summary` --references--> `FFrame`  [INFERRED]
  MODLOG.md → native/SizeScoreHook.cpp
- `Architecture & Security Hardening` --references--> `read_session_info()`  [INFERRED]
  MODLOG.md → Mod/SizeScoreMod/Scripts/main.lua
- `Сборка DLL и автотесты` --references--> `FFrame`  [INFERRED]
  README.md → native/SizeScoreHook.cpp
- `2026-12-09 — Full Audit & Fixes` --references--> `UObject`  [INFERRED]
  MODLOG.md → native/SizeScoreHook.cpp
- `2026-12-09 — Full Audit & Fixes` --references--> `FFrame`  [INFERRED]
  MODLOG.md → native/SizeScoreHook.cpp

## Import Cycles
- None detected.

## Hyperedges (group relationships)
- **Audit → Review → Modlog Remediation Trail** — audit_report, audit_review_report, modlog_full_audit_fixes [EXTRACTED 1.00]
- **Fail-Closed Session Policy Set** — readme_fail_closed_policy, readme_allow_lan_without_session, readme_searchtag_37_no_mods_gate, readme_allow_degraded_fallback [INFERRED 0.85]
- **Native Pre-Hook ABI/Memory Safety Stack** — readme_native_pre_hook, readme_register_process_local_script_pre_callback, readme_addtoviewdatas_hook, readme_virtualquery_abi_validation [INFERRED 0.85]

## Communities (30 total, 7 thin omitted)

### Community 0 - "SizeScoreHook.cpp"
Cohesion: 0.07
Nodes (51): 2026-12-09 — Full Audit & Fixes, apply_scale_safe(), call_reg_pls_seh(), check_game_thread_seh(), clamp_mult(), CmdConfigure(), CmdDisable(), CmdEnsureHook() (+43 more)

### Community 1 - "Session Policy and Installer"
Cohesion: 0.05
Nodes (32): allow_lan_without_session Config Key, Finding 12: classify_popup_tier Threshold Constants, Mod/SizeScoreMod/Scripts/config.lua (user overrides), Finding 16: Empty enabled.txt Documented as Marker, Finding 8: Heavy Game-Thread Work Every 250 ms, read_session_info_cached + State.SessionCache, Review 4: read_session_info_cached Ignores GameState Object Change, Review 3: hotkey_toggle = nil Does Not Disable the Hotkey (+24 more)

### Community 2 - "Lua Runtime Main Loop"
Cohesion: 0.15
Nodes (41): Finding 10: VIS_HIDDEN/VIS_HIT_TEST_INVISIBLE Constants, addr_hex(), can_attempt_hook(), check_has_authority(), copy_defaults(), destroy_hud(), dlog(), ensure_hud() (+33 more)

### Community 3 - "mock_ue4ss.cpp"
Cohesion: 0.07
Nodes (16): EFindName, FNAME_Add, FNAME_Find, FCallbackOptions, a, b, FFrame, slots (+8 more)

### Community 4 - "run_tests.py"
Cohesion: 0.06
Nodes (29): native/build.bat, Finding 15: CmdDisable Export (disabled_by_lua), Finding 4: build_stamp=__TIMESTAMP__ and SHA-256 Freshness, Finding 17: Compiled DLL Kept in Source Tree with Freshness Check, Finding 1b: Export Name Prefix-Scan Fallback (find_export_by_prefix), Finding 3: Hardcoded FFrame Offsets and Positional OutParm Fallback, Finding 2: Missing Test of the Real FFrame& Path, AUDIT.txt Project Audit Report (17 findings, all fixed) (+21 more)

### Community 5 - "PlayerEntry"
Cohesion: 0.22
Nodes (9): PlayerEntry, base_total, carry, hits, label, mult, ps_addr, scaled_total (+1 more)

### Community 6 - "Pure Size Math and Policy"
Cohesion: 0.23
Nodes (12): Finding 9: Explicit normalize_size_key Condition, Finding 13: Anchored Size Parser Pattern, clamp(), is_finite_number(), M.compute_scale_from_geometry(), M.normalize_size_key(), M.parse_size_from_class_name(), M.parse_size_from_show_text() (+4 more)

### Community 7 - "Frame Validation Status Codes"
Cohesion: 0.14
Nodes (14): FrameExtractStatus, FRAME_STATUS_ERR_ARRAY_BOUNDS, FRAME_STATUS_ERR_ARRAY_DATA, FRAME_STATUS_ERR_BAD_POINTS, FRAME_STATUS_ERR_BAD_PS_PTR, FRAME_STATUS_ERR_FRAME_MEM, FRAME_STATUS_ERR_MISSING_PROP_ID, FRAME_STATUS_ERR_NOT_GAME_THREAD (+6 more)

### Community 9 - "Native Point Event Buffer"
Cohesion: 0.33
Nodes (6): RecentEvent, base_pts, carry_after, mult, ps_addr, scaled_pts

### Community 10 - "Native Rounding Mode Enum"
Cohesion: 0.40
Nodes (5): RoundMode, ROUND_CARRY, ROUND_CEIL, ROUND_FLOOR, ROUND_NEAREST

### Community 11 - "Test FOutParmRec Layout"
Cohesion: 0.50
Nodes (4): FOutParmRec, Next, PropAddr, Property

### Community 12 - "Test FScriptArray Layout"
Cohesion: 0.50
Nodes (4): FScriptArray, Data, Max, Num

### Community 14 - "test_native_hook.cpp"
Cohesion: 0.19
Nodes (5): MockFFrame, slots, FnLuaCmd, MockFFrame, slots

### Community 15 - "DllApi"
Cohesion: 0.13
Nodes (12): DllApi, cfg, disable, ensure, eval_cb, eval_frame, get_sha, hDll (+4 more)

### Community 16 - "StressCtx"
Cohesion: 0.18
Nodes (10): StressCtx, api, cfg_path, failures, fake_fn, fake_ps05, fake_ps_prop, fake_pts_prop (+2 more)

### Community 17 - "RuntimeConfig"
Cohesion: 0.20
Nodes (10): RuntimeConfig, config_gen, enabled, hunter_fn, min_points, ps_offset, ps_prop, pts_offset (+2 more)

### Community 18 - "test_main_integration.lua"
Cohesion: 0.36
Nodes (4): make_array(), make_obj(), read_file(), setup_mock_env()

### Community 19 - "wmain"
Cohesion: 0.43
Nodes (7): fnv1a_text_lines(), load_dll(), read_file_str(), unload_dll(), wmain(), write_checked_ipc(), write_file_utf8()

### Community 20 - "SizeScoreMod — Mod Log"
Cohesion: 0.40
Nodes (4): Architecture & Security Hardening, Environment & Game Facts (Verified), SizeScoreMod — Mod Log, Verification Summary

### Community 21 - "wmain"
Cohesion: 0.60
Nodes (4): fnv1a_text_lines(), read_file_str(), wmain(), write_checked_ipc()

### Community 22 - "FOutParmRec"
Cohesion: 0.50
Nodes (4): FOutParmRec, Next, PropAddr, Property

### Community 23 - "FOutParmRec"
Cohesion: 0.50
Nodes (4): FOutParmRec, Next, PropAddr, Property

### Community 24 - "FScriptArray"
Cohesion: 0.50
Nodes (4): FScriptArray, Data, Max, Num

## Knowledge Gaps
- **90 isolated node(s):** `Data`, `Num`, `Max`, `Property`, `PropAddr` (+85 more)
  These have ≤1 connection - possible missing edges or undocumented components. (Counts symbols only; 155 node(s) total have ≤1 connection when file, concept and rationale nodes are included.)
- **7 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll` connect `Session Policy and Installer` to `SizeScoreHook.cpp`, `run_tests.py`?**
  _High betweenness centrality (0.251) - this node is a cross-community bridge._
- **Are the 2 inferred relationships involving `DllApi` (e.g. with `stress_config_thread()` and `wmain()`) actually correct?**
  _`DllApi` has 2 INFERRED edges - model-reasoned connections that need verification._
- **What connects `Data`, `Num`, `Max` to the rest of the system?**
  _90 weakly-connected nodes found - possible documentation gaps or missing edges._
- **Should `SizeScoreHook.cpp` be split into smaller, more focused modules?**
  _Cohesion score 0.06927551560021153 - nodes in this community are weakly interconnected._
- **Why does `Finding 15: CmdDisable Export (disabled_by_lua)` connect `run_tests.py` to `SizeScoreHook.cpp`, `Lua Runtime Main Loop`?**
  _High betweenness centrality (0.200) - this node is a cross-community bridge._
- **Should `Session Policy and Installer` be split into smaller, more focused modules?**
  _Cohesion score 0.05142857142857143 - nodes in this community are weakly interconnected._
- **Why does `DllApi` connect `DllApi` to `StressCtx`, `stress_config_thread`, `wmain`, `test_native_hook.cpp`?**
  _High betweenness centrality (0.064) - this node is a cross-community bridge._