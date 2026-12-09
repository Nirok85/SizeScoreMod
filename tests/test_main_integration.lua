-- Integration tests for Mod/SizeScoreMod/Scripts/main.lua using mocked UE4SS APIs.
-- Expects global _TEST_MOD_ROOT to point to a temporary copy of Mod/SizeScoreMod.
--
-- Covers: C1 real UE4SS Settings-table shape (no :ForEach) + ForEach shape +
-- failure shapes; H1 IPC write-failure fail-closed disarm; H2 empty SessionTag;
-- H3 resilient refresh loop; M1 live subsystem resolution; M2 degraded mode
-- validity; M3 net-mode-gated offline branch; M4 BodyCapsule preference and
-- multiplier hysteresis; M5 ack backoff; M9 instance_id in IPC payloads;
-- M15 native-disarmed HUD; L5 label sanitization; L9/L10/L11; L12; L27 stats
-- restore; L28 foreign stats rejection; L30 lobby badge; M16 status.txt.

local mod_root = assert(_TEST_MOD_ROOT, "_TEST_MOD_ROOT must be set"):gsub("/", "\\")
local orig_print = print
local SizeMath = dofile(mod_root .. "\\Scripts\\size_math.lua")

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

local function write_file(path, content)
    local f = assert(io.open(path, "w"))
    assert(f:write(content))
    f:close()
end

local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function read_lines(path)
    local content = read_file(path)
    if not content then return nil end
    local lines = {}
    for line in content:gmatch("[^\n]+") do table.insert(lines, line) end
    return lines
end

local function file_checksum_valid(path)
    local lines = read_lines(path)
    if not lines then return false, "missing" end
    local data, checksum = {}, nil
    for _, line in ipairs(lines) do
        if line:match("^checksum=") then
            checksum = line:sub(10)
        else
            table.insert(data, line)
        end
    end
    if not checksum then return false, "no_checksum" end
    return SizeMath.fnv1a_32_lines(data) == checksum, checksum
end

-- Helper to create mock UE objects
local function make_obj(addr, props)
    local o = props or {}
    o._addr = addr
    if o._valid == nil then o._valid = true end
    function o:IsValid() return self._valid end
    function o:GetAddress() return self._addr end
    return o
end

local function make_array(items)
    local a = {}
    for i, v in ipairs(items) do a[i] = v end
    function a:GetArrayNum() return #self end
    return a
end

