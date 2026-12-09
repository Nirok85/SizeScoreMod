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

local function log(msg)
    print("[SizeScoreMod] " .. tostring(msg) .. "\n")
end

local function dlog(msg)
    if Config.debug_log then
        print("[SizeScoreMod:debug] " .. tostring(msg) .. "\n")
    end
end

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

local function copy_defaults()
    local d = {}
    for k, v in pairs(SizeMath.DEFAULT_CONFIG) do
        if type(v) == "table" then
            local t = {}
            for tk, tv in pairs(v) do t[tk] = tv end
            d[k] = t
        else
            d[k] = v
        end
    end
    return d
end

local function load_config()
    local merged = copy_defaults()

    -- Shipped defaults (overwritten on every update, so NEW keys always apply).
    local ok_def, def = pcall(dofile, MOD_ROOT .. "\\Scripts\\config_defaults.lua")
    if ok_def and type(def) == "table" then
        merge_config(merged, def)
    elseif not ok_def then
        log("WARNING: Failed to load config_defaults.lua (" .. tostring(def) .. "); using built-in defaults.")
    elseif def ~= nil then
        log("WARNING: config_defaults.lua did not return a table; using built-in defaults.")
    end

    -- User overrides (preserved across updates).
    local ok_user, user = pcall(dofile, MOD_ROOT .. "\\Scripts\\config.lua")
    if ok_user and type(user) == "table" then
        merge_config(merged, user)
    elseif not ok_user then
        log("WARNING: Failed to load config.lua (" .. tostring(user) .. "); ignoring user overrides.")
    elseif user ~= nil then
        log("WARNING: config.lua did not return a table; ignoring user overrides.")
    end

    local clean, warnings = SizeMath.validate_and_normalize_config(merged, SizeMath.DEFAULT_CONFIG)
    Config = clean
    for _, w in ipairs(warnings) do
        log("WARNING: Config validation: " .. tostring(w))
    end
end

load_config()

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

-- ESlateVisibility: Visible=0, Collapsed=1, Hidden=2, HitTestInvisible=3, SelfHitTestInvisible=4.
local VIS_HIDDEN = 2
local VIS_HIT_TEST_INVISIBLE = 3

-- Session policy cache cadence (ticks at 250 ms loop interval):
-- shorter during lobby / transitions / blocked state so metadata changes apply promptly.
local SESSION_CACHE_TICKS_ACTIVE = 8
local SESSION_CACHE_TICKS_LOBBY = 2
local SURVIVOR_GEOM_REFRESH_TICKS = 4
local NATIVE_ABI_POLL_TICKS = 8
local HOOK_RETRY_MAX_ATTEMPTS = 12
local HOOK_RETRY_MAX_DELAY_TICKS = 32

-- Runtime State
local State = {
    RuntimeEnabled = true,
    Native = {
        Loaded = false,
        AbiOk = false,
        AbiStatus = "uninitialized",
        RestartRequired = false,
        LastStatsSeq = 0,
        InstanceId = nil,
        ConfigGen = 0,
        MultGen = 0,
        EnsureHook = nil,
        Configure = nil,
        SyncMultipliers = nil,
        ResetStats = nil,
        WriteStats = nil,
        Disable = nil,
    },
    Hooked = {},
    HookRetry = {},
    DegradedMode = false,
    FallbackDisabledReason = nil,
    ClassSizeMap = {},
    ClassMetaCache = {},     -- [clsHex] = { class_size, cdo_hh, cls_name }
    VariationsLoaded = false,
    LastSizeByPS = {},       -- [psHex] = { ps, size, mult, class_name, label }
    LastRosterSig = "",
    LastFullSurvivorTick = -100,
    FallbackCarry = {},      -- [psHex] = float (only in explicit DegradedMode)
    RoundToken = 1,
    LastWorldAddr = nil,
    LastMainPhase = -1,
    LastGameMode = -1,
    LastConfigSig = "",
    LastMultSig = "",
    CachedHunterFn = nil,
    CachedPropHex = { ps = "0", pts = "0" },
    PolicyAllowed = false,
    PolicyReason = "initializing",
    LastPolicyLog = "",
    SessionCache = { info = nil, tick = 0, players = -1, gs_addr = nil, phase = -1, mode = -1 },
    SyncTick = 0,
    LastAbiPollTick = -100,
    WriteWarned = false,
    SyncErrorWarned = false,
    Hud = {
        Widget = nil,
        Border = nil,
        Text = nil,
        WorldAddr = nil,
        LastText = "",
        LastColorSig = "",
    },
    BoundHotkeys = {},
    BoundHotkeyName = nil,
    ControlsRegistered = false,
    LoopRunning = false,
}

