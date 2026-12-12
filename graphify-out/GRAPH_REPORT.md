# Graph Report - SizeScoreMod  (2026-12-12)

## Corpus Check
- 22 files · ~161,383 words
- Verdict: corpus is large enough that graph structure adds value.
- Unclassified: 7 file(s) not represented in the graph (top: (none) 3, .dll 1, .sha256 1)

## Summary
- 1497 nodes · 3029 edges · 100 communities (76 shown, 24 thin omitted)
- Extraction: 92% EXTRACTED · 8% INFERRED · 0% AMBIGUOUS · INFERRED: 250 edges (avg confidence: 0.83)
- Token cost: 51,930 input · 40,903 output

## Graph Freshness
- Built from commit: `fc2013fb`
- Run `git rev-parse HEAD` and compare to check if the graph is stale.
- Run `graphify update .` after code changes (no API cost).

## Community Hubs (Navigation)
- Russian README Main Guide
- Release Packaging Checks
- Transactional Installer And Uninstaller
- Main Integration Test Suite
- Lua Session Audit Findings
- Comprehensive Defect Audit V3
- Native Frame Scoring Core
- Native IPC Contract Tests
- Engineering And Verification Log
- Release Notes V1.1.3
- Native Command Handlers
- Test Runner Harness
- Lua Runtime State Sync
- Thunderstore Publish Script
- Release Publishing Workflow
- Editor Array Property Layout
- Size Math And Multipliers
- Shipping Array Property Layout
- English README Walkthrough
- Bilingual README Native Internals
- Editor Property Layout Mirror
- UE4SS Registration Test
- Project Audit And Review
- Test Suite Baselines
- Frame Flow Layout Mirrors
- Shipping Property Layout Mirror
- Parsed Native Config Struct
- Parsed Multiplier Rows
- Config Parameters And Modes
- V1.1.2 Release Fix Groups
- Frame Snapshot Validation
- Native Sync Verification
- Frame Extraction Status Codes
- DLL Artifact Test Helpers
- Mock UE4SS Layout Fixture
- IPC File Parsing And Hashing
- DLL Entry And Import Guards
- Native Pre-Hook Internals
- Native Build Freshness Gate
- Thunderstore Token And Release Gates
- Changelog Version History
- runtime/status.txt console-free diagnostics
- Multiplier modes (linear / linear_with_overrides / table)
- Installer Transaction Fixes
- Release Contract Documentation
- Audit Fix Task Plan
- Native Test Command Hooks
- UE4SS Gate And PE Checks
- log
- Native IPC Test Fixtures
- Runtime Config Struct
- PowerShell Test Probes
- invoke_reg_pls_seh
- Player Scoring Entry Struct
- AUDIT_v2 (57 findings)
- Version Source And Build Pair
- V1.1.0 Hardening Fixes
- IPC Files And Instance Isolation
- Field Layout Mirror
- Build And Process Helpers
- Mock FName Registry
- push_native_config
- Recent Scoring Event Buffer
- Thunderstore Icon Generator
- Fake PE Test Fixtures
- FrameSnapshot
- FFrame
- Rounding Mode Enum
- Roster Observability Counters
- register_degraded_post_hook
- Native Out Parameter Record
- Native Script Array Struct
- Points Address Probe
- Hook Skip Code Enum
- Test Out Parameter Record
- Test Script Array Struct
- Reproducible Build Hygiene
- Config Reload Transaction
- FNV-1a Checksum Domain
- Hot Path Check Order
- Offline Suite Scenario Counts
- Mock FFrame Fixture
- Empty Enabled Marker
- Installed Mod File Tree
- Native Stats File

## God Nodes (most connected - your core abstractions)
1. `MODLOG.md - engineering and verification log` - 66 edges
2. `README.zh-CN.md` - 44 edges
3. `SizeScoreMod v1.1.3 (2026-12-12) - closes all 37 PROJECT_AUDIT findings` - 39 edges
4. `wmain()` - 35 edges
5. `sync_state()` - 30 edges
6. `log()` - 28 edges
7. `FArrayPropertyLayoutMirrorEditor` - 26 edges
8. `is_valid()` - 25 edges
9. `FArrayPropertyLayoutMirrorShipping` - 24 edges
10. `FPropertyLayoutMirrorEditor` - 23 edges

## Surprising Connections (you probably didn't know these)
- ``runtime\status.txt` — diagnostics without the console` --references--> `sync_state()`  [INFERRED]
  README.en.md → Mod/SizeScoreMod/Scripts/main.lua
- `If the native DLL is unavailable` --references--> `RuntimeConfig`  [INFERRED]
  README.en.md → native/SizeScoreHook.cpp
- `FFrame / OutParms matched strictly by FProperty identity` --references--> `FFrame`  [INFERRED]
  README.en.md → native/SizeScoreHook.cpp
- `Сборка DLL и автотесты` --references--> `FFrame`  [INFERRED]
  README.md → native/SizeScoreHook.cpp
- `Как это работает внутри и гарантии безопасности` --references--> `is_valid_mem()`  [INFERRED]
  README.md → native/SizeScoreHook.cpp

## Import Cycles
- None detected.

