# SizeScoreMod for MECCHA CHAMELEON

Мод для **MECCHA CHAMELEON** (UE 5.6 / UE4SS v4), который масштабирует получаемые прячущимися (Survivors) очки наблюдения пропорционально их размеру тела:
- размер `0.5` -> коэффициент `0.5x` (`45 -> 22, 23`)
- размер `1.0` -> коэффициент `1.0x` (`45 -> 45`)
- размер `1.4` -> коэффициент `1.4x` (`45 -> 63`)
- размер `1.5` (динамический скейл / кастомный размер) -> коэффициент `1.5x` (`45 -> 67, 68`; `30 -> 45`)
- размер `1.7` -> коэффициент `1.7x` (`45 -> 76, 77`)

Работает **полноценно в мультиплеере** при установке только на хосте (Host) — корректно реплицируются даже ванильным клиентам без мода:
- авторитетная таблица очков `LookState` на хосте;
- всплывающие попапы `WBP_LookPoint` (`+N`), пороги цвета (зелёный `<= 25`, голубой `26..40`, оранжевый `> 40`), звуки (`SC_Point` / `SC_AddCoin`) и частицы;
- лучи/следы охотника (`Hunter:ShowEvent(Client)` -> `NI_LookPointTrail`) с правильными уровнями цвета и циклов;
- таблица рейтинга `SyncRanking` / `WatchRanking` без поломки 30-секундного таймера `UpdateTime`;
- итоги режимов **Basic**, **Double**, **Chicken** (`GetChickenWinnerPlayer`, при этом бонус `+500` через `AddToViewDataForce` не искажается) и **Team Battle** (`GameMode = 4`, `WBP_TeamMode_Results_OneTeam`).

## Как это работает внутри

В UE4SS v4 Lua `RegisterHook` на Blueprint-функциях (`/Game/...`) вызывается пост-фактум, уже после того как сервер записал `LookState` и отправил `NetMulticast`-пакеты попапов/эффектов клиентам.  
Чтобы перехватывать и масштабировать очки **до** расчёта и сетевой репликации, мод использует лёгкий нативный пре-хук [SizeScoreHook.cpp](native/SizeScoreHook.cpp) -> `bin/SizeScoreHook.dll` через `RegisterProcessLocalScriptFunctionPreCallback`, который:
1. Перехватывает `BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server)` на входе (`FFrame::OutParms` / `Locals`) как от удалённых клиентов по сети, так и от локального охотника хоста.
2. Масштабирует `Points[i]` на месте с накопительным переносом дробной части (`rounding = "carry"`), чтобы не терялись и не завышались очки.
3. Никогда не трогает публичные лобби (`IsPrivate == false`) и лобби с тегом запрета модов (`SearchTag_37`).

## Установка

1. Убедитесь, что установлен UE4SS v4 в папке с игрой (`Chameleon\Binaries\Win64\ue4ss\Mods\`).
2. Запустите установщик из папки мода:
   ```powershell
   .\Install-SizeScoreMod.ps1
   ```
   При необходимости укажите путь к игре вручную:
   ```powershell
   .\Install-SizeScoreMod.ps1 -GameDir "D:\SteamLibrary\steamapps\common\MECCHA CHAMELEON"
   ```
   Для удаления мода:
   ```powershell
   .\Install-SizeScoreMod.ps1 -Uninstall
   ```

## Настройка (`Mod/SizeScoreMod/Scripts/config.lua`)

- `enabled = true` — включить/выключить мод.
- `multiplier_mode = "linear_with_overrides"` — динамический расчёт `множитель = размер` с возможностью точечного переопределения в `size_overrides`.
- `rounding = "carry"` — режим округления (`"carry"` | `"round"` | `"floor"` | `"ceil"`).
- `min_points = 0` — минимальный порог очков за тик (если `base > 0`).
- `show_hud_badge = true` — компактный HUD-индикатор активного множителя на стороне хоста.
- `hotkey_toggle = "F7"` — горячая клавиша переключения в игре.
- Консольные команды UE4SS: `sizescore status`, `sizescore toggle`, `sizescore reload`, `sizescore reset`.

## Сборка DLL и тесты

- Сборка нативного пре-хука (MSVC x64): `native\build.bat`
- Автотесты (синтаксис Lua, конфиг, 48 проверок математики/парсинга/политики):
  ```powershell
  python .\tests\run_tests.py
  ```
