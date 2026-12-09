-- Unit tests for SizeScoreMod pure Lua math, parsers, config validation, checksums, rounding, and fail-closed policy.

local script_dir = (debug.getinfo(1, "S").source or ""):gsub("^@", ""):gsub("[/\\][^/\\]+$", "")
if script_dir == "" then script_dir = "tests" end
local mod_root = script_dir:gsub("[/\\]tests$", "") .. "/Mod/SizeScoreMod"
local SizeMath = dofile(mod_root .. "/Scripts/size_math.lua")

local failures = 0
local checks = 0

local function assert_eq(actual, expected, msg)
    checks = checks + 1
    if actual ~= expected then
        failures = failures + 1
        io.stderr:write(string.format("FAIL [%s]: expected %s, got %s\n", msg, tostring(expected), tostring(actual)))
    end
end

local function assert_true(cond, msg)
    checks = checks + 1
    if not cond then
        failures = failures + 1
        io.stderr:write(string.format("FAIL [%s]: condition was false\n", msg))
    end
end

local function assert_near(actual, expected, tol, msg)
    checks = checks + 1
    if type(actual) ~= "number" or math.abs(actual - expected) > (tol or 1e-6) then
        failures = failures + 1
        io.stderr:write(string.format("FAIL [%s]: expected ~%s, got %s\n", msg, tostring(expected), tostring(actual)))
    end
end

-- 1. Size parsing from Blueprint class names
assert_near(SizeMath.parse_size_from_class_name("/Game/BluePrints/cLeon/SurvivorVariations/Cube/BP_FirstPersonCharacter_cLeon_Character_Survivor_Default_Cube_0point5.BP_FirstPersonCharacter_cLeon_Character_Survivor_Default_Cube_0point5_C"), 0.5, 1e-6, "class 0point5")
assert_near(SizeMath.parse_size_from_class_name("BP_FirstPersonCharacter_cLeon_Character_Survivor_Default_Cube_1point0_C"), 1.0, 1e-6, "class 1point0")
assert_near(SizeMath.parse_size_from_class_name("BP_FirstPersonCharacter_cLeon_Character_Survivor_Default_Cube_1point4_C"), 1.4, 1e-6, "class 1point4")
assert_near(SizeMath.parse_size_from_class_name("BP_FirstPersonCharacter_cLeon_Character_Survivor_Default_Cube_1point5_C"), 1.5, 1e-6, "class 1point5")
assert_near(SizeMath.parse_size_from_class_name("BP_FirstPersonCharacter_cLeon_Character_Survivor_Default_Cube_1point7_C"), 1.7, 1e-6, "class 1point7")
assert_near(SizeMath.parse_size_from_class_name("BP_CustomSurvivor_1_5"), 1.5, 1e-6, "underscore 1_5")
assert_near(SizeMath.parse_size_from_class_name("BP_Survivor_Cube_0point5_Var_C"), 0.5, 1e-6, "delimited point mid-name")
assert_eq(SizeMath.parse_size_from_class_name("BP_FirstPersonCharacter_cLeon_Character_Hunter_C"), nil, "hunter has no size")
assert_eq(SizeMath.parse_size_from_class_name("Foo_UE5.6_Bar"), nil, "no false positive on version-like number")
assert_eq(SizeMath.parse_size_from_class_name("BP_Version_2_0_Release"), nil, "no false positive on version underscore")
assert_eq(SizeMath.parse_size_from_class_name("BP_Map_1_2_Preview_C"), nil, "no false positive on map preview")
assert_eq(SizeMath.parse_size_from_class_name("BP_Player_100_200_C"), nil, "reject oversized class number")
assert_near(SizeMath.parse_size_from_class_name("BP_Survivor_1.4_C"), 1.4, 1e-6, "anchored dotted size parse")
assert_near(SizeMath.parse_size_from_class_name("Cube_1.4"), 1.4, 1e-6, "anchored dotted Cube_1.4")