## Hyperedges (group relationships)
- **Cluster: test gates that cannot fail (green suite while coverage shrinks)** — audit_v3_crit2_test_exit_zero, audit_v3_high8_hardcoded_scenario_count, audit_v3_high9_lua_test_counts_unverified, audit_v3_high10_l20_source_text_scan, audit_v3_high11_plain_table_dead_branch, audit_v3_med18_rollback_test_false_pass, audit_v3_test_gate_cannot_fail, audit_v3_itog_112_verification [EXTRACTED 1.00]
- **Installer Data-Loss Remediation (Audit 01-03)** — project_audit_01_uninstall_renamecheck_data_loss, project_audit_02_cleanup_deletes_transaction_backups, project_audit_03_install_overwrites_unrecognized_folder, size_score_mod_fix_prompt_01_permission_probe, size_score_mod_fix_prompt_02_backup_retention, size_score_mod_fix_prompt_03_ownership_validation, install_sizescoremod [EXTRACTED 1.00]
- **Inbound award path: AddtoViewDatas(Server) -> FFrame parse -> safety checks -> scale points -> LookState and derived effects** — readme_addtoviewdatas_server, readme_fframe_outparms, readme_memory_safety_checks, readme_native_prehook, readme_lookstate, readme_en_derived_awards [EXTRACTED 1.00]
- **Multi-language test suite (Lua unit/integration, C++ native/registration, PowerShell installer, Python release gates)** — tests_run_tests, tests_release_checks, tests_test_size_math, tests_test_main_integration, tests_test_native_hook, tests_test_ue4ss_registration [EXTRACTED 1.00]
- **Three-Hash Native-Artifact Freshness Gate** — thunderstore_publishing_three_hash_freshness_gate, thunderstore_publishing_dll_artifact, native_sizescorehook, audit_build_bat, thunderstore_publishing_embedded_markers, thunderstore_publishing_normalization_contract [EXTRACTED 1.00]
- **Single-source version chain (SIZESCORE_MOD_VERSION -> thunderstore.toml / M.VERSION / EXPECTED_VERSION / DLL marker)** — native_build, thunderstore, mod_sizescoremod_scripts_size_math, tests_run_tests, thunderstore_publish [EXTRACTED 1.00]
- **Single-Version-Source Mirror Chain** — thunderstore_publishing_single_version_source, thunderstore_publishing_version_mirrors, audit_build_bat, thunderstore_publishing_thunderstore_toml, mod_sizescoremod_scripts_size_math, thunderstore_publishing_changelog_md, tests_run_tests, thunderstore_publishing_dll_artifact [EXTRACTED 1.00]
- **Release-integrity chain documented in both translations (version, manifest hashes, tests)** — readme_en_version_consistency, readme_en_manifest_hashes, readme_en_test_suite, readme_zh_cn_version_consistency, readme_zh_cn_manifest_hashes, readme_zh_cn_test_suite [INFERRED 0.75]
- **Cluster: native artifact provenance and freshness chain** — audit_v3_med1_build_script_sha256_unchecked, audit_v3_med4_ilk_in_thunderstore_package, audit_v3_med5_absolute_pdb_path, audit_v3_med26_publish_no_freshness_check, audit_v3_low15_vswhere_toolchain_detection, audit_v3_manifest_freshness, audit_v3_build_reproducibility, audit_v3_itog_112_verification [INFERRED 0.85]
- **Installer data-safety remediation flow (v1.1.3)** — changelog_probe_temp_directory, changelog_backup_cleanup_scope, changelog_foreign_tree_ownership, changelog_literal_paths_install_lock, changelog_install_sizescoremod_ps1, changelog_finding_01, changelog_finding_02, changelog_finding_03 [INFERRED 0.85]
- **Native authority lifecycle: lease, CmdDisable, CmdReenable, match_epoch** — changelog_native_lease, changelog_abi_snapshot_invalidation, changelog_cmd_reenable_generations, changelog_match_epoch, changelog_size_score_hook_dll [INFERRED 0.85]
- **Release verification pipeline: test suites, exit codes, version consistency and artifact hashes** — changelog_test_expansion, changelog_version_single_source, changelog_run_tests_py, changelog_release_checks_py, changelog_test_exit_codes, changelog_sizemath_suite, changelog_mainintegration_suite, changelog_native_scenarios, changelog_installer_scenarios, modlog_verification_2026_12_12, modlog_version_consistency [INFERRED 0.85]
- **Watch-award scaling pipeline: pre-hook -> LookState -> derived awards** — readme_en_native_prehook, readme_en_fframe_outparms, readme_en_lookstate, readme_en_derived_awards, readme_zh_cn_decoy_inheritance [INFERRED 0.85]
- **Console-free diagnostics channels (HUD, status.txt, stats.txt, trail.txt)** — readme_zh_cn_hud_badge, readme_zh_cn_status_txt, readme_en_stats_txt, modlog_crash_trail [INFERRED 0.85]
- **Cluster: data-class conditions escalate into an irreversible ABI latch** — audit_v3_high1_sync_multipliers_abi_latch, audit_v3_high2_abi_ok_unrecoverable, audit_v3_med7_locals_fallback_unreachable, audit_v3_med8_offsets_from_file_unverified, audit_v3_med12_outparm_scan_limit_latches, audit_v3_data_class_vs_abi_latch, audit_v3_abi_latch_irreversible, audit_v3_non_latching_status_contract [INFERRED 0.95]

## Communities (100 total, 24 thin omitted)

### Community 0 - "Russian README Main Guide"
Cohesion: 0.09
Nodes (52): runtime\trail.txt Crash Trail, Verified Environment & Game Facts, Live In-Game Verification, MECCHA CHAMELEON (UE 5.6, Steam AppID 4704690), Native ProcessLocalScriptFunction Pre-Hook, runtime\status.txt Diagnostics, UE4SS v4.0.0 Mod Loader (30afe5ff, dwmapi.dll), UE4SS ABI validation and self-disarm (+44 more)

