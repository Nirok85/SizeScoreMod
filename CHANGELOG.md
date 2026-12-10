# Changelog

Все заметные изменения проекта. Формат основан на [Keep a Changelog](https://keepachangelog.com/ru/1.1.0/),
версии — по [SemVer](https://semver.org/lang/ru/).

## [Unreleased]

### Документация

- **README переведён на английский и упрощённый китайский.**
  Новые файлы [README.en.md](README.en.md) и [README.zh-CN.md](README.zh-CN.md)
  повторяют структуру русской версии один в один (разделы, таблицы, команды,
  фрагменты кода и ссылки); в начале каждого README — переключатель языков.
  Русский [README.md](README.md) остаётся первичным и авторитетным источником:
  при расхождении переводов ориентируйтесь на него.

### Упаковка

- **Минимальный установочный пакет.**
  [Релиз v1.1.1-minimal](https://github.com/Nirok85/SizeScoreMod/releases/tag/v1.1.1-minimal)
  содержит только то, что нужно для установки: файлы мода (`Mod\SizeScoreMod`,
  7 файлов), установщик `Install-SizeScoreMod.ps1`, лицензию и инструкцию на трёх
  языках (`INSTALL.md`). Отчёты аудита, тесты, исходники и CHANGELOG в пакет не входят.
  Установка из пакета проверена в песочнице на копии игры с UE4SS v4.0.0: установка,
  повторная установка с сохранением пользовательского `config.lua`, удаление с бэкапом
  `config.lua` — все шаги прошли.

### Публикация

- **Опубликован на Thunderstore.** Пакет
  [`goodteam/SizeScoreMod`](https://thunderstore.io/c/meccha-chameleon/p/goodteam/SizeScoreMod/)
  версии 1.1.1 в сообществе MECCHA CHAMELEON: зависимость
  `Thunderstore-MecchaChameleon_UE4SS-1.0.0`, категория Mods. Исходники пакета —
  [`thunderstore.toml`](thunderstore.toml) и каталог [`thunderstore/`](thunderstore/)
  (README для Thunderstore, иконка 256×256, [`PUBLISHING.md`](thunderstore/PUBLISHING.md));
  сборка и загрузка — официальным `tcli`. Пакет проходит модерацию community.
- **Важно про UE4SS.** Community-overlay ставит экспериментальную сборку UE4SS без
  `FileVersion 4.0.0.0`, а нативный пре-хук принимает только официальный RE-UE4SS v4.0.0.
  Поэтому при установке через мод-менеджер мод покажет `SizeScore: OFF (native_disarmed)`
  (fail-closed); это описано в README пакета и в основном README, а для работы нужен
  официальный UE4SS v4.0.0.

## [1.1.1] — 2026-12-10

Исправления по следам отчёта о вылете при выборе размера тела (x1.4) в конфигурации
«две копии игры на одной машине» + диагностика для следующего воспроизведения.

### Исправлено

- **Две копии игры больше не мешают друг другу.** Клиентский (не-хостовый) экземпляр
  больше не пишет общие runtime\config.cfg / runtime\multipliers.cfg. Раньше вторая
  копия игры перезаписывала конфиг хоста своим instance_id, из-за чего нативная часть
  хоста отвергала файл (foreign_config_instance) и мод на хосте выключался.
- **Клиент больше не читает чужие пешки.** На клиенте мод теперь работает только со своей
  PlayerState/пешкой (для HUD), а не сканирует всех Survivor-персонажей. Удалённые пешки
  реплицируются/пересоздаются асинхронно (в т.ч. при выборе тела), и обращение к
  полуреплицированному объекту из Lua — ровно тот класс обращений, на котором падает UE4SS.
- **Меньше обращений к пешкам на хосте.** Сигнатура ростера больше не вызывает
  pawn:GetClass() каждый тик — достаточно адресов PlayerState/пешки; класс читается
  только внутри полного скана.

### Добавлено

- **Crash trail для диагностики вылетов.** runtime\trail.txt каждые несколько тиков
  фиксирует instance_id, tick, stage (sync_start / survivors / native_push / hud /
  sync_end), phase, players, policy, native, restart_kind. При следующем запуске
  прошлый файл сохраняется как runtime\trail.prev.txt — по нему видно, на каком этапе
  умер предыдущий процесс (UE4SS.log при старте обнуляется, поэтому это единственный след).

### Проверено

- Автоматическое воспроизведение выбора тела через PlayerState:SetBodyClass() (18 классов,
  включая x1.4) на одном экземпляре — **без вылета и с включённым, и с выключенным модом**;
  вылет воспроизводится только в исходной конфигурации (2 копии игры + реальный раунд),
  поэтому добавлена диагностика выше.
- Тесты: SizeMath 153, MainIntegration 138, Native 16, UE4SS 5, Installer 14 — зелёные.

## [1.1.0] — 2026-12-09
Релиз по итогам полного аудита v2 (статический разбор + живой тест в игре), 57 находок —
все исправлены. Подробный отчёт со статусом по каждой находке: [AUDIT_v2.txt](AUDIT_v2.txt).

### Исправлено (критичное)

- **Мод не работал в онлайн-лобби вообще.** `read_session_info()` ожидал у настроек сессии
  метод `:ForEach`, а UE4SS v4.0.0 отдаёт `val.Settings` обычной Lua-таблицей из 13 пар
  `RemoteUnrealParam → LocalUnrealParam`. Условие `settings.ForEach` не выполнялось никогда →
  `settings_complete=false` → политика возвращала `session_inspect_failed` → масштабирование
  было выключено даже в приватном лобби с разрешёнными модами. Теперь поддерживаются обе формы,
  а причина отказа сообщается конкретно (`no_subsystem`, `read_error`, `get_value_failed`,
  `settings_missing`, `settings_empty`, `settings_iter_failed`).
- **Fail-open при сбое записи IPC.** Если запись `runtime\config.cfg`/`multipliers.cfg`
  переставала работать, команда «выключить» не доходила до нативной DLL, и очки могли
  масштабироваться в лобби, где это запрещено. Теперь после 3 неудач подряд вызывается
  `CmdDisable` (безопасный latch) с причиной `native_config_write_failed`.
- **Пустой `SessionTag` обходил защиту no-mods-лобби.** Теперь пустая/несконвертированная
  строка тега не считается известным тегом → срабатывает `session_tag_unknown_blocked`.
- **Одна ошибка Lua убивала мод до перезапуска игры.** `refresh_loop` теперь полностью в
  `pcall`, с защитой от накопления очереди (`SyncQueued`) и безопасным `internal_error`.

### Изменено (поведение)

- **Офлайн-ветка стала строже.** Политика учитывает `net_mode` (NM_Standalone) и историю
  сессии: отсутствие сессии даёт `offline_local_authority` только если онлайн-сессия в этом
  мире никогда не наблюдалась и «нет сессии» подтверждено ≥3 обновлениями подряд. Иначе —
  `unverified_multiplayer_session` / `session_unverified_offline`. `?listen`-сессии без
  онлайн-сессии по-прежнему требуют `allow_lan_without_session = true`.
- **DEGRADED-режим больше не масштабирует в Chain Tag** (`mode_valid` учитывается и там).
- **Размер считается по `BodyCapsule`** (динамический размер/приседание) с гистерезисом 5%,
  чтобы приседание не «дёргало» множитель; память сбрасывается на смене мира/раунда.
- **Ретраи нативной синхронизации — с backoff** (1,2,4,8,16 тиков) вместо 4 раз/с.
- **Data-аномалии не блокируют мод навсегда**: `restart_kind=abi|data`, data-latch снимается
  `CmdReenable`; ABI-сбои по-прежнему требуют перезапуска игры.
- **Ack нативной статистики** требует `stats_seq` + `checksum` + совпадающий `instance_id`.
- **В лобби уже видна плашка** (`SizeScore: READY (lobby)` / `OFF (<причина>)`) — раньше HUD
  появлялся только в раунде.
- **`sizescore reload` пересоздаёт HUD** — новые `hud_offset_x/y` применяются сразу.

### Добавлено

- **`runtime\status.txt`** — диагностический статус без консоли UE4SS (атомарно, ~2 с):
  `mode`, `allowed`, `reason`, `phase`, `game_mode`, `players`, `active`, `native_hook`,
  `abi_ok`, `restart_kind`, `target_matches`, `sync_fail_count`, `hiders` и строки
  `hider=...|size=...|mult=...`, `last_sync_status`, `hook_never_matched`.
- **Наблюдаемость нативного хука**: `target_matches`, `target_skips`, `last_skip_status`,
  `warn_count`, `last_warn_status`, `param_sizes`, `toolset`, `build_script_sha256`.
- **Многоэкземплярная изоляция**: временный файл статистики на процесс (`stats.<pid>.tmp`),
  `instance_id` в IPC-файлах и его проверка; чужой экземпляр → неблокирующий
  `foreign_config_instance`.
- **Установщик**: проверка `ue4ss\UE4SS.dll` + `FileVersion` по allowlist + прокси-загрузчика,
  запрет установки/удаления при запущенной игре, проверка прав на запись, строгий откат,
  `-KeepConfig` (по умолчанию сохраняет пользовательский `config.lua` в бэкап).
- **Тесты**: 5 → 14 сценариев установщика (включая реальную авто-пересборку и отказ
  «исходник изменён, DLL+манифест согласованы»), 13 → 16 нативных сценариев, 4 → 5 режимов
  UE4SS, таймауты у всех дочерних процессов, проверка фикстуры реальной формы настроек сессии.
- **`CHANGELOG.md`** и раздел «Версии и релизы» в README.

### Безопасность / надёжность нативной DLL

- Fail-closed, если в UE4SS отсутствует экспорт `IsInGameThread` (`missing_is_in_game_thread_export`).
- Проверка ширины элементов `TArray`: `FArrayProperty::Inner`/`ElementSize` (ожидается 8/4;
  живьём подтверждено `param_sizes=8,4`).
- `size` ограничен 0..1e7, всё форматирование переведено на length-checked
  `_snprintf_s_l(...,_TRUNCATE)` — исключено завершение процесса из-за «buffer too small».
- Числа разбираются/печатаются в C-locale (`_strtod_l`/`_vsnprintf_s_l`), независимо от локали игры.
- `std::function` строится вне `__try`, C++-исключения ловятся отдельно.
- Static_assert'ы на `FScriptArray`, `FOutParmRec`, слоты `FFrame`, смещения `Inner`/`ElementSize`.
- Сборка: `/Zi /DEBUG /guard:cf /Brepro`, PDB, `build_script_sha256` в манифесте,
  `build_stamp=hash-based` (детерминированная метка).
- Управляющие байты в метках игроков отвергаются/вырезаются, IPC-хэширование по длине.
- Обход PE-экспортов с проверкой RVA по секциям; тестовые экспорты только под
  `SIZESCORE_TEST_EXPORTS` (в продовой DLL их нет).

### Документация

- README: точные строки HUD и пороги цветов, реальные ключи `stats.txt`, корректные строки
  лога, `linear_with_overrides` по умолчанию, предупреждение о запуске только через Steam,
  включение консоли UE4SS и замена ей — `runtime\status.txt`, обновлённые причины политики.
- `FULL_AUDIT.txt` помечен как исторический снапшот; актуальный отчёт — `AUDIT_v2.txt`.
- `.gitattributes`: `* text=auto eol=lf` + бинарные исключения.

### Проверено

- Офлайн: `SizeMath 153`, `MainIntegration 138`, `Native 16 сценариев + prod-ABI`,
  `UE4SS 5 режимов`, `Installer 14 сценариев`, PE-экспорты реальной UE4SS.dll, SHA-256 свежесть.
- В игре (MECCHA CHAMELEON, UE 5.6, UE4SS 4.0.0, приватное лобби через UI):
  `allowed=1 reason=private_lobby_allowed`, `native_hook=1 abi_ok=1`,
  `param_types_ok=1 param_sizes=8,4`, `target_skips=224`, HUD `SizeScore: READY (lobby)`,
  F7 OFF/ON, `instance_id` round-trip.
- Не проверено живьём: реальный раунд с ≥2 игроками (фактическое масштабирование очков,
  попапы, лидерборд, HUD в раунде), DEGRADED, одновременные два экземпляра игры.

## [1.0.1] — 2026-12-09

- **Исправлено:** на UE 5.6 колбэк `RegisterProcessLocalScriptFunctionPreCallback` получал
  посторонние Blueprint-вызовы с рабочих потоков и до фильтрации по целевому `UFunction*`
  срабатывал `IsInGameThread()` (`non_game_thread_callback`), латча `restart_required=1`.
  Теперь целевой узел проверяется первым, а `IsInGameThread()` применяется строго к вызову
  `Hunter:AddtoViewDatas(Server)`; добавлен регрессионный сценарий.
- Устранены находки `FULL_AUDIT.txt` (границы, потоки, IPC, установщик, тесты).

## [1.0.0] — 2026-12-09

- Первый публичный релиз: нативный пре-хук `AddtoViewDatas(Server)` и Lua-политика приватных
  лобби, множитель очков от размера персонажа с `carry`-округлением, HUD-плашка, горячая
  клавиша `F7`, консольные команды `sizescore`, установщик с проверкой SHA-256,
  набор тестов (Lua + нативные сценарии + установщик).

[1.1.1]: https://github.com/Nirok85/SizeScoreMod/releases/tag/v1.1.1
[1.1.0]: https://github.com/Nirok85/SizeScoreMod/releases/tag/v1.1.0
[1.0.1]: https://github.com/Nirok85/SizeScoreMod/releases/tag/v1.0.1
[1.0.0]: https://github.com/Nirok85/SizeScoreMod/releases/tag/v1.0.0
