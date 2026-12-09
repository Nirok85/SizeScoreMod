-- SizeScoreMod Configuration
-- Modifier for hider (Survivor) observation points proportional to body size.
-- Example: size 0.5 -> 0.5x points, size 1.0 -> 1.0x points, size 1.5 -> 1.5x points.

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

    -- Decoy point multiplier:
    --   "same": decoys earn points using their owner hider's active body size multiplier
    --   number (e.g., 1.0): fixed multiplier override
    decoy_multiplier = "same",

    -- Multiplayer session policy gates
    require_private_lobby = true,   -- Disable in public matchmaking lobbies (IsPrivate == false)
    respect_no_mods_tag = true,     -- Disable when host session carries SearchTag_37 ("no mods")
    allow_offline_solo = true,      -- Allow when running local/listen solo without Steam online session

    -- Client/Host HUD indicator (visible during active matches on Host / Authority when mod is active)
    show_hud_badge = true,
    hud_offset_x = 24,
    hud_offset_y = 22,

    -- Toggle hotkey (set to nil to disable hotkey). Uses Keybinds / UE4SS Key enum name.
    hotkey_toggle = "F7",

    -- Verbose diagnostic logging in UE4SS.log
    debug_log = false,
}
