# Graph Report - SizeScoreMod  (2026-12-09)

## Corpus Check
- 13 files · ~14,986 words
- Verdict: corpus is large enough that graph structure adds value.

## Summary
- 249 nodes · 432 edges · 14 communities (13 shown, 1 thin omitted)
- Extraction: 89% EXTRACTED · 11% INFERRED · 0% AMBIGUOUS · INFERRED: 49 edges (avg confidence: 0.91)
- Token cost: 0 input · 0 output

## Community Hubs (Navigation)
- Native Hook Core and Docs
- Session Policy and Installer
- Lua Runtime Main Loop
- Audit Findings and Remediation
- Test Harness and Build
- Native IPC and Multiplier State
- Pure Size Math and Policy
- Frame Validation Status Codes
- DLL Entry and Export Resolution
- Native Point Event Buffer
- Native Rounding Mode Enum
- Test FOutParmRec Layout
- Test FScriptArray Layout

## God Nodes (most connected - your core abstractions)
1. `is_valid()` - 19 edges
2. `sync_state()` - 19 edges
3. `Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll` - 12 edges
4. `FrameExtractStatus` - 11 edges
5. `PlayerEntry` - 10 edges
6. `log()` - 9 edges
7. `addr_hex()` - 9 edges
8. `process_frame_core()` - 9 edges
9. `SizeScoreMod` - 8 edges
10. `AUDIT.txt Project Audit Report (17 findings, all fixed)` - 8 edges

## Surprising Connections (you probably didn't know these)
- `2026-12-09 — Full Audit & Fixes` --references--> `ensure_runtime_dir()`  [INFERRED]
  MODLOG.md → native/SizeScoreHook.cpp
- `Architecture & Security Hardening` --references--> `read_session_info()`  [INFERRED]
  MODLOG.md → Mod/SizeScoreMod/Scripts/main.lua
- `Verification Summary` --references--> `FFrame`  [INFERRED]
  MODLOG.md → native/SizeScoreHook.cpp
- `Сборка DLL и автотесты` --references--> `FFrame`  [INFERRED]
  README.md → native/SizeScoreHook.cpp
- `2026-12-09 — Full Audit & Fixes` --references--> `CmdDisable()`  [INFERRED]
  MODLOG.md → native/SizeScoreHook.cpp

## Import Cycles
- None detected.

## Hyperedges (group relationships)
- **Audit → Review → Modlog Remediation Trail** — audit_report, audit_review_report, modlog_full_audit_fixes [EXTRACTED 1.00]
- **Native Pre-Hook ABI/Memory Safety Stack** — readme_native_pre_hook, readme_register_process_local_script_pre_callback, readme_addtoviewdatas_hook, readme_virtualquery_abi_validation [INFERRED 0.85]
- **Fail-Closed Session Policy Set** — readme_fail_closed_policy, readme_allow_lan_without_session, readme_searchtag_37_no_mods_gate, readme_allow_degraded_fallback [INFERRED 0.85]

## Communities (14 total, 1 thin omitted)

### Community 0 - "Native Hook Core and Docs"
Cohesion: 0.06
Nodes (38): 2026-12-09 — Full Audit & Fixes, Architecture & Security Hardening, Environment & Game Facts (Verified), SizeScoreMod — Mod Log, Verification Summary, apply_scale(), CmdDisable(), extract_and_validate_frame_seh() (+30 more)

### Community 1 - "Session Policy and Installer"
Cohesion: 0.07
Nodes (24): allow_lan_without_session Config Key, Finding 12: classify_popup_tier Threshold Constants, Mod/SizeScoreMod/Scripts/config.lua (user overrides), Review 3: hotkey_toggle = nil Does Not Disable the Hotkey, UE4SS Mod Enabled Marker (enabled.txt), MODLOG Verified Environment & Game Facts, MECCHA CHAMELEON (Steam AppID 4704690, PenguinHotel-Win64-Shipping.exe), UE4SS v4.0.0 (30afe5ff, dwmapi.dll proxy) (+16 more)

### Community 2 - "Lua Runtime Main Loop"
Cohesion: 0.18
Nodes (33): Finding 10: VIS_HIDDEN/VIS_HIT_TEST_INVISIBLE Constants, addr_hex(), check_has_authority(), destroy_hud(), dlog(), ensure_hud(), get_game_state(), get_local_pc() (+25 more)

