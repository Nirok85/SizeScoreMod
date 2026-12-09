# Graph Report - SizeScoreMod  (2026-12-09)

## Corpus Check
- Corpus is ~10,599 words - fits in a single context window. You may not need a graph.

## Summary
- 162 nodes · 284 edges · 10 communities
- Extraction: 93% EXTRACTED · 7% INFERRED · 0% AMBIGUOUS · INFERRED: 19 edges (avg confidence: 0.92)
- Token cost: 32,430 input · 12,903 output

## Graph Freshness
- Built from commit: `dfaadabe`
- Run `git rev-parse HEAD` and compare to check if the graph is stale.
- Run `graphify update .` after code changes (no API cost).

## Community Hubs (Navigation)
- Native Hook Core and Frame Parser
- UE4SS Lua Runtime and HUD
- Documentation Policy and Test Harness
- Native Multiplier State and IPC
- Frame Validation Status Codes
- Pure Size Math and Policy
- UE4SS ABI and DLL Entry
- Native Point Event Buffer
- Native Rounding Mode Enum
- Test Mock ScriptArray Struct

## God Nodes (most connected - your core abstractions)
1. `sync_state()` - 19 edges
2. `is_valid()` - 18 edges
3. `FrameExtractStatus` - 11 edges
4. `SizeScoreMod README` - 11 edges
5. `PlayerEntry` - 10 edges
6. `process_frame_core()` - 9 edges
7. `log()` - 8 edges
8. `addr_hex()` - 8 edges
9. `update_hud()` - 8 edges
10. `register_degraded_post_hook()` - 8 edges

## Surprising Connections (you probably didn't know these)
- `Native Pre-Hook Architecture` --rationale_for--> `init_native_hook()`  [INFERRED]
  README.md → Mod/SizeScoreMod/Scripts/main.lua
- `SizeScoreMod README` --conceptually_related_to--> `update_hud()`  [INFERRED]
  README.md → Mod/SizeScoreMod/Scripts/main.lua
- `Degraded Fallback Policy` --rationale_for--> `register_degraded_post_hook()`  [INFERRED]
  README.md → Mod/SizeScoreMod/Scripts/main.lua
- `Deterministic Size Override Precedence` --rationale_for--> `M.resolve_multiplier()`  [INFERRED]
  README.md → Mod/SizeScoreMod/Scripts/size_math.lua
- `Carry Rounding Point Conservation` --rationale_for--> `M.scale_points()`  [INFERRED]
  README.md → Mod/SizeScoreMod/Scripts/size_math.lua

## Import Cycles
- None detected.

## Hyperedges (group relationships)
- **Fail-Closed Lobby and Degraded Fallback Guard** — readme_fail_closed_lobby_policy, readme_degraded_fallback_policy, mod_sizescoremod_scripts_main_read_session_info, mod_sizescoremod_scripts_size_math_m_evaluate_session_policy, mod_sizescoremod_scripts_main_register_degraded_post_hook, mod_sizescoremod_scripts_main_update_hud [INFERRED 0.95]
- **Native Pre-Hook Score Scaling Pipeline** — readme_native_pre_hook_architecture, mod_sizescoremod_scripts_main_init_native_hook, native_sizescorehook_cmdensurehook, native_sizescorehook_onpreprocesslocalscript, native_sizescorehook_extract_and_validate_frame_seh, mod_sizescoremod_scripts_size_math_m_scale_points [INFERRED 0.95]
- **Offline Lua and Native DLL Verification Suite** — modlog_verification_summary, tests_requirements_lupa_dependency, tests_run_tests, tests_test_size_math, tests_test_native_hook [INFERRED 0.95]

## Communities (10 total, 0 thin omitted)

### Community 0 - "Native Hook Core and Frame Parser"
Cohesion: 0.07
Nodes (26): apply_scale(), extract_and_validate_frame_seh(), FnRegPLS, FOutParmRec, Next, PropAddr, Property, FScriptArray (+18 more)

### Community 1 - "UE4SS Lua Runtime and HUD"
Cohesion: 0.20
Nodes (29): addr_hex(), check_has_authority(), destroy_hud(), dlog(), ensure_hud(), get_game_state(), get_local_pc(), get_player_label() (+21 more)

