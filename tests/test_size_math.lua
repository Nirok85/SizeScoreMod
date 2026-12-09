-- Unit tests for SizeScoreMod pure Lua math, size parsing, rounding, and lobby policy
-- Can be run standalone if Lua 5.x is installed, or via test runner.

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

-- 4. Dynamic multiplier resolution
local cfg_default = { multiplier_mode = "linear_with_overrides", size_overrides = {}, min_multiplier = 0.1, max_multiplier = 10.0 }
assert_near(SizeMath.resolve_multiplier(0.5, cfg_default), 0.5, 1e-6, "mult 0.5")
assert_near(SizeMath.resolve_multiplier(1.0, cfg_default), 1.0, 1e-6, "mult 1.0")
assert_near(SizeMath.resolve_multiplier(1.4, cfg_default), 1.4, 1e-6, "mult 1.4")
assert_near(SizeMath.resolve_multiplier(1.5, cfg_default), 1.5, 1e-6, "mult 1.5")
assert_near(SizeMath.resolve_multiplier(1.7, cfg_default), 1.7, 1e-6, "mult 1.7")

local cfg_ovr = { multiplier_mode = "linear_with_overrides", size_overrides = { ["0.5"] = 0.25 }, min_multiplier = 0.1, max_multiplier = 5.0 }
assert_near(SizeMath.resolve_multiplier(0.5, cfg_ovr), 0.25, 1e-6, "override 0.5->0.25")
assert_near(SizeMath.resolve_multiplier(1.5, cfg_ovr), 1.5, 1e-6, "override fallback 1.5")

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

-- 7. Multiplayer session safety policy
local p_ok, p_reason
p_ok, p_reason = SizeMath.evaluate_session_policy({ has_session = true, is_private = false, session_tag = "SearchTag_36" }, true, cfg_default)
-- Wait: cfg_default needs enabled=true, require_private_lobby=true, respect_no_mods_tag=true
local policy_cfg = { enabled = true, require_private_lobby = true, respect_no_mods_tag = true, allow_offline_solo = true }
p_ok, p_reason = SizeMath.evaluate_session_policy({ has_session = true, is_private = false, session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, false, "block public lobby")
assert_eq(p_reason, "public_lobby_blocked", "public lobby reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ has_session = true, is_private = true, session_tag = "SearchTag_37" }, true, policy_cfg)
assert_eq(p_ok, false, "block no-mods SearchTag_37")
assert_eq(p_reason, "search_tag_37_no_mods", "tag 37 reason")

p_ok, p_reason = SizeMath.evaluate_session_policy({ has_session = true, is_private = true, session_tag = "SearchTag_36" }, true, policy_cfg)
assert_eq(p_ok, true, "allow private mods lobby on host")

p_ok, p_reason = SizeMath.evaluate_session_policy({ has_session = true, is_private = true, session_tag = "SearchTag_36" }, false, policy_cfg)
assert_eq(p_ok, false, "clients do not scale")
assert_eq(p_reason, "not_authority", "client authority check")

p_ok, p_reason = SizeMath.evaluate_session_policy({ has_session = false }, true, policy_cfg)
assert_eq(p_ok, true, "allow offline listen host")

print(string.format("SizeMath checks=%d failures=%d", checks, failures))
if failures > 0 then os.exit(1) end