### Community 1 - "Release Packaging Checks"
Cohesion: 0.12
Nodes (41): assert_lock_is_free(), assert_pair_matches_sources(), check(), check_build_contract(), check_no_staging_leftovers(), check_package_whitelist_build(), check_publish_negative_cases(), check_publisher_lock_overlap() (+33 more)

### Community 2 - "Transactional Installer And Uninstaller"
Cohesion: 0.07
Nodes (55): Assert-GameDirIdentity(), Assert-GameNotRunning(), Assert-ModsDirWritable(), Assert-SizeScoreTreeOwnership(), Assert-Ue4ssInstalled(), Enter-SizeScoreCrossSessionLock(), Exit-SizeScoreCrossSessionLock(), Get-DllEmbeddedMarkerValue() (+47 more)

### Community 3 - "Main Integration Test Suite"
Cohesion: 0.05
Nodes (30): Mod/SizeScoreMod/bin/SizeScoreHook.dll, Mod/SizeScoreMod/bin/SizeScoreHook.sha256, native/build.bat, Native build staging and atomic commit, Test exit codes 0 / 2 / 3 define release-grade, graphify-out knowledge graph and merge driver, SizeScoreHook.sha256 three-hash manifest, Release artifacts (minimal and full ZIPs) (+22 more)

### Community 4 - "Lua Session Audit Findings"
Cohesion: 0.05
Nodes (46): Finding 10: VIS_HIDDEN/VIS_HIT_TEST_INVISIBLE Constants, Finding 5: Dead supports_mods Field, Finding 07 - offline mode requires confirmed NM_Standalone, Offline mode requires confirmed NM_Standalone with allow_lan_without_session opt-in, enqueue_legacy_refresh(), fail_closed_scheduler(), normalize_net_mode(), sanitize_label() (+38 more)

### Community 5 - "Comprehensive Defect Audit V3"
Cohesion: 0.05
Nodes (33): Appendix A: Items Confirmed Correct, Appendix B: Documentation vs Behavior (12 discrepancies), Appendix C: Audit Methodology and Limits, CRIT-1: -Uninstall Destroys Sole Backup and User Config After Interrupted Update, CRIT-2: Test Run Exits 0 and Prints ALL PASSED With Skipped Gates and Stale-DLL Downgrade, HIGH-10: L20 'Real Session Settings Shape' Check Scans Fixture Source Text and Cannot Fail, HIGH-11: Fixture Models GetSessionSettings as a Plain Table, Leaving the Real UObject Branch Dead, HIGH-1: CmdSyncMultipliers Enables Scaling With param_types_ok=false, Self-Latching ABI (+25 more)

### Community 6 - "Native Frame Scoring Core"
Cohesion: 0.07
Nodes (36): Finding 7: ensure_runtime_dir() Before Native File I/O, Check target UFunction first, then IsInGameThread on Hunter:AddtoViewDatas(Server), UE 5.6 non_game_thread_callback bug and check_target_frame_node_seh fix, apply_scale_safe(), check_game_thread_seh(), check_target_frame_node_seh(), clamp_mult(), CmdTestSetOffsetResolver() (+28 more)

### Community 7 - "Native IPC Contract Tests"
Cohesion: 0.05
Nodes (40): "canonical IPC checksum golden payload (Lua<->native round trip)", "CmdCommitStatus atomically replaces status.txt from status.stage", "CmdDisable is a non-latching revoke; a genuine ABI fault still latches", "CmdReenable clears the data quarantine with enabled=0 and reenable_count++", "concurrent reload + callback stress (thread joined)", "CONTRACT #3 abi_ok reflects CURRENT ability, restored by CmdConfigure", "contract lease expiry stops scoring; a fresh configure re-arms", "duplicate ps= rows accepted with mult_duplicate_row diagnostic" (+32 more)

### Community 8 - "Engineering And Verification Log"
Cohesion: 0.10
Nodes (34): MODLOG.md - engineering and verification log, Artifact hashes after FULL_AUDIT remediation (source 702189ec..., dll 7f6974...), 2026-12-09 AUDIT.txt remediation (ABI safety, reliability, policy, config split), AUDIT.txt - 17 findings, all fixed, SetBodyClass probe over 18 survivor variations with the mod on and off - no crash, Clients read only the local pawn; host roster signature avoids GetClass per tick, RuntimeConfig publication and reads synchronized under g_lock SRWLOCK, config_defaults.lua shipped and overwritten plus config.lua user overrides preserved (+26 more)

### Community 9 - "Release Notes V1.1.3"
Cohesion: 0.08
Nodes (35): AUDIT_v3 HIGH-2 - abi_ok reflects current ability without latching, ABI permission and verified parameter snapshot invalidated together inside an SEH frame, CmdReenable clears the data quarantine and bumps reenable_count, Degraded mode, atomic status.txt commit, crash trail, alias rejection and fail-closed scheduler, Finding 04 - native permission must expire on a deadline, Finding 05 - loss of authority must stop scaling within the deadline, Finding 06 - negative ABI recheck must disarm scaling, Finding 08 - privacy must be boolean or exact-value only (+27 more)

