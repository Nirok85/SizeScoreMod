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

Install the mod on the **host**. It passes adjusted scores to the game's normal replication code. The policy allows private lobbies that permit mods and confirmed standalone worlds.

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

3. Start the game **through Steam** (a direct launch of `PenguinHotel-Win64-Shipping.exe` does not pass EOS authorization — see [Limitations and compatibility](#limitations-and-compatibility)), create a **private lobby**. The status badge in the top-left corner appears already **in the lobby, before the round starts** — `SizeScore: READY (lobby)`; in the preparation phase — `SizeScore: READY (N hiders)` or `Size x1.40  |  Ready (x1.40)` for the hider; if the policy forbids scaling — `SizeScore: OFF (<reason>)`. In the active round the badge changes to `SizeScore: ACTIVE (N hiders)` / `Size x1.50  |  Score x1.50`. The **F7** key toggles the mod on the fly.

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

In `GameMode=3`, bodies left behind when players switch to hunters or spectators use their selected `CurrentBodyClass`. Possessed survivors use their current body size.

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

> Native scaling requires a compatible ABI and `FileVersion 4.0.0.0`. The installer checks the version and proxy PE header offline. Game testing used build `30afe5ff`. [RE-UE4SS v4.0.0](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0)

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

The installer first checks that UE4SS v4 is really installed: `ue4ss\UE4SS.dll` exists, its `FileVersion` is in the `4.0.0.0` whitelist (the same one as in `native\SizeScoreHook.cpp`), a real PE proxy loader (`dwmapi.dll`, `winmm.dll` or `xinput1_3.dll`) is present next to it, and the game EXE is found in the target `GameDir`. The check is strictly offline: the installer prints `UE4SS offline checks passed …` and explicitly states that the actual in-game loading of UE4SS and the proxy was **NOT tested**. If the game is running, installation and uninstallation abort with a message — a loaded DLL cannot be replaced; the guard is scoped to the target `GameDir`, so a same-named game from another installation does not block the operation (the message prints the ignored PID and image path). Before any probe, move or delete, the installer validates that an existing `SizeScoreMod` tree belongs to the mod; an unrecognised folder is left untouched and the operation fails. The write-permission probe runs in a disposable temporary directory and never renames the live tree; when recovering from an interrupted update or an old probe (`*.SizeScoreMod.renamecheck.*`), the unambiguous installation is restored, while ambiguous/extra copies are preserved with their exact paths printed. Concurrent runs are serialised by the named mutex `Local\SizeScoreMod.Install` plus the cross-session lock file `<Mods>\.SizeScoreMod.install.lock` (`FileShare.None`, bounded retries; on a read-only directory a warning is printed and only the mutex remains). Then the freshness of `SizeScoreHook.dll` is verified: all three manifest hashes (`dll_sha256`, `source_sha256`, `build_script_sha256`) **and** both DLL-embedded fingerprints (`SIZESCORE_SOURCE_SHA256`, `SIZESCORE_BUILD_SCRIPT_SHA256`); if sources are present, a stale DLL is rebuilt automatically or the install fails under `-NoBuild`. The update is assembled into a temporary sibling folder, validated, preserves your `config.lua` and diagnostic snapshots from `runtime\` and `runtime\i_<token>\` (message `Preserved runtime diagnostics: N file(s)`), and then a transactional replacement with rollback is performed; every transaction move uses literal paths (directories with `[` `]` work). Automatic cleanup retires only the verified backup of the **current** transaction; independent and incomplete `.SizeScoreMod.backup.*` trees are preserved. If the previous update was interrupted, the mod folder is missing and a `.SizeScoreMod.backup.<guid>` backup remains, the installer (and `-Uninstall`) first restores the newest complete backup or aborts with `Nothing was deleted.` — only `.SizeScoreMod.staging.*` trees are disposable. The rollback is strict: if the tree could not be restored automatically, the installer prints the paths of the remaining backup/staging directories for manual cleanup (rather than swallowing the error).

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

### Option C — download from Thunderstore

Copy the archive's `mod` contents to `ue4ss\Mods\SizeScoreMod` using the manual steps above. The `Thunderstore-MecchaChameleon_UE4SS-1.0.0` dependency ships a DLL with no fixed FileVersion. For scaling, install RE-UE4SS v4.0.0 manually and launch through Steam. [SizeScoreMod on Thunderstore](https://thunderstore.io/c/meccha-chameleon/p/goodteam/SizeScoreMod/)

### Checking that the mod loaded

After starting the game, open `<Game>\Chameleon\Binaries\Win64\ue4ss\UE4SS.log` and find the lines:

```
[SizeScoreMod] SizeScoreMod v1.1.4 initialized (root=...).
[SizeScoreMod] Per-process instance runtime: token=1a2b3c4d dir=...\runtime\i_1a2b3c4d
[SizeScoreMod] Native ProcessLocalScriptFunction pre-hook armed (ue4ss=4.0.0.0, abi=ok, instance=...).
[SizeScoreMod] Policy state: allowed=true reason=private_lobby_allowed
```

`Policy state` is printed **only on a change** of state (and not every 250 ms), so the log usually contains several such lines per session. The exact `ue4ss=4.0.0.0` name in the hook-armed line is a useful sign: if a different version is there, the native hook will not arm (the `instance=...` field is the instance-directory token; older builds do not have it). The `Per-process instance runtime: token=…` line confirms that the DLL published `SIZESCORE_INSTANCE_TOKEN`/`SIZESCORE_INSTANCE_DIR` and that all IPC files of this process live in `runtime\i_<token>\`; if that line is absent while the log contains `single_instance_fallback`, Lua could not obtain the DLL's instance identity. It writes diagnostics to the shared `runtime\` directory and keeps native scaling off.

In the game itself the `SizeScore: ...` badge is visible already **in the lobby** (phase 0) — it indicates that the mod is loaded, which policy is active and what the multiplier is. If the UE4SS console is not enabled (it is disabled by default, see [HUD indicator, hotkey and console](#hud-indicator-hotkey-and-console)), the same data is available without reading the log in `<Mods>\SizeScoreMod\runtime\i_<token>\status.txt`, which the mod updates every ~2 seconds. Whether scaling is present in the round is visible from the `+N` popups.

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

1. **Stack parsing** — `OutParms` are taken from `FFrame` (or, when they are absent, `Locals` by the `FProperty::Offset_Internal` offset that the UE4SS `GetOffsetInternal` export resolves at configure time; offsets from the legacy `ps_offset=`/`pts_offset=` keys are accepted for compatibility but ignored): the parameters are matched strictly by the real `FProperty*` identifier (`PlayerStates` and `Points` via UE4SS `ForEachProperty` / `UStruct::FindProperty`). Without confirmed parameter identity the mod **refuses to modify (fail-closed)** and never guesses arrays "by position".
2. **Safety checks (fail-closed).** Before every memory access:
   - `RC::Unreal::IsInGameThread()` check (the UE4SS GameThread contract; if called from another thread, the hook disarms);
   - `VirtualQuery` as a check that pointers are readable/writable (not used as a synchronization primitive);
   - pointer canonicality and alignment of every `PlayerState*`;
   - the invariant `FFrame::Object == Context` and a check of the allowed point bounds (`0 .. 1_000_000`, protection against `int32_t` overflow and UB);
   - array bounds and protection of registration/parsing via SEH (`__try / __except`).

   If any single check fails — the return code is `FRAME_STATUS_*`, scaling for this call is skipped, and the failure counter goes into the statistics. `abi_ok` reflects the **current** ability to scale: a failed ABI re-check yields `abi_ok=0` without latching, and the mod keeps polling and recovers automatically. A negative ABI re-check invalidates the scaling permission **and** the verified parameter snapshot together (`enabled=0`, `param_types_ok=0`), so scaling cannot continue with a stale snapshot. A game restart is required only for a genuine ABI latch (`restart_required=1`/`restart_kind=abi`). `CmdDisable` is a terminal but **non-latching** revoke: it clears enabled, the lease and the verified snapshot; recovery is `CmdReenable` + a fresh config + roster, **without a game restart**. The data class (`restart_kind=data`) is non-terminal (`CmdReenable` and retries), and native-hook initialization is retried automatically with 1→30 s backoff. No "half-applied" points.
3. **Scaling in place.** Each point is multiplied by the hider-owner's multiplier; a cumulative carry of the fractional part is kept for each player (`rounding = "carry"`).
4. **Then the stock game takes over.** The already scaled numbers go into `LookState`, popups, sounds, trails, ranking and results. Nothing extra needs to be sent to clients.

**Native-side state machine (v1.1.3).** The scaling permission is a 6-second lease that every accepted `CmdConfigure`/`CmdSyncMultipliers`/`CmdWriteStats` refreshes. If Lua stops acknowledging state (crash, authority loss, scheduler failure), the native side stops scaling by itself after about 6 s (`lease_expired`, non-latching). `CmdReenable` clears the data quarantine, forces `enabled=0` and increments `reenable_count`. On a round-token change the native side clears the old roster and accumulated carry even for an empty roster; an unreadable multipliers file reports `mult_unreadable` and preserves state. `match_epoch` increments when the hooked context changes. `CmdCommitStatus` atomically replaces `status.txt` from `status.stage`.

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

| Reason (`sizescore status` / HUD / `runtime\i_<token>\status.txt`) | When it occurs |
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
| `session_unverified_offline` | there is no online session, but there is no positive `NM_Standalone` signal either (numeric `ENetMode 0`) — an unknown network mode with one player stays OFF by default |
| `public_lobby_blocked` | the lobby is public (`IsPrivate ~= true`) |
| `privacy_unknown_blocked` | the lobby privacy is not determined: `IsPrivate` is neither a boolean nor the exact text `true`/`false` |
| `lobby_no_mods` | mods are forbidden in the lobby settings |
| `search_tag_37_no_mods` | the session tag contains `SearchTag_37` ("no mods") |
| `session_tag_unknown_blocked` | the session tag could not be read (including an empty string) |
| `unverified_multiplayer_session` | a LAN/listen session without an online session, or an unknown network mode that cannot be proven to be single-player: privacy and tag cannot be verified |
| `player_count_unknown` | the number of players is unknown |
| `offline_solo_disallowed` | single player is forbidden by the config |
| `foreign_instance_config` | a file with a foreign `instance_id=` was supplied (for example a `config.cfg`/`multipliers.cfg`/`stats.txt` copied in manually); non-latching state |
| `native_config_write_failed` | Lua could not write `runtime\i_<token>\config.cfg`/`multipliers.cfg` for the native DLL (permissions/antivirus/lock) |
| `native_data_latch` | the native DLL has latched a series of data anomalies (not ABI) and temporarily stopped scaling; cleared by `CmdReenable` automatically, no game restart needed |
| `internal_error` | an error inside the Lua update loop (the mod disables itself safely); details — in `UE4SS.log` |
| `hook_never_matched` | the hook is registered but has never matched the target function `AddtoViewDatas(Server)` (usually after a game update — the mod safely does not scale); measured from a per-world/round baseline, so one successful round cannot hide a later loss; written to the log and `status.txt` |

You can play solo (`offline_local_authority`) and in a private lobby (`private_lobby_allowed`). The default offline path requires a **positive `NM_Standalone` signal** (numeric `ENetMode 0`): if the network mode is unknown and there is one player, the mod stays OFF until the signal appears; for trusted LAN only the explicit opt-in `allow_lan_without_session = true` remains. Privacy is accepted only as a boolean or the exact text `true`/`false`; an unknown value blocks (`privacy_unknown_blocked`). The allow decision for privacy/no-mods lives for 2 ticks and is re-evaluated on a settings reload. The session-settings check is cached for performance and forcibly reset when `GameState`, the number of players, the game phase/mode change; in the lobby and when forbidden the cache is refreshed every ~0.5 s (in an active round — every ~2.0 s).

### If the native DLL is unavailable

By default (`allow_degraded_fallback = false`) the mod **fully disables** scaling: better not to work at all than to show the player a `+30` popup while writing `+45` into the table.

If you explicitly enable `allow_degraded_fallback = true`, the mod switches to `DEGRADED (LookState only)` mode: the points in the table will be scaled by the Lua post-hook, but popups, sounds and trails remain vanilla (that very desync). This is a deliberate trade-off for those who care about the score first.

<details>
<summary>Technical details: structures and offsets</summary>

- `FFrame`: `Node` (+0x10), `Object` (+0x18), `Code` (+0x20), `Locals` (+0x28), `OutParms` (+0x80) — moved into named constants with a `static_assert` on the pointer size.
- The `RegisterProcessLocalScriptFunctionPreCallback` export is checked only by the **exact mangled name** of the `void(UObject*, FFrame&, void*)` signature, after verifying the `UE4SS.dll` version against the whitelist (`4.0.0.0`); prefix scanning is used only for diagnostics (`incompatible_pre_pls_export`) and never calls an unproven export. The registration itself is guarded by an SEH boundary.
- The `PlayerStates` and `Points` parameters are bound strictly by `FProperty*` (`outparam_mode=1`), resolved via Lua `ForEachProperty` or C++ `UStruct::FindProperty`. The `FProperty::Offset_Internal` offsets are resolved natively through the UE4SS `GetOffsetInternal` export in `CmdConfigure`; the legacy `ps_offset=`/`pts_offset=` keys from older `runtime\config.cfg` files are accepted for backward compatibility only and are never used as an offset source (diagnostic `offset_override_ignored`).
- `RuntimeConfig` is read under `SRWLOCK`, and all IPC files of the process (`config.cfg`, `multipliers.cfg`, `stats.txt`, `status.txt`, `status.stage`, `trail.txt`, `trail.prev.txt` and their `.tmp/.bak/.prev`) live in `<mod>\runtime\i_<token>\`; the token is 8 lowercase hex digits deterministically derived from the PID and the process creation time. `config.cfg` and `multipliers.cfg` must carry a matching `instance_id=`, otherwise the non-latching `foreign_config_instance` is reported and the permission is reset; `stats.txt` is written through the per-process `stats.<pid>.tmp`, starts with `instance_id=` as its first key, and its key set is extended (`hunter_fn`, `match_epoch`, `reenable_count`, `lease_expired`, `roster_rows`). The files are written atomically, contain monotonic generation counters (`config_gen`, `mult_gen`, `stats_seq`) and an FNV-1a checksum (`checksum`). The `checksum` rule is identical in Lua and C++: FNV-1a-32 (basis `2166136261`, prime `16777619`); one trailing CR and trailing spaces/TABs are stripped from each line; empty lines, `#` comments and the `checksum=` line are skipped; the remaining bytes are hashed, then one `\n` is hashed.
- The DLL embeds `build_stamp=hash-based` (a deterministic stamp instead of `__TIMESTAMP__`), `SIZESCORE_MOD_VERSION`, `SIZESCORE_SOURCE_SHA256` (the authoritative SHA-256 of the source contents) and `SIZESCORE_BUILD_SCRIPT_SHA256` (SHA-256 of `native/build.bat`); the installer, `thunderstore/publish.ps1` and the tests compare them against the `SizeScoreHook.sha256` manifest — all three hashes are verified (`dll_sha256`, `source_sha256`, `build_script_sha256`) and both DLL-embedded fingerprints are required. The text-hash normalisation is identical everywhere: the file is read as UTF-8 with the BOM stripped, CRLF/CR → LF, and SHA-256 is computed over UTF-8.
- Lua policy and resilience (v1.1.3). The roster checks current possession via `GetPawn`, `PawnPrivate` or the owning controller. On UE4SS v4, body and phase changes are coalesced in a game-thread refresh. the size map is rebuilt per `GameState`; the hook retry budget renews on world/config/asset changes; hotkey binding is retried independently of console command registration; scheduler errors are captured and fail closed (bounded revoke); `hook_never_matched` is compared against a per-world/round baseline, so one successful round cannot hide a later loss; IPC decimals use a dot regardless of the locale; duplicate normalized config aliases are rejected with a diagnostic naming both keys.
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

Config reload is transactional: `sizescore reload` applies a new `config.lua` only when it is fully valid, otherwise it keeps the last valid settings and prints the exact error; an invalid user config at startup leaves the mod OFF (`config_load_failed`) until it is fixed and reloaded. Duplicate normalized aliases (for example `0.5` and `0.50` in `size_overrides`) are rejected deterministically with a diagnostic naming both keys; small explicit multiplier changes (for example `0.50`→`0.52`) are applied immediately on reload.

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

The badge is visible only to the host, but now it is shown **both in the lobby (phase 0)** and in the match. In an active round it shows the last multiplier **acknowledged** by the native side, and if a new one is proposed but not yet acknowledged, `(pending)` is appended. Exact texts:

| Badge | Meaning |
|---|---|
| `SizeScore: READY (lobby)` | lobby (phase 0) — the mod is loaded and waiting for the start; the badge is now visible here too |
| `SizeScore: READY (N hiders)` | preparation phase (1), the mod is ready; `N` — the number of hiders |
| `Size x1.40  \|  Ready (x1.40)` | preparation phase (1), you are hiding yourself: your size and multiplier (in the format `Size x%.2f  \|  Ready (x%.2f)`, **two spaces** around `\|`) |
| `SizeScore: ACTIVE (N hiders)` | active round (phase 2), everything works |
| `Size x1.50  \|  Score x1.50` | active round, you are hiding yourself (exact format `Size x%.2f  \|  Score x%.2f`, **two spaces** around `\|`; `%.2f` = two decimal places, therefore `Size x1.50`, `Size x0.50`, `Size x1.70`) |
| `Size x1.50  \|  Score x1.50 (pending)` | active round: a new multiplier is proposed, but the native side still applies the last acknowledged one — the badge does not run ahead |
| `SizeScore: IDLE (<reason>)` | outside the active phase/unknown mode; the parentheses contain the reason from the policy table |
| `SizeScore: OFF (<reason>)` | scaling is forbidden by policy (the reason is from the table above) |
| `SizeScore: OFF (native_disarmed)` | the native DLL is registered but scaling is currently unavailable (`abi_ok=0`): on a soft failure without a latch the mod keeps polling and recovers by itself; a restart is needed only for a genuine ABI latch (`restart_required=1`/`restart_kind=abi`). After `CmdDisable` the permission is restored by `CmdReenable` + a fresh config/roster, without a game restart |
| `SizeScore: DEGRADED (LookState only)` | the DLL is unavailable, the limited mode is active |
| `SizeScore: ROUND END` | the end of the round |

The color of the lines with a size: **green** when the multiplier is `< 0.99` (small — fewer points), **orange** at `> 1.01` (large — more points), neutral in the range `0.99…1.01`. The badge itself, for a host who is not hiding, is light blue/grey depending on the state.

**Hotkey:** `F7` — enable/disable on the fly (in the log: `Runtime scaling toggled`). Changed via `hotkey_toggle` (use `false`, not `nil`, to disable). On `sizescore reload` the old callback immediately stops firing, and the new key is bound if it is free (full key unregistration in UE4SS v4 happens on a game restart). Hotkey binding is retried independently of console command registration.

### `runtime\status.txt` — diagnostics without the console

The mod, once every ~2 seconds (and immediately when the reason changes), publishes `<Mods>\SizeScoreMod\runtime\i_<token>\status.txt` (each game process has its own directory; the legacy `runtime\` directory is used if Lua could not obtain the DLL's instance identity — diagnostic `single_instance_fallback`). Publication goes through `status.stage` and the native `CmdCommitStatus` (`MoveFileExW` replacing with write-through) with a read-back; if the export is unavailable — `tmp`+rename with `.bak`. A failed publication is non-latching (`status_commit_failed`): it is retried at the first opportunity and the previous valid file stays recoverable. The format is `key=value` lines with ASCII keys and sanitized values; decimals use a dot regardless of the locale. The current key set: `version=1.1.3` comes first, then `seq`, `mode`, `allowed`, `reason`, `phase`, `game_mode`, `players`, `active`, `desired_active`, `native_hook`, `abi_ok`, `restart_kind`, `target_matches`, `sync_fail_count`, `hiders`, `last_sync_status`, `hook_never_matched`, `variables_indexed`, `instance_id`, `instance_ready`, `instance_isolated`, `lease_refresh_tick`, `roster_read`, `reenable_count`, `commit_failures`, as well as `hider=<PlayerState>|size=<%.2f>|mult=<%.2f>` lines (one per hider). `variables_indexed=0` means the class-size map could not be indexed, so sizes then come only from the class name/geometry; `instance_id=legacy` means the process runs without isolation. You can open the file in Notepad while the game is running; it fully replaces `sizescore status` when the UE4SS console is disabled. If the file did not appear — the mod did not load or did not reach `sync_state` (look at `UE4SS.log`). Non-latching native statuses (`last_sync_status`/`last_warn_status`): `no_instance` (a command ran before the instance directory was ready), `lease_expired` (Lua stopped refreshing the 6-second lease — the native side stopped scaling and recovers after a fresh config), `reenabled` (`CmdReenable` completed), `disabled` (`CmdDisable` cleared the permission), `mult_unreadable` (the multipliers file could not be read — state preserved), `foreign_config_instance` (a foreign `instance_id=`); none of them requires a game restart. Old top-level `runtime\*.txt` files from previous versions are harmless and can be deleted.

### UE4SS console: it is disabled by default

In a stock UE4SS installation the console is **disabled**: in `...\Win64\ue4ss\UE4SS-settings.ini` the defaults are `ConsoleEnabled = 0` and `GuiConsoleEnabled = 0`, and in `...\Win64\ue4ss\Mods\mods.txt` — `ConsoleEnablerMod : 0`. While the console is disabled, the `sizescore ...` commands are unavailable (there are no errors in `UE4SS.log` — this is expected). You can enable it in one of the following ways:

1. **GUI console (recommended):** in `UE4SS-settings.ini` (the keys are in the `[General]` section; if the layout is different — find them by name) set `GuiConsoleEnabled = 1` and `GuiConsoleVisible = 1`; if necessary also `ConsoleEnabled = 1`.
2. **ConsoleEnablerMod:** in `ue4ss\Mods\mods.txt` replace `ConsoleEnablerMod : 0` with `ConsoleEnablerMod : 1`.
3. Restart the game; the console open key is set in `UE4SS-settings.ini` (`ConsoleKey`, default `` ` ``/`~` — depends on the version and layout).

Without the console, use `runtime\i_<token>\status.txt` (above) and the HUD — this is enough for regular diagnostics.

### `runtime\trail.txt` — the trail of the last tick (for crash analysis)

If the game **crashed**, the trail of the previous process lives in its own directory `<Mods>\SizeScoreMod\runtime\i_<token>\trail.txt` — `i_*` directories stay on disk, so use the newest one by modification time (in legacy mode the trails live in `runtime\trail.txt`, and on the next launch the file is rotated to `runtime\trail.prev.txt`). The trail contains `stage` (`sync_start` / `survivors` / `native_push` / `sync_end` / `degraded_lookstate`), `phase`, `players`, `policy`, `native`, `restart_kind`, `instance_id` and a `writes` counter. Trail writes are coalesced (at most ~2 tiny writes per tick), and a checkpoint is written before risky operations (pawn/survivor access, native IPC). From the `stage`+`phase` pair you can see at which step the process died (`UE4SS.log` is reset on launch, so this is the only surviving trail). If you report a crash — attach `trail.txt` (or `trail.prev.txt` in legacy mode), `status.txt` from the same directory and the crash time.

Commands (executed on the host if the console is enabled):

```
sizescore status    # mode, policy, sizes and multipliers of the hiders + a bounded stats.txt summary (first ~20 lines, "(N more lines not shown)" and the file path)
sizescore toggle    # on/off
sizescore reload    # re-read config.lua and the hotkey without restarting the game and retry native-hook initialization immediately (automatic 1→30 s backoff retries run without the console; a game restart is needed only for a genuine latch or after CmdDisable)
sizescore reset     # reset the counters and the accumulated fractional remainders
```

---

## If something doesn't work

First look at `runtime\i_<token>\status.txt` (or `sizescore status`, if the console is enabled) — it immediately shows the mode and the reason. The HUD in the lobby also shows the state.

| Symptom | Cause | What to do |
|---|---|---|
| No badge, vanilla points | the mod did not load | check `enabled.txt` next to `Scripts\`, look for `SizeScoreMod initialized` in `UE4SS.log`; make sure the installer printed `UE4SS offline checks passed` (it verifies the layout offline and explicitly does not claim that in-game loading of UE4SS was tested) |
| `SizeScore: OFF (public_lobby_blocked)` | the lobby is public | create a **private** lobby |
| `SizeScore: OFF (search_tag_37_no_mods)` / `lobby_no_mods` | mods are forbidden in the lobby | enable mods in the lobby settings |
| `SizeScore: OFF (not_authority)` | you are not the host | the mod is needed only on the host; a client does not require it |
| `SizeScore: OFF (unverified_multiplayer_session)` | a LAN/listen session without an online session, or an unknown network mode that cannot be proven to be single-player | for trusted LAN: `allow_lan_without_session = true`, or play through an online session |
| `SizeScore: OFF (no_subsystem)` / `settings_missing` / `settings_iter_failed` / `settings_empty` / `get_value_failed` / `read_error` | the session settings cannot be read (including after a game update) | check the game/UE4SS version and update the mod if needed; details — in `UE4SS.log` |
| `SizeScore: OFF (session_unverified_offline)` | there is no online session, but there is no positive `NM_Standalone` signal either — "offline" is not confirmed | wait a couple of seconds; if it does not clear — look at `UE4SS.log` (the session may be created/recreated; in a session game with one player the network mode may become known later) |
| `SizeScore: OFF (session_inspect_failed)` | outdated generic session-reading reason | the same; newer builds print a specific reason (see the row above) |
| `SizeScore: OFF (foreign_instance_config)` | a file with a foreign `instance_id=` was supplied (for example copied manually between installations/processes) | delete the supplied file; the state is non-terminal — the mod resumes scaling by itself as soon as the native side accepts this instance's files (no restart required) |
| `SizeScore: OFF (native_config_write_failed)` | Lua cannot write files into `runtime\i_<token>\` | close the game, check permissions on the mod folder and the antivirus; run PowerShell as administrator and reinstall the mod |
| `lease_expired` in `stats.txt`/`UE4SS.log` (`lease_expired=1`) | Lua stopped acknowledging the 6-second native lease (scheduler failure, authority loss) | non-latching state: the native side stopped scaling by itself, the mod recovers after a fresh config (no restart needed) |
| `SizeScore: OFF (mult_unreadable)` | the native side could not read `multipliers.cfg` (file corrupted/unavailable) | non-latching state preserved; the file is rewritten on the next synchronization; if it keeps failing — check permissions/antivirus |
| `SizeScore: OFF (instance_not_ready)` | the native DLL has not yet confirmed the instance directory `runtime\i_<token>\` | wait a couple of seconds; if it is stuck — `sizescore reload` and check `UE4SS.log` for `single_instance_fallback` |
| `status_commit_failed` in `stats.txt`/`UE4SS.log` | `status.txt` could not be published atomically (permissions/lock) | non-latching, publication is retried; check permissions on the instance directory and the antivirus |
| `hook_never_matched` in `status.txt` / `UE4SS.log` | the hook is armed, but the `AddtoViewDatas(Server)` target did not match (usually after a game update) | fail-closed safe behavior; the HUD keeps showing the normal state; check the game version and wait for a mod update |
| `SizeScore: DEGRADED (LookState only)` | `SizeScoreHook.dll` did not load | check that `bin\SizeScoreHook.dll` is in place and not blocked by the antivirus; look at `UE4SS.log` for `abi_ok=0`; initialization is retried automatically with backoff up to ~30 s (`sizescore reload` forces a retry) |
| The mod worked, then stopped | the game updated and the ABI changed, or a transient ABI/data failure | if `stats.txt`/`status.txt` shows `restart_required=1` or `restart_kind=abi`, this is a genuine ABI latch: restart the game and wait for a mod update; otherwise the mod keeps re-checking and recovers by itself |
| `+N` popups do not match the points table | `DEGRADED` is enabled or your config changes points after the fact | disable `allow_degraded_fallback`, remove third-party point mods |
| The points are "wrong" | the multiplier is calculated from the size | look at `sizescore status` / `runtime\i_<token>\status.txt` (there are `size` and `mult` for each player) or `runtime\i_<token>\stats.txt` |
| Game crashes (for example, when selecting the x1.4 body) | a hard crash inside UE4SS at the junction of character change/respawn; a trail is needed to find the culprit | after a crash do NOT restart the game immediately: first copy `runtime\i_<token>\trail.txt` and `runtime\i_<token>\status.txt` (the newest `i_*` directory), then start the game; in legacy mode the previous trail is rotated to `runtime\trail.prev.txt`; send both files and the crash time |
| The game does not start, a window `Failed due to invalid or missing authentication token` | `PenguinHotel-Win64-Shipping.exe` was launched directly, bypassing Steam | **launch the game only through Steam** (or `steam.exe -applaunch 4704690`); a direct launch breaks EOS authorization |
| `sizescore ...` does not work, the console does not open | in UE4SS by default `ConsoleEnabled=0`/`GuiConsoleEnabled=0` and `ConsoleEnablerMod : 0` | enable the console (see [HUD indicator, hotkey and console](#hud-indicator-hotkey-and-console)) or use `runtime\i_<token>\status.txt` |

Useful files:

- `ue4ss\UE4SS.log` — the log of mod loading and operation (`Policy state`, `pre-hook armed`, `Per-process instance runtime` lines, Lua/ABI errors);
- `<Mods>\SizeScoreMod\runtime\i_<token>\status.txt` — a brief status without the console: `version` (first), `seq`, `mode`, `allowed`, `reason`, `phase`, `game_mode`, `players`, `active`, `desired_active`, `native_hook`, `abi_ok`, `restart_kind`, `target_matches`, `sync_fail_count`, `hiders`, `last_sync_status`, `hook_never_matched`, `variables_indexed`, `instance_id`, `instance_ready`, `instance_isolated`, `lease_refresh_tick`, `roster_read`, `reenable_count`, `commit_failures` and `hider=...|size=...|mult=...` lines; updated every ~2 s;
- `<Mods>\SizeScoreMod\runtime\i_<token>\stats.txt` — native hook statistics in `key=value` format. **The set of keys depends on the DLL version** (a missing field is not an error). Main keys: `instance_id` (first), `version`, `hunter_fn`, `stats_seq`, `config_gen`, `mult_gen`, `last_cmd_status`, `last_status_commit`, `hook_registered`, `abi_ok`, `abi_errors`, `abi_status`, `restart_required`, `restart_kind`, `game_thread_guard`, `ue4ss_version`, `build_stamp`, `source_sha256`, `build_script_sha256`, `toolset`, `enabled`, `round_token`, `sync_gen`, `outparam_mode`, `param_types_ok`, `param_sizes`, `target_matches`, `target_skips`, `match_epoch`, `reenable_count`, `lease_expired`, `last_skip_status`, `warn_count`, `last_warn_status` (including the non-latching `offset_override_ignored`, `outparm_scan_limit`, `mult_empty_roster`, `config_gen_stale`, `mult_gen_stale`, `locale_unavailable`, `mult_param_types_pending`, `mult_duplicate_row`), `entry_misses`, `last_miss_status`, `total_events`, `total_base`, `total_scaled`, `roster_rows`, `entries`, `checksum`, as well as `entry=...` lines (size/multiplier/carry per player) and `event=...` lines (the latest awards);
- `sizescore reset` — if the points are "stuck" between rounds.

---

## Limitations and compatibility

- **Host only.** Clients do not need the mod: the server calculates the points, replication is vanilla.
- **Do not combine with other mods that also change look points** — you will get double scaling.
- **Tied to the engine version.** The pre-hook validates the ABI; when a game update changes `FFrame`/the function signature, the mod safely disables itself (`abi_ok=0`) instead of corrupting points, and a genuine ABI latch requires a game restart and a mod update.
- **Two game instances are isolated.** Since v1.1.3 each process writes to its own `runtime\i_<token>\`; concurrently running game copies no longer overwrite each other's files or acknowledgement state. Top-level `runtime\*.txt` files left over from previous versions are harmless.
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

`-Uninstall` does not delete user settings or foreign directories silently:

1. validates `-GameDir` (or auto-detection) and that the target really is a SizeScoreMod installation (`bin\SizeScoreHook.dll` + `Scripts\main.lua`) — otherwise nothing is deleted, and a wrong `-GameDir` exits with a non-zero code (`Nothing was deleted.`);
2. checks that the game is not running;
3. if the mod folder is missing but a `.SizeScoreMod.backup.<guid>` transaction backup from an interrupted update remains, restores the **newest complete** backup (including the user's `config.lua`) or aborts with `Nothing was deleted.`; a backup is never deleted silently — only `.SizeScoreMod.staging.*` is disposable;
4. if `Scripts\config.lua` **differs from the shipped template** (that is, you edited it), copies it to `<Mods>\SizeScoreMod.config.lua.bak` and **prints the full backup path**; a previous such backup is not overwritten but rotated with a timestamp; if the file matches the template, no backup is created (a message is printed about that too), and with `-KeepConfig:$false` the backup is deliberately not created (a warning is printed);
5. deletes the mod folder together with `runtime\` (including `runtime\i_*\` directories) and reports how many diagnostic files (`stats.txt`, `config.cfg`, `multipliers.cfg`) were deleted;
6. keeps the remaining `.SizeScoreMod.backup.*` directories (they may be the only copy of an installation) and removes `.SizeScoreMod.staging.*`; if something could not be deleted — prints the paths for manual cleanup and exits with an error.

To restore the settings after reinstallation: copy `<Mods>\SizeScoreMod.config.lua.bak` to `<Mods>\SizeScoreMod\Scripts\config.lua`.

You can also remove it manually — but then no `config.lua` backup is created:

```
<Game>\Chameleon\Binaries\Win64\ue4ss\Mods\SizeScoreMod\
```

The mod itself writes only inside its own folder (`runtime\i_<token>\`). The installer additionally uses `%TEMP%` (a temporary copy of `config.lua`) and the `Mods\.SizeScoreMod.backup.*` / `.SizeScoreMod.staging.*` transaction directories in the mods folder: on success they are deleted, after an interruption they are recovered or preserved for manual cleanup.

---

## Building from source and tests

### Native DLL

```powershell
.\native\build.bat
```

The script finds MSVC itself: first `cl.exe` in PATH, then `vswhere`, then the standard Visual Studio **2019 / 2022 / 2026** paths (including the `18` and `2026` directories, `vcvars64.bat`). The build goes through a unique staging directory under `native\build`: `SizeScoreHook.cpp` is compiled (`/O2 /W4 /MD /LD`, plus `/Zi /guard:cf /Brepro` and `/DEBUG` for the PDB), then the DLL and the `Mod\SizeScoreMod\bin\SizeScoreHook.sha256` manifest (three hashes: the DLL, the normalised source and `native/build.bat`) are checked for consistency and embedded markers, and both files are committed **atomically with rollback**; the previous verified pair is kept in `native\build\previous`. Builds and packaging are serialised by the cross-session lock file `native\build\.scorescore-build.lock` (timeout `SIZESCORE_LOCK_TIMEOUT_SEC`, default 120 s). The PDB and `.ilk` never end up in `bin\`. `native\build.bat` remains the single build command; `SIZESCORE_MOD_VERSION` in it is the single version source, and the bump procedure is documented in [thunderstore/PUBLISHING.md](thunderstore/PUBLISHING.md).

Requires "Desktop development with C++" (MSVC x64). If VS is not installed — you can install **Build Tools** only.

### Tests

**Requirements:** Windows 10/11, **Windows PowerShell 5.1** (`powershell.exe`), **MSVC x64** (Visual Studio 2019/2022/2026 or Build Tools with "Desktop development with C++"), Python 3.8+ with the `lupa` package and `tcli` (`dotnet tool install --global tcli`) for the release packaging gate. Without Windows/PowerShell/MSVC/lupa the run never turns silently "green" — it fails with an explicit message. Only explicitly marked environment gates are skipped (the German locale for the L2 test and an unset game directory); a successful run with them prints `PASSED WITH N OPTIONAL GATE(S) SKIPPED: ...` and exits with code `0`. If a required release-gate tool (`tcli` or `cl.exe`) is unavailable, the gate becomes a `FATAL GATE SKIP` and the run exits with code `2` (not release-grade), instead of silently green.

```powershell
pip install -r .\tests\requirements.txt
python .\tests\run_tests.py
python .\tests\run_tests.py --game-dir "C:\Program Files (x86)\Steam\steamapps\common\MECCHA CHAMELEON"
```

Exit codes: `0` — a clean run (including runs with only OPTIONAL gates skipped); `2` — the results are **not release-grade** (a mandatory gate could not run, e.g. `--game-dir` is set but `UE4SS.dll` is missing or lacks the required exports, the release packaging gate could not start without `tcli`/`cl.exe` — `FATAL GATE SKIP` — or there are downgrade warnings); `3` — `--allow-stale-dll` was used and the checked DLL is stale (the installer scenarios do not run in this mode). A stale DLL/manifest is a **hard failure** by default; the `SIZESCORE_ALLOW_STALE_DLL` variable no longer works — use the `--allow-stale-dll` flag.

What is checked:

| Block | Contents |
|---|---|
| Lua math (`tests\test_size_math.lua`) | 220 checks (the count is asserted exactly): size parsing (without false positives on the version), config schema validation (including duplicate normalized aliases), the canonical FNV-1a (golden vector, identical to C++), `size_overrides` priorities, rounding modes, `carry`, lobby policy with the mandatory `NM_Standalone` signal, `IsPrivate` parsing |
| `main.lua` integration (`tests\test_main_integration.lua`) | 349 checks (the count is asserted exactly) over isolated mod-tree copies: hook lifecycle and retries, world and HUD changes (`%.2f`, `(pending)`), instance directory and `single_instance_fallback`, transactional reload, session cache, `PlayerState` reconciliation, `sizescore reload` / key changes, checking for `WriteStats` failure / a stale `stats.txt`, lease / `CmdReenable`, degraded mode; the fixture covers the **real shape of the session settings** — a regular Lua table without `:ForEach` (AUDIT_v2 C1/L20) — executably, without `SKIP` |
| Syntax and config | syntax check of all `*.lua` (via `lupa`) and the full `config_defaults.lua` schema |
| Native code (`tests\test_native_hook.cpp`) | 39 in-process scenarios + ABI/PE checks of the production `SizeScoreHook.dll`: the real DLL, per-process instance identity, extra/reordered `OutParms`, protection against UB/`INT32_MAX`, IPC/checksum errors, the lease and `CmdCommitStatus`, `CmdDisable`/`CmdReenable`, `mult_unreadable`, a multithreaded stress test; the scenario count is asserted **exactly** (`NATIVE SCENARIO COUNT OK (39 == 39)`) |
| UE4SS registration (`tests\test_ue4ss_registration.cpp`) | 5 mock builds of `UE4SS.dll`, the mode set is asserted exactly (`{1,2,3,4,5}`): valid 4.0.0.0 + `FindProperty` + `IsInGameThread`, wrong version 5.0.0.0, incompatible prefix export, SEH during registration and a missing `IsInGameThread` export (fail-closed, M7) |
| The real `UE4SS.dll` (PE exports) | If a game directory is configured (`--game-dir` or `SIZESCORE_GAME_DIR`), the exact mangled exports are checked and the gate becomes mandatory (no `UE4SS.dll` or no exports → exit code `2`). Without a directory, `SKIP: game directory not configured ...` is printed as an OPTIONAL gate. Arbitrary Steam/dev paths are no longer scanned |
| Installer (`Install-SizeScoreMod.ps1`) | 31 scenarios in temporary directories (the count is asserted exactly): installation with the offline UE4SS check (EXE + PE proxy + `FileVersion`) and a disposable write probe, ownership validation before any probe/move/delete, update preserving `config.lua`, refusal on a stale DLL (`-NoBuild`), rollback of the whole tree on a replacement failure (proven mid-swap), `-Uninstall` with a `config.lua` backup and path printing, `-KeepConfig:$false`, config = template, CRIT-1 transaction-backup recovery/refusal, legacy `.SizeScoreMod.renamecheck.*` recovery with printed paths, the cross-session lock file, the running-game guard scoped to the target `GameDir` (a same-named game from another installation does not block), retiring only the verified backup of the current transaction, refusal without `UE4SS.dll`/with version `5.0.0.0`/without a proxy, **a real auto-rebuild** of a stale DLL, refusal when "the source changed but the DLL and manifest agree" under `-NoBuild` |
| DLL freshness (hard gate by default) | SHA-256 of `SizeScoreHook.cpp` (UTF-8 without BOM, CRLF→LF normalisation), SHA-256 of `native/build.bat` and the DLL-embedded fingerprints `SIZESCORE_SOURCE_SHA256`/`SIZESCORE_BUILD_SCRIPT_SHA256`/`SIZESCORE_MOD_VERSION` are compared against the DLL and `SizeScoreHook.sha256`; any mismatch is an error. `--allow-stale-dll` downgrades the gate to a warning, prints a `NOT RELEASE-GRADE` banner and exits with code `3` |
| Release packaging (`tests\release_checks.py`) | 169 checks: the package is built from an explicit release whitelist (the template `Scripts\config.lua` is included; `runtime\`, local scripts and build byproducts are excluded), the ZIP inventory is validated against the whitelist before upload, `publish.ps1` modes (`-Check`/`-Build`/`-CheckAccount`), icon/README/TOML, the single version source, staging/atomic commit of the DLL+manifest pair with a `previous` copy and the cross-session build lock; prints `RELEASE CHECKS PASSED (n)` |
| Timeouts | Every child process (`build.bat`, test `.exe`s, PowerShell, `vcvars`) has a `timeout` (120 s for ordinary ones, 300 s for builds/tests); on a hang a partial stdout/stderr is printed and the run fails instead of hanging |

Expected output on a clean run (the numbers are fixed and asserted exactly):

```
VERSION CONSISTENCY OK (1.1.4; size_math.lua, thunderstore.toml, native/build.bat, DLL-embedded marker, CHANGELOG heading, tests)
...
LUA UNIT GOLDEN CHECKSUM: <hash> (expected <hash>)
LUA UNIT TESTS PASSED (golden vectors)
SizeMath checks=220 failures=0
LUA UNIT CHECK COUNT OK (220 == 220)
MainIntegration checks=349 failures=0
LUA INTEGRATION CHECK COUNT OK (349 == 349)
Native hook C++ checks PASSED (39 in-process scenarios + production DLL ABI checks)
NATIVE SCENARIO COUNT OK (39 == 39)
UE4SS registration C++ checks PASSED (5 modes; exact set [1, 2, 3, 4, 5])
REAL UE4SS.dll PE EXPORTS OK (...)
DLL source, build-script, manifest & embedded-fingerprint gate OK (...)
INSTALLER TESTS PASSED (31 == 31 scenarios)
RELEASE CHECKS PASSED (169)
RELEASE PACKAGING CHECKS PASSED
ALL PYTHON, LUA, INSTALLER, NATIVE C++ AND RELEASE-PACKAGING TESTS PASSED
```

Useful options for local diagnostics: `--game-dir <path>` / `SIZESCORE_GAME_DIR` (where to look for the real `UE4SS.dll`) and `--allow-stale-dll` (deliberately accept a stale DLL; the result is marked as not release-grade, exit code `3`). The full list — `python .\tests\run_tests.py --help`.

Additionally the repository contains [AUDIT_1.1.4_RU.txt](AUDIT_1.1.4_RU.txt) and [AUDIT_1.1.4_REMEDIATION_EN.md](AUDIT_1.1.4_REMEDIATION_EN.md) (the current audit: 22 findings, all closed in v1.1.4), [PROJECT_AUDIT.txt](PROJECT_AUDIT.txt) (the previous audit: 37 findings, closed in v1.1.3), the historical [AUDIT_v3.txt](AUDIT_v3.txt) (66 findings, closed in v1.1.2), [AUDIT_v2.txt](AUDIT_v2.txt) and [FULL_AUDIT.txt](FULL_AUDIT.txt) — **historical snapshots** (their statements refer to the code before remediation), the historical reports [AUDIT.txt](AUDIT.txt) / [AUDIT_REVIEW.txt](AUDIT_REVIEW.txt) and [MODLOG.md](MODLOG.md) (the log of development, fixes and checks).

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
│       (runtime\i_<token>\ is created on first process launch: status.txt, stats.txt, config.cfg, multipliers.cfg, trail.txt)
├── native/
│   ├── SizeScoreHook.cpp           pre-hook source
│   └── build.bat                   builds the DLL and manifest via MSVC (staging + atomic commit)
├── tests/
│   ├── run_tests.py                test orchestrator
│   ├── release_checks.py           release packaging/build gate
│   ├── test_size_math.lua          unit tests for Lua math and validation
│   ├── test_main_integration.lua   integration tests for main.lua with UE4SS mocks
│   ├── test_native_hook.cpp        tests for the real DLL (39 scenarios)
│   ├── test_ue4ss_registration.cpp registration tests with a mock UE4SS.dll
│   └── mock_ue4ss.cpp              UE4SS.dll mock for ABI and registration tests
├── .gitattributes                  EOL policy (LF) and graphify merge driver
├── graphify-out/                   knowledge graph for the project (code navigation)
├── AUDIT_1.1.4_RU.txt              current audit (22 findings, closed in v1.1.4)
├── AUDIT_1.1.4_REMEDIATION_EN.md   per-finding status for v1.1.4
├── PROJECT_AUDIT.txt               previous audit (37 findings, closed in v1.1.3)
├── AUDIT_v3.txt                    previous audit (66 findings, closed in v1.1.2)
├── AUDIT_v2.txt                    previous audit (history)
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

- The current version is **v1.1.4** (v1.1.0: 57 findings of audit v2; v1.1.1: isolation of two game instances + crash-trail; v1.1.2: all 66 findings of audit v3; v1.1.3: all 37 findings of PROJECT_AUDIT; v1.1.4: all 22 findings of the repeat audit AUDIT_1.1.4).
- The single version source is `SIZESCORE_MOD_VERSION` in `native\build.bat`; `versionNumber` in `thunderstore.toml`, `M.VERSION` in `Mod/SizeScoreMod/Scripts/size_math.lua`, the newest release heading in `CHANGELOG.md`, `EXPECTED_VERSION` in `tests/run_tests.py` and the DLL-embedded `SIZESCORE_MOD_VERSION` marker must all match it. The build, release scripts and tests verify the whole set; `thunderstore/publish.ps1` refuses to publish the package on any mismatch, stale DLL/manifest, or hash/fingerprint mismatch. The bump procedure is documented in [thunderstore/PUBLISHING.md](thunderstore/PUBLISHING.md).
- The Thunderstore package is built from an explicit release whitelist (the template `Scripts\config.lua` included; `runtime\`, local scripts and build byproducts excluded), and the ZIP inventory is validated against the whitelist before upload; `thunderstore/publish.ps1` supports `-Check` (local-only build + validation, no token/network/upload and no repository writes), `-Build` (the same plus keeping the validated ZIP), `-CheckAccount` (account check only) and the default mode (local checks + account + publish) — see [thunderstore/PUBLISHING.md](thunderstore/PUBLISHING.md).
- Change history: [CHANGELOG.md](CHANGELOG.md).
- Ready-made builds: [GitHub Releases](https://github.com/Nirok85/SizeScoreMod/releases).
- Thunderstore: [goodteam/SizeScoreMod](https://thunderstore.io/c/meccha-chameleon/p/goodteam/SizeScoreMod/)
  — archive for manual installation with RE-UE4SS v4.0.0.
- **Minimal install package** — `SizeScoreMod-<version>-minimal.zip` from the
  [newest release](https://github.com/Nirok85/SizeScoreMod/releases):
  It contains the mod, `Install-SizeScoreMod.ps1`, the license, a three-language `INSTALL.md`
  and the two `native/` files required to verify DLL fingerprints.
  Unpack it, close the game and run the installer; or copy the `Mod\SizeScoreMod` folder
  into `<Game>\Chameleon\Binaries\Win64\ue4ss\Mods\` manually.
- A separate mod ZIP without the installer and instructions — `SizeScoreMod-<version>.zip`
  in the [newest release](https://github.com/Nirok85/SizeScoreMod/releases).

---

## License

[MIT](LICENSE) © 2026 Nirok85

Not affiliated with the MECCHA CHAMELEON developers. Use at your own risk: the mod changes the point-scoring rules, play in private lobbies and warn your friends.

---

> This is the English translation of the Russian [README.md](README.md). If anything diverges, the Russian original is authoritative. Commands, paths and identifiers inside code blocks are unchanged; only the comments in them are translated.
