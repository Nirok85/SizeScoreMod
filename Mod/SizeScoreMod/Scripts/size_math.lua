-- Pure Lua math, size parsing, scaling, and session policy helpers.
-- Designed to have zero UE4SS runtime dependencies so it can be unit-tested offline.

local M = {}

local function clamp(val, lo, hi)
    if val < lo then return lo end
    if val > hi then return hi end
    return val
end

--- Canonical override key for a numeric body size.
--- Integer-valued sizes -> "%.1f" (e.g. 1.0), everything else -> trimmed "%.2f"
--- (0.5, 1.5, 1.25). The previous implementation used a convoluted
--- "is integer" test that only produced correct keys by accident; this is the
--- explicit form.
function M.normalize_size_key(size_val)
    if type(size_val) ~= "number" or size_val ~= size_val or size_val <= 0 then
        return nil
    end
    local rounded = math.floor(size_val * 100 + 0.5) / 100
    if math.abs(rounded - math.floor(rounded)) < 1e-9 then
        return string.format("%.1f", rounded)
    end
    local s = string.format("%.2f", rounded)
    s = s:gsub("0+$", ""):gsub("%.$", "")
    return s
end

--- Parse body size from Blueprint class / object name.
--- Examples:
---   ..._0point5_C -> 0.5
---   ..._1point5_C -> 1.5
---   BP_CharacterSampleSize_1_5 -> 1.5
---   Cube_1.4 -> 1.4
function M.parse_size_from_class_name(name)
    if type(name) ~= "string" or name == "" then
        return nil
    end
    local a, b = name:match("(%d+)point(%d+)")
    if a and b then
        local v = tonumber(a .. "." .. b)
        if v and v > 0 then return v end
    end
    a, b = name:match("[_%-]x?(%d+)[_%.](%d+)[^%d]*$")
    if a and b then
        local v = tonumber(a .. "." .. b)
        if v and v > 0 then return v end
    end
    -- Dotted form must be anchored to a separator/end so version-like numbers
    -- ("UE5.6") embedded in an arbitrary class name are not misread as a size.
    a, b = name:match("[_%-xX](%d+)%.(%d+)[^%d]*$")
    if a and b then
        local v = tonumber(a .. "." .. b)
        if v and v > 0 then return v end
    end
    return nil
end

--- Parse size from UI ShowText such as "x0.5", "x1.5", "1.4x", "x 1.7".
function M.parse_size_from_show_text(text)
    if type(text) ~= "string" or text == "" then
        return nil
    end
    local num = text:match("[xX×]?%s*(%d+%.%d+)") or text:match("[xX×]%s*(%d+)") or text:match("(%d+)%s*[xX×]")
    if num then
        local v = tonumber(num)
        if v and v > 0 then return v end
    end
    return nil
end

--- Estimate effective body size from live Unreal capsule/mesh geometry.
--- Game baseline (Cube_1point0): CapsuleHalfHeight = 39.0, Mesh.RelativeScale3D.X = 0.6.
function M.compute_scale_from_geometry(capsule_half_height, mesh_scale_x, actor_scale_z)
    local az = (type(actor_scale_z) == "number" and actor_scale_z > 0) and actor_scale_z or 1.0
    if type(capsule_half_height) == "number" and capsule_half_height > 0 then
        local s = (capsule_half_height / 39.0) * az
        if s > 0.05 and s < 20.0 then
            return math.floor(s * 100 + 0.5) / 100
        end
    end
    if type(mesh_scale_x) == "number" and mesh_scale_x > 0 then
        local s = (mesh_scale_x / 0.6) * az
        if s > 0.05 and s < 20.0 then
            return math.floor(s * 100 + 0.5) / 100
        end
    end
    if type(actor_scale_z) == "number" and actor_scale_z > 0 and math.abs(actor_scale_z - 1.0) > 0.01 then
        return math.floor(actor_scale_z * 100 + 0.5) / 100
    end
    return nil
end

