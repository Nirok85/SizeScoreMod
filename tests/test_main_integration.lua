-- Integration tests for Mod/SizeScoreMod/Scripts/main.lua using mocked UE4SS APIs.
-- Expects global _TEST_MOD_ROOT (template mod copy) and _TEST_ENV_ROOTS (one
-- pre-created isolated Mod-tree copy per environment).
--
-- AUDIT_v3 fixes covered here:
--   CRIT-2 adapter (non-latching statuses), HIGH-10 (executable ForEach-less
--   proof), HIGH-11 (UObject-shaped GetSessionSettings + FName capture),
--   MED-19 (GI vs FindFirstOf fallback), MED-20 (HUD position/colour mock),
--   MED-21 (all HUD strings incl. two-space "%.2f" format), MED-22 (trail
--   rotation, min_points config->IPC payload), LOW-17 (machine-readable SKIPs,
--   distinct config defaults), NIT-9 (no swallowed errors, deterministic
--   benchmark bound, per-environment runtime/ dirs), plus regression tests for
--   HIGH-1, HIGH-3, HIGH-4, MED-16 and the v1.1.2 status/HUD/version contract.
--
-- Covers (v1.1.x): C1 real UE4SS Settings-table shape (plain table, no
-- :ForEach) + ForEach shape + failure shapes; real-UObject result shape;
-- H1 IPC write-failure fail-closed disarm; H2 empty SessionTag; H3 resilient
-- refresh loop; M1 live subsystem resolution; M2 degraded mode validity;
-- M3 net-mode-gated offline branch; M4 BodyCapsule preference and multiplier
-- hysteresis; M5 ack backoff; M9 instance_id in IPC payloads; M15 native health
-- HUD; L5 label sanitization; L9/L10/L11; L12; L27 stats restore; L30 lobby
-- badge; M16 status.txt; HIGH-3 foreign instance non-terminal; HIGH-4 init
-- retry; MED-16 stale multipliers disarm.

local mod_root = assert(_TEST_MOD_ROOT, "_TEST_MOD_ROOT must be set"):gsub("/", "\\")
local env_roots = _TEST_ENV_ROOTS or {}
local env_cursor = 0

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