### Community 10 - "Native Command Handlers"
Cohesion: 0.17
Nodes (25): CmdCommitStatus(), CmdDisable(), CmdGetInstanceId(), CmdReenable(), CmdResetStats(), CmdSyncMultipliers(), CmdTestSetInstanceToken(), CmdTestSetModRoot() (+17 more)

### Community 11 - "Test Runner Harness"
Cohesion: 0.06
Nodes (6): LOW 32: The real UE4SS export gate omits version and runtime ABI checks, Fix 32: Check FileVersion and unsupported CRT of the supplied UE4SS DLL, evaluate_version_contract(), fnv1a_32_canonical(), parse_args(), read_changelog_version()

### Community 12 - "Lua Runtime State Sync"
Cohesion: 0.13
Nodes (30): addr_hex(), apply_mult_hysteresis(), check_has_authority(), clear_round_roster_state(), destroy_hud(), ensure_hud(), get_class_meta(), get_local_pc() (+22 more)

### Community 13 - "Thunderstore Publish Script"
Cohesion: 0.12
Nodes (38): Assert-NativeArtifactsFresh(), Assert-PackageSupportFiles(), Assert-PackageZip(), Assert-ReleaseVersionConsistent(), Assert-TemplateConfigLua(), Assert-ThunderstoreAccount(), ConvertTo-TomlQuotedString(), Enter-ReleaseBuildLock() (+30 more)

### Community 14 - "Release Publishing Workflow"
Cohesion: 0.12
Nodes (27): MEDIUM 19: The package can include local overrides and diagnostics, MEDIUM 20: Publisher -Check can approve an unbuildable package and deletes files, LOW 33: Version checks and release instructions disagree, Fix 19: Package only explicitly listed staging files with the distributable config template, Fix 20: Make -Check run a real local build and ZIP validation in a temporary folder, Fix 33: Introduce one version source or mandate cross-checking TOML, Lua, build, DLL and changelog, Step 5: publish.ps1 -CheckAccount Account Check, AI Generated Category Disclosure (+19 more)

### Community 15 - "Editor Array Property Layout"
Cohesion: 0.08
Nodes (26): FArrayPropertyLayoutMirrorEditor, array_dim, array_flags, blueprint_replication_condition, class_private, destructor_link_next, element_size, flags_private (+18 more)

### Community 16 - "Size Math And Multipliers"
Cohesion: 0.14
Nodes (22): Finding 12: classify_popup_tier Threshold Constants, Finding 9: Explicit normalize_size_key Condition, Finding 13: Anchored Size Parser Pattern, clamp(), is_finite_number(), M.compute_scale_from_geometry(), M.format_invariant(), M.normalize_size_key() (+14 more)

### Community 17 - "Shipping Array Property Layout"
Cohesion: 0.08
Nodes (24): FArrayPropertyLayoutMirrorShipping, array_dim, array_flags, blueprint_replication_condition, class_private, destructor_link_next, element_size, flags_private (+16 more)

### Community 18 - "English README Walkthrough"
Cohesion: 0.08
Nodes (26): All parameters, Building from source and tests, Checking that the mod loaded, Configuration, Decoys (Decoy), HUD indicator, hotkey and console, If something doesn't work, Installation (+18 more)

### Community 19 - "Bilingual README Native Internals"
Cohesion: 0.15
Nodes (23): MED-7/8: OutParms offsets only from FProperty::Offset_Internal, M.classify_popup_tier(), ABI validation with self-disarm (abi_ok / restart_required / restart_kind), Derived awards: +N popups, colors, sounds, trails, ranking, FFrame / OutParms matched strictly by FProperty identity, Basic / Double / Chicken / Team Battle results stay consistent, MECCHA CHAMELEON on UE 5.6 (Steam AppID 4704690, Windows x64), Limitations and compatibility (+15 more)

### Community 20 - "Editor Property Layout Mirror"
Cohesion: 0.09
Nodes (23): FPropertyLayoutMirrorEditor, array_dim, blueprint_replication_condition, class_private, destructor_link_next, element_size, flags_private, index_in_owner (+15 more)

### Community 21 - "UE4SS Registration Test"
Cohesion: 0.15
Nodes (12): FnLuaCmd, fnv1a_text_lines(), MockFFrame, slots, read_file_str(), require_cmd_ok(), require_stats_has(), require_stats_value() (+4 more)

### Community 22 - "Project Audit And Review"
Cohesion: 0.15
Nodes (18): Finding 15: CmdDisable Export (disabled_by_lua), Mod/SizeScoreMod/Scripts/config.lua (user overrides), Finding 4: build_stamp=__TIMESTAMP__ and SHA-256 Freshness, Finding 17: Compiled DLL Kept in Source Tree with Freshness Check, Finding 1b: Export Name Prefix-Scan Fallback (find_export_by_prefix), Finding 3: Hardcoded FFrame Offsets and Positional OutParm Fallback, Finding 2: Missing Test of the Real FFrame& Path, Finding 8: Heavy Game-Thread Work Every 250 ms (+10 more)

### Community 23 - "Test Suite Baselines"
Cohesion: 0.15
Nodes (21): publish.ps1 -Check runs a real tcli build and ZIP validation, AUDIT_v3 HIGH-8/HIGH-9 - test counts asserted exactly, Finding 19 - package built from an explicit release whitelist, Finding 20 - -Check must exercise a real build, AUDIT_v3 HIGH-3 - foreign_instance_config is non-terminal, Installer PowerShell scenarios (31 in v1.1.3, 18 in v1.1.2, 14 in v1.1.0), MainIntegration Lua suite (349 checks in v1.1.3, 223 in v1.1.2, 138 in v1.1.0), Native hook C++ scenarios (39 in v1.1.3, 29 in v1.1.2, 16 in v1.1.0) (+13 more)