-- 2. ShowText parsing (explicit marker & anchored)
assert_near(SizeMath.parse_size_from_show_text("x0.5"), 0.5, 1e-6, "showtext x0.5")
assert_near(SizeMath.parse_size_from_show_text("x1.5"), 1.5, 1e-6, "showtext x1.5")
assert_near(SizeMath.parse_size_from_show_text("1.7x"), 1.7, 1e-6, "showtext 1.7x")
assert_near(SizeMath.parse_size_from_show_text("  x 1.7 "), 1.7, 1e-6, "showtext spaced x 1.7")
assert_near(SizeMath.parse_size_from_show_text("×0.5"), 0.5, 1e-6, "showtext utf8 times 0.5")
assert_near(SizeMath.parse_size_from_show_text("2X"), 2.0, 1e-6, "showtext 2X")
assert_eq(SizeMath.parse_size_from_show_text("0.5"), nil, "showtext rejects bare decimal without marker")
assert_eq(SizeMath.parse_size_from_show_text("Version 1.2"), nil, "showtext rejects version text")
assert_eq(SizeMath.parse_size_from_show_text("HP 50.0%"), nil, "showtext rejects unrelated percent")
assert_eq(SizeMath.parse_size_from_show_text("x1.5 bonus"), nil, "showtext rejects trailing words")
assert_eq(SizeMath.parse_size_from_show_text("x1.5.2"), nil, "showtext rejects multi-dot")
assert_eq(SizeMath.parse_size_from_show_text("x0"), nil, "showtext rejects zero")

-- 3. Geometry fallback
assert_near(SizeMath.compute_scale_from_geometry(19.5, 0.3, 1.0), 0.5, 1e-4, "geom 0.5")
assert_near(SizeMath.compute_scale_from_geometry(39.0, 0.6, 1.5), 1.5, 1e-4, "geom actor scale 1.5")
assert_near(SizeMath.compute_scale_from_geometry(58.5, nil, 1.0), 1.5, 1e-4, "geom hh 58.5")
assert_near(SizeMath.compute_scale_from_geometry(66.3, 1.05, 1.0), 1.7, 1e-4, "geom 1.7")

-- 4. Dynamic multiplier resolution & deterministic override precedence
local cfg_default = { multiplier_mode = "linear_with_overrides", size_overrides = {}, min_multiplier = 0.1, max_multiplier = 10.0 }
assert_near(SizeMath.resolve_multiplier(0.5, cfg_default), 0.5, 1e-6, "mult 0.5")
assert_near(SizeMath.resolve_multiplier(1.0, cfg_default), 1.0, 1e-6, "mult 1.0")
assert_near(SizeMath.resolve_multiplier(1.4, cfg_default), 1.4, 1e-6, "mult 1.4")
assert_near(SizeMath.resolve_multiplier(1.5, cfg_default), 1.5, 1e-6, "mult 1.5")
assert_near(SizeMath.resolve_multiplier(1.7, cfg_default), 1.7, 1e-6, "mult 1.7")

local cfg_ovr = {
    multiplier_mode = "linear_with_overrides",
    size_overrides = {
        ["0.5"] = 0.25,
        ["1.25"] = 1.9,
        ["Cube"] = 1.1,
        ["Cube_0point5"] = 0.35,
    },
    min_multiplier = 0.1,
    max_multiplier = 5.0
}
assert_near(SizeMath.resolve_multiplier(0.5, cfg_ovr), 0.25, 1e-6, "override numeric key 0.5->0.25")
assert_near(SizeMath.resolve_multiplier(1.25, cfg_ovr, "Some_1.25_Body"), 1.9, 1e-6, "numeric key 1.25 matches numeric key cleanly")
assert_near(SizeMath.resolve_multiplier(1.5, cfg_ovr), 1.5, 1e-6, "override fallback 1.5")
assert_near(SizeMath.resolve_multiplier(0.5, cfg_ovr, "BP_Survivor_Cube_0point5_C"), 0.35, 1e-6, "longest substring Cube_0point5 beats Cube")
local cfg_tie = {
    multiplier_mode = "linear_with_overrides",
    size_overrides = { ["Beta_"] = 2.0, ["Alpha"] = 3.0 },
}
assert_near(SizeMath.resolve_multiplier(1.0, cfg_tie, "AlphaBeta_1point0_C"), 3.0, 1e-6, "equal-length tie-breaker lexicographic")
-- Direct resilience against malformed config passed directly to resolve_multiplier
assert_near(SizeMath.resolve_multiplier(1.5, { size_overrides = "bad", min_multiplier = 9.0, max_multiplier = 1.0 }), 1.5, 1e-6, "resolve_multiplier tolerates bad overrides and inverted bounds")

-- 5. Exact fractional carry conservation (0.5x & 1.5x) & bounds safety
local s1, c1 = SizeMath.scale_points(45, 0.5, 0.0, "carry", 0)
assert_eq(s1, 22, "45 * 0.5 tick 1 = 22")
assert_near(c1, 0.5, 1e-6, "carry after tick 1 = 0.5")
local s2, c2 = SizeMath.scale_points(45, 0.5, c1, "carry", 0)
assert_eq(s2, 23, "45 * 0.5 tick 2 = 23")
assert_near(c2, 0.0, 1e-6, "carry after tick 2 = 0.0")
assert_eq(s1 + s2, 45, "two 45pt ticks at 0.5x conserve total 45")

