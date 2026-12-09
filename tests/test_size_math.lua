-- Unit tests for SizeScoreMod pure Lua math, deterministic overrides, rounding, and fail-closed policy.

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
assert_eq(SizeMath.parse_size_from_class_name("BP_FirstPersonCharacter_cLeon_Character_Hunter_C"), nil, "hunter has no size")

-- 2. ShowText parsing
assert_near(SizeMath.parse_size_from_show_text("x0.5"), 0.5, 1e-6, "showtext x0.5")
assert_near(SizeMath.parse_size_from_show_text("x1.5"), 1.5, 1e-6, "showtext x1.5")
assert_near(SizeMath.parse_size_from_show_text("1.7x"), 1.7, 1e-6, "showtext 1.7x")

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
-- Longest class substring wins deterministically ("Cube_0point5" over "Cube")
assert_near(SizeMath.resolve_multiplier(0.5, cfg_ovr, "BP_Survivor_Cube_0point5_C"), 0.35, 1e-6, "longest substring Cube_0point5 beats Cube")
-- Equal-length tie-breaker: lexicographically smaller key wins ("Alpha" < "Beta_")
local cfg_tie = {
    multiplier_mode = "linear_with_overrides",
    size_overrides = { ["Beta_"] = 2.0, ["Alpha"] = 3.0 },
}
assert_near(SizeMath.resolve_multiplier(1.0, cfg_tie, "AlphaBeta_1point0_C"), 3.0, 1e-6, "equal-length tie-breaker lexicographic")

-- 5. Exact fractional carry conservation (0.5x & 1.5x)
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

-- Micro-ticks (1 pt at 0.5x -> 0, 1, 0, 1)
local m1, mc1 = SizeMath.scale_points(1, 0.5, 0.0, "carry", 0)
local m2, mc2 = SizeMath.scale_points(1, 0.5, mc1, "carry", 0)
assert_eq(m1, 0, "1 * 0.5 tick 1 = 0")
assert_eq(m2, 1, "1 * 0.5 tick 2 = 1")
assert_near(mc2, 0.0, 1e-6, "micro carry resets")

-- Other rounding modes
local r1 = SizeMath.scale_points(45, 0.5, 0.0, "round", 0)
assert_eq(r1, 23, "round half-up 22.5 -> 23")
local f1 = SizeMath.scale_points(45, 1.5, 0.0, "floor", 0)
assert_eq(f1, 67, "floor 67.5 -> 67")
local ce1 = SizeMath.scale_points(45, 0.5, 0.0, "ceil", 0)
assert_eq(ce1, 23, "ceil 22.5 -> 23")

-- 6. WBP_LookPoint popup tier thresholds
assert_eq(SizeMath.classify_popup_tier(22), "green", "22 -> green")
assert_eq(SizeMath.classify_popup_tier(26), "cyan", "26 -> cyan")
assert_eq(SizeMath.classify_popup_tier(45), "orange", "45 -> orange")
assert_eq(SizeMath.classify_popup_tier(67), "orange", "67 -> orange")

-- 7. Multiplayer session safety policy (fail-closed!)
local policy_cfg = { enabled = true, require_private_lobby = true, respect_no_mods_tag = true, allow_offline_solo = true }
local p_ok, p_reason

-- Public lobby blocked
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = false, session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, false, "block public lobby")
assert_eq(p_reason, "public_lobby_blocked", "public lobby reason")

-- Missing IsPrivate fails closed
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = nil, session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, false, "block missing IsPrivate")
assert_eq(p_reason, "privacy_unknown_blocked", "missing IsPrivate reason")

-- Missing SessionTag fails closed when respect_no_mods_tag is enabled
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = true, session_tag = nil }, true, policy_cfg)
assert_eq(p_ok, false, "block missing SessionTag")
assert_eq(p_reason, "session_tag_unknown_blocked", "missing SessionTag reason")

-- SearchTag_37 blocked
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = true, session_tag = "SearchTag_37" }, true, policy_cfg)
assert_eq(p_ok, false, "block no-mods SearchTag_37")
assert_eq(p_reason, "search_tag_37_no_mods", "tag 37 reason")

