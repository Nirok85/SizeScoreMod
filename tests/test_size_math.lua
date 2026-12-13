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

-- 5b. MED-22(a): min_points documented semantics.
-- min_points is a per-event floor: when the scaled result is below it, the result
-- is clamped up to min_points and the fractional carry is reset to 0.0.
local mp_s, mp_c = SizeMath.scale_points(3, 0.5, 0.0, "carry", 2)
assert_eq(mp_s, 2, "min_points clamps 3*0.5=1 up to 2")
assert_near(mp_c, 0.0, 1e-6, "min_points clamp resets carry to 0")
local mp2_s, mp2_c = SizeMath.scale_points(6, 0.5, 0.0, "carry", 2)
assert_eq(mp2_s, 3, "min_points=2 does not lower a result already above the floor (6*0.5=3)")
assert_near(mp2_c, 0.0, 1e-6, "integral result carry stays 0")
local mp3_s, mp3_c = SizeMath.scale_points(3, 0.5, 0.0, "carry", 0)
assert_eq(mp3_s, 1, "min_points=0 is a no-op (3*0.5=1)")
assert_near(mp3_c, 0.5, 1e-6, "min_points=0 keeps the fractional carry")
-- Invalid min_points fall back to 0 (no floor), never throw.
assert_eq(SizeMath.scale_points(3, 0.5, 0.0, "carry", -1), 1, "negative min_points ignored")
assert_eq(SizeMath.scale_points(3, 0.5, 0.0, "carry", "2"), 1, "string min_points ignored")
assert_eq(SizeMath.scale_points(3, 0.5, 0.0, "carry", 1000), 1, "out-of-range (>100) min_points ignored")
-- A non-carry rounding mode still applies the floor (and zeroes its carry).
local mpf_s, mpf_c = SizeMath.scale_points(3, 0.5, 0.0, "floor", 2)
assert_eq(mpf_s, 2, "min_points floor applies to floor rounding")
assert_near(mpf_c, 0.0, 1e-6, "min_points floor rounding carry is 0")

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