--- Resolve final multiplier for a given body size, config, and optional class name.
function M.resolve_multiplier(size_val, cfg, class_name)
    cfg = cfg or {}
    local mode = cfg.multiplier_mode or "linear_with_overrides"
    local overrides = cfg.size_overrides or {}
    local min_m = type(cfg.min_multiplier) == "number" and cfg.min_multiplier or 0.1
    local max_m = type(cfg.max_multiplier) == "number" and cfg.max_multiplier or 10.0

    local mult = nil
    if mode ~= "linear" then
        if type(class_name) == "string" and class_name ~= "" then
            -- Collect deterministic non-numeric class substring overrides:
            -- longest pattern first, lexicographical tie-breaker.
            local matches = {}
            for pat, val in pairs(overrides) do
                if type(pat) == "string" and type(val) == "number" and tonumber(pat) == nil and pat ~= "" then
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
        if not mult and type(size_val) == "number" then
            local key = M.normalize_size_key(size_val)
            if key and type(overrides[key]) == "number" then
                mult = overrides[key]
            end
            if not mult and type(overrides[size_val]) == "number" then
                mult = overrides[size_val]
            end
        end
    end

    if not mult then
        if mode == "table" then
            mult = 1.0
        elseif type(size_val) == "number" and size_val > 0 then
            mult = size_val
        else
            mult = 1.0
        end
    end

    return clamp(mult, min_m, max_m)
end

--- Scale integer base points according to multiplier, carry state, rounding, and min_points.
function M.scale_points(base_points, multiplier, carry, rounding, min_points)
    carry = type(carry) == "number" and carry or 0.0
    if type(base_points) ~= "number" or base_points <= 0 then
        return 0, carry
    end
    multiplier = (type(multiplier) == "number" and multiplier > 0) and multiplier or 1.0
    rounding = rounding or "carry"
    min_points = type(min_points) == "number" and min_points or 0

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

--- Evaluate whether scaling should be enabled given authority, session settings, and config.
--- Fail-closed whenever online/multiplayer session settings cannot be verified.
--- session_info: {
---   state = "active" | "no_session" | "no_subsystem" | "read_error",
---   has_session = bool,
---   settings_complete = bool|nil,
---   player_count = integer|nil,
---   is_private = bool|nil,
---   session_tag = string|nil,
---   supports_mods = bool|nil,
--- }
function M.evaluate_session_policy(session_info, has_authority, cfg)
    cfg = cfg or {}
    if not cfg.enabled then
        return false, "disabled_by_config"
    end
    if not has_authority then
        return false, "not_authority"
    end
    if type(session_info) ~= "table" then
        return false, "session_inspect_failed"
    end

    if session_info.state == "no_subsystem" or session_info.state == "read_error" or session_info.settings_complete == false then
        return false, "session_inspect_failed"
    end

    if not session_info.has_session then
        if type(session_info.player_count) ~= "number" then
            return false, "player_count_unknown"
        end
        if session_info.player_count > 1 then
            -- LAN/listen games without an online session cannot be inspected for
            -- privacy/tag guarantees. Fail closed by default; allow an explicit
            -- opt-in via allow_lan_without_session for trusted LAN hosts.
            if cfg.allow_lan_without_session ~= true then
                return false, "unverified_multiplayer_session"
            end
            return true, "lan_unverified_allowed"
        end
        if cfg.allow_offline_solo == false then
            return false, "offline_solo_disallowed"
        end
        return true, "offline_local_authority"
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
        if type(session_info.session_tag) ~= "string" then
            return false, "session_tag_unknown_blocked"
        end
        if session_info.session_tag:find("SearchTag_37", 1, true) then
            return false, "search_tag_37_no_mods"
        end
    end

    return true, "private_lobby_allowed"
end

-- WBP_LookPoint popup color thresholds (mirrored by the game UI).
-- Green: <= POPUP_TIER_GREEN_MAX, Cyan: > green and <= CYAN_MAX, Orange: above.
M.POPUP_TIER_GREEN_MAX = 25
M.POPUP_TIER_CYAN_MAX = 40

--- Classify an observation amount into the game's popup tier. Kept as an
--- explicit, testable reference of the WBP_LookPoint thresholds used for
--- diagnostics (the actual coloring is done by the game after the native hook).
function M.classify_popup_tier(points)
    if points > M.POPUP_TIER_CYAN_MAX then return "orange" end
    if points > M.POPUP_TIER_GREEN_MAX then return "cyan" end
    return "green"
end

return M
