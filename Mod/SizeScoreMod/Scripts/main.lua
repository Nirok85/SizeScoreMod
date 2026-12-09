-- SizeScoreMod — Multiplayer Size-Based Hider Score Multiplier for MECCHA CHAMELEON
-- Scales Survivor observation points on the Host/Server BEFORE AddtoViewDatas(Server) executes,
-- ensuring authoritative LookState, WBP_LookPoint popups, tier colors/SFX, Hunter trails,
-- WatchRanking leaderboards, Chicken winners, and TeamBattle results stay 100% synchronized
-- across both modded and vanilla clients.

local function resolve_mod_root()
    local src = debug.getinfo(1, "S").source or ""
    if src:sub(1, 1) == "@" then src = src:sub(2) end
    src = src:gsub("/", "\\")
    local root = src:match("^(.*)\\[Ss][Cc][Rr][Ii][Pp][Tt][Ss]\\main%.lua$")
    if root and root ~= "" then return root end
    return "ue4ss\\Mods\\SizeScoreMod"
end

local MOD_ROOT = resolve_mod_root()
local SizeMath = dofile(MOD_ROOT .. "\\Scripts\\size_math.lua")
local Config = {}

--- Shallow/recursive merge: values from `src` override `dst`.
local function merge_config(dst, src)
    if type(src) ~= "table" then return dst end
    for k, v in pairs(src) do
        if type(v) == "table" and type(dst[k]) == "table" then
            merge_config(dst[k], v)
        else
            dst[k] = v
        end
    end
    return dst
end

