# SizeScoreMod for MECCHA CHAMELEON

Мод для **MECCHA CHAMELEON** (UE 5.6 / UE4SS v4.0.0), который масштабирует получаемые прячущимися (Survivors) очки наблюдения пропорционально их размеру тела:
- размер `0.5` -> коэффициент `0.5x` (`45 -> 22, 23`)
- размер `1.0` -> коэффициент `1.0x` (`45 -> 45`)
- размер `1.4` -> коэффициент `1.4x` (`45 -> 63`)
- размер `1.5` (динамический скейл / кастомный размер) -> коэффициент `1.5x` (`45 -> 67, 68`; `30 -> 45`)
- размер `1.7` -> коэффициент `1.7x` (`45 -> 76, 77`)

Работает в **мультиплеере** при установке только на хосте (Host) — корректно реплицируются даже ванильным клиентам без мода:
- авторитетная таблица очков `LookState` на хосте;
- всплывающие попапы `WBP_LookPoint` (`+N`), пороги цвета (зелёный `<= 25`, голубой `26..40`, оранжевый `> 40`), звуки (`SC_Point` / `SC_AddCoin`) и частицы;
- лучи/следы охотника (`Hunter:ShowEvent(Client)` -> `NI_LookPointTrail`) с правильными уровнями цвета и циклов;
- таблица рейтинга `SyncRanking` / `WatchRanking` без ускорения 30-секундного таймера `UpdateTime`;
- итоги режимов **Basic**, **Double**, **Chicken** (`GetChickenWinnerPlayer`, при этом бонус `+500` через `AddToViewDataForce` не искажается) и **Team Battle** (`GameMode = 4`, `WBP_TeamMode_Results_OneTeam`).

> **Примечание о приманках (Decoy):** в протоколе самой игры клиент охотника суммирует очки от прямого наблюдения прячущегося и от его приманки (`BP_cLeonDecoy_Base_C`) в общую карту `SendTargetInView[OwnerPlayerState]` ещё до отправки RPC `AddtoViewDatas(Server)`, поэтому сервер физически не различает источник тика, и приманки естественно наследуют активный множитель размера своего владельца.

## Как это работает внутри и гарантии безопасности

В UE4SS v4 Lua-функция `RegisterHook` на Blueprint-функциях (`/Game/...`) вызывается пост-фактум, уже после того как сервер записал `LookState` и отправил `NetMulticast`-пакеты попапов/эффектов клиентам.  
Чтобы перехватывать и масштабировать очки **до** расчёта и сетевой репликации, мод использует лёгкий нативный пре-хук [SizeScoreHook.cpp](native/SizeScoreHook.cpp) -> `bin/SizeScoreHook.dll` через `RegisterProcessLocalScriptFunctionPreCallback`:
1. Перехватывает `BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server)` на входе (`FFrame::OutParms` / `Locals`).
2. Проверяет ABI/память через `VirtualQuery` (`is_valid_mem`), инвариант `FFrame::Object == Context`, границы массивов, выравнивание указателей `PlayerState*` и SEH-защиту (`__try / __except`). При любом несовпадении версии/структуры `FFrame` хук автоматически отключает масштабирование и сообщает статус (`abi_ok=0`).
3. Масштабирует `Points[i]` на месте с накопительным переносом дробной части (`rounding = "carry"`).
4. **Fail-closed политика лобби**: отключается на клиентах (`HasAuthority() == false`), при ошибках чтения `OnlineSessionSubsystem` или неполных настройках, при `IsPrivate ~= true`, при отсутствии/наличии запрещающего тега `SearchTag_37` (`no mods`), а также при >1 игроке без подтверждённой онлайн-сессии.
5. **Отказ от рассинхрона при недоступности DLL**: по умолчанию (`allow_degraded_fallback = false`) при отказе `SizeScoreHook.dll` мод отключает масштабирование вместо частичной правки `LookState`. При явном включении `allow_degraded_fallback = true` переходит в ограниченный режим `DEGRADED (LookState only)`, где попапы/VFX остаются ванильными.

## Установка

1. Убедитесь, что установлен UE4SS v4 (`Chameleon\Binaries\Win64\ue4ss\Mods\`).
2. Запустите установщик из папки мода:
   ```powershell
   .\Install-SizeScoreMod.ps1
   ```
   При необходимости укажите путь к игре или принудительную пересборку DLL:
   ```powershell
   .\Install-SizeScoreMod.ps1 -GameDir "D:\SteamLibrary\steamapps\common\MECCHA CHAMELEON" -BuildNative
   ```
   Для удаления мода:
   ```powershell
   .\Install-SizeScoreMod.ps1 -Uninstall
   ```

## Настройка (`Mod/SizeScoreMod/Scripts/config.lua`)

- `enabled = true` — включить/выключить мод.
- `multiplier_mode = "linear_with_overrides"` — динамический расчёт `множитель = размер` с детерминированными переопределениями в `size_overrides` (приоритет: самая длинная подходящая подстрока класса -> лексикографический порядок -> точный числовой ключ размера).
- `rounding = "carry"` — режим округления (`"carry"` | `"round"` | `"floor"` | `"ceil"`).
- `min_points = 0` — минимальный порог очков за тик (если `base > 0`).
- `allow_degraded_fallback = false` — разрешить ли ограниченный post-hook `LookState` при отказе `SizeScoreHook.dll`.
- `show_hud_badge = true` — компактный HUD-индикатор на стороне хоста (различает фазы `Hide/Ready`, `Search/Active`, `IDLE (Mode N/A)`, `DEGRADED`, `OFF`).
- `hotkey_toggle = "F7"` — горячая клавиша переключения в игре.
- Консольные команды UE4SS: `sizescore status`, `sizescore toggle`, `sizescore reload`, `sizescore reset`.

## Сборка DLL и автотесты

- Сборка нативного пре-хука (`native/build.bat` ищет MSVC автоматически через `vswhere` и стандартные пути VS 18/2022/2019).
- Установка тестовых зависимостей и запуск всех проверок (Lua-математика/парсинг/политика fail-closed + скомпилированный C++ тест на реальной `SizeScoreHook.dll` с моками `FFrame` / `OutParms` / ABI-отказов):
  ```powershell
  pip install -r .\tests\requirements.txt
  python .\tests\run_tests.py
  ```
