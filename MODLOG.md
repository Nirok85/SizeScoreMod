# SizeScoreMod — Mod Log

## Environment & Game Facts (Verified)
- **Game**: MECCHA CHAMELEON (Steam AppID `4704690`, UE 5.6, `PenguinHotel-Win64-Shipping.exe`)
- **Mod Loader**: UE4SS v4.0.0 (`30afe5ff`, `dwmapi.dll`)
- **Backups**: Saved under `%USERPROFILE%\.universal-modder\backups\` (`meccha-saves` and `meccha-ue4ss-mods`)
- **Decomp workspace**: Kept strictly outside mod folder under `%USERPROFILE%\meccha-decomp\`

## Architecture & Security Hardening
- Live probing confirmed UE4SS Lua `RegisterHook` on `/Game/` Blueprint functions runs post-`ProcessLocalScriptFunction`, meaning post-hooks run *after* `LookState` and `NetMulticast` UI/trail RPCs (`ShowPointAddPopup`, `ShowEvent(Client)`) are already sent.
- Verified `RegisterProcessLocalScriptFunctionPreCallback` in `UE4SS.dll` catches **both** remote client RPCs (`ProcessEvent`) **and** host local Blueprint calls (`Hunter:SendToView`) at function entry (`FFrame+0x10` `UFunction*`, `FFrame+0x18` `UObject* Object`, `FFrame+0x80` `FOutParmRec* OutParms`).
- **Native pre-hook safety**: Replaced `IsBadReadPtr`/`IsBadWritePtr` with `VirtualQuery` memory page checks, canonical pointer bounds, `FFrame::Object == Context` validation, `UObject*` alignment checks, `UE4SS.dll` version/export diagnostics, and SEH (`__try / __except`) fail-safe auto-disable on ABI mismatch.
- **Fail-closed lobby policy**: `read_session_info` tracks `no_subsystem` / `read_error` / `no_session` / `active` and `settings_complete` + `player_count`. Missing `IsPrivate`, missing `SessionTag`, read errors, or >1 player without verified session settings all block scaling cleanly.
- **Degraded fallback policy**: `allow_degraded_fallback = false` by default (disables scaling if `SizeScoreHook.dll` cannot load rather than desyncing popups/trails from `LookState`). Opt-in `true` clearly labels HUD & status as `DEGRADED (LookState only)`.
- **Decoys & overrides**: Removed unimplemented `decoy_multiplier` knob (the game merges decoy and hider points on Hunter client into `SendTargetInView[OwnerPlayerState]` before `AddtoViewDatas(Server)`); made class-substring overrides deterministic (longest match + lexicographic tie-breaker).

## Verification Summary
- **Offline + Native C++ Suite** (`tests/run_tests.py`): `SizeMath checks=66 failures=0`, syntax/config validation OK, compiled `test_native_hook.exe` passed 7 real-DLL `FFrame`/`OutParms`/`Locals`/ABI-rejection scenarios.
- **Live In-Game Verification** (`PenguinHotel-Win64-Shipping.exe`, `cLeon_game?listen`): verified `abi_ok=1`, `0.5x/1.5x/1.7x` scaling with exact carry conservation, TeamBattle (`GameMode=4`), `AddToViewDataForce(+500)` immunity, `SyncRankning(Client)` sorting, `Hide`/`Search`/`ChainTag` HUD states, and `WBP_LookPoint_C` popup spawning.

## 2026-12-09 — Full Audit & Fixes
Text report: `AUDIT.txt` (17 findings, all fixed).

- **Native ABI safety**: callback now uses the exact UE4SS signature via `RC::Unreal::UObject` / `RC::Unreal::FFrame` forward declarations (removed `void*&` type-punning UB). Export lookup has a prefix-scan fallback; new `SizeScoreTestInvokeCallback` export covers the real `FFrame&` path in tests (scenario 8). FFrame offsets are named constants + `static_assert`; out-param mode (`FProperty*` vs positional) is instrumented in `stats.txt`.
- **Reliability**: `ensure_runtime_dir()` now runs before every native file I/O; `CmdDisable` lets Lua disarm a registered-but-unusable hook; `build_stamp=__TIMESTAMP__` enables stale-DLL detection in `run_tests.py`.
- **Policy**: `supports_mods` is derived from `SessionTag` (dead branch fixed); LAN/listen without online session is opt-in via `allow_lan_without_session` (default fail-closed); session inspection is throttled/cached (~2 s) instead of every 250 ms.
- **Config**: split into `config_defaults.lua` (shipped, overwritten) + `config.lua` (user overrides, preserved), so new options propagate on update; installer restores user config in a `finally` block.
- **Misc**: explicit `normalize_size_key`, anchored size parser, `SetVisibility` enum constants, VS 2026 paths, Python 3.8+ compatible tests, documented empty `enabled.txt`.
- **Action required**: rebuild `bin/SizeScoreHook.dll` (`native/build.bat`) — the checked-in DLL predates these changes — then run `python tests/run_tests.py`. *(Historical note: superseded by the later rebuild and the `FULL_AUDIT.txt` remediation below; `AUDIT.txt` and `AUDIT_REVIEW.txt` are preserved as historical snapshots.)*

## 2026-12-09 — Full Audit Remediation (`FULL_AUDIT.txt`)
Authoritative current audit report: `FULL_AUDIT.txt` (historical snapshots: `AUDIT.txt`, `AUDIT_REVIEW.txt`).

- **Native ABI, bounds & concurrency (`native/SizeScoreHook.cpp`, `native/build.bat`)**:
  - Bounded `apply_scale_safe` (`MAX_BASE_POINTS = 1000000`) and pre-validated all point elements (`0 .. MAX_BASE_POINTS`) and `PlayerState*` slots to eliminate signed `int32_t` conversion UB on `INT32_MAX` / corrupt data.
  - Replaced unsafe prefix-executed fallback with exact mangled `RegisterProcessLocalScriptFunctionPreCallback` verification, explicit UE4SS version allowlist (`4.0.0.0`), diagnostic-only prefix probe (`incompatible_pre_pls_export`), and SEH-wrapped registration (`call_reg_pls_seh`).
  - Added runtime UE4SS GameThread enforcement (`RC::Unreal::IsInGameThread()`) in `process_frame_core`.
  - Synchronized all `RuntimeConfig` publication and reads under `g_lock` (`SRWLOCK`), eliminating config reload races.
  - Removed blind positional `OutParm` / `Locals` fallback; parameters must resolve by real `FProperty*` identity (`ForEachProperty` / `UStruct::FindProperty`) or verified `FProperty::GetOffset_Internal()` metadata, failing closed otherwise.
  - Added atomic `stats.txt.tmp` -> `MoveFileExW` writes, strict IPC line/type validation, `config_gen` / `mult_gen` / `stats_seq` / `instance_id` counters, FNV-1a `checksum`, nonzero C++ error codes (`L == nullptr`), and latched `restart_required=1` after `CmdDisable` or ABI faults.
  - Updated `build.bat` to emit `Mod/SizeScoreMod/bin/SizeScoreHook.sha256` alongside the embedded `SIZESCORE_SOURCE_SHA256` marker.
- **Lua math, validation & runtime (`Mod/SizeScoreMod/Scripts/size_math.lua`, `main.lua`, `config_defaults.lua`, `config.lua`)**:
  - Anchored `parse_size_from_show_text` (explicit `x`/`X`/`×` marker required) and tightened `parse_size_from_class_name` to reject version strings.
  - Added `SizeMath.validate_and_normalize_config` and safe fallbacks for invalid types, modes, bounds, `min_multiplier > max_multiplier`, and malformed `size_overrides`.
  - Made `write_text_file` atomic (`.tmp` + `.bak` swap), verified IPC generation/checksum acks before advancing `LastConfigSig` / `LastMultSig`, deleted/checked stale `stats.txt` during `init_native_hook()`, reconciled `LastSizeByPS` / `FallbackCarry` every tick against active `PlayerArray`, tightened session cache invalidation (`MainGamePhase` / `GameMode` + ~0.5 s lobby TTL), cached `ClassMetaCache` / `CachedHunterFn`, reduced steady-state `WriteStats` disk I/O, added bounded-backoff retry for `RegisterHook` / `NotifyOnNewObject`, and made old hotkey callbacks inert on `sizescore reload`.
- **Installer (`Install-SizeScoreMod.ps1`)**:
  - Added Steam / registry / `libraryfolders.vdf` game-path auto-detection (`-GameDir` override retained).
  - Enforced pre-install DLL source/manifest SHA-256 freshness verification (auto-rebuilds when stale unless `-NoBuild` fails closed).
  - Switched updates to pre-validated sibling staging + backup move + atomic swap + full-tree rollback on any error.
- **Tests & Docs (`tests/`, `README.md`, `AUDIT.txt`, `AUDIT_REVIEW.txt`)**:
  - Expanded test coverage to 119 `SizeMath` checks, 34 `main.lua` mocked UE4SS integration checks, 13 native C++ scenarios (including UB bounds, extra/reordered `OutParms`, IPC failures, `CmdDisable` latch, concurrency stress), 4 mock `UE4SS.dll` registration modes, real `UE4SS.dll` PE export check, 5 `Install-SizeScoreMod.ps1` install/rollback/uninstall tests, and default strict DLL freshness verification (`SIZESCORE_ALLOW_STALE_DLL=1` for diagnostic override).
  - Verified on 2026-12-09 with:
    - `cmd /c native\build.bat` -> OK
    - `python tests/run_tests.py` -> PASS (`SizeMath checks=119 failures=0`, `MainIntegration checks=34 failures=0`, `Native hook C++ checks PASSED (13 scenarios)`, `UE4SS registration C++ checks PASSED (4 modes)`, `REAL UE4SS.dll PE EXPORTS OK`, `DLL source & manifest SHA-256 OK`, `INSTALLER TESTS PASSED (5 scenarios)`)
    - `git diff --check` -> PASS
  - Artifact hashes:
    - `source_sha256=702189eca90536daa0b6a1e948ebdeeb87e1585eb83a771d01c7fb90b528ef61`
    - `dll_sha256=7f6974774b6b222d867b666b8caba370fde3420c96223de183a53209281c6b4f`

## 2026-12-09 — Live Game Verification & Pre-Hook Thread Filter Fix (`v1.0.1`)
- **Live bug discovered in UE 5.6**: when `enabled=1`, unrelated engine/AnimBP Blueprint calls executing on worker threads hit `RegisterProcessLocalScriptFunctionPreCallback` and tripped `IsInGameThread()` (`non_game_thread_callback`, latching `restart_required=1`) before `process_frame_core` filtered out non-target `UFunction*` nodes.
- **Fix (`native/SizeScoreHook.cpp`, `tests/test_ue4ss_registration.cpp`)**: added `check_target_frame_node_seh()` at the top of `process_frame_core()` to check `q[FFRAME_OFF_NODE] == cfg.hunter_fn` first and return `FRAME_STATUS_SKIP` for unrelated UFunctions, enforcing `IsInGameThread()` strictly on the target `Hunter:AddtoViewDatas(Server)` invocation; added regression check in `tests/test_ue4ss_registration.cpp`.
- **Re-verified offline + live in-game (`PenguinHotel-Win64-Shipping.exe`, `cLeon_game?listen`)**:
  - Offline suite (`python tests/run_tests.py`): `SizeMath checks=119 failures=0`, `MainIntegration checks=34 failures=0`, `Native hook C++ checks PASSED (13 scenarios)`, `UE4SS registration C++ checks PASSED (4 modes)`, `REAL UE4SS.dll PE EXPORTS OK`, `DLL source & manifest SHA-256 OK`, `INSTALLER TESTS PASSED (5 scenarios)`.
  - Live game run (`cLeon_game?listen`, UE 5.6 / UE4SS `4.0.0.0`): `hook_registered=1`, `abi_ok=1`, `abi_errors=0`, `restart_required=0`, `game_thread_guard=1`, `outparam_mode=1`, `0.5x -> 22, 23`, `1.5x -> 67, 68, 45` (`TeamBattle`), `1.7x -> 76, 77`, `AddToViewDataForce(+500) -> 500` (`LookState=878`, `SyncRankning(Client)=[878]`), `GameMode=2 -> IDLE (Mode N/A)`, `1.4x` variation + `sizescore toggle/reload/status` verified live (`1296x759` HUD captures inspected).
- **Updated artifact hashes (`v1.0.1`)**:
  - `source_sha256=c8c5788939c298fa2b8ca405b449453da32f4b5d7eb462821da118ade1bc20b5`
  - `dll_sha256=dcdfa582bea2af58e73d79b96793ef78325f11c54485aa57fdc9577f6e5ce697`