local function load_config()
    -- Built-in defaults are the last-resort fallback (also used if a shipped
    -- config file is missing/corrupt).
    local defaults = {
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
    -- Shipped defaults (overwritten on every update, so NEW keys always apply).
    local ok_def, def = pcall(dofile, MOD_ROOT .. "\\Scripts\\config_defaults.lua")
    if ok_def and type(def) == "table" then merge_config(defaults, def) end
    -- User overrides (preserved across updates).
    local ok_user, user = pcall(dofile, MOD_ROOT .. "\\Scripts\\config.lua")
    if ok_user and type(user) == "table" then merge_config(defaults, user) end
    Config = defaults
end

load_config()

local function log(msg)
    print("[SizeScoreMod] " .. tostring(msg) .. "\n")
end

local function dlog(msg)
    if Config.debug_log then
        print("[SizeScoreMod:debug] " .. tostring(msg) .. "\n")
    end
end

local function is_valid(obj)
    if not obj then return false end
    local ok, res = pcall(function() return obj:IsValid() end)
    return ok and res == true
end

local function addr_hex(obj)
    if not is_valid(obj) then return nil end
    local ok, addr = pcall(function() return obj:GetAddress() end)
    if ok and type(addr) == "number" and addr > 0 then
        return string.format("%X", addr)
    end
    return nil
end

local function sanitize_label(s)
    s = tostring(s or ""):gsub("[\r\n|]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if #s > 36 then s = s:sub(1, 36) end
    return s
end

-- ESlateVisibility: Visible=0, Collapsed=1, Hidden=2, HitTestInvisible=3,
-- SelfHitTestInvisible=4. (Value 2 is Hidden, not Collapsed — the old inline
-- comments were wrong even though the visual result is the same for an overlay.)
local VIS_HIDDEN = 2
local VIS_HIT_TEST_INVISIBLE = 3

-- Runtime State
local State = {
    RuntimeEnabled = true,
    Native = {
        Loaded = false,
        AbiOk = false,
        AbiStatus = "uninitialized",
        EnsureHook = nil,
        Configure = nil,
        SyncMultipliers = nil,
        ResetStats = nil,
        WriteStats = nil,
        Disable = nil,
    },
    Hooked = {},
    DegradedMode = false,
    FallbackDisabledReason = nil,
    ClassSizeMap = {},
    VariationsLoaded = false,
    LastSizeByPS = {},       -- [psHex] = { size, mult, class_name, label }
    FallbackCarry = {},      -- [psHex] = float (only in explicit DegradedMode)
    RoundToken = 1,
    LastWorldAddr = nil,
    LastMainPhase = -1,
    LastConfigSig = "",
    LastMultSig = "",
    PolicyAllowed = false,
    PolicyReason = "initializing",
    LastPolicyLog = "",
    -- Session policy is expensive to inspect (FindFirstOf + TMap walk). Cache it
    -- and refresh on a tick cadence, on GameState or player-count change, or when forced.
    SessionCache = { info = nil, tick = 0, players = -1 },
    SyncTick = 0,
    WriteWarned = false,
    Hud = {
        Widget = nil,
        Border = nil,
        Text = nil,
        WorldAddr = nil,
        LastText = "",
        LastColorSig = "",
    },
    HotkeyBound = false,
    LoopRunning = false,
}

local function read_native_stats_status()
    local sf = io.open(MOD_ROOT .. "\\runtime\\stats.txt", "r")
    if not sf then return nil end
    local res = {}
    for line in sf:lines() do
        local k, v = line:match("^([^=]+)=(.*)$")
        if k then res[k] = v end
    end
    sf:close()
    return res
end

local function handle_native_unavailable(reason)
    State.Native.Loaded = false
    State.Native.AbiOk = false
    State.Native.AbiStatus = reason
    if Config.allow_degraded_fallback == true then
        State.DegradedMode = true
        State.FallbackDisabledReason = nil
        log("WARNING: Native pre-hook unavailable (" .. tostring(reason) .. "); DEGRADED LookState-only fallback enabled via config (popups/SFX/trails remain unscaled).")
    else
        State.DegradedMode = false
        State.FallbackDisabledReason = "native_hook_unavailable:" .. tostring(reason)
        log("ERROR: Native pre-hook unavailable (" .. tostring(reason) .. "); scaling DISABLED to avoid desynced popups/trails (set allow_degraded_fallback=true to opt into LookState-only mode).")
    end
end

-- Load native pre-hook companion DLL
local function init_native_hook()
    local dll_path = MOD_ROOT .. "\\bin\\SizeScoreHook.dll"
    local f = io.open(dll_path, "rb")
    if not f then
        handle_native_unavailable("dll_missing")
        return false
    end
    f:close()

    local ensure_fn, err = package.loadlib(dll_path, "CmdEnsureHook")
    if not ensure_fn then
        handle_native_unavailable("loadlib_failed:" .. tostring(err))
        return false
    end

    local ok_syms = true
    local syms = {
        Configure = "CmdConfigure",
        SyncMultipliers = "CmdSyncMultipliers",
        ResetStats = "CmdResetStats",
        WriteStats = "CmdWriteStats",
    }
    State.Native.EnsureHook = ensure_fn
    for k, sym in pairs(syms) do
        local fn, e = package.loadlib(dll_path, sym)
        if not fn then
            log("WARNING: Missing symbol " .. sym .. " (" .. tostring(e) .. ")")
            ok_syms = false
        else
            State.Native[k] = fn
        end
    end

    -- Optional hardening export: older DLL builds may not provide it, in which
    -- case the mod still works (absence is not an error).
    local disable_fn = package.loadlib(dll_path, "CmdDisable")
    if disable_fn then
        State.Native.Disable = disable_fn
    end

    if not ok_syms then
        handle_native_unavailable("missing_exports")
        return false
    end

    local ok_call, call_err = pcall(ensure_fn)
    if not ok_call then
        handle_native_unavailable("ensure_hook_error:" .. tostring(call_err))
        return false
    end

    pcall(State.Native.WriteStats)
    local st = read_native_stats_status()
    if not st or st.hook_registered ~= "1" or st.abi_ok ~= "1" then
        local st_reason = (st and st.abi_status) or "hook_registration_failed"
        -- Explicitly disarm so a "registered but unusable" hook never lingers.
        if State.Native.Disable then pcall(State.Native.Disable) end
        handle_native_unavailable(st_reason)
        return false
    end

    State.Native.Loaded = true
    State.Native.AbiOk = true
    State.Native.AbiStatus = st.abi_status or "ok"
    State.DegradedMode = false
    State.FallbackDisabledReason = nil
    log(string.format("Native ProcessLocalScriptFunction pre-hook armed (ue4ss=%s, abi=%s).", tostring(st.ue4ss_version or "?"), State.Native.AbiStatus))
    return true
end

local function write_text_file(path, content)
    local f, err = io.open(path, "w")
    if not f then
        if not State.WriteWarned then
            State.WriteWarned = true
            log("WARNING: cannot write " .. tostring(path) .. " (" .. tostring(err) ..
                "); native config sync is disabled until the runtime directory exists.")
        end
        dlog("write_text_file failed " .. tostring(path) .. ": " .. tostring(err))
        return false
    end
    f:write(content)
    f:flush()
    f:close()
    return true
end

-- Game object helpers
local function get_game_state()
    local gs = FindFirstOf("BP_GameState_cLeon_C")
    if is_valid(gs) then return gs end
    return nil
end

local function get_local_pc()
    local pcs = FindAllOf("PlayerController")
    if not pcs then return nil end
    for _, pc in ipairs(pcs) do
        if is_valid(pc) then
            local ok, is_local = pcall(function() return pc:IsLocalPlayerController() end)
            if ok and is_local then return pc end
        end
    end
    return nil
end

local function check_has_authority(gs)
    if not is_valid(gs) then return false end
    local ok, auth = pcall(function() return gs:HasAuthority() end)
    return ok and auth == true
end

local function read_session_info(gs)
    local info = {
        state = "no_subsystem",
        has_session = false,
        settings_complete = nil,
        player_count = nil,
        is_private = nil,
        session_tag = nil,
        supports_mods = nil,
    }
    if is_valid(gs) and gs.PlayerArray then
        local ok_cnt, cnt = pcall(function() return gs.PlayerArray:GetArrayNum() end)
        if ok_cnt and type(cnt) == "number" then
            info.player_count = cnt
        end
    end

    local sub = FindFirstOf("OnlineSessionSubsystem")
    if not is_valid(sub) then
        info.state = "no_subsystem"
        return info
    end

    local ok_res, res = pcall(function() return sub:GetSessionSettings(FName("Default")) end)
    if not ok_res then
        info.state = "read_error"
        return info
    end
    if not is_valid(res) then
        info.state = "no_session"
        return info
    end

    local ok_val, val = pcall(function() return res:GetValue() end)
    if not ok_val or not val then
        info.state = "read_error"
        return info
    end

    info.state = "active"
    info.has_session = true
    info.settings_complete = false
    local lib = StaticFindObject("/Script/OnlineSubsystemBlueprints.Default__RedpointOSSv1BlueprintFunctionLibrary")
    local ok_iter = pcall(function()
        local settings = val.Settings
        if settings and settings.ForEach then
            settings:ForEach(function(k, v)
                local key_name = k:get():ToString()
                local v_str = ""
                if is_valid(lib) then
                    pcall(function() v_str = lib:Conv_FOnlineSessionSettingBPToString(v:get()):ToString() end)
                end
                if key_name == "SessionTag" then
                    info.session_tag = v_str
                elseif key_name == "IsPrivate" then
                    local ok_b, b = pcall(function() return v:get().Data.AsBool end)
                    if ok_b and type(b) == "boolean" then
                        info.is_private = b
                    elseif v_str:lower():find("true", 1, true) then
                        info.is_private = true
                    elseif v_str:lower():find("false", 1, true) then
                        info.is_private = false
                    end
                end
            end)
            info.settings_complete = true
        end
    end)
    if not ok_iter then
        info.settings_complete = false
    end
    -- Derive the previously-dead supports_mods flag from the session tag so the
    -- policy's "lobby_no_mods" branch is reachable and consistent with the
    -- explicit SearchTag_37 check.
    if type(info.session_tag) == "string" then
        info.supports_mods = not info.session_tag:find("SearchTag_37", 1, true)
    end
    return info
end

-- Throttled session inspection: refresh when forced, when the tick budget has
-- elapsed (~2 s at the 250 ms loop cadence), or immediately when GameState or
-- player count changes. Avoids walking the OnlineSession settings on every tick.
local SESSION_CACHE_TICKS = 8
local function read_session_info_cached(gs, force)
    State.SyncTick = State.SyncTick + 1
    local cache = State.SessionCache
    local gs_addr = addr_hex(gs)
    local player_count = nil
    if is_valid(gs) and gs.PlayerArray then
        local ok_n, n = pcall(function() return gs.PlayerArray:GetArrayNum() end)
        if ok_n and type(n) == "number" then player_count = n end
    end
    local stale_time = (not cache.info) or ((State.SyncTick - (cache.tick or 0)) >= SESSION_CACHE_TICKS)
    local stale_players = (cache.players ~= player_count)
    if force or stale_time or stale_players or not gs_addr or cache.gs_addr ~= gs_addr then
        cache.info = read_session_info(gs)
        cache.tick = State.SyncTick
        cache.players = player_count
        cache.gs_addr = gs_addr
    end
    return cache.info
end

local function load_variations_from_gs(gs)
    if not is_valid(gs) then return end
    local count = 0
    local function ingest(arr)
        if not arr then return end
        local ok_n, n = pcall(function() return arr:GetArrayNum() end)
        if not ok_n or type(n) ~= "number" then return end
        for i = 1, n do
            pcall(function()
                local item = arr[i]
                local cls = item.Class_2_122E65BB4F4033C2254DE1B1CBBC67DA
                local txt = item.ShowText_5_121F4DEB4CBC58F3C3591CA00A436D2B
                if is_valid(cls) then
                    local cls_name = cls:GetFullName()
                    local show_str = txt and txt:ToString() or ""
                    local sz = SizeMath.parse_size_from_show_text(show_str) or SizeMath.parse_size_from_class_name(cls_name)
                    if sz then
                        State.ClassSizeMap[cls_name] = sz
                        count = count + 1
                    end
                end
            end)
        end
    end
    ingest(gs.SurvivorVariations)
    ingest(gs.MiniSurvivors)
    if count > 0 then
        State.VariationsLoaded = true
        dlog("Indexed " .. tostring(count) .. " body variations.")
    end
end

local function resolve_pawn_size(pawn)
    if not is_valid(pawn) then return nil, "" end
    local cls_name = ""
    local cls = nil
    local ok_c, c_res = pcall(function() return pawn:GetClass() end)
    if ok_c and is_valid(c_res) then
        cls = c_res
        pcall(function() cls_name = cls:GetFullName() end)
    end

    local class_size = State.ClassSizeMap[cls_name] or SizeMath.parse_size_from_class_name(cls_name)

    local hh = nil
    local cdo_hh = nil
    local mesh_sx = nil
    local actor_sz = 1.0
    pcall(function()
        local cap = pawn.CapsuleComponent or pawn.BodyCapsule
        if is_valid(cap) then hh = cap.CapsuleHalfHeight end
    end)
    if is_valid(cls) then
        pcall(function()
            local cdo = (cls.GetDefaultObject and cls:GetDefaultObject()) or cls.ClassDefaultObject
            if not is_valid(cdo) then
                local fname = cls:GetFullName()
                local pkg, cname = fname:match("^[^%s]+%s+([^%.]+)%.(.+)$")
                if pkg and cname then
                    cdo = StaticFindObject(pkg .. ".Default__" .. cname)
                end
            end
            if is_valid(cdo) then
                local cap = cdo.CapsuleComponent or cdo.BodyCapsule
                if is_valid(cap) then cdo_hh = cap.CapsuleHalfHeight end
            end
        end)
    end
    pcall(function()
        local mesh = pawn.Mesh
        if is_valid(mesh) and mesh.RelativeScale3D then mesh_sx = mesh.RelativeScale3D.X end
    end)
    pcall(function()
        local sc = pawn:GetActorScale3D()
        if sc and type(sc.Z) == "number" and sc.Z > 0 then actor_sz = sc.Z end
    end)

    local eff_size
    if class_size then
        local cap_ratio = 1.0
        if hh and cdo_hh and cdo_hh > 1.0 and math.abs(hh - cdo_hh) > 0.5 then
            cap_ratio = hh / cdo_hh
        end
        eff_size = math.floor(class_size * cap_ratio * actor_sz * 100 + 0.5) / 100
    else
        eff_size = SizeMath.compute_scale_from_geometry(hh, mesh_sx, actor_sz) or 1.0
    end
    return eff_size, cls_name
end

local function get_player_label(ps, fallback)
    if is_valid(ps) then
        local ok_c, cname = pcall(function() return ps.CustomPlayerName:ToString() end)
        if ok_c and cname and cname ~= "" then return sanitize_label(cname) end
        local ok_p, pname = pcall(function() return ps:GetPlayerName():ToString() end)
        if ok_p and pname and pname ~= "" then return sanitize_label(pname) end
    end
    return sanitize_label(fallback or "Hider")
end

local function is_survivor_pawn(pawn)
    if not is_valid(pawn) then return false end
    local ok_n, fname = pcall(function() return pawn:GetClass():GetFullName() end)
    if not ok_n or type(fname) ~= "string" then return false end
    if fname:find("Hunter", 1, true) then return false end
    return fname:find("Survivor", 1, true) ~= nil or fname:find("Cube_", 1, true) ~= nil
end

local function refresh_survivors(gs)
    local survivors = FindAllOf("BP_FirstPersonCharacter_cLeon_Character_Survivor_C")
    if survivors then
        for _, pawn in ipairs(survivors) do
            if is_valid(pawn) then
                local ps = nil
                pcall(function()
                    if is_valid(pawn.LastMyPlayerState) then
                        ps = pawn.LastMyPlayerState
                    elseif is_valid(pawn.PlayerState) then
                        ps = pawn.PlayerState
                    end
                end)
                local ps_hex = addr_hex(ps)
                if ps_hex then
                    local sz, cls_name = resolve_pawn_size(pawn)
                    if sz then
                        local mult = SizeMath.resolve_multiplier(sz, Config, cls_name)
                        State.LastSizeByPS[ps_hex] = {
                            ps = ps,
                            size = sz,
                            mult = mult,
                            class_name = cls_name,
                            label = get_player_label(ps, cls_name),
                        }
                    end
                end
            end
        end
    end

    -- Secondary sweep over GameState.PlayerArray for any custom survivor subclass pawns
    if is_valid(gs) and gs.PlayerArray then
        pcall(function()
            local arr = gs.PlayerArray
            local n = arr:GetArrayNum()
            for i = 1, n do
                local ps = arr[i]
                local ps_hex = addr_hex(ps)
                if ps_hex and is_valid(ps.PawnPrivate) and is_survivor_pawn(ps.PawnPrivate) then
                    local sz, cls_name = resolve_pawn_size(ps.PawnPrivate)
                    if sz then
                        local mult = SizeMath.resolve_multiplier(sz, Config, cls_name)
                        State.LastSizeByPS[ps_hex] = {
                            ps = ps,
                            size = sz,
                            mult = mult,
                            class_name = cls_name,
                            label = get_player_label(ps, cls_name),
                        }
                    end
                end
            end
        end)
    end
end

local function push_native_config(enabled_flag)
    if not State.Native.Loaded then return end
    local hu_fn = StaticFindObject("/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Hunter.BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server)")
    local hu_hex = addr_hex(hu_fn) or "0"
    local rounding = tostring(Config.rounding or "carry")
    local min_pts = tonumber(Config.min_points) or 0

    local sig = table.concat({ hu_hex, tostring(enabled_flag), rounding, tostring(min_pts) }, "|")
    if sig ~= State.LastConfigSig then
        local payload = string.format(
            "hu_fn=%s\nps_prop=0\npts_prop=0\nenabled=%d\nrounding=%s\nmin_points=%d\n",
            hu_hex, enabled_flag, rounding, min_pts
        )
        if write_text_file(MOD_ROOT .. "\\runtime\\config.cfg", payload) then
            pcall(State.Native.Configure)
            State.LastConfigSig = sig
            dlog("Pushed native config: " .. sig)
        end
    end
end

local function push_native_multipliers(enabled_flag)
    if not State.Native.Loaded then return end
    local lines = {
        "enabled=" .. tostring(enabled_flag),
        "round_token=" .. tostring(State.RoundToken),
    }
    local keys = {}
    for ps_hex in pairs(State.LastSizeByPS) do
        table.insert(keys, ps_hex)
    end
    table.sort(keys)
    for _, ps_hex in ipairs(keys) do
        local info = State.LastSizeByPS[ps_hex]
        if is_valid(info.ps) then
            table.insert(lines, string.format("ps=%s|%.4f|%.4f|%s", ps_hex, info.mult, info.size, info.label))
        else
            State.LastSizeByPS[ps_hex] = nil
        end
    end
    local body = table.concat(lines, "\n") .. "\n"
    if body ~= State.LastMultSig then
        if write_text_file(MOD_ROOT .. "\\runtime\\multipliers.cfg", body) then
            pcall(State.Native.SyncMultipliers)
            State.LastMultSig = body
        end
    end
end

-- HUD Badge (Host / Authority in-match clarity)
local function destroy_hud()
    if is_valid(State.Hud.Widget) then
        pcall(function() State.Hud.Widget:RemoveFromParent() end)
    end
    State.Hud.Widget = nil
    State.Hud.Border = nil
    State.Hud.Text = nil
    State.Hud.WorldAddr = nil
    State.Hud.LastText = ""
    State.Hud.LastColorSig = ""
end

local function ensure_hud(pc, world)
    local w_addr = addr_hex(world)
    if State.Hud.WorldAddr ~= w_addr then
        destroy_hud()
        State.Hud.WorldAddr = w_addr
    end
    if is_valid(State.Hud.Widget) and is_valid(State.Hud.Text) then
        return true
    end
    if not is_valid(pc) or not is_valid(world) then return false end

    local ok = pcall(function()
        local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
        local uw_cls = StaticFindObject("/Script/UMG.UserWidget")
        local canvas_cls = StaticFindObject("/Script/UMG.CanvasPanel")
        local border_cls = StaticFindObject("/Script/UMG.Border")
        local text_cls = StaticFindObject("/Script/UMG.TextBlock")
        if not (is_valid(wbl) and is_valid(uw_cls) and is_valid(canvas_cls) and is_valid(border_cls) and is_valid(text_cls)) then
            return
        end

        local uw = wbl:Create(world, uw_cls, pc)
        if not is_valid(uw) or not is_valid(uw.WidgetTree) then return end

        local root = StaticConstructObject(canvas_cls, uw.WidgetTree)
        local border = StaticConstructObject(border_cls, uw.WidgetTree)
        local txt = StaticConstructObject(text_cls, uw.WidgetTree)
        if not (is_valid(root) and is_valid(border) and is_valid(txt)) then return end

        uw.WidgetTree.RootWidget = root
        border:SetBrushColor({ R = 0.04, G = 0.06, B = 0.10, A = 0.76 })
        border:SetPadding({ Left = 12, Top = 6, Right = 12, Bottom = 6 })
        border:SetContent(txt)

        local slot = root:AddChildToCanvas(border)
        if is_valid(slot) then
            slot:SetAutoSize(true)
            slot:SetPosition({ X = Config.hud_offset_x or 24, Y = Config.hud_offset_y or 22 })
        end

        uw:AddToViewport(45)
        State.Hud.Widget = uw
        State.Hud.Border = border
        State.Hud.Text = txt
        log("HUD badge widget created.")
    end)
    return ok and is_valid(State.Hud.Widget)
end

local function update_hud(gs, pc, world, phase, mode_valid, allowed, active)
    if not Config.show_hud_badge or not is_valid(gs) or not is_valid(pc) then
        if is_valid(State.Hud.Widget) then
            pcall(function() State.Hud.Widget:SetVisibility(VIS_HIDDEN) end) -- Hidden
        end
        return
    end

    local has_auth = check_has_authority(gs)
    if not has_auth then
        if is_valid(State.Hud.Widget) then
            pcall(function() State.Hud.Widget:SetVisibility(VIS_HIDDEN) end) -- Hidden
        end
        return
    end

    local should_show = (phase == 1 or phase == 2 or phase == 3)
    if not should_show then
        if is_valid(State.Hud.Widget) then
            pcall(function() State.Hud.Widget:SetVisibility(VIS_HIDDEN) end) -- Hidden
        end
        return
    end

    if not ensure_hud(pc, world) then return end
    pcall(function() State.Hud.Widget:SetVisibility(VIS_HIT_TEST_INVISIBLE) end) -- HitTestInvisible

    local text_str = ""
    local col = { R = 0.90, G = 0.95, B = 1.0, A = 1.0 }

    local my_pawn = nil
    pcall(function() my_pawn = pc.Pawn end)
    local my_ps_hex = addr_hex(pc.PlayerState)
    local info = my_ps_hex and State.LastSizeByPS[my_ps_hex] or nil
    local count = 0
    for _ in pairs(State.LastSizeByPS) do count = count + 1 end

    if not allowed then
        text_str = string.format("SizeScore: OFF (%s)", tostring(State.PolicyReason))
        col = { R = 0.88, G = 0.42, B = 0.42, A = 1.0 }
    elseif State.DegradedMode then
        text_str = "SizeScore: DEGRADED (LookState only)"
        col = { R = 0.95, G = 0.78, B = 0.28, A = 1.0 }
    elseif not mode_valid then
        text_str = "SizeScore: IDLE (Mode N/A)"
        col = { R = 0.70, G = 0.74, B = 0.80, A = 1.0 }
    elseif phase == 1 then
        if is_valid(my_pawn) and is_survivor_pawn(my_pawn) and info then
            text_str = string.format("Size x%.2g  |  Ready (x%.2g)", info.size, info.mult)
        else
            text_str = string.format("SizeScore: READY (%d hiders)", count)
        end
        col = { R = 0.55, G = 0.82, B = 1.0, A = 1.0 }
    elseif phase == 3 then
        text_str = "SizeScore: ROUND END"
        col = { R = 0.76, G = 0.80, B = 0.86, A = 1.0 }
    elseif active then
        if is_valid(my_pawn) and is_survivor_pawn(my_pawn) and info then
            text_str = string.format("Size x%.2g  |  Score x%.2g", info.size, info.mult)
            if info.mult < 0.99 then
                col = { R = 0.35, G = 0.95, B = 0.45, A = 1.0 }
            elseif info.mult > 1.01 then
                col = { R = 1.0, G = 0.72, B = 0.22, A = 1.0 }
            else
                col = { R = 0.92, G = 0.96, B = 1.0, A = 1.0 }
            end
        else
            text_str = string.format("SizeScore: ACTIVE (%d hiders)", count)
            col = { R = 0.45, G = 0.85, B = 1.0, A = 1.0 }
        end
    else
        text_str = string.format("SizeScore: IDLE (%s)", tostring(State.PolicyReason))
        col = { R = 0.70, G = 0.74, B = 0.80, A = 1.0 }
    end

    local color_sig = string.format("%.2f,%.2f,%.2f,%.2f", col.R, col.G, col.B, col.A)
    if text_str ~= State.Hud.LastText then
        State.Hud.LastText = text_str
        pcall(function() State.Hud.Text:SetText(FText(text_str)) end)
    end
    if color_sig ~= State.Hud.LastColorSig then
        State.Hud.LastColorSig = color_sig
        pcall(function() State.Hud.Text:SetColorAndOpacity({ SpecifiedColor = col, ColorUseRule = 0 }) end)
    end
end

-- Core state synchronization (runs on GameThread)
local function sync_state(force)
    local world = nil
    local pc = get_local_pc()
    if is_valid(pc) then
        pcall(function() world = pc:GetWorld() end)
    end
    if not is_valid(world) then
        world = FindFirstOf("World")
    end

    local gs = get_game_state()
    if not is_valid(gs) then
        State.SessionCache.info = nil
        if State.LastConfigSig ~= "" then
            push_native_config(0)
            push_native_multipliers(0)
        end
        update_hud(nil, pc, world, -1, false, false, false)
        return
    end

    local w_addr = addr_hex(world)
    if w_addr and w_addr ~= State.LastWorldAddr then
        State.LastWorldAddr = w_addr
        State.RoundToken = State.RoundToken + 1
        State.FallbackCarry = {}
        State.LastSizeByPS = {}
        State.VariationsLoaded = false
    end

    if not State.VariationsLoaded or force then
        load_variations_from_gs(gs)
    end

    if State.Native.Loaded then
        local st = read_native_stats_status()
        if st and st.abi_ok == "0" then
            if State.Native.Disable then pcall(State.Native.Disable) end
            handle_native_unavailable("runtime_abi:" .. tostring(st.abi_status or "error"))
        end
    end

    local phase = -1
    local mode = -1
    pcall(function() phase = gs.MainGamePhase end)
    pcall(function() mode = gs.GameMode end)

    if phase == 2 and State.LastMainPhase ~= 2 then
        State.RoundToken = State.RoundToken + 1
        State.FallbackCarry = {}
    end
    State.LastMainPhase = phase

    local has_auth = check_has_authority(gs)
    local session_info = read_session_info_cached(gs, force)
    local runtime_cfg = {}
    for k, v in pairs(Config) do runtime_cfg[k] = v end
    runtime_cfg.enabled = (Config.enabled ~= false) and State.RuntimeEnabled

    local allowed, reason = SizeMath.evaluate_session_policy(session_info, has_auth, runtime_cfg)
    if allowed and State.FallbackDisabledReason then
        allowed = false
        reason = State.FallbackDisabledReason
    end
    State.PolicyAllowed = allowed
    State.PolicyReason = reason
    if reason ~= State.LastPolicyLog then
        State.LastPolicyLog = reason
        log("Policy state: allowed=" .. tostring(allowed) .. " reason=" .. tostring(reason))
    end

    refresh_survivors(gs)

    local mode_valid = (mode == 0 or mode == 1 or mode == 3 or mode == 4)
    local active = allowed and (phase == 2) and mode_valid
    local enabled_flag = (active and State.Native.Loaded and State.Native.AbiOk) and 1 or 0

    push_native_config(enabled_flag)
    push_native_multipliers(enabled_flag)
    update_hud(gs, pc, world, phase, mode_valid, allowed, active)
end

-- Degraded fallback ONLY when allow_degraded_fallback = true and native DLL cannot load
local function register_degraded_post_hook()
    if not State.DegradedMode or Config.allow_degraded_fallback ~= true or State.Hooked.DegradedPost then
        return
    end
    local path = "/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Hunter.BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server)"
    if not is_valid(StaticFindObject(path)) then return end
    local ok = pcall(function()
        RegisterHook(path, function(self, PlayerStates, Points)
            if not State.DegradedMode or Config.allow_degraded_fallback ~= true or not State.RuntimeEnabled then return end
            local gs = get_game_state()
            if not gs or not check_has_authority(gs) or not State.PolicyAllowed then return end
            if gs.MainGamePhase ~= 2 then return end

            local ps_arr = PlayerStates:get()
            local pt_arr = Points:get()
            local n = math.min(ps_arr:GetArrayNum(), pt_arr:GetArrayNum())
            local look = gs.LookState
            if not look then return end

            for i = 1, n do
                local ps = ps_arr[i]
                local base_pts = pt_arr[i]
                local ps_hex = addr_hex(ps)
                local info = ps_hex and State.LastSizeByPS[ps_hex] or nil
                if ps_hex and info and type(base_pts) == "number" and base_pts > 0 then
                    local carry = State.FallbackCarry[ps_hex] or 0.0
                    local scaled, nc = SizeMath.scale_points(base_pts, info.mult, carry, Config.rounding, Config.min_points)
                    State.FallbackCarry[ps_hex] = nc
                    local delta = scaled - base_pts
                    if delta ~= 0 then
                        local cur = 0
                        pcall(function()
                            local found = look:Find(ps)
                            if found and found:IsValid() then cur = found:get() end
                        end)
                        local adjusted = math.max(0, cur + delta)
                        pcall(function() look:Add(ps, adjusted) end)
                    end
                end
            end
        end)
    end)
    if ok then
        State.Hooked.DegradedPost = true
        log("Registered degraded LookState post-hook fallback.")
    end
end

local function install_lifecycle_hooks()
    local hooks = {
        { id = "ClientRestart", path = "/Script/Engine.PlayerController:ClientRestart" },
        { id = "ShowRoundWidget", path = "/Game/BluePrints/cLeon/BP_GameState_cLeon.BP_GameState_cLeon_C:ShowRoundWidget" },
        { id = "TeamModePhaseChange", path = "/Game/BluePrints/cLeon/BP_GameState_cLeon.BP_GameState_cLeon_C:TeamModePhaseChange" },
    }
    for _, h in ipairs(hooks) do
        if not State.Hooked[h.id] and is_valid(StaticFindObject(h.path)) then
            local ok = pcall(function()
                RegisterHook(h.path, function()
                    ExecuteWithDelay(100, function()
                        ExecuteInGameThread(function() sync_state(true) end)
                    end)
                end)
            end)
            if ok then State.Hooked[h.id] = true end
        end
    end

    if not State.Hooked.NotifySurvivor then
        State.Hooked.NotifySurvivor = true
        pcall(function()
            NotifyOnNewObject("/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Survivor.BP_FirstPersonCharacter_cLeon_Character_Survivor_C", function()
                ExecuteWithDelay(120, function()
                    ExecuteInGameThread(function() sync_state(true) end)
                end)
            end)
        end)
    end

    if State.DegradedMode then
        register_degraded_post_hook()
    end
end

local function toggle_runtime()
    State.RuntimeEnabled = not State.RuntimeEnabled
    log("Runtime scaling toggled -> " .. tostring(State.RuntimeEnabled))
    sync_state(true)
end

local function register_controls()
    if not State.HotkeyBound and Config.hotkey_toggle and type(Config.hotkey_toggle) == "string" and Key then
        local key_enum = Key[Config.hotkey_toggle]
        if key_enum then
            local ok = pcall(function()
                RegisterKeyBind(key_enum, function()
                    if Config.hotkey_toggle ~= false then
                        ExecuteInGameThread(toggle_runtime)
                    end
                end)
            end)
            if ok then
                State.HotkeyBound = true
                log("Bound hotkey " .. Config.hotkey_toggle .. " to toggle SizeScoreMod.")
            end
        end
    end

    pcall(function()
        RegisterConsoleCommandHandler("sizescore", function(full_cmd, args, output_dev)
            local function reply(msg)
                log(msg)
                pcall(function()
                    if output_dev and output_dev.Log then output_dev:Log(msg) end
                end)
            end
            local sub = args and args[1] and tostring(args[1]):lower() or "status"
            if sub == "toggle" then
                ExecuteInGameThread(function()
                    toggle_runtime()
                    reply("SizeScoreMod toggled: " .. (State.RuntimeEnabled and "enabled" or "disabled"))
                end)
                return true
            elseif sub == "reload" then
                ExecuteInGameThread(function()
                    load_config()
                    if not State.Native.Loaded then
                        init_native_hook()
                    end
                    sync_state(true)
                    reply("SizeScoreMod config reloaded.")
                end)
                return true
            elseif sub == "reset" then
                ExecuteInGameThread(function()
                    State.RoundToken = State.RoundToken + 1
                    State.FallbackCarry = {}
                    if State.Native.Loaded then pcall(State.Native.ResetStats) end
                    sync_state(true)
                    reply("SizeScoreMod round stats/carries reset.")
                end)
                return true
            else
                ExecuteInGameThread(function()
                    sync_state(true)
                    if State.Native.Loaded then pcall(State.Native.WriteStats) end
                    local mode_lbl = State.DegradedMode and "degraded-posthook"
                        or (State.Native.Loaded and "native-prehook" or "disabled-no-native")
                    reply(string.format("mode=%s allowed=%s (%s) round=%d",
                        mode_lbl, tostring(State.PolicyAllowed), tostring(State.PolicyReason), State.RoundToken))
                    for ps_hex, info in pairs(State.LastSizeByPS) do
                        reply(string.format("  ps=%s name=%s size=%.2f mult=%.2f", ps_hex, info.label, info.size, info.mult))
                    end
                    local sf = io.open(MOD_ROOT .. "\\runtime\\stats.txt", "r")
                    if sf then
                        for line in sf:lines() do reply("  [native] " .. line) end
                        sf:close()
                    end
                end)
                return true
            end
        end)
    end)
end

local function refresh_loop()
    ExecuteInGameThread(function()
        install_lifecycle_hooks()
        sync_state(false)
        if State.Native.Loaded then
            pcall(State.Native.WriteStats)
        end
    end)
    ExecuteWithDelay(250, refresh_loop)
end

init_native_hook()
register_controls()

ExecuteWithDelay(1000, function()
    if not State.LoopRunning then
        State.LoopRunning = true
        refresh_loop()
    end
end)

log("SizeScoreMod initialized (root=" .. MOD_ROOT .. ").")
