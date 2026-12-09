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