-- Canonical IPC checksum (CROSS-FILE CONTRACT #2): SizeMath.fnv1a_32_lines now
-- implements the full canonical rule, so this helper only has to pass the raw
-- non-checksum lines.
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

-- Helper to create mock UE objects. The mock mirrors the two things main.lua's
-- is_valid()/addr_hex() actually use: :IsValid() and :GetAddress().
-- AUDIT-02: controllable io.open failure injection. A real permission/sharing error
-- on Scripts\config.lua must NOT look like "file absent"; tests install entries here
-- before boot or during a reload and clear them afterwards. Keyed by normalized
-- lowercase path, affects read modes only.
local real_io_open_all = io.open
local IO_FAIL_MAP = {}
io.open = function(path, mode)
    local key = tostring(path):gsub("/", "\\"):lower()
    local entry = IO_FAIL_MAP[key]
    if entry == nil then
        -- main.lua resolves the same file through its own MOD_ROOT spelling, so an
        -- exact string match is not guaranteed: accept a suffix match too.
        for map_key, map_entry in pairs(IO_FAIL_MAP) do
            if #map_key <= #key and key:sub(-#map_key) == map_key then
                entry = map_entry
                break
            end
        end
    end
    if entry and (mode == nil or tostring(mode):find("r") ~= nil) then
        return entry[1], entry[2], entry[3]
    end
    return real_io_open_all(path, mode)
end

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
        -- AUDIT-19: the preliminary verdict is now labelled "Session policy" so it
        -- cannot be read as the effective scoring state.
        local r = l:match("Session policy: allowed=[%a]+ reason=(%S+)")
            or l:match("Policy state: allowed=[%a]+ reason=(%S+)")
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

local function first_log_index(env, needle)
    for i, l in ipairs(env.logs) do
        if tostring(l):find(needle, 1, true) then return i end
    end
    return nil
end

-- Extract "ps=<hex>|mult|size|label" from the last multipliers.cfg payload.
-- AUDIT-18: payload decimals are invariant (always '.'), so parse them with a
-- locale-independent helper rather than the locale-sensitive tonumber().
local function parse_invariant_decimal(s)
    if type(s) ~= "string" then return nil end
    local int, frac = s:match("^(%-?%d+)%.(%d+)$")
    if not int then
        local only_int = s:match("^(%-?%d+)$")
        if only_int then return tonumber(only_int) end
        return nil
    end
    local sign = 1
    if int:sub(1, 1) == "-" then
        sign = -1
        int = int:sub(2)
    end
    local scale = 10 ^ #frac
    return sign * (tonumber(int) + tonumber(frac) / scale)
end

local function payload_entries(env)
    local out = {}
    for line in (env.native_mock.last_mult_body or ""):gmatch("[^\n]+") do
        local hex, mult, size, label = line:match("^ps=(%x+)|([%d%.%-]+)|([%d%.%-]+)|(.*)$")
        if hex then out[hex] = { mult = parse_invariant_decimal(mult), size = parse_invariant_decimal(size), label = label } end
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

local function ordered_status_keys(content)
    local keys = {}
    for line in content:gmatch("[^\n]+") do
        local k = line:match("^([%w_]+)=")
        if k then keys[#keys + 1] = k end
    end
    return keys
end

local function color_eq(actual, expected)
    if type(actual) ~= "table" then return false end
    return math.abs((actual.R or -1) - expected[1]) < 1e-6
        and math.abs((actual.G or -1) - expected[2]) < 1e-6
        and math.abs((actual.B or -1) - expected[3]) < 1e-6
        and math.abs((actual.A or -1) - expected[4]) < 1e-6
end

local function slot_pos_eq(slot, x, y)
    if type(slot) ~= "table" or type(slot.pos) ~= "table" then return false end
    return slot.pos.X == x and slot.pos.Y == y
end

-- =========================================================================
-- Environment builder. Every environment gets its OWN Mod-tree copy (own
-- Scripts + bin + runtime/) created upfront by run_tests.py, so no state
-- leaks across tests (NIT-9).
-- =========================================================================
local function setup_mock_env(opts)
    opts = opts or {}
    env_cursor = env_cursor + 1
    local this_root = opts.root_override or env_roots[env_cursor] or mod_root
    local this_runtime = this_root .. "\\runtime"
    mod_root = this_root

    -- AUDIT-12 (final contract): the native DLL publishes the per-process token and
    -- instance directory in the process environment block. The harness simulates that
    -- block through an os.getenv override (main.lua reads it after loading the DLL).
    -- Every environment gets a distinct token so instance-directory isolation is real.
    local instance_token = opts.instance_token
        or string.format("%08x", 0x71000000 + env_cursor)
    local instance_dir = this_runtime .. "\\i_" .. instance_token

    local function ensure_dir(path)
        os.execute('if not exist "' .. path:gsub("/", "\\") .. '" mkdir "' .. path:gsub("/", "\\") .. '" >nul 2>nul')
    end
    ensure_dir(this_runtime)

    local logs = {}
    local delayed_cbs = {}
    local registered_hooks = {}
    local registered_keys = {}
    local registered_key_calls = {}
    local console_cmds = {}
    local hook_fail_counts = opts.hook_fail_counts or {}
    local notify_fail_count = opts.notify_fail_count or 0
    local next_hook_id = 10

    -- Diagnostics for MED-19 / HIGH-10 / HIGH-11.
    local session_diag = {
        gi_calls = 0,
        gi_attempts = 0,
        fallback_calls = 0,
        session_calls = 0,
        fname_args = {},
        uobject_result_calls = 0,
        plain_result_calls = 0,
        getvalue_calls = 0,
        getvalue_self_ok = true,
        settings_foreach_calls = 0,
        foreach_value_gets = 0,
        table_value_gets = 0,
        plain_table_branch_runs = 0,
    }
    -- Diagnostics for MED-20.
    local hud_diag = {
        slots = {},
        setposition_calls = 0,
        setcolor_calls = 0,
        settext_calls = 0,
    }

    -- World & UI objects
    local world1 = make_obj(0x10000100, { _name = "World1" })
    local world2 = make_obj(0x10000200, { _name = "World2" })
    local current_world = world1

    local hud_widgets = {}
    local function widget_for_widget_tree(outer)
        if not outer then return nil end
        for _, uw in ipairs(hud_widgets) do
            if uw.WidgetTree and uw.WidgetTree._addr == outer._addr then return uw end
        end
        return nil
    end

    local wbl = make_obj(0x20000100)
    function wbl:Create(w, cls, pc)
        local uw = make_obj(0x20000500 + #hud_widgets, {
            WidgetTree = make_obj(0x20000600 + #hud_widgets),
            visible = 0,
            removed = false,
            text = "",
            text_block = nil,
            world_addr = w and w._addr or nil,
        })
        function uw:AddToViewport() end
        function uw:SetVisibility(v) self.visible = v end
        function uw:RemoveFromParent() self.removed = true end
        table.insert(hud_widgets, uw)
        return uw
    end

    local uw_cls = make_obj(0x20000101)
    local canvas_cls = make_obj(0x20000102)
    local border_cls = make_obj(0x20000103)
    local text_cls = make_obj(0x20000104)

    _G.StaticConstructObject = function(cls, outer)
        if cls == canvas_cls then
            local root = make_obj(0x20000810)
            function root:AddChildToCanvas(child)
                local slot = make_obj(0x20000811 + #hud_diag.slots, {})
                function slot:SetAutoSize() end
                function slot:SetPosition(pos)
                    self.pos = pos
                    hud_diag.setposition_calls = hud_diag.setposition_calls + 1
                end
                self.slot = slot
                table.insert(hud_diag.slots, slot)
                return slot
            end
            return root
        elseif cls == border_cls then
            local b = make_obj(0x20000820)
            function b:SetBrushColor(arg) self.brush_color = arg end
            function b:SetPadding(arg) self.padding = arg end
            function b:SetContent(arg) self.content = arg end
            return b
        elseif cls == text_cls then
            local t = make_obj(0x20000830)
            -- MED-20: bind the TextBlock to the widget that owns this WidgetTree
            -- (NOT to the last widget created globally).
            t._owner = widget_for_widget_tree(outer)
            if t._owner then t._owner.text_block = t end
            function t:SetText(ft)
                local s = tostring(ft)
                self.text = s
                hud_diag.settext_calls = hud_diag.settext_calls + 1
                if self._owner then self._owner.text = s end
            end
            function t:SetColorAndOpacity(arg)
                hud_diag.setcolor_calls = hud_diag.setcolor_calls + 1
                self.color_arg = arg
                self.color = arg and arg.SpecifiedColor or nil
            end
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
        function pawn:GetWorld() return current_world end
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

    -- ---- Session settings mock (HIGH-10/HIGH-11/MED-19) -------------------
    -- Default = REAL UE4SS v4.0.0 shape: GetSessionSettings returns a UObject-like
    -- value (IsValid + GetValue methods) whose GetValue() returns a value object
    -- whose .Settings is a plain Lua table (13 entries, no :ForEach).
    local session_state = {
        active = true,
        is_private = true,
        session_tag = "SearchTag_36",
        shape = "table",
        net_mode = 0,
    }
    -- A DIFFERENT object returned by the FindFirstOf fallback: it is a public
    -- lobby, so using the fallback instead of the live GameInstance subsystem
    -- would show up as public_lobby_blocked (MED-19).
    local fallback_session_state = {
        active = true,
        is_private = false,
        session_tag = "SearchTag_36",
        shape = "table",
        net_mode = 0,
    }
    function gs:GetNetMode() return session_state.net_mode end

    local function make_setting_key(name)
        return { get = function() return { ToString = function() return name end } end }
    end
    local function make_setting_value(str, bool_val, on_get)
        return {
            get = function()
                if on_get then on_get() end
                return { _str = str, Data = { AsBool = bool_val } }
            end,
        }
    end

    local function build_settings_val(state)
        if state.shape == "settings_nil" then return {} end
        if state.shape == "settings_empty" then return { Settings = {} } end
        if state.shape == "settings_iter_failed" then return { Settings = 42 } end
        if state.shape == "foreach" then
            local entries = {
                { k = make_setting_key("SessionTag"), v = make_setting_value(state.session_tag, nil, function()
                    session_diag.foreach_value_gets = session_diag.foreach_value_gets + 1
                end) },
                { k = make_setting_key("IsPrivate"), v = make_setting_value(tostring(state.is_private), state.is_private, function()
                    session_diag.foreach_value_gets = session_diag.foreach_value_gets + 1
                end) },
            }
            -- Extra settings so L26 (convert only SessionTag/IsPrivate) is observable.
            for i = 1, 11 do
                table.insert(entries, { k = make_setting_key("Other" .. i), v = make_setting_value("v" .. i, nil, function()
                    session_diag.foreach_value_gets = session_diag.foreach_value_gets + 1
                end) })
            end
            local settings_tbl = {}
            function settings_tbl:ForEach(cb)
                session_diag.settings_foreach_calls = session_diag.settings_foreach_calls + 1
                for _, e in ipairs(entries) do cb(e.k, e.v) end
            end
            return { Settings = settings_tbl }
        end
        -- Plain Lua table Settings (the REAL UE4SS v4.0.0 shape; no :ForEach).
        -- HIGH-10: plain_table_branch_runs is only set when main.lua actually
        -- iterates this table with pairs() and reads the values.
        local function count_table_get()
            session_diag.table_value_gets = session_diag.table_value_gets + 1
            session_diag.plain_table_branch_runs = session_diag.plain_table_branch_runs + 1
        end
        local settings = {
            [make_setting_key("SessionTag")] = make_setting_value(state.session_tag, nil, count_table_get),
            [make_setting_key("IsPrivate")] = make_setting_value(tostring(state.is_private), state.is_private, count_table_get),
        }
        for i = 1, 11 do
            settings[make_setting_key("Other" .. i)] = make_setting_value("v" .. i, nil, count_table_get)
        end
        return { Settings = settings }
    end

    local function make_session_result(state, use_uobject)
        if not state.active then return make_obj(0, { _valid = false }) end
        if state.shape == "get_value_nil" then
            if use_uobject then
                local res = make_obj(0x90000310)
                function res:GetValue(...)
                    session_diag.getvalue_calls = session_diag.getvalue_calls + 1
                    return nil
                end
                session_diag.uobject_result_calls = session_diag.uobject_result_calls + 1
                return res
            end
            session_diag.plain_result_calls = session_diag.plain_result_calls + 1
            return { GetValue = function() return nil end }
        end
        local val_obj = build_settings_val(state)
        if use_uobject then
            -- HIGH-11: a UObject-like result: IsValid() == true (the REAL branch)
            -- and GetValue is a method receiving self (the UObject) as argument.
            session_diag.uobject_result_calls = session_diag.uobject_result_calls + 1
            local res = make_obj(0x90000300)
            function res:GetValue(...)
                session_diag.getvalue_calls = session_diag.getvalue_calls + 1
                if not rawequal(self, res) then session_diag.getvalue_self_ok = false end
                return val_obj
            end
            return res
        end
        -- HIGH-11 negative/legacy case: a plain Lua table exposing GetValue().
        -- This shape must keep working, but it is NOT the normal one.
        session_diag.plain_result_calls = session_diag.plain_result_calls + 1
        return { GetValue = function(self) session_diag.getvalue_calls = session_diag.getvalue_calls + 1; return val_obj end }
    end

    local function attach_session_api(sub_obj, state, use_uobject_default)
        function sub_obj:GetSessionSettings(fname)
            session_diag.session_calls = session_diag.session_calls + 1
            session_diag.fname_args[#session_diag.fname_args + 1] = fname
            if state.shape == "read_error" then error("GetSessionSettings exploded") end
            -- HIGH-11: the legacy plain-table RESULT shape is a separate negative
            -- case; every other shape returns the real UObject-like result.
            local use_uobject = use_uobject_default and (state.shape ~= "legacy_table")
            return make_session_result(state, use_uobject)
        end
    end

    local sub = make_obj(0x90000100)
    attach_session_api(sub, session_state, true)
    local sub_fallback = make_obj(0x90000110)
    attach_session_api(sub_fallback, fallback_session_state, true)

    local redpoint_lib = make_obj(0x90000200)
    local redpoint_diag = { conversions = 0 }
    function redpoint_lib:Conv_FOnlineSessionSettingBPToString(setting)
        redpoint_diag.conversions = redpoint_diag.conversions + 1
        return { ToString = function() return tostring(setting._str or "") end }
    end

    local subsystem_lib = make_obj(0x90000400)
    local session_subsystem_cls = make_obj(0x90000500)
    function subsystem_lib:GetGameInstanceSubsystem(ctx, cls)
        session_diag.gi_attempts = session_diag.gi_attempts + 1
        if cls == session_subsystem_cls and not opts.gi_invalid then
            session_diag.gi_calls = session_diag.gi_calls + 1
            return sub
        end
        return make_obj(0, { _valid = false })
    end

    -- Mock native DLL state (AUDIT-12 final contract: per-process instance token,
    -- published through SIZESCORE_INSTANCE_TOKEN / SIZESCORE_INSTANCE_DIR).
    local native_mock = {
        registered = 0,
        abi_ok = 0,
        restart_required = 0,
        restart_kind = "none",
        abi_status = "not_initialized",
        last_cmd_status = "not_initialized",
        last_warn_status = "none",
        warn_count = 0,
        stats_seq = 0,
        config_gen = 0,
        mult_gen = 0,
        round_token = 0,
        last_round_token = -1,
        instance_id = instance_token,
        enabled = 0,
        reenable_count = 0,
        match_epoch = 0,
        lease_expired = 0,
        target_matches = 0,
        target_skips = 0,
        entry_misses = 0,
        roster_rows = 0,
        cleared_rounds = 0,
        fail_write_stats = opts.fail_write_stats or false,
        fail_configure = opts.fail_configure or false,
        fail_sync_multipliers = opts.fail_sync_multipliers or false,
        -- AUDIT-01/03/04: how many CmdWriteStats calls accept the command but fail to
        -- produce a readable reply (the DLL applied it, the acknowledgement is lost).
        drop_stats_writes = opts.drop_stats_writes or 0,
        -- Content signature of the last accepted configuration, used to model the real
        -- "equal generation is only re-accepted with compatible content" rule.
        config_content_sig = nil,
        fail_ensure_count = opts.fail_ensure_count or 0,
        fail_commit_status_always = opts.fail_commit_status_always or false,
        fail_commit_status_remaining = opts.fail_commit_status_count or 0,
        mult_unreadable = opts.mult_unreadable or false,
        -- Simulated "native ABI is not currently usable": commands fail closed
        -- without latching, so abi_ok stays 0 until the flag is cleared.
        abi_fault = opts.abi_fault or false,
        -- Simulated "the native side rejects our IPC file as another instance's".
        foreign_status = opts.foreign_status or false,
        last_mult_body = "",
        ensure_calls = 0,
        configure_calls = 0,
        sync_mult_calls = 0,
        write_stats_calls = 0,
        lease_refresh_count = 0,
        disable_calls = 0,
        reenable_calls = 0,
        reset_calls = 0,
        commit_calls = 0,
        commit_failures = 0,
        config_bodies = {},
        last_config_body = "",
    }
    local stats_extra_fields = opts.stats_extra_fields or {}
    local instance_stats_path = instance_dir .. "\\stats.txt"

    local function write_mock_stats()
        if native_mock.fail_write_stats then
            return
        end
        ensure_dir(instance_dir)
        native_mock.stats_seq = native_mock.stats_seq + 1
        local lines = {
            "version=" .. SizeMath.VERSION,
            "instance_id=" .. native_mock.instance_id,
            "stats_seq=" .. tostring(native_mock.stats_seq),
            "config_gen=" .. tostring(native_mock.config_gen),
            "mult_gen=" .. tostring(native_mock.mult_gen),
            "round_token=" .. tostring(native_mock.round_token),
            "last_cmd_status=" .. native_mock.last_cmd_status,
            "hook_registered=" .. tostring(native_mock.registered),
            "abi_ok=" .. tostring(native_mock.abi_ok),
            "abi_errors=0",
            "abi_status=" .. native_mock.abi_status,
            "restart_required=" .. tostring(native_mock.restart_required),
            "restart_kind=" .. native_mock.restart_kind,
            "warn_count=" .. tostring(native_mock.warn_count),
            "last_warn_status=" .. native_mock.last_warn_status,
            "target_matches=" .. tostring(native_mock.target_matches),
            "target_skips=" .. tostring(native_mock.target_skips),
            "entry_misses=" .. tostring(native_mock.entry_misses),
            "last_miss_status=none",
            "roster_rows=" .. tostring(native_mock.roster_rows),
            "param_sizes=128,128",
            "ue4ss_version=4.0.0.0",
            "enabled=" .. tostring(native_mock.enabled),
            "reenable_count=" .. tostring(native_mock.reenable_count),
            "match_epoch=" .. tostring(native_mock.match_epoch),
            "lease_expired=" .. tostring(native_mock.lease_expired),
            "hunter_fn=0",
        }
        for _, extra in ipairs(stats_extra_fields) do
            table.insert(lines, extra)
        end
        table.insert(lines, "checksum=" .. SizeMath.fnv1a_32_lines(lines))
        write_file(instance_stats_path, table.concat(lines, "\n") .. "\n")
        native_mock.last_stats_body = table.concat(lines, "\n") .. "\n"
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
            and (instance_id == instance_token)
    end

    -- AUDIT-12: per-instance IPC paths inside the harness.
    local config_path = instance_dir .. "\\config.cfg"
    local multipliers_path = instance_dir .. "\\multipliers.cfg"
    local status_path = instance_dir .. "\\status.txt"
    local status_stage_path = instance_dir .. "\\status.stage"
    local trail_path = instance_dir .. "\\trail.txt"

    local orig_loadlib = package.loadlib
    local identity_published = false
    if opts.mock_native then
        package.loadlib = function(path, sym)
            if opts.loadlib_fail then
                return nil, "simulated loadlib failure"
            end
            if sym == "CmdCommitStatus" and opts.no_commit_status then
                return nil, "simulated missing export"
            end
            if sym == "CmdGetInstanceId" then
                return function() identity_published = true end
            end
            if sym == "CmdEnsureHook" then
                return function()
                    native_mock.ensure_calls = native_mock.ensure_calls + 1
                    if native_mock.fail_ensure_count > 0 then
                        -- HIGH-4: transient init failure; stay unregistered so the
                        -- native stats report hook_registered=0.
                        native_mock.fail_ensure_count = native_mock.fail_ensure_count - 1
                        native_mock.registered = 0
                        native_mock.abi_ok = 0
                        native_mock.abi_status = "missing_ue4ss_dll"
                        native_mock.last_cmd_status = "missing_ue4ss_dll"
                        return -1
                    end
                    native_mock.registered = 1
                    native_mock.abi_ok = 1
                    native_mock.abi_status = "ok"
                    native_mock.last_cmd_status = "ok"
                    -- The native side creates the per-process instance directory and
                    -- writes the first stats.txt (AUDIT-12 readiness handshake).
                    ensure_dir(instance_dir)
                    write_mock_stats()
                end
            elseif sym == "CmdConfigure" then
                return function()
                    native_mock.configure_calls = native_mock.configure_calls + 1
                    local s = read_file(config_path) or ""
                    native_mock.last_config_body = s
                    table.insert(native_mock.config_bodies, s)
                    if s:find("\ndisarm_epoch=", 1, true) then
                        native_mock.last_cmd_status = "config_unknown_key"
                        return -1
                    end
                    if native_mock.foreign_status then
                        native_mock.enabled = 0
                        native_mock.last_cmd_status = "foreign_config_instance"
                        return -1
                    end
                    if native_mock.abi_fault then
                        native_mock.abi_ok = 0
                        native_mock.abi_status = "fframe_object_mismatch"
                        native_mock.last_cmd_status = "fframe_object_mismatch"
                        return -1
                    end
                    if native_mock.fail_configure then
                        native_mock.last_cmd_status = "config_checksum_mismatch"
                        return -1
                    end
                    local id = s:match("instance_id=(%x+)")
                    if not id or id ~= instance_token then
                        native_mock.enabled = 0
                        native_mock.last_cmd_status = "foreign_config_instance"
                        return -1
                    end
                    if native_mock.restart_required == 1 then
                        -- A terminal CmdDisable latch: CmdConfigure cannot re-enable
                        -- scaling until CmdReenable clears it.
                        native_mock.last_cmd_status = "disabled_by_lua"
                        native_mock.lease_refresh_count = native_mock.lease_refresh_count + 1
                        return -1
                    end
                    local gen = s:match("config_gen=(%d+)")
                    -- AUDIT-04: model the real DLL generation rules: a generation LOWER
                    -- than the accepted one is stale, and an EQUAL generation is only
                    -- re-accepted with compatible content. Without this the harness could
                    -- not tell a correct N+1 recovery from a silently reused N.
                    if gen then
                        local new_gen = tonumber(gen)
                        local sig_lines = {}
                        for line in (s .. "\n"):gmatch("(.-)\n") do
                            if line ~= "" and not line:match("^config_gen=") and not line:match("^checksum=") then
                                sig_lines[#sig_lines + 1] = line
                            end
                        end
                        local body_sig = table.concat(sig_lines, "\n")
                        if new_gen < native_mock.config_gen then
                            native_mock.last_cmd_status = "config_gen_stale"
                            return -1
                        end
                        if new_gen == native_mock.config_gen
                            and native_mock.config_content_sig ~= nil
                            and body_sig ~= native_mock.config_content_sig then
                            native_mock.last_cmd_status = "config_gen_stale"
                            return -1
                        end
                        native_mock.config_content_sig = body_sig
                        native_mock.config_gen = new_gen
                    end
                    local en = s:match("\nenabled=(%d+)") or s:match("^enabled=(%d+)")
                    if en then native_mock.enabled = tonumber(en) end
                    native_mock.abi_ok = 1
                    native_mock.abi_status = "ok"
                    native_mock.last_cmd_status = "ok"
                    native_mock.lease_refresh_count = native_mock.lease_refresh_count + 1
                end
            elseif sym == "CmdSyncMultipliers" then
                return function()
                    native_mock.sync_mult_calls = native_mock.sync_mult_calls + 1
                    if native_mock.foreign_status then
                        native_mock.enabled = 0
                        native_mock.last_cmd_status = "foreign_config_instance"
                        return -1
                    end
                    if native_mock.abi_fault then
                        native_mock.abi_ok = 0
                        native_mock.abi_status = "fframe_object_mismatch"
                        native_mock.last_cmd_status = "fframe_object_mismatch"
                        return -1
                    end
                    if native_mock.fail_sync_multipliers then
                        native_mock.last_cmd_status = "mult_checksum_mismatch"
                        return -1
                    end
                    if native_mock.mult_unreadable then
                        native_mock.last_cmd_status = "mult_unreadable"
                        return -1
                    end
                    local s = read_file(multipliers_path) or ""
                    local id = s:match("instance_id=(%x+)")
                    if not id or id ~= instance_token then
                        native_mock.enabled = 0
                        native_mock.last_cmd_status = "foreign_config_instance"
                        return -1
                    end
                    native_mock.last_mult_body = s
                    local gen = s:match("mult_gen=(%d+)")
                    -- AUDIT-01/04: a generation lower than the accepted one is stale
                    -- (equal or higher is accepted, like the real DLL).
                    if gen and tonumber(gen) < native_mock.mult_gen then
                        native_mock.last_cmd_status = "mult_gen_stale"
                        return -1
                    end
                    if gen then native_mock.mult_gen = tonumber(gen) end
                    local rt = s:match("\nround_token=(%d+)") or s:match("^round_token=(%d+)")
                    if rt then
                        local new_rt = tonumber(rt)
                        native_mock.round_token = new_rt
                        if new_rt ~= native_mock.last_round_token then
                            -- Round-token change: old entries AND carry are cleared
                            -- before the new roster is applied, even with zero rows.
                            native_mock.last_round_token = new_rt
                            native_mock.cleared_rounds = native_mock.cleared_rounds + 1
                        end
                    end
                    local rows = 0
                    for _ in s:gmatch("\nps=") do rows = rows + 1 end
                    if s:match("^ps=") then rows = rows + 1 end
                    native_mock.roster_rows = rows
                    native_mock.last_cmd_status = "ok"
                    native_mock.lease_refresh_count = native_mock.lease_refresh_count + 1
                end
            elseif sym == "CmdWriteStats" then
                return function()
                    native_mock.write_stats_calls = native_mock.write_stats_calls + 1
                    if native_mock.registered ~= 1 then
                        native_mock.last_cmd_status = "no_instance"
                        return -1
                    end
                    -- AUDIT-01/03/07: the command IS applied (the lease is refreshed
                    -- natively) but no readable reply is produced. Simulates a lost
                    -- acknowledgement / unwritable stats.txt.
                    if native_mock.drop_stats_writes and native_mock.drop_stats_writes > 0 then
                        native_mock.drop_stats_writes = native_mock.drop_stats_writes - 1
                        return -1
                    end
                    write_mock_stats()
                end
            elseif sym == "CmdResetStats" then
                return function()
                    native_mock.reset_calls = native_mock.reset_calls + 1
                end
            elseif sym == "CmdReenable" then
                return function()
                    native_mock.reenable_calls = native_mock.reenable_calls + 1
                    native_mock.reenable_count = native_mock.reenable_count + 1
                    native_mock.enabled = 0
                    native_mock.abi_ok = 1
                    native_mock.restart_required = 0
                    native_mock.restart_kind = "none"
                    native_mock.abi_status = "ok"
                    native_mock.last_cmd_status = "reenabled"
                    native_mock.warn_count = 0
                    native_mock.last_warn_status = "none"
                    write_mock_stats()
                end
            elseif sym == "CmdDisable" then
                return function()
                    native_mock.disable_calls = native_mock.disable_calls + 1
                    -- CROSS-FILE CONTRACT v1.1.3: CmdDisable is a NON-LATCHING
                    -- terminal revoke. It clears enabled/lease/verified state and
                    -- leaves restart_required=0; recovery is CmdReenable + a fresh
                    -- CmdConfigure + roster commit (no game restart needed).
                    native_mock.enabled = 0
                    native_mock.abi_ok = 1
                    native_mock.restart_required = 0
                    native_mock.restart_kind = "none"
                    native_mock.abi_status = "disabled_by_lua"
                    native_mock.last_cmd_status = "disabled_by_lua"
                    write_mock_stats()
                end
            elseif sym == "CmdCommitStatus" then
                return function()
                    native_mock.commit_calls = native_mock.commit_calls + 1
                    if native_mock.fail_commit_status_always
                        or native_mock.fail_commit_status_remaining > 0 then
                        if native_mock.fail_commit_status_remaining > 0 then
                            native_mock.fail_commit_status_remaining = native_mock.fail_commit_status_remaining - 1
                        end
                        native_mock.commit_failures = native_mock.commit_failures + 1
                        return -1
                    end
                    local staged = read_file(status_stage_path)
                    if staged == nil then
                        return -1
                    end
                    -- Preserve the staged bytes as the native rename does. Using
                    -- a Lua text write here would hide newline conversion bugs.
                    os.remove(status_path)
                    assert(os.rename(status_stage_path, status_path))
                    return 0
                end
            end
            return nil, "missing"
        end
    end

    _G.print = function(s) table.insert(logs, tostring(s)) end
    _G.FName = function(n) return n end
    _G.FText = function(s) return tostring(s) end
    if not opts.no_key_table then
        _G.Key = { F7 = 118, F8 = 119 }
    end
    _G.IsKeyBindRegistered = function(k) return opts.key_externally_bound == true end
    local key_bind_fail_remaining = opts.key_bind_fail_count or 0
    _G.RegisterKeyBind = function(k, cb)
        table.insert(registered_key_calls, k)
        if key_bind_fail_remaining > 0 then
            key_bind_fail_remaining = key_bind_fail_remaining - 1
            error("simulated RegisterKeyBind failure")
        end
        registered_keys[k] = cb
    end
    _G.RegisterConsoleCommandHandler = function(name, cb) console_cmds[name] = cb; return true end
    local deferred = {}
    _G.ExecuteInGameThread = function(fn)
        if opts.enqueue_throw_remaining and opts.enqueue_throw_remaining > 0 then
            opts.enqueue_throw_remaining = opts.enqueue_throw_remaining - 1
            error("simulated enqueue failure")
        end
        if opts.defer_game_thread then
            table.insert(deferred, fn)
        else
            fn()
        end
    end
    _G.ExecuteWithDelay = function(ms, fn)
        if opts.game_thread_timer then error("async delay must not run with the game-thread timer") end
        if opts.delay_throw_remaining and opts.delay_throw_remaining > 0 then
            opts.delay_throw_remaining = opts.delay_throw_remaining - 1
            error("simulated reschedule failure")
        end
        table.insert(delayed_cbs, { ms = ms, fn = fn })
    end
    _G.ExecuteInGameThreadWithDelay = opts.game_thread_timer and function(ms, fn)
        table.insert(delayed_cbs, { ms = ms, fn = fn })
        return #delayed_cbs
    end or nil

    local active_survivor_pawns = { pawn1, pawn2 }
    _G.FindFirstOf = function(name)
        if opts.throw_findfirstof then
            error("simulated FindFirstOf failure")
        end
        if name == "BP_GameState_cLeon_C" then return gs end
        if name == "World" then return current_world end
        if name == "OnlineSessionSubsystem" then
            session_diag.fallback_calls = session_diag.fallback_calls + 1
            if opts.no_subsystem then return nil end
            return sub_fallback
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
            -- AUDIT-27: the UFunction can be missing for a while and appear later
            -- (bounded attempts, no permanent exhaustion).
            if opts.ufn_missing_until and opts.ufn_missing_until > 0 then
                opts.ufn_missing_until = opts.ufn_missing_until - 1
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

    -- AUDIT-12: simulate the native DLL's process environment block. main.lua reads
    -- these variables after loading the DLL and before any IPC write. With
    -- opts.real_env the REAL environment is left intact (real-DLL smoke test).
    ensure_dir(instance_dir)
    local real_getenv = os.getenv
    if not opts.real_env then
        os.getenv = function(name)
            if name == "SIZESCORE_INSTANCE_TOKEN" then
                if not identity_published then return nil end
                return instance_token
            elseif name == "SIZESCORE_INSTANCE_DIR" then
                if not identity_published then return nil end
                return instance_dir
            end
            if type(real_getenv) == "function" then return real_getenv(name) end
            return nil
        end
    end

    -- Seed the per-environment runtime directory BEFORE main.lua boots.
    if opts.seed_trail then
        write_file(trail_path, opts.seed_trail)
    end
    if opts.seed_legacy_trail then
        write_file(this_runtime .. "\\trail.txt", opts.seed_legacy_trail)
    end
    if opts.seed_stats then
        write_file(instance_stats_path, opts.seed_stats)
    end
    if opts.seed_legacy_stats then
        write_file(this_runtime .. "\\stats.txt", opts.seed_legacy_stats)
    end
    -- AUDIT-02: a CONFIRMED absence must be exercised too (no config.lua at all).
    if opts.skip_config_write then
        os.remove(this_root .. "\\Scripts\\config.lua")
    else
        write_file(this_root .. "\\Scripts\\config.lua", opts.config_lua or "return {}\n")
    end

    local mod_root_for_boot = this_root
    -- AUDIT-02: inject the read failure BEFORE main.lua boots, so the first-load
    -- (fail-closed) path is covered, not only the reload path.
    local boot_config_path = (this_root .. "\\Scripts\\config.lua"):gsub("/", "\\"):lower()
    if opts.io_fail_config then
        IO_FAIL_MAP[boot_config_path] = { nil, opts.io_fail_config[1], opts.io_fail_config[2] }
    end
    dofile(mod_root_for_boot .. "\\Scripts\\main.lua")
    if opts.io_fail_config then
        IO_FAIL_MAP[boot_config_path] = nil
    end

    local function restore_loadlib()
        package.loadlib = orig_loadlib
        _G.print = orig_print
        os.getenv = real_getenv
    end

    local function step_loop(n)
        n = n or 1
        for _ = 1, n do
            local cb = table.remove(delayed_cbs)
            if cb then cb.fn() end
        end
    end

    -- Step until pred() is true (bounded); returns true when it became true.
    local function step_until(pred, max_steps)
        max_steps = max_steps or 120
        if pred() then return true end
        for _ = 1, max_steps do
            step_loop(1)
            if pred() then return true end
        end
        return false
    end

    local function write_config(text)
        write_file(this_root .. "\\Scripts\\config.lua", text)
    end

    local function reload_config(text)
        write_config(text)
        if console_cmds["sizescore"] then
            console_cmds["sizescore"]("sizescore reload", { "reload" }, nil)
        end
    end

    local function read_runtime(name)
        return read_file(this_runtime .. "\\" .. name)
    end

    local env = {
        mod_root = this_root,
        runtime = this_runtime,
        instance_token = instance_token,
        instance_dir = instance_dir,
        instance_stats_path = instance_stats_path,
        config_path = config_path,
        multipliers_path = multipliers_path,
        status_path = status_path,
        status_stage_path = status_stage_path,
        trail_path = trail_path,
        ensure_dir = ensure_dir,
        logs = logs,
        delayed_cbs = delayed_cbs,
        registered_hooks = registered_hooks,
        registered_keys = registered_keys,
        registered_key_calls = registered_key_calls,
        console_cmds = console_cmds,
        hud_widgets = hud_widgets,
        hud_diag = hud_diag,
        native_mock = native_mock,
        session_state = session_state,
        fallback_session_state = fallback_session_state,
        session_diag = session_diag,
        redpoint_diag = redpoint_diag,
        deferred = deferred,
        flush_deferred = function()
            -- NIT-9: never swallow callback errors: run every queued callback,
            -- then re-raise the first failure so the test harness sees it.
            local errors = {}
            local i = 1
            while i <= #deferred do
                local fn = deferred[i]
                i = i + 1
                local ok, err = pcall(fn)
                if not ok then errors[#errors + 1] = tostring(err) end
            end
            for j = #deferred, 1, -1 do deferred[j] = nil end
            if #errors > 0 then
                error("deferred GameThread callback(s) failed: " .. table.concat(errors, " | "), 0)
            end
        end,
        gs = gs,
        pc = pc,
        look_map = look_map,
        look_state = look_state,
        ps1 = ps1,
        ps2 = ps2,
        pawn1 = pawn1,
        pawn2 = pawn2,
        active_survivor_pawns = active_survivor_pawns,
        make_survivor_pair = make_survivor_pair,
        check_payload_identity = check_payload_identity,
        set_world = function(w) current_world = w end,
        -- AUDIT-02: inject/clear a controlled io.open read failure for one path.
        config_lua_path = this_root .. "\\Scripts\\config.lua",
        set_io_fail = function(path, err, errno)
            IO_FAIL_MAP[tostring(path):gsub("/", "\\"):lower()] =
                { nil, err or "Permission denied", errno or 13 }
        end,
        clear_io_fail = function(path)
            IO_FAIL_MAP[tostring(path):gsub("/", "\\"):lower()] = nil
        end,
        world1 = world1,
        world2 = world2,
        step_loop = step_loop,
        step_until = step_until,
        restore_loadlib = restore_loadlib,
        write_config = write_config,
        reload_config = reload_config,
        read_runtime = read_runtime,
        opts = opts,
    }
    return env
end

-- =========================================================================
-- Test 1: Happy path with the REAL session-settings shape (C1), UObject result
--         (HIGH-11), MED-19, M9, L30 lobby badge, M16 status.txt (version
--         first), M15 soft disarm, HUD exact text/colour, HIGH-10 proof.
-- =========================================================================
local env = setup_mock_env({ mock_native = true, game_thread_timer = true })

env.step_loop(1) -- UE4SS v4 game-thread timer -> refresh_loop tick 1
assert_eq(env.native_mock.registered, 1, "native hook registered")
assert_eq(env.native_mock.abi_ok, 1, "native abi_ok=1")
assert_true(env.native_mock.config_gen >= 1, "config_gen acked")
assert_true(env.native_mock.mult_gen >= 1, "mult_gen acked")
assert_true(env.native_mock.last_mult_body:find("Alice", 1, true) ~= nil, "multipliers synced for Alice")
assert_eq(#env.hud_widgets, 1, "HUD widget created on tick 1")
assert_eq(env.hud_widgets[1].visible, 3, "HUD HitTestInvisible when active")

-- MED-21: exact active-badge format (two spaces around '|', TWO decimals).
assert_eq(env.hud_widgets[1].text, "Size x0.50  |  Score x0.50", "MED-21: HUD active badge exact format")
-- MED-20: colour + position are now observable.
assert_true(color_eq(env.hud_widgets[1].text_block.color, { 0.35, 0.95, 0.45, 1.0 }),
    "MED-20: active 0.5x badge is green {0.35,0.95,0.45,1.0}")
assert_true(env.hud_diag.setposition_calls >= 1, "MED-20: SetPosition was recorded")
assert_true(slot_pos_eq(env.hud_diag.slots[#env.hud_diag.slots], 24, 22),
    "MED-20: default HUD offset is {X=24,Y=22}")
assert_true(env.hud_widgets[1].text_block ~= nil, "MED-20: TextBlock bound to the created widget")
assert_true(env.hud_widgets[1].text_block._owner == env.hud_widgets[1],
    "MED-20: TextBlock owner is the widget (not a global last-widget)")
assert_true(env.hud_diag.setcolor_calls >= 1, "MED-20: SetColorAndOpacity was recorded")

-- C1: the REAL UE4SS v4.0.0 shape (Settings = plain Lua table, NO :ForEach)
-- must produce private_lobby_allowed on the host.
assert_eq(last_policy_reason(env), "private_lobby_allowed", "C1: real Settings table (no ForEach) reads private lobby")
-- HIGH-10: executable proof that the plain-table (pairs) branch ran, and that
-- :ForEach was NOT called on that path. No source-text scanning involved.
assert_true(env.session_diag.plain_table_branch_runs >= 1,
    "HIGH-10: plain-table Settings branch executed (pairs iteration reached the values)")
assert_true(env.session_diag.table_value_gets >= 1, "HIGH-10: plain-table settings values were read")
assert_eq(env.session_diag.settings_foreach_calls, 0, "HIGH-10: ForEach was NOT called for the plain-table shape")
assert_eq(env.session_diag.foreach_value_gets, 0, "HIGH-10: ForEach-only values were NOT touched")
-- HIGH-11: the default fixture uses the REAL UObject-like result path (IsValid +
-- GetValue method), and the FName session key is the documented "Default".
assert_true(env.session_diag.uobject_result_calls >= 1, "HIGH-11: UObject-shaped GetSessionSettings result used")
assert_eq(env.session_diag.plain_result_calls, 0, "HIGH-11: plain-table result is only the legacy fallback case")
assert_eq(env.session_diag.fname_args[1], "Default", "HIGH-11: GetSessionSettings received FName('Default')")
assert_true(env.session_diag.getvalue_calls >= 1, "HIGH-11: UObject result GetValue() was called")
assert_true(env.session_diag.getvalue_self_ok, "HIGH-11: GetValue received the UObject as method self")
-- MED-19: resolved from the live GameInstance exactly once; the (public) fallback
-- object was never used. A regression to FindFirstOf-first yields public_lobby_blocked.
assert_eq(env.session_diag.gi_calls, 1, "MED-19: exactly one GameInstance subsystem resolution")
assert_eq(env.session_diag.fallback_calls, 0, "MED-19: FindFirstOf fallback not used when the GI path works")

-- M9/AUDIT-12: instance_id is part of both IPC payloads and included in the
-- checksum; the payloads live in the per-process instance directory only.
local ok_cfg_sum = file_checksum_valid(env.config_path)
assert_true(ok_cfg_sum, "M9: config.cfg checksum valid")
assert_true(read_file(env.config_path):find("instance_id=" .. env.instance_token, 1, true) ~= nil,
    "AUDIT-12: config.cfg carries the per-process instance token")
local ok_mult_sum = file_checksum_valid(env.multipliers_path)
assert_true(ok_mult_sum, "M9: multipliers.cfg checksum valid")
assert_true(read_file(env.multipliers_path):find("instance_id=" .. env.instance_token, 1, true) ~= nil,
    "AUDIT-12: multipliers.cfg carries the per-process instance token")
assert_true(env.check_payload_identity(env.config_path), "M9: config.cfg instance_id matches stats.txt")
assert_true(env.check_payload_identity(env.multipliers_path), "M9: multipliers.cfg instance_id matches stats.txt")
-- AUDIT-12: no IPC file is written to the shared runtime root.
assert_eq(read_file(env.runtime .. "\\config.cfg"), nil, "AUDIT-12: no shared runtime/config.cfg written")
assert_eq(read_file(env.runtime .. "\\multipliers.cfg"), nil, "AUDIT-12: no shared runtime/multipliers.cfg written")
assert_eq(read_file(env.runtime .. "\\stats.txt"), nil, "AUDIT-12: no shared runtime/stats.txt written")
local inst_stats = read_file(env.instance_stats_path) or ""
assert_true(inst_stats:find("instance_id=" .. env.instance_token, 1, true) ~= nil,
    "AUDIT-12: instance stats.txt carries the token (readiness identity ack)")

-- M16 + CONTRACT #1: status.txt contract (version is the FIRST key).
local status = read_file(env.status_path) or ""
assert_true(status ~= "", "M16: status.txt written")
local status_key_order = ordered_status_keys(status)
assert_eq(status_key_order[1], "version", "CONTRACT #1: status.txt first key is version")
assert_true(status:match("^version=" .. SizeMath.VERSION:gsub("%.", "%%.") .. "\n") ~= nil,
    "CONTRACT #1: status.txt starts with version=" .. SizeMath.VERSION)
do
    local keys = status_keys(status)
    for _, k in ipairs({ "version", "seq", "mode", "allowed", "reason", "phase", "game_mode", "players", "active",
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
    assert_true(status:find("variables_indexed=", 1, true) ~= nil, "LOW-5: status exposes variables_indexed")
end

-- L30: lobby badge is visible and says READY (lobby) while policy allows.
env.gs.MainGamePhase = 0
env.step_loop(3)
assert_eq(latest_widget(env).visible, 3, "L30: HUD badge visible in lobby (phase 0)")
assert_eq(latest_widget(env).text, "SizeScore: READY (lobby)", "MED-21: exact READY (lobby) string")
assert_true(color_eq(latest_widget(env).text_block.color, { 0.55, 0.82, 1.0, 1.0 }),
    "MED-20: READY (lobby) colour {0.55,0.82,1.0,1.0}")

-- Session policy transition: lobby switches to public -> detected, HUD shows reason.
env.session_state.is_private = false
env.step_loop(3)
assert_eq(latest_widget(env).text, "SizeScore: OFF (public_lobby_blocked)",
    "MED-21: exact OFF (<reason>) string on public lobby")
assert_true(color_eq(latest_widget(env).text_block.color, { 0.88, 0.42, 0.42, 1.0 }),
    "MED-20: OFF colour {0.88,0.42,0.42,1.0}")
env.gs.MainGamePhase = 2 -- phase transition triggers immediate session cache refresh
env.step_loop(1)
assert_eq(latest_widget(env).text, "SizeScore: OFF (public_lobby_blocked)", "public lobby blocks scaling immediately on phase change")

-- Restore private lobby (with phase still 2, PolicyAllowed=false uses 2-tick TTL)
env.session_state.is_private = true
env.step_loop(2)
assert_eq(latest_widget(env).text, "Size x0.50  |  Score x0.50", "scaling resumes on private lobby within 2-tick TTL")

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
local old_widget = latest_widget(env)
env.set_world(env.world2)
env.step_loop(1)
assert_eq(env.hud_widgets[1].removed, true, "old HUD widget removed on world change")
assert_eq(#env.hud_widgets, 2, "new HUD widget created for new world")
assert_true(latest_widget(env).text_block ~= nil and latest_widget(env).text_block ~= old_widget.text_block,
    "MED-20: new widget owns its own TextBlock after a world change")
assert_true(latest_widget(env).text_block._owner == latest_widget(env),
    "MED-20: SetText cannot be attributed to the previous world's widget")

-- Hotkey F7 toggle works, then reload to F8 makes F7 inert and binds F8
assert_true(env.registered_keys[118] ~= nil, "F7 hotkey registered")
env.registered_keys[118]() -- toggle off
assert_eq(latest_widget(env).text, "SizeScore: OFF (disabled_by_config)", "F7 toggled scaling off")
env.registered_keys[118]() -- toggle back on
assert_eq(latest_widget(env).text, "Size x0.50  |  Score x0.50", "F7 toggled scaling back on")

env.write_config('return { hotkey_toggle = "F8", size_overrides = { ["1.50"] = 2.0 }, hud_offset_x = 100 }\n')
local widgets_before_reload = #env.hud_widgets
env.console_cmds["sizescore"]("sizescore reload", { "reload" }, nil)
assert_true(env.registered_keys[119] ~= nil, "F8 hotkey bound on reload")
-- L11: reload recreates the HUD widget (so hud_offset_x/y changes apply immediately).
assert_eq(#env.hud_widgets, widgets_before_reload + 1, "L11: HUD widget recreated on reload")
-- MED-20: MED-20 asserts the configured 100/22 offset is actually applied.
assert_true(slot_pos_eq(env.hud_diag.slots[#env.hud_diag.slots], 100, 22),
    "MED-20: configured hud_offset_x=100 / default y=22 applied to the new slot")
assert_true(logs_contain(env, "normalized to '1.5'"), "L12: numeric-looking override key normalized on reload")
-- Pressing old F7 must now be inert!
env.registered_keys[118]()
assert_eq(latest_widget(env).text, "Size x0.50  |  Score x0.50", "old F7 became inert after reload to F8")
-- Pressing F8 toggles!
env.registered_keys[119]()
assert_eq(latest_widget(env).text, "SizeScore: OFF (disabled_by_config)", "new F8 toggles after reload")
env.registered_keys[119]() -- restore enabled

-- L28/AUDIT-12: a stats ack from a foreign game process is ignored (no latch).
env.native_mock.instance_id = "deadbeef"
env.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
local disable_calls_before = env.native_mock.disable_calls
env.step_loop(1)
assert_true(logs_contain(env, "instance_id does not match"), "L28: foreign stats instance rejected")
assert_eq(env.native_mock.disable_calls, disable_calls_before, "L28: foreign stats does not latch CmdDisable")
assert_eq(env.native_mock.restart_required, 0, "L28: foreign stats does not set restart_required")
env.native_mock.instance_id = env.instance_token
local identity_recovered = env.step_until(function()
    local text = latest_widget(env).text
    return text:find("Score x", 1, true) ~= nil or text:find("ACTIVE", 1, true) ~= nil
end, 40)
assert_true(identity_recovered, "AUDIT-12: scaling resumes once our own instance stats are readable again")

-- Test 16-player refresh benchmark (deterministic checks, NIT-9: no flaky
-- real-time assertion - a very generous wall-clock bound plus a deterministic
-- completion check).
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
assert_true(dt < 30.0, string.format("NIT-9: 16-player 40-tick benchmark completed (generous bound, %.3fs)", dt))
assert_eq(#env.delayed_cbs, 1, "NIT-9: deterministic tick pipeline (exactly the next tick remains queued)")
assert_eq(latest_widget(env).text, "SizeScore: ACTIVE (16 hiders)",
    "MED-21: exact ACTIVE (<n> hiders) string with 16 hiders")

-- M15/HIGH-2: abi_ok=0 alone is a SOFT disarm (not a latch): HUD says
-- OFF (native_disarmed), but no CmdDisable and no restart_required.
env.native_mock.abi_fault = true
env.native_mock.abi_ok = 0
env.native_mock.restart_required = 0
env.native_mock.restart_kind = "none"
env.native_mock.abi_status = "fframe_object_mismatch"
env.step_loop(8)
assert_eq(latest_widget(env).text, "SizeScore: OFF (native_disarmed)",
    "MED-21: exact OFF (native_disarmed) string (soft disarm)")
assert_true(color_eq(latest_widget(env).text_block.color, { 0.88, 0.42, 0.42, 1.0 }),
    "MED-20: OFF (native_disarmed) colour")
assert_eq(env.native_mock.disable_calls, disable_calls_before, "HIGH-2: soft abi_ok=0 does NOT call CmdDisable")
assert_eq(env.native_mock.restart_required, 0, "HIGH-2: soft abi_ok=0 does NOT latch restart_required")
-- HIGH-2: the soft disarm auto-recovers once the native side re-verifies its ABI.
env.native_mock.abi_fault = false
env.native_mock.abi_ok = 1
env.native_mock.abi_status = "ok"
local recovered = env.step_until(function()
    local text = latest_widget(env).text
    return text ~= "SizeScore: OFF (native_disarmed)"
        and (text:find("Score x", 1, true) ~= nil or text:find("ACTIVE", 1, true) ~= nil)
end, 80)
assert_true(recovered, "HIGH-2: scaling auto-recovers after the native ABI re-verifies")
assert_true(logs_contain(env, "re-verified"), "HIGH-2: recovery is logged ('re-verified')")

-- Genuine ABI latch (restart_required=1) still CmdDisable + restart wording.
local disable_calls_before_latch = env.native_mock.disable_calls
env.native_mock.abi_ok = 0
env.native_mock.restart_required = 1
env.native_mock.restart_kind = "abi"
env.native_mock.abi_status = "fframe_object_mismatch"
env.step_loop(10)
assert_true(env.native_mock.disable_calls > disable_calls_before_latch,
    "genuine ABI latch calls CmdDisable")
assert_eq(latest_widget(env).text, "SizeScore: OFF (native_disarmed)",
    "genuine latch keeps the OFF (native_disarmed) HUD string")
local reload_replies = {}
env.console_cmds["sizescore"]("sizescore reload", { "reload" }, { Log = function(_, m) table.insert(reload_replies, m) end })
local joined_reply = table.concat(reload_replies, "\n")
assert_true(joined_reply:find("restart", 1, true) ~= nil, "sizescore reload warns restart required after a genuine latch")
env.restore_loadlib()

-- =========================================================================
-- Test 1b: HUD string/colour matrix (MED-20/MED-21) - every branch.
-- =========================================================================
local env_hud = setup_mock_env({ mock_native = true })
mod_root = env_hud.mod_root
env_hud.step_loop(1)

-- phase 1 + local survivor -> ready badge with %.2f and two-space separator.
env_hud.gs.MainGamePhase = 1
env_hud.step_loop(1)
assert_eq(latest_widget(env_hud).text, "Size x0.50  |  Ready (x0.50)", "MED-21: exact ready badge format")
assert_true(color_eq(latest_widget(env_hud).text_block.color, { 0.55, 0.82, 1.0, 1.0 }),
    "MED-20: ready badge colour")

-- phase 1 + local pawn NOT a survivor -> READY (<n> hiders).
local hunter_cls = make_obj(0x50009900)
function hunter_cls:GetFullName() return "BlueprintGeneratedClass /Game/BP_FirstPersonCharacter_cLeon_Character_Hunter.BP_FirstPersonCharacter_cLeon_Character_Hunter_C" end
local hunter_pawn = make_obj(0x50009901, {})
function hunter_pawn:GetClass() return hunter_cls end
function hunter_pawn:GetActorScale3D() return { X = 1, Y = 1, Z = 1 } end
local real_pawn = env_hud.pc.Pawn
env_hud.pc.Pawn = hunter_pawn
env_hud.step_loop(2)
assert_eq(latest_widget(env_hud).text, "SizeScore: READY (2 hiders)", "MED-21: exact READY (<n> hiders) string")
assert_true(color_eq(latest_widget(env_hud).text_block.color, { 0.55, 0.82, 1.0, 1.0 }),
    "MED-20: READY (<n> hiders) colour")

-- phase 3 -> ROUND END.
env_hud.gs.MainGamePhase = 3
env_hud.step_loop(1)
assert_eq(latest_widget(env_hud).text, "SizeScore: ROUND END", "MED-21: exact ROUND END string")
assert_true(color_eq(latest_widget(env_hud).text_block.color, { 0.76, 0.80, 0.86, 1.0 }),
    "MED-20: ROUND END colour")

-- phase 2 + non-survivor local pawn -> ACTIVE (<n> hiders).
env_hud.gs.MainGamePhase = 2
env_hud.step_loop(1)
assert_eq(latest_widget(env_hud).text, "SizeScore: ACTIVE (2 hiders)", "MED-21: exact ACTIVE (<n> hiders) string")
assert_true(color_eq(latest_widget(env_hud).text_block.color, { 0.45, 0.85, 1.0, 1.0 }),
    "MED-20: ACTIVE hue colour")

-- phase 2 + survivor local pawn -> neutral 1.0x badge colour.
env_hud.pc.Pawn = real_pawn
env_hud.reload_config('return { size_overrides = { ["0.5"] = 1.0 } }\n')
env_hud.step_loop(2)
assert_eq(latest_widget(env_hud).text, "Size x0.50  |  Score x1.00", "MED-21: neutral active badge text")
assert_true(color_eq(latest_widget(env_hud).text_block.color, { 0.92, 0.96, 1.0, 1.0 }),
    "MED-20: neutral (1.0x) badge colour")

-- phase 2 + survivor local pawn, mult > 1.01 -> orange badge colour.
env_hud.reload_config('return { size_overrides = { ["0.5"] = 2.0 } }\n')
env_hud.step_loop(2)
assert_eq(latest_widget(env_hud).text, "Size x0.50  |  Score x2.00", "MED-21: orange active badge text")
assert_true(color_eq(latest_widget(env_hud).text_block.color, { 1.0, 0.72, 0.22, 1.0 }),
    "MED-20: orange (>1.01x) badge colour")

-- phase 2 + Chain Tag (GameMode=2) -> IDLE (Mode N/A).
env_hud.reload_config("return {}\n")
env_hud.gs.GameMode = 2
env_hud.step_loop(2)
assert_eq(latest_widget(env_hud).text, "SizeScore: IDLE (Mode N/A)", "MED-21: exact IDLE (Mode N/A) string")
assert_true(color_eq(latest_widget(env_hud).text_block.color, { 0.70, 0.74, 0.80, 1.0 }),
    "MED-20: IDLE Mode N/A colour")

-- Unknown phase (>=4) with scaling allowed -> IDLE (<reason>).
env_hud.gs.GameMode = 0
env_hud.gs.MainGamePhase = 4
env_hud.step_loop(2)
assert_eq(latest_widget(env_hud).text, "SizeScore: IDLE (private_lobby_allowed)",
    "MED-21: exact IDLE (<reason>) string")
assert_true(color_eq(latest_widget(env_hud).text_block.color, { 0.70, 0.74, 0.80, 1.0 }),
    "MED-20: IDLE reason colour")

-- Back to an active round.
env_hud.gs.MainGamePhase = 2
env_hud.step_loop(2)

-- =========================================================================
-- AUDIT-05: authority loss / GameState loss / world teardown explicitly revoke
-- the confirmed native state; a new authoritative session restores scaling after
-- an authority re-check + CmdReenable + fresh config/roster sync.
-- =========================================================================
local a05_disable_before = env_hud.native_mock.disable_calls
env_hud.gs._authority = false
env_hud.step_loop(2)
assert_true(env_hud.native_mock.disable_calls > a05_disable_before,
    "AUDIT-05: host -> client transition calls CmdDisable on the previous native state")
assert_eq(env_hud.native_mock.enabled, 0,
    "AUDIT-05: previous native frame gets original points after authority loss")
assert_eq(latest_widget(env_hud).visible, 2,
    "AUDIT-05: HUD is hidden on a non-authority client")
local a05_reenable_before = env_hud.native_mock.reenable_calls
env_hud.gs._authority = true
env_hud.step_loop(3)
assert_true(env_hud.native_mock.reenable_calls > a05_reenable_before,
    "AUDIT-05: new authoritative session recovers the revoked state via CmdReenable")
assert_true(latest_widget(env_hud).text:find("Score x", 1, true) ~= nil,
    "AUDIT-05: scaling restored after authority re-check + fresh sync")

local a05_world_disable_before = env_hud.native_mock.disable_calls
local a05_world_reenable_before = env_hud.native_mock.reenable_calls
env_hud.set_world(env_hud.world2)
env_hud.step_loop(3)
assert_true(env_hud.native_mock.disable_calls > a05_world_disable_before,
    "AUDIT-05: world teardown revokes the previous world's native state")
assert_true(env_hud.native_mock.reenable_calls > a05_world_reenable_before,
    "AUDIT-05: the new world's authoritative session re-arms after a fresh sync")
assert_true(latest_widget(env_hud).text:find("Score x", 1, true) ~= nil,
    "AUDIT-05: scaling restored in the new world")

local a05_gs_orig_find = _G.FindFirstOf
_G.FindFirstOf = function(n)
    if n == "BP_GameState_cLeon_C" then return nil end
    return a05_gs_orig_find(n)
end
local a05_gs_disable_before = env_hud.native_mock.disable_calls
env_hud.step_loop(2)
assert_eq(env_hud.native_mock.disable_calls, a05_gs_disable_before + 1,
    "AUDIT-05: GameState loss explicitly revokes once while the GameState stays absent")
assert_true(logs_contain(env_hud, "no_game_state"), "AUDIT-05: GameState loss is reported")
_G.FindFirstOf = a05_gs_orig_find
local a05_gs_reenable_before = env_hud.native_mock.reenable_calls
env_hud.step_loop(3)
assert_true(env_hud.native_mock.reenable_calls > a05_gs_reenable_before,
    "AUDIT-05: recovery after the GameState returns goes through CmdReenable")
assert_true(latest_widget(env_hud).text:find("Score x", 1, true) ~= nil,
    "AUDIT-05: scaling restored after the GameState comes back")

-- AUDIT-25: an explicit small multiplier change (0.50 -> 0.52) is applied and
-- synced immediately on reload (multiplier memory reset; class-derived values are
-- not subject to geometry hysteresis).
env_hud.reload_config('return { size_overrides = { ["0.5"] = 0.52 } }\n')
env_hud.step_loop(2)
local a25_entries = payload_entries(env_hud)
assert_true(a25_entries["40000100"] ~= nil
    and math.abs(a25_entries["40000100"].mult - 0.52) < 1e-6,
    "AUDIT-25: 0.50 -> 0.52 is applied and synced immediately")
assert_true(latest_widget(env_hud).text:find("Score x0.52", 1, true) ~= nil,
    "AUDIT-25: HUD shows the newly acknowledged 0.52 multiplier")

env_hud.restore_loadlib()

-- =========================================================================
-- Test 2: Lifecycle hook registration failure retry & bounded backoff
-- =========================================================================
local env_retry = setup_mock_env({
    mock_native = true,
    hook_fail_counts = {
        ["/Script/Engine.PlayerController:ClientRestart"] = 2,
    },
    notify_fail_count = 1,
})
mod_root = env_retry.mod_root
env_retry.step_loop(1) -- attempt 1 fails -> backoff 1 tick
assert_eq(env_retry.registered_hooks["/Script/Engine.PlayerController:ClientRestart"], nil, "failed RegisterHook not marked installed")
assert_eq(env_retry.registered_hooks["notify:/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Survivor.BP_FirstPersonCharacter_cLeon_Character_Survivor_C"], nil, "failed NotifyOnNewObject not marked installed")
env_retry.step_loop(1) -- attempt 2: NotifyOnNewObject succeeds, ClientRestart fails again -> backoff 2 ticks
assert_true(env_retry.registered_hooks["notify:/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Survivor.BP_FirstPersonCharacter_cLeon_Character_Survivor_C"] ~= nil, "NotifyOnNewObject succeeded on retry")
env_retry.step_loop(2) -- attempt 3 after backoff: ClientRestart succeeds!
assert_true(env_retry.registered_hooks["/Script/Engine.PlayerController:ClientRestart"] ~= nil, "ClientRestart succeeded after backoff retry")
env_retry.restore_loadlib()

-- =========================================================================
-- Test 3: AUDIT-12/HIGH-2/HIGH-4: when the native side cannot write our instance
-- stats.txt the init stays a NON-latching instance_not_ready failure (no
-- CmdDisable), the previous stats.txt is restored, and the init is retried
-- automatically with backoff until the native side can write again.
-- =========================================================================
local stale_seed_lines = { "stats_seq=99", "hook_registered=1", "abi_ok=1" }
local stale_seed = table.concat(stale_seed_lines, "\n") .. "\nchecksum=" ..
    SizeMath.fnv1a_32_lines(stale_seed_lines) .. "\n"
local env_stale = setup_mock_env({
    mock_native = true,
    fail_write_stats = true,
    seed_stats = stale_seed,
})
mod_root = env_stale.mod_root
local stale_logs = table.concat(env_stale.logs, "\n")
assert_true(stale_logs:find("instance_not_ready", 1, true) ~= nil,
    "AUDIT-12: unwritable instance stats keeps init in a non-latching instance_not_ready state")
assert_eq(env_stale.native_mock.disable_calls, 0, "HIGH-2: failed instance readiness does NOT call CmdDisable (no false ABI latch)")
assert_true(stale_logs:find("will retry automatically with backoff", 1, true) ~= nil,
    "HIGH-4: init failure schedules an automatic retry")
-- L27: the previous stats.txt is preserved as .prev and restored on failure.
local restored_stats = read_file(env_stale.instance_stats_path)
assert_true(restored_stats ~= nil and restored_stats:find("hook_registered=1", 1, true) ~= nil,
    "L27: previous stats.txt restored after failed native init")
assert_eq(read_file(env_stale.instance_stats_path .. ".prev"), nil, "L27: stats.txt.prev cleaned up after restore")
-- Once the native side can write stats again the automatic retry arms the hook.
env_stale.native_mock.fail_write_stats = false
local readiness_recovered = env_stale.step_until(function()
    local st = read_file(env_stale.instance_stats_path)
    return st ~= nil and st:find("instance_id=" .. env_stale.instance_token, 1, true) ~= nil
end, 120)
assert_true(readiness_recovered, "AUDIT-12: instance readiness is recovered by the automatic init retry")
env_stale.restore_loadlib()

-- HIGH-4: the sync loop retries init by itself after a transient failure and
-- eventually arms the native hook with no console command.
local env_init_retry = setup_mock_env({ mock_native = true, fail_ensure_count = 2 })
mod_root = env_init_retry.mod_root
env_init_retry.step_loop(1)
assert_eq(env_init_retry.native_mock.registered, 0, "HIGH-4: first init attempt failed")
assert_true(logs_contain(env_init_retry, "will retry automatically with backoff"), "HIGH-4: retry scheduled")
local armed_again = env_init_retry.step_until(function()
    return env_init_retry.native_mock.registered == 1
end, 30)
assert_true(armed_again, "HIGH-4: init_native_hook retried automatically and succeeded")
assert_true(logs_contain(env_init_retry, "Native pre-hook init retry"), "HIGH-4: retry attempt is logged")
env_init_retry.restore_loadlib()

-- =========================================================================
-- Test 4: Real SizeScoreHook.dll loaded via package.loadlib without UE4SS.dll
--         (proves real DLL export loading + fail-closed when UE4SS absent)
--         + DEGRADED fallback M2/L10 and its HUD string
-- =========================================================================
-- Exercise the already-initialized CRT cache, as in the actual game.
os.getenv("SIZESCORE_INSTANCE_TOKEN")
local env_real = setup_mock_env({ mock_native = false, real_env = true })
mod_root = env_real.mod_root
local real_logs = table.concat(env_real.logs, "\n")
assert_true(real_logs:find("missing_ue4ss_dll", 1, true) ~= nil,
    "real SizeScoreHook.dll fails closed cleanly when UE4SS.dll is absent")
assert_true(real_logs:find("Per%-process instance runtime: token=%x%x%x%x%x%x%x%x") ~= nil
    and real_logs:find("single_instance_fallback", 1, true) == nil,
    "real DLL publishes identity to Lua even when getenv was used before loading")
assert_true(real_logs:find("will retry automatically with backoff", 1, true) ~= nil,
    "real DLL without UE4SS: bounded non-latching retry scheduled")
env_real.restore_loadlib()

local env_deg = setup_mock_env({
    mock_native = true,
    loadlib_fail = true,
    config_lua = 'return { allow_degraded_fallback = true }\n',
})
mod_root = env_deg.mod_root
env_deg.step_loop(1)
local deg_path = "/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Hunter.BP_FirstPersonCharacter_cLeon_Character_Hunter_C:AddtoViewDatas(Server)"
local deg_cb = env_deg.registered_hooks[deg_path]
assert_true(deg_cb ~= nil, "degraded post-hook registered when opted in")
-- MED-21: exact DEGRADED HUD string and MED-20 colour.
assert_eq(latest_widget(env_deg).text, "SizeScore: DEGRADED (LookState only)", "MED-21: exact DEGRADED string")
assert_true(color_eq(latest_widget(env_deg).text_block.color, { 0.95, 0.78, 0.28, 1.0 }),
    "MED-20: DEGRADED colour {0.95,0.78,0.28,1.0}")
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
local cls15 = make_obj(0x50009999)
function cls15:GetFullName() return "BlueprintGeneratedClass /Game/Cube_1point5.Cube_1point5_C" end
env_deg.pawn1.GetClass = function(self) return cls15 end
env_deg.pawn1.BodyCapsule = make_obj(0x50009998, { CapsuleHalfHeight = 58.5 })
env_deg.write_config("return { allow_degraded_fallback = true }\n")
env_deg.console_cmds["sizescore"]("sizescore reload", { "reload" }, nil)
env_deg.step_loop(1)
env_deg.look_map[env_deg.ps1._addr] = 45
deg_cb(nil, { get = function() return make_array({ env_deg.ps1 }) end }, { get = function() return make_array({ 45 }) end })
-- 45 * 1.5 = 67.5 -> 67 with a fresh carry; 68 if the stale 0.5 carry leaked.
assert_eq(env_deg.look_map[env_deg.ps1._addr], 67, "L10: degraded carry reset on multiplier change")

-- =========================================================================
-- AUDIT-13: degraded mode validates arrays/point bounds, requires a successfully
-- read existing total, and commits carry only after the LookState write succeeds.
-- =========================================================================
local deg_ps_arg = { get = function() return make_array({ env_deg.ps1 }) end }
local deg_pts_arg = function(v) return { get = function() return make_array({ v }) end } end
local deg_orig_find = env_deg.look_state.Find
local deg_orig_add = env_deg.look_state.Add

-- Oversized points: rejected before any delta; total and carry untouched.
env_deg.look_map[env_deg.ps1._addr] = 45
deg_cb(nil, deg_ps_arg, deg_pts_arg(SizeMath.MAX_BASE_POINTS + 1))
assert_eq(env_deg.look_map[env_deg.ps1._addr], 45,
    "AUDIT-13: oversized points leave the previous total unchanged")
-- Invalid array shape: callback must not touch LookState.
deg_cb(nil, { get = function() return nil end }, { get = function() return nil end })
assert_eq(env_deg.look_map[env_deg.ps1._addr], 45,
    "AUDIT-13: unreadable arrays leave the previous total unchanged")
-- Find failure: no fabricated zero, no subtraction, total unchanged.
env_deg.look_state.Find = function() return nil end
deg_cb(nil, deg_ps_arg, deg_pts_arg(45))
assert_eq(env_deg.look_map[env_deg.ps1._addr], 45,
    "AUDIT-13: LookState:Find failure keeps the previous total")
env_deg.look_state.Find = deg_orig_find
-- Add failure: write not confirmed, so the total AND the carry stay untouched.
env_deg.look_state.Add = function() error("simulated Add failure") end
deg_cb(nil, deg_ps_arg, deg_pts_arg(45))
env_deg.look_state.Add = deg_orig_add
assert_eq(env_deg.look_map[env_deg.ps1._addr], 45,
    "AUDIT-13: failed LookState:Add keeps the previous total")
-- A valid event changes the total exactly once per event, with the carry from the
-- PREVIOUS valid event only (the rejected events above must not have committed it).
env_deg.look_map[env_deg.ps1._addr] = 45
deg_cb(nil, deg_ps_arg, deg_pts_arg(45))
assert_eq(env_deg.look_map[env_deg.ps1._addr], 68,
    "AUDIT-13: valid event changes the total exactly once (45 * 1.5 + previous carry 0.5 = 68)")
deg_cb(nil, deg_ps_arg, deg_pts_arg(45))
assert_eq(env_deg.look_map[env_deg.ps1._addr], 90,
    "AUDIT-13: a rejected event did not leak carry into the next valid event")
env_deg.restore_loadlib()

-- =========================================================================
-- Test 5: C1 session inspection shapes (real table / ForEach / failures),
--         H2 empty tag, M3 net-mode-gated offline branch, HIGH-11 legacy shape,
--         non-latching native status tokens (CONTRACT #5).
-- =========================================================================
local env_sess = setup_mock_env({ mock_native = true, stats_extra_fields = { "future_field=42", "another_future=x" } })
mod_root = env_sess.mod_root
env_sess.step_loop(1)
assert_eq(env_sess.session_diag.uobject_result_calls, 1, "extra stats fields: normal UObject session read still works")
assert_eq(env_sess.native_mock.registered, 1, "CONTRACT #5: stats parses with unknown/extra fields")
assert_eq(env_sess.native_mock.mult_gen >= 1, true, "CONTRACT #5: unknown/extra stats fields do not break arming")

local function force_sync_and_reason(env2)
    env2.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
    return last_policy_reason(env2)
end

-- ForEach-shaped Settings (equivalent legacy UE4SS shape) still works.
env_sess.session_state.shape = "foreach"
assert_eq(force_sync_and_reason(env_sess), "private_lobby_allowed", "C1: ForEach-shaped Settings still allowed")
assert_true(env_sess.session_diag.settings_foreach_calls >= 1, "C1: ForEach-shaped Settings really used :ForEach")

-- HIGH-11: the plain-table RESULT (legacy fallback shape) must also keep working.
env_sess.session_state.shape = "legacy_table"
env_sess.session_state.is_private = true
env_sess.session_state.session_tag = "SearchTag_36"
assert_eq(force_sync_and_reason(env_sess), "private_lobby_allowed", "HIGH-11: legacy plain-table GetSessionSettings result still works")
assert_true(env_sess.session_diag.plain_result_calls >= 1, "HIGH-11: legacy plain-table result branch executed")

env_sess.session_state.shape = "table"
env_sess.session_state.is_private = true
env_sess.session_state.session_tag = "SearchTag_36"
assert_eq(force_sync_and_reason(env_sess), "private_lobby_allowed", "C1: real table shape allowed")

-- H2: empty SessionTag must fail closed.
env_sess.session_state.session_tag = ""
assert_eq(force_sync_and_reason(env_sess), "session_tag_unknown_blocked", "H2: empty SessionTag blocked")

-- AUDIT-08: IsPrivate accepts only a real boolean or an exact supported serialized
-- token. A malformed value (including text that merely CONTAINS "true") must block
-- with privacy_unknown_blocked instead of passing as private.
env_sess.session_state.session_tag = "SearchTag_36"
env_sess.session_state.is_private = "untrue"
assert_eq(force_sync_and_reason(env_sess), "privacy_unknown_blocked",
    "AUDIT-08: 'untrue' serialized IsPrivate blocks (no substring match)")
env_sess.session_state.is_private = ""
assert_eq(force_sync_and_reason(env_sess), "privacy_unknown_blocked",
    "AUDIT-08: empty serialized IsPrivate blocks")
env_sess.session_state.is_private = "unknown"
assert_eq(force_sync_and_reason(env_sess), "privacy_unknown_blocked",
    "AUDIT-08: unknown serialized IsPrivate blocks")
env_sess.session_state.is_private = false
assert_eq(force_sync_and_reason(env_sess), "public_lobby_blocked",
    "AUDIT-08: serialized false keeps the distinct public-lobby reason")
env_sess.session_state.is_private = true
assert_eq(force_sync_and_reason(env_sess), "private_lobby_allowed",
    "AUDIT-08: real boolean true is accepted as private")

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

-- M1/MED-19 + AUDIT-05 fallback direction: when the GameInstance path yields
-- nothing, the FindFirstOf fallback is used ONLY if it can be proven to belong to
-- the current world. Without proof the session state is ambiguous and the mod fails
-- closed (no_subsystem) instead of consuming another/previous world's policy.
env_sess.opts.gi_invalid = true
assert_eq(force_sync_and_reason(env_sess), "no_subsystem",
    "AUDIT-05: an unprovable FindFirstOf fallback is refused (fail-closed)")
assert_true(logs_contain(env_sess, "cannot be proven to belong to the current world"),
    "AUDIT-05: the refusal is explained in the log")
-- Same fallback object, now provably in the current world: it IS consumed, and
-- because it is a DIFFERENT (public) object the policy result proves which one ran.
env_sess.gs.GetWorld = function() return env_sess.world1 end
local sub_fallback_object = FindFirstOf("OnlineSessionSubsystem")
local fallback_orig_getworld = sub_fallback_object.GetWorld
sub_fallback_object.GetWorld = function() return env_sess.world1 end
assert_eq(force_sync_and_reason(env_sess), "public_lobby_blocked",
    "AUDIT-05: a fallback provably in the current world is used (public lobby -> blocked)")
sub_fallback_object.GetWorld = fallback_orig_getworld
env_sess.gs.GetWorld = nil
env_sess.opts.gi_invalid = false
assert_eq(force_sync_and_reason(env_sess), "private_lobby_allowed",
    "MED-19: GameInstance subsystem object wins again (private lobby)")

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

-- AUDIT-07: net mode unknown is NOT proof of offline play. It stays OFF however
-- many refreshes/retries happen, unless the user explicitly opts into trusted LAN.
env_sess.session_state.net_mode = nil
env_sess.session_state.active = false
env_sess.set_world((env_sess.pc:GetWorld() == env_sess.world1) and env_sess.world2 or env_sess.world1)
assert_eq(force_sync_and_reason(env_sess), "session_unverified_offline",
    "AUDIT-07: unknown net mode + one player is blocked on the first refresh")
assert_eq(force_sync_and_reason(env_sess), "session_unverified_offline",
    "AUDIT-07: unknown net mode stays blocked on the second refresh")
assert_eq(force_sync_and_reason(env_sess), "session_unverified_offline",
    "AUDIT-07: unknown net mode stays blocked on the third refresh")
assert_eq(force_sync_and_reason(env_sess), "session_unverified_offline",
    "AUDIT-07: unknown net mode stays blocked on the fourth refresh")
assert_eq(force_sync_and_reason(env_sess), "session_unverified_offline",
    "AUDIT-07: unknown net mode stays blocked on the fifth refresh")
-- Explicit trusted-LAN opt-in is the documented escape hatch for unverifiable
-- sessions (privacy/no-mods metadata cannot be inspected there).
env_sess.reload_config('return { allow_lan_without_session = true }\n')
assert_eq(force_sync_and_reason(env_sess), "lan_unverified_allowed",
    "AUDIT-07: explicit trusted-LAN opt-in allows an unverifiable session")
-- A POSITIVE NM_Standalone signal works with the default (fail-closed) settings.
env_sess.reload_config("return {}\n")
env_sess.session_state.net_mode = 0
assert_eq(force_sync_and_reason(env_sess), "offline_local_authority",
    "AUDIT-07: confirmed NM_Standalone offline solo is allowed")
-- Once an online session is observed, a later absence must not fall back to offline.
env_sess.session_state.net_mode = nil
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
-- AUDIT-05: restoring authority recovers the revoked native state through
-- CmdReenable + a fresh sync (one forced sync performs the recovery).
env_sess.gs._authority = true
force_sync_and_reason(env_sess)

-- CONTRACT #5: known non-latching native tokens are acknowledged, not latched,
-- and unknown tokens are treated as non-fatal too. Tokens are delivered through
-- the stats snapshot fields that a forced sync reads.
do
    local disable_before_tokens = env_sess.native_mock.disable_calls
    env_sess.native_mock.last_warn_status = "mult_gen_stale"
    env_sess.native_mock.abi_status = "locale_unavailable"
    force_sync_and_reason(env_sess)
    assert_true(logs_contain(env_sess, "Native status 'mult_gen_stale' is non-latching; continuing."),
        "CONTRACT #5: known non-latching status logged as non-latching")
    assert_true(logs_contain(env_sess, "Native status 'locale_unavailable' is non-latching; continuing."),
        "CONTRACT #5: locale_unavailable is non-latching")
    assert_eq(env_sess.native_mock.disable_calls, disable_before_tokens,
        "CONTRACT #5: non-latching status tokens never call CmdDisable")
    env_sess.native_mock.last_warn_status = "some_future_token"
    env_sess.native_mock.abi_status = "ok"
    force_sync_and_reason(env_sess)
    assert_true(logs_contain(env_sess, "is unknown to this Lua version; treated as non-fatal (non-latching)."),
        "CONTRACT #5: unknown status token treated as non-fatal")
    env_sess.native_mock.last_cmd_status = "ok"
    env_sess.native_mock.last_warn_status = "none"
    env_sess.native_mock.abi_status = "ok"
end

-- =========================================================================
-- AUDIT-16: a privacy / "no mods" change that leaves phase, player count and
-- GameState untouched revokes the allow decision within the short renewable
-- lifetime (2 ticks), not after the old 8-tick window.
-- =========================================================================
env_sess.session_state.shape = "table"
env_sess.session_state.active = true
env_sess.session_state.is_private = true
env_sess.session_state.session_tag = "SearchTag_36"
assert_eq(force_sync_and_reason(env_sess), "private_lobby_allowed", "AUDIT-16: baseline private lobby allowed")
env_sess.session_state.is_private = false
env_sess.step_loop(2)
assert_eq(last_policy_reason(env_sess), "public_lobby_blocked",
    "AUDIT-16: privacy change without phase/player-count change is revoked within 2 ticks")
env_sess.session_state.is_private = true
env_sess.step_loop(2)
assert_eq(last_policy_reason(env_sess), "private_lobby_allowed",
    "AUDIT-16: allow decision is renewable once the lobby is private again")
env_sess.session_state.session_tag = "SearchTag_37"
env_sess.step_loop(2)
assert_eq(last_policy_reason(env_sess), "lobby_no_mods",
    "AUDIT-16: no-mods tag change is revoked within 2 ticks without a phase change")
env_sess.session_state.session_tag = "SearchTag_36"
env_sess.step_loop(2)
assert_eq(last_policy_reason(env_sess), "private_lobby_allowed",
    "AUDIT-16: allow decision renews after the no-mods tag is cleared")
env_sess.restore_loadlib()

-- =========================================================================
-- Test 6: M4 BodyCapsule preference + multiplier hysteresis; L5 label sanitize
-- =========================================================================
local env_m4 = setup_mock_env({ mock_native = true, no_commit_status = true })
mod_root = env_m4.mod_root
env_m4.step_loop(1)

-- AUDIT-30 fallback: when the CmdCommitStatus export is unavailable the tmp/bak
-- scheme publishes status.txt with the same success-only bookkeeping and keeps a
-- recoverable .bak copy of the previous status.
local a30fb_status = read_file(env_m4.status_path) or ""
assert_true(a30fb_status ~= "", "AUDIT-30 fallback: status.txt published via tmp/bak scheme")
env_m4.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
env_m4.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
assert_true(read_file(env_m4.status_path .. ".bak") ~= nil,
    "AUDIT-30 fallback: the previous valid status is kept as a recoverable .bak copy")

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
-- Deterministic check count: the utf8-library availability is folded into one check.
assert_true(e1u and (#e1u.label % 2) == 0 and (utf8 == nil or utf8.len(e1u.label) ~= nil),
    "L5: UTF-8 label truncated on a code-point boundary and remains valid UTF-8")
-- =========================================================================
-- AUDIT-15: HUD/effective multiplier come from the last ACKNOWLEDGED native
-- state; an unaccepted 0.50 -> 0.70 update is shown as pending, not effective.
-- =========================================================================
env_m4.step_loop(2)
local a15_before = payload_entries(env_m4)["40000100"]
assert_true(a15_before ~= nil and math.abs(a15_before.mult - 0.5) < 1e-6,
    "AUDIT-15: baseline acknowledged multiplier is 0.50")
env_m4.native_mock.fail_sync_multipliers = true
env_m4.reload_config('return { size_overrides = { ["0.5"] = 0.7 } }\n')
env_m4.step_loop(3)
local a15_text = latest_widget(env_m4).text
assert_true(a15_text:find("Score x0.50", 1, true) ~= nil,
    "AUDIT-15: unaccepted 0.50 -> 0.70 update is NOT shown as the effective multiplier")
assert_true(a15_text:find("0.70", 1, true) == nil,
    "AUDIT-15: proposed 0.70 never appears as effective before the native ack")
assert_true(a15_text:find("pending", 1, true) ~= nil,
    "AUDIT-15: the HUD marks the pending change")
env_m4.native_mock.fail_sync_multipliers = false
local a15_acked = env_m4.step_until(function()
    return latest_widget(env_m4).text:find("Score x0.70", 1, true) ~= nil
end, 40)
assert_true(a15_acked, "AUDIT-15: after the native ack the HUD shows 0.70")
env_m4.reload_config("return {}\n")
env_m4.step_loop(2)

-- =========================================================================
-- AUDIT-17: possession/role changes remove the stale row of the old pawn; the
-- current PawnPrivate of the PlayerState has priority over LastMyPlayerState.
-- =========================================================================
local a17_hunter_cls = make_obj(0x5000AA00)
function a17_hunter_cls:GetFullName()
    return "BlueprintGeneratedClass /Game/BP_FirstPersonCharacter_cLeon_Character_Hunter.BP_FirstPersonCharacter_cLeon_Character_Hunter_C"
end
local a17_hunter_pawn = make_obj(0x5000AA01, {})
function a17_hunter_pawn:GetClass() return a17_hunter_cls end
function a17_hunter_pawn:GetActorScale3D() return { X = 1, Y = 1, Z = 1 } end
function a17_hunter_pawn:GetWorld() return env_m4.pc:GetWorld() end
env_m4.ps1.PawnPrivate = a17_hunter_pawn
env_m4.step_loop(3)
assert_true(payload_entries(env_m4)["40000100"] == nil,
    "AUDIT-17: old pawn's multiplier disappears after possession points at another pawn")
local _, a17_pawn14 = env_m4.make_survivor_pair(0x40000100, 0x5000AA02,
    "BlueprintGeneratedClass /Game/BodyVariant.BodyVariant_C", "Alice")
env_m4.ps1.PawnPrivate = nil
function env_m4.ps1:GetPawn() return a17_pawn14 end
env_m4.gs.SurvivorVariations = make_array({ {
    Class_2_122E65BB4F4033C2254DE1B1CBBC67DA = a17_pawn14:GetClass(),
    ShowText_5_121F4DEB4CBC58F3C3591CA00A436D2B = { ToString = function() return "x1.4" end },
} })
local a17_current = env_m4.step_until(function()
    local entry = payload_entries(env_m4)["40000100"]
    return entry and math.abs(entry.mult - 1.4) < 1e-6
end, 12)
env_m4.ps1.GetPawn = nil
env_m4.ps1.PawnPrivate = a17_hunter_pawn
env_m4.ps1.CurrentBodyClass = a17_pawn14:GetClass()
env_m4.gs.GameMode = 3
env_m4.gs.MainGamePhase = 1
env_m4.step_loop(1)
env_m4.gs.MainGamePhase = 2
local a17_detached = env_m4.step_until(function()
    local entry = payload_entries(env_m4)["40000100"]
    return entry and math.abs(entry.mult - 1.4) < 1e-6
end, 12)
assert_true(a17_current and a17_detached,
    "AUDIT-17: x1.40 survives round start when mode 3 switches possession to a hunter")
env_m4.ps1.CurrentBodyClass = nil
env_m4.ps1.PawnPrivate = env_m4.pawn1
env_m4.gs.GameMode = 0

-- =========================================================================
-- AUDIT-26: per-GameState size map snapshot: a missing class in a NEW world does
-- not reuse an old size, and a late-loaded class is indexed without a restart.
-- =========================================================================
env_m4.gs.SurvivorVariations = make_array({})
env_m4.set_world(env_m4.world2)
pawn3.BodyCapsule.CapsuleHalfHeight = 39.0
env_m4.step_loop(4)
local a26_missing = payload_entries(env_m4)["42000100"]
assert_true(a26_missing ~= nil and math.abs(a26_missing.mult - 1.0) < 1e-6,
    "AUDIT-26: missing class in a new world uses geometry, not the previous world's size")
env_m4.gs.SurvivorVariations = make_array({ variation_item })
env_m4.step_loop(4)
local a26_late = payload_entries(env_m4)["42000100"]
assert_true(a26_late ~= nil and math.abs(a26_late.mult - 1.5) < 1e-6,
    "AUDIT-26: late-loaded variation class gets its size without a restart")

-- =========================================================================
-- AUDIT-11: an unreadable roster is reported separately and never published as
-- an empty roster; the old state is bounded by the native lease. An empty roster
-- in a NEW round clears old-address scoring (new round token, zero rows).
-- =========================================================================
env_m4.step_loop(2)
local a11_rows_before = env_m4.native_mock.roster_rows
local a11_writes_before = env_m4.native_mock.write_stats_calls
env_m4.gs.PlayerArray = nil
env_m4.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
local a11_status = read_file(env_m4.status_path) or ""
assert_true(a11_status:find("roster_read=unreadable", 1, true) ~= nil,
    "AUDIT-11: roster read failure is reported separately from an empty roster")
assert_eq(env_m4.native_mock.roster_rows, a11_rows_before,
    "AUDIT-11: a failed read does not publish an empty roster")
env_m4.step_loop(10)
local a11_write_delta = env_m4.native_mock.write_stats_calls - a11_writes_before
assert_true(a11_write_delta <= 4,
    "AUDIT-11: unreadable roster stops the lease keep-alive (bounded lifetime), writes=" .. tostring(a11_write_delta))
env_m4.gs.PlayerArray = make_array({ env_m4.ps1, env_m4.ps2, ps3 })
env_m4.step_loop(4)
local a11_status_ok = read_file(env_m4.status_path) or ""
assert_true(a11_status_ok:find("roster_read=ok", 1, true) ~= nil,
    "AUDIT-11: roster readability recovers automatically")
-- New round with a trustworthy EMPTY roster: new round token, zero rows, no old
-- PlayerState addresses.
local a11_round_before = env_m4.native_mock.round_token
local a11_cleared_before = env_m4.native_mock.cleared_rounds
env_m4.gs.PlayerArray = make_array({})
for i = #env_m4.active_survivor_pawns, 1, -1 do env_m4.active_survivor_pawns[i] = nil end
env_m4.console_cmds["sizescore"]("sizescore reset", { "reset" }, nil)
env_m4.step_loop(2)
assert_true(env_m4.native_mock.round_token > a11_round_before,
    "AUDIT-11: empty new-round roster advances the round token")
assert_true(env_m4.native_mock.cleared_rounds > a11_cleared_before,
    "AUDIT-11: round-token change clears the native entries before applying zero rows")
assert_eq(env_m4.native_mock.roster_rows, 0,
    "AUDIT-11: empty new-round roster contains zero rows")
assert_true(env_m4.native_mock.last_mult_body:find("\nps=", 1, true) == nil,
    "AUDIT-11: old PlayerState addresses are excluded from the new round")
env_m4.restore_loadlib()

-- =========================================================================
-- Test 7: H1 fail-open IPC write failure -> CmdDisable latch after 3 failures
-- =========================================================================
local env_h1 = setup_mock_env({ mock_native = true })
mod_root = env_h1.mod_root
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
local h1_status = read_file(env_h1.status_path) or ""
assert_true(h1_status:find("reason=native_config_write_failed", 1, true) ~= nil,
    "H1: status reflects the write-failure disarm")
env_h1.restore_loadlib()

-- =========================================================================
-- Test 8: M5 bounded ack retry/backoff + sync_fail_count in status.txt
-- =========================================================================
local env_m5 = setup_mock_env({ mock_native = true, fail_configure = true, fail_sync_multipliers = true })
mod_root = env_m5.mod_root
env_m5.step_loop(20)
-- Without backoff this would be 20 CmdConfigure calls (one per tick); with
-- 1,2,4,8,16 backoff only ~5 attempts fit into 20 ticks.
assert_true(env_m5.native_mock.configure_calls <= 7,
    "M5: configure attempts bounded by backoff (calls=" .. tostring(env_m5.native_mock.configure_calls) .. ")")
local m5_status = read_file(env_m5.status_path) or ""
assert_true(m5_status:find("sync_fail_count=", 1, true) ~= nil, "M5: status exposes sync_fail_count")
assert_true(count_log(env_m5, "bounded backoff") == 1, "M5: failure warning logged exactly once")

-- =========================================================================
-- AUDIT-04: separate config/roster retry budgets (a working roster is not blocked
-- by endless config retries) and a bounded, lease-based reversible disable: after
-- OFF with a persistent CmdConfigure rejection all lease-refreshing traffic stops
-- within the bounded window, so the native 6 s lease expires.
-- =========================================================================
assert_true(env_m5.native_mock.sync_mult_calls > 0,
    "AUDIT-04: roster sync attempts continue while config retries keep failing")
local a04_writes_before = env_m5.native_mock.write_stats_calls
local a04_cfg_before = env_m5.native_mock.configure_calls
env_m5.registered_keys[118]() -- F7: toggle scaling OFF
assert_true(env_m5.native_mock.write_stats_calls >= a04_writes_before,
    "AUDIT-04: disabling takes effect immediately (no missing acknowledgement)")
env_m5.step_loop(30)
local a04_cfg_growth = env_m5.native_mock.configure_calls - a04_cfg_before
assert_true(a04_cfg_growth <= 4,
    "AUDIT-04: disable attempts are bounded despite persistent CmdConfigure rejection (attempts=" ..
    tostring(a04_cfg_growth) .. ")")
local a04_write_growth = env_m5.native_mock.write_stats_calls - a04_writes_before
assert_true(a04_write_growth <= 8,
    "AUDIT-04: lease-refreshing traffic stops within the bounded window (writes=" ..
    tostring(a04_write_growth) .. ")")
local a04_trail = read_file(env_m5.status_path) or ""
assert_true(a04_trail:find("reason=disabled_by_config", 1, true) ~= nil,
    "AUDIT-04: the OFF state is reported while native disable confirmation is pending")
env_m5.restore_loadlib()

-- =========================================================================
-- Test 9: HIGH-3 M9 foreign config instance -> OFF reason foreign_instance_config,
--         NON-TERMINAL: a correct file on a later sync is accepted again.
-- =========================================================================
local env_m9 = setup_mock_env({ mock_native = true })
mod_root = env_m9.mod_root
env_m9.step_loop(1)
assert_true(env_m9.native_mock.mult_gen >= 1, "HIGH-3: armed before foreign-config test")
local m9_disable_before = env_m9.native_mock.disable_calls
-- The mock native side rejects our IPC files as belonging to another instance.
env_m9.native_mock.foreign_status = true
env_m9.console_cmds["sizescore"]("sizescore reset", { "reset" }, nil) -- force a fresh IPC push
env_m9.step_loop(65) -- A persistent rejection must not exhaust the recovery path.
assert_true(logs_contain(env_m9, "foreign_config_instance"), "HIGH-3: foreign config instance logged")
assert_true(logs_contain(env_m9, "non-latching"), "HIGH-3: foreign config instance is explicitly non-latching")
assert_eq(env_m9.native_mock.disable_calls, m9_disable_before, "HIGH-3: foreign config instance does not latch CmdDisable")
assert_eq(env_m9.native_mock.restart_required, 0, "HIGH-3: foreign config instance does not set restart_required")
local m9_status = read_file(env_m9.status_path) or ""
assert_true(m9_status:find("reason=foreign_instance_config", 1, true) ~= nil, "HIGH-3: status reason=foreign_instance_config")
assert_eq(latest_widget(env_m9).text, "SizeScore: OFF (foreign_instance_config)",
    "HIGH-3: HUD shows the non-latching foreign-instance reason")
-- HIGH-3: the block is NOT terminal - the native side accepts the next file.
env_m9.native_mock.foreign_status = false
env_m9.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
local m9_recovered = env_m9.step_until(function()
    local st = read_file(env_m9.status_path) or ""
    return st:find("reason=private_lobby_allowed", 1, true) ~= nil
end, 30)
assert_true(m9_recovered, "HIGH-3: foreign-instance block clears on the next accepted sync")
assert_true(logs_contain(env_m9, "accepted this instance's IPC file again"), "HIGH-3: recovery logged")
env_m9.restore_loadlib()

-- =========================================================================
-- Test 10: M6 data-only latch -> CmdReenable; M10 hook_never_matched
-- =========================================================================
local env_data = setup_mock_env({ mock_native = true })
mod_root = env_data.mod_root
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
local data_status = read_file(env_data.status_path) or ""
assert_true(data_status:find("restart_kind=none", 1, true) ~= nil, "M6: status restart_kind=none after CmdReenable")

-- M10: active + armed + target_matches == 0 for >30 s -> warn ONCE, status flag,
-- HUD stays functional (scaling is not disabled).
env_data.step_loop(130)
assert_eq(count_log(env_data, "hook_never_matched"), 1, "M10: hook_never_matched warned exactly once")
assert_eq(latest_widget(env_data).visible, 3, "M10: HUD stays functional after hook_never_matched")
local m10_status = read_file(env_data.status_path) or ""
assert_true(m10_status:find("hook_never_matched=1", 1, true) ~= nil, "M10: status exposes hook_never_matched=1")

-- =========================================================================
-- AUDIT-10: after a quarantine CmdReenable the config AND roster are re-sent even
-- though their content is unchanged; ACTIVE is reported only after the effective
-- native state is acknowledged, and a failed re-sync stays OFF.
-- =========================================================================
env_data.native_mock.fail_sync_multipliers = true
env_data.native_mock.restart_kind = "data"
env_data.native_mock.abi_status = "array_bounds_mismatch"
local a10_reenable_before = env_data.native_mock.reenable_calls
local a10_cfg_before = env_data.native_mock.config_gen
local a10_mult_before = env_data.native_mock.mult_gen
env_data.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
assert_true(env_data.native_mock.reenable_calls > a10_reenable_before,
    "AUDIT-10: quarantine recovery issues CmdReenable")
assert_true(env_data.native_mock.config_gen > a10_cfg_before,
    "AUDIT-10: config is re-sent even though its content was unchanged")
env_data.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
local a10_status = read_file(env_data.status_path) or ""
assert_true(a10_status:find("active=0", 1, true) ~= nil,
    "AUDIT-10: ACTIVE is not reported while the re-sync is unacknowledged")
assert_true(latest_widget(env_data).text:find("Score x", 1, true) == nil,
    "AUDIT-10: HUD stays OFF after a failed re-sync")
env_data.native_mock.fail_sync_multipliers = false
local a10_restored = env_data.step_until(function()
    return latest_widget(env_data).text:find("Score x", 1, true) ~= nil
end, 60)
assert_true(a10_restored, "AUDIT-10: quarantine + recovery with unchanged data restores real scaling")
assert_true(env_data.native_mock.mult_gen > a10_mult_before,
    "AUDIT-10: roster is re-sent after CmdReenable")

-- =========================================================================
-- AUDIT-37: a lifetime target_matches counter must not hide a later round without
-- matches; growth is compared against the current context baseline.
-- =========================================================================
env_data.native_mock.target_matches = 5
env_data.step_loop(3) -- matches resumed: baseline/timer/warning state reset
env_data.gs.MainGamePhase = 0
env_data.step_loop(1)
env_data.gs.MainGamePhase = 2
env_data.step_loop(130)
assert_eq(count_log(env_data, "hook_never_matched"), 2,
    "AUDIT-37: after a normal round, the next round without matches warns exactly once")
local a37_status = read_file(env_data.status_path) or ""
assert_true(a37_status:find("hook_never_matched=1", 1, true) ~= nil,
    "AUDIT-37: status exposes the renewed no-match warning")
env_data.restore_loadlib()

-- =========================================================================
-- Test 11: H3 refresh loop cannot die: SyncQueued guard + pcall + fail-closed
-- =========================================================================
local env_h3 = setup_mock_env({ mock_native = true, defer_game_thread = true })
mod_root = env_h3.mod_root
env_h3.step_loop(1) -- boot schedules the first tick callback (GameThread stalled)
assert_eq(#env_h3.deferred, 1, "H3: first tick callback queued")
env_h3.step_loop(3) -- further 250ms ticks while the GameThread callback never runs
assert_eq(#env_h3.deferred, 1, "H3: SyncQueued prevents accumulating queued callbacks during a stall")
env_h3.flush_deferred() -- NIT-9: re-raises if a deferred callback really failed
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

-- =========================================================================
-- Test 12: MED-16 stale multipliers fail-closed disarm (CmdDisable + reason).
-- =========================================================================
local env_m16 = setup_mock_env({ mock_native = true })
mod_root = env_m16.mod_root
env_m16.step_loop(1)
assert_true(env_m16.native_mock.mult_gen >= 1, "MED-16: armed before stale-multiplier test")
assert_true(env_m16.native_mock.last_mult_body:find("enabled=1", 1, true) ~= nil, "MED-16: scaling enabled before test")
-- The native side stops acknowledging new multipliers generations.
env_m16.native_mock.fail_sync_multipliers = true
local m16_disable_before = env_m16.native_mock.disable_calls
env_m16.console_cmds["sizescore"]("sizescore reset", { "reset" }, nil) -- change round token -> new mult gen
local disarmed = env_m16.step_until(function()
    return env_m16.native_mock.disable_calls > m16_disable_before
end, 80)
assert_true(disarmed, "MED-16: unacked multipliers generation eventually disarms (CmdDisable)")
assert_true(logs_contain(env_m16, "native_multipliers_stale"), "MED-16: ERROR log names native_multipliers_stale")
env_m16.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
local m16_status = read_file(env_m16.status_path) or ""
assert_true(m16_status:find("reason=native_multipliers_stale", 1, true) ~= nil,
    "MED-16: status reason=native_multipliers_stale")
assert_eq(env_m16.native_mock.enabled, 0, "MED-16/AUDIT-04: terminal CmdDisable stopped native scaling")
assert_eq(env_m16.native_mock.restart_required, 0,
    "MED-16: CmdDisable is a NON-LATCHING revoke (no restart_required latch)")
env_m16.restore_loadlib()

-- =========================================================================
-- Test 13: AUDIT-12/31 crash trail in the per-process instance directory; the
-- legacy shared runtime\trail.txt is never touched.
-- =========================================================================
local env_trail = setup_mock_env({
    mock_native = true,
    seed_trail = "stage=survivors\nlast=1\n",
    seed_legacy_trail = "stage=legacy\n",
})
mod_root = env_trail.mod_root
env_trail.step_loop(2)
assert_true(read_file(env_trail.trail_path) ~= nil, "AUDIT-12: per-instance trail.txt created")
local new_trail = read_file(env_trail.trail_path) or ""
assert_true(new_trail:find("stage=", 1, true) ~= nil, "AUDIT-12: trail.txt has a stage marker")
assert_true(new_trail:find("tick=", 1, true) ~= nil, "AUDIT-12: trail.txt carries the tick marker")
assert_true(new_trail:find("instance_id=" .. env_trail.instance_token, 1, true) ~= nil,
    "AUDIT-12: trail.txt carries the per-process instance token")
assert_eq(read_file(env_trail.runtime .. "\\trail.prev.txt"), nil,
    "AUDIT-12: no shared runtime/trail.prev.txt written")
assert_eq(read_file(env_trail.runtime .. "\\trail.txt"), "stage=legacy\n",
    "AUDIT-12: legacy shared trail.txt is left untouched")

-- AUDIT-31: crash-trail writes are coalesced (bounded per tick) and the native
-- checkpoint is recorded BEFORE the IPC operation, so an IPC failure leaves it.
local a31_real_open = io.open
local a31_trail_opens = 0
io.open = function(path, mode)
    if path and path:find("trail.txt.tmp", 1, true) then
        a31_trail_opens = a31_trail_opens + 1
    end
    return a31_real_open(path, mode)
end
local a31_ticks = 8
local a31_per_tick = {}
for t = 1, a31_ticks do
    local before = a31_trail_opens
    env_trail.step_loop(1)
    a31_per_tick[t] = a31_trail_opens - before
end
local a31_total = a31_trail_opens
io.open = a31_real_open
local a31_max_per_tick = 0
for _, n in ipairs(a31_per_tick) do
    if n > a31_max_per_tick then a31_max_per_tick = n end
end
assert_true(a31_max_per_tick <= 2,
    "AUDIT-31: at most 2 crash-trail writes per tick (got " .. tostring(a31_max_per_tick) .. ")")
assert_true(a31_total <= a31_ticks * 3,
    "AUDIT-31: crash-trail write frequency is reduced (" .. tostring(a31_total) ..
    " writes over " .. tostring(a31_ticks) .. " ticks)")
-- Native IPC failure: the pre-IPC checkpoint must be the last recorded stage.
io.open = function(path, mode)
    if path and path:find("config.cfg.tmp", 1, true) then
        return nil, "simulated ipc failure"
    end
    return a31_real_open(path, mode)
end
env_trail.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
io.open = a31_real_open
local a31_failed_trail = read_file(env_trail.trail_path) or ""
assert_true(a31_failed_trail:find("stage=native_push", 1, true) ~= nil,
    "AUDIT-31: a native IPC failure leaves the native_push checkpoint")
env_trail.restore_loadlib()

-- =========================================================================
-- Test 14: MED-22(a): min_points=1 travels config.lua -> config.cfg IPC
--          (full config->IPC->native-shaped payload; the native end-to-end
--          clamp is covered in tests/test_native_hook.cpp).
-- =========================================================================
local env_mp = setup_mock_env({ mock_native = true, config_lua = "return { min_points = 1 }\n" })
mod_root = env_mp.mod_root
env_mp.step_loop(1)
local mp_cfg = read_file(env_mp.config_path) or ""
assert_true(mp_cfg:find("min_points=1", 1, true) ~= nil,
    "MED-22(a): min_points=1 reaches the native config.cfg payload")
assert_true(env_mp.native_mock.configure_calls >= 1, "MED-22(a): config pushed to the native side")
assert_eq(file_checksum_valid(env_mp.config_path), true,
    "MED-22(a): config.cfg with min_points remains checksum-valid")

-- =========================================================================
-- AUDIT-18: invariant IPC decimals under a comma decimal locale: Lua must emit
-- '.' bytes the native (C-locale) parser accepts, with identical sizes/multipliers.
-- =========================================================================
local a18_prev_locale = os.setlocale and os.setlocale(nil)
local a18_comma_locale = nil
if type(os.setlocale) == "function" then
    for _, cand in ipairs({ "German_Germany.1252", "de_DE.UTF-8", "de_DE", "German" }) do
        if os.setlocale(cand) then
            a18_comma_locale = cand
            break
        end
        os.setlocale(a18_prev_locale or "C")
    end
end
assert_true(a18_comma_locale ~= nil, "AUDIT-18: a comma decimal locale is available for the round trip")
local a18_raw = string.format("%.4f", 0.5)
assert_eq(a18_raw, "0,5000", "AUDIT-18: comma-locale precondition makes Lua emit ','")
env_mp.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
if type(os.setlocale) == "function" then os.setlocale("C") end
local a18_mult_body = read_file(env_mp.multipliers_path) or ""
assert_true(a18_mult_body:find(",", 1, true) == nil,
    "AUDIT-18: comma-locale run emits no ',' bytes in multipliers.cfg")
local a18_entry = payload_entries(env_mp)["40000100"]
assert_true(a18_entry ~= nil and math.abs(a18_entry.mult - 0.5) < 1e-6 and math.abs(a18_entry.size - 0.5) < 1e-6,
    "AUDIT-18: comma-locale round trip keeps the same size/multiplier values")
local function a18_strict_native_decimal(s)
    if type(s) ~= "string" or not s:match("^%-?%d+%.%d+$") then return nil end
    return parse_invariant_decimal(s)
end
assert_eq(a18_strict_native_decimal("0,5000"), nil,
    "AUDIT-18: native-style invariant parser rejects a comma decimal")
assert_eq(a18_strict_native_decimal(a18_mult_body:match("ps=%x+|([%d%.%-]+)|") or ""), 0.5,
    "AUDIT-18: native-style invariant parser accepts the emitted '.' decimal")
env_mp.restore_loadlib()

-- =========================================================================
-- Test 15: AUDIT-09 (invalid startup config + broken reload), AUDIT-27 (hooks
-- after the object appears later than the old 12-attempt limit), AUDIT-30
-- (CmdCommitStatus read-back bookkeeping), AUDIT-35 (independent hotkey retry),
-- AUDIT-36 (supervised enqueue/reschedule failures).
-- =========================================================================
local env_c = setup_mock_env({
    mock_native = true,
    no_key_table = true,
    ufn_missing_until = 40,
    fail_commit_status_count = 2,
    config_lua = "return { enabled = , }\n",
})
mod_root = env_c.mod_root

-- AUDIT-09: a broken startup config keeps the mod OFF with the exact reason.
-- (the harness makes the first two CmdCommitStatus attempts fail, so allow the
-- status publication to be retried at the first opportunity before reading it).
env_c.step_loop(3)
local a09_status = read_file(env_c.status_path) or ""
assert_true(logs_contain(env_c, "startup config.lua is invalid"),
    "AUDIT-09: invalid startup config is reported")
assert_true(a09_status:find("reason=config_load_failed", 1, true) ~= nil,
    "AUDIT-09: invalid startup config keeps the mod OFF")

-- A valid enabled=false config applies on reload.
env_c.write_config("return { enabled = false }\n")
env_c.console_cmds["sizescore"]("sizescore reload", { "reload" }, nil)
env_c.step_loop(1)
local a09_status2 = read_file(env_c.status_path) or ""
assert_true(a09_status2:find("reason=disabled_by_config", 1, true) ~= nil,
    "AUDIT-09: valid enabled=false config applies on reload")
-- A broken reload keeps the last valid settings (still OFF) and reports the cause.
env_c.write_config("return { enabled = true \n")
local a09_replies = {}
env_c.console_cmds["sizescore"]("sizescore reload", { "reload" },
    { Log = function(_, m) table.insert(a09_replies, m) end })
assert_true(table.concat(a09_replies, "\n"):find("Cause:", 1, true) ~= nil,
    "AUDIT-09: broken reload reports the exact load cause")
env_c.step_loop(1)
local a09_status3 = read_file(env_c.status_path) or ""
assert_true(a09_status3:find("reason=disabled_by_config", 1, true) ~= nil,
    "AUDIT-09: broken reload does NOT re-enable the mod")
-- The fixed config applies on the next reload.
env_c.write_config("return { enabled = true }\n")
env_c.console_cmds["sizescore"]("sizescore reload", { "reload" }, nil)
env_c.step_loop(2)
local a09_status4 = read_file(env_c.status_path) or ""
assert_true(a09_status4:find("reason=private_lobby_allowed", 1, true) ~= nil,
    "AUDIT-09: fixed config applies on reload")

-- AUDIT-27: a missing UFunction is retried for the whole session (bounded delay),
-- so the hook registers once the object appears later than the old 12-attempt cap.
local a27_registered = env_c.step_until(function()
    return env_c.registered_hooks["/Script/Engine.PlayerController:ClientRestart"] ~= nil
end, 320)
assert_true(a27_registered, "AUDIT-27: lifecycle hook registers after the UFunction appears late")
assert_true(logs_contain(env_c, "is not available yet"), "AUDIT-27: missing-asset retry is diagnosed")
assert_true(not logs_contain(env_c, "Exhausted retries registering hook 'ClientRestart'"),
    "AUDIT-27: a missing asset never exhausts the hook retry budget")

-- AUDIT-35: hotkey binding retries independently of the console handler and binds
-- once the Key enum table becomes available (no reload needed, no duplicate).
_G.Key = { F7 = 118, F8 = 119 }
local a35_bound = env_c.step_until(function()
    return env_c.registered_keys[118] ~= nil
end, 40)
assert_true(a35_bound, "AUDIT-35: hotkey binds after Key becomes available, without reload")
assert_eq(#env_c.registered_key_calls, 1, "AUDIT-35: the hotkey callback is never registered twice")
env_c.write_config('return { enabled = true, hotkey_toggle = "F8" }\n')
env_c.console_cmds["sizescore"]("sizescore reload", { "reload" }, nil)
env_c.step_loop(2)
assert_true(env_c.registered_keys[119] ~= nil, "AUDIT-35: a config change to a new hotkey binds the new key")

-- AUDIT-30: a failed CmdCommitStatus keeps the last valid status.txt, keeps the
-- pending text in status.stage, and republishes the changed reason at the first
-- opportunity (LastWriteTick/LastReason advance only on the verified read-back).
env_c.session_state.is_private = true
env_c.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
local a30_valid = read_file(env_c.status_path)
assert_true(a30_valid ~= nil and a30_valid:find("reason=private_lobby_allowed", 1, true) ~= nil,
    "AUDIT-30: baseline status.txt is valid")
env_c.native_mock.fail_commit_status_always = true
env_c.session_state.is_private = false
env_c.console_cmds["sizescore"]("sizescore status", { "status" }, nil)
local a30_after_fail = read_file(env_c.status_path)
assert_eq(a30_after_fail, a30_valid, "AUDIT-30: failed commit keeps the last valid status.txt")
local a30_stage = read_file(env_c.status_stage_path) or ""
assert_true(a30_stage:find("reason=public_lobby_blocked", 1, true) ~= nil,
    "AUDIT-30: the pending status is kept recoverable in status.stage")
env_c.native_mock.fail_commit_status_always = false
env_c.step_loop(3)
local a30_recovered = read_file(env_c.status_path) or ""
assert_true(a30_recovered:find("reason=public_lobby_blocked", 1, true) ~= nil,
    "AUDIT-30: the changed reason is republished at the first opportunity")
env_c.session_state.is_private = true
env_c.step_loop(2)

-- AUDIT-04 (lost acknowledgement): CmdConfigure reaches the native side (which
-- stops scaling) but the stats acknowledgement cannot be read. The explicit
-- reversible-disable attempts are bounded and ALL lease-refreshing traffic stops
-- afterwards, so the native lease bounds the old state.
env_c.native_mock.fail_write_stats = true
local a04la_cfg_before = env_c.native_mock.configure_calls
env_c.registered_keys[119]() -- F8: toggle OFF
env_c.step_loop(20)
local a04la_cfg_growth = env_c.native_mock.configure_calls - a04la_cfg_before
assert_true(a04la_cfg_growth <= 3,
    "AUDIT-04: lost acknowledgement bounds the disable attempts (attempts=" .. tostring(a04la_cfg_growth) .. ")")
assert_eq(env_c.native_mock.enabled, 0,
    "AUDIT-04: the native side stopped scaling even though the ack was lost")
local a04la_writes_before = env_c.native_mock.write_stats_calls
env_c.step_loop(10)
local a04la_write_growth = env_c.native_mock.write_stats_calls - a04la_writes_before
assert_true(a04la_write_growth == 0,
    "AUDIT-04: no lease-refreshing traffic continues after the bounded disable window (writes=" ..
    tostring(a04la_write_growth) .. ")")
env_c.native_mock.fail_write_stats = false
env_c.registered_keys[119]() -- F8: toggle ON again for the scheduler test below
env_c.step_loop(4)

-- AUDIT-36: enqueue and reschedule failures keep the pcall error text and are
-- supervised into the same bounded fail-closed path (native permission revoked).
local a36_disable_before = env_c.native_mock.disable_calls
env_c.opts.enqueue_throw_remaining = 3
env_c.step_loop(3)
assert_true(logs_contain(env_c, "simulated enqueue failure"),
    "AUDIT-36: ExecuteInGameThread error text is preserved")
assert_true(env_c.native_mock.disable_calls > a36_disable_before,
    "AUDIT-36: repeated enqueue failures revoke the previous native permission")
assert_eq(env_c.native_mock.enabled, 0,
    "AUDIT-36: the previous native permission stops being effective")
env_c.opts.delay_throw_remaining = 3
env_c.step_loop(1)
assert_true(logs_contain(env_c, "simulated reschedule failure"),
    "AUDIT-36: ExecuteWithDelay error text is preserved")
env_c.restore_loadlib()

-- =========================================================================
-- Test 16: AUDIT-12 two local processes with ONE mod root: each process writes,
-- reads and restores only its own instance directory, data and generations.
-- =========================================================================
local shared_root = _TEST_MOD_ROOT:gsub("/", "\\")
local env_i1 = setup_mock_env({
    mock_native = true,
    root_override = shared_root,
    instance_token = "aaaaaaaa",
})
env_i1.step_loop(1) -- start process 1's refresh loop
local a12_i1_next = table.remove(env_i1.delayed_cbs)
local env_i2 = setup_mock_env({
    mock_native = true,
    root_override = shared_root,
    instance_token = "bbbbbbbb",
})
env_i2.step_loop(1) -- start process 2's refresh loop
local function step_both(n)
    for _ = 1, n do
        -- FIFO so the two processes alternate instead of one starving the other.
        local cb = table.remove(env_i2.delayed_cbs, 1)
        if cb then cb.fn() end
    end
end
if a12_i1_next then a12_i1_next.fn() end
step_both(6)

local shared_runtime = shared_root .. "\\runtime"
assert_true(env_i1.instance_dir ~= env_i2.instance_dir,
    "AUDIT-12: two processes get distinct per-process instance directories")
assert_true(read_file(env_i1.config_path) ~= nil, "AUDIT-12: process 1 config.cfg exists in its own dir")
assert_true(read_file(env_i2.config_path) ~= nil, "AUDIT-12: process 2 config.cfg exists in its own dir")
assert_eq(read_file(shared_runtime .. "\\config.cfg"), nil,
    "AUDIT-12: no shared runtime/config.cfg written by either process")
assert_eq(read_file(shared_runtime .. "\\multipliers.cfg"), nil,
    "AUDIT-12: no shared runtime/multipliers.cfg written by either process")
assert_eq(read_file(shared_runtime .. "\\stats.txt"), nil,
    "AUDIT-12: no shared runtime/stats.txt written by either process")
assert_true((read_file(env_i1.config_path) or ""):find("instance_id=aaaaaaaa", 1, true) ~= nil,
    "AUDIT-12: process 1 payload carries its own token")
assert_true((read_file(env_i2.config_path) or ""):find("instance_id=bbbbbbbb", 1, true) ~= nil,
    "AUDIT-12: process 2 payload carries its own token")
assert_true(env_i1.native_mock.config_gen >= 1 and env_i2.native_mock.config_gen >= 1,
    "AUDIT-12: both processes establish their own config generations")
-- A tampered/foreign stats.txt in process 2's dir is ignored by process 2 and does
-- not affect process 1's data or generations.
local a12_i1_before = read_file(env_i1.config_path)
env_i2.native_mock.instance_id = "cccccccc"
step_both(12)
assert_true(logs_contain(env_i1, "instance_id does not match") or logs_contain(env_i2, "instance_id does not match"),
    "AUDIT-12: a foreign stats identity is rejected instead of adopted")
local a12_i1_after = read_file(env_i1.config_path)
assert_eq(a12_i1_after, a12_i1_before,
    "AUDIT-12: process 2's tampered files never change process 1's payload")
env_i2.native_mock.instance_id = "bbbbbbbb"
step_both(30)
assert_true((read_file(env_i1.instance_stats_path) or ""):find("instance_id=aaaaaaaa", 1, true) ~= nil,
    "AUDIT-12: process 1 keeps its own instance identity")
assert_true((read_file(env_i2.instance_stats_path) or ""):find("instance_id=bbbbbbbb", 1, true) ~= nil,
    "AUDIT-12: process 2 keeps its own instance identity")
assert_true((read_file(env_i1.config_path) or ""):find("instance_id=aaaaaaaa", 1, true) ~= nil,
    "AUDIT-12: process 1 payload still carries only its own token")
assert_true((read_file(env_i2.config_path) or ""):find("instance_id=bbbbbbbb", 1, true) ~= nil,
    "AUDIT-12: process 2 payload still carries only its own token")
-- Hot-reload keeps the same per-process token/directory (no new shared files).
local a12_i1_stats_before = read_file(env_i1.instance_stats_path)
env_i1.console_cmds["sizescore"]("sizescore reload", { "reload" }, nil)
step_both(4)
assert_true(read_file(env_i1.instance_stats_path) ~= nil,
    "AUDIT-12: hot-reload keeps the per-process instance stats path")
assert_true(a12_i1_stats_before ~= nil or read_file(env_i1.instance_stats_path) ~= nil,
    "AUDIT-12: process 1 stats remain readable after reload")
assert_eq(read_file(shared_runtime .. "\\trail.txt"), nil,
    "AUDIT-12: no shared runtime/trail.txt written in isolated mode")
env_i2.restore_loadlib()
env_i1.restore_loadlib()

-- =========================================================================
-- AUDIT 1.1.4 REGRESSIONS
-- =========================================================================

-- Helper: write a checksum-valid stats.txt for THIS instance with an explicit
-- stats_seq, so the single freshness rule (AUDIT-08) is exercised deterministically.
local function write_stats_snapshot(env, seq, overrides)
    local lines = {
        "version=" .. SizeMath.VERSION,
        "instance_id=" .. env.instance_token,
        "stats_seq=" .. tostring(seq),
        "config_gen=0",
        "mult_gen=0",
        "round_token=0",
        "last_cmd_status=ok",
        "hook_registered=1",
        "abi_ok=1",
        "abi_errors=0",
        "abi_status=ok",
        "restart_required=0",
        "restart_kind=none",
        "warn_count=0",
        "last_warn_status=none",
        "target_matches=0",
        "target_skips=0",
        "entry_misses=0",
        "last_miss_status=none",
        "roster_rows=0",
        "param_sizes=128,128",
        "ue4ss_version=4.0.0.0",
        "enabled=1",
        "reenable_count=0",
        "match_epoch=0",
        "lease_expired=0",
        "hunter_fn=0",
    }
    for key, value in pairs(overrides or {}) do
        local prefix = key .. "="
        local replaced = false
        for i = 1, #lines do
            if lines[i]:sub(1, #prefix) == prefix then
                lines[i] = prefix .. tostring(value)
                replaced = true
                break
            end
        end
        if not replaced then table.insert(lines, prefix .. tostring(value)) end
    end
    table.insert(lines, "checksum=" .. SizeMath.fnv1a_32_lines(lines))
    write_file(env.instance_stats_path, table.concat(lines, "\n") .. "\n")
end

-- -------------------------------------------------------------------------
-- AUDIT-02: a config READ ERROR must never be treated as an absent file.
-- -------------------------------------------------------------------------
do
    -- (a) Confirmed absence is normal: defaults apply, no config error, mod usable.
    local env_cfg_absent = setup_mock_env({ skip_config_write = true })
    assert_true(not logs_contain(env_cfg_absent, "config_unreadable"),
        "AUDIT-02: a confirmed absent config.lua is not an error")
    assert_true(not logs_contain(env_cfg_absent, "config load/reload rejected"),
        "AUDIT-02: an absent config.lua applies built-in defaults")
    env_cfg_absent.restore_loadlib()

    -- (b) Present but unreadable at FIRST load: fail closed, never enable defaults.
    local env_cfg_denied = setup_mock_env({ io_fail_config = { "Permission denied", 13 } })
    env_cfg_denied.step_loop(3)
    assert_true(logs_contain(env_cfg_denied, "config_unreadable"),
        "AUDIT-02: an access error is reported as config_unreadable, not as an absent file")
    assert_true(logs_contain(env_cfg_denied, "config load/reload rejected"),
        "AUDIT-02: a present but unreadable config at first load keeps the mod OFF")
    assert_eq(env_cfg_denied.native_mock.config_gen, 0,
        "AUDIT-02: the unreadable config did not arm the native side with defaults")
    env_cfg_denied.restore_loadlib()

    -- (c) Read error on RELOAD keeps the last valid configuration.
    local env_cfg_reload = setup_mock_env({ config_lua = 'return { enabled = false }\n' })
    env_cfg_reload.step_loop(3)
    env_cfg_reload.set_io_fail(env_cfg_reload.config_lua_path, "Permission denied", 13)
    env_cfg_reload.reload_config('return { enabled = true }\n')
    env_cfg_reload.step_loop(2)
    assert_true(logs_contain(env_cfg_reload, "keeping the last valid settings"),
        "AUDIT-02: a failed reload keeps the last valid configuration")
    assert_true(not logs_contain(env_cfg_reload, "scoring=active"),
        "AUDIT-02: a failed reload never silently re-enables the mod")
    env_cfg_reload.clear_io_fail(env_cfg_reload.config_lua_path)
    env_cfg_reload.restore_loadlib()

    -- (d) Sharing violation and recovery: same fail-closed rule, and a later
    -- successful reload applies the new file again.
    local env_cfg_share = setup_mock_env({ config_lua = 'return { enabled = false }\n' })
    env_cfg_share.step_loop(3)
    env_cfg_share.set_io_fail(env_cfg_share.config_lua_path,
        "The process cannot access the file because it is being used by another process.", 32)
    env_cfg_share.reload_config('return { enabled = true }\n')
    env_cfg_share.step_loop(2)
    assert_true(logs_contain(env_cfg_share, "config_unreadable"),
        "AUDIT-02: a sharing violation is reported as config_unreadable")
    assert_true(logs_contain(env_cfg_share, "keeping the last valid settings"),
        "AUDIT-02: a sharing violation keeps the last valid configuration")
    env_cfg_share.clear_io_fail(env_cfg_share.config_lua_path)
    env_cfg_share.reload_config('return { enabled = false, min_points = 3 }\n')
    env_cfg_share.step_loop(2)
    assert_true(logs_contain(env_cfg_share, "config reloaded"),
        "AUDIT-02: the configuration reloads normally once the sharing violation is gone")
    env_cfg_share.restore_loadlib()
end

-- -------------------------------------------------------------------------
-- AUDIT-01: a lost multipliers acknowledgement must be retried, and returning
-- to the previously acknowledged roster must recover before the stale timer.
-- -------------------------------------------------------------------------
do
    local env_m1 = setup_mock_env({ mock_native = true })
    assert_true(env_m1.step_until(function() return env_m1.native_mock.enabled == 1 end, 90),
        "AUDIT-01: baseline native enabled=1 acknowledgement")
    local acked_gen_a = env_m1.native_mock.mult_gen
    local original_pawn2_class = env_m1.pawn2.GetClass

    -- Roster B: change ps2's size, and make every acknowledgement unreadable so the
    -- native side accepts B while Lua never learns about it.
    local cls17 = make_obj(0x5B000100)
    function cls17:GetFullName() return "BlueprintGeneratedClass /Game/Cube_1point7.Cube_1point7_C" end
    env_m1.pawn2.GetClass = function() return cls17 end
    env_m1.native_mock.drop_stats_writes = 200
    assert_true(env_m1.step_until(function()
        return (env_m1.native_mock.last_mult_body or ""):find("1.7000", 1, true) ~= nil
    end, 80), "AUDIT-01: roster B reached the native IPC file")
    local gen_b = env_m1.native_mock.mult_gen
    assert_true(gen_b > acked_gen_a,
        "AUDIT-01: the native side accepted roster B even though the reply was lost")

    -- Return to roster A (same content as the last ACKNOWLEDGED payload) while the
    -- generation for B is still unresolved.
    env_m1.pawn2.GetClass = original_pawn2_class
    env_m1.native_mock.drop_stats_writes = 0
    local recovered_a = env_m1.step_until(function()
        return ((env_m1.native_mock.last_mult_body or ""):find("1.5000", 1, true) ~= nil)
            and env_m1.native_mock.last_cmd_status == "ok"
    end, 80)
    assert_true(recovered_a,
        "AUDIT-01: returning to roster A is re-sent and acknowledged (no permanent loss)")
    assert_true(not logs_contain(env_m1, "native_multipliers_stale"),
        "AUDIT-01: recovery happens before the stale timer disarms the hook")
    assert_true(env_m1.native_mock.sync_mult_calls >= 3,
        "AUDIT-01: the content signature does not suppress the needed retry")
    env_m1.restore_loadlib()
end

-- -------------------------------------------------------------------------
-- AUDIT-03: a quick disable -> enable with a lost reply must not leave the
-- native side disabled; the fresh enabled payload must be sent and confirmed.
-- -------------------------------------------------------------------------
do
    local env_m3 = setup_mock_env({ mock_native = true })
    assert_true(env_m3.step_until(function() return env_m3.native_mock.enabled == 1 end, 90),
        "AUDIT-03: baseline native enabled=1 acknowledgement")
    local configure_before = env_m3.native_mock.configure_calls

    -- Disable: the native side applies enabled=0 but the reply is unreadable.
    env_m3.native_mock.drop_stats_writes = 1
    env_m3.console_cmds["sizescore"]("sizescore toggle", { "toggle" }, nil)
    env_m3.step_loop(2)
    assert_eq(env_m3.native_mock.enabled, 0, "AUDIT-03: the native side applied the disable")

    -- Re-enable immediately: the outcome of the disable is UNKNOWN, so a fresh
    -- enabled=1 payload must be sent rather than deduplicated away.
    env_m3.console_cmds["sizescore"]("sizescore toggle", { "toggle" }, nil)
    local resumed = env_m3.step_until(function() return env_m3.native_mock.enabled == 1 end, 80)
    assert_true(resumed,
        "AUDIT-03: a quick re-enable after a lost acknowledgement restores enabled=1")
    assert_true(env_m3.native_mock.configure_calls >= configure_before + 2,
        "AUDIT-03: the fresh enabled payload is not swallowed by the content signature")
    assert_true(not logs_contain(env_m3, "config_gen_stale"),
        "AUDIT-03: the re-enable did not reuse an already-accepted generation")
    env_m3.restore_loadlib()
end

-- -------------------------------------------------------------------------
-- AUDIT-04: a config change after a lost acknowledgement must recover at a
-- generation HIGHER than the one the native side may already have accepted.
-- -------------------------------------------------------------------------
do
    local env_m4 = setup_mock_env({ mock_native = true })
    assert_true(env_m4.step_until(function() return env_m4.native_mock.enabled == 1 end, 90),
        "AUDIT-04: baseline native enabled=1 acknowledgement")
    local gen0 = env_m4.native_mock.config_gen

    -- First change: native accepts it, reply lost.
    env_m4.native_mock.drop_stats_writes = 200
    env_m4.reload_config('return { rounding = "floor" }\n')
    env_m4.step_loop(3)
    local gen_n = env_m4.native_mock.config_gen
    assert_true(gen_n > gen0, "AUDIT-04: the first changed config reached the native side")

    -- Second change while the first reply is still unknown: different content must
    -- never reuse generation N.
    env_m4.reload_config('return { rounding = "ceil" }\n')
    env_m4.step_loop(3)
    env_m4.native_mock.drop_stats_writes = 0
    local recovered4 = env_m4.step_until(function()
        local body = read_file(env_m4.config_path) or ""
        return env_m4.native_mock.last_cmd_status == "ok"
            and body:find("rounding=ceil", 1, true) ~= nil
            and env_m4.native_mock.config_gen > gen_n
    end, 90)
    assert_true(recovered4,
        "AUDIT-04: a config change after a lost ack recovers at a higher generation")
    assert_true(not logs_contain(env_m4, "config_gen_stale"),
        "AUDIT-04: the recovery never reuses the already-accepted generation")
    env_m4.restore_loadlib()
end

-- -------------------------------------------------------------------------
-- AUDIT-07: CmdWriteStats that produces no new stats_seq is NOT a lease
-- refresh; the effective state must go inactive after the bounded lifetime.
-- -------------------------------------------------------------------------
do
    local env_m7 = setup_mock_env({ mock_native = true })
    assert_true(env_m7.step_until(function() return env_m7.native_mock.enabled == 1 end, 90),
        "AUDIT-07: baseline native enabled=1 acknowledgement")
    env_m7.native_mock.fail_write_stats = true
    env_m7.step_loop(45)
    local st7 = read_file(env_m7.status_path) or ""
    assert_true(st7:find("active=0", 1, true) ~= nil,
        "AUDIT-07: a stats write without a new stats_seq is not accepted as a lease refresh")
    env_m7.native_mock.fail_write_stats = false
    local resumed7 = env_m7.step_until(function()
        return (read_file(env_m7.status_path) or ""):find("active=1", 1, true) ~= nil
    end, 90)
    assert_true(resumed7, "AUDIT-07: effective state recovers after stats writes resume")
    env_m7.restore_loadlib()
end

-- -------------------------------------------------------------------------
-- AUDIT-08: the background health path must apply the SAME freshness rule; a
-- stale stats_seq may not re-apply latches, and LastStatsSeq never decreases.
-- -------------------------------------------------------------------------
do
    local env_m8 = setup_mock_env({ mock_native = true })
    assert_true(env_m8.step_until(function() return env_m8.native_mock.enabled == 1 end, 90),
        "AUDIT-08: baseline native enabled=1 acknowledgement")
    -- Freeze the native writer so the crafted snapshots are the only source.
    env_m8.native_mock.fail_write_stats = true
    local base_seq = env_m8.native_mock.stats_seq + 100

    -- Fresh latch: a restart_required=1 snapshot at a HIGHER seq must disarm.
    write_stats_snapshot(env_m8, base_seq, { restart_required = 1, restart_kind = "abi", abi_ok = 0 })
    local disarmed = env_m8.step_until(function()
        return logs_contain(env_m8, "Native pre-hook unavailable")
    end, 30)
    assert_true(disarmed, "AUDIT-08: a fresh snapshot (higher stats_seq) is absorbed")

    -- Stale snapshot: the same latch at a LOWER seq must be ignored entirely.
    local env_m8b = setup_mock_env({ mock_native = true })
    assert_true(env_m8b.step_until(function() return env_m8b.native_mock.enabled == 1 end, 90),
        "AUDIT-08: second environment armed")
    env_m8b.native_mock.fail_write_stats = true
    local seq_hi = env_m8b.native_mock.stats_seq + 200
    write_stats_snapshot(env_m8b, seq_hi, {})
    env_m8b.step_loop(4)
    local disarmed_stale = false
    write_stats_snapshot(env_m8b, seq_hi - 50,
        { restart_required = 1, restart_kind = "abi", abi_ok = 0 })
    env_m8b.step_loop(12)
    disarmed_stale = logs_contain(env_m8b, "Native pre-hook unavailable")
    assert_true(not disarmed_stale,
        "AUDIT-08: a stale (lower stats_seq) snapshot cannot apply a latch")
    env_m8b.restore_loadlib()
    env_m8.restore_loadlib()
end

-- -------------------------------------------------------------------------
-- AUDIT-09: in mode 3 a change of ONLY PlayerState.CurrentBodyClass must update
-- the multiplier on the next sync, not after the periodic full scan.
-- -------------------------------------------------------------------------
do
    local env_m9 = setup_mock_env({ mock_native = true })
    env_m9.gs.GameMode = 3
    local hunter_cls9 = make_obj(0x5C000100)
    function hunter_cls9:GetFullName()
        return "BlueprintGeneratedClass /Game/BP_FirstPersonCharacter_cLeon_Character_Hunter.BP_FirstPersonCharacter_cLeon_Character_Hunter_C"
    end
    env_m9.pawn1.GetClass = function() return hunter_cls9 end
    local body14 = make_obj(0x5C000200)
    function body14:GetFullName() return "BlueprintGeneratedClass /Game/Cube_1point4.Cube_1point4_C" end
    env_m9.ps1.CurrentBodyClass = body14
    assert_true(env_m9.step_until(function()
        return (read_file(env_m9.multipliers_path) or ""):find("1.4000", 1, true) ~= nil
    end, 90), "AUDIT-09: the mode-3 detached body size reaches the native roster")

    local body17 = make_obj(0x5C000300)
    function body17:GetFullName() return "BlueprintGeneratedClass /Game/Cube_1point7.Cube_1point7_C" end
    env_m9.ps1.CurrentBodyClass = body17
    local updated_fast = env_m9.step_until(function()
        return (read_file(env_m9.multipliers_path) or ""):find("1.7000", 1, true) ~= nil
    end, 2)
    assert_true(updated_fast,
        "AUDIT-09: changing only CurrentBodyClass updates the roster signature immediately")
    env_m9.restore_loadlib()
end

-- -------------------------------------------------------------------------
-- AUDIT-10: a transiently unreadable PlayerState must not publish a partial
-- authoritative roster; a genuinely departed player is still removed.
-- -------------------------------------------------------------------------
do
    local env_m10 = setup_mock_env({ mock_native = true })
    env_m10.step_loop(6)
    local good_ps2_getaddress = env_m10.ps2.GetAddress
    env_m10.ps2.GetAddress = function() error("simulated transient address failure") end
    env_m10.step_loop(1)
    local body10 = read_file(env_m10.multipliers_path) or ""
    local rows10 = 0
    for _ in body10:gmatch("\nps=") do rows10 = rows10 + 1 end
    if body10:sub(1, 3) == "ps=" then rows10 = rows10 + 1 end
    assert_true(rows10 ~= 1,
        "AUDIT-10: a transient PlayerState failure never publishes a one-row partial roster")
    assert_true(env_m10.step_until(function()
        return (read_file(env_m10.status_path) or ""):find("roster_unreadable", 1, true) ~= nil
    end, 8), "AUDIT-10: the transient failure is reported as roster_unreadable")
    env_m10.ps2.GetAddress = good_ps2_getaddress
    assert_true(env_m10.step_until(function()
        local s = read_file(env_m10.status_path) or ""
        return s:find("roster_unreadable", 1, true) == nil and s:find("active=1", 1, true) ~= nil
    end, 60), "AUDIT-10: the roster recovers without a restart")
    env_m10.restore_loadlib()
end

-- -------------------------------------------------------------------------
-- AUDIT-11: a throwing PlayerArray PROPERTY getter must stay inside the
-- protected read and surface as a recoverable unreadable roster.
-- -------------------------------------------------------------------------
do
    local env_m11 = setup_mock_env({ mock_native = true })
    env_m11.step_loop(6)
    local good_array11 = env_m11.gs.PlayerArray
    env_m11.gs.PlayerArray = nil
    setmetatable(env_m11.gs, {
        __index = function(_, key)
            if key == "PlayerArray" then error("simulated throwing PlayerArray getter") end
            return nil
        end,
    })
    env_m11.step_loop(4)
    assert_true(not logs_contain(env_m11, "internal_error"),
        "AUDIT-11: a throwing getter is not escalated to internal_error")
    assert_true(env_m11.step_until(function()
        return (read_file(env_m11.status_path) or ""):find("roster_unreadable", 1, true) ~= nil
    end, 10), "AUDIT-11: the throwing getter becomes a recoverable roster_unreadable")
    setmetatable(env_m11.gs, nil)
    env_m11.gs.PlayerArray = good_array11
    assert_true(env_m11.step_until(function()
        return (read_file(env_m11.status_path) or ""):find("roster_unreadable", 1, true) == nil
    end, 60), "AUDIT-11: recovery after the getter stops throwing (no restart)")
    env_m11.restore_loadlib()
end

-- -------------------------------------------------------------------------
-- AUDIT-12: a failed/partial variation traversal must not erase the last known
-- good size map; a new GameState clears it.
-- -------------------------------------------------------------------------
do
    local env_m12 = setup_mock_env({ mock_native = true })
    local var_cls = make_obj(0x5D000100)
    function var_cls:GetFullName() return "BlueprintGeneratedClass /Game/Cube_1point5.Cube_1point5_C" end
    local var_txt = make_obj(0x5D000200)
    function var_txt:ToString() return "1.5" end
    local function complete_variation(addr)
        local item = make_obj(addr)
        item.Class_2_122E65BB4F4033C2254DE1B1CBBC67DA = var_cls
        item.ShowText_5_121F4DEB4CBC58F3C3591CA00A436D2B = var_txt
        return item
    end
    local function broken_variation(addr)
        local item = make_obj(addr)
        setmetatable(item, {
            __index = function(_, key)
                if key == "Class_2_122E65BB4F4033C2254DE1B1CBBC67DA" then
                    error("simulated partial traversal")
                end
                return nil
            end,
        })
        return item
    end

    env_m12.gs.SurvivorVariations = make_array({ complete_variation(0x5D000300) })
    assert_true(env_m12.step_until(function()
        return (read_file(env_m12.status_path) or ""):find("variables_indexed=1", 1, true) ~= nil
    end, 24), "AUDIT-12: a complete traversal publishes variables_indexed=1")

    env_m12.gs.SurvivorVariations = make_array({ broken_variation(0x5D000400) })
    env_m12.step_loop(8)
    local st12 = read_file(env_m12.status_path) or ""
    assert_true(st12:find("variables_indexed=1", 1, true) ~= nil,
        "AUDIT-12: a partial traversal does not erase the last known-good size map")
    assert_true(logs_contain(env_m12, "indexing failed partially"),
        "AUDIT-12: the partial traversal is reported explicitly")

    env_m12.gs.SurvivorVariations = make_array({})
    env_m12.step_loop(4)
    assert_true((read_file(env_m12.status_path) or ""):find("variables_indexed=1", 1, true) ~= nil,
        "AUDIT-12: a transiently empty traversal keeps the recent snapshot")
    env_m12.step_loop(70)
    assert_true((read_file(env_m12.status_path) or ""):find("variables_indexed=0", 1, true) ~= nil,
        "AUDIT-12: a genuinely empty GameState is accepted after the bounded grace interval")
    env_m12.restore_loadlib()
end

-- -------------------------------------------------------------------------
-- AUDIT-19: logs and the console toggle report switch / policy / effective
-- scoring separately; "enabled" never implies scoring is active.
-- -------------------------------------------------------------------------
do
    local env_m19 = setup_mock_env({ mock_native = true, config_lua = 'return { enabled = false }\n' })
    env_m19.step_loop(4)
    local logs_before19 = #env_m19.logs
    env_m19.console_cmds["sizescore"]("sizescore toggle", { "toggle" }, nil)
    env_m19.console_cmds["sizescore"]("sizescore toggle", { "toggle" }, nil)
    env_m19.step_loop(3)
    local toggle_text = table.concat(env_m19.logs, "\n")
    local tail19 = {}
    for i = logs_before19 + 1, #env_m19.logs do tail19[#tail19 + 1] = tostring(env_m19.logs[i]) end
    local tail_text = table.concat(tail19, "\n")
    assert_true(tail_text:find("switch=on", 1, true) ~= nil,
        "AUDIT-19: the toggle reply reports the requested switch position")
    assert_true(tail_text:find("scoring=inactive", 1, true) ~= nil,
        "AUDIT-19: the reply states that scoring is inactive when the config disables it")
    assert_true(tail_text:find("disabled_by_config", 1, true) ~= nil,
        "AUDIT-19: the final block reason is included in the reply")
    assert_true(toggle_text:find("Scoring state: switch=on", 1, true) ~= nil,
        "AUDIT-19: the authoritative scoring-state line is logged separately")
    assert_true(not tail_text:find("scoring=active", 1, true),
        "AUDIT-19: no response claims active scoring from the toggle flag alone")
    env_m19.restore_loadlib()
end

-- -------------------------------------------------------------------------
-- AUDIT-14: the degraded fallback mirrors the native frame validation.
-- -------------------------------------------------------------------------
do
    local mismatched_ps = { get = function() return make_array({ env_deg.ps1 }) end }
    local longer_pts = { get = function() return make_array({ 45, 90 }) end }
    local shorter_ps = { get = function() return make_array({ env_deg.ps1, env_deg.ps2 }) end }
    local single_pts = { get = function() return make_array({ 45 }) end }
    env_deg.look_map[env_deg.ps1._addr] = 45
    deg_cb(nil, mismatched_ps, longer_pts)
    assert_eq(env_deg.look_map[env_deg.ps1._addr], 45,
        "AUDIT-14: 1/2 array lengths are rejected atomically (no prefix write)")
    deg_cb(nil, shorter_ps, single_pts)
    assert_eq(env_deg.look_map[env_deg.ps1._addr], 45,
        "AUDIT-14: 2/1 array lengths are rejected atomically (no prefix write)")
    local big_ps, big_pts = {}, {}
    for i = 1, 1025 do
        big_ps[i] = env_deg.ps1
        big_pts[i] = 45
    end
    env_deg.look_map[env_deg.ps1._addr] = 45
    deg_cb(nil, { get = function() return make_array(big_ps) end },
        { get = function() return make_array(big_pts) end })
    assert_eq(env_deg.look_map[env_deg.ps1._addr], 45,
        "AUDIT-14: 1025/1025 is rejected (native 1024-entry cap)")
end

orig_print(string.format("MainIntegration checks=%d failures=%d", checks, failures))
if failures > 0 then os.exit(1) end
