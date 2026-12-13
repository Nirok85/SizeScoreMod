# SizeScoreMod

Watch points scale with the hider's body size. In vanilla MECCHA CHAMELEON the hunter gets a
fixed number of points for watching a hider — a cat-sized cube and a half-map giant are worth
the same. This mod makes the award proportional to the target's size: **being small is a
disadvantage, being large is an advantage.**

```
size 0.5  ->  x0.5   +45 -> +22, +23
size 1.0  ->  x1.0   +45 -> +45
size 1.4  ->  x1.4   +45 -> +63
size 1.5  ->  x1.5   +45 -> +67, +68
size 1.7  ->  x1.7   +45 -> +76, +77
```

The multiplier is not fixed to that table — it is the hider's actual size, so any custom or
future body size works automatically. Fractional points are carried between ticks, so a
`x0.5` hider still yields 45 points over two awards (22 + 23) instead of silently losing 0.5.

Install the mod on the **host**. It changes the score passed to the game's normal replication
and feedback code. The policy allows private lobbies that permit mods and confirmed standalone
worlds where the game provides them.

In `GameMode=3`, a body left behind when a player switches to hunter or spectator keeps the
multiplier for its selected body class.

## Requirements

| Component | Version / note |
|---|---|
| Game | MECCHA CHAMELEON (Steam AppID `4704690`) |
| Engine | Unreal Engine 5.6 |
| Mod loader | [RE-UE4SS v4.0.0](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0) (`ue4ss\UE4SS.dll`, fixed FileVersion `4.0.0.0`) |
| OS | Windows 10/11 x64 |
| Install target | host only — clients do not need the mod |

## Installation

### Manual installation (tested loader path)

