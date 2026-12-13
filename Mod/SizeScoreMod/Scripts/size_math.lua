-- Pure Lua math, size parsing, config validation, checksums, scaling, and session policy helpers.
-- Designed to have zero UE4SS runtime dependencies so it can be unit-tested offline.

local M = {}

-- LOW-1 / CROSS-FILE CONTRACT v1.1.2: the single source of truth for the mod
-- version. main.lua logs it at startup, stamps it into runtime\status.txt and
-- tests read it from here (keep in sync with thunderstore.toml).
M.VERSION = "1.1.4"

M.MAX_BASE_POINTS = 1000000

M.DEFAULT_CONFIG = {
    enabled = true,
    multiplier_mode = "linear_with_overrides",
    size_overrides = {},
    min_multiplier = 0.1,
    max_multiplier = 10.0,
    rounding = "carry",
    min_points = 0,
    require_private_lobby = true,
    respect_no_mods_tag = true,
    allow_offline_solo = true,
    allow_lan_without_session = false,
    allow_degraded_fallback = false,
    show_hud_badge = true,
    hud_offset_x = 24,
    hud_offset_y = 22,
    hotkey_toggle = "F7",
    debug_log = false,
}

local VALID_MULTIPLIER_MODES = {
    linear = true,
    linear_with_overrides = true,
    table = true,
}

local VALID_ROUNDING_MODES = {
    carry = true,
    round = true,
    floor = true,
    ceil = true,
}

local BOOLEAN_KEYS = {
    "enabled",
    "require_private_lobby",
    "respect_no_mods_tag",
    "allow_offline_solo",
    "allow_lan_without_session",
    "allow_degraded_fallback",
    "show_hud_badge",
    "debug_log",
}

