# SizeScoreMod — Mod Log

## Environment & Game Facts (Verified)
- **Game**: MECCHA CHAMELEON (Steam AppID `4704690`, UE 5.6, `PenguinHotel-Win64-Shipping.exe`)
- **Mod Loader**: UE4SS v4.0.0 (`30afe5ff`, `dwmapi.dll`)
- **Backups**: Saved under `%USERPROFILE%\.universal-modder\backups\` (`meccha-saves` and `meccha-ue4ss-mods`)
- **Decomp workspace**: Kept strictly outside mod folder under `%USERPROFILE%\meccha-decomp\`

## Architecture Decisions (Verified Live)
- Live probing confirmed UE4SS Lua `RegisterHook` on `/Game/` Blueprint functions runs post-`ProcessLocalScriptFunction`, meaning post-hooks run *after* `LookState` and `NetMulticast` UI/trail RPCs (`ShowPointAddPopup`, `ShowEvent(Client)`) are already sent.
- Verified `RegisterProcessLocalScriptFunctionPreCallback` in `UE4SS.dll` catches **both** remote client RPCs (`ProcessEvent`) **and** host local Blueprint calls (`Hunter:SendToView`) at function entry (`FFrame+0x10` `UFunction*`, `FFrame+0x80` `FOutParmRec* OutParms`).
- Therefore `SizeScoreMod` uses a small ABI-safe native hook DLL (`bin/SizeScoreHook.dll`, 18.9 KB) driven by Lua (`Scripts/main.lua`) to scale `Points[i]` in-place **before** `AddtoViewDatas(Server)` executes, giving vanilla and modded clients identical authoritative scores, popups (`WBP_LookPoint`), tier colors/SFX (`SC_AddCoin`/`SC_Point`), Niagara trails (`NI_LookPointTrail`), leaderboard (`SyncRanking`), Chicken winner, and Team Battle results.
- Falls back safely to Lua `LookState` post-adjustment if `SizeScoreHook.dll` cannot load.
- Respects session safety rules: disabled in public lobbies (`IsPrivate == false`) and any lobby carrying `"SearchTag_37"` (`no mods`).

## Live Verification Summary
- Caught and fixed dynamic geometry override edge case (`Base_Child_1point7` mesh/capsule `1.75` vs CDO `1.70`) by normalizing pawn capsule height against the exact class CDO (`pawn_hh / cdo_hh * actor_scale_z`), yielding exact `1.7000` (`45 -> 76, 77`).
- Verified live on `PenguinHotel-Win64-Shipping.exe` (`cLeon_game?listen`) across `0.5x`, dynamic `1.5x` (`SetActorScale3D`), and `1.7x` hiders in Basic (`GameMode=0`) and TeamBattle (`GameMode=4`):
  - Popups & trails: `0.5x` -> `22, 23` (`ColorType=0`), `1.5x` -> `67, 68` (`ColorType=2`) + `30 -> 45` (`ColorType=2`), `1.7x` -> `76, 77` (`ColorType=2`).
  - Chicken kill bonus `AddToViewDataForce(+500)` stayed unscaled (`500`, total `545`).
  - `SyncRanking(Server)(true)` -> `SyncRankning(Client)` replicated sorted scaled totals (`545, 180, 153`).
  - HUD badge created cleanly (`Size x1.5  |  Score x1.5`) and `WBP_LookPoint_C` popped cleanly (`lookpoint_widgets=3`).
- Offline tests (`tests/run_tests.py`): `48/48` checks passed (`failures=0`), all Lua scripts syntax-checked, `SizeScoreHook.dll` built cleanly (`/O2 /W4`).