### Community 3 - "Audit Findings and Remediation"
Cohesion: 0.12
Nodes (22): Finding 15: CmdDisable Export (disabled_by_lua), Finding 4: build_stamp=__TIMESTAMP__ and SHA-256 Freshness, Finding 17: Compiled DLL Kept in Source Tree with Freshness Check, Finding 1b: Export Name Prefix-Scan Fallback (find_export_by_prefix), Finding 3: Hardcoded FFrame Offsets and Positional OutParm Fallback, Finding 2: Missing Test of the Real FFrame& Path, Finding 8: Heavy Game-Thread Work Every 250 ms, read_session_info_cached + State.SessionCache (+14 more)

### Community 4 - "Test Harness and Build"
Cohesion: 0.10
Nodes (9): native/build.bat, Review Verdict: Lua Tests Pass, Full Test Run Fails on MSVC Discovery, Review 1 (Blocking): VS '18' Path Removal Breaks Build and Tests, Finding 11: VS Path List and Python 3.8+ Compatibility, Live In-Game Verification (cLeon_game?listen), Offline + Native C++ Test Suite Verification, native/build.bat, Test Dependency: lupa>=2.0 (+1 more)

### Community 5 - "Native IPC and Multiplier State"
Cohesion: 0.13
Nodes (18): clamp_mult(), CmdConfigure(), CmdSyncMultipliers(), CmdWriteStats(), ensure_runtime_dir(), find_entry(), make_runtime_path(), parse_hex_u64() (+10 more)

### Community 6 - "Pure Size Math and Policy"
Cohesion: 0.18
Nodes (7): Finding 16: Empty enabled.txt Documented as Marker, Finding 9: Explicit normalize_size_key Condition, Finding 13: Anchored Size Parser Pattern, clamp(), M.normalize_size_key(), M.resolve_multiplier(), Misc Fix Summary (normalize_size_key, anchored parser, SetVisibility, VS 2026, enabled.txt)

### Community 7 - "Frame Validation Status Codes"
Cohesion: 0.18
Nodes (11): FrameExtractStatus, FRAME_STATUS_ERR_ARRAY_BOUNDS, FRAME_STATUS_ERR_ARRAY_DATA, FRAME_STATUS_ERR_BAD_PS_PTR, FRAME_STATUS_ERR_FRAME_MEM, FRAME_STATUS_ERR_OBJECT_MISMATCH, FRAME_STATUS_ERR_OUTPARMS_MEM, FRAME_STATUS_ERR_SEH_FAULT (+3 more)

### Community 8 - "DLL Entry and Export Resolution"
Cohesion: 0.25
Nodes (4): CmdEnsureHook(), DllMain(), find_export_by_prefix(), read_ue4ss_version()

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

## Knowledge Gaps
- **45 isolated node(s):** `UE4SS Mod Enabled Marker (enabled.txt)`, `Data`, `Num`, `Max`, `Property` (+40 more)
  These have ≤1 connection - possible missing edges or undocumented components. (Counts symbols only; 82 node(s) total have ≤1 connection when file, concept and rationale nodes are included.)
- **1 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll` connect `Session Policy and Installer` to `Native Hook Core and Docs`, `Test Harness and Build`?**
  _High betweenness centrality (0.300) - this node is a cross-community bridge._
- **Are the 3 inferred relationships involving `Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll` (e.g. with `Install-SizeScoreMod.ps1` and `Native Pre-Hook Safety Hardening`) actually correct?**
  _`Native Pre-Hook SizeScoreHook.cpp / SizeScoreHook.dll` has 3 INFERRED edges - model-reasoned connections that need verification._
- **What connects `UE4SS Mod Enabled Marker (enabled.txt)`, `Data`, `Num` to the rest of the system?**
  _45 weakly-connected nodes found - possible documentation gaps or missing edges._
- **Should `Native Hook Core and Docs` be split into smaller, more focused modules?**
  _Cohesion score 0.058001397624039136 - nodes in this community are weakly interconnected._
- **Why does `Finding 15: CmdDisable Export (disabled_by_lua)` connect `Audit Findings and Remediation` to `Native Hook Core and Docs`, `Lua Runtime Main Loop`?**
  _High betweenness centrality (0.247) - this node is a cross-community bridge._
- **Should `Session Policy and Installer` be split into smaller, more focused modules?**
  _Cohesion score 0.06827880512091039 - nodes in this community are weakly interconnected._
- **Why does `FrameExtractStatus` connect `Frame Validation Status Codes` to `Native Hook Core and Docs`?**
  _High betweenness centrality (0.079) - this node is a cross-community bridge._