local function read_native_stats_status()
    local sf = io.open(MOD_ROOT .. "\\runtime\\stats.txt", "r")
    if not sf then return nil, "missing" end
    local res = {}
    local data_lines = {}
    local malformed = false
    for raw_line in sf:lines() do
        local line = raw_line:gsub("\r$", "")
        if line ~= "" then
            local k, v = line:match("^([^=]+)=(.*)$")
            if not k then
                malformed = true
                break
            end
            res[k] = v
            if k ~= "checksum" then
                table.insert(data_lines, line)
            end
        end
    end
    sf:close()

    if malformed or #data_lines == 0 then
        return nil, "corrupt"
    end
    if res.stats_seq ~= nil or res.checksum ~= nil then
        if type(res.checksum) ~= "string" or res.checksum == "" then
            return nil, "missing_checksum"
        end
        if SizeMath.fnv1a_32_lines(data_lines) ~= res.checksum then
            return nil, "checksum_mismatch"
        end
    end
    return res, nil
end

local function handle_native_unavailable(reason)
    State.Native.Loaded = false
    State.Native.AbiOk = false
    State.Native.AbiStatus = reason
    State.LastConfigSig = ""
    State.LastMultSig = ""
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

local function write_text_file(path, content)
    local tmp_path = path .. ".tmp"
    local bak_path = path .. ".bak"

    local f, err = io.open(tmp_path, "w")
    if not f then
        if not State.WriteWarned then
            State.WriteWarned = true
            log("WARNING: cannot open " .. tostring(tmp_path) .. " (" .. tostring(err) ..
                "); native config sync is disabled until the runtime directory is writable.")
        end
        dlog("write_text_file open failed " .. tostring(tmp_path) .. ": " .. tostring(err))
        return false
    end

    local ok_w, w_err = f:write(content)
    local ok_fl, fl_err = false, nil
    if ok_w then
        ok_fl, fl_err = f:flush()
    end
    local ok_cl, cl_err = f:close()

    if not ok_w or not ok_fl or not ok_cl then
        os.remove(tmp_path)
        local reason = tostring(w_err or fl_err or cl_err or "io_error")
        if not State.WriteWarned then
            State.WriteWarned = true
            log("WARNING: failed writing " .. tostring(path) .. " (" .. reason .. ").")
        end
        dlog("write_text_file write/flush/close failed " .. tostring(path) .. ": " .. reason)
        return false
    end

    os.remove(bak_path)
    local has_existing = false
    local ef = io.open(path, "r")
    if ef then
        has_existing = true
        ef:close()
    end

    local moved_bak = false
    if has_existing then
        moved_bak = os.rename(path, bak_path) == true
        if not moved_bak then
            os.remove(path)
        end
    end

    local ok_ren, ren_err = os.rename(tmp_path, path)
    if not ok_ren then
        if moved_bak then
            os.rename(bak_path, path)
        end
        os.remove(tmp_path)
        if not State.WriteWarned then
            State.WriteWarned = true
            log("WARNING: failed replacing " .. tostring(path) .. " (" .. tostring(ren_err) .. ").")
        end
        return false
    end

    if moved_bak then
        os.remove(bak_path)
    end
    State.WriteWarned = false
    return true
end