### Community 24 - "Frame Flow Layout Mirrors"
Cohesion: 0.10
Nodes (21): FFlowStackLayoutMirror, data, inline_elements, max, num, FFrameLayoutMirror, code, flow_stack (+13 more)

### Community 25 - "Shipping Property Layout Mirror"
Cohesion: 0.10
Nodes (21): FPropertyLayoutMirrorShipping, array_dim, blueprint_replication_condition, class_private, destructor_link_next, element_size, flags_private, name_private (+13 more)

### Community 26 - "Parsed Native Config Struct"
Cohesion: 0.10
Nodes (21): ParsedConfig, config_gen, enabled, file_checksum, hu_fn, instance_id, min_points, ps_offset (+13 more)

### Community 27 - "Parsed Multiplier Rows"
Cohesion: 0.10
Nodes (20): ParsedMultipliers, enabled, file_checksum, instance_id, mult_gen, roster_rows, round_token, row_count (+12 more)

### Community 28 - "Config Parameters And Modes"
Cohesion: 0.18
Nodes (11): allow_lan_without_session Config Key, config.lua parameter set (multiplier_mode, rounding, hotkey, ...), F7 hotkey on/off toggle, Multiplier = body size, Repository layout (mod tree, native, tests, thunderstore, docs), size_overrides: per-size and class-name-substring multipliers, SizeScoreMod: watch points scale with the hider's body size, config.lua parameter set (+3 more)

### Community 29 - "V1.1.2 Release Fix Groups"
Cohesion: 0.11
Nodes (16): CRIT-2: test runner exit-code contract (0 / 2 / 3), v1.1.2 fix group: documentation, v1.1.2 fix group: installer, v1.1.2 fix group: Lua & latches, v1.1.2 fix group: native hook & ABI, v1.1.2 fix group: security & data safety, v1.1.2 fix group: tests, HIGH-3: foreign_instance_config is non-terminal (+8 more)

### Community 30 - "Frame Snapshot Validation"
Cohesion: 0.26
Nodes (12): CmdConfigure(), extract_and_validate_frame_seh(), get_offset_internal_export(), invalidate_abi_recheck_locked(), is_canonical_ptr(), is_valid_mem(), probe_param_property_seh(), ps_addr_readable_locked() (+4 more)

### Community 31 - "Native Sync Verification"
Cohesion: 0.25
Nodes (19): absorb_native_stats(), apply_latched_native_state(), clear_soft_disarm_on_recovery(), current_mode_label(), file_mtime_seconds(), handle_foreign_instance_status(), handle_native_unavailable(), init_native_hook() (+11 more)

### Community 32 - "Frame Extraction Status Codes"
Cohesion: 0.11
Nodes (19): FrameExtractStatus, FRAME_STATUS_ERR_ARRAY_BOUNDS, FRAME_STATUS_ERR_ARRAY_DATA, FRAME_STATUS_ERR_ARRAY_TOO_LARGE, FRAME_STATUS_ERR_BAD_POINTS, FRAME_STATUS_ERR_BAD_PS_PTR, FRAME_STATUS_ERR_DUPLICATE_OUTPARM, FRAME_STATUS_ERR_FRAME_MEM (+11 more)

### Community 33 - "DLL Artifact Test Helpers"
Cohesion: 0.13
Nodes (11): build_golden_config_payload(), cleanup_game_state(), evaluate_dll_artifact(), find_real_ue4ss(), get_golden_payload_path(), normalized_text_sha256(), read_dll_embedded_marker(), read_dll_version_marker() (+3 more)

### Community 34 - "Mock UE4SS Layout Fixture"
Cohesion: 0.14
Nodes (9): FakeLayoutBootstrap, FFrame, slots, init_fake_property_layout(), MockGetPsPropPtr(), MockGetPtsPropPtr(), TCallbackIterationData, dummy (+1 more)

### Community 35 - "IPC File Parsing And Hashing"
Cohesion: 0.14
Nodes (18): c_locale(), emit_stats_line(), fnv1a_32_bytes(), fnv1a_32_line(), has_control_bytes(), IpcLineCursor, data, len (+10 more)

### Community 36 - "DLL Entry And Import Guards"
Cohesion: 0.12
Nodes (13): ascii_name_equals_ci(), CmdEnsureHook(), DllMain(), has_export_with_prefix(), has_export_with_prefix_impl(), image_imports_debug_crt(), image_imports_debug_crt_impl(), image_rva_to_section() (+5 more)

### Community 37 - "Native Pre-Hook Internals"
Cohesion: 0.14
Nodes (13): How it works internally, If the native DLL is unavailable, Lobby policy (fail-closed), Problem: a regular Lua hook fires too late, Rounding: why `+22, +23` and not `+23, +23`, Solution: native pre-hook, FCallbackOptions, a (+5 more)

### Community 38 - "Native Build Freshness Gate"
Cohesion: 0.18
Nodes (15): native/build.bat, Review 1 (Blocking): VS '18' Path Removal Breaks Build and Tests, Finding 11: VS Path List and Python 3.8+ Compatibility, MEDIUM 21: DLL freshness checks miss the embedded build-script hash, MEDIUM 23: Native build can leave a mixed release pair after interruption, MEDIUM 29: Verify-and-install can race with a second build or installer session, Fix 21: Compare DLL, normalized C++ and normalized build.bat hashes plus both embedded markers, Fix 23: Build, hash and validate the pair in unique staging, then commit atomically (+7 more)