local function is_finite_number(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function clamp(val, lo, hi)
    if val < lo then return lo end
    if val > hi then return hi end
    return val
end

--- AUDIT-18: locale-invariant decimal formatting for every IPC field.
--- Lua's string.format("%f") uses the process C locale, so under e.g.
--- German_Germany.1252 it emits "0,5000" and the native side (which parses
--- with an invariant C locale) rejects the whole roster row. This helper keeps
--- the '.' decimal separator regardless of the active locale WITHOUT changing
--- the global locale (changing it would corrupt the game/engine formatting).
--- Returns a fixed-point string with `decimals` fractional digits, using '.'
--- as the decimal separator; non-finite values format as zero.
function M.format_invariant(value, decimals)
    local d = tonumber(decimals) or 0
    d = math.floor(d)
    if d < 0 then d = 0 end
    if d > 6 then d = 6 end
    if not is_finite_number(value) then
        if d == 0 then return "0" end
        return "0." .. string.rep("0", d)
    end
    local s = string.format("%." .. d .. "f", value)
    -- Only the decimal separator is locale-dependent for %f; replacing ',' with
    -- '.' cannot touch sign, digits or exponent characters.
    if s:find(",", 1, true) then
        s = s:gsub(",", ".")
    end
    return s
end

--- AUDIT-08: strict parser for the serialized IsPrivate session property.
--- Accepts only a real boolean or an EXACT supported serialized value.
--- Anything else (including "untrue", "", "yes", "2", whitespace-padded
--- strings) returns nil so the caller can fail closed with
--- privacy_unknown_blocked instead of substring-matching "true".
M.SUPPORTED_BOOL_TEXT = {
    ["true"] = true,
    ["false"] = false,
    ["1"] = true,
    ["0"] = false,
}

function M.parse_private_setting(raw_bool, raw_text)
    if type(raw_bool) == "boolean" then return raw_bool end
    if type(raw_text) ~= "string" then return nil end
    -- No trimming/splitting: only the exact serialized token is accepted.
    local v = M.SUPPORTED_BOOL_TEXT[raw_text:lower()]
    if v == nil then return nil end
    return v
end

--- Compute deterministic 32-bit FNV-1a checksum over IPC lines (matching native C++).
--- MED-9 / CROSS-FILE CONTRACT v1.1.2: this normalization is the canonical rule
--- implemented byte-for-byte identically by the native verifier. For every line:
---   1. strip one trailing '\r' (CRLF-tolerant);
---   2. strip trailing spaces/tabs;
---   3. exclude the line when it is now empty, starts with '#' (comment) or starts
---      with "checksum=";
---   4. otherwise hash the remaining bytes with FNV-1a-32 (init 2166136261,
---      prime 16777619) and then hash one '\n' byte (0x0A).
--- Comments, blank lines and trailing whitespace are therefore excluded on BOTH
--- sides of the IPC boundary: a hand-added comment after the signature does not
--- invalidate it, and a stray trailing space does not change the Lua hash only.
--- The argument is an ARRAY of already-split line strings (split on '\n'); each
--- element may still carry a trailing '\r'. Returns the hash as "%08x".
function M.fnv1a_32_lines(lines)
    local h = 2166136261
    if type(lines) ~= "table" then
        return string.format("%08x", h)
    end
    for _, raw in ipairs(lines) do
        if type(raw) == "string" then
            local line = raw
            if line:sub(-1) == "\r" then
                line = line:sub(1, -2)
            end
            line = line:gsub("[ \t]+$", "")
            local skip = (line == "")
                or (line:sub(1, 1) == "#")
                or (line:sub(1, 9) == "checksum=")
            if not skip then
                for i = 1, #line do
                    h = ((h ~ string.byte(line, i)) * 16777619) & 0xFFFFFFFF
                end
                h = ((h ~ 10) * 16777619) & 0xFFFFFFFF
            end
        end
    end
    return string.format("%08x", h)
end

--- Canonical override key for a numeric body size.
--- Integer-valued sizes -> "%.1f" (e.g. 1.0), everything else -> trimmed "%.2f" (0.5, 1.5, 1.25).
---
--- AUDIT-17: the rounding rule is DECIMAL half-away-from-zero at 2 decimal places.
--- A plain `floor(v * 100 + 0.5)` is not decimal: 1.005 and 1.015 are stored as
--- 100.49999999999999 and 101.49999999999999, so true decimal midpoints rounded
--- DOWN ("1.0" / "1.01"). SIZE_KEY_EPSILON (1e-9 on the scaled value) is far below
--- the 0.5 decision boundary and far above the binary representation error, so a
--- decimal midpoint rounds up deterministically for every supported size (<= 50).
--- A size whose key would round to 0 is rejected: body sizes are strictly positive,
--- so "0.0" must never become a valid override key.
local SIZE_KEY_DECIMALS = 2
local SIZE_KEY_SCALE = 100
local SIZE_KEY_EPSILON = 1e-9

function M.normalize_size_key(size_val)
    if not is_finite_number(size_val) or size_val <= 0 then
        return nil
    end
    local scaled = size_val * SIZE_KEY_SCALE
    if not is_finite_number(scaled) then return nil end
    local rounded = math.floor(scaled + 0.5 + SIZE_KEY_EPSILON) / SIZE_KEY_SCALE
    if not is_finite_number(rounded) or rounded <= 0 then
        return nil
    end
    if math.abs(rounded - math.floor(rounded)) < 1e-9 then
        return string.format("%.1f", rounded)
    end
    local s = string.format("%." .. tostring(SIZE_KEY_DECIMALS) .. "f", rounded)
    s = s:gsub("0+$", ""):gsub("%.$", "")
    return s
end

--- Parse body size from Blueprint class / object name.
--- Examples:
---   ..._0point5_C -> 0.5
---   ..._1point5_C -> 1.5
---   BP_CustomSurvivor_1_5 -> 1.5
---   BP_Survivor_1.4_C -> 1.4
---   Cube_1.4 -> 1.4
function M.parse_size_from_class_name(name)
    if type(name) ~= "string" or name == "" then
        return nil
    end
    local clean = name:gsub("_C$", "")

    local a, b = clean:match("^([0-9]+)point([0-9]+)$")
    if not (a and b) then
        a, b = clean:match("[_%-%.](%d+)point(%d+)$")
    end
    if not (a and b) then
        a, b = clean:match("[_%-%.](%d+)point(%d+)[_%-%.]")
    end
    if a and b then
        local v = tonumber(a .. "." .. b)
        if is_finite_number(v) and v > 0 and v <= 50 then return v end
    end

    a, b = clean:match("[_%-][xX]?(%d+)_(%d+)$")
    if a and b then
        local v = tonumber(a .. "." .. b)
        if is_finite_number(v) and v > 0 and v <= 50 then return v end
    end

    -- Dotted form requires a separator/x marker and end-of-class anchor so
    -- version numbers ("Foo_UE5.6_Bar", "Build_1.2_Beta") are never misread.
    a, b = clean:match("[_%-xX](%d+)%.(%d+)$")
    if a and b then
        local v = tonumber(a .. "." .. b)
        if is_finite_number(v) and v > 0 and v <= 50 then return v end
    end

    return nil
end

--- Parse size from UI ShowText such as "x0.5", "x1.5", "1.4x", "x 1.7", "×0.5".
--- Requires an explicit x/X/× marker and anchors the full trimmed text.
function M.parse_size_from_show_text(text)
    if type(text) ~= "string" or text == "" then
        return nil
    end
    local s = text:match("^%s*(.-)%s*$"):gsub("×", "x")
    local num = s:match("^[xX]%s*(%d+%.%d+)$")
        or s:match("^[xX]%s*(%d+)$")
        or s:match("^(%d+%.%d+)%s*[xX]$")
        or s:match("^(%d+)%s*[xX]$")
    if num then
        local v = tonumber(num)
        if is_finite_number(v) and v > 0 and v <= 50 then return v end
    end
    return nil
end

--- Estimate effective body size from live Unreal capsule/mesh geometry.
--- Game baseline (Cube_1point0): CapsuleHalfHeight = 39.0, Mesh.RelativeScale3D.X = 0.6.
function M.compute_scale_from_geometry(capsule_half_height, mesh_scale_x, actor_scale_z)
    local az = (is_finite_number(actor_scale_z) and actor_scale_z > 0) and actor_scale_z or 1.0
    if is_finite_number(capsule_half_height) and capsule_half_height > 0 then
        local s = (capsule_half_height / 39.0) * az
        if s > 0.05 and s < 20.0 then
            return math.floor(s * 100 + 0.5) / 100
        end
    end
    if is_finite_number(mesh_scale_x) and mesh_scale_x > 0 then
        local s = (mesh_scale_x / 0.6) * az
        if s > 0.05 and s < 20.0 then
            return math.floor(s * 100 + 0.5) / 100
        end
    end
    if is_finite_number(actor_scale_z) and actor_scale_z > 0 and math.abs(actor_scale_z - 1.0) > 0.01 then
        return math.floor(actor_scale_z * 100 + 0.5) / 100
    end
    return nil
end

--- Validate and normalize a merged config table against defaults.
--- Returns (normalized_cfg, warnings_list). Never throws on malformed values.
function M.validate_and_normalize_config(raw_cfg, fallback)
    local base = type(fallback) == "table" and fallback or M.DEFAULT_CONFIG
    local out = {}
    local warnings = {}

    local function warn(msg)
        table.insert(warnings, msg)
    end

    if type(raw_cfg) ~= "table" then
        raw_cfg = {}
        warn("config root is not a table; using defaults")
    end

    for _, k in ipairs(BOOLEAN_KEYS) do
        local v = raw_cfg[k]
        if v == nil then
            out[k] = base[k]
        elseif type(v) == "boolean" then
            out[k] = v
        else
            out[k] = base[k]
            warn(string.format("invalid boolean for '%s' (%s); using default %s", k, tostring(v), tostring(base[k])))
        end
    end

    if VALID_MULTIPLIER_MODES[raw_cfg.multiplier_mode] then
        out.multiplier_mode = raw_cfg.multiplier_mode
    else
        out.multiplier_mode = base.multiplier_mode
        if raw_cfg.multiplier_mode ~= nil then
            warn(string.format("invalid multiplier_mode '%s'; using '%s'", tostring(raw_cfg.multiplier_mode), out.multiplier_mode))
        end
    end

    if VALID_ROUNDING_MODES[raw_cfg.rounding] then
        out.rounding = raw_cfg.rounding
    else
        out.rounding = base.rounding
        if raw_cfg.rounding ~= nil then
            warn(string.format("invalid rounding '%s'; using '%s'", tostring(raw_cfg.rounding), out.rounding))
        end
    end

    local min_m = raw_cfg.min_multiplier
    if is_finite_number(min_m) and min_m >= 0.01 and min_m <= 100.0 then
        out.min_multiplier = min_m
    else
        out.min_multiplier = base.min_multiplier
        if min_m ~= nil then
            warn(string.format("invalid min_multiplier '%s'; using %s", tostring(min_m), tostring(out.min_multiplier)))
        end
    end

    local max_m = raw_cfg.max_multiplier
    if is_finite_number(max_m) and max_m >= 0.01 and max_m <= 100.0 then
        out.max_multiplier = max_m
    else
        out.max_multiplier = base.max_multiplier
        if max_m ~= nil then
            warn(string.format("invalid max_multiplier '%s'; using %s", tostring(max_m), tostring(out.max_multiplier)))
        end
    end

    if out.min_multiplier > out.max_multiplier then
        warn(string.format("min_multiplier (%s) > max_multiplier (%s); resetting both to defaults (%s, %s)",
            tostring(out.min_multiplier), tostring(out.max_multiplier),
            tostring(base.min_multiplier), tostring(base.max_multiplier)))
        out.min_multiplier = base.min_multiplier
        out.max_multiplier = base.max_multiplier
    end

    local mp = raw_cfg.min_points
    if is_finite_number(mp) and mp >= 0 and mp <= 100 and math.floor(mp) == mp then
        out.min_points = mp
    else
        out.min_points = base.min_points
        if mp ~= nil then
            warn(string.format("invalid min_points '%s'; using %s", tostring(mp), tostring(out.min_points)))
        end
    end

    for _, ok_k in ipairs({ "hud_offset_x", "hud_offset_y" }) do
        local ov = raw_cfg[ok_k]
        if is_finite_number(ov) and ov >= -4096 and ov <= 4096 then
            out[ok_k] = ov
        else
            out[ok_k] = base[ok_k]
            if ov ~= nil then
                warn(string.format("invalid %s '%s'; using %s", ok_k, tostring(ov), tostring(out[ok_k])))
            end
        end
    end

    local hk = raw_cfg.hotkey_toggle
    if hk == false or (type(hk) == "string" and hk ~= "") then
        out.hotkey_toggle = hk
    elseif hk == nil then
        out.hotkey_toggle = base.hotkey_toggle
    else
        out.hotkey_toggle = base.hotkey_toggle
        warn(string.format("invalid hotkey_toggle '%s'; using '%s'", tostring(hk), tostring(out.hotkey_toggle)))
    end

    local clean_ovr = {}
    if raw_cfg.size_overrides == nil then
        -- empty table default
    elseif type(raw_cfg.size_overrides) ~= "table" then
        warn(string.format("invalid size_overrides (expected table, got %s); using {}", type(raw_cfg.size_overrides)))
    else
        -- AUDIT-34: resolve normalized-key collisions DETERMINISTICALLY instead of
        -- letting pairs() enumeration order pick the winner. Pass 1 validates and
        -- canonicalizes every entry into a sorted candidate list; pass 2 groups by
        -- canonical key and rejects ambiguous aliases (two different values for the
        -- same normalized size) with a diagnostic naming every conflicting original
        -- key. Duplicate aliases with the SAME value are harmless and merge.
        local candidates = {}
        for k, v in pairs(raw_cfg.size_overrides) do
            local norm_k = nil
            local reject_reason = nil
            if is_finite_number(k) then
                -- Numeric Lua key: always canonicalized to the normalized size key.
                if k > 0 then
                    norm_k = M.normalize_size_key(k)
                end
                if norm_k == nil then reject_reason = "not a positive size" end
            elseif type(k) == "string" then
                if k == "" then
                    reject_reason = "empty key"
                elseif k:find("[%c|=]") then
                    -- L12: control/pipe characters break the line IPC and can never
                    -- appear in a class name or in a canonical size key.
                    reject_reason = "contains control/IPC characters, can never match a size or class name"
                elseif k:match("^%s*$") then
                    reject_reason = "whitespace-only key"
                elseif tonumber(k) ~= nil then
                    -- L12: numeric-looking string keys (e.g. "1.50") never equal a
                    -- canonical size key ("1.5") nor a class substring; normalize them
                    -- with a warning instead of silently accepting a dead entry.
                    local num = tonumber(k)
                    if is_finite_number(num) and num > 0 then
                        norm_k = M.normalize_size_key(num)
                    end
                    if norm_k == nil then
                        reject_reason = "numeric-looking key is not a positive size"
                    elseif norm_k ~= k then
                        warn(string.format("numeric-looking size_overrides key '%s' normalized to '%s'", k, norm_k))
                    end
                else
                    norm_k = k
                end
            else
                reject_reason = "unsupported key type"
            end

            if norm_k == nil then
                warn(string.format("ignoring size_overrides key '%s' (%s)", tostring(k), tostring(reject_reason or "invalid")))
            elseif not is_finite_number(v) or v <= 0 or v > 100.0 then
                warn(string.format("ignoring invalid size_overrides[%s] value '%s'", tostring(k), tostring(v)))
            else
                candidates[#candidates + 1] = { norm = norm_k, orig = tostring(k), val = v }
            end
        end

        table.sort(candidates, function(a, b)
            if a.norm ~= b.norm then return a.norm < b.norm end
            return a.orig < b.orig
        end)

        local idx = 1
        while idx <= #candidates do
            local last = idx
            local first_val = candidates[idx].val
            local conflict = false
            while last + 1 <= #candidates and candidates[last + 1].norm == candidates[idx].norm do
                last = last + 1
                if candidates[last].val ~= first_val then conflict = true end
            end
            if conflict then
                local originals = {}
                for x = idx, last do
                    originals[#originals + 1] = "'" .. candidates[x].orig .. "'"
                end
                warn(string.format(
                    "size_overrides keys %s normalize to the same key '%s' with different values; ignoring all of them (ambiguous alias)",
                    table.concat(originals, ", "), candidates[idx].norm))
            else
                clean_ovr[candidates[idx].norm] = first_val
            end
            idx = last + 1
        end
    end
    out.size_overrides = clean_ovr

    for k in pairs(raw_cfg) do
        if out[k] == nil and k ~= "size_overrides" then
            warn(string.format("ignoring unknown config key '%s'", tostring(k)))
        end
    end

    return out, warnings
end

--- Resolve final multiplier for a given body size, config, and optional class name.
function M.resolve_multiplier(size_val, cfg, class_name)
    cfg = type(cfg) == "table" and cfg or {}
    local mode = VALID_MULTIPLIER_MODES[cfg.multiplier_mode] and cfg.multiplier_mode or "linear_with_overrides"
    local overrides = type(cfg.size_overrides) == "table" and cfg.size_overrides or {}
    local min_m = (is_finite_number(cfg.min_multiplier) and cfg.min_multiplier >= 0.01) and cfg.min_multiplier or 0.1
    local max_m = (is_finite_number(cfg.max_multiplier) and cfg.max_multiplier <= 100.0) and cfg.max_multiplier or 10.0
    if min_m > max_m then
        min_m = 0.1
        max_m = 10.0
    end

    local mult = nil
    if mode ~= "linear" then
        if type(class_name) == "string" and class_name ~= "" then
            -- Collect deterministic non-numeric class substring overrides:
            -- longest pattern first, lexicographical tie-breaker.
            local matches = {}
            for pat, val in pairs(overrides) do
                if type(pat) == "string" and is_finite_number(val) and val > 0 and tonumber(pat) == nil and pat ~= "" then
                    if class_name:find(pat, 1, true) then
                        table.insert(matches, { pat = pat, val = val })
                    end
                end
            end
            if #matches > 0 then
                table.sort(matches, function(a, b)
                    if #a.pat ~= #b.pat then
                        return #a.pat > #b.pat
                    end
                    return a.pat < b.pat
                end)
                mult = matches[1].val
            end
        end
        if not mult and is_finite_number(size_val) then
            local key = M.normalize_size_key(size_val)
            if key and is_finite_number(overrides[key]) and overrides[key] > 0 then
                mult = overrides[key]
            end
        end
    end

    if not mult then
        if mode == "table" then
            mult = 1.0
        elseif is_finite_number(size_val) and size_val > 0 then
            mult = size_val
        else
            mult = 1.0
        end
    end

    -- AUDIT-13: one precision rule for scoring, IPC and the HUD. Quantize the final
    -- multiplier to the 4 decimals the native hook actually receives.
    return M.quantize_multiplier(clamp(mult, min_m, max_m))
end

--- Scale integer base points according to multiplier, carry state, rounding, and min_points.
function M.scale_points(base_points, multiplier, carry, rounding, min_points)
    carry = is_finite_number(carry) and carry or 0.0
    if carry < 0.0 then carry = 0.0 end
    if carry > 0.999999 then carry = 0.999999 end

    if not is_finite_number(base_points) or base_points <= 0 or base_points > M.MAX_BASE_POINTS then
        return 0, carry
    end
    multiplier = (is_finite_number(multiplier) and multiplier > 0) and clamp(multiplier, 0.01, 100.0) or 1.0
    rounding = VALID_ROUNDING_MODES[rounding] and rounding or "carry"
    min_points = (is_finite_number(min_points) and min_points >= 0 and min_points <= 100) and math.floor(min_points) or 0

    local scaled_d
    local new_carry = carry

    if rounding == "round" then
        scaled_d = math.floor(base_points * multiplier + 0.5 + 1e-9)
        new_carry = 0.0
    elseif rounding == "floor" then
        scaled_d = math.floor(base_points * multiplier + 1e-9)
        new_carry = 0.0
    elseif rounding == "ceil" then
        scaled_d = math.ceil(base_points * multiplier - 1e-9)
        new_carry = 0.0
    else
        local raw = base_points * multiplier + carry
        scaled_d = math.floor(raw + 1e-9)
        new_carry = raw - scaled_d
        if new_carry < 1e-9 then new_carry = 0.0 end
        if new_carry > 0.999999 then new_carry = 0.999999 end
    end

    local scaled = math.max(0, math.floor(scaled_d))
    if min_points > 0 and base_points > 0 and scaled < min_points then
        scaled = min_points
        new_carry = 0.0
    end
    return scaled, new_carry
end

--- AUDIT-06: whitespace-trimmed session tag, or nil when the value carries no
--- readable identifier. A tag of "", "   ", "\t" or "\n" is unknown, not a valid tag.
function M.normalize_session_tag(raw)
    if type(raw) ~= "string" then return nil end
    local trimmed = raw:match("^%s*(.-)%s*$")
    if trimmed == nil or trimmed == "" then return nil end
    return trimmed
end

--- The session identifier that forbids mods in this game.
M.NO_MODS_SESSION_TAG = "SearchTag_37"

--- AUDIT-18: does this (already trimmed) tag list contain the no-mods identifier?
--- The tag is treated as a list of identifiers separated by whitespace, commas,
--- semicolons or pipes, so a different identifier that merely starts with the same
--- text ("SearchTag_370") is NOT the no-mods tag. Concatenated identifiers without
--- a separator are still blocked (fail-closed): only a following DIGIT continues
--- the identifier, and the documented constraint is preserved exactly.
function M.session_tag_blocks_mods(tag)
    local t = M.normalize_session_tag(tag)
    if not t then return false end
    local needle = M.NO_MODS_SESSION_TAG
    local pos = 1
    while true do
        local s, e = t:find(needle, pos, true)
        if not s then return false end
        local next_char = t:sub(e + 1, e + 1)
        if next_char == "" or next_char:match("%d") == nil then
            return true
        end
        pos = e + 1
    end
end

--- AUDIT-13: shared Lua/native multiplier precision.
--- The IPC file transmits multipliers with 4 decimals (format_invariant(mult, 4))
--- and the native hook scales with the transmitted value. Lua must therefore round
--- the multiplier to the SAME 4 decimals before scoring, carry, acknowledgement
--- snapshots, hysteresis and the HUD; otherwise a raw size such as 1.39999 would
--- be scored as 1.39999 by Lua but as 1.4000 by the native hook (62 vs 63 points).
M.MULTIPLIER_DECIMALS = 4
local MULTIPLIER_SCALE = 10000

function M.quantize_multiplier(mult)
    if not is_finite_number(mult) then return 1.0 end
    local scaled = mult * MULTIPLIER_SCALE
    if not is_finite_number(scaled) then return 1.0 end
    local q = math.floor(scaled + 0.5 + 1e-9) / MULTIPLIER_SCALE
    if not is_finite_number(q) or q <= 0 then return 1.0 end
    -- Keep the documented clamp floor identical to scale_points (0.01).
    if q < 0.01 then q = 0.01 end
    return q
end

--- Session inspection states that must always fail closed.
--- C1: the single legacy `session_inspect_failed` reason is split into these
--- precise states so the log/HUD/status file tells the user exactly what failed.
M.SESSION_FAILURE_STATES = {
    no_subsystem = true,
    get_value_failed = true,
    settings_missing = true,
    settings_empty = true,
    settings_iter_failed = true,
    read_error = true,
}

--- Evaluate whether scaling should be enabled given authority, session settings, and config.
--- Fail-closed whenever online/multiplayer session settings cannot be verified.
function M.evaluate_session_policy(session_info, has_authority, cfg)
    cfg = type(cfg) == "table" and cfg or {}
    if not cfg.enabled then
        return false, "disabled_by_config"
    end
    if not has_authority then
        return false, "not_authority"
    end
    if type(session_info) ~= "table" then
        return false, "session_inspect_failed"
    end

    -- C1: report the precise inspection failure instead of a single generic reason.
    if M.SESSION_FAILURE_STATES[session_info.state] then
        return false, session_info.state
    end
    if session_info.state == "active" and session_info.settings_complete == false then
        return false, "settings_iter_failed"
    end

    if not session_info.has_session then
        if type(session_info.player_count) ~= "number" then
            return false, "player_count_unknown"
        end
        local lan_opt_in = (cfg.allow_lan_without_session == true)
        if session_info.player_count > 1 then
            if not lan_opt_in then
                return false, "unverified_multiplayer_session"
            end
            return true, "lan_unverified_allowed"
        end

        -- AUDIT-07: "no session object" is NOT proof of offline play. Only a
        -- POSITIVE NM_Standalone signal (numeric ENetMode 0) satisfies the default
        -- offline-only policy. This game does not always expose the net mode to
        -- Lua, so unknown net mode must stay OFF (a listen server can show no
        -- session and one player before peers/session metadata become visible).
        -- The explicit trusted-LAN opt-in (allow_lan_without_session) is the only
        -- way to scale in an unverifiable session.
        local net_mode = session_info.net_mode
        if type(net_mode) == "number" then
            if net_mode ~= 0 then
                if not lan_opt_in then
                    return false, "unverified_multiplayer_session"
                end
                return true, "lan_unverified_allowed"
            end
            -- Confirmed NM_Standalone.
            if cfg.allow_offline_solo == false then
                return false, "offline_solo_disallowed"
            end
            return true, "offline_local_authority"
        end

        -- Net mode unknown: a session observed earlier in this world means the
        -- current absence is a transient gap, never offline play.
        if session_info.saw_session == true then
            return false, "unverified_multiplayer_session"
        end
        if lan_opt_in then
            return true, "lan_unverified_allowed"
        end
        -- AUDIT-07: no positive standalone signal and no opt-in -> fail closed.
        return false, "session_unverified_offline"
    end

    if cfg.require_private_lobby ~= false then
        if session_info.is_private == false then
            return false, "public_lobby_blocked"
        end
        if session_info.is_private ~= true then
            return false, "privacy_unknown_blocked"
        end
    end

    if cfg.respect_no_mods_tag ~= false then
        if session_info.supports_mods == false then
            return false, "lobby_no_mods"
        end
        -- H2/AUDIT-06: an empty or whitespace-only tag is NOT a known tag. A failed
        -- conversion used to produce "" (and three spaces used to pass) which then
        -- counted as "mods supported" - a fail-open. Unknown tags fail closed.
        local tag = M.normalize_session_tag(session_info.session_tag)
        if not tag then
            return false, "session_tag_unknown_blocked"
        end
        -- AUDIT-18: match the identifier, not an arbitrary substring: a substring
        -- test also blocked the different tag "SearchTag_370".
        if M.session_tag_blocks_mods(tag) then
            return false, "search_tag_37_no_mods"
        end
    end

    return true, "private_lobby_allowed"
end

-- WBP_LookPoint popup color thresholds (mirrored by the game UI).
M.POPUP_TIER_GREEN_MAX = 25
M.POPUP_TIER_CYAN_MAX = 40

--- Classify an observation amount into the game's popup tier (reference helper for tests/diagnostics).
function M.classify_popup_tier(points)
    if points > M.POPUP_TIER_CYAN_MAX then return "orange" end
    if points > M.POPUP_TIER_GREEN_MAX then return "cyan" end
    return "green"
end

return M