-- Load native pre-hook companion DLL
local function init_native_hook()
    if State.Native.RestartRequired then
        log("ERROR: Native pre-hook was disarmed in this process; restart the game to re-arm it.")
        return false
    end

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

    local disable_fn = package.loadlib(dll_path, "CmdDisable")
    if disable_fn then
        State.Native.Disable = disable_fn
    end

    if not ok_syms then
        handle_native_unavailable("missing_exports")
        return false
    end

    local stats_path = MOD_ROOT .. "\\runtime\\stats.txt"
    local prev_st = read_native_stats_status()
    local prev_seq = (prev_st and tonumber(prev_st.stats_seq)) or State.Native.LastStatsSeq or 0
    local removed_old = (os.remove(stats_path) == true)

    local ok_call, call_err = pcall(ensure_fn)
    if not ok_call then
        handle_native_unavailable("ensure_hook_error:" .. tostring(call_err))
        return false
    end

    local ok_ws, ws_err = pcall(State.Native.WriteStats)
    if not ok_ws then
        if State.Native.Disable then pcall(State.Native.Disable) end
        handle_native_unavailable("stats_write_error:" .. tostring(ws_err))
        return false
    end

    local st, st_err = read_native_stats_status()
    if not st then
        if State.Native.Disable then pcall(State.Native.Disable) end
        handle_native_unavailable("stats_write_failed:" .. tostring(st_err))
        return false
    end

    local new_seq = tonumber(st.stats_seq)
    if new_seq ~= nil then
        if not removed_old and new_seq <= prev_seq then
            if State.Native.Disable then pcall(State.Native.Disable) end
            handle_native_unavailable("stale_stats_file")
            return false
        end
    end

    if st.hook_registered ~= "1" or st.abi_ok ~= "1" then
        local st_reason = st.abi_status or "hook_registration_failed"
        if st.hook_registered == "1" then
            if State.Native.Disable then pcall(State.Native.Disable) end
            State.Native.RestartRequired = true
        end
        handle_native_unavailable(st_reason)
        return false
    end

    State.Native.Loaded = true
    State.Native.AbiOk = true
    State.Native.AbiStatus = st.abi_status or "ok"
    State.Native.RestartRequired = (st.restart_required == "1")
    State.Native.LastStatsSeq = new_seq or 0
    State.Native.InstanceId = st.instance_id
    State.Native.ConfigGen = tonumber(st.config_gen) or State.Native.ConfigGen
    State.Native.MultGen = tonumber(st.mult_gen) or State.Native.MultGen
    State.DegradedMode = false
    State.FallbackDisabledReason = nil
    log(string.format("Native ProcessLocalScriptFunction pre-hook armed (ue4ss=%s, abi=%s).",
        tostring(st.ue4ss_version or "?"), State.Native.AbiStatus))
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
    if type(info.session_tag) == "string" then
        info.supports_mods = not info.session_tag:find("SearchTag_37", 1, true)
    end
    return info
end

-- Eventual-consistency session inspection cache:
-- Refreshes immediately on force, GameState address change, player-count change,
-- phase/mode transitions, and expires within 2 ticks (~0.5 s) in lobby/transitions
-- or 8 ticks (~2.0 s) during verified active rounds.
local function read_session_info_cached(gs, force, phase, mode)
    local cache = State.SessionCache
    local gs_addr = addr_hex(gs)
    local player_count = nil
    if is_valid(gs) and gs.PlayerArray then
        local ok_n, n = pcall(function() return gs.PlayerArray:GetArrayNum() end)
        if ok_n and type(n) == "number" then player_count = n end
    end
    local ttl = (phase == 2 and cache.info and cache.info.has_session and State.PolicyAllowed)
        and SESSION_CACHE_TICKS_ACTIVE
        or SESSION_CACHE_TICKS_LOBBY
    local stale_time = (not cache.info) or ((State.SyncTick - (cache.tick or 0)) >= ttl)
    local stale_players = (cache.players ~= player_count)
    local stale_phase = (cache.phase ~= phase) or (cache.mode ~= mode)
    if force or stale_time or stale_players or stale_phase or not gs_addr or cache.gs_addr ~= gs_addr then
        cache.info = read_session_info(gs)
        cache.tick = State.SyncTick
        cache.players = player_count
        cache.gs_addr = gs_addr
        cache.phase = phase
        cache.mode = mode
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