### Community 39 - "Thunderstore Token And Release Gates"
Cohesion: 0.15
Nodes (15): HIGH-7: Thunderstore Token Passed in Command-Line argv, SHA-256 Artifact Manifest (source/build_script/dll), AUDIT_v3 (66 findings), Install-SizeScoreMod.ps1 Installer, restart_required / restart_kind Latch, v1.0.1 Pre-Hook Thread Filter Fix, AUDIT_v2 Remediation (v1.1.0), AUDIT_v3 Remediation (v1.1.2) (+7 more)

### Community 40 - "Changelog Version History"
Cohesion: 0.13
Nodes (15): CHANGELOG.md - project changelog, AUDIT_v3 report (66 findings), READMEs (ru/en/zh) and PUBLISHING.md synchronised with new behaviour, Finding 22 - UE4SS verification without false verified status, FULL_AUDIT.txt - historical audit snapshot, Keep a Changelog format, README.md / README.en.md / README.zh-CN.md, Semantic Versioning (SemVer) (+7 more)

### Community 41 - "runtime/status.txt console-free diagnostics"
Cohesion: 0.20
Nodes (14): HIGH-1: stats.txt observability keys and non-latching diagnostics, M.evaluate_session_policy(), M.fnv1a_32_lines(), LOW 30: Status replacement has a missing-file window and backs off after a failed write, HUD status badge states and exact formats, Per-process runtime/i_<token> instance isolation, Atomic IPC files with identical FNV-1a-32 checksum in Lua and C++, Fail-closed lobby policy (private lobby, no-mods tag, offline rules) (+6 more)

### Community 42 - "Multiplier modes (linear / linear_with_overrides / table)"
Cohesion: 0.31
Nodes (10): Transactional config validation and reload, Decoys inherit the owner's size multiplier, Carry rounding (per-player fractional remainder), Multi-source size detection (class name -> UI text -> capsule/mesh geometry), Multiplier = body size, size_overrides (exact-size and class-substring overrides), Multiplier modes (linear / linear_with_overrides / table), Настройка (+2 more)

### Community 43 - "Installer Transaction Fixes"
Cohesion: 0.17
Nodes (13): Auto-remove only the confirmed current-transaction backup, AUDIT_v3 CRIT-1 - restore newest transaction backup instead of deleting, Finding 01 - write-rights probe must not rename the live install, Finding 02 - cleanup must not destroy unrelated backups, Finding 03 - foreign SizeScoreMod tree must not be overwritten, Finding 14 - literal paths in transaction moves, Finding 29 - install lock and running-game guard scoped to GameDir, Ownership check before probing, moving or deleting an existing tree (+5 more)

### Community 44 - "Release Contract Documentation"
Cohesion: 0.38
Nodes (11): MED-26: publish gate rejects version drift and stale DLL, native/build.bat, native/build.bat MSVC build: staging, atomic commit, cross-session lock, SizeScoreHook.sha256 three-hash manifest and DLL-embedded fingerprints, Multi-language test suite with exact check-count gates, Single version source (SIZESCORE_MOD_VERSION) and consistency gate, native/build.bat MSVC build pipeline, SizeScoreHook.sha256 hash manifest (+3 more)

### Community 45 - "Audit Fix Task Plan"
Cohesion: 0.18
Nodes (9): Audit Scope and Verification Method, Finding Totals: 3 CRITICAL / 10 HIGH / 16 MEDIUM / 8 LOW, Completion 4: Update README Instructions and Translations, Completion 5: Final Status Report for Findings 01-37, Completion 2: Rebuild Native DLL and Verify Interface and Hashes, Completion 1: Regression Checks in Existing Test Suites, Ordered Fix Batches (01-03, then 04-13, 14-29, 30-37), Task: Fix All 37 Findings of the SizeScoreMod Audit (+1 more)

### Community 46 - "Native Test Command Hooks"
Cohesion: 0.20
Nodes (12): CmdTestArmConfigureGate(), CmdTestConfigureGateReached(), CmdTestExpireLease(), CmdTestResetLatch(), CmdTestSetGameThreadGuard(), init_fake_array_property(), require_int(), require_stats_str() (+4 more)

### Community 47 - "UE4SS Gate And PE Checks"
Cohesion: 0.15
Nodes (8): evaluate_ue4ss_gate(), no_game_leftovers(), no_transaction_leftovers(), patch_dll_ascii_marker(), read_pe64_exports(), read_pe64_import_dlls(), read_pe_file_version(), require()

### Community 48 - "log"
Cohesion: 0.16
Nodes (20): apply_runtime_paths(), build_config(), copy_defaults(), load_config(), log(), maybe_retry_native_init(), merge_config(), native_init_retry_delay_ticks() (+12 more)

### Community 49 - "Native IPC Test Fixtures"
Cohesion: 0.33
Nodes (10): CmdTestGetInstanceToken(), compose_instance_body(), fnv1a_32_lines_canonical(), prepend_instance_line_only(), read_file_str(), require_true(), write_checked_ipc(), write_file_utf8() (+2 more)

### Community 50 - "Runtime Config Struct"
Cohesion: 0.18
Nodes (11): RuntimeConfig, config_gen, enabled, hunter_fn, min_points, param_types_ok, ps_offset, ps_prop (+3 more)