1. Install RE-UE4SS v4.0.0 into the game per the
   [upstream guide](https://docs.ue4ss.com/dev/installation-guide.html).
2. With the game closed, copy the **contents** of this package's `mod` folder to
   `<Game>\Chameleon\Binaries\Win64\ue4ss\Mods\SizeScoreMod\`. The target folder must
   directly contain `enabled.txt`, `Scripts\` and `bin\`. Keep your existing
   `Scripts\config.lua` when upgrading manually.
3. Start the game through Steam and create a private lobby.

### Mod manager compatibility

The current `Thunderstore-MecchaChameleon_UE4SS-1.0.0` dependency installs an experimental
loader with no fixed FileVersion. The native hook requires `4.0.0.0`, so that dependency
alone leaves scaling disabled. Use the manual Steam installation above for this release.

## What changed in 1.1.3

This release closes all 37 findings of a full project audit
([PROJECT_AUDIT.txt](https://github.com/Nirok85/SizeScoreMod/blob/main/PROJECT_AUDIT.txt)).
The user-visible parts:

- **Two game instances no longer collide.** Every process now gets its own
  `runtime\i_<token>\` directory, so diagnostics and acknowledgements of two concurrently
  running clients never overwrite each other.
- **Scaling cannot outlive its permission.** The native hook holds a 6-second lease that the
  Lua side keeps refreshing; if Lua stalls or stops acknowledging, scoring stops on its own
  instead of continuing unchecked. This is non-latching — it recovers without a restart.
- **Fewer forced restarts.** Only a genuinely broken native ABI still requires restarting the
  game. A bad data frame or an unreadable `multipliers.cfg` is quarantined and cleared
  in-process.
- **The badge shows the acknowledged multiplier.** While a new value is still being confirmed
  it is marked `(pending)`, so the HUD never claims a multiplier the game is not applying yet.
- **Wrong offline detection fixed.** Offline mode now requires a confirmed standalone world;
  empty replies, a single player, or being the authority are no longer treated as offline.
- **A broken `config.lua` no longer silently falls back to defaults.** The last valid settings
  are kept, the exact reason is logged, and an invalid config at startup holds the mod off.

The full list is in the [changelog](https://github.com/Nirok85/SizeScoreMod/blob/main/CHANGELOG.md).

## Verifying that it works

- The badge shows `SizeScore: READY (lobby)` already in the lobby, and during a round either
  `Size x1.40  |  Score x1.40` (when it can identify its own body) or
  `SizeScore: ACTIVE (N hiders)`. **F7** toggles the mod.
- Without the console,
  `<Game>\Chameleon\Binaries\Win64\ue4ss\Mods\SizeScoreMod\runtime\i_<token>\status.txt`
  should contain `allowed=1`, `active=1`, `native_hook=1`, `abi_ok=1`, `instance_ready=1`
  and its own `instance_id`. Each game process writes to its own `runtime\i_<token>\`
  directory — pick the newest one if you have launched the game several times.
- If the native DLL cannot publish its identity, Lua writes to the shared `runtime\`
  directory and reports `single_instance_fallback`; native scoring stays off in that case.

## Configuration

User overrides go in `Scripts\config.lua` next to `main.lua`. The file is preserved across
updates; shipped defaults live in `config_defaults.lua`. The GitHub PowerShell installer also
preserves an existing `config.lua` on upgrade. Common keys:

```lua
return {
    multiplier_mode = "linear_with_overrides", -- "linear" | "linear_with_overrides" | "table"
    size_overrides = {
        ["0.5"] = 0.75,
        ["1.7"] = 1.5,
    },
    min_multiplier = 0.1,
    max_multiplier = 10.0,
    rounding = "carry",      -- "carry" | "round" | "floor" | "ceil"
    hotkey_toggle = "F7",    -- use false (not nil) to disable
}
```

Full reference: <https://github.com/Nirok85/SizeScoreMod#readme>.

## Troubleshooting

| Badge / symptom | Meaning / fix |
|---|---|
| `SizeScore: OFF (not_authority)` | you are not the host — the mod is only needed on the host |
| `SizeScore: OFF (public_lobby_blocked)` | play in a private lobby |
| `SizeScore: OFF (search_tag_37_no_mods)` / `lobby_no_mods` | the lobby forbids mods |
| `SizeScore: OFF (native_disarmed)` | check `UE4SS.log` for the specific reason, including an unsupported UE4SS build — this one does need a restart |
| `SizeScore: OFF (native_stopping)` | a disable is still in flight; it clears by itself |
| `SizeScore: OFF (native_config_write_failed)` | run the game with write access to the mod folder |
| Multiplier shows `(pending)` and never changes | the native side is not confirming the new value — check `status.txt` `last_sync_status` and `UE4SS.log` |
| `lease_expired` in `stats.txt` / `UE4SS.log` | Lua stopped acknowledging the native lease; non-latching, recovers after a fresh config, no restart needed |
| `SizeScore: OFF (mult_unreadable)` | the native side could not read `multipliers.cfg`; non-latching, rewritten on the next sync |
| No badge at all | the mod did not load — check `enabled.txt` and `UE4SS.log` |
| Game crashed | keep the newest `runtime\i_<token>\trail.txt` and `status.txt` and report them |

In the console, `sizescore` (or `sizescore status`) reports the live state: `mode`, `allowed`,
`round`, `restart_required` and the instance token. `sizescore toggle` switches the mod on or
off, `sizescore reload` re-reads `config.lua`, and `sizescore reset` clears the statistics.

For a manual uninstall, close the game, back up `Scripts\config.lua`, then remove the
`SizeScoreMod` folder from `ue4ss\Mods\`. Leave UE4SS installed if other mods use it.

## Links

- [GitHub repository](https://github.com/Nirok85/SizeScoreMod) — full documentation in
  [Russian](https://github.com/Nirok85/SizeScoreMod/blob/main/README.md),
  [English](https://github.com/Nirok85/SizeScoreMod/blob/main/README.en.md) and
  [Chinese](https://github.com/Nirok85/SizeScoreMod/blob/main/README.zh-CN.md)
- [Changelog](https://github.com/Nirok85/SizeScoreMod/blob/main/CHANGELOG.md)
- [All releases](https://github.com/Nirok85/SizeScoreMod/releases)

SizeScoreMod uses RE-UE4SS. Its code and tests were developed with AI assistance.

Licensed under MIT. Not affiliated with the MECCHA CHAMELEON developers.