local function latest_widget(env)
    return env.hud_widgets[#env.hud_widgets]
end

local function last_policy_reason(env)
    local reason = nil
    for _, l in ipairs(env.logs) do
        local r = l:match("Policy state: allowed=[%a]+ reason=(%S+)")
        if r then reason = r end
    end
    return reason
end

local function logs_contain(env, needle)
    for _, l in ipairs(env.logs) do
        if tostring(l):find(needle, 1, true) then return true end
    end
    return false
end

local function count_log(env, needle)
    local n = 0
    for _, l in ipairs(env.logs) do
        if tostring(l):find(needle, 1, true) then n = n + 1 end
    end
    return n
end

-- Extract "ps=<hex>|mult|size|label" from the last multipliers.cfg payload.
local function payload_entries(env)
    local out = {}
    for line in (env.native_mock.last_mult_body or ""):gmatch("[^\n]+") do
        local hex, mult, size, label = line:match("^ps=(%x+)|([%d%.]+)|([%d%.]+)|(.*)$")
        if hex then out[hex] = { mult = tonumber(mult), size = tonumber(size), label = label } end
    end
    return out
end

local function status_keys(content)
    local keys = {}
    for line in content:gmatch("[^\n]+") do
        local k = line:match("^([%w_]+)=")
        if k then keys[k] = true end
    end
    return keys
end

-- Environment builder for isolated main.lua runs
local function setup_mock_env(opts)
    opts = opts or {}
    local logs = {}
    local delayed_cbs = {}
    local registered_hooks = {}
    local registered_keys = {}
    local console_cmds = {}
    local hook_fail_counts = opts.hook_fail_counts or {}
    local notify_fail_count = opts.notify_fail_count or 0
    local next_hook_id = 10
    local subsystem_diag = { gi_calls = 0 }

    -- World & UI objects
    local world1 = make_obj(0x10000100, { _name = "World1" })
    local world2 = make_obj(0x10000200, { _name = "World2" })
    local current_world = world1

    local hud_widgets = {}
    local wbl = make_obj(0x20000100)
    function wbl:Create(w, cls, pc)
        local root_slot = make_obj(0x20000900 + #hud_widgets)
        function root_slot:SetAutoSize() end
        function root_slot:SetPosition() end
        local root = make_obj(0x20000800 + #hud_widgets)
        function root:AddChildToCanvas() return root_slot end
        local uw = make_obj(0x20000500 + #hud_widgets, {
            WidgetTree = make_obj(0x20000600 + #hud_widgets),
            visible = 0,
            removed = false,
            text = "",
        })
        function uw:AddToViewport() end
        function uw:SetVisibility(v) self.visible = v end
        function uw:RemoveFromParent() self.removed = true end
        table.insert(hud_widgets, uw)
        uw._root = root
        return uw
    end

    local uw_cls = make_obj(0x20000101)
    local canvas_cls = make_obj(0x20000102)
    local border_cls = make_obj(0x20000103)
    local text_cls = make_obj(0x20000104)

    _G.StaticConstructObject = function(cls, outer)
        if cls == canvas_cls then
            local r = make_obj(0x20000810)
            function r:AddChildToCanvas()
                local s = make_obj(0x20000811)
                function s:SetAutoSize() end
                function s:SetPosition() end
                return s
            end
            return r
        elseif cls == border_cls then
            local b = make_obj(0x20000820)
            function b:SetBrushColor() end
            function b:SetPadding() end
            function b:SetContent() end
            return b
        elseif cls == text_cls then
            local t = make_obj(0x20000830)
            function t:SetText(ft)
                if #hud_widgets > 0 then
                    hud_widgets[#hud_widgets].text = tostring(ft)
                end
            end
            function t:SetColorAndOpacity() end
            return t
        end
        return nil
    end

    local hu_fn = make_obj(0x30000100)
    local ps_prop_obj = make_obj(0x30000201)
    local pts_prop_obj = make_obj(0x30000202)
    function hu_fn:ForEachProperty(cb)
        local p1 = { GetFName = function() return { ToString = function() return "PlayerStates" end } end, GetAddress = function() return ps_prop_obj._addr end }
        local p2 = { GetFName = function() return { ToString = function() return "Points" end } end, GetAddress = function() return pts_prop_obj._addr end }
        cb(p1)
        cb(p2)
    end

    local function make_survivor_pair(ps_addr, pawn_addr, cls_name, pname, cap_opts)
        cap_opts = cap_opts or {}
        local cls = make_obj(pawn_addr + 0x10)
        function cls:GetFullName() return cls_name end
        local capsule = make_obj(pawn_addr + 0x20, { CapsuleHalfHeight = cap_opts.capsule_hh or 39.0 })
        local pawn_props = {
            CapsuleComponent = capsule,
            Mesh = make_obj(pawn_addr + 0x30, { RelativeScale3D = { X = 0.6 } }),
        }
        if cap_opts.body_hh then
            pawn_props.BodyCapsule = make_obj(pawn_addr + 0x40, { CapsuleHalfHeight = cap_opts.body_hh })
        end
        local pawn = make_obj(pawn_addr, pawn_props)
        function pawn:GetClass() return cls end
        function pawn:GetActorScale3D() return { X = 1, Y = 1, Z = 1 } end
        local ps = make_obj(ps_addr, {
            PawnPrivate = pawn,
            CustomPlayerName = { ToString = function() return pname end },
        })
        pawn.LastMyPlayerState = ps
        pawn.PlayerState = ps
        return ps, pawn
    end

    local ps1, pawn1 = make_survivor_pair(0x40000100, 0x50000100, "BlueprintGeneratedClass /Game/Cube_0point5.Cube_0point5_C", "Alice")
    local ps2, pawn2 = make_survivor_pair(0x40000200, 0x50000200, "BlueprintGeneratedClass /Game/Cube_1point5.Cube_1point5_C", "Bob")

    local look_map = {}
    local look_state = make_obj(0x60000100)
    function look_state:Find(ps)
        local val = look_map[ps._addr]
        if val == nil then return nil end
        return { IsValid = function() return true end, get = function() return val end }
    end
    function look_state:Add(ps, v)
        look_map[ps._addr] = v
    end

    local gs = make_obj(0x70000100, {
        MainGamePhase = 2,
        GameMode = 0,
        PlayerArray = make_array({ ps1, ps2 }),
        SurvivorVariations = make_array({}),
        MiniSurvivors = make_array({}),
        LookState = look_state,
        _authority = true,
    })
    function gs:HasAuthority() return self._authority end

    local pc = make_obj(0x80000100, { PlayerState = ps1, Pawn = pawn1 })
    function pc:IsLocalPlayerController() return true end
    function pc:GetWorld() return current_world end

    -- Session state: default = REAL UE4SS v4.0.0 shape (plain Lua table, no ForEach).
    local session_state = {
        active = true,
        is_private = true,
        session_tag = "SearchTag_36",
        shape = "table",
        net_mode = 0,
    }
    function gs:GetNetMode() return session_state.net_mode end

    local sub = make_obj(0x90000100)
    local redpoint_lib = make_obj(0x90000200)
    local redpoint_diag = { conversions = 0 }
    function redpoint_lib:Conv_FOnlineSessionSettingBPToString(setting)
        redpoint_diag.conversions = redpoint_diag.conversions + 1
        return { ToString = function() return tostring(setting._str or "") end }
    end

    local subsystem_lib = make_obj(0x90000400)
    local session_subsystem_cls = make_obj(0x90000500)
    function subsystem_lib:GetGameInstanceSubsystem(ctx, cls)
        if cls == session_subsystem_cls then
            subsystem_diag.gi_calls = subsystem_diag.gi_calls + 1
            return sub
        end
        return make_obj(0, { _valid = false })
    end

    local function make_setting_key(name)
        return { get = function() return { ToString = function() return name end } end }
    end
    local function make_setting_value(str, bool_val)
        return {
            get = function()
                return { _str = str, Data = { AsBool = bool_val } }
            end,
        }
    end

    function sub:GetSessionSettings()
        if session_state.shape == "read_error" then
            error("GetSessionSettings exploded")
        end
        if not session_state.active then
            return make_obj(0, { _valid = false })
        end
        -- Return exactly the shape the real UE4SS v4.0.0 build returns: a plain
        -- Lua table exposing GetValue() (no :IsValid(), no methods on Settings).
        if session_state.shape == "get_value_nil" then
            return { GetValue = function() return nil end }
        end

        local val_obj
        if session_state.shape == "settings_nil" then
            val_obj = {}
        elseif session_state.shape == "settings_empty" then
            val_obj = { Settings = {} }
        elseif session_state.shape == "settings_iter_failed" then
            val_obj = { Settings = 42 }
        elseif session_state.shape == "foreach" then
            local settings_tbl = {}
            local entries = {
                { k = make_setting_key("SessionTag"), v = make_setting_value(session_state.session_tag, nil) },
                { k = make_setting_key("IsPrivate"), v = make_setting_value(tostring(session_state.is_private), session_state.is_private) },
            }
            -- Extra settings so L26 (convert only SessionTag/IsPrivate) is observable.
            for i = 1, 11 do
                table.insert(entries, { k = make_setting_key("Other" .. i), v = make_setting_value("v" .. i, nil) })
            end
            function settings_tbl:ForEach(cb)
                for _, e in ipairs(entries) do cb(e.k, e.v) end
            end
            val_obj = { Settings = settings_tbl }
        else -- "table": the REAL UE4SS v4.0.0 shape (pairs, no :ForEach)
            local settings = {
                [make_setting_key("SessionTag")] = make_setting_value(session_state.session_tag, nil),
                [make_setting_key("IsPrivate")] = make_setting_value(tostring(session_state.is_private), session_state.is_private),
            }
            for i = 1, 11 do
                settings[make_setting_key("Other" .. i)] = make_setting_value("v" .. i, nil)
            end
            val_obj = { Settings = settings }
        end
        return { GetValue = function() return val_obj end }
    end

    -- Mock native DLL state
    local native_mock = {
        registered = 0,
        abi_ok = 0,
        restart_required = 0,
        restart_kind = "none",
        abi_status = "not_initialized",
        last_cmd_status = "not_initialized",
        stats_seq = 0,
        config_gen = 0,
        mult_gen = 0,
        instance_id = "1A2B3C4D",
        target_matches = 0,
        target_skips = 0,
        fail_write_stats = opts.fail_write_stats or false,
        fail_configure = opts.fail_configure or false,
        fail_sync_multipliers = opts.fail_sync_multipliers or false,
        last_mult_body = "",
        ensure_calls = 0,
        configure_calls = 0,
        sync_mult_calls = 0,
        disable_calls = 0,
        reenable_calls = 0,
        reset_calls = 0,
    }

    local function write_mock_stats()
        if native_mock.fail_write_stats then
            return
        end
        native_mock.stats_seq = native_mock.stats_seq + 1
        local lines = {
            "instance_id=" .. native_mock.instance_id,
            "stats_seq=" .. tostring(native_mock.stats_seq),
            "config_gen=" .. tostring(native_mock.config_gen),
            "mult_gen=" .. tostring(native_mock.mult_gen),
            "last_cmd_status=" .. native_mock.last_cmd_status,
            "hook_registered=" .. tostring(native_mock.registered),
            "abi_ok=" .. tostring(native_mock.abi_ok),
            "abi_errors=0",
            "abi_status=" .. native_mock.abi_status,
            "restart_required=" .. tostring(native_mock.restart_required),
            "restart_kind=" .. native_mock.restart_kind,
            "warn_count=0",
            "last_warn_status=ok",
            "target_matches=" .. tostring(native_mock.target_matches),
            "target_skips=" .. tostring(native_mock.target_skips),
            "param_sizes=128,128",
            "ue4ss_version=4.0.0.0",
            "enabled=" .. tostring(native_mock.abi_ok),
        }
        table.insert(lines, "checksum=" .. SizeMath.fnv1a_32_lines(lines))
        write_file(mod_root .. "\\runtime\\stats.txt", table.concat(lines, "\n") .. "\n")
    end

    local function check_payload_identity(path)
        local lines = read_lines(path)
        if not lines then return false end
        local data, checksum, instance_id = {}, nil, nil
        for _, line in ipairs(lines) do
            if line:match("^checksum=") then
                checksum = line:sub(10)
            else
                table.insert(data, line)
                local id = line:match("^instance_id=(%x+)$")
                if id then instance_id = id end
            end
        end
        if not checksum then return false end
        return (SizeMath.fnv1a_32_lines(data) == checksum)
            and (instance_id == native_mock.instance_id)
    end

    local orig_loadlib = package.loadlib
    if opts.mock_native then
        package.loadlib = function(path, sym)
            if sym == "CmdEnsureHook" then
                return function()
                    native_mock.ensure_calls = native_mock.ensure_calls + 1
                    native_mock.registered = 1
                    native_mock.abi_ok = 1
                    native_mock.abi_status = "ok"
                    native_mock.last_cmd_status = "ok"
                end
            elseif sym == "CmdConfigure" then
                return function()
                    native_mock.configure_calls = native_mock.configure_calls + 1
                    if native_mock.fail_configure then
                        native_mock.last_cmd_status = "config_checksum_mismatch"
                        return
                    end
                    local s = read_file(mod_root .. "\\runtime\\config.cfg") or ""
                    local id = s:match("instance_id=(%x+)")
                    if id and id ~= native_mock.instance_id then
                        native_mock.last_cmd_status = "foreign_config_instance"
                        return
                    end
                    local gen = s:match("config_gen=(%d+)")
                    if gen then native_mock.config_gen = tonumber(gen) end
                    native_mock.last_cmd_status = "ok"
                end
            elseif sym == "CmdSyncMultipliers" then
                return function()
                    native_mock.sync_mult_calls = native_mock.sync_mult_calls + 1
                    if native_mock.fail_sync_multipliers then
                        native_mock.last_cmd_status = "mult_checksum_mismatch"
                        return
                    end
                    local s = read_file(mod_root .. "\\runtime\\multipliers.cfg") or ""
                    local id = s:match("instance_id=(%x+)")
                    if id and id ~= native_mock.instance_id then
                        native_mock.last_cmd_status = "foreign_config_instance"
                        return
                    end
                    native_mock.last_mult_body = s
                    local gen = s:match("mult_gen=(%d+)")
                    if gen then native_mock.mult_gen = tonumber(gen) end
                    native_mock.last_cmd_status = "ok"
                end
            elseif sym == "CmdWriteStats" then
                return write_mock_stats
            elseif sym == "CmdResetStats" then
                return function() native_mock.reset_calls = native_mock.reset_calls + 1 end
            elseif sym == "CmdReenable" then
                return function()
                    native_mock.reenable_calls = native_mock.reenable_calls + 1
                    native_mock.abi_ok = 1
                    native_mock.restart_required = 0
                    native_mock.restart_kind = "none"
                    native_mock.abi_status = "ok"
                    native_mock.last_cmd_status = "ok"
                end
            elseif sym == "CmdDisable" then
                return function()
                    native_mock.disable_calls = native_mock.disable_calls + 1
                    native_mock.abi_ok = 0
                    native_mock.restart_required = 1
                    native_mock.restart_kind = "abi"
                    native_mock.abi_status = "disabled_by_lua"
                    native_mock.last_cmd_status = "disabled_by_lua"
                end
            end
            return nil, "missing"
        end
    end

    _G.print = function(s) table.insert(logs, tostring(s)) end
    _G.FName = function(n) return n end
    _G.FText = function(s) return tostring(s) end
    _G.Key = { F7 = 118, F8 = 119 }
    _G.IsKeyBindRegistered = function(k) return false end
    _G.RegisterKeyBind = function(k, cb) registered_keys[k] = cb end
    _G.RegisterConsoleCommandHandler = function(name, cb) console_cmds[name] = cb end
    local deferred = {}
    _G.ExecuteInGameThread = function(fn)
        if opts.defer_game_thread then
            table.insert(deferred, fn)
        else
            fn()
        end
    end
    _G.ExecuteWithDelay = function(ms, fn) table.insert(delayed_cbs, { ms = ms, fn = fn }) end

    local active_survivor_pawns = { pawn1, pawn2 }
    _G.FindFirstOf = function(name)
        if opts.throw_findfirstof then
            error("simulated FindFirstOf failure")
        end
        if name == "BP_GameState_cLeon_C" then return gs end
        if name == "World" then return current_world end
        if name == "OnlineSessionSubsystem" then
            if opts.no_subsystem then return nil end
            return sub
        end
        return nil
    end
    _G.FindAllOf = function(name)
        if name == "PlayerController" then return { pc } end
        if name == "BP_FirstPersonCharacter_cLeon_Character_Survivor_C" then return active_survivor_pawns end
        return nil
    end
    _G.StaticFindObject = function(path)
        if opts.no_subsystem then
            if path:find("SubsystemBlueprintLibrary") or path:find("OnlineSessionSubsystem") then
                return make_obj(0, { _valid = false })
            end
        end
        if path == "/Script/Engine.Default__SubsystemBlueprintLibrary" then return subsystem_lib end
        if path:find("/Script/OnlineSubsystemBlueprints.OnlineSessionSubsystem") and not path:find("Default__") then
            return session_subsystem_cls
        end
        if path:find("AddtoViewDatas") then return hu_fn end
        if path:find("Default__WidgetBlueprintLibrary") then return wbl end
        if path:find("/Script/UMG.UserWidget") then return uw_cls end
        if path:find("/Script/UMG.CanvasPanel") then return canvas_cls end
        if path:find("/Script/UMG.Border") then return border_cls end
        if path:find("/Script/UMG.TextBlock") then return text_cls end
        if path:find("Default__RedpointOSSv1") then return redpoint_lib end
        if path:find("ClientRestart") or path:find("ShowRoundWidget") or path:find("TeamModePhaseChange") then
            if opts.ufn_missing_until and opts.ufn_missing_until > 0 then
                return make_obj(0, { _valid = false })
            end
            return make_obj(0x31000001)
        end
        return make_obj(0, { _valid = false })
    end
    _G.RegisterHook = function(path, cb)
        if hook_fail_counts[path] and hook_fail_counts[path] > 0 then
            hook_fail_counts[path] = hook_fail_counts[path] - 1
            return 0, 0
        end
        next_hook_id = next_hook_id + 1
        registered_hooks[path] = cb
        return next_hook_id, next_hook_id
    end
    _G.NotifyOnNewObject = function(cls_path, cb)
        if notify_fail_count > 0 then
            notify_fail_count = notify_fail_count - 1
            error("transient notify failure")
        end
        registered_hooks["notify:" .. cls_path] = cb
    end

    local mod_root_for_boot = mod_root
    dofile(mod_root_for_boot .. "\\Scripts\\main.lua")

    local function restore_loadlib()
        package.loadlib = orig_loadlib
        _G.print = orig_print
    end

    local function step_loop(n)
        n = n or 1
        for _ = 1, n do
            local cb = table.remove(delayed_cbs)
            if cb then cb.fn() end
        end
    end

    return {
        logs = logs,
        delayed_cbs = delayed_cbs,
        registered_hooks = registered_hooks,
        registered_keys = registered_keys,
        console_cmds = console_cmds,
        hud_widgets = hud_widgets,
        native_mock = native_mock,
        session_state = session_state,
        subsystem_diag = subsystem_diag,
        redpoint_diag = redpoint_diag,
        deferred = deferred,
        flush_deferred = function()
            local i = 1
            while i <= #deferred do
                local fn = deferred[i]
                i = i + 1
                pcall(fn)
            end
            for j = #deferred, 1, -1 do deferred[j] = nil end
        end,
        gs = gs,
        pc = pc,
        look_map = look_map,
        ps1 = ps1,
        ps2 = ps2,
        pawn1 = pawn1,
        pawn2 = pawn2,
        active_survivor_pawns = active_survivor_pawns,
        make_survivor_pair = make_survivor_pair,
        check_payload_identity = check_payload_identity,
        set_world = function(w) current_world = w end,
        world1 = world1,
        world2 = world2,
        step_loop = step_loop,
        restore_loadlib = restore_loadlib,
        opts = opts,
    }
end

-- =========================================================================
-- Test 1: Happy path with the REAL session-settings shape (C1), M1, M9,
--         L30 lobby badge, M16 status.txt, M15 native health display, L28
-- =========================================================================
write_file(mod_root .. "\\Scripts\\config.lua", "return {}\n")
local env = setup_mock_env({ mock_native = true })

env.step_loop(1) -- boot ExecuteWithDelay(1000) -> refresh_loop tick 1
assert_eq(env.native_mock.registered, 1, "native hook registered")
assert_eq(env.native_mock.abi_ok, 1, "native abi_ok=1")
assert_true(env.native_mock.config_gen >= 1, "config_gen acked")
assert_true(env.native_mock.mult_gen >= 1, "mult_gen acked")
assert_true(env.native_mock.last_mult_body:find("Alice", 1, true) ~= nil, "multipliers synced for Alice")
assert_eq(#env.hud_widgets, 1, "HUD widget created on tick 1")
assert_eq(env.hud_widgets[1].visible, 3, "HUD HitTestInvisible when active")
assert_true(env.hud_widgets[1].text:find("Score x0.5", 1, true) ~= nil, "HUD displays local survivor 0.5x")

-- C1: the REAL UE4SS v4.0.0 shape (Settings = plain Lua table, NO :ForEach)
-- must produce private_lobby_allowed on the host.
assert_eq(last_policy_reason(env), "private_lobby_allowed", "C1: real Settings table (no ForEach) reads private lobby")
-- M1: subsystem was resolved through the live GameInstance path, not FindFirstOf.
assert_true(env.subsystem_diag.gi_calls > 0, "M1: session subsystem resolved from live GameInstance")

-- M9: instance_id is part of both IPC payloads and included in the checksum.
local ok_cfg_sum, cfg_sum = file_checksum_valid(mod_root .. "\\runtime\\config.cfg")
assert_true(ok_cfg_sum, "M9: config.cfg checksum valid")
assert_true(read_file(mod_root .. "\\runtime\\config.cfg"):find("instance_id=1A2B3C4D", 1, true) ~= nil, "M9: config.cfg carries instance_id")
local ok_mult_sum = file_checksum_valid(mod_root .. "\\runtime\\multipliers.cfg")
assert_true(ok_mult_sum, "M9: multipliers.cfg checksum valid")
assert_true(read_file(mod_root .. "\\runtime\\multipliers.cfg"):find("instance_id=1A2B3C4D", 1, true) ~= nil, "M9: multipliers.cfg carries instance_id")
assert_true(env.check_payload_identity(mod_root .. "\\runtime\\config.cfg"), "M9: config.cfg instance_id matches stats.txt")
assert_true(env.check_payload_identity(mod_root .. "\\runtime\\multipliers.cfg"), "M9: multipliers.cfg instance_id matches stats.txt")

-- M16: status.txt contract (required keys and values).
local status = read_file(mod_root .. "\\runtime\\status.txt")
assert_true(status ~= nil, "M16: status.txt written")
if status then
    local keys = status_keys(status)
    for _, k in ipairs({ "seq", "mode", "allowed", "reason", "phase", "game_mode", "players", "active",
                         "native_hook", "abi_ok", "restart_kind", "target_matches", "sync_fail_count", "hiders" }) do
        assert_true(keys[k] == true, "M16: status.txt has required key '" .. k .. "'")
    end
    assert_true(status:find("mode=native-prehook", 1, true) ~= nil, "M16: status mode=native-prehook")
    assert_true(status:find("allowed=1", 1, true) ~= nil, "M16: status allowed=1")
    assert_true(status:find("reason=private_lobby_allowed", 1, true) ~= nil, "M16: status reason")
    assert_true(status:find("hiders=2", 1, true) ~= nil, "M16: status hiders=2")
    assert_true(status:find("hider=", 1, true) ~= nil, "M16: status hider lines present")
    assert_true(status:find("|size=0.50|mult=0.50", 1, true) ~= nil, "M16: status hider size/mult formatting")
    assert_true(status:find("restart_kind=none", 1, true) ~= nil, "M16: status restart_kind")
    assert_true(status:find("last_sync_status=", 1, true) ~= nil, "M5: status exposes last_sync_status")
    assert_true(status:find("hook_never_matched=0", 1, true) ~= nil, "M10: status exposes hook_never_matched")
end

-- L30: lobby badge is visible and says READY (lobby) while policy allows.
env.gs.MainGamePhase = 0
env.step_loop(3)
assert_eq(latest_widget(env).visible, 3, "L30: HUD badge visible in lobby (phase 0)")
assert_true(latest_widget(env).text:find("READY (lobby)", 1, true) ~= nil, "L30: lobby badge says READY (lobby)")

-- Session policy transition: lobby switches to public -> detected, HUD shows reason.
env.session_state.is_private = false
env.step_loop(3)
assert_true(latest_widget(env).text:find("public_lobby_blocked", 1, true) ~= nil, "public lobby blocks scaling in lobby")
env.gs.MainGamePhase = 2 -- phase transition triggers immediate session cache refresh
env.step_loop(1)
assert_true(latest_widget(env).text:find("public_lobby_blocked", 1, true) ~= nil, "public lobby blocks scaling immediately on phase change")

-- Restore private lobby (with phase still 2, PolicyAllowed=false uses 2-tick TTL)
env.session_state.is_private = true
env.step_loop(2)
assert_true(latest_widget(env).text:find("Score x0.5", 1, true) ~= nil, "scaling resumes on private lobby within 2-tick TTL")

-- Remove ps2 (Bob leaves)
env.gs.PlayerArray = make_array({ env.ps1 })
env.active_survivor_pawns[2] = nil
env.step_loop(1)
assert_eq(env.native_mock.last_mult_body:find("Bob", 1, true), nil, "departed player Bob pruned from multipliers")

-- Reuse ps2 address for a new player (Charlie, 1.7x)
local ps2_reused, pawn2_reused = env.make_survivor_pair(0x40000200, 0x50000300, "BlueprintGeneratedClass /Game/Cube_1point7.Cube_1point7_C", "Charlie")
env.gs.PlayerArray = make_array({ env.ps1, ps2_reused })
env.active_survivor_pawns[2] = pawn2_reused
env.step_loop(1)
assert_true(env.native_mock.last_mult_body:find("Charlie", 1, true) ~= nil, "reused PlayerState address updated to Charlie")
assert_true(env.native_mock.last_mult_body:find("1.7000", 1, true) ~= nil, "reused PlayerState address updated multiplier to 1.7")

-- World change destroys old HUD and creates fresh HUD
env.set_world(env.world2)
env.step_loop(1)
assert_eq(env.hud_widgets[1].removed, true, "old HUD widget removed on world change")
assert_eq(#env.hud_widgets, 2, "new HUD widget created for new world")

-- Hotkey F7 toggle works, then reload to F8 makes F7 inert and binds F8
assert_true(env.registered_keys[118] ~= nil, "F7 hotkey registered")
env.registered_keys[118]() -- toggle off
assert_true(latest_widget(env).text:find("disabled_by_config", 1, true) ~= nil, "F7 toggled scaling off")
env.registered_keys[118]() -- toggle back on
assert_true(latest_widget(env).text:find("Score x0.5", 1, true) ~= nil, "F7 toggled scaling back on")

write_file(mod_root .. "\\Scripts\\config.lua", 'return { hotkey_toggle = "F8", size_overrides = { ["1.50"] = 2.0 }, hud_offset_x = 100 }\n')
local widgets_before_reload = #env.hud_widgets
env.console_cmds["sizescore"]("sizescore reload", { "reload" }, nil)
assert_true(env.registered_keys[119] ~= nil, "F8 hotkey bound on reload")
-- L11: reload recreates the HUD widget (so hud_offset_x/y changes apply immediately).
assert_eq(#env.hud_widgets, widgets_before_reload + 1, "L11: HUD widget recreated on reload")
assert_true(logs_contain(env, "normalized to '1.5'"), "L12: numeric-looking override key normalized on reload")
-- Pressing old F7 must now be inert!
env.registered_keys[118]()
assert_true(latest_widget(env).text:find("Score x0.5", 1, true) ~= nil, "old F7 became inert after reload to F8")
-- Pressing F8 toggles!
env.registered_keys[119]()
assert_true(latest_widget(env).text:find("disabled_by_config", 1, true) ~= nil, "new F8 toggles after reload")
env.registered_keys[119]() -- restore enabled

-- L28: a stats ack from a foreign game instance is ignored (no latch).
env.native_mock.instance_id = "DEADBEEF"
env.console_cmds["sizescore"]("sizescore reset", { "reset" }, nil)
local disable_calls_before = env.native_mock.disable_calls
env.step_loop(1)
assert_true(logs_contain(env, "instance_id does not match"), "L28: foreign stats instance rejected")
assert_eq(env.native_mock.disable_calls, disable_calls_before, "L28: foreign stats does not latch CmdDisable")
assert_eq(env.native_mock.restart_required, 0, "L28: foreign stats does not set restart_required")
env.native_mock.instance_id = "1A2B3C4D"

-- Test 16-player refresh benchmark
local perf_players = {}
for i = 1, 16 do
    local p, pw = env.make_survivor_pair(0x41000000 + i * 0x100, 0x51000000 + i * 0x100,
        "BlueprintGeneratedClass /Game/Cube_1point5.Cube_1point5_C", "P" .. i)
    table.insert(perf_players, p)
    env.active_survivor_pawns[i] = pw
end
env.gs.PlayerArray = make_array(perf_players)
local t0 = os.clock()
env.step_loop(40)
local dt = os.clock() - t0
assert_true(dt < 2.0, string.format("16-player 40-tick benchmark fast (%.3fs)", dt))

-- M15: native health degrades -> HUD says OFF (native_disarmed), never ACTIVE.
env.native_mock.abi_ok = 0
env.native_mock.restart_required = 1
env.native_mock.restart_kind = "abi"
env.native_mock.abi_status = "fframe_object_mismatch"
env.step_loop(8) -- trigger ABI poll
assert_true(latest_widget(env).text:find("OFF (native_disarmed)", 1, true) ~= nil, "M15: HUD shows OFF (native_disarmed)")

-- Disable native and verify sizescore reload explicitly warns restart_required
local reload_replies = {}
env.console_cmds["sizescore"]("sizescore reload", { "reload" }, { Log = function(_, m) table.insert(reload_replies, m) end })
local joined_reply = table.concat(reload_replies, "\n")
assert_true(joined_reply:find("restart", 1, true) ~= nil, "sizescore reload warns restart required after disarm")
env.restore_loadlib()

-- =========================================================================
-- Test 2: Lifecycle hook registration failure retry & bounded backoff
-- =========================================================================
write_file(mod_root .. "\\Scripts\\config.lua", "return {}\n")
local env_retry = setup_mock_env({
    mock_native = true,
    hook_fail_counts = {
        ["/Script/Engine.PlayerController:ClientRestart"] = 2,
    },
    notify_fail_count = 1,
})
env_retry.step_loop(1) -- attempt 1 fails -> backoff 1 tick
assert_eq(env_retry.registered_hooks["/Script/Engine.PlayerController:ClientRestart"], nil, "failed RegisterHook not marked installed")
assert_eq(env_retry.registered_hooks["notify:/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Survivor.BP_FirstPersonCharacter_cLeon_Character_Survivor_C"], nil, "failed NotifyOnNewObject not marked installed")
env_retry.step_loop(1) -- attempt 2: NotifyOnNewObject succeeds, ClientRestart fails again -> backoff 2 ticks
assert_true(env_retry.registered_hooks["notify:/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Survivor.BP_FirstPersonCharacter_cLeon_Character_Survivor_C"] ~= nil, "NotifyOnNewObject succeeded on retry")
env_retry.step_loop(2) -- attempt 3 after backoff: ClientRestart succeeds!
assert_true(env_retry.registered_hooks["/Script/Engine.PlayerController:ClientRestart"] ~= nil, "ClientRestart succeeded after backoff retry")
env_retry.restore_loadlib()

-- =========================================================================
-- Test 3: Failed WriteStats & stale stats.txt detection at startup (L27)
-- =========================================================================
local stats_path = mod_root .. "\\runtime\\stats.txt"
write_file(stats_path, "hook_registered=1\nabi_ok=1\nstats_seq=99\nchecksum=00000000\n")
local env_stale = setup_mock_env({ mock_native = true, fail_write_stats = true })
local joined_logs = table.concat(env_stale.logs, "\n")
assert_true(joined_logs:find("stats_write_failed", 1, true) ~= nil, "failed WriteStats rejected instead of trusting stale stats.txt")
assert_true(env_stale.native_mock.disable_calls >= 1, "CmdDisable called when WriteStats failed")
-- L27: the previous stats.txt is preserved as .prev and restored on failure.
local restored_stats = read_file(stats_path)
assert_true(restored_stats ~= nil and restored_stats:find("hook_registered=1", 1, true) ~= nil,
    "L27: previous stats.txt restored after failed native init")
assert_eq(read_file(stats_path .. ".prev"), nil, "L27: stats.txt.prev cleaned up after restore")
env_stale.restore_loadlib()

-- =========================================================================
-- Test 4: Real SizeScoreHook.dll loaded via package.loadlib without UE4SS.dll
--         (proves real DLL export loading + fail-closed when UE4SS absent)
--         + DEGRADED fallback M2/L10
-- =========================================================================
local env_real = setup_mock_env({ mock_native = false })
local real_logs = table.concat(env_real.logs, "\n")
assert_true(real_logs:find("missing_ue4ss_dll", 1, true) ~= nil, "real SizeScoreHook.dll fails closed cleanly when UE4SS.dll absent")

write_file(mod_root .. "\\Scripts\\config.lua", "return { allow_degraded_fallback = true }\n")
local env_deg = setup_mock_env({ mock_native = false })
env_deg.step_loop(1)
local deg_path = "/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Hunter.BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server)"
local deg_cb = env_deg.registered_hooks[deg_path]
assert_true(deg_cb ~= nil, "degraded post-hook registered when opted in")
env_deg.look_map[env_deg.ps1._addr] = 45
deg_cb(nil, { get = function() return make_array({ env_deg.ps1 }) end }, { get = function() return make_array({ 45 }) end })
assert_eq(env_deg.look_map[env_deg.ps1._addr], 22, "degraded post-hook adjusts LookState 45 -> 22 (carry 0.5)")

-- M2: Chain Tag mode (GameMode == 2) is excluded exactly like the native path.
env_deg.gs.GameMode = 2
env_deg.look_map[env_deg.ps1._addr] = 45
deg_cb(nil, { get = function() return make_array({ env_deg.ps1 }) end }, { get = function() return make_array({ 45 }) end })
assert_eq(env_deg.look_map[env_deg.ps1._addr], 45, "M2: degraded hook does nothing in Chain Tag (mode=2)")
env_deg.gs.GameMode = 0

-- L10: carry is reset when the player's multiplier changes (mirrors native).
-- Change the local hider's class to size 1.5 and force a session/survivor refresh.
local cls15 = make_obj(0x50009999)
function cls15:GetFullName() return "BlueprintGeneratedClass /Game/Cube_1point5.Cube_1point5_C" end
env_deg.pawn1.GetClass = function(self) return cls15 end
env_deg.pawn1.BodyCapsule = make_obj(0x50009998, { CapsuleHalfHeight = 58.5 })
env_deg.console_cmds["sizescore"]("sizescore reload", { "reload" }, nil)
env_deg.step_loop(1)
env_deg.look_map[env_deg.ps1._addr] = 45
deg_cb(nil, { get = function() return make_array({ env_deg.ps1 }) end }, { get = function() return make_array({ 45 }) end })
-- 45 * 1.5 = 67.5 -> 67 with a fresh carry; 68 if the stale 0.5 carry leaked.
assert_eq(env_deg.look_map[env_deg.ps1._addr], 67, "L10: degraded carry reset on multiplier change")
env_deg.restore_loadlib()

-- =========================================================================
-- Test 5: C1 session inspection shapes (real table / ForEach / failures),
--         H2 empty tag, M3 net-mode-gated offline branch
-- =========================================================================
write_file(mod_root .. "\\Scripts\\config.lua", "return {}\n")
local env_sess = setup_mock_env({ mock_native = true })
env_sess.step_loop(1)

local function force_sync_and_reason(env2)
    env2.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
    return last_policy_reason(env2)
end

-- ForEach-shaped Settings (equivalent legacy UE4SS shape) still works.
env_sess.session_state.shape = "foreach"
assert_eq(force_sync_and_reason(env_sess), "private_lobby_allowed", "C1: ForEach-shaped Settings still allowed")

env_sess.session_state.shape = "table"
env_sess.session_state.is_private = true
env_sess.session_state.session_tag = "SearchTag_36"
assert_eq(force_sync_and_reason(env_sess), "private_lobby_allowed", "C1: real table shape allowed")

-- H2: empty SessionTag must fail closed.
env_sess.session_state.session_tag = ""
assert_eq(force_sync_and_reason(env_sess), "session_tag_unknown_blocked", "H2: empty SessionTag blocked")

-- C1 failure shapes: precise reasons.
env_sess.session_state.session_tag = "SearchTag_36"
env_sess.session_state.shape = "get_value_nil"
assert_eq(force_sync_and_reason(env_sess), "get_value_failed", "C1: GetValue nil -> get_value_failed")
env_sess.session_state.shape = "settings_nil"
assert_eq(force_sync_and_reason(env_sess), "settings_missing", "C1: Settings nil -> settings_missing")
env_sess.session_state.shape = "settings_empty"
assert_eq(force_sync_and_reason(env_sess), "settings_empty", "C1: empty Settings -> settings_empty")
env_sess.session_state.shape = "settings_iter_failed"
assert_eq(force_sync_and_reason(env_sess), "settings_iter_failed", "C1: non-iterable Settings -> settings_iter_failed")
env_sess.session_state.shape = "read_error"
assert_eq(force_sync_and_reason(env_sess), "read_error", "C1: GetSessionSettings throw -> read_error")
env_sess.session_state.shape = "table"
env_sess.opts.no_subsystem = true
assert_eq(force_sync_and_reason(env_sess), "no_subsystem", "C1: missing subsystem -> no_subsystem")
env_sess.opts.no_subsystem = false

-- M3: no session object + solo + non-Standalone net mode must NOT fail open.
env_sess.session_state.active = false
env_sess.gs.PlayerArray = make_array({ env_sess.ps1 })
env_sess.active_survivor_pawns[2] = nil
env_sess.session_state.net_mode = 1 -- NM_Listen: online lobby in flight
assert_eq(force_sync_and_reason(env_sess), "unverified_multiplayer_session", "M3: listen net mode without session fails closed")
env_sess.session_state.net_mode = 2 -- NM_Client
assert_eq(force_sync_and_reason(env_sess), "unverified_multiplayer_session", "M3: client net mode without session fails closed")
env_sess.session_state.net_mode = 0 -- NM_Standalone: real offline play
assert_eq(force_sync_and_reason(env_sess), "offline_local_authority", "M3: standalone offline allowed")

-- M3 (as in the real game): the net mode is not exposed to Lua (net_mode == nil).
-- A transiently missing session must never be mistaken for offline play.
env_sess.session_state.net_mode = nil
assert_eq(force_sync_and_reason(env_sess), "unverified_multiplayer_session",
    "M3: net mode unknown + session seen earlier in this world is never offline")
-- A fresh world resets the session history; offline then needs a STABLE absence.
env_sess.set_world((env_sess.pc:GetWorld() == env_sess.world1) and env_sess.world2 or env_sess.world1)
env_sess.gs.PlayerArray = make_array({ env_sess.ps1 })
assert_eq(force_sync_and_reason(env_sess), "session_unverified_offline", "M3: first no-session refresh blocked")
assert_eq(force_sync_and_reason(env_sess), "session_unverified_offline", "M3: second no-session refresh blocked")
assert_eq(force_sync_and_reason(env_sess), "offline_local_authority", "M3: stable absence (3 refreshes) = offline play")
-- Once an online session is observed, a later absence must not fall back to offline.
env_sess.session_state.active = true
assert_eq(force_sync_and_reason(env_sess), "private_lobby_allowed", "M3: session active again")
env_sess.session_state.active = false
assert_eq(force_sync_and_reason(env_sess), "unverified_multiplayer_session",
    "M3: saw_session blocks the offline fallback")
env_sess.session_state.active = true

-- L26: only SessionTag/IsPrivate are converted (not all 13 settings), and a
-- client without authority does not inspect the session at all.
env_sess.session_state.active = true
env_sess.session_state.shape = "table"
env_sess.session_state.is_private = true
env_sess.session_state.session_tag = "SearchTag_36"
env_sess.gs._authority = true
local conv0 = env_sess.redpoint_diag.conversions
assert_eq(force_sync_and_reason(env_sess), "private_lobby_allowed", "L26: authority restored")
local conv_delta = env_sess.redpoint_diag.conversions - conv0
assert_true(conv_delta >= 1 and conv_delta <= 2,
    "L26: converts only SessionTag/IsPrivate (" .. tostring(conv_delta) .. " of 13 settings)")
env_sess.gs._authority = false
local conv1 = env_sess.redpoint_diag.conversions
force_sync_and_reason(env_sess)
assert_eq(env_sess.redpoint_diag.conversions, conv1, "L26: session settings not read without authority")
env_sess.gs._authority = true
env_sess.restore_loadlib()

-- =========================================================================
-- Test 6: M4 BodyCapsule preference + multiplier hysteresis; L5 label sanitize
-- =========================================================================
write_file(mod_root .. "\\Scripts\\config.lua", "return {}\n")
local env_m4 = setup_mock_env({ mock_native = true })
env_m4.step_loop(1)

-- BodyCapsule (39.0) must win over CapsuleComponent (78.0) for unknown classes.
local ps3, pawn3 = env_m4.make_survivor_pair(0x42000100, 0x52000100,
    "BlueprintGeneratedClass /Game/Cube_Custom.Cube_Custom_C", "Custom",
    { capsule_hh = 78.0, body_hh = 39.0 })
env_m4.gs.PlayerArray = make_array({ env_m4.ps1, env_m4.ps2, ps3 })
env_m4.active_survivor_pawns[3] = pawn3
env_m4.step_loop(1)
local e3 = payload_entries(env_m4)["42000100"]
assert_true(e3 ~= nil, "M4: custom survivor synced")
assert_true(math.abs((e3 and e3.mult or 0) - 1.0) < 1e-6, "M4: BodyCapsule (39.0) preferred over CapsuleComponent (78.0)")

-- +1.5% capsule jitter must not change the multiplier (hysteresis).
pawn3.BodyCapsule.CapsuleHalfHeight = 39.6
env_m4.step_loop(4)
local e3b = payload_entries(env_m4)["42000100"]
assert_true(math.abs((e3b and e3b.mult or 0) - 1.0) < 1e-6, "M4: <=5% jitter keeps previous multiplier")

-- A real size change (>5%) does update the multiplier.
pawn3.BodyCapsule.CapsuleHalfHeight = 60.0
env_m4.step_loop(4)
local e3c = payload_entries(env_m4)["42000100"]
assert_true(math.abs((e3c and e3c.mult or 0) - 1.54) < 1e-6, "M4: >5% change updates multiplier")

-- Hysteresis memory resets on round start.
env_m4.gs.MainGamePhase = 0
env_m4.step_loop(1)
env_m4.gs.MainGamePhase = 2
env_m4.step_loop(1)
pawn3.BodyCapsule.CapsuleHalfHeight = 39.6
env_m4.step_loop(4)
local e3d = payload_entries(env_m4)["42000100"]
assert_true(math.abs((e3d and e3d.mult or 0) - 1.02) < 1e-6, "M4: hysteresis memory reset on round start")

-- L9: populating class sizes from GameState variations invalidates ClassMetaCache
-- (the class was cached earlier with class_size=nil, so it previously stayed on
-- the geometry path for the whole world).
local cls3 = pawn3:GetClass()
local variation_item = {
    Class_2_122E65BB4F4033C2254DE1B1CBBC67DA = cls3,
    ShowText_5_121F4DEB4CBC58F3C3591CA00A436D2B = { ToString = function() return "x1.5" end },
}
env_m4.gs.SurvivorVariations = make_array({ variation_item })
env_m4.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
local e3e = payload_entries(env_m4)["42000100"]
assert_true(math.abs((e3e and e3e.mult or 0) - 1.5) < 1e-6, "L9: ClassMetaCache invalidated when variations populate class sizes")

-- L5: control characters and '|' are stripped from player labels; truncation is
-- byte-safe for UTF-8 (never produces a broken code point).
env_m4.ps1.CustomPlayerName = { ToString = function() return "Al\nice|Evil\tName" end }
env_m4.console_cmds["sizescore"]("sizescore status", { "status" }, nil) -- force label recompute
local e1 = payload_entries(env_m4)["40000100"]
assert_true(e1 ~= nil, "L5: labelled survivor present")
assert_true(e1 and e1.label == "Al ice Evil Name", "L5: control chars and '|' stripped from label")
assert_true(e1 and not e1.label:find("[%c|]"), "L5: no control/pipe bytes in payload label")

env_m4.ps1.CustomPlayerName = { ToString = function() return string.rep("\208\150", 40) end } -- 40 x Cyrillic Zhe (2 bytes)
env_m4.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
local e1u = payload_entries(env_m4)["40000100"]
assert_true(e1u ~= nil, "L5: UTF-8 labelled survivor present")
assert_true(e1u and #e1u.label <= 36, "L5: label truncated to <= 36 bytes")
assert_true(e1u and (#e1u.label % 2) == 0, "L5: UTF-8 label truncated on a code-point boundary")
if utf8 and utf8.len then
    assert_true(e1u ~= nil and utf8.len(e1u.label) ~= nil, "L5: truncated label is valid UTF-8")
end
env_m4.restore_loadlib()

-- =========================================================================
-- Test 7: H1 fail-open IPC write failure -> CmdDisable latch after 3 failures
-- =========================================================================
write_file(mod_root .. "\\Scripts\\config.lua", "return {}\n")
local env_h1 = setup_mock_env({ mock_native = true })
env_h1.step_loop(1)
assert_true(env_h1.native_mock.mult_gen >= 1, "H1: native armed with enabled=1 first")
assert_true(env_h1.native_mock.last_mult_body:find("enabled=1", 1, true) ~= nil, "H1: enabled=1 pushed")

-- Simulate an unwritable runtime IPC directory for config.cfg / multipliers.cfg.
local real_io_open = io.open
io.open = function(path, mode)
    if path and (path:find("config.cfg.tmp", 1, true) or path:find("multipliers.cfg.tmp", 1, true)) then
        return nil, "simulated_write_failure"
    end
    return real_io_open(path, mode)
end
env_h1.session_state.is_private = false -- policy now demands enabled=0
-- Force an immediate policy refresh (phase-2 session cache TTL is 8 ticks).
env_h1.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
env_h1.step_loop(3)
io.open = real_io_open

assert_true(env_h1.native_mock.disable_calls >= 1, "H1: CmdDisable called after repeated write failures")
assert_true(logs_contain(env_h1, "native_config_write_failed"), "H1: one ERROR logged with reason native_config_write_failed")
-- Force another sync so status.txt carries the disarm reason.
env_h1.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
local h1_status = read_file(mod_root .. "\\runtime\\status.txt") or ""
assert_true(h1_status:find("reason=native_config_write_failed", 1, true) ~= nil,
    "H1: status reflects the write-failure disarm")
env_h1.restore_loadlib()

-- =========================================================================
-- Test 8: M5 bounded ack retry/backoff + sync_fail_count in status.txt
-- =========================================================================
write_file(mod_root .. "\\Scripts\\config.lua", "return {}\n")
local env_m5 = setup_mock_env({ mock_native = true, fail_configure = true, fail_sync_multipliers = true })
env_m5.step_loop(20)
-- Without backoff this would be 20 CmdConfigure calls (one per tick); with
-- 1,2,4,8,16 backoff only ~5 attempts fit into 20 ticks.
assert_true(env_m5.native_mock.configure_calls <= 7,
    "M5: configure attempts bounded by backoff (calls=" .. tostring(env_m5.native_mock.configure_calls) .. ")")
local m5_status = read_file(mod_root .. "\\runtime\\status.txt") or ""
assert_true(m5_status:find("sync_fail_count=", 1, true) ~= nil, "M5: status exposes sync_fail_count")
assert_true(count_log(env_m5, "bounded backoff") == 1, "M5: failure warning logged exactly once")
env_m5.restore_loadlib()

-- =========================================================================
-- Test 9: M9 foreign config instance -> OFF reason foreign_instance_config,
--         non-latching (no CmdDisable / no restart_required)
-- =========================================================================
write_file(mod_root .. "\\Scripts\\config.lua", "return {}\n")
local env_m9 = setup_mock_env({ mock_native = true })
env_m9.step_loop(1)
assert_true(env_m9.native_mock.mult_gen >= 1, "M9: armed before foreign-config test")
env_m9.native_mock.last_cmd_status = "foreign_config_instance"
env_m9.console_cmds["sizescore"]("sizescore reset", { "reset" }, nil) -- change round token -> mult push
env_m9.step_loop(2)
assert_true(logs_contain(env_m9, "foreign_config_instance"), "M9: foreign config instance logged")
assert_eq(env_m9.native_mock.disable_calls, 0, "M9: foreign config instance does not latch CmdDisable")
assert_eq(env_m9.native_mock.restart_required, 0, "M9: foreign config instance does not latch restart_required")
local m9_status = read_file(mod_root .. "\\runtime\\status.txt") or ""
assert_true(m9_status:find("reason=foreign_instance_config", 1, true) ~= nil, "M9: status reason=foreign_instance_config")
env_m9.restore_loadlib()

-- =========================================================================
-- Test 10: M6 data-only latch -> CmdReenable; M10 hook_never_matched
-- =========================================================================
write_file(mod_root .. "\\Scripts\\config.lua", "return {}\n")
local env_data = setup_mock_env({ mock_native = true })
env_data.step_loop(1)
assert_true(env_data.native_mock.mult_gen >= 1, "M6: armed before data-latch test")

-- Native reports a data-only quarantine latch (restart_kind=data, ABI still OK).
env_data.native_mock.abi_ok = 1
env_data.native_mock.restart_required = 0
env_data.native_mock.restart_kind = "data"
env_data.native_mock.abi_status = "array_bounds_mismatch"
env_data.console_cmds["sizescore"]("sizescore status", { "status" }, nil) -- force ABI poll
assert_true(env_data.native_mock.reenable_calls >= 1, "M6: CmdReenable called for restart_kind=data")
assert_true(logs_contain(env_data, "data-only latch reset"), "M6: data latch reset logged")
assert_eq(env_data.native_mock.disable_calls, 0, "M6: data-only latch is not treated as a permanent ABI latch")
local data_status = read_file(mod_root .. "\\runtime\\status.txt") or ""
assert_true(data_status:find("restart_kind=none", 1, true) ~= nil, "M6: status restart_kind=none after CmdReenable")

-- M10: active + armed + target_matches == 0 for >30 s -> warn ONCE, status flag,
-- HUD stays functional (scaling is not disabled).
env_data.step_loop(130)
assert_eq(count_log(env_data, "hook_never_matched"), 1, "M10: hook_never_matched warned exactly once")
assert_eq(latest_widget(env_data).visible, 3, "M10: HUD stays functional after hook_never_matched")
local m10_status = read_file(mod_root .. "\\runtime\\status.txt") or ""
assert_true(m10_status:find("hook_never_matched=1", 1, true) ~= nil, "M10: status exposes hook_never_matched=1")
env_data.restore_loadlib()

-- =========================================================================
-- Test 11: H3 refresh loop cannot die: SyncQueued guard + pcall + fail-closed
-- =========================================================================
write_file(mod_root .. "\\Scripts\\config.lua", "return {}\n")
local env_h3 = setup_mock_env({ mock_native = true, defer_game_thread = true })
env_h3.step_loop(1) -- boot schedules the first tick callback (GameThread stalled)
assert_eq(#env_h3.deferred, 1, "H3: first tick callback queued")
env_h3.step_loop(3) -- further 250ms ticks while the GameThread callback never runs
assert_eq(#env_h3.deferred, 1, "H3: SyncQueued prevents accumulating queued callbacks during a stall")
env_h3.flush_deferred()
assert_eq(#env_h3.deferred, 0, "H3: queued callback consumed and SyncQueued cleared")

-- Any Lua error inside the tick is caught, logged once per unique message, and
-- repeated failures fail closed with reason=internal_error.
env_h3.opts.throw_findfirstof = true
for _ = 1, 4 do
    env_h3.step_loop(1)
    env_h3.flush_deferred()
end
assert_true(logs_contain(env_h3, "sync_state failed (logged once)"), "H3: sync_state error caught and logged")
assert_eq(count_log(env_h3, "sync_state failed (logged once)"), 1, "H3: identical loop error logged only once")
assert_true(logs_contain(env_h3, "internal_error"), "H3: repeated loop failures fail closed with internal_error")
env_h3.opts.throw_findfirstof = false
env_h3.restore_loadlib()

orig_print(string.format("MainIntegration checks=%d failures=%d", checks, failures))
if failures > 0 then os.exit(1) end