local b1, bc1 = SizeMath.scale_points(45, 1.5, 0.0, "carry", 0)
assert_eq(b1, 67, "45 * 1.5 tick 1 = 67")
local b2, bc2 = SizeMath.scale_points(45, 1.5, bc1, "carry", 0)
assert_eq(b2, 68, "45 * 1.5 tick 2 = 68")
assert_eq(b1 + b2, 135, "two 45pt ticks at 1.5x conserve total 135")
assert_near(bc2, 0.0, 1e-6, "carry returns to 0")

local m1, mc1 = SizeMath.scale_points(1, 0.5, 0.0, "carry", 0)
local m2, mc2 = SizeMath.scale_points(1, 0.5, mc1, "carry", 0)
assert_eq(m1, 0, "1 * 0.5 tick 1 = 0")
assert_eq(m2, 1, "1 * 0.5 tick 2 = 1")
assert_near(mc2, 0.0, 1e-6, "micro carry resets")

local r1 = SizeMath.scale_points(45, 0.5, 0.0, "round", 0)
assert_eq(r1, 23, "round half-up 22.5 -> 23")
local f1 = SizeMath.scale_points(45, 1.5, 0.0, "floor", 0)
assert_eq(f1, 67, "floor 67.5 -> 67")
local ce1 = SizeMath.scale_points(45, 0.5, 0.0, "ceil", 0)
assert_eq(ce1, 23, "ceil 22.5 -> 23")

-- Oversized / NaN / negative point safety
local ov_s, ov_c = SizeMath.scale_points(SizeMath.MAX_BASE_POINTS + 1, 2.0, 0.25, "carry", 0)
assert_eq(ov_s, 0, "reject oversized points")
assert_near(ov_c, 0.25, 1e-6, "oversized points leave carry untouched")
local nan_s, nan_c = SizeMath.scale_points(0/0, 2.0, 0.5, "carry", 0)
assert_eq(nan_s, 0, "reject NaN points")
assert_near(nan_c, 0.5, 1e-6, "NaN points leave carry untouched")

-- 6. WBP_LookPoint popup tier thresholds
assert_eq(SizeMath.classify_popup_tier(22), "green", "22 -> green")
assert_eq(SizeMath.classify_popup_tier(26), "cyan", "26 -> cyan")
assert_eq(SizeMath.classify_popup_tier(45), "orange", "45 -> orange")
assert_eq(SizeMath.classify_popup_tier(67), "orange", "67 -> orange")

-- 7. Multiplayer session safety policy (fail-closed!)
local policy_cfg = { enabled = true, require_private_lobby = true, respect_no_mods_tag = true, allow_offline_solo = true }
local policy_no_solo = { enabled = true, require_private_lobby = true, respect_no_mods_tag = true, allow_offline_solo = false }
local policy_lan = { enabled = true, require_private_lobby = true, respect_no_mods_tag = true,
                     allow_offline_solo = true, allow_lan_without_session = true }
