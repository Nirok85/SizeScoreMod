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

Install the mod on the **host**. It changes the score passed to the game's normal replication
and feedback code. The policy allows private lobbies that permit mods and confirmed standalone
worlds where the game provides them.

In `GameMode=3`, a body left behind when a player switches to hunter or spectator keeps the multiplier for its selected body class.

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

## Verifying that it works

- The badge shows `SizeScore: READY (lobby)` already in the lobby, and
  `SizeScore: ACTIVE (N hiders)` in an active round. **F7** toggles the mod.
- Without the console, `<Game>\Chameleon\Binaries\Win64\ue4ss\Mods\SizeScoreMod\runtime\i_<token>\status.txt`
  should contain `allowed=1`, `native_hook=1`, `abi_ok=1` and the process's own `instance_id`.
  Each game process writes to its own `runtime\i_<token>\` directory, so two concurrently
  running game instances no longer share or overwrite each other's files. If the native DLL
  cannot publish its identity, Lua writes diagnostics to the shared `runtime\` directory
  and reports `single_instance_fallback`. Native scoring stays off.

## Configuration

User overrides go in `Scripts\config.lua` next to `main.lua`. The GitHub PowerShell installer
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
    hotkey_toggle = "F7",
}
```

Full reference: <https://github.com/Nirok85/SizeScoreMod#readme>.

## Troubleshooting

| Badge | Meaning / fix |
|---|---|
| `SizeScore: OFF (not_authority)` | you are not the host — the mod is only needed on the host |
| `SizeScore: OFF (public_lobby_blocked)` | play in a private lobby |
| `SizeScore: OFF (search_tag_37_no_mods)` / `lobby_no_mods` | the lobby forbids mods |
| `SizeScore: OFF (native_disarmed)` or an unavailable-hook reason | check `UE4SS.log` for the specific reason, including an unsupported UE4SS build |
| `SizeScore: OFF (native_config_write_failed)` | run the game with write access to the mod folder |
| No badge at all | the mod did not load — check `enabled.txt` and `UE4SS.log` |
| `lease_expired` in `stats.txt`/`UE4SS.log` | Lua stopped acknowledging the native lease; non-latching — the mod recovers after a fresh config, no restart needed |
| `SizeScore: OFF (mult_unreadable)` | the native side could not read `multipliers.cfg`; non-latching, the file is rewritten on the next sync |
| Game crashed | keep `runtime\i_<token>\trail.txt` (newest `i_*` directory) and `runtime\i_<token>\status.txt` and report them |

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