### Community 51 - "PowerShell Test Probes"
Cohesion: 0.31
Nodes (7): installer_call(), _installer_process_diagnostics(), _mutex_free_probe(), ps_call(), ps_exit(), require_exit(), require_output()

### Community 52 - "invoke_reg_pls_seh"
Cohesion: 0.70
Nodes (4): call_reg_pls(), FnRegPLS, invoke_reg_pls_inner(), invoke_reg_pls_seh()

### Community 53 - "Player Scoring Entry Struct"
Cohesion: 0.22
Nodes (9): PlayerEntry, base_total, carry, hits, label, mult, ps_addr, scaled_total (+1 more)

### Community 54 - "AUDIT_v2 (57 findings)"
Cohesion: 0.33
Nodes (3): AUDIT_v2 (57 findings), AUDIT_v2 CRITICAL: session_inspect_failed from the ForEach-less val.Settings table, UE4SS Community Overlay Version Gate

### Community 55 - "Version Source And Build Pair"
Cohesion: 0.25
Nodes (8): Atomic DLL plus manifest pair in unique staging with previous verified pair and build lock, native/build.bat - native build and manifest hash generator, Finding 21 - single version source across artifacts, Finding 23 - atomic DLL and manifest pair with build lock, Finding 33 - version enforced in manifest, tests and DLL marker, thunderstore.toml - Thunderstore package manifest, Single version source SIZESCORE_MOD_VERSION checked across all artifacts, Version 1.1.2 consistent across size_math.lua, thunderstore.toml, build.bat and CHANGELOG

### Community 56 - "V1.1.0 Hardening Fixes"
Cohesion: 0.25
Nodes (9): AUDIT_v2.txt - 57 findings, BodyCapsule-based size with 5 percent multiplier hysteresis, Tolerant session-settings read for the ForEach-less val.Settings table, CmdDisable after three consecutive IPC write failures (native_config_write_failed), Native DLL hardening: fail-closed exports, TArray widths, size clamp, C-locale, SEH, static_asserts, SizeScoreMod v1.1.0 (2026-12-09) - closes all 57 AUDIT_v2 findings, v1.1.0 artifact hashes (source aef9b004..., build_script 4dd9855b..., dll ac78dc2d...), Bounded apply_scale_safe and exact mangled export verification with SEH registration (+1 more)

### Community 57 - "IPC Files And Instance Isolation"
Cohesion: 0.14
Nodes (14): Canonical FNV-1a-32 IPC checksum rule (CR strip, comment and empty-line skip), Client instance isolation: local pawn only and no shared runtime config writes, Finding 11 - new-round empty roster must be cleared safely, Finding 12 - each process needs its own runtime, Finding 18 - locale-invariant decimals in IPC, Finding 26 - size map rebuilt per GameState, Locale-independent decimal formatting and per-GameState size map, Per-process runtime token (PID + creation time) under runtime/i_<token>/ (+6 more)

### Community 58 - "Field Layout Mirror"
Cohesion: 0.25
Nodes (8): FFieldLayoutMirror, class_private, flags_private, name_private, next, owner, pad, vtable

### Community 59 - "Build And Process Helpers"
Cohesion: 0.32
Nodes (6): build_gate_mock(), build_with_msvc(), _decode_partial(), _decode_stream(), find_vcvars64(), run_proc()

### Community 60 - "Mock FName Registry"
Cohesion: 0.29
Nodes (5): EFindName, FNAME_Add, FNAME_Find, FName, data

### Community 61 - "push_native_config"
Cohesion: 0.26
Nodes (12): append_instance_id_line(), disarm_native(), dlog(), enforce_multipliers_freshness(), note_ack(), note_native_write_result(), note_sync_failure(), note_sync_success() (+4 more)

### Community 62 - "Recent Scoring Event Buffer"
Cohesion: 0.33
Nodes (6): RecentEvent, base_pts, carry_after, mult, ps_addr, scaled_pts

### Community 64 - "Fake PE Test Fixtures"
Cohesion: 0.33
Nodes (3): make_fake_game(), make_fake_ue4ss_dll(), make_minimal_pe_bytes()

### Community 65 - "FrameSnapshot"
Cohesion: 0.33
Nodes (6): FrameSnapshot, count, object, outparam_mode, ps_data, pts_data

### Community 66 - "FFrame"
Cohesion: 0.67
Nodes (4): FFrame, SizeScoreMod for MECCHA CHAMELEON, Как это работает внутри и гарантии безопасности, Сборка DLL и автотесты

### Community 67 - "Rounding Mode Enum"
Cohesion: 0.40
Nodes (5): RoundMode, ROUND_CARRY, ROUND_CEIL, ROUND_FLOOR, ROUND_NEAREST

### Community 68 - "Roster Observability Counters"
Cohesion: 0.50
Nodes (3): MED-13: CmdSyncMultipliers Replaces the Whole Roster; Empty or Partial Roster Resets Every Player's Carry, MED-14: Player In Frame Without Roster Entry Skipped With No Counter ('Mod On but Scores Normal'), MED-6: Mod Update Silently Deletes runtime/ Diagnostics (stats.txt, config.cfg, multipliers.cfg, trail)

### Community 69 - "register_degraded_post_hook"
Cohesion: 0.31
Nodes (9): can_attempt_hook(), get_game_state(), install_lifecycle_hooks(), is_register_hook_ok(), read_phase_and_mode(), record_hook_attempt(), register_degraded_post_hook(), trail_io_ready() (+1 more)

