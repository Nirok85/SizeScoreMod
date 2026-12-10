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

The mod is **host-side only**: the server computes the points, so vanilla clients without the
mod see correct numbers, popups, colours, sounds and watch trails. It only works in
**private lobbies** and respects the "no mods" session tag. It also works in single player.

## Requirements

| Component | Version / note |
|---|---|
| Game | MECCHA CHAMELEON (Steam AppID `4704690`) |
| Engine | Unreal Engine 5.6 |
| Mod loader | RE-UE4SS v4.0.0 (`ue4ss\UE4SS.dll`, FileVersion `4.0.0.0`) |
| OS | Windows 10/11 x64 |
| Install target | host only — clients do not need the mod |

## Installation

### Mod manager (Thunderstore / r2modman)

1. Install this mod — it depends on `Thunderstore-MecchaChameleon_UE4SS`, which provides the
   UE4SS overlay for this community.
2. Launch the game through the mod manager and create a **private** lobby.

### Manual installation

1. Install RE-UE4SS v4.0.0 into the game per the
   [upstream guide](https://docs.ue4ss.com/dev/installation-guide.html).
2. Copy the `mod` folder from this package to
   `<Game>\Chameleon\Binaries\Win64\ue4ss\Mods\SizeScoreMod\` (the folder must contain
   `enabled.txt` and `Scripts\`).
3. Start the game **through Steam** (a direct exe launch breaks EOS login).

## Verifying that it works

- The badge shows `SizeScore: READY (lobby)` already in the lobby, and
  `SizeScore: ACTIVE (N hiders)` in an active round. **F7** toggles the mod.
- Without the console, `<Game>\Chameleon\Binaries\Win64\ue4ss\Mods\SizeScoreMod\runtime\status.txt`
  should contain `allowed=true`, `native_hook=1`, `abi_ok=1`.

## Configuration

User overrides go to `Scripts\config.lua` next to `main.lua` (this file is preserved on
update). Common keys:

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

## ⚠ About the UE4SS build

The native pre-hook validates the UE4SS ABI and only accepts the official **RE-UE4SS v4.0.0**
build (`FileVersion 4.0.0.0`). Mod-manager installations may pull an older experimental UE4SS
snapshot that has no version resource; with it the mod refuses to scale and shows
`SizeScore: OFF (native_disarmed)` (fail-closed: points are never partially applied). If you
see that, install official RE-UE4SS v4.0.0 manually so that `ue4ss\UE4SS.dll` reports
`FileVersion 4.0.0.0`, then restart the game.

## Troubleshooting

| Badge | Meaning / fix |
|---|---|
| `SizeScore: OFF (not_authority)` | you are not the host — the mod is only needed on the host |
| `SizeScore: OFF (public_lobby_blocked)` | play in a private lobby |
| `SizeScore: OFF (search_tag_37_no_mods)` / `lobby_no_mods` | the lobby forbids mods |
| `SizeScore: OFF (native_disarmed)` | unsupported UE4SS build — see the section above |
| `SizeScore: OFF (native_config_write_failed)` | run the game with write access to the mod folder |
| No badge at all | the mod did not load — check `enabled.txt` and `UE4SS.log` |
| Game crashed | keep `runtime\trail.prev.txt` and `runtime\status.txt` and report them |

## Links

- [GitHub repository](https://github.com/Nirok85/SizeScoreMod) — full documentation in
  [Russian](https://github.com/Nirok85/SizeScoreMod/blob/main/README.md),
  [English](https://github.com/Nirok85/SizeScoreMod/blob/main/README.en.md) and
  [Chinese](https://github.com/Nirok85/SizeScoreMod/blob/main/README.zh-CN.md)
- [Changelog](https://github.com/Nirok85/SizeScoreMod/blob/main/CHANGELOG.md)
- [All releases](https://github.com/Nirok85/SizeScoreMod/releases)

Licensed under MIT. Not affiliated with the MECCHA CHAMELEON developers.