-- Subsystem/read failure fails closed
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_subsystem", has_session = false, player_count = 1 }, true, policy_cfg)
assert_eq(p_ok, false, "block no_subsystem")
assert_eq(p_reason, "session_inspect_failed", "no_subsystem reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "read_error", has_session = false, player_count = 1 }, true, policy_cfg)
assert_eq(p_ok, false, "block read_error")
assert_eq(p_reason, "session_inspect_failed", "read_error reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = false, is_private = true, session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, false, "block incomplete settings")
assert_eq(p_reason, "session_inspect_failed", "incomplete settings reason")

-- Unverified multiplayer (>1 players with no_session) fails closed
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 2 }, true, policy_cfg)
assert_eq(p_ok, false, "block multi-player without session")
assert_eq(p_reason, "unverified_multiplayer_session", "multiplayer without session reason")

-- Unknown player count fails closed
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = nil }, true, policy_cfg)
assert_eq(p_ok, false, "block unknown player_count")
assert_eq(p_reason, "player_count_unknown", "unknown player_count reason")

-- Verified private mods lobby on host allowed
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = true, session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, true, "allow private mods lobby on host")

-- Non-authority client always blocked
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "active", has_session = true, settings_complete = true, is_private = true, session_tag = "SearchTag_36" }, false, policy_cfg)
assert_eq(p_ok, false, "clients do not scale")
assert_eq(p_reason, "not_authority", "client authority check")

-- True solo offline local host allowed when allow_offline_solo = true, blocked when false
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1 }, true, policy_cfg)
assert_eq(p_ok, true, "allow solo offline listen host")
local policy_no_solo = { enabled = true, require_private_lobby = true, respect_no_mods_tag = true, allow_offline_solo = false }
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 1 }, true, policy_no_solo)
assert_eq(p_ok, false, "block solo when allow_offline_solo=false")

-- 7b. supports_mods flag is now populated and reachable (was dead before)
p_ok, p_reason = SizeMath.evaluate_session_policy(
    { state = "active", has_session = true, settings_complete = true, is_private = true,
      session_tag = "SearchTag_36", supports_mods = false }, true, policy_cfg)
assert_eq(p_ok, false, "block supports_mods=false")
assert_eq(p_reason, "lobby_no_mods", "supports_mods reason")

-- 7c. LAN/listen without OnlineSession: fail-closed by default, opt-in allowed
local policy_lan = { enabled = true, require_private_lobby = true, respect_no_mods_tag = true,
                     allow_offline_solo = true, allow_lan_without_session = true }
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 2 }, true, policy_lan)
assert_eq(p_ok, true, "allow LAN when opted in")
assert_eq(p_reason, "lan_unverified_allowed", "LAN allowed reason")
p_ok, p_reason = SizeMath.evaluate_session_policy({ state = "no_session", has_session = false, player_count = 2 }, true, policy_cfg)
assert_eq(p_ok, false, "LAN blocked by default (fail-closed)")
assert_eq(p_reason, "unverified_multiplayer_session", "LAN default reason")

-- 8. normalize_size_key uses explicit canonical keys; parser is anchored
assert_eq(SizeMath.normalize_size_key(0.5), "0.5", "normalize 0.5")
assert_eq(SizeMath.normalize_size_key(1.0), "1.0", "normalize 1.0")
assert_eq(SizeMath.normalize_size_key(1.5), "1.5", "normalize 1.5")
assert_eq(SizeMath.normalize_size_key(1.25), "1.25", "normalize 1.25")
assert_eq(SizeMath.parse_size_from_class_name("Foo_UE5.6_Bar"), nil, "no false positive on version-like number")
assert_near(SizeMath.parse_size_from_class_name("BP_Survivor_1.4_C"), 1.4, 1e-6, "anchored dotted size parse")

print(string.format("SizeMath checks=%d failures=%d", checks, failures))
if failures > 0 then os.exit(1) end