local p_ok, p_reason

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = false, session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, false, "block public lobby")
assert_eq(p_reason, "public_lobby_blocked", "public lobby reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = nil, session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, false, "block missing IsPrivate")
assert_eq(p_reason, "privacy_unknown_blocked", "missing IsPrivate reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = true, session_tag = nil }, true, policy_cfg)
assert_eq(p_ok, false, "block missing SessionTag")
assert_eq(p_reason, "session_tag_unknown_blocked", "missing SessionTag reason")

-- H2: an EMPTY session tag is an unknown tag (a failed conversion must fail closed)
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = true, session_tag = "" }, true, policy_cfg)
assert_eq(p_ok, false, "block empty SessionTag")
assert_eq(p_reason, "session_tag_unknown_blocked", "empty SessionTag reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = true, session_tag = "SearchTag_37" }, true, policy_cfg)
assert_eq(p_ok, false, "block no-mods SearchTag_37")
assert_eq(p_reason, "search_tag_37_no_mods", "tag 37 reason")

-- C1: every inspection failure reports its precise reason (not a generic string)
for _, state_name in ipairs({ "no_subsystem", "get_value_failed", "settings_missing", "settings_empty",
                              "settings_iter_failed", "read_error" }) do
    p_ok, p_reason = SizeMath.evaluate_session_policy({ state = state_name, has_session = true, player_count = 1 }, true, policy_cfg)
    assert_eq(p_ok, false, "block " .. state_name)
    assert_eq(p_reason, state_name, state_name .. " reason preserved")
end

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = false, is_private = true, session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, false, "block incomplete settings")
assert_eq(p_reason, "settings_iter_failed", "incomplete settings reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 2 }, true, policy_cfg)
assert_eq(p_ok, false, "block multi-player without session")
assert_eq(p_reason, "unverified_multiplayer_session", "multiplayer without session reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = nil }, true, policy_cfg)
assert_eq(p_ok, false, "block unknown player_count")
assert_eq(p_reason, "player_count_unknown", "unknown player_count reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = true, session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, true, "allow private mods lobby on host")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = true, session_tag = "SearchTag_36" }, false, policy_cfg)
assert_eq(p_ok, false, "clients do not scale")
assert_eq(p_reason, "not_authority", "client authority check")

-- M3 (behaviour change): with no session object, offline play is only allowed when
-- the net mode is Standalone (NM_Standalone == 0), or when the net mode is unknown
-- (this game does not expose it to Lua) AND an online session was never observed in
-- this world AND "no session" was seen on >= 3 consecutive refreshes.
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1, net_mode = 0 }, true, policy_cfg)
assert_eq(p_ok, true, "allow standalone solo offline")
assert_eq(p_reason, "offline_local_authority", "standalone offline reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1, net_mode = 1 }, true, policy_cfg)
assert_eq(p_ok, false, "block non-standalone solo without session")
assert_eq(p_reason, "unverified_multiplayer_session", "non-standalone reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1 }, true, policy_cfg)
assert_eq(p_ok, false, "unknown net mode: first no-session refresh is not offline")
assert_eq(p_reason, "session_unverified_offline", "unknown net mode unstable reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      no_session_streak = 2 }, true, policy_cfg)
assert_eq(p_ok, false, "unknown net mode: 2 absent refreshes still blocked")
assert_eq(p_reason, "session_unverified_offline", "unknown net mode streak 2 reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      no_session_streak = 3, saw_session = false }, true, policy_cfg)
assert_eq(p_ok, true, "unknown net mode: stable absence (streak 3) is offline play")
assert_eq(p_reason, "offline_local_authority", "stable offline reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      no_session_streak = 3, saw_session = false }, true, policy_lan)
assert_eq(p_ok, true, "stable absence + LAN opt-in allowed")
assert_eq(p_reason, "lan_unverified_allowed", "stable LAN opt-in reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      no_session_streak = 10, saw_session = true }, true, policy_cfg)
assert_eq(p_ok, false, "session seen earlier: later absence is NOT offline play")
assert_eq(p_reason, "unverified_multiplayer_session", "saw_session fail-closed reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      no_session_streak = 3, saw_session = false }, true, policy_no_solo)
assert_eq(p_ok, false, "stable offline blocked when allow_offline_solo=false")
assert_eq(p_reason, "offline_solo_disallowed", "stable offline solo disallowed reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1, net_mode = 0 }, true, policy_no_solo)
assert_eq(p_ok, false, "block standalone solo when allow_offline_solo=false")
assert_eq(p_reason, "offline_solo_disallowed", "offline_solo_disallowed reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = true,
      session_tag = "SearchTag_36", supports_mods = false }, true, policy_cfg)
assert_eq(p_ok, false, "block supports_mods=false")
assert_eq(p_reason, "lobby_no_mods", "supports_mods reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 2 }, true, policy_lan)
assert_eq(p_ok, true, "allow LAN when opted in")
assert_eq(p_reason, "lan_unverified_allowed", "LAN allowed reason")
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 2 }, true, policy_cfg)
assert_eq(p_ok, false, "LAN blocked by default (fail-closed)")
assert_eq(p_reason, "unverified_multiplayer_session", "LAN default reason")

-- 8. normalize_size_key & FNV-1a checksum
assert_eq(SizeMath.normalize_size_key(0.5), "0.5", "normalize 0.5")
assert_eq(SizeMath.normalize_size_key(1.0), "1.0", "normalize 1.0")
assert_eq(SizeMath.normalize_size_key(1.5), "1.5", "normalize 1.5")
assert_eq(SizeMath.normalize_size_key(1.25), "1.25", "normalize 1.25")
assert_eq(#SizeMath.fnv1a_32_lines({ "config_gen=1", "enabled=1" }), 8, "checksum 8 hex chars")
assert_eq(SizeMath.fnv1a_32_lines({ "a=1" }), SizeMath.fnv1a_32_lines({ "a=1" }), "checksum deterministic")
assert_true(SizeMath.fnv1a_32_lines({ "a=1" }) ~= SizeMath.fnv1a_32_lines({ "a=2" }), "checksum sensitive to input")

-- 9. Config schema validation and normalization
local valid_cfg, valid_warns = SizeMath.validate_and_normalize_config(SizeMath.DEFAULT_CONFIG, SizeMath.DEFAULT_CONFIG)
assert_eq(#valid_warns, 0, "default config produces 0 validation warnings")
assert_eq(valid_cfg.rounding, "carry", "default config rounding preserved")

local bad_cfg, bad_warns = SizeMath.validate_and_normalize_config({
    enabled = "yes",
    multiplier_mode = "bogus",
    size_overrides = "not_a_table",
    min_multiplier = 8.0,
    max_multiplier = 2.0,
    rounding = "invalid_round",
    min_points = -5,
    hud_offset_x = "bad",
    hud_offset_y = 99999,
    hotkey_toggle = 123,
    unknown_field = true,
}, SizeMath.DEFAULT_CONFIG)
assert_true(#bad_warns >= 8, "bad config emits warnings for each invalid field")
assert_eq(bad_cfg.enabled, true, "bad enabled falls back to default")
assert_eq(bad_cfg.multiplier_mode, "linear_with_overrides", "bad multiplier_mode falls back")
assert_eq(type(bad_cfg.size_overrides), "table", "non-table size_overrides normalized to table")
assert_near(bad_cfg.min_multiplier, 0.1, 1e-6, "inverted min_multiplier reset to default")
assert_near(bad_cfg.max_multiplier, 10.0, 1e-6, "inverted max_multiplier reset to default")
assert_eq(bad_cfg.rounding, "carry", "bad rounding falls back")
assert_eq(bad_cfg.min_points, 0, "bad min_points falls back")
assert_eq(bad_cfg.hud_offset_x, 24, "bad hud_offset_x falls back")
assert_eq(bad_cfg.hud_offset_y, 22, "out-of-range hud_offset_y falls back")
assert_eq(bad_cfg.hotkey_toggle, "F7", "bad hotkey_toggle falls back")
assert_eq(bad_cfg.unknown_field, nil, "unknown config key stripped")

local ovr_cfg, ovr_warns = SizeMath.validate_and_normalize_config({
    size_overrides = {
        ["0.5"] = 0.75,
        [1.5] = 2.0,
        ["bad_neg"] = -1.0,
        ["bad_str"] = "abc",
        [""] = 1.0,
        ["bad_inf"] = math.huge,
    }
}, SizeMath.DEFAULT_CONFIG)
assert_true(#ovr_warns >= 4, "invalid size_overrides entries produce warnings")
assert_near(ovr_cfg.size_overrides["0.5"], 0.75, 1e-6, "valid override preserved")
assert_near(ovr_cfg.size_overrides["1.5"], 2.0, 1e-6, "numeric override key normalized to string")
assert_eq(ovr_cfg.size_overrides["bad_neg"], nil, "negative override stripped")
assert_eq(ovr_cfg.size_overrides["bad_str"], nil, "string override stripped")

-- 10. L12: numeric-looking string override keys are normalized with a warning;
--     impossible keys (control/IPC chars) warn and are dropped.
local canon_ovr, canon_warns = SizeMath.validate_and_normalize_config({
    size_overrides = {
        ["1.50"] = 2.0,
        ["0.500"] = 0.6,
    },
}, SizeMath.DEFAULT_CONFIG)
assert_near(canon_ovr.size_overrides["1.5"], 2.0, 1e-6, "numeric-looking key '1.50' normalized to '1.5'")
assert_near(canon_ovr.size_overrides["0.5"], 0.6, 1e-6, "numeric-looking key '0.500' normalized to '0.5'")
assert_eq(canon_ovr.size_overrides["1.50"], nil, "non-canonical numeric-looking key removed")
assert_near(SizeMath.resolve_multiplier(1.5, canon_ovr), 2.0, 1e-6, "normalized override actually matches size 1.5")
assert_true(#canon_warns >= 2, "numeric-looking override keys emit normalization warnings")

local impossible_ovr, impossible_warns = SizeMath.validate_and_normalize_config({
    size_overrides = {
        ["bad\nkey"] = 1.0,
        ["pipe|key"] = 1.0,
        ["  "] = 1.0,
    },
}, SizeMath.DEFAULT_CONFIG)
assert_eq(impossible_ovr.size_overrides["bad\nkey"], nil, "control-char override key dropped")
assert_eq(impossible_ovr.size_overrides["pipe|key"], nil, "pipe override key dropped")
assert_true(#impossible_warns >= 3, "keys that can never match warn once each")

print(string.format("SizeMath checks=%d failures=%d", checks, failures))
if failures > 0 then os.exit(1) end