-- M3/AUDIT-07 (behaviour change): with no session object, offline play is only
-- allowed when the net mode is a POSITIVE NM_Standalone (0). An unknown net mode is
-- never treated as offline play; it needs the explicit trusted-LAN opt-in. An online
-- session observed earlier in the world blocks the fallback entirely.
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1, net_mode = 0 }, true, policy_cfg)
assert_eq(p_ok, true, "allow standalone solo offline")
assert_eq(p_reason, "offline_local_authority", "standalone offline reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1, net_mode = 1 }, true, policy_cfg)
assert_eq(p_ok, false, "block non-standalone solo without session")
assert_eq(p_reason, "unverified_multiplayer_session", "non-standalone reason")

-- AUDIT-07: an UNKNOWN net mode is NOT proof of offline play. Only a positive
-- NM_Standalone signal satisfies the default offline policy; the number of
-- consecutive "no session" reads (or a solo player count) must not change that.
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1 }, true, policy_cfg)
assert_eq(p_ok, false, "AUDIT-07: unknown net mode blocks on the first refresh")
assert_eq(p_reason, "session_unverified_offline", "AUDIT-07: unknown net mode reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      no_session_streak = 2 }, true, policy_cfg)
assert_eq(p_ok, false, "AUDIT-07: unknown net mode + 2 absent refreshes still blocked")
assert_eq(p_reason, "session_unverified_offline", "AUDIT-07: unknown net mode streak 2 reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      no_session_streak = 3, saw_session = false }, true, policy_cfg)
assert_eq(p_ok, false, "AUDIT-07: unknown net mode + stable absence (streak 3) stays OFF")
assert_eq(p_reason, "session_unverified_offline", "AUDIT-07: stable unknown-mode absence still fails closed")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      no_session_streak = 50, saw_session = false }, true, policy_cfg)
assert_eq(p_ok, false, "AUDIT-07: unknown net mode never becomes offline, however many retries")
assert_eq(p_reason, "session_unverified_offline", "AUDIT-07: unknown net mode after 50 retries reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      no_session_streak = 3, saw_session = false }, true, policy_lan)
assert_eq(p_ok, true, "AUDIT-07: explicit trusted-LAN opt-in allows an unverifiable solo session")
assert_eq(p_reason, "lan_unverified_allowed", "AUDIT-07: stable LAN opt-in reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      no_session_streak = 10, saw_session = true }, true, policy_cfg)
assert_eq(p_ok, false, "session seen earlier: later absence is NOT offline play")
assert_eq(p_reason, "unverified_multiplayer_session", "saw_session fail-closed reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      no_session_streak = 10, saw_session = true }, true, policy_lan)
assert_eq(p_ok, false, "AUDIT-07: saw_session blocks the LAN opt-in while the session is transiently absent")
assert_eq(p_reason, "unverified_multiplayer_session", "AUDIT-07: saw_session + LAN reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1,
      net_mode = 0, saw_session = false }, true, policy_no_solo)
assert_eq(p_ok, false, "stable offline blocked when allow_offline_solo=false")
assert_eq(p_reason, "offline_solo_disallowed", "stable offline solo disallowed reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1, net_mode = 0 }, true, policy_no_solo)
assert_eq(p_ok, false, "block standalone solo when allow_offline_solo=false")
assert_eq(p_reason, "offline_solo_disallowed", "offline_solo_disallowed reason")

-- AUDIT-08: strict IsPrivate parsing. A malformed serialized value (including a
-- string that merely CONTAINS "true") must map to nil so the policy blocks with
-- privacy_unknown_blocked; real booleans and exact tokens behave as expected.
local priv = SizeMath.parse_private_setting
assert_eq(priv(true, nil), true, "AUDIT-08: boolean true accepted")
assert_eq(priv(false, nil), false, "AUDIT-08: boolean false accepted")
assert_eq(priv(nil, "true"), true, "AUDIT-08: exact serialized 'true' accepted")
assert_eq(priv(nil, "True"), true, "AUDIT-08: exact serialized 'True' accepted")
assert_eq(priv(nil, "false"), false, "AUDIT-08: exact serialized 'false' accepted")
assert_eq(priv(nil, "0"), false, "AUDIT-08: exact serialized '0' accepted")
assert_eq(priv(nil, "untrue"), nil, "AUDIT-08: 'untrue' is NOT private (no substring match)")
assert_eq(priv(nil, ""), nil, "AUDIT-08: empty serialized value is unknown")
assert_eq(priv(nil, "unknown"), nil, "AUDIT-08: arbitrary text is unknown")
assert_eq(priv(nil, " true"), nil, "AUDIT-08: padded text is not an exact token")
assert_eq(priv(nil, "yes"), nil, "AUDIT-08: 'yes' is not a supported token")
assert_eq(priv("true", nil), nil, "AUDIT-08: non-boolean raw value with no text is unknown")
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true,
      is_private = priv(nil, "untrue"), session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, false, "AUDIT-08: malformed IsPrivate text blocks scaling")
assert_eq(p_reason, "privacy_unknown_blocked", "AUDIT-08: malformed IsPrivate -> privacy_unknown_blocked")
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true,
      is_private = priv(nil, "false"), session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, false, "AUDIT-08: serialized false -> public lobby")
assert_eq(p_reason, "public_lobby_blocked", "AUDIT-08: serialized false keeps the public-lobby reason distinct")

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

-- 8b. MED-22(c) / CROSS-FILE CONTRACT item 2: canonical IPC checksum golden vectors.
-- The SAME bytes are hashed by the native verifier (tests/test_native_hook.cpp
-- golden round-trip session, launched by run_tests.py) and re-derived with an
-- independent Python reference in run_tests.py; all three must agree.
--
-- Canonical rule: FNV1a-32 (init 2166136261); split on '\n'; per line strip ONE
-- trailing '\r', strip trailing spaces/tabs, skip empty / '#' / 'checksum='
-- lines; hash remaining bytes then one '\n'; EOF newline adds no line.
local golden_raw_lines = {
    "# comment",
    "",
    "a=1  ",
    "\t",
    "b=2\t",
    "checksum=deadbeef",
    "# last",
}
-- Canonicalization of the vector above yields exactly {"a=1", "b=2"}.
assert_eq(SizeMath.fnv1a_32_lines(golden_raw_lines), "58afba65",
    "FNV golden 58afba65 (comments/blank/checksum lines skipped, trailing whitespace stripped)")
assert_eq(SizeMath.fnv1a_32_lines({ "a=1", "b=2" }), "58afba65",
    "FNV golden 58afba65 (plain two-line vector)")
assert_eq(SizeMath.fnv1a_32_lines({ "a=1   \t", " b=2 " }), "d44d9bcd",
    "FNV golden d44d9bcd (trailing spaces/tabs stripped, leading space kept)")

-- File-level golden: the payload written by run_tests.py. It contains CRLF line
-- endings, comment lines, a blank line, trailing spaces/tabs, a 'checksum=' line
-- and a final data line WITHOUT a newline.
local GOLDEN_CONFIG_CHECKSUM = "9a22503b"
local golden_payload_path = _G and _G.SIZESCORE_TEST_GOLDEN_PAYLOAD_PATH
if golden_payload_path then
    local f = io.open(golden_payload_path, "rb")
    assert_true(f ~= nil, "FNV file golden: payload file exists")
    if f then
        local text = f:read("*a")
        f:close()
        -- Split on '\n'; an EOF newline adds no line.
        local raw = {}
        local i = 1
        while true do
            local j = text:find("\n", i, true)
            if j == nil then
                if i <= #text then raw[#raw + 1] = text:sub(i) end
                break
            end
            raw[#raw + 1] = text:sub(i, j - 1)
            i = j + 1
        end
        local file_hash = SizeMath.fnv1a_32_lines(raw)
        assert_eq(file_hash, GOLDEN_CONFIG_CHECKSUM,
            "FNV golden " .. GOLDEN_CONFIG_CHECKSUM .. " over the shared payload file")
        _G.SIZESCORE_TEST_FNV_GOLDEN = file_hash
    end
end

-- 9. Config schema validation and normalization.
-- LOW-17(b): raw and fallback are DIFFERENT tables, so "field copied from the
-- user config" and "field fell back to defaults" are distinguishable.
local distinct_raw = {
    enabled = true,
    rounding = "ceil",
    min_points = 0,
    hud_offset_x = -5,
}
local distinct_fallback = {
    enabled = false,
    multiplier_mode = "linear",
    size_overrides = { ["2.0"] = 3.0 },
    min_multiplier = 0.2,
    max_multiplier = 5.0,
    rounding = "floor",
    min_points = 2,
    require_private_lobby = false,
    respect_no_mods_tag = false,
    allow_offline_solo = false,
    allow_lan_without_session = true,
    allow_degraded_fallback = true,
    show_hud_badge = false,
    hud_offset_x = 11,
    hud_offset_y = 12,
    hotkey_toggle = false,
    debug_log = true,
}
local valid_cfg, valid_warns = SizeMath.validate_and_normalize_config(distinct_raw, distinct_fallback)
assert_eq(#valid_warns, 0, "distinct raw/fallback config produces 0 validation warnings")
-- Raw-specified fields are copied from the user config ...
assert_eq(valid_cfg.enabled, true, "raw enabled copied (fallback would be false)")
assert_eq(valid_cfg.rounding, "ceil", "raw rounding copied (fallback would be floor)")
assert_eq(valid_cfg.min_points, 0, "raw min_points copied (fallback would be 2)")
assert_eq(valid_cfg.hud_offset_x, -5, "raw hud_offset_x copied (fallback would be 11)")
-- ... and omitted fields really fall back to the fallback values.
assert_eq(valid_cfg.multiplier_mode, "linear", "omitted multiplier_mode falls back")
assert_near(valid_cfg.min_multiplier, 0.2, 1e-6, "omitted min_multiplier falls back")
assert_near(valid_cfg.max_multiplier, 5.0, 1e-6, "omitted max_multiplier falls back")
assert_eq(valid_cfg.require_private_lobby, false, "omitted require_private_lobby falls back")
assert_eq(valid_cfg.allow_degraded_fallback, true, "omitted allow_degraded_fallback falls back")
assert_eq(valid_cfg.hud_offset_y, 12, "omitted hud_offset_y falls back")
assert_eq(valid_cfg.hotkey_toggle, false, "omitted hotkey_toggle falls back")
assert_eq(valid_cfg.debug_log, true, "omitted debug_log falls back")
-- Shipped defaults still validate cleanly against themselves.
local default_cfg, default_warns = SizeMath.validate_and_normalize_config(SizeMath.DEFAULT_CONFIG, SizeMath.DEFAULT_CONFIG)
assert_eq(#default_warns, 0, "shipped default config produces 0 validation warnings")
assert_eq(default_cfg.rounding, "carry", "default config rounding preserved")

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

-- AUDIT-34: normalized duplicate size keys are resolved deterministically.
-- Two aliases mapping to the same canonical key but carrying DIFFERENT values are
-- ambiguous, so ALL of them are rejected with a diagnostic naming every key. The
-- outcome must not depend on pairs() enumeration order or on the Lua run.
local dup_a, dup_a_warns = SizeMath.validate_and_normalize_config({
    size_overrides = { ["0.5"] = 0.7, ["0.50"] = 0.9 },
}, SizeMath.DEFAULT_CONFIG)
local dup_b, dup_b_warns = SizeMath.validate_and_normalize_config({
    size_overrides = { ["0.50"] = 0.9, ["0.5"] = 0.7 },
}, SizeMath.DEFAULT_CONFIG)
local function count_keys(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end
assert_eq(count_keys(dup_a.size_overrides), 0, "AUDIT-34: conflicting aliases are all rejected")
assert_eq(count_keys(dup_b.size_overrides), 0, "AUDIT-34: rejection does not depend on pairs order")
assert_near(SizeMath.resolve_multiplier(0.5, dup_a), 0.5, 1e-6, "AUDIT-34: rejected aliases fall back deterministically (linear)")
assert_near(SizeMath.resolve_multiplier(0.5, dup_a), SizeMath.resolve_multiplier(0.5, dup_b), 1e-6,
    "AUDIT-34: both construction orders resolve identically")
local dup_joined_warns = table.concat(dup_a_warns, "\n")
assert_true(dup_joined_warns:find("'0.5'", 1, true) ~= nil and dup_joined_warns:find("'0.50'", 1, true) ~= nil,
    "AUDIT-34: diagnostic names both conflicting keys")
assert_eq(dup_a_warns[1], dup_b_warns[1], "AUDIT-34: warning text is deterministic across construction orders")
-- Same value under two aliases is not ambiguous: it merges to the canonical key.
local dup_same, dup_same_warns = SizeMath.validate_and_normalize_config({
    size_overrides = { ["1.5"] = 0.8, ["1.50"] = 0.8 },
}, SizeMath.DEFAULT_CONFIG)
assert_near(dup_same.size_overrides["1.5"], 0.8, 1e-6, "AUDIT-34: same-value aliases merge to the canonical key")
assert_eq(count_keys(dup_same.size_overrides), 1, "AUDIT-34: same-value aliases produce exactly one entry")
assert_eq(#dup_same_warns, 1, "AUDIT-34: same-value alias emits only the numeric-key normalization warning")

-- AUDIT-18: locale-invariant IPC decimals. Lua's string.format follows the C
-- locale, so German_Germany.1252 turns 0.5000 into 0,5000 and the native parser
-- (invariant C locale) rejects the row. format_invariant must emit '.' bytes
-- without changing the global locale, and a native-style strict parser must
-- reject a comma decimal.
local comma_locale = nil
if type(os.setlocale) == "function" then
    local previous_locale = os.setlocale(nil)
    for _, candidate in ipairs({ "German_Germany.1252", "de_DE.UTF-8", "de_DE", "German" }) do
        if os.setlocale(candidate) then
            comma_locale = candidate
            break
        end
        os.setlocale(previous_locale or "C")
    end
end
assert_true(comma_locale ~= nil, "AUDIT-18: a comma decimal locale is available for the round-trip test")
local locale_raw = string.format("%.4f", 0.5)
assert_eq(locale_raw, "0,5000", "AUDIT-18: the comma locale really makes string.format emit ',' (precondition)")
assert_eq(SizeMath.format_invariant(0.5, 4), "0.5000", "AUDIT-18: format_invariant emits '.' under a comma locale")
assert_true(SizeMath.format_invariant(0.5, 4):find(",", 1, true) == nil,
    "AUDIT-18: invariant payload bytes contain no ','")
assert_eq(SizeMath.format_invariant(1234.5678, 2), "1234.57", "AUDIT-18: invariant formatting keeps sign/digits/exponent-free layout")
-- Restore the C locale before any locale-sensitive parsing (tonumber) below.
if type(os.setlocale) == "function" then os.setlocale("C") end
assert_eq(string.format("%.4f", 0.5), "0.5000", "AUDIT-18: C locale restored after the round trip")
-- Reference implementation of the native side's invariant decimal parser.
local function native_parse_invariant_decimal(s)
    if type(s) ~= "string" or not s:match("^%-?%d+%.%d+$") then return nil end
    return tonumber(s)
end
assert_eq(native_parse_invariant_decimal("0,5000"), nil, "AUDIT-18: native-style parser rejects a comma decimal")
assert_eq(native_parse_invariant_decimal("0.5000"), 0.5, "AUDIT-18: native-style parser accepts the invariant decimal")
assert_near(native_parse_invariant_decimal(SizeMath.format_invariant(45, 4)), 45, 1e-6,
    "AUDIT-18: round trip emits bytes the native parser accepts with the same value")

-- =========================================================================
-- AUDIT 1.1.4 REGRESSIONS (math / policy helpers)
-- =========================================================================

-- AUDIT-17: deterministic DECIMAL midpoint rounding for override keys.
assert_eq(SizeMath.normalize_size_key(1.005), "1.01",
    "AUDIT-17: the decimal midpoint 1.005 rounds half-up, not down")
assert_eq(SizeMath.normalize_size_key(1.015), "1.02",
    "AUDIT-17: the decimal midpoint 1.015 rounds half-up, not down")
assert_eq(SizeMath.normalize_size_key(0.004), nil,
    "AUDIT-17: a size that normalizes to zero is rejected (sizes are positive)")
assert_eq(SizeMath.normalize_size_key(0.5), "0.5", "AUDIT-17: 0.5 keeps its key")
assert_eq(SizeMath.normalize_size_key(1.0), "1.0", "AUDIT-17: 1.0 keeps the one-decimal integer form")
assert_eq(SizeMath.normalize_size_key(1.4), "1.4", "AUDIT-17: 1.4 keeps its key")
assert_eq(SizeMath.normalize_size_key(1.25), "1.25", "AUDIT-17: 1.25 keeps the two-decimal form")
assert_eq(SizeMath.normalize_size_key(1.4), SizeMath.normalize_size_key("1.4" and tonumber("1.4") or nil),
    "AUDIT-17: equivalent numeric inputs normalize identically")
assert_eq(SizeMath.normalize_size_key(1.005), SizeMath.normalize_size_key(tonumber("1.005")),
    "AUDIT-17: a numeric-string midpoint normalizes exactly like the number")
assert_eq(SizeMath.normalize_size_key(-1.0), nil, "AUDIT-17: negative sizes are rejected")
assert_eq(SizeMath.normalize_size_key(0), nil, "AUDIT-17: zero is rejected")

-- AUDIT-06: whitespace-only session tags are UNKNOWN (fail closed).
assert_eq(SizeMath.normalize_session_tag("   "), nil, "AUDIT-06: three spaces are not a tag")
assert_eq(SizeMath.normalize_session_tag("\t\t"), nil, "AUDIT-06: tabs are not a tag")
assert_eq(SizeMath.normalize_session_tag("\n"), nil, "AUDIT-06: a newline is not a tag")
assert_eq(SizeMath.normalize_session_tag(""), nil, "AUDIT-06: an empty string is not a tag")
assert_eq(SizeMath.normalize_session_tag("  SearchTag_36  "), "SearchTag_36",
    "AUDIT-06: a real tag is trimmed, not rejected")
assert_eq(SizeMath.normalize_session_tag(nil), nil, "AUDIT-06: nil is not a tag")
local base_policy_cfg = {
    enabled = true,
    require_private_lobby = true,
    respect_no_mods_tag = true,
    allow_offline_solo = true,
    allow_lan_without_session = false,
}
local function policy_with_tag(tag)
    return SizeMath.evaluate_session_policy({
        state = "ok",
        has_session = true,
        settings_complete = true,
        is_private = true,
        session_tag = tag,
        player_count = 2,
        net_mode = 3,
    }, true, base_policy_cfg)
end
local ok_space, reason_space = policy_with_tag("   ")
assert_eq(ok_space, false, "AUDIT-06: a whitespace-only tag is blocked")
assert_eq(reason_space, "session_tag_unknown_blocked", "AUDIT-06: the block reason is session_tag_unknown_blocked")
local ok_tab, reason_tab = policy_with_tag("\t")
assert_eq(ok_tab, false, "AUDIT-06: a tab-only tag is blocked")
assert_eq(reason_tab, "session_tag_unknown_blocked", "AUDIT-06: tab reason is session_tag_unknown_blocked")
local ok_nl, reason_nl = policy_with_tag("\n")
assert_eq(ok_nl, false, "AUDIT-06: a newline-only tag is blocked")
assert_eq(reason_nl, "session_tag_unknown_blocked", "AUDIT-06: newline reason is session_tag_unknown_blocked")
local ok_valid, reason_valid = policy_with_tag("SearchTag_36")
assert_eq(ok_valid, true, "AUDIT-06: a valid supported tag still passes")
assert_eq(reason_valid, "private_lobby_allowed", "AUDIT-06: the valid-tag reason is unchanged")

-- AUDIT-18: the no-mods identifier is matched, not matched as a substring.
assert_eq(SizeMath.session_tag_blocks_mods("SearchTag_37"), true,
    "AUDIT-18: the exact SearchTag_37 is blocked")
assert_eq(SizeMath.session_tag_blocks_mods("SearchTag_370"), false,
    "AUDIT-18: SearchTag_370 is a different identifier and is not blocked")
assert_eq(SizeMath.session_tag_blocks_mods("SearchTag_36,SearchTag_37"), true,
    "AUDIT-18: a list containing the exact tag is blocked")
assert_eq(SizeMath.session_tag_blocks_mods("SearchTag_36"), false,
    "AUDIT-18: an unrelated tag is allowed")
assert_eq(SizeMath.session_tag_blocks_mods("SearchTag_37_SearchTag_5"), true,
    "AUDIT-18: a concatenated no-mods identifier stays blocked (fail-closed)")
local ok370, reason370 = policy_with_tag("SearchTag_370")
assert_eq(ok370, true, "AUDIT-18: SearchTag_370 passes the policy")
assert_eq(reason370, "private_lobby_allowed", "AUDIT-18: SearchTag_370 reason is private_lobby_allowed")
local ok37, reason37 = policy_with_tag("SearchTag_37")
assert_eq(ok37, false, "AUDIT-18: the exact SearchTag_37 is still blocked")
assert_eq(reason37, "search_tag_37_no_mods", "AUDIT-18: the SearchTag_37 reason is preserved")

-- AUDIT-13: one multiplier precision rule shared by Lua scoring and the native
-- hook (which receives 4-decimal IPC values).
local precision_cfg = {
    enabled = true,
    multiplier_mode = "linear",
    min_multiplier = 0.1,
    max_multiplier = 10.0,
}
assert_eq(SizeMath.quantize_multiplier(1.39999), 1.4,
    "AUDIT-13: 1.39999 quantizes to the 4-decimal IPC value 1.4")
assert_eq(SizeMath.quantize_multiplier(1.4), 1.4, "AUDIT-13: 1.4 is unchanged")
assert_eq(SizeMath.quantize_multiplier(1.40001), 1.4,
    "AUDIT-13: 1.40001 quantizes to the same 4-decimal IPC value 1.4")
assert_eq(SizeMath.resolve_multiplier(1.39999, precision_cfg), 1.4,
    "AUDIT-13: resolve_multiplier applies the shared precision rule")
assert_eq(SizeMath.resolve_multiplier(1.40001, precision_cfg), 1.4,
    "AUDIT-13: a value above the midpoint resolves to the same multiplier")
-- Repeated awards: Lua and the native formula must agree exactly (45 at x1.4 = 63).
local lua_pts_14, carry_14 = SizeMath.scale_points(45, SizeMath.resolve_multiplier(1.39999, precision_cfg), 0.0, "carry", 0)
assert_eq(lua_pts_14, 63, "AUDIT-13: 45 points at the quantized x1.4 award 63 (not 62)")
assert_near(carry_14, 0.0, 1e-9, "AUDIT-13: no residual carry at an exact multiplier")
local lua_pts_exact, carry_exact = SizeMath.scale_points(45, 1.4, 0.0, "carry", 0)
assert_eq(lua_pts_exact, lua_pts_14,
    "AUDIT-13: the quantized and the exact x1.4 produce the same award")
-- carry conservation over two awards still holds at the shared precision.
local c1 = 0.0
local a1, nc1 = SizeMath.scale_points(45, 0.5, c1, "carry", 0)
local a2, nc2 = SizeMath.scale_points(45, 0.5, nc1, "carry", 0)
assert_eq(a1 + a2, 45, "AUDIT-13: carry conservation is preserved (22 + 23 = 45)")
assert_near(nc2, 0.0, 1e-6, "AUDIT-13: the carry settles to zero after two awards")

print(string.format("SizeMath checks=%d failures=%d", checks, failures))
if failures > 0 then os.exit(1) end
