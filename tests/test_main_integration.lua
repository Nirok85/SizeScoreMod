-- Integration tests for Mod/SizeScoreMod/Scripts/main.lua using mocked UE4SS APIs.
-- Expects global _TEST_MOD_ROOT to point to a temporary copy of Mod/SizeScoreMod.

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

-- Helper to create mock UE objects
local function make_obj(addr, props)
    local o = props or {}
    o._addr = addr
    o._valid = true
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

    local function make_survivor_pair(ps_addr, pawn_addr, cls_name, pname)
        local cls = make_obj(pawn_addr + 0x10)
        function cls:GetFullName() return cls_name end
        local cap = make_obj(pawn_addr + 0x20, { CapsuleHalfHeight = 39.0 })
        local pawn = make_obj(pawn_addr, {
            CapsuleComponent = cap,
            Mesh = make_obj(pawn_addr + 0x30, { RelativeScale3D = { X = 0.6 } }),
        })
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

    local session_state = {
        active = true,
        is_private = true,
        session_tag = "SearchTag_36",
    }
    local sub = make_obj(0x90000100)
    local redpoint_lib = make_obj(0x90000200)
    function redpoint_lib:Conv_FOnlineSessionSettingBPToString(setting)
        return { ToString = function() return tostring(setting._str or "") end }
    end
    function sub:GetSessionSettings()
        if not session_state.active then
            return make_obj(0, { _valid = false })
        end
        local entries = {
            {
                k = { get = function() return { ToString = function() return "SessionTag" end } end },
                v = { get = function() return { _str = session_state.session_tag, Data = {} } end },
            },
            {
                k = { get = function() return { ToString = function() return "IsPrivate" end } end },
                v = { get = function() return { _str = tostring(session_state.is_private), Data = { AsBool = session_state.is_private } } end },
            },
        }
        local settings_tbl = {}
        function settings_tbl:ForEach(cb)
            for _, e in ipairs(entries) do cb(e.k, e.v) end
        end
        local val_obj = { Settings = settings_tbl }
        local res_obj = make_obj(0x90000300)
        function res_obj:GetValue() return val_obj end
        return res_obj
    end

    -- Mock native DLL state
    local native_mock = {
        registered = 0,
        abi_ok = 0,
        restart_required = 0,
        abi_status = "not_initialized",
        last_cmd_status = "not_initialized",
        stats_seq = 0,
        config_gen = 0,
        mult_gen = 0,
        fail_write_stats = opts.fail_write_stats or false,
        fail_configure = opts.fail_configure or false,
        last_mult_body = "",
        ensure_calls = 0,
        disable_calls = 0,
        reset_calls = 0,
    }

    local function write_mock_stats()
        if native_mock.fail_write_stats then
            return
        end
        native_mock.stats_seq = native_mock.stats_seq + 1
        local lines = {
            "instance_id=TEST1234",
            "stats_seq=" .. tostring(native_mock.stats_seq),
            "config_gen=" .. tostring(native_mock.config_gen),
            "mult_gen=" .. tostring(native_mock.mult_gen),
            "last_cmd_status=" .. native_mock.last_cmd_status,
            "hook_registered=" .. tostring(native_mock.registered),
            "abi_ok=" .. tostring(native_mock.abi_ok),
            "abi_errors=0",
            "abi_status=" .. native_mock.abi_status,
            "restart_required=" .. tostring(native_mock.restart_required),
            "ue4ss_version=4.0.0.0",
            "enabled=" .. tostring(native_mock.abi_ok),
        }
        table.insert(lines, "checksum=" .. SizeMath.fnv1a_32_lines(lines))
        write_file(mod_root .. "\\runtime\\stats.txt", table.concat(lines, "\n") .. "\n")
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
                    if native_mock.fail_configure then
                        native_mock.last_cmd_status = "config_checksum_mismatch"
                        return
                    end
                    local s = read_file(mod_root .. "\\runtime\\config.cfg") or ""
                    local gen = s:match("config_gen=(%d+)")
                    if gen then native_mock.config_gen = tonumber(gen) end
                    native_mock.last_cmd_status = "ok"
                end
            elseif sym == "CmdSyncMultipliers" then
                return function()
                    local s = read_file(mod_root .. "\\runtime\\multipliers.cfg") or ""
                    native_mock.last_mult_body = s
                    local gen = s:match("mult_gen=(%d+)")
                    if gen then native_mock.mult_gen = tonumber(gen) end
                    native_mock.last_cmd_status = "ok"
                end
            elseif sym == "CmdWriteStats" then
                return write_mock_stats
            elseif sym == "CmdResetStats" then
                return function() native_mock.reset_calls = native_mock.reset_calls + 1 end
            elseif sym == "CmdDisable" then
                return function()
                    native_mock.disable_calls = native_mock.disable_calls + 1
                    native_mock.abi_ok = 0
                    native_mock.restart_required = 1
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
    _G.ExecuteInGameThread = function(fn) fn() end
    _G.ExecuteWithDelay = function(ms, fn) table.insert(delayed_cbs, { ms = ms, fn = fn }) end

    local active_survivor_pawns = { pawn1, pawn2 }
    _G.FindFirstOf = function(name)
        if name == "BP_GameState_cLeon_C" then return gs end
        if name == "World" then return current_world end
        if name == "OnlineSessionSubsystem" then return sub end
        return nil
    end
    _G.FindAllOf = function(name)
        if name == "PlayerController" then return { pc } end
        if name == "BP_FirstPersonCharacter_cLeon_Character_Survivor_C" then return active_survivor_pawns end
        return nil
    end
    _G.StaticFindObject = function(path)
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

    dofile(mod_root .. "\\Scripts\\main.lua")

    local function restore_loadlib()
        package.loadlib = orig_loadlib
        _G.print = orig_print
    end

    local function step_loop(n)
        n = n or 1
        for _ = 1, n do
            -- Find latest refresh_loop callback (delay == 250 or 1000)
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
        gs = gs,
        pc = pc,
        look_map = look_map,
        ps1 = ps1,
        ps2 = ps2,
        pawn1 = pawn1,
        pawn2 = pawn2,
        active_survivor_pawns = active_survivor_pawns,
        make_survivor_pair = make_survivor_pair,
        set_world = function(w) current_world = w end,
        world1 = world1,
        world2 = world2,
        step_loop = step_loop,
        restore_loadlib = restore_loadlib,
        opts = opts,
    }
