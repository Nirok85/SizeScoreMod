-- SizeScoreMod shipped defaults.
-- THIS FILE IS OVERWRITTEN ON EVERY MOD UPDATE. Do not edit it for personal
-- settings: put your overrides in config.lua instead (that file is preserved).
--
-- SizeScoreMod scales hider (Survivor) observation points proportionally to the
-- hider's body size: size 0.5 -> 0.5x points, size 1.5 -> 1.5x points, etc.

return {
    -- Master switch (can also be toggled runtime via F7 or console `sizescore toggle`)
    enabled = true,

    -- Multiplier calculation mode:
    --   "linear": multiplier = body_size (works dynamically for ANY size: 0.5, 1.0, 1.4, 1.5, 1.7, custom)
    --   "linear_with_overrides": uses `size_overrides` if matched, otherwise `body_size`
    --   "table": uses `size_overrides` if matched, otherwise `1.0`
    multiplier_mode = "linear_with_overrides",

    -- Optional per-size or class-substring overrides (normalized size keys like "0.5", "1.5", or substring like "Cube_0point5")
    size_overrides = {
        -- ["0.5"] = 0.5,
        -- ["1.5"] = 1.5,
    },

    -- Clamps applied after calculating multiplier
    min_multiplier = 0.1,
    max_multiplier = 10.0,

    -- Sub-integer point rounding mode:
    --   "carry" (recommended): tracks per-player fractional remainder across ticks so 0.5 * 45 = 22, 23 (total 45)
    --   "round": standard nearest integer (round half up)
    --   "floor": always round down
    --   "ceil": always round up
    rounding = "carry",

    -- Minimum points when base_points > 0 (0 preserves exact carry conservation for 1-point micro-ticks)
    min_points = 0,

    -- Note on decoys: in MECCHA CHAMELEON, the Hunter merges direct sightings and decoy
    -- sightings into SendTargetInView[OwnerPlayerState] before calling AddtoViewDatas(Server),
    -- so decoys automatically use their owner hider's active size multiplier.

    -- Multiplayer session policy gates (fail-closed when online/multiplayer metadata cannot be verified)
    require_private_lobby = true,   -- Require IsPrivate == true in online lobbies
    respect_no_mods_tag = true,     -- Require valid SessionTag without SearchTag_37 ("no mods")
    allow_offline_solo = true,      -- Allow strictly single-player local/listen sessions (<= 1 player, no online session)
    -- Opt-in for trusted LAN/listen sessions that have no OnlineSubsystem session
    -- (privacy and "no mods" tag cannot be verified there). Defaults to false so
    -- an inspector failure still fails closed.
    allow_lan_without_session = false,

    -- Safety fallback when bin/SizeScoreHook.dll cannot load:
    --   false (recommended): disable scaling rather than desyncing WBP_LookPoint popups/trails from LookState
    --   true: opt into DEGRADED LookState-only Lua post-hook (popups/SFX/trails remain unscaled)
    allow_degraded_fallback = false,

    -- Client/Host HUD indicator (visible during active matches on Host / Authority when mod is active)
    show_hud_badge = true,
    hud_offset_x = 24,
    hud_offset_y = 22,

    -- Toggle hotkey (set to false to disable; do not use nil because Lua drops nil
    -- keys from tables). Uses a UE4SS Key enum name. On `sizescore reload`, old
    -- bindings become inert and new keys are bound, while full OS-level unregister
    -- requires restarting the game.
    hotkey_toggle = "F7",

    -- Verbose diagnostic logging in UE4SS.log
    debug_log = false,
}