local function get_class_meta(cls)
    if not is_valid(cls) then return "", nil, nil end
    local cls_hex = addr_hex(cls)
    local cached = cls_hex and State.ClassMetaCache[cls_hex] or nil
    if cached then
        return cached.cls_name, cached.class_size, cached.cdo_hh
    end

    local cls_name = ""
    pcall(function() cls_name = cls:GetFullName() end)
    local class_size = State.ClassSizeMap[cls_name] or SizeMath.parse_size_from_class_name(cls_name)
    local cdo_hh = nil
    pcall(function()
        local cdo = (cls.GetDefaultObject and cls:GetDefaultObject()) or cls.ClassDefaultObject
        if not is_valid(cdo) then
            local pkg, cname = cls_name:match("^[^%s]+%s+([^%.]+)%.(.+)$")
            if pkg and cname then
                cdo = StaticFindObject(pkg .. ".Default__" .. cname)
            end
        end
        if is_valid(cdo) then
            local cap = cdo.CapsuleComponent or cdo.BodyCapsule
            if is_valid(cap) then cdo_hh = cap.CapsuleHalfHeight end
        end
    end)

    if cls_hex then
        State.ClassMetaCache[cls_hex] = {
            cls_name = cls_name,
            class_size = class_size,
            cdo_hh = cdo_hh,
        }
    end
    return cls_name, class_size, cdo_hh
end

local function resolve_pawn_size(pawn)
    if not is_valid(pawn) then return nil, "" end
    local cls_name = ""
    local class_size = nil
    local cdo_hh = nil

    local ok_c, cls = pcall(function() return pawn:GetClass() end)
    if ok_c and is_valid(cls) then
        cls_name, class_size, cdo_hh = get_class_meta(cls)
    end

    local hh = nil
    local mesh_sx = nil
    local actor_sz = 1.0
    pcall(function()
        local cap = pawn.CapsuleComponent or pawn.BodyCapsule
        if is_valid(cap) then hh = cap.CapsuleHalfHeight end
    end)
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

