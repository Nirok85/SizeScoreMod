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
- **Action required**: rebuild `bin/SizeScoreHook.dll` (`native/build.bat`) — the checked-in DLL predates these changes — then run `python tests/run_tests.py`.