end

-- =========================================================================
-- Test 1: Happy path, IPC sync, HUD, session cache, PlayerState reconcile,
--         world transition, hotkey reload, and restart-required semantics
-- =========================================================================
write_file(mod_root .. "\\Scripts\\config.lua", "return {}\n")
local env = setup_mock_env({ mock_native = true })

-- Run initial 1000ms boot callback + first refresh_loop tick
assert_true(#env.delayed_cbs >= 1, "boot ExecuteWithDelay scheduled")
env.step_loop(1) -- runs 1000ms starter -> calls refresh_loop -> runs tick 1
assert_eq(env.native_mock.registered, 1, "native hook registered")
assert_eq(env.native_mock.abi_ok, 1, "native abi_ok=1")
assert_true(env.native_mock.config_gen >= 1, "config_gen acked")
assert_true(env.native_mock.mult_gen >= 1, "mult_gen acked")
assert_true(env.native_mock.last_mult_body:find("Hider", 1, true) ~= nil or env.native_mock.last_mult_body:find("Alice", 1, true) ~= nil, "multipliers synced for Alice")
assert_true(#env.hud_widgets == 1, "HUD widget created on tick 1")
assert_eq(env.hud_widgets[1].visible, 3, "HUD HitTestInvisible when active")
assert_true(env.hud_widgets[1].text:find("Score x0.5", 1, true) ~= nil, "HUD displays local survivor 0.5x")

-- Session policy transition: lobby switches to public -> detected within lobby/active TTL
env.session_state.is_private = false
env.gs.MainGamePhase = 0 -- lobby phase (2-tick TTL)
env.step_loop(3)
assert_true(env.hud_widgets[1].visible == 2, "HUD hidden in lobby phase 0")
env.gs.MainGamePhase = 2 -- phase transition triggers immediate session cache refresh!
env.step_loop(1)
assert_true(env.hud_widgets[1].text:find("public_lobby_blocked", 1, true) ~= nil, "public lobby blocks scaling immediately on phase change")

-- Restore private lobby (with phase still 2, PolicyAllowed=false uses 2-tick TTL)
env.session_state.is_private = true
env.step_loop(2)
assert_true(env.hud_widgets[1].text:find("Score x0.5", 1, true) ~= nil, "scaling resumes on private lobby within 2-tick TTL")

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
assert_true(env.hud_widgets[2].text:find("disabled_by_config", 1, true) ~= nil, "F7 toggled scaling off")
env.registered_keys[118]() -- toggle back on
assert_true(env.hud_widgets[2].text:find("Score x0.5", 1, true) ~= nil, "F7 toggled scaling back on")

write_file(mod_root .. "\\Scripts\\config.lua", 'return { hotkey_toggle = "F8", size_overrides = "invalid_should_not_crash" }\n')
env.console_cmds["sizescore"]("sizescore reload", { "reload" }, nil)
assert_true(env.registered_keys[119] ~= nil, "F8 hotkey bound on reload")
-- Pressing old F7 must now be inert!
env.registered_keys[118]()
assert_true(env.hud_widgets[2].text:find("Score x0.5", 1, true) ~= nil, "old F7 became inert after reload to F8")
-- Pressing F8 toggles!
env.registered_keys[119]()
assert_true(env.hud_widgets[2].text:find("disabled_by_config", 1, true) ~= nil, "new F8 toggles after reload")
env.registered_keys[119]() -- restore enabled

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

-- Disable native and verify sizescore reload explicitly warns restart_required
env.native_mock.abi_ok = 0
env.native_mock.restart_required = 1
env.native_mock.abi_status = "fframe_object_mismatch"
env.step_loop(8) -- trigger ABI poll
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
-- Test 3: Failed WriteStats & stale stats.txt detection at startup
-- =========================================================================
write_file(mod_root .. "\\runtime\\stats.txt", "hook_registered=1\nabi_ok=1\nstats_seq=99\nchecksum=00000000\n")
local env_stale = setup_mock_env({ mock_native = true, fail_write_stats = true })
local joined_logs = table.concat(env_stale.logs, "\n")
assert_true(joined_logs:find("stats_write_failed", 1, true) ~= nil, "failed WriteStats rejected instead of trusting stale stats.txt")
assert_true(env_stale.native_mock.disable_calls >= 1, "CmdDisable called when WriteStats failed")
env_stale.restore_loadlib()

-- =========================================================================
-- Test 4: Real SizeScoreHook.dll loaded via package.loadlib without UE4SS.dll
--         (proves real DLL export loading + fail-closed when UE4SS absent)
-- =========================================================================
local env_real = setup_mock_env({ mock_native = false })
local real_logs = table.concat(env_real.logs, "\n")
assert_true(real_logs:find("missing_ue4ss_dll", 1, true) ~= nil, "real SizeScoreHook.dll fails closed cleanly when UE4SS.dll absent")

-- Also test degraded LookState post-hook opt-in when native unavailable
write_file(mod_root .. "\\Scripts\\config.lua", "return { allow_degraded_fallback = true }\n")
local env_deg = setup_mock_env({ mock_native = false })
env_deg.step_loop(1)
local deg_cb = env_deg.registered_hooks["/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Hunter.BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server)"]
assert_true(deg_cb ~= nil, "degraded post-hook registered when opted in")
env_deg.look_map[env_deg.ps1._addr] = 45
deg_cb(nil, { get = function() return make_array({ env_deg.ps1 }) end }, { get = function() return make_array({ 45 }) end })
assert_eq(env_deg.look_map[env_deg.ps1._addr], 22, "degraded post-hook adjusts LookState 45 -> 22")

env_deg.restore_loadlib()
orig_print(string.format("MainIntegration checks=%d failures=%d", checks, failures))
if failures > 0 then os.exit(1) end