local function refresh_survivors(gs, force, phase)
    local active_ps = {}
    local active_ps_read = false
    local roster_parts = {}

    if is_valid(gs) and gs.PlayerArray then
        local ok_arr = pcall(function()
            local arr = gs.PlayerArray
            local n = arr:GetArrayNum()
            active_ps_read = true
            for i = 1, n do
                local ps = arr[i]
                local ps_hex = addr_hex(ps)
                if ps_hex then
                    active_ps[ps_hex] = ps
                    local pawn = nil
                    pcall(function() pawn = ps.PawnPrivate end)
                    local pawn_hex = addr_hex(pawn) or "0"
                    local cls_hex = "0"
                    if pawn_hex ~= "0" then
                        local ok_c, cls = pcall(function() return pawn:GetClass() end)
                        if ok_c and is_valid(cls) then cls_hex = addr_hex(cls) or "0" end
                    end
                    table.insert(roster_parts, ps_hex .. ":" .. pawn_hex .. ":" .. cls_hex)
                end
            end
        end)
        if not ok_arr then
            active_ps = {}
            active_ps_read = false
            roster_parts = {}
        end
    end

    table.sort(roster_parts)
    local roster_sig = table.concat(roster_parts, "|")
    local roster_changed = (roster_sig ~= State.LastRosterSig)
    local geom_due = (phase == 1 or phase == 2) and ((State.SyncTick - State.LastFullSurvivorTick) >= SURVIVOR_GEOM_REFRESH_TICKS)

    local next_by_ps = {}
    if force or roster_changed or geom_due or not active_ps_read then
        State.LastFullSurvivorTick = State.SyncTick
        State.LastRosterSig = roster_sig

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
                    if ps_hex and (not active_ps_read or active_ps[ps_hex]) then
                        local sz, cls_name = resolve_pawn_size(pawn)
                        if sz then
                            local mult = SizeMath.resolve_multiplier(sz, Config, cls_name)
                            next_by_ps[ps_hex] = {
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

        if active_ps_read then
            for ps_hex, ps in pairs(active_ps) do
                if is_valid(ps) then
                    local ok_p, pawn = pcall(function() return ps.PawnPrivate end)
                    if ok_p and is_valid(pawn) and is_survivor_pawn(pawn) then
                        local sz, cls_name = resolve_pawn_size(pawn)
                        if sz then
                            local mult = SizeMath.resolve_multiplier(sz, Config, cls_name)
                            next_by_ps[ps_hex] = {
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
    else
        -- Steady-state fast path: reconcile existing entries against active PlayerArray.
        for ps_hex, info in pairs(State.LastSizeByPS) do
            if is_valid(info.ps) and (not active_ps_read or active_ps[ps_hex]) then
                next_by_ps[ps_hex] = info
            end
        end
    end

    State.LastSizeByPS = next_by_ps
    for ps_hex in pairs(State.FallbackCarry) do
        if not next_by_ps[ps_hex] then
            State.FallbackCarry[ps_hex] = nil
        end
    end
end

local function resolve_hunter_fn_and_props()
    if not is_valid(State.CachedHunterFn) then
        State.CachedHunterFn = StaticFindObject("/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Hunter.BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server)")
        State.CachedPropHex = { ps = "0", pts = "0" }
        if is_valid(State.CachedHunterFn) and State.CachedHunterFn.ForEachProperty then
            pcall(function()
                State.CachedHunterFn:ForEachProperty(function(prop)
                    local pname = prop:GetFName():ToString()
                    if pname == "PlayerStates" or pname == "Points" then
                        local ok_a, paddr = pcall(function() return prop:GetAddress() end)
                        if ok_a and type(paddr) == "number" and paddr > 0 then
                            local hex = string.format("%X", paddr)
                            if pname == "PlayerStates" then
                                State.CachedPropHex.ps = hex
                            else
                                State.CachedPropHex.pts = hex
                            end
                        end
                    end
                end)
            end)
        end
    end
    local hu_hex = addr_hex(State.CachedHunterFn) or "0"
    return hu_hex, State.CachedPropHex.ps or "0", State.CachedPropHex.pts or "0"
end

local function verify_native_sync(field_name, expected_val)
    local ok_ws = pcall(State.Native.WriteStats)
    if not ok_ws then
        return false, "stats_write_call_failed"
    end
    local st, st_err = read_native_stats_status()
    if not st then
        return false, "stats_read_failed:" .. tostring(st_err)
    end
    local seq = tonumber(st.stats_seq) or 0
    if seq <= State.Native.LastStatsSeq then
        return false, "stale_stats_seq"
    end
    State.Native.LastStatsSeq = seq

    if st.restart_required == "1" or st.abi_ok == "0" then
        State.Native.RestartRequired = (st.restart_required == "1")
        if State.Native.Disable then pcall(State.Native.Disable) end
        handle_native_unavailable("runtime_abi:" .. tostring(st.abi_status or "error"))
        return false, "abi_disarmed"
    end

    if st[field_name] ~= tostring(expected_val) then
        if st.last_cmd_status == "missing_prop_identity" then
            if State.Native.Disable then pcall(State.Native.Disable) end
            State.Native.RestartRequired = true
            handle_native_unavailable("missing_prop_identity")
            return false, "missing_prop_identity"
        end
        return false, "gen_mismatch:" .. tostring(st.last_cmd_status or "unknown")
    end
    if st.last_cmd_status ~= "ok" then
        return false, "cmd_status:" .. tostring(st.last_cmd_status)
    end
    return true, nil
end

local function push_native_config(enabled_flag)
    if not State.Native.Loaded then return end
    local hu_hex, ps_hex, pts_hex = resolve_hunter_fn_and_props()
    local rounding = tostring(Config.rounding or "carry")
    local min_pts = tonumber(Config.min_points) or 0

    local sig = table.concat({ hu_hex, ps_hex, pts_hex, tostring(enabled_flag), rounding, tostring(min_pts) }, "|")
    if sig == State.LastConfigSig then return end

    local cand_gen = State.Native.ConfigGen + 1
    local lines = {
        "config_gen=" .. tostring(cand_gen),
        "hu_fn=" .. hu_hex,
        "ps_prop=" .. ps_hex,
        "pts_prop=" .. pts_hex,
        string.format("enabled=%d", enabled_flag),
        "rounding=" .. rounding,
        string.format("min_points=%d", min_pts),
    }
    table.insert(lines, "checksum=" .. SizeMath.fnv1a_32_lines(lines))
    local payload = table.concat(lines, "\n") .. "\n"

    if not write_text_file(MOD_ROOT .. "\\runtime\\config.cfg", payload) then
        return
    end
    local ok_cmd = pcall(State.Native.Configure)
    if not ok_cmd then
        log("WARNING: Native CmdConfigure threw an error.")
        return
    end
    local ok_ack, ack_err = verify_native_sync("config_gen", cand_gen)
    if ok_ack then
        State.Native.ConfigGen = cand_gen
        State.LastConfigSig = sig
        State.SyncErrorWarned = false
        dlog("Pushed native config: " .. sig)
    elseif not State.SyncErrorWarned then
        State.SyncErrorWarned = true
        log("WARNING: Native config sync rejected (" .. tostring(ack_err) .. "); retaining previous signature for retry.")
    end
end

local function push_native_multipliers(enabled_flag)
    if not State.Native.Loaded then return end

    local payload_lines = {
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
            table.insert(payload_lines, string.format("ps=%s|%.4f|%.4f|%s", ps_hex, info.mult, info.size, info.label))
        end
    end
    local sig_body = table.concat(payload_lines, "\n") .. "\n"
    if sig_body == State.LastMultSig then return end

    local cand_gen = State.Native.MultGen + 1
    local full_lines = { "mult_gen=" .. tostring(cand_gen) }
    for _, l in ipairs(payload_lines) do
        table.insert(full_lines, l)
    end
    table.insert(full_lines, "checksum=" .. SizeMath.fnv1a_32_lines(full_lines))
    local body = table.concat(full_lines, "\n") .. "\n"

    if not write_text_file(MOD_ROOT .. "\\runtime\\multipliers.cfg", body) then
        return
    end
    local ok_cmd = pcall(State.Native.SyncMultipliers)
    if not ok_cmd then
        log("WARNING: Native CmdSyncMultipliers threw an error.")
        return
    end
    local ok_ack, ack_err = verify_native_sync("mult_gen", cand_gen)
    if ok_ack then
        State.Native.MultGen = cand_gen
        State.LastMultSig = sig_body
        State.SyncErrorWarned = false
    elseif not State.SyncErrorWarned then
        State.SyncErrorWarned = true
        log("WARNING: Native multiplier sync rejected (" .. tostring(ack_err) .. "); retaining previous signature for retry.")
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
            pcall(function() State.Hud.Widget:SetVisibility(VIS_HIDDEN) end)
        end
        return
    end

    local has_auth = check_has_authority(gs)
    if not has_auth then
        if is_valid(State.Hud.Widget) then
            pcall(function() State.Hud.Widget:SetVisibility(VIS_HIDDEN) end)
        end
        return
    end

    local should_show = (phase == 1 or phase == 2 or phase == 3)
    if not should_show then
        if is_valid(State.Hud.Widget) then
            pcall(function() State.Hud.Widget:SetVisibility(VIS_HIDDEN) end)
        end
        return
    end

    if not ensure_hud(pc, world) then return end
    pcall(function() State.Hud.Widget:SetVisibility(VIS_HIT_TEST_INVISIBLE) end)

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
    State.SyncTick = State.SyncTick + 1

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
        State.LastSizeByPS = {}
        State.FallbackCarry = {}
        State.LastRosterSig = ""
        if not is_valid(world) and State.LastWorldAddr ~= nil then
            destroy_hud()
            State.LastWorldAddr = nil
            State.CachedHunterFn = nil
            State.CachedPropHex = { ps = "0", pts = "0" }
            State.ClassMetaCache = {}
        end
        if State.LastConfigSig ~= "" or State.LastMultSig ~= "" then
            push_native_config(0)
            push_native_multipliers(0)
        end
        update_hud(nil, pc, world, -1, false, false, false)
        return
    end

    local w_addr = addr_hex(world)
    if w_addr and w_addr ~= State.LastWorldAddr then
        destroy_hud()
        State.LastWorldAddr = w_addr
        State.RoundToken = State.RoundToken + 1
        State.FallbackCarry = {}
        State.LastSizeByPS = {}
        State.LastRosterSig = ""
        State.VariationsLoaded = false
        State.CachedHunterFn = nil
        State.CachedPropHex = { ps = "0", pts = "0" }
        State.ClassMetaCache = {}
        State.LastFullSurvivorTick = -100
    end

    if not State.VariationsLoaded or force then
        load_variations_from_gs(gs)
    end

    local phase = -1
    local mode = -1
    pcall(function() phase = gs.MainGamePhase end)
    pcall(function() mode = gs.GameMode end)

    if State.Native.Loaded and (force or (phase == 2 and (State.SyncTick - State.LastAbiPollTick) >= NATIVE_ABI_POLL_TICKS)) then
        State.LastAbiPollTick = State.SyncTick
        local ok_ws = pcall(State.Native.WriteStats)
        if ok_ws then
            local st = read_native_stats_status()
            if st then
                State.Native.LastStatsSeq = tonumber(st.stats_seq) or State.Native.LastStatsSeq
                if st.abi_ok == "0" or st.restart_required == "1" then
                    if State.Native.Disable then pcall(State.Native.Disable) end
                    State.Native.RestartRequired = true
                    handle_native_unavailable("runtime_abi:" .. tostring(st.abi_status or "error"))
                end
            end
        end
    end

    local phase_changed = (phase ~= State.LastMainPhase)
    local mode_changed = (mode ~= State.LastGameMode)
    if phase == 2 and State.LastMainPhase ~= 2 then
        State.RoundToken = State.RoundToken + 1
        State.FallbackCarry = {}
    end
    State.LastMainPhase = phase
    State.LastGameMode = mode

    local has_auth = check_has_authority(gs)
    local session_info = read_session_info_cached(gs, force or phase_changed or mode_changed, phase, mode)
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

    refresh_survivors(gs, force, phase)

    local mode_valid = (mode == 0 or mode == 1 or mode == 3 or mode == 4)
    local active = allowed and (phase == 2) and mode_valid
    local enabled_flag = (active and State.Native.Loaded and State.Native.AbiOk) and 1 or 0

    push_native_config(enabled_flag)
    push_native_multipliers(enabled_flag)
    if State.FallbackDisabledReason and allowed then
        allowed = false
        reason = State.FallbackDisabledReason
        active = false
        State.PolicyAllowed = false
        State.PolicyReason = reason
    end
    update_hud(gs, pc, world, phase, mode_valid, allowed, active)
end

local function can_attempt_hook(id)
    if State.Hooked[id] then return false end
    local r = State.HookRetry[id]
    if not r then return true end
    if r.exhausted then return false end
    return State.SyncTick >= (r.next_tick or 0)
end

local function record_hook_attempt(id, succeeded, err_msg)
    if succeeded then
        State.Hooked[id] = true
        State.HookRetry[id] = nil
        return
    end
    local r = State.HookRetry[id] or { attempts = 0, next_tick = 0, exhausted = false }
    r.attempts = r.attempts + 1
    if r.attempts == 1 then
        log("WARNING: Failed to register hook '" .. tostring(id) .. "' (" .. tostring(err_msg or "unavailable") .. "); will retry with backoff.")
    end
    if r.attempts >= HOOK_RETRY_MAX_ATTEMPTS then
        r.exhausted = true
        log("ERROR: Exhausted retries registering hook '" .. tostring(id) .. "'.")
    else
        local delay = math.min(HOOK_RETRY_MAX_DELAY_TICKS, 2 ^ (r.attempts - 1))
        r.next_tick = State.SyncTick + delay
    end
    State.HookRetry[id] = r
end

local function is_register_hook_ok(ok, pre_id, post_id)
    if not ok then return false end
    if pre_id == true then return true end
    if type(pre_id) == "number" and pre_id > 0 then return true end
    if type(post_id) == "number" and post_id > 0 then return true end
    return false
end

-- Degraded fallback ONLY when allow_degraded_fallback = true and native DLL cannot load
local function register_degraded_post_hook()
    if not State.DegradedMode or Config.allow_degraded_fallback ~= true or not can_attempt_hook("DegradedPost") then
        return
    end
    local path = "/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Hunter.BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server)"
    if not is_valid(StaticFindObject(path)) then
        record_hook_attempt("DegradedPost", false, "ufunction_not_found")
        return
    end
    local ok, pre_id, post_id = pcall(RegisterHook, path, function(self, PlayerStates, Points)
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
    if is_register_hook_ok(ok, pre_id, post_id) then
        record_hook_attempt("DegradedPost", true)
        log("Registered degraded LookState post-hook fallback.")
    else
        record_hook_attempt("DegradedPost", false, ok and "invalid_hook_id" or tostring(pre_id))
    end
end

local function install_lifecycle_hooks()
    local hooks = {
        { id = "ClientRestart", path = "/Script/Engine.PlayerController:ClientRestart" },
        { id = "ShowRoundWidget", path = "/Game/BluePrints/cLeon/BP_GameState_cLeon.BP_GameState_cLeon_C:ShowRoundWidget" },
        { id = "TeamModePhaseChange", path = "/Game/BluePrints/cLeon/BP_GameState_cLeon.BP_GameState_cLeon_C:TeamModePhaseChange" },
    }
    for _, h in ipairs(hooks) do
        if can_attempt_hook(h.id) then
            if is_valid(StaticFindObject(h.path)) then
                local ok, pre_id, post_id = pcall(RegisterHook, h.path, function()
                    ExecuteWithDelay(100, function()
                        ExecuteInGameThread(function() sync_state(true) end)
                    end)
                end)
                if is_register_hook_ok(ok, pre_id, post_id) then
                    record_hook_attempt(h.id, true)
                else
                    record_hook_attempt(h.id, false, ok and "invalid_hook_id" or tostring(pre_id))
                end
            else
                record_hook_attempt(h.id, false, "ufunction_not_found")
            end
        end
    end

    if can_attempt_hook("NotifySurvivor") then
        local ok, res = pcall(NotifyOnNewObject,
            "/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Survivor.BP_FirstPersonCharacter_cLeon_Character_Survivor_C",
            function()
                ExecuteWithDelay(120, function()
                    ExecuteInGameThread(function() sync_state(true) end)
                end)
            end
        )
        if ok and res ~= false then
            record_hook_attempt("NotifySurvivor", true)
        else
            record_hook_attempt("NotifySurvivor", false, ok and "notify_returned_false" or tostring(res))
        end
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

local function rebind_hotkey()
    local target_key = Config.hotkey_toggle
    if State.BoundHotkeyName and State.BoundHotkeyName ~= target_key then
        if target_key == false then
            log("Hotkey '" .. tostring(State.BoundHotkeyName) .. "' disabled via config (callback inert until restart).")
        else
            log("Hotkey changed from '" .. tostring(State.BoundHotkeyName) .. "' to '" .. tostring(target_key) ..
                "' (old callback inert; UE4SS unregisters OS keybinds on restart).")
        end
    end

    if type(target_key) == "string" and target_key ~= "" and Key then
        if State.BoundHotkeys[target_key] then
            State.BoundHotkeyName = target_key
            return
        end
        local key_enum = Key[target_key]
        if not key_enum then
            log("WARNING: Unknown UE4SS Key enum '" .. tostring(target_key) .. "' for hotkey_toggle.")
            return
        end
        local already_ext = false
        if IsKeyBindRegistered then
            local ok_chk, res_chk = pcall(IsKeyBindRegistered, key_enum)
            if ok_chk and res_chk == true then already_ext = true end
        end
        if already_ext then
            log("WARNING: Hotkey '" .. target_key .. "' is already registered by another mod.")
            return
        end
        local bound_key = target_key
        local ok = pcall(function()
            RegisterKeyBind(key_enum, function()
                if Config.hotkey_toggle == bound_key then
                    ExecuteInGameThread(toggle_runtime)
                end
            end)
        end)
        if ok then
            State.BoundHotkeys[target_key] = true
            State.BoundHotkeyName = target_key
            log("Bound hotkey " .. target_key .. " to toggle SizeScoreMod.")
        else
            log("WARNING: Failed to register hotkey " .. target_key .. ".")
        end
    else
        State.BoundHotkeyName = nil
    end
end

local function register_controls()
    rebind_hotkey()
    if State.ControlsRegistered then return end

    local ok_cmd = pcall(function()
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
                    rebind_hotkey()
                    if not State.Native.Loaded then
                        if State.Native.RestartRequired then
                            reply("WARNING: Native pre-hook is disarmed (restart game to re-arm). Config reloaded.")
                        else
                            init_native_hook()
                        end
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
                    reply(string.format("mode=%s allowed=%s (%s) round=%d restart_required=%s",
                        mode_lbl, tostring(State.PolicyAllowed), tostring(State.PolicyReason),
                        State.RoundToken, tostring(State.Native.RestartRequired)))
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
    if ok_cmd then
        State.ControlsRegistered = true
    end
end

local function refresh_loop()
    ExecuteInGameThread(function()
        install_lifecycle_hooks()
        sync_state(false)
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