### Community 70 - "Native Out Parameter Record"
Cohesion: 0.50
Nodes (4): FOutParmRec, Next, PropAddr, Property

### Community 71 - "Native Script Array Struct"
Cohesion: 0.50
Nodes (4): FScriptArray, Data, Max, Num

### Community 72 - "Points Address Probe"
Cohesion: 0.50
Nodes (4): PsAddrProbe, addr, frame_seq, readable

### Community 73 - "Hook Skip Code Enum"
Cohesion: 0.50
Nodes (4): SkipCode, SKIP_CODE_FRAME_UNREADABLE, SKIP_CODE_NONE, SKIP_CODE_NOT_TARGET_NODE

### Community 74 - "Test Out Parameter Record"
Cohesion: 0.50
Nodes (4): FOutParmRec, Next, PropAddr, Property

### Community 75 - "Test Script Array Struct"
Cohesion: 0.50
Nodes (4): FScriptArray, Data, Max, Num

### Community 77 - "Config Reload Transaction"
Cohesion: 0.67
Nodes (3): Mod/SizeScoreMod/Scripts/config.lua - user config with shipped template, Finding 09 - config reload must be transactional, Transactional config reload that keeps the last valid settings

## Ambiguous Edges - Review These
- `main.lua` → `config_defaults.lua shipped and overwritten plus config.lua user overrides preserved`  [AMBIGUOUS]
  MODLOG.md · relation: conceptually_related_to
- `main.lua` → `runtime/trail.txt crash trail of the last tick`  [AMBIGUOUS]
  README.en.md · relation: references
- `main.lua` → `runtime/status.txt console-free diagnostics`  [AMBIGUOUS]
  README.zh-CN.md · relation: references
- `UE4SS v4.0.0 mod loader` → `Thunderstore-MecchaChameleon_UE4SS community dependency`  [AMBIGUOUS]
  thunderstore/README.md · relation: conceptually_related_to
- `SizeScoreMod v1.1.3 Release` → `PROJECT_AUDIT.txt`  [AMBIGUOUS]
  PROJECT_AUDIT.txt · relation: conceptually_related_to
- `Mod/SizeScoreMod/Scripts/config.lua - user config with shipped template` → `config_defaults.lua shipped and overwritten plus config.lua user overrides preserved`  [AMBIGUOUS]
  MODLOG.md · relation: conceptually_related_to

## Knowledge Gaps
- **331 isolated node(s):** `Verified Environment & Game Facts`, `Live In-Game Verification`, `MED-7/8: OutParms offsets only from FProperty::Offset_Internal`, `UE4SS Mod Enabled Marker (enabled.txt)`, `HIGH-3: foreign_instance_config is non-terminal` (+326 more)
  These have ≤1 connection - possible missing edges or undocumented components. (Counts symbols only; 519 node(s) total have ≤1 connection when file, concept and rationale nodes are included.)
- **24 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `MODLOG.md - engineering and verification log` connect `Engineering And Verification Log` to `Russian README Main Guide`, `Transactional Installer And Uninstaller`, `Lua Session Audit Findings`, `Native Frame Scoring Core`, `Thunderstore Token And Release Gates`, `Changelog Version History`, `Release Notes V1.1.3`, `Installer Transaction Fixes`, `Test Runner Harness`, `Size Math And Multipliers`, `Version Source And Build Pair`, `AUDIT_v2 (57 findings)`, `Test Suite Baselines`, `V1.1.0 Hardening Fixes`, `IPC Files And Instance Isolation`, `UE4SS Registration Test`?**
  _High betweenness centrality (0.198) - this node is a cross-community bridge._
- **Are the 20 inferred relationships involving `wmain()` (e.g. with `CmdCommitStatus()` and `CmdConfigure()`) actually correct?**
  _`wmain()` has 20 INFERRED edges - model-reasoned connections that need verification._
- **What connects `Verified Environment & Game Facts`, `Live In-Game Verification`, `MED-7/8: OutParms offsets only from FProperty::Offset_Internal` to the rest of the system?**
  _331 weakly-connected nodes found - possible documentation gaps or missing edges._
- **Should `Russian README Main Guide` be split into smaller, more focused modules?**
  _Cohesion score 0.08708357685563997 - nodes in this community are weakly interconnected._
- **Why does `Структура репозитория` connect `Main Integration Test Suite` to `Russian README Main Guide`, `Release Packaging Checks`, `Transactional Installer And Uninstaller`, `Mock UE4SS Layout Fixture`, `Lua Session Audit Findings`, `Native Frame Scoring Core`, `Native IPC Contract Tests`, `Test Runner Harness`, `Thunderstore Publish Script`, `Size Math And Multipliers`, `UE4SS Registration Test`, `Config Parameters And Modes`?**
  _High betweenness centrality (0.166) - this node is a cross-community bridge._

### Low-confidence Hints
_AMBIGUOUS edges — the extractor was unsure. Verify before acting on these._

- **What is the exact relationship between `main.lua` and `config_defaults.lua shipped and overwritten plus config.lua user overrides preserved`?**
  _Edge tagged AMBIGUOUS (relation: conceptually_related_to) - confidence is low._
- **What is the exact relationship between `main.lua` and `runtime/trail.txt crash trail of the last tick`?**
  _Edge tagged AMBIGUOUS (relation: references) - confidence is low._