# SizeScoreMod — look points scale with the hider's body size

[Русский](README.md) · [English](README.en.md) · [简体中文](README.zh-CN.md)

A mod for **MECCHA CHAMELEON** (UE 5.6, [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) v4.0.0).

In the vanilla game the hider (Survivor) receives a fixed number of points for being watched — no matter how large he is: a tiny cube the size of a cat and a giant half the map across bring the hunter the same `+45`. **SizeScoreMod makes those points proportional to body size:** being small is a disadvantage, being large is an advantage.

```
size 0.5  ->  x0.5   +45 -> +22, +23
size 1.0  ->  x1.0   +45 -> +45
size 1.4  ->  x1.4   +45 -> +63
size 1.5  ->  x1.5   +45 -> +67, +68
size 1.7  ->  x1.7   +45 -> +76, +77
```

The mod works **in multiplayer when installed only on the host**: the server calculates the points, and vanilla clients without the mod see the correct numbers, the `+N` popups, colors, sounds and watch trails. It also works in single player.

> **Who needs this.** The mod does not "buff" the hunter and does not provide cheats: it changes only one scoring rule — how many points a watch brings. The round's final score remains the sum of watches; it now simply depends on the target's size.

---

## Table of contents

- [Quick start](#quick-start)
- [What exactly the mod does](#what-exactly-the-mod-does)
- [Requirements](#requirements)
- [Installation](#installation)
- [How it works internally](#how-it-works-internally)
- [Configuration](#configuration)
- [HUD indicator, hotkey and console](#hud-indicator-hotkey-and-console)
- [If something doesn't work](#if-something-doesnt-work)
- [Limitations and compatibility](#limitations-and-compatibility)
- [Uninstallation](#uninstallation)
- [Building from source and tests](#building-from-source-and-tests)
- [Repository structure](#repository-structure)
- [License](#license)

---

## Quick start

1. Install **UE4SS v4.0.0** into the game (see [Requirements](#requirements)) — without it the mod will not load.
2. Download the repository and run the installer (the path to Steam/the game is determined automatically, or set via `-GameDir`):

   ```powershell
   .\Install-SizeScoreMod.ps1
   ```

   If the automatic search did not find the game, or a non-standard folder needs to be specified:

   ```powershell
   .\Install-SizeScoreMod.ps1 -GameDir "C:\Program Files (x86)\Steam\steamapps\common\MECCHA CHAMELEON"
   ```

3. Start the game **through Steam** (a direct launch of `PenguinHotel-Win64-Shipping.exe` does not pass EOS authorization — see [Limitations and compatibility](#limitations-and-compatibility)), create a **private lobby**. The status badge in the top-left corner appears already **in the lobby, before the round starts** — `SizeScore: READY (lobby)`; in the preparation phase — `SizeScore: READY (N hiders)` or `Size x1.4  |  Ready (x1.4)` for the hider; if the policy forbids scaling — `SizeScore: OFF (<reason>)`. In the active round the badge changes to `SizeScore: ACTIVE (N hiders)` / `Size x1.5  |  Score x1.5`. The **F7** key toggles the mod on the fly.

If there is no badge — see [If something doesn't work](#if-something-doesnt-work).

---

## What exactly the mod does

### Multiplier = body size

Base rule (by default `multiplier_mode = "linear_with_overrides"`): `multiplier = body size` (after checking `size_overrides`; the `"linear"` mode — the same multiplier, but without overrides). It works for any size — standard (`0.5`, `1.0`, `1.4`, `1.5`, `1.7`) and custom/dynamic, which the game sometimes assigns in size-changing modes. It is limited by a "safety clamp" of `0.1 … 10.0`, so a broken scale cannot yield `x1000` points.

The size is taken from several sources and checked one after another — this makes the mod resilient to the game naming assets differently:

1. Blueprint class name (`..._1point5_C`, `..._1_5`, `Cube_1.4`);
2. the size text in the UI (`x0.5`, `1.4x`);
3. the character's live geometry (capsule height / mesh scale relative to the `Cube_1point0` reference).

If the size could not be determined — the multiplier is `1.0`, i.e. vanilla behavior. The mod never "guesses" at the player's expense.

### What is scaled and what is not

The mod scales the points **before** the game calculates and broadcasts the result, so everything derived changes consistently:

| What | Changes | Explanation |
|---|---|---|
| Authoritative `LookState` points table on the host | ✅ | the final score is built on it |
| `+N` popups (`WBP_LookPoint`) | ✅ | including the color thresholds: green `<= 25`, light blue `26…40`, orange `> 40` |
| Popup sounds (`SC_Point`, `SC_AddCoin`) and particles | ✅ | chosen by the game according to the point value |
| Hunter's beam/trail (`Hunter:ShowEvent(Client)` → `NI_LookPointTrail`) | ✅ | correct color and cycle levels |
| Ranking table (`SyncRanking` / `WatchRanking`) | ✅ | without speeding up the 30-second `UpdateTime` timer |
| Results of the **Basic**, **Double**, **Chicken**, **Team Battle** modes | ✅ | the `+500` bonus via `AddToViewDataForce` is not distorted |
| Cooldowns, speed, hitboxes, character behavior | ❌ | the mod does not touch gameplay |

### Decoys (Decoy)

In the game's own protocol, the hunter's client adds up the points from direct watching of the hider and from his decoy (`BP_cLeonDecoy_Base_C`) into a shared map `SendTargetInView[OwnerPlayerState]` **before** sending the `AddtoViewDatas(Server)` RPC. The server physically does not distinguish the source of a tick, so decoys naturally inherit their owner's size multiplier — this is game behavior, not separate mod logic.

### What the mod does not do

- does not let the hunter see through walls, increase the view radius or speed;
- does not change character size, hitboxes or physics;
- does not work as a cheat menu and does not talk to external servers;
- does not send anything over the network — all logic is local, replication stays vanilla.

---

## Requirements

| Component | Version / note |
|---|---|
| Game | **MECCHA CHAMELEON** (Steam AppID `4704690`, `PenguinHotel-Win64-Shipping.exe`) |
| Engine | Unreal Engine **5.6** |
| Mod loader | **UE4SS v4.0.0** (`30afe5ff`), `FileVersion` strictly `4.0.0.0` (a hard whitelist, as in the native DLL), installed as a proxy loader (`dwmapi.dll` / `winmm.dll` / `xinput1_3.dll`) |
| OS | Windows 10/11 x64 |
| Installation | **host only** (clients do not need the mod) |
| For building the DLL | Visual Studio 2019/2022/2026 with "Desktop development with C++" |

> **The UE4SS version matters.** The native pre-hook validates the ABI and, if the version/structures do not match, **disarms scaling by itself**, instead of corrupting points. That is, on an unsupported version the mod will not break the game — it simply will not work. The installer checks this in advance: `ue4ss\UE4SS.dll` must exist, its `FileVersion` must be `4.0.0.0`, and a proxy loader must be present next to the game; otherwise installation aborts before any changes to the game folder.

---

## Installation

### Option A — installer (recommended)

```powershell
# installation (the game path is detected automatically via Steam/registry)
.\Install-SizeScoreMod.ps1

# custom game path
.\Install-SizeScoreMod.ps1 -GameDir "D:\SteamLibrary\steamapps\common\MECCHA CHAMELEON"

# force a rebuild of the native DLL from source (MSVC required)
.\Install-SizeScoreMod.ps1 -BuildNative

# forbid automatic builds (installation fails if the DLL is stale or fails the manifest)
.\Install-SizeScoreMod.ps1 -NoBuild

# uninstall the mod
.\Install-SizeScoreMod.ps1 -Uninstall
```

The installer first checks that UE4SS v4 is really installed: `ue4ss\UE4SS.dll` exists, its `FileVersion` is in the `4.0.0.0` whitelist (the same one as in `native\SizeScoreHook.cpp`), and a proxy loader (`dwmapi.dll`, `winmm.dll` or `xinput1_3.dll`) is present next to it. If the game is running, installation and uninstallation abort with a message — a loaded DLL cannot be replaced. Then the installer checks the freshness and manifest of `SizeScoreHook.dll` (if sources are present, it automatically rebuilds a stale DLL or fails under `-NoBuild`), assembles the update into a temporary sibling folder, validates the tree, preserves your `config.lua` and performs a transactional replacement with rollback of the entire previous installation on any failure. The rollback is strict: if the tree could not be restored automatically, the installer prints the paths of the remaining backup/staging directories for manual cleanup (rather than swallowing the error).

> **Write permissions.** The Steam library is often located in `C:\Program Files (x86)`, where a regular user cannot write. If PowerShell cannot create a file in `...\Chameleon\Binaries\Win64\ue4ss\Mods`, the installer stops with a hint: run PowerShell **as administrator** or choose a Steam library that is writable (move the game to another library).

> If PowerShell blocks running the script: `powershell -ExecutionPolicy Bypass -File .\Install-SizeScoreMod.ps1`

### Option B — manual

Copy the entire `Mod\SizeScoreMod` folder into:

```
<Game>\Chameleon\Binaries\Win64\ue4ss\Mods\SizeScoreMod\
```

It should look like this:

```
ue4ss\Mods\SizeScoreMod\
├── enabled.txt              <- empty marker file, enables the mod in UE4SS
├── Scripts\
│   ├── main.lua             <- the main Lua mod (policy, HUD, hooks)
│   ├── size_math.lua        <- pure math: size parsing, multipliers, rounding
│   ├── config_defaults.lua  <- default settings shipped with the mod (overwritten)
│   └── config.lua           <- your overrides (preserved)
└── bin\
    ├── SizeScoreHook.dll    <- native pre-hook (interception before points are calculated)
    └── SizeScoreHook.sha256 <- manifest of the binary and source SHA-256
```

### Option C — Thunderstore (mod manager)

The mod is also published in the [MECCHA CHAMELEON community on Thunderstore](https://thunderstore.io/c/meccha-chameleon/p/goodteam/SizeScoreMod/):
install it through Thunderstore Mod Manager / r2modman — the manager pulls the
`MecchaChameleon_UE4SS` dependency automatically. Note that the community overlay installs an
experimental UE4SS build without `FileVersion 4.0.0.0`, while the native pre-hook requires
official RE-UE4SS v4.0.0 — otherwise the mod shows `SizeScore: OFF (native_disarmed)`
(see [If something doesn't work](#if-something-doesnt-work)).

### Checking that the mod loaded

After starting the game, open `<Game>\Chameleon\Binaries\Win64\ue4ss\UE4SS.log` and find the lines:

```
[SizeScoreMod] SizeScoreMod initialized (root=...).
[SizeScoreMod] Native ProcessLocalScriptFunction pre-hook armed (ue4ss=4.0.0.0, abi=ok, instance=...).
[SizeScoreMod] Policy state: allowed=true reason=private_lobby_allowed
```

`Policy state` is printed **only on a change** of state (and not every 250 ms), so the log usually contains several such lines per session. The exact `ue4ss=4.0.0.0` name in the hook-armed line is a useful sign: if a different version is there, the native hook will not arm (the `instance=...` field appeared together with the protection against two game instances; older builds do not have it).

In the game itself the `SizeScore: ...` badge is visible already **in the lobby** (phase 0) — it indicates that the mod is loaded, which policy is active and what the multiplier is. If the UE4SS console is not enabled (it is disabled by default, see [HUD indicator, hotkey and console](#hud-indicator-hotkey-and-console)), the same data is available without reading the log in `<Mods>\SizeScoreMod\runtime\status.txt`, which the mod updates every ~2 seconds. Whether scaling is present in the round is visible from the `+N` popups.

---

## How it works internally

### Problem: a regular Lua hook fires too late

In UE4SS v4 the `RegisterHook` function for Blueprint functions (`/Game/...`) is called **after the fact** — after the server has written `LookState` and broadcast the `NetMulticast` packets of popups, sounds and trails. If you change points in such a hook, you get a desync: one number in the points table, another in the popup and on the trail.

That is why the mod intercepts the call **on entry**, before any calculation and network send.

### Solution: native pre-hook

`bin/SizeScoreHook.dll` (source — [native/SizeScoreHook.cpp](native/SizeScoreHook.cpp)) is registered via `RegisterProcessLocalScriptFunctionPreCallback` and intercepts

```
BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server)
```

— the only point through which all watch awards pass (both local host calls and RPCs from hunter clients).

The order of processing a single call:

1. **Stack parsing** — `OutParms` (or `Locals` by the verified `FProperty::Offset_Internal` offset) are taken from `FFrame`: the parameters are matched strictly by the real `FProperty*` identifier (`PlayerStates` and `Points` via UE4SS `ForEachProperty` / `UStruct::FindProperty`). Without confirmed parameter identity the mod **refuses to modify (fail-closed)** and never guesses arrays "by position".
2. **Safety checks (fail-closed).** Before every memory access:
   - `RC::Unreal::IsInGameThread()` check (the UE4SS GameThread contract; if called from another thread, the hook disarms);
   - `VirtualQuery` as a check that pointers are readable/writable (not used as a synchronization primitive);
   - pointer canonicality and alignment of every `PlayerState*`;
   - the invariant `FFrame::Object == Context` and a check of the allowed point bounds (`0 .. 1_000_000`, protection against `int32_t` overflow and UB);
   - array bounds and protection of registration/parsing via SEH (`__try / __except`).

   If any single check fails — the return code is `FRAME_STATUS_*`, scaling for this call is skipped, and the failure counter goes into the statistics (`abi_ok=0`, `restart_required=1`). After an ABI failure or `CmdDisable` the mod **blocks the hook until the game restarts**. No "half-applied" points.
3. **Scaling in place.** Each point is multiplied by the hider-owner's multiplier; a cumulative carry of the fractional part is kept for each player (`rounding = "carry"`).
4. **Then the stock game takes over.** The already scaled numbers go into `LookState`, popups, sounds, trails, ranking and results. Nothing extra needs to be sent to clients.

```
hunter client                  host                          clients
      |                          |                               |
      |  AddtoViewDatas(Server)  |                               |
      |------------------------->| [SizeScoreHook] validate ABI  |
      |                          | scale Points[i] * mult        |
      |                          | -> LookState (authoritative)  |
      |                          | NetMulticast popups/trails    |
      |                          |------------------------------>|  see +N,
      |                          |                               |  colors, sounds
```

### Rounding: why `+22, +23` and not `+23, +23`

The points are integers, and `0.5 × 45 = 22.5`. If you round each tick separately, a player with size `0.5` gets `23 + 23 + …` and in total more than vanilla — that is, the multiplier "drifts". Therefore the `carry` mode is enabled by default: the fractional part accumulates between ticks, and `0.5 × 45` consistently yields `22`, then `23` — exactly `45` in total, like `45 × 0.5`. The multiplier stays honest over the long run.

The regular modes are also available: `round`, `floor`, `ceil`.

### Lobby policy (fail-closed)

The mod deliberately **refuses to work where it cannot verify the lobby rules**, instead of silently changing the balance for other players. Scaling is disabled if:

| Reason (`sizescore status` / HUD / `runtime\status.txt`) | When it occurs |
|---|---|
| `not_authority` | you are not the host — the server calculates, and a client does not need the mod |
| `disabled_by_config` | `enabled = false` in the config |
| `session_inspect_failed` | outdated generic reason "failed to read `OnlineSessionSubsystem`"; modern builds print a specific reason from the list below |
| `no_subsystem` | the online session subsystem was not found (not created yet / wrong context) |
| `read_error` | an exception/failure while reading the session settings |
| `settings_missing` | `GetSessionSettings()` returned an object without `Settings` |
| `settings_iter_failed` | the settings could not be iterated (exception while reading) |
| `settings_empty` | zero records in the session settings — cannot be trusted |
| `get_value_failed` | `GetSessionSettings():GetValue()` returned `nil` or threw an exception |
| `session_unverified_offline` | the session has been absent for fewer than ~3 updates in a row, and the network type is not exposed in Lua — "offline" is not confirmed yet |
| `public_lobby_blocked` | the lobby is public (`IsPrivate ~= true`) |
| `privacy_unknown_blocked` | the lobby privacy is not determined |
| `lobby_no_mods` | mods are forbidden in the lobby settings |
| `search_tag_37_no_mods` | the session tag contains `SearchTag_37` ("no mods") |
| `session_tag_unknown_blocked` | the session tag could not be read (including an empty string) |
| `unverified_multiplayer_session` | a LAN/listen session without an online session: privacy and tag cannot be verified |
| `player_count_unknown` | the number of players is unknown |
| `offline_solo_disallowed` | single player is forbidden by the config |
| `foreign_instance_config` | the `runtime\` files belong to another running game instance (two copies of the game on one machine) |
| `native_config_write_failed` | Lua could not write `runtime\config.cfg`/`multipliers.cfg` for the native DLL (permissions/antivirus/lock) |
| `native_data_latch` | the native DLL has latched a series of data anomalies (not ABI) and temporarily stopped scaling; fixed by `CmdReenable`/restarting the round |
| `internal_error` | an error inside the Lua update loop (the mod disables itself safely); details — in `UE4SS.log` |
| `hook_never_matched` | the hook is registered but has never matched the target function `AddtoViewDatas(Server)` (usually after a game update — the mod safely does not scale); written to the log and `status.txt` |

You can play solo (`offline_local_authority`) and in a private lobby (`private_lobby_allowed`). For trusted LAN there is a deliberate opt-in `allow_lan_without_session = true`. The session-settings check is cached for performance and forcibly reset when `GameState`, the number of players, the game phase/mode change; in the lobby and when forbidden the cache is refreshed every ~0.5 s (in an active round — every ~2.0 s).

### If the native DLL is unavailable

By default (`allow_degraded_fallback = false`) the mod **fully disables** scaling: better not to work at all than to show the player a `+30` popup while writing `+45` into the table.

If you explicitly enable `allow_degraded_fallback = true`, the mod switches to `DEGRADED (LookState only)` mode: the points in the table will be scaled by the Lua post-hook, but popups, sounds and trails remain vanilla (that very desync). This is a deliberate trade-off for those who care about the score first.

<details>
<summary>Technical details: structures and offsets</summary>

- `FFrame`: `Node` (+0x10), `Object` (+0x18), `Code` (+0x20), `Locals` (+0x28), `OutParms` (+0x80) — moved into named constants with a `static_assert` on the pointer size.
- The `RegisterProcessLocalScriptFunctionPreCallback` export is checked only by the **exact mangled name** of the `void(UObject*, FFrame&, void*)` signature, after verifying the `UE4SS.dll` version against the whitelist (`4.0.0.0`); prefix scanning is used only for diagnostics (`incompatible_pre_pls_export`) and never calls an unproven export. The registration itself is guarded by an SEH boundary.
- The `PlayerStates` and `Points` parameters are bound strictly by `FProperty*` (`outparam_mode=1`), resolved via Lua `ForEachProperty` or C++ `UStruct::FindProperty`.
- `RuntimeConfig` is read under `SRWLOCK`, and the IPC files (`runtime\config.cfg`, `runtime\multipliers.cfg`, `runtime\stats.txt`) are written atomically through a temporary file, contain monotonic generation counters (`config_gen`, `mult_gen`, `stats_seq`) and an FNV-1a checksum (`checksum`).
- The DLL embeds `build_stamp=hash-based` (a deterministic stamp instead of `__TIMESTAMP__`), `SIZESCORE_SOURCE_SHA256` (the authoritative SHA-256 of the source contents) and `SIZESCORE_BUILD_SCRIPT_SHA256` (SHA-256 of `native/build.bat`); the installer and tests compare them against the `SizeScoreHook.sha256` manifest (`dll_sha256`, `source_sha256`, `build_script_sha256`).
- All fields of `config.lua` are validated after merging with `config_defaults.lua`; wrong types, unknown keys or `min_multiplier > max_multiplier` are safely reset to the default values with a warning written to `UE4SS.log`.

</details>

---

## Configuration

The settings are split into two files:

| File | Purpose | When the mod is updated |
|---|---|---|
| `Scripts\config_defaults.lua` | the default values shipped with the mod | **overwritten** (new options appear automatically) |
| `Scripts\config.lua` | only your overrides | **preserved** |

The right way to change something is to add the needed key to `config.lua`:

```lua
-- Mod/SizeScoreMod/Scripts/config.lua
return {
    hotkey_toggle = "F8",
    show_hud_badge = false,
    rounding = "round",
    size_overrides = {
        ["0.5"] = 0.75,   -- a bit gentler for the small ones
        ["1.7"] = 2.0,    -- double points for the giants
    },
}
```

### All parameters

| Key | Default | Description |
|---|---|---|
| `enabled` | `true` | the main switch of the mod |
| `multiplier_mode` | `"linear_with_overrides"` | `"linear"` — the multiplier = the size; `"linear_with_overrides"` — `size_overrides` first, then the size; `"table"` — only `size_overrides`, otherwise `1.0` |
| `size_overrides` | `{}` | overrides: a numeric size key (`["1.5"] = 1.8`) or a class-name substring (`["Cube"] = 2.0`). Priority: the longest substring → lexicographic order → the exact size |
| `min_multiplier` / `max_multiplier` | `0.1` / `10.0` | multiplier safety clamps |
| `rounding` | `"carry"` | `"carry"` (an honest total over the long run) / `"round"` / `"floor"` / `"ceil"` |
| `min_points` | `0` | minimum points per tick when `base > 0` (`0` preserves carry precision on 1-point micro-ticks) |
| `require_private_lobby` | `true` | require `IsPrivate == true` |
| `respect_no_mods_tag` | `true` | block lobbies with the "no mods" tag |
| `allow_offline_solo` | `true` | allow single player |
| `allow_lan_without_session` | `false` | allow LAN/listen without an online session (privacy is not checked) |
| `allow_degraded_fallback` | `false` | when the DLL fails, switch to `DEGRADED (LookState only)` mode instead of fully disabling |
| `show_hud_badge` | `true` | show the status badge |
| `hud_offset_x` / `hud_offset_y` | `24` / `22` | position of the status badge on screen |
| `hotkey_toggle` | `"F7"` | the on/off hotkey; `false` — disable (not `nil`) |
| `debug_log` | `false` | verbose log in `UE4SS.log` |

---

## HUD indicator, hotkey and console

The badge is visible only to the host, but now it is shown **both in the lobby (phase 0)** and in the match. Exact texts:

| Badge | Meaning |
|---|---|
| `SizeScore: READY (lobby)` | lobby (phase 0) — the mod is loaded and waiting for the start; the badge is now visible here too |
| `SizeScore: READY (N hiders)` | preparation phase (1), the mod is ready; `N` — the number of hiders |
| `Size x1.4  |  Ready (x1.4)` | preparation phase (1), you are hiding yourself: your size and multiplier (in the format `Size x%.2g  \|  Ready (x%.2g)`, **two spaces** around `\|`) |
| `SizeScore: ACTIVE (N hiders)` | active round (phase 2), everything works |
| `Size x1.5  |  Score x1.5` | active round, you are hiding yourself (exact format `Size x%.2g  \|  Score x%.2g`, **two spaces** around `\|`; `%.2g` = two significant digits, therefore `Size x1.5`, `Size x0.5`, `Size x1.7`) |
| `SizeScore: IDLE (<reason>)` | outside the active phase/unknown mode; the parentheses contain the reason from the policy table |
| `SizeScore: OFF (<reason>)` | scaling is forbidden by policy (the reason is from the table above) |
| `SizeScore: OFF (native_disarmed)` | the native DLL is registered but unusable (for example, after an ABI failure/CmdDisable) — a game restart is needed |
| `SizeScore: DEGRADED (LookState only)` | the DLL is unavailable, the limited mode is active |
| `SizeScore: ROUND END` | the end of the round |

The color of the lines with a size: **green** when the multiplier is `< 0.99` (small — fewer points), **orange** at `> 1.01` (large — more points), neutral in the range `0.99…1.01`. The badge itself, for a host who is not hiding, is light blue/grey depending on the state.

**Hotkey:** `F7` — enable/disable on the fly (in the log: `Runtime scaling toggled`). Changed via `hotkey_toggle` (use `false`, not `nil`, to disable). On `sizescore reload` the old callback immediately stops firing, and the new key is bound if it is free (full key unregistration in UE4SS v4 happens on a game restart).

### `runtime\status.txt` — diagnostics without the console

The mod, once every ~2 seconds (and on forced synchronization), atomically rewrites `<Mods>\SizeScoreMod\runtime\status.txt` (`tmp`+rename, with a `.bak` fallback). The format is `key=value` lines with ASCII keys and sanitized values. The current key set: `seq`, `mode`, `allowed`, `reason`, `phase`, `game_mode`, `players`, `active`, `native_hook`, `abi_ok`, `restart_kind`, `target_matches`, `sync_fail_count`, `hiders`, `last_sync_status`, `hook_never_matched`, as well as `hider=<PlayerState>|size=<number>|mult=<number>` lines (one per hider). You can open the file in Notepad while the game is running; it fully replaces `sizescore status` when the UE4SS console is disabled. If the file did not appear — the mod did not load or did not reach `sync_state` (look at `UE4SS.log`).

### UE4SS console: it is disabled by default

In a stock UE4SS installation the console is **disabled**: in `...\Win64\ue4ss\UE4SS-settings.ini` the defaults are `ConsoleEnabled = 0` and `GuiConsoleEnabled = 0`, and in `...\Win64\ue4ss\Mods\mods.txt` — `ConsoleEnablerMod : 0`. While the console is disabled, the `sizescore ...` commands are unavailable (there are no errors in `UE4SS.log` — this is expected). You can enable it in one of the following ways:

1. **GUI console (recommended):** in `UE4SS-settings.ini` (the keys are in the `[General]` section; if the layout is different — find them by name) set `GuiConsoleEnabled = 1` and `GuiConsoleVisible = 1`; if necessary also `ConsoleEnabled = 1`.
2. **ConsoleEnablerMod:** in `ue4ss\Mods\mods.txt` replace `ConsoleEnablerMod : 0` with `ConsoleEnablerMod : 1`.
3. Restart the game; the console open key is set in `UE4SS-settings.ini` (`ConsoleKey`, default `` ` ``/`~` — depends on the version and layout).

Without the console, use `runtime\status.txt` (above) and the HUD — this is enough for regular diagnostics.

### `runtime\trail.txt` — the trail of the last tick (for crash analysis)

If the game **crashed**, on the next launch look at `<Mods>\SizeScoreMod\runtime\trail.prev.txt`:
this is the saved trail of the previous process. It contains `stage` (`sync_start` / `survivors` /
`native_push` / `hud` / `sync_end`), `phase`, `players`, `policy` and `instance_id`.
From the `stage`+`phase` pair you can see at which step the process died (`UE4SS.log` is reset on launch,
so this is the only surviving trail). If you report a crash — attach `trail.prev.txt`,
`runtime\status.txt` and the crash time.

Commands (executed on the host if the console is enabled):

```
sizescore status    # mode, policy, sizes and multipliers of all hiders, native hook statistics
sizescore toggle    # on/off
sizescore reload    # re-read config.lua and the hotkey without restarting the game (restoring the native hook after CmdDisable/an ABI failure requires a game restart)
sizescore reset     # reset the counters and the accumulated fractional remainders
```

---

## If something doesn't work

First look at `runtime\status.txt` (or `sizescore status`, if the console is enabled) — it immediately shows the mode and the reason. The HUD in the lobby also shows the state.

| Symptom | Cause | What to do |
|---|---|---|
| No badge, vanilla points | the mod did not load | check `enabled.txt` next to `Scripts\`, look for `SizeScoreMod initialized` in `UE4SS.log`; make sure the installer confirmed `UE4SS verified` |
| `SizeScore: OFF (public_lobby_blocked)` | the lobby is public | create a **private** lobby |
| `SizeScore: OFF (search_tag_37_no_mods)` / `lobby_no_mods` | mods are forbidden in the lobby | enable mods in the lobby settings |
| `SizeScore: OFF (not_authority)` | you are not the host | the mod is needed only on the host; a client does not require it |
| `SizeScore: OFF (unverified_multiplayer_session)` | a LAN session without an online session | for trusted LAN: `allow_lan_without_session = true`, or play through an online session |
| `SizeScore: OFF (no_subsystem)` / `settings_missing` / `settings_iter_failed` / `settings_empty` / `get_value_failed` / `read_error` | the session settings cannot be read (including after a game update) | check the game/UE4SS version and update the mod if needed; details — in `UE4SS.log` |
| `SizeScore: OFF (session_unverified_offline)` | the session is absent, but "offline" is not confirmed yet (fewer than ~3 updates in a row) | wait a couple of seconds; if it does not clear — look at `UE4SS.log` (the session may be created/recreated) |
| `SizeScore: OFF (session_inspect_failed)` | outdated generic session-reading reason | the same; newer builds print a specific reason (see the row above) |
| `SizeScore: OFF (foreign_instance_config)` | two running game instances use the same `runtime\` | close the extra game copy; if that is not the case — delete `runtime\config.cfg`/`multipliers.cfg`/`stats.txt` and restart the game |
| `SizeScore: OFF (native_config_write_failed)` | Lua cannot write the `runtime\` files | close the game, check permissions on the mod folder and the antivirus; run PowerShell as administrator and reinstall the mod |
| `hook_never_matched` in `status.txt` / `UE4SS.log` | the hook is armed, but the `AddtoViewDatas(Server)` target did not match (usually after a game update) | fail-closed safe behavior; the HUD keeps showing the normal state; check the game version and wait for a mod update |
| `SizeScore: DEGRADED (LookState only)` | `SizeScoreHook.dll` did not load | check that `bin\SizeScoreHook.dll` is in place and not blocked by the antivirus; look at `UE4SS.log` for `abi_ok=0` |
| The mod worked, then stopped | the game updated and the ABI changed | this is expected safe behavior (fail-safe); wait for a mod update |
| `+N` popups do not match the points table | `DEGRADED` is enabled or your config changes points after the fact | disable `allow_degraded_fallback`, remove third-party point mods |
| The points are "wrong" | the multiplier is calculated from the size | look at `sizescore status` / `runtime\status.txt` (there are `size` and `mult` for each player) or `runtime\stats.txt` |
| Game crashes (for example, when selecting the x1.4 body) | a hard crash inside UE4SS at the junction of character change/respawn; a trail is needed to find the culprit | after a crash do NOT restart the game immediately: first copy `runtime\trail.txt` and `runtime\status.txt`, then start the game — the previous trail will be saved to `runtime\trail.prev.txt`; send both files and the crash time |
| The game does not start, a window `Failed due to invalid or missing authentication token` | `PenguinHotel-Win64-Shipping.exe` was launched directly, bypassing Steam | **launch the game only through Steam** (or `steam.exe -applaunch 4704690`); a direct launch breaks EOS authorization |
| `sizescore ...` does not work, the console does not open | in UE4SS by default `ConsoleEnabled=0`/`GuiConsoleEnabled=0` and `ConsoleEnablerMod : 0` | enable the console (see [HUD indicator, hotkey and console](#hud-indicator-hotkey-and-console)) or use `runtime\status.txt` |

Useful files:

- `ue4ss\UE4SS.log` — the log of mod loading and operation (`Policy state`, `pre-hook armed` lines, Lua/ABI errors);
- `<Mods>\SizeScoreMod\runtime\status.txt` — a brief status without the console: `mode`, `allowed`, `reason`, `phase`, `game_mode`, `players`, `active`, `native_hook`, `abi_ok`, `restart_kind`, `target_matches`, `sync_fail_count`, `hiders`, `last_sync_status`, `hook_never_matched` and `hider=...|size=...|mult=...` lines; updated every ~2 s;
- `<Mods>\SizeScoreMod\runtime\stats.txt` — native hook statistics in `key=value` format. **The set of keys depends on the DLL version** (a missing field is not an error). Main keys: `abi_ok`, `abi_status`, `abi_errors`, `restart_required`, `hook_registered`, `game_thread_guard`, `ue4ss_version`, `outparam_mode`, `last_cmd_status`, `config_gen`, `mult_gen`, `stats_seq`, `round_token`, `sync_gen`, `build_stamp`, `source_sha256`, `enabled`, `total_events`, `total_base`, `total_scaled`, `entries`, `checksum`, as well as `entry=...` lines (size/multiplier/carry per player) and `event=...` lines (the latest awards). Newer builds additionally write `instance_id`, `target_matches`, `target_skips`, `last_skip_status`, `warn_count`, `last_warn_status`, `restart_kind`, `param_sizes`, `toolset`;
- `sizescore reset` — if the points are "stuck" between rounds.

---

## Limitations and compatibility

- **Host only.** Clients do not need the mod: the server calculates the points, replication is vanilla.
- **Do not combine with other mods that also change look points** — you will get double scaling.
- **Tied to the engine version.** The pre-hook validates the ABI; when a game update changes `FFrame`/the function signature, the mod safely disables itself (`abi_ok=0`) instead of corrupting points.
- **Private lobbies and respect for the "no mods" tag** — by default the mod does not work in public lobbies or where mods are forbidden.
- **Decoys inherit the owner's multiplier** — this is a consequence of the game protocol (see [decoys](#decoys-decoy)).
- **Other players do not see the mod** — the numbers they receive are already calculated by the host; nothing is installed on their side.
- **Steam launch only.** A direct launch of `PenguinHotel-Win64-Shipping.exe` (a typical step when debugging UE4SS) runs into EOS authorization and shows `Failed due to invalid or missing authentication token` — the game does not start. Launch it through Steam or `steam.exe -applaunch 4704690 -windowed ...`; for diagnostic details — see [If something doesn't work](#if-something-doesnt-work).

---

## Uninstallation

```powershell
# uninstall the mod; the user config.lua will be saved to a backup
.\Install-SizeScoreMod.ps1 -Uninstall

# uninstall the mod and do NOT keep the user config.lua (explicitly opt out of the backup)
.\Install-SizeScoreMod.ps1 -Uninstall -KeepConfig:$false
```

`-Uninstall` does not delete user settings silently:

1. checks that the game is not running;
2. if `Scripts\config.lua` **differs from the shipped template** (that is, you edited it), it first copies it to `<Mods>\SizeScoreMod.config.lua.bak` and **prints the full backup path**; if the file matches the template, no backup is created (a message is printed about that too), and with `-KeepConfig:$false` the backup is deliberately not created (a warning is printed);
3. deletes the mod folder together with `runtime\` and reports how many diagnostic files (`stats.txt`, `config.cfg`, `multipliers.cfg`) were deleted;
4. removes the directories left over from interrupted installations (`.SizeScoreMod.backup.*` / `.SizeScoreMod.staging.*`); if something could not be deleted — prints the paths for manual cleanup and exits with an error.

To restore the settings after reinstallation: copy `<Mods>\SizeScoreMod.config.lua.bak` to `<Mods>\SizeScoreMod\Scripts\config.lua`.

You can also remove it manually — but then no `config.lua` backup is created:

```
<Game>\Chameleon\Binaries\Win64\ue4ss\Mods\SizeScoreMod\
```

The mod writes nothing outside its own folder (except `runtime\` inside it).

---

## Building from source and tests

### Native DLL

```powershell
.\native\build.bat
```

The script finds MSVC itself: first `cl.exe` in PATH, then `vswhere`, then the standard Visual Studio **2019 / 2022 / 2026** paths (including the `18` and `2026` directories, `vcvars64.bat`). It builds `SizeScoreHook.cpp` into `Mod\SizeScoreMod\bin\SizeScoreHook.dll` (`/O2 /W4 /MD /LD`) and generates the `Mod\SizeScoreMod\bin\SizeScoreHook.sha256` manifest with the embedded SHA-256 of the source and the DLL hash.

Requires "Desktop development with C++" (MSVC x64). If VS is not installed — you can install **Build Tools** only.

### Tests

**Requirements:** Windows 10/11, **Windows PowerShell 5.1** (`powershell.exe`), **MSVC x64** (Visual Studio 2019/2022/2026 or Build Tools with "Desktop development with C++") and Python 3.8+ with the `lupa` package. Without MSVC/Windows the native and installer tests are not skipped but fail with an explicit message — deliberately so: a silently "green" run without native gates is more dangerous than an error.

```powershell
pip install -r .\tests\requirements.txt
python .\tests\run_tests.py
```

What is checked:

| Block | Contents |
|---|---|
| Lua math (`tests\test_size_math.lua`) | 119 checks at the time of the audit (the test itself prints the current number): size parsing (without false positives on the version), config schema validation, FNV-1a, `size_overrides` priorities, rounding modes, `carry`, lobby policy |
| `main.lua` integration (`tests\test_main_integration.lua`) | UE4SS API mock: hook lifecycle and retries, world and HUD changes, session cache, `PlayerState` reconciliation, `sizescore reload` / key changes, checking for `WriteStats` failure / a stale `stats.txt`, degraded mode. Additionally `run_tests.py` checks that the fixture covers the **real shape of the session settings** — a regular Lua table without `:ForEach` (AUDIT_v2 C1/L20); if such a case has not been added yet, `SKIP` is printed instead of a failure |
| Syntax and config | syntax check of all `*.lua` (via `lupa`) and the full `config_defaults.lua` schema |
| Native code (`tests\test_native_hook.cpp`) | 14 in-process scenarios + ABI checks of the production `SizeScoreHook.dll` (13 scenarios at the time of the audit): the real DLL, extra/reordered `OutParms`, protection against UB/`INT32_MAX`, IPC/checksum errors, `CmdDisable`/`CmdReenable`, a multithreaded stress test. `run_tests.py` checks that the scenario count has not decreased (`NATIVE SCENARIO COUNT ASSERTION OK`) |
| UE4SS registration (`tests\test_ue4ss_registration.cpp`) | 5 mock builds of `UE4SS.dll`: valid 4.0.0.0 + `FindProperty` + `IsInGameThread`, wrong version 5.0.0.0, incompatible prefix export, SEH during registration and a missing `IsInGameThread` export (fail-closed, M7) |
| The real `UE4SS.dll` (PE exports) | If the DLL is found, the exact mangled exports are checked. Search: the `UE4SS_DLL_PATH` environment variable → automatic game search via Steam/registry/`libraryfolders.vdf` (`SIZESCORE_GAME_DIR` can be set) → a known dev path only as the last fallback. If the DLL is missing, an explicit `SKIP: real UE4SS.dll not found ...` is printed, and it is visible in the final summary |
| Installer (`Install-SizeScoreMod.ps1`) | 14 scenarios in temporary directories: installation with verification of the real UE4SS `FileVersion` and the proxy loader, update preserving `config.lua`, refusal on a stale DLL (`-NoBuild`), rollback of the whole tree on a replacement failure, `-Uninstall` with a `config.lua` backup and path printing, `-KeepConfig:$false`, config = template (no backup needed), cleanup of `.SizeScoreMod.backup.*`/`.staging.*` and a report on deleted `runtime\` files, abort when the game is running, refusal without `UE4SS.dll`/with version `5.0.0.0`/without a proxy, **a real auto-rebuild** of a stale DLL, refusal when "the source changed but the DLL and manifest agree" under `-NoBuild` |
| DLL freshness (strict mode by default) | SHA-256 of `SizeScoreHook.cpp` and the binary hash against the DLL and `SizeScoreHook.sha256` (any mismatch is an error). `SIZESCORE_ALLOW_STALE_DLL=1` downgrades the gate to a warning, but prints a large `WARNING` and **changes the final line** to `PASSED (WITH 1 DOWNGRADE WARNING(S) - RESULTS ARE NOT RELEASE-GRADE)` — a "green" run with a stale DLL no longer looks release-grade |
| Timeouts | Every child process (`build.bat`, test `.exe`s, PowerShell, `vcvars`) has a `timeout` (120 s for ordinary ones, 300 s for builds/tests); on a hang a partial stdout/stderr is printed and the run fails instead of hanging |

Expected output (format; the `checks=` numbers are printed by the test itself — at the time of the audit they were 119 and 34, and as the set is extended they grow):

```
SizeMath checks=<N> failures=0
...
LUA UNIT TESTS PASSED
MainIntegration checks=<N> failures=0
LUA INTEGRATION TESTS PASSED
Native hook C++ checks PASSED (14 in-process scenarios + production DLL ABI checks)
NATIVE SCENARIO COUNT ASSERTION OK (14 >= 13; 14 in-process scenarios + production DLL ABI checks)
UE4SS registration C++ checks PASSED (5 modes)
REAL UE4SS.dll PE EXPORTS OK (...)
DLL source & manifest SHA-256 OK (...)
INSTALLER TESTS PASSED (14 scenarios)
ALL PYTHON, LUA, INSTALLER, AND NATIVE C++ TESTS PASSED
```

Useful environment variables for local diagnostics: `UE4SS_DLL_PATH` / `SIZESCORE_GAME_DIR` (where to look for the real `UE4SS.dll`) and `SIZESCORE_ALLOW_STALE_DLL=1` (deliberately accept a stale DLL; the result is marked as not release-grade).

Additionally the repository contains [AUDIT_v2.txt](AUDIT_v2.txt) (the current audit after a live test), [FULL_AUDIT.txt](FULL_AUDIT.txt) — a **historical snapshot** (marked in its header, its statements refer to the code before remediation), the historical reports [AUDIT.txt](AUDIT.txt) / [AUDIT_REVIEW.txt](AUDIT_REVIEW.txt) and [MODLOG.md](MODLOG.md) (the log of development, fixes and checks).

---

## Repository structure

```
SizeScoreMod/
├── Install-SizeScoreMod.ps1        installation / uninstallation / rebuild
├── Mod/SizeScoreMod/               the mod itself (what gets copied into the game)
│   ├── enabled.txt                 marker that enables the mod for UE4SS
│   ├── Scripts/
│   │   ├── main.lua                lobby policy, HUD, hooks, console commands
│   │   ├── size_math.lua           pure math (tested offline)
│   │   ├── config_defaults.lua     default values (overwritten)
│   │   └── config.lua              user overrides
│   └── bin/
│       ├── SizeScoreHook.dll       native pre-hook (compiled)
│       └── SizeScoreHook.sha256    manifest of DLL and source hashes
│       (runtime\ is created on first launch: status.txt, stats.txt, config.cfg, multipliers.cfg)
├── native/
│   ├── SizeScoreHook.cpp           pre-hook source
│   └── build.bat                   builds the DLL and manifest via MSVC
├── tests/
│   ├── run_tests.py                test orchestrator
│   ├── test_size_math.lua          unit tests for Lua math and validation
│   ├── test_main_integration.lua   integration tests for main.lua with UE4SS mocks
│   ├── test_native_hook.cpp        tests for the real DLL (13 scenarios)
│   ├── test_ue4ss_registration.cpp registration tests with a mock UE4SS.dll
│   └── mock_ue4ss.cpp              UE4SS.dll mock for ABI and registration tests
├── .gitattributes                  EOL policy (LF) and graphify merge driver
├── graphify-out/                   knowledge graph for the project (code navigation)
├── AUDIT_v2.txt                    current audit (static + live in-game test)
├── FULL_AUDIT.txt                  historical audit snapshot (superseded)
├── AUDIT.txt                       historical snapshot of the early audit
├── AUDIT_REVIEW.txt                historical snapshot of the interim review
├── thunderstore.toml               Thunderstore package config (tcli)
├── thunderstore/                   Thunderstore README, icon and publishing guide
├── MODLOG.md                       development and verification log
├── README.md                       Russian version (primary, authoritative)
├── README.en.md                    English translation
└── README.zh-CN.md                 Chinese translation (简体中文)
```

> **About `graphify-out\graph.json`.** `.gitattributes` sets `* text=auto eol=lf` and the `graphify` merge driver for the JSON graph. The driver itself is not included in the repository — it is configured only locally:
> `git config merge.graphify.name "graphify JSON merge"` and `git config merge.graphify.driver "graphify merge-driver %O %A %B"`. Without the driver git performs a regular text merge and leaves markers on a conflict (the file will not be silently corrupted, but the JSON will have to be merged manually) — this is a safe fallback, not an error.

---

## Versions and releases

- The current version is **v1.1.1** (v1.1.0: 57 findings of audit v2; v1.1.1: isolation of two game instances + crash-trail).
- Change history: [CHANGELOG.md](CHANGELOG.md).
- Ready-made builds: [GitHub Releases](https://github.com/Nirok85/SizeScoreMod/releases).
- Thunderstore: [goodteam/SizeScoreMod](https://thunderstore.io/c/meccha-chameleon/p/goodteam/SizeScoreMod/)
  — install through the mod manager; the package is under community review.
- **Minimal install package** — `SizeScoreMod-v1.1.1-minimal.zip` from the
  [v1.1.1-minimal release](https://github.com/Nirok85/SizeScoreMod/releases/tag/v1.1.1-minimal):
  it contains only what installation needs — the mod files, `Install-SizeScoreMod.ps1`,
  the license and a three-language `INSTALL.md`, with no audit reports or tests.
  Unpack it, close the game and run the installer; or copy the `Mod\SizeScoreMod` folder
  into `<Game>\Chameleon\Binaries\Win64\ue4ss\Mods\` manually.
- A separate mod ZIP without the installer and instructions — `SizeScoreMod-v1.1.1.zip`
  in the [v1.1.1 release](https://github.com/Nirok85/SizeScoreMod/releases/tag/v1.1.1).

---

## License

[MIT](LICENSE) © 2026 Nirok85

Not affiliated with the MECCHA CHAMELEON developers. Use at your own risk: the mod changes the point-scoring rules, play in private lobbies and warn your friends.

---

> This is the English translation of the Russian [README.md](README.md). If anything diverges, the Russian original is authoritative. Commands, paths and identifiers inside code blocks are unchanged; only the comments in them are translated.