### Community 2 - "Documentation Policy and Test Harness"
Cohesion: 0.09
Nodes (11): UE4SS Mod Enabled Marker (enabled.txt), read_session_info(), SizeScoreMod Mod Log, Offline and Live In-Game Verification Suite, OnPreProcessLocalScript(), Carry Rounding Point Conservation, Decoy Point Multiplier Inheritance, Deterministic Size Override Precedence (+3 more)

### Community 3 - "Native Multiplier State and IPC"
Cohesion: 0.12
Nodes (17): clamp_mult(), CmdConfigure(), CmdSyncMultipliers(), CmdWriteStats(), find_entry(), make_runtime_path(), parse_hex_u64(), PlayerEntry (+9 more)

### Community 4 - "Frame Validation Status Codes"
Cohesion: 0.18
Nodes (11): FrameExtractStatus, FRAME_STATUS_ERR_ARRAY_BOUNDS, FRAME_STATUS_ERR_ARRAY_DATA, FRAME_STATUS_ERR_BAD_PS_PTR, FRAME_STATUS_ERR_FRAME_MEM, FRAME_STATUS_ERR_OBJECT_MISMATCH, FRAME_STATUS_ERR_OUTPARMS_MEM, FRAME_STATUS_ERR_SEH_FAULT (+3 more)

### Community 5 - "Pure Size Math and Policy"
Cohesion: 0.24
Nodes (5): clamp(), M.evaluate_session_policy(), M.normalize_size_key(), M.resolve_multiplier(), M.scale_points()

### Community 6 - "UE4SS ABI and DLL Entry"
Cohesion: 0.22
Nodes (4): CmdEnsureHook(), DllMain(), read_ue4ss_version(), set_abi_status()

### Community 7 - "Native Point Event Buffer"
Cohesion: 0.33
Nodes (6): RecentEvent, base_pts, carry_after, mult, ps_addr, scaled_pts

### Community 8 - "Native Rounding Mode Enum"
Cohesion: 0.40
Nodes (5): RoundMode, ROUND_CARRY, ROUND_CEIL, ROUND_FLOOR, ROUND_NEAREST

### Community 9 - "Test Mock ScriptArray Struct"
Cohesion: 0.50
Nodes (4): FScriptArray, Data, Max, Num

## Knowledge Gaps
- **41 isolated node(s):** `Data`, `Num`, `Max`, `Property`, `PropAddr` (+36 more)
  These have ≤1 connection - possible missing edges or undocumented components. (Counts symbols only; 67 node(s) total have ≤1 connection when file, concept and rationale nodes are included.)

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `Native Pre-Hook Architecture` connect `Documentation Policy and Test Harness` to `Native Hook Core and Frame Parser`, `UE4SS Lua Runtime and HUD`, `UE4SS ABI and DLL Entry`?**
  _High betweenness centrality (0.293) - this node is a cross-community bridge._
- **What connects `Data`, `Num`, `Max` to the rest of the system?**
  _41 weakly-connected nodes found - possible documentation gaps or missing edges._
- **Should `Native Hook Core and Frame Parser` be split into smaller, more focused modules?**
  _Cohesion score 0.07422402159244265 - nodes in this community are weakly interconnected._
- **Why does `SizeScoreMod README` connect `Documentation Policy and Test Harness` to `UE4SS Lua Runtime and HUD`?**
  _High betweenness centrality (0.215) - this node is a cross-community bridge._
- **Should `Documentation Policy and Test Harness` be split into smaller, more focused modules?**
  _Cohesion score 0.09359605911330049 - nodes in this community are weakly interconnected._
- **Why does `Offline and Live In-Game Verification Suite` connect `Documentation Policy and Test Harness` to `Native Hook Core and Frame Parser`?**
  _High betweenness centrality (0.159) - this node is a cross-community bridge._
- **Should `Native Multiplier State and IPC` be split into smaller, more focused modules?**
  _Cohesion score 0.12418300653594772 - nodes in this community are weakly interconnected._