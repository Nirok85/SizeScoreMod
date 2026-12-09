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

-- Crash trail (diagnostics): keep the previous session's last stage marker. UE4SS truncates
-- UE4SS.log on every launch, so after a hard crash the mod's own trail is the only evidence
-- of where the crashed process was. Preserved as runtime\trail.prev.txt on the next start.
pcall(function()
    local cur = MOD_ROOT .. "\\runtime\\trail.txt"
    local prev = MOD_ROOT .. "\\runtime\\trail.prev.txt"
    local f = io.open(cur, "rb")
    if f then
        f:close()
        os.remove(prev)
        os.rename(cur, prev)
    end
end)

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

-- L5: truncate a UTF-8 string to at most max_bytes bytes without splitting a
-- multi-byte code point (a broken tail would corrupt the native IPC label/hash).
local function utf8_safe_truncate(s, max_bytes)
    if #s <= max_bytes then return s end
    local pos = 1
    while pos <= #s do
        local b = s:byte(pos)
        local need = 1
        if b >= 0xF0 then
            need = 4
        elseif b >= 0xE0 then
            need = 3
        elseif b >= 0xC0 then
            need = 2
        elseif b >= 0x80 then
            -- Unexpected continuation byte (invalid UTF-8): stop before it.
            return s:sub(1, pos - 1)
        end
        if pos + need - 1 > max_bytes then
            return s:sub(1, pos - 1)
        end
        pos = pos + need
    end
    return s:sub(1, pos - 1)
end

-- L5: strip ALL control characters (< 0x20 and 0x7F) plus the IPC line separator
-- '|', then truncate to 36 bytes without breaking UTF-8.
local function sanitize_label(s)
    s = tostring(s or "")
    local out = {}
    for i = 1, #s do
        local b = s:byte(i)
        if b < 0x20 or b == 0x7F or b == 0x7C then
            out[#out + 1] = " "
        else
            out[#out + 1] = string.char(b)
        end
    end
    s = table.concat(out):gsub(" +", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if #s > 36 then s = utf8_safe_truncate(s, 36) end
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
local STATUS_WRITE_INTERVAL_TICKS = 8       -- M16: ~2 s at the 250 ms loop interval
local HOOK_NEVER_MATCHED_TICKS = 120        -- M10: 30 s at the 250 ms loop interval
local MULT_HYSTERESIS_RATIO = 0.05          -- M4: ignore <= 5% multiplier jitter (crouch)
local NATIVE_WRITE_FAIL_DISARM_COUNT = 3    -- H1: consecutive IPC write failures before latching OFF
local ACK_BACKOFF_SCHEDULE = { 1, 2, 4, 8, 16 } -- M5: bounded retry backoff in ticks

-- Runtime State
local State = {
    RuntimeEnabled = true,
    Native = {
        Loaded = false,
        AbiOk = false,
        AbiStatus = "uninitialized",
        RestartRequired = false,
        RestartKind = "none",        -- M6/M10: "abi" | "data" | "none"
        HealthKnown = false,         -- M15: at least one fresh native health snapshot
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
        Reenable = nil,              -- M6: resets a data-only latch without restart
        WarnCount = 0,               -- M6/M10 native diagnostics
        LastWarnStatus = "",
        TargetMatches = 0,
        TargetSkips = 0,
        ParamSizes = "",
        WriteFailStreak = 0,         -- H1: consecutive IPC write failures
        WriteFailDisarmed = false,   -- H1: CmdDisable already latched due to write failures
        LastPushedEnabled = nil,     -- H1: last successfully acked "enabled" value
        SyncFailCount = 0,           -- M5: consecutive native ack failures
        LastSyncStatus = "",         -- M5: last ack failure status
        SyncFailWarned = false,
        AckBackoffUntil = 0,         -- M5: SyncTick before which retries are suppressed
        ReenableAttempts = 0,        -- M6: bounded CmdReenable attempts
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
    FallbackMultByPS = {},   -- L10: last degraded multiplier per player (carry reset)
    MultMemory = {},         -- M4: last applied multiplier per player (jitter hysteresis)
    RoundToken = 1,
    LastWorldAddr = nil,
    -- Body-change hardening: after the roster (PlayerState/pawn addresses) moves, the old
    -- pawn may be mid-destroy and a replicated pawn may be assembled in pieces. Never touch
    -- pawn properties during a short settle window; the game respawns the pawn on body select.
    RosterSettleUntil = 0,
    PendingRosterScan = false,
    -- Multi-instance / client safety: non-authority clients must never write the shared
    -- runtime IPC files, otherwise a second game instance would overwrite the host's config.
    HasAuthority = false,
    -- Crash trail: stage markers preserved across a process crash (runtime\trail.prev.txt).
    TrailStage = "init",
    TrailLastStage = "",
    TrailLastWriteTick = -100,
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
    -- M3: the net mode is not reflected to Lua by this game build, so the offline
    -- branch also requires a STABLE absence of the session in a world where an
    -- online session was never observed.
    SawSession = false,
    NoSessionStreak = 0,
    SyncTick = 0,
    LastAbiPollTick = -100,
    WriteWarned = false,
    SyncErrorWarned = false,
    SyncQueued = false,      -- H3: prevent queued GameThread callbacks accumulating
    LoopErrorCount = 0,      -- H3: consecutive refresh-loop failures
    LoggedOnce = {},         -- H3/L28: throttled log messages
    HookNeverMatchedSince = nil, -- M10
    HookNeverMatched = false,
    HookNeverMatchedWarned = false,
    Status = { Seq = 0, LastWriteTick = -100 }, -- M16: runtime\status.txt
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

-- H3/L28: log one line per unique key for the whole session (throttled).
local function log_once(key, msg)
    if State.LoggedOnce[key] then return end
    State.LoggedOnce[key] = true
    log(msg)
end

-- M16: make a value safe for a single "key=value" status.txt line.
local function sanitize_status_value(v)
    v = tostring(v or "")
    v = v:gsub("[%c]", " "):gsub("|", "/")
    if #v > 160 then v = v:sub(1, 160) end
    return v
end

-- M6/M10: normalize the native restart_kind field ("abi" | "data" | "none").
local function normalize_restart_kind(kind)
    if kind == "abi" or kind == "data" or kind == "none" then return kind end
    return "none"
end

local function read_phase_and_mode(gs)
    local phase, mode = -1, -1
    if is_valid(gs) then
        pcall(function() phase = gs.MainGamePhase end)
        pcall(function() mode = gs.GameMode end)
    end
    if type(phase) ~= "number" then phase = -1 end
    if type(mode) ~= "number" then mode = -1 end
    return phase, mode
end

local function current_mode_label()
    if State.Native.Loaded then return "native-prehook" end
    if State.DegradedMode then return "degraded-posthook" end
    return "disabled-no-native"
end

-- M3: normalize an ENetMode value from a number, enum userdata or string.
local function normalize_net_mode(raw)
    if type(raw) == "number" then return math.floor(raw) end
    if type(raw) == "string" then
        local low = raw:lower()
        if low:find("standalone", 1, true) then return 0 end
        if low:find("listen", 1, true) then return 1 end
        if low:find("client", 1, true) then return 2 end
        if low:find("dedicated", 1, true) then return 3 end
        local n = tonumber(raw)
        if n ~= nil then return math.floor(n) end
        return nil
    end
    if raw == nil then return nil end
    if type(raw) == "table" or type(raw) == "userdata" then
        local cands = {}
        pcall(function() cands[#cands + 1] = raw.Value end)
        pcall(function() cands[#cands + 1] = raw:get() end)
        for _, c in ipairs(cands) do
            if type(c) == "number" then return math.floor(c) end
            if type(c) == "string" then
                local n = normalize_net_mode(c)
                if n ~= nil then return n end
            end
            if type(c) == "table" or type(c) == "userdata" then
                local v = nil
                pcall(function() v = c.Value end)
                if type(v) == "number" then return math.floor(v) end
            end
        end
    end
    return nil
end

-- M3: read the live net mode (NM_Standalone == 0) from GameState, then PC.
local function read_net_mode(gs, pc)
    local function extract(obj)
        if not is_valid(obj) then return nil end
        local raw, got = nil, false
        pcall(function()
            if type(obj.GetNetMode) == "function" then
                raw, got = obj:GetNetMode(), true
            else
                raw, got = obj.NetMode, true
            end
        end)
        if not got then return nil end
        return normalize_net_mode(raw)
    end
    local nm = extract(gs)
    if nm == nil then nm = extract(pc) end
    return nm
end

-- M4: keep the previously applied multiplier for a player unless the newly
-- computed one differs by more than 5%. The game's dynamic size/crouch lives on
-- BodyCapsule, so capsule half-height jitter must not flip the multiplier
-- mid-round. State.MultMemory is reset on world change and round start.
local function apply_mult_hysteresis(ps_hex, new_mult)
    if not ps_hex then return new_mult end
    local prev = State.MultMemory[ps_hex]
    if type(prev) == "number" and prev > 0
        and math.abs(new_mult - prev) <= MULT_HYSTERESIS_RATIO * prev then
        return prev
    end
    State.MultMemory[ps_hex] = new_mult
    return new_mult
end

-- L28: reject stats ack files written by another game instance.
local function stats_identity_ok(st)
    local id = State.Native.InstanceId
    if type(id) ~= "string" or id == "" then
        return true -- instance id not known yet (initial startup read)
    end
    local file_id = st and st.instance_id
    if type(file_id) ~= "string" or file_id == "" then
        return false
    end
    return file_id:lower() == id:lower()
end

-- M6/M10/M15: absorb validated native diagnostics from stats.txt.
local function absorb_native_stats(st, mark_health)
    if not st then return end
    local seq = tonumber(st.stats_seq)
    if seq ~= nil then State.Native.LastStatsSeq = seq end
    State.Native.RestartKind = normalize_restart_kind(st.restart_kind)
    State.Native.WarnCount = tonumber(st.warn_count) or State.Native.WarnCount or 0
    State.Native.LastWarnStatus = tostring(st.last_warn_status or State.Native.LastWarnStatus or "")
    State.Native.TargetMatches = tonumber(st.target_matches) or State.Native.TargetMatches or 0
    State.Native.TargetSkips = tonumber(st.target_skips) or State.Native.TargetSkips or 0
    State.Native.ParamSizes = tostring(st.param_sizes or State.Native.ParamSizes or "")
    State.Native.AbiOk = (st.abi_ok == "1")
    if mark_health then State.Native.HealthKnown = true end
end

-- M9: the native side rejected our IPC file because its instance_id belongs to
-- another game process. Treat as OFF (fail closed) but do NOT latch restart.
local function handle_foreign_instance_status(st)
    if not st or st.last_cmd_status ~= "foreign_config_instance" then return false end
    State.FallbackDisabledReason = "foreign_instance_config"
    log_once("foreign_instance_config",
        "WARNING: Native side rejected IPC files as belonging to another game instance (last_cmd_status=foreign_config_instance); scaling OFF (reason=foreign_instance_config).")
    return true
end

-- M6: a data-only native latch (restart_kind=data) is recoverable in-process via
-- CmdReenable; an ABI latch still requires a game restart.
local function try_data_reenable()
    if State.Native.RestartKind ~= "data" then return false end
    if not State.Native.Reenable then return false end
    if State.Native.ReenableAttempts >= 3 then return false end
    State.Native.ReenableAttempts = State.Native.ReenableAttempts + 1
    local ok, err = pcall(State.Native.Reenable)
    if not ok then
        log_once("reenable_error", "WARNING: Native CmdReenable failed (" .. tostring(err) .. ").")
        return false
    end
    State.Native.RestartRequired = false
    log("Native data-only latch reset via CmdReenable; retrying native sync (attempt " .. tostring(State.Native.ReenableAttempts) .. ").")
    return true
end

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
    -- L28: an ack must contain BOTH stats_seq and checksum; a legacy/foreign
    -- stats.txt without them is otherwise indistinguishable from a fresh ack.
    if type(res.stats_seq) ~= "string" or res.stats_seq == ""
        or type(res.checksum) ~= "string" or res.checksum == "" then
        return nil, "missing_seq_or_checksum"
    end
    if SizeMath.fnv1a_32_lines(data_lines) ~= res.checksum then
        return nil, "checksum_mismatch"
    end
    return res, nil
end

-- M6: if the native side reports a data-only latch (restart_kind=data), try the
-- in-process CmdReenable and return a refreshed snapshot. ABI latches are left
-- alone (they genuinely need a game restart).
local function refresh_after_data_reenable(st)
    if not st or State.Native.RestartKind ~= "data" then return st end
    if not try_data_reenable() then return st end
    if not pcall(State.Native.WriteStats) then return st end
    local st2 = read_native_stats_status()
    if st2 and stats_identity_ok(st2) then
        absorb_native_stats(st2, true)
        return st2
    end
    return st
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

-- M16: console-free diagnostics. Written atomically (via write_text_file: tmp +
-- rename with a .bak fallback) at most every ~2 s and on forced sync.
-- Required "key=value" schema (ASCII keys, sanitized values, one per line):
--   seq, mode, allowed, reason, phase, game_mode, players, active, native_hook,
--   abi_ok, restart_kind, target_matches, sync_fail_count, hiders,
--   hider=<ps_hex>|size=<%.2f>|mult=<%.2f>  (zero or more)
-- M5/M10 additionally append last_sync_status=... and hook_never_matched=0|1.
local function write_status_file(phase, mode, players, allowed, active, reason)
    local lines = {}
    local function add(k, v)
        lines[#lines + 1] = k .. "=" .. sanitize_status_value(v)
    end
    State.Status.Seq = (State.Status.Seq or 0) + 1
    add("seq", State.Status.Seq)
    add("mode", current_mode_label())
    add("allowed", allowed and "1" or "0")
    add("reason", reason or "")
    add("phase", phase)
    add("game_mode", mode)
    add("players", players)
    add("active", active and "1" or "0")
    add("native_hook", State.Native.Loaded and "1" or "0")
    add("abi_ok", State.Native.AbiOk and "1" or "0")
    add("restart_kind", normalize_restart_kind(State.Native.RestartKind))
    add("target_matches", State.Native.TargetMatches or 0)
    add("sync_fail_count", State.Native.SyncFailCount or 0)
    local hider_keys = {}
    for ps_hex, info in pairs(State.LastSizeByPS) do
        if info and type(info.size) == "number" and type(info.mult) == "number" then
            hider_keys[#hider_keys + 1] = ps_hex
        end
    end
    table.sort(hider_keys)
    add("hiders", #hider_keys)
    for _, ps_hex in ipairs(hider_keys) do
        local info = State.LastSizeByPS[ps_hex]
        lines[#lines + 1] = string.format("hider=%s|size=%.2f|mult=%.2f", tostring(ps_hex), info.size, info.mult)
    end
    add("last_sync_status", State.Native.LastSyncStatus ~= "" and State.Native.LastSyncStatus or "unknown")
    add("hook_never_matched", State.HookNeverMatched and "1" or "0")
    State.Status.LastWriteTick = State.SyncTick
    write_text_file(MOD_ROOT .. "\\runtime\\status.txt", table.concat(lines, "\n") .. "\n")
end

-- Crash trail writer: a tiny file rewritten on stage changes and every few ticks, so after a
-- crash the next launch can tell which stage the previous process was executing.
local TRAIL_WRITE_INTERVAL_TICKS = 4
local function write_trail(force)
    if not force
        and State.TrailStage == State.TrailLastStage
        and (State.SyncTick - (State.TrailLastWriteTick or -100)) < TRAIL_WRITE_INTERVAL_TICKS then
        return
    end
    State.TrailLastWriteTick = State.SyncTick
    State.TrailLastStage = State.TrailStage
    local players = 0
    for _ in pairs(State.LastSizeByPS) do players = players + 1 end
    local lines = {
        "instance_id=" .. tostring(State.Native.InstanceId or ""),
        "tick=" .. tostring(State.SyncTick),
        "stage=" .. tostring(State.TrailStage),
        "phase=" .. tostring(State.LastMainPhase),
        "players=" .. tostring(players),
        "policy=" .. tostring(State.PolicyReason),
        "native=" .. tostring(State.Native.Loaded and "1" or "0"),
        "restart_kind=" .. tostring(State.Native.RestartKind or "none"),
    }
    write_text_file(MOD_ROOT .. "\\runtime\\trail.txt", table.concat(lines, "\n") .. "\n")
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
    -- M6: optional export used to clear a data-only latch without a game restart.
    local reenable_fn = package.loadlib(dll_path, "CmdReenable")
    if reenable_fn then
        State.Native.Reenable = reenable_fn
    end

    if not ok_syms then
        handle_native_unavailable("missing_exports")
        return false
    end

    -- L27: keep the previous run's stats.txt as stats.txt.prev and restore it if
    -- hook/stats initialisation fails (previously it was deleted outright, losing
    -- the last session's diagnostics and making the failure look like corruption).
    local stats_path = MOD_ROOT .. "\\runtime\\stats.txt"
    local prev_stats_path = stats_path .. ".prev"
    local prev_st = read_native_stats_status()
    local prev_seq = (prev_st and tonumber(prev_st.stats_seq)) or State.Native.LastStatsSeq or 0
    os.remove(prev_stats_path)
    local prev_renamed = (os.rename(stats_path, prev_stats_path) == true)
    local function restore_prev_stats()
        if not prev_renamed then return end
        os.remove(stats_path)
        if os.rename(prev_stats_path, stats_path) ~= true then
            dlog("Failed to restore previous stats.txt from stats.txt.prev")
        end
    end
    local function fail_init(reason)
        restore_prev_stats()
        handle_native_unavailable(reason)
        return false
    end

    local ok_call, call_err = pcall(ensure_fn)
    if not ok_call then
        return fail_init("ensure_hook_error:" .. tostring(call_err))
    end

    local ok_ws, ws_err = pcall(State.Native.WriteStats)
    if not ok_ws then
        if State.Native.Disable then pcall(State.Native.Disable) end
        return fail_init("stats_write_error:" .. tostring(ws_err))
    end

    local st, st_err = read_native_stats_status()
    if not st then
        if State.Native.Disable then pcall(State.Native.Disable) end
        return fail_init("stats_write_failed:" .. tostring(st_err))
    end
    absorb_native_stats(st)

    local new_seq = tonumber(st.stats_seq)
    if new_seq ~= nil and not prev_renamed and new_seq <= prev_seq then
        if State.Native.Disable then pcall(State.Native.Disable) end
        return fail_init("stale_stats_file")
    end

    -- M6: a data-only latch (restart_kind=data) is recoverable in-process; try
    -- CmdReenable instead of staying disabled / latching "restart the game".
    if State.Native.RestartKind == "data" then
        st = refresh_after_data_reenable(st)
    end

    if State.Native.RestartKind == "abi" or st.restart_required == "1" then
        -- Permanent ABI-class latch: restart required.
        if State.Native.Disable then pcall(State.Native.Disable) end
        State.Native.RestartRequired = true
        return fail_init(st.abi_status or "restart_required")
    end
    if State.Native.RestartKind == "data" then
        -- Data-only latch that CmdReenable could not clear: fail closed WITHOUT
        -- the permanent restart latch, keeping the precise reason visible.
        restore_prev_stats()
        State.Native.Loaded = false
        State.Native.AbiOk = false
        State.Native.AbiStatus = st.abi_status or "data_latch"
        State.Native.RestartRequired = false
        State.DegradedMode = false
        State.FallbackDisabledReason = "native_data_latch"
        log_once("native_data_latch",
            "WARNING: Native data-only latch could not be reset (CmdReenable unavailable/failed); scaling OFF (reason=native_data_latch).")
        return false
    end

    if st.hook_registered ~= "1" or st.abi_ok ~= "1" then
        local st_reason = st.abi_status or "hook_registration_failed"
        if st.hook_registered == "1" then
            if State.Native.Disable then pcall(State.Native.Disable) end
            State.Native.RestartRequired = true
        end
        return fail_init(st_reason)
    end

    State.Native.Loaded = true
    State.Native.AbiOk = true
    State.Native.AbiStatus = st.abi_status or "ok"
    State.Native.RestartRequired = false
    State.Native.HealthKnown = true
    State.Native.LastStatsSeq = new_seq or State.Native.LastStatsSeq
    State.Native.InstanceId = st.instance_id
    State.Native.ConfigGen = tonumber(st.config_gen) or State.Native.ConfigGen
    State.Native.MultGen = tonumber(st.mult_gen) or State.Native.MultGen
    State.DegradedMode = false
    State.FallbackDisabledReason = nil
    -- L27: this run's stats.txt is authoritative once the hook is armed.
    os.remove(prev_stats_path)
    log(string.format("Native ProcessLocalScriptFunction pre-hook armed (ue4ss=%s, abi=%s, instance=%s).",
        tostring(st.ue4ss_version or "?"), State.Native.AbiStatus, tostring(st.instance_id or "?")))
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

-- M1: resolve the live session subsystem from the current GameState/GameInstance
-- instead of trusting FindFirstOf (which can return a CDO or an object belonging
-- to another GameInstance). Re-resolved on every session-cache refresh.
local function resolve_session_subsystem(gs)
    local sub = nil
    if is_valid(gs) then
        pcall(function()
            local sbl = StaticFindObject("/Script/Engine.Default__SubsystemBlueprintLibrary")
            local sub_cls = StaticFindObject("/Script/OnlineSubsystemBlueprints.OnlineSessionSubsystem")
            if is_valid(sbl) and is_valid(sub_cls) then
                local candidate = sbl:GetGameInstanceSubsystem(gs, sub_cls)
                if is_valid(candidate) then sub = candidate end
            end
        end)
    end
    if not is_valid(sub) then
        local fallback = FindFirstOf("OnlineSessionSubsystem")
        if is_valid(fallback) then sub = fallback end
    end
    return sub
end

-- C1/H2/M3/L26: read the session settings with BOTH supported shapes.
-- UE4SS v4.0.0 returns val.Settings as a plain Lua TABLE (13 entries,
-- keys=RemoteUnrealParam userdata, values=LocalUnrealParam userdata, both need
-- :get()). The ForEach object shape is kept for other UE4SS builds.
-- All failures are reported with a precise state (fail-closed in size_math).
local function read_session_info(gs, pc)
    local info = {
        state = "no_subsystem",
        has_session = false,
        settings_complete = nil,
        player_count = nil,
        is_private = nil,
        session_tag = nil,
        supports_mods = nil,
        net_mode = nil,
    }
    if is_valid(gs) and gs.PlayerArray then
        local ok_cnt, cnt = pcall(function() return gs.PlayerArray:GetArrayNum() end)
        if ok_cnt and type(cnt) == "number" then
            info.player_count = cnt
        end
    end
    -- M3: capture the live net mode; the offline branch in size_math only accepts
    -- NM_Standalone == 0 (or an explicit allow_lan_without_session opt-in).
    info.net_mode = read_net_mode(gs, pc)

    local sub = resolve_session_subsystem(gs)
    if not is_valid(sub) then
        info.state = "no_subsystem"
        return info
    end

    local ok_res, res = pcall(function() return sub:GetSessionSettings(FName("Default")) end)
    if not ok_res then
        info.state = "read_error"
        return info
    end
    -- The result is normally a UObject, but tolerate a plain table exposing
    -- GetValue() (as returned by some UE4SS builds / used by the test fixture).
    local res_readable = is_valid(res) or (type(res) == "table" and type(res.GetValue) == "function")
    if not res_readable then
        -- A transiently nil session object is NOT proof of offline play; the
        -- policy gates the offline branch on the net mode (M3).
        info.state = "no_session"
        return info
    end

    local ok_val, val = pcall(function() return res:GetValue() end)
    if not ok_val or not val then
        info.state = "get_value_failed"
        return info
    end

    info.state = "active"
    info.has_session = true
    info.settings_complete = false

    local settings = nil
    pcall(function() settings = val.Settings end)
    if settings == nil then
        info.state = "settings_missing"
        return info
    end

    local lib = nil
    local seen = 0

    -- L26: convert only SessionTag/IsPrivate; all other settings are skipped so
    -- the expensive Conv_FOnlineSessionSettingBPToString is not called 13x/refresh.
    local function converted_string(setting_struct)
        if setting_struct == nil then return nil end
        if not is_valid(lib) then
            lib = StaticFindObject("/Script/OnlineSubsystemBlueprints.Default__RedpointOSSv1BlueprintFunctionLibrary")
        end
        if not is_valid(lib) then return nil end
        local s = nil
        local ok = pcall(function() s = lib:Conv_FOnlineSessionSettingBPToString(setting_struct):ToString() end)
        if ok and type(s) == "string" then return s end
        return nil
    end

    local function ingest(key_name, setting_struct)
        seen = seen + 1
        if key_name == "SessionTag" then
            -- H2: an empty/failed conversion is NOT a known tag.
            local v_str = converted_string(setting_struct)
            if type(v_str) == "string" and v_str ~= "" then
                info.session_tag = v_str
            end
        elseif key_name == "IsPrivate" then
            local is_b = nil
            pcall(function()
                local b = setting_struct.Data.AsBool
                if type(b) == "boolean" then is_b = b end
            end)
            if is_b == nil then
                local v_str = converted_string(setting_struct)
                if type(v_str) == "string" then
                    local low = v_str:lower()
                    if low:find("true", 1, true) then
                        is_b = true
                    elseif low:find("false", 1, true) then
                        is_b = false
                    end
                end
            end
            if type(is_b) == "boolean" then info.is_private = is_b end
        end
    end

    local ok_iter = pcall(function()
        local has_foreach = false
        pcall(function() has_foreach = (settings.ForEach ~= nil) end)
        if has_foreach then
            settings:ForEach(function(k, v)
                local key_name = nil
                pcall(function() key_name = k:get():ToString() end)
                local struct = nil
                pcall(function() struct = v:get() end)
                if type(key_name) == "string" then
                    ingest(key_name, struct)
                else
                    seen = seen + 1
                end
            end)
        elseif type(settings) == "table" then
            -- REAL UE4SS v4.0.0 shape: plain Lua table (no :ForEach method).
            for k, v in pairs(settings) do
                local key_name = nil
                pcall(function() key_name = k:get():ToString() end)
                local struct = nil
                pcall(function() struct = v:get() end)
                if type(key_name) == "string" then
                    ingest(key_name, struct)
                else
                    seen = seen + 1
                end
            end
        else
            error("settings_not_iterable")
        end
    end)
    if not ok_iter then
        info.state = "settings_iter_failed"
        info.settings_complete = false
        return info
    end
    if seen == 0 then
        info.state = "settings_empty"
        info.settings_complete = false
        return info
    end
    info.settings_complete = true
    if type(info.session_tag) == "string" and info.session_tag ~= "" then
        info.supports_mods = not info.session_tag:find("SearchTag_37", 1, true)
    end
    return info
end

-- Eventual-consistency session inspection cache:
-- Refreshes immediately on force, GameState address change, player-count change,
-- phase/mode transitions, and expires within 2 ticks (~0.5 s) in lobby/transitions
-- or 8 ticks (~2.0 s) during verified active rounds.
local function read_session_info_cached(gs, force, phase, mode, has_auth, pc)
    local gs_addr = addr_hex(gs)
    local player_count = nil
    if is_valid(gs) and gs.PlayerArray then
        local ok_n, n = pcall(function() return gs.PlayerArray:GetArrayNum() end)
        if ok_n and type(n) == "number" then player_count = n end
    end
    -- L26: clients have no authority, so the policy returns not_authority anyway;
    -- never inspect (or convert) session settings on a client.
    if not has_auth then
        return {
            state = "not_authority",
            has_session = false,
            settings_complete = nil,
            player_count = player_count,
            is_private = nil,
            session_tag = nil,
            supports_mods = nil,
            net_mode = nil,
        }
    end

    local cache = State.SessionCache
    local ttl = (phase == 2 and cache.info and cache.info.has_session and State.PolicyAllowed)
        and SESSION_CACHE_TICKS_ACTIVE
        or SESSION_CACHE_TICKS_LOBBY
    local stale_time = (not cache.info) or ((State.SyncTick - (cache.tick or 0)) >= ttl)
    local stale_players = (cache.players ~= player_count)
    local stale_phase = (cache.phase ~= phase) or (cache.mode ~= mode)
    if force or stale_time or stale_players or stale_phase or not gs_addr or cache.gs_addr ~= gs_addr then
        local fresh = read_session_info(gs, pc)
        -- M3: track the session history for this world. An online session that was
        -- ever seen means a later "no session" read is a transient gap, never
        -- offline play; and the offline branch needs several consecutive absences.
        if fresh.has_session then
            State.SawSession = true
            State.NoSessionStreak = 0
        elseif fresh.state ~= "not_authority" then
            State.NoSessionStreak = (State.NoSessionStreak or 0) + 1
        end
        cache.info = fresh
        cache.tick = State.SyncTick
        cache.players = player_count
        cache.gs_addr = gs_addr
        cache.phase = phase
        cache.mode = mode
    end
    local info = cache.info
    if type(info) == "table" then
        info.saw_session = State.SawSession == true
        info.no_session_streak = State.NoSessionStreak or 0
    end
    return info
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
        -- L9: classes may have been cached earlier with class_size=nil (before the
        -- variations array was populated); drop those stale entries once new class
        -- sizes are actually indexed.
        State.ClassMetaCache = {}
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
            -- M4: the game's dynamic size/crouch lives on BodyCapsule; the
            -- standard ACharacter CapsuleComponent is only a fallback.
            local cap = cdo.BodyCapsule or cdo.CapsuleComponent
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
        -- M4: prefer BodyCapsule (dynamic size/crouch source in this game) over the
        -- standard ACharacter CapsuleComponent.
        local cap = pawn.BodyCapsule or pawn.CapsuleComponent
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

local function refresh_survivors(gs, force, phase, has_auth, pc)
    local active_ps = {}
    local active_ps_read = false
    local roster_parts = {}

    -- Clients only ever read their own pawn. Remote pawns are replicated asynchronously
    -- (destroyed/recreated on body changes), and touching a half-replicated pawn from Lua
    -- is exactly the class of stale-object access that makes UE4SS crash. The HUD on a
    -- client only needs the local player's size, so nothing else is required.
    if has_auth ~= true then
        local next_client = {}
        local my_ps = nil
        local my_pawn = nil
        if is_valid(pc) then
            pcall(function() my_ps = pc.PlayerState end)
            pcall(function() my_pawn = pc.Pawn end)
        end
        local ps_hex = addr_hex(my_ps)
        if ps_hex and is_valid(my_pawn) then
            local sz, cls_name = resolve_pawn_size(my_pawn)
            if sz then
                next_client[ps_hex] = {
                    ps = my_ps,
                    size = sz,
                    mult = apply_mult_hysteresis(ps_hex, SizeMath.resolve_multiplier(sz, Config, cls_name)),
                    class_name = cls_name,
                    label = get_player_label(my_ps, cls_name),
                }
            end
        end
        State.LastSizeByPS = next_client
        for ps_hex in pairs(State.FallbackCarry) do
            if not next_client[ps_hex] then State.FallbackCarry[ps_hex] = nil end
        end
        return
    end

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
                    -- No pawn:GetClass() here: the roster signature must be cheap and must
                    -- not touch a pawn that may be mid-respawn. The pawn address alone
                    -- already changes when the body is re-selected.
                    table.insert(roster_parts, ps_hex .. ":" .. pawn_hex)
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
                            -- M4: hysteresis keeps the previous multiplier for this
                            -- player unless the new value moved by > 5%.
                            local mult = apply_mult_hysteresis(ps_hex, SizeMath.resolve_multiplier(sz, Config, cls_name))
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
                            local mult = apply_mult_hysteresis(ps_hex, SizeMath.resolve_multiplier(sz, Config, cls_name))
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
    for ps_hex in pairs(State.FallbackMultByPS) do
        if not next_by_ps[ps_hex] then
            State.FallbackMultByPS[ps_hex] = nil
        end
    end
    for ps_hex in pairs(State.MultMemory) do
        if not next_by_ps[ps_hex] then
            State.MultMemory[ps_hex] = nil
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

-- M5: bounded retry/backoff instead of rewriting IPC files every tick forever.
local function note_sync_failure(err)
    State.Native.SyncFailCount = State.Native.SyncFailCount + 1
    State.Native.LastSyncStatus = tostring(err or "unknown")
    local idx = math.min(#ACK_BACKOFF_SCHEDULE, State.Native.SyncFailCount)
    State.Native.AckBackoffUntil = State.SyncTick + ACK_BACKOFF_SCHEDULE[idx]
    if not State.Native.SyncFailWarned then
        State.Native.SyncFailWarned = true
        log("WARNING: Native sync not acknowledged (" .. tostring(err) ..
            "); retrying with bounded backoff (consecutive failures=" .. tostring(State.Native.SyncFailCount) .. ").")
    end
end

local function note_sync_success()
    State.Native.SyncFailCount = 0
    State.Native.LastSyncStatus = "ok"
    State.Native.AckBackoffUntil = 0
    State.Native.SyncFailWarned = false
    State.SyncErrorWarned = false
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

    -- L28: a stats ack from another game instance is foreign/stale: ignore it
    -- WITHOUT trusting or latching any of its health fields.
    if not stats_identity_ok(st) then
        log_once("foreign_stats_instance",
            "WARNING: stats.txt instance_id does not match this game instance; ignoring foreign/stale native ack.")
        return false, "foreign_stats_instance"
    end

    State.Native.LastStatsSeq = seq
    State.Native.HealthKnown = true
    absorb_native_stats(st, true)

    -- M9: native rejected our IPC file as belonging to another instance.
    if handle_foreign_instance_status(st) then
        return false, "foreign_instance_config"
    end

    if st.restart_required == "1" or st.abi_ok == "0" or State.Native.RestartKind == "data" then
        -- M6: a data-only latch is recoverable; an ABI latch is not.
        st = refresh_after_data_reenable(st)
        if State.Native.RestartKind == "data" then
            -- Data-only latch that CmdReenable could not clear: fail closed
            -- WITHOUT permanently latching (a restart is not necessarily needed).
            State.FallbackDisabledReason = "native_data_latch"
            log_once("native_data_latch",
                "WARNING: Native data-only latch could not be reset (CmdReenable); scaling OFF (reason=native_data_latch).")
            return false, "abi_disarmed_data"
        end
        if st.restart_required == "1" or st.abi_ok == "0" then
            if State.Native.Disable then pcall(State.Native.Disable) end
            State.Native.RestartRequired = true
            handle_native_unavailable("runtime_abi:" .. tostring(st.abi_status or "error"))
            return false, "abi_disarmed"
        end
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

-- H1: consecutive native IPC write failures must not fail open. If we cannot
-- write "enabled=0" while the native side was last armed with 1, latch a safe
-- state via CmdDisable after NATIVE_WRITE_FAIL_DISARM_COUNT failures.
local function note_native_write_result(ok, enabled_flag)
    if ok then
        State.Native.WriteFailStreak = 0
        return true
    end
    State.Native.WriteFailStreak = State.Native.WriteFailStreak + 1
    if enabled_flag == 0
        and State.Native.LastPushedEnabled == 1
        and State.Native.WriteFailStreak >= NATIVE_WRITE_FAIL_DISARM_COUNT
        and not State.Native.WriteFailDisarmed then
        State.Native.WriteFailDisarmed = true
        State.FallbackDisabledReason = "native_config_write_failed"
        State.Native.RestartRequired = true
        State.Native.AbiOk = false
        State.Native.AbiStatus = "native_config_write_failed"
        if State.Native.Disable then pcall(State.Native.Disable) end
        State.Native.Loaded = false
        log("ERROR: Native IPC write failed " .. tostring(State.Native.WriteFailStreak) ..
            " times in a row while disabling scaling; called CmdDisable to latch a safe state (reason=native_config_write_failed).")
    end
    return false
end

-- M9: include instance_id=<hex> in every IPC payload (checksummed like all lines).
local function append_instance_id_line(lines)
    local id = State.Native.InstanceId
    if type(id) == "string" and id ~= "" then
        table.insert(lines, "instance_id=" .. id)
    end
end

local function push_native_config(enabled_flag)
    if not State.Native.Loaded then return end
    -- Multi-instance safety: only the authority instance owns the shared runtime config, so a
    -- second game instance on the same PC cannot overwrite the host's hu_fn/props or instance_id.
    if State.HasAuthority ~= true then return end
    local hu_hex, ps_hex, pts_hex = resolve_hunter_fn_and_props()
    local rounding = tostring(Config.rounding or "carry")
    local min_pts = tonumber(Config.min_points) or 0

    local sig = table.concat({ hu_hex, ps_hex, pts_hex, tostring(enabled_flag), rounding, tostring(min_pts) }, "|")
    if sig == State.LastConfigSig then return end
    -- M5: bounded backoff between ack retries (shared by config/multipliers sync).
    if State.SyncTick < (State.Native.AckBackoffUntil or 0) then return end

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
    -- M9: checksum covers ALL lines including instance_id (same behaviour as before).
    append_instance_id_line(lines)
    table.insert(lines, "checksum=" .. SizeMath.fnv1a_32_lines(lines))
    local payload = table.concat(lines, "\n") .. "\n"

    if not note_native_write_result(write_text_file(MOD_ROOT .. "\\runtime\\config.cfg", payload), enabled_flag) then
        return
    end
    local ok_cmd = pcall(State.Native.Configure)
    if not ok_cmd then
        log("WARNING: Native CmdConfigure threw an error.")
        note_sync_failure("configure_error")
        return
    end
    local ok_ack, ack_err = verify_native_sync("config_gen", cand_gen)
    if ok_ack then
        State.Native.ConfigGen = cand_gen
        State.LastConfigSig = sig
        State.Native.LastPushedEnabled = enabled_flag
        note_sync_success()
        dlog("Pushed native config: " .. sig)
    else
        note_sync_failure(ack_err)
    end
end

local function push_native_multipliers(enabled_flag)
    if not State.Native.Loaded then return end
    -- Multi-instance safety: only the authority instance owns runtime\multipliers.cfg.
    if State.HasAuthority ~= true then return end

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
    -- M9: instance_id is part of the signed body (constant for this process).
    append_instance_id_line(payload_lines)
    local sig_body = table.concat(payload_lines, "\n") .. "\n"
    if sig_body == State.LastMultSig then return end
    if State.SyncTick < (State.Native.AckBackoffUntil or 0) then return end

    local cand_gen = State.Native.MultGen + 1
    local full_lines = { "mult_gen=" .. tostring(cand_gen) }
    for _, l in ipairs(payload_lines) do
        table.insert(full_lines, l)
    end
    table.insert(full_lines, "checksum=" .. SizeMath.fnv1a_32_lines(full_lines))
    local body = table.concat(full_lines, "\n") .. "\n"

    if not note_native_write_result(write_text_file(MOD_ROOT .. "\\runtime\\multipliers.cfg", body), enabled_flag) then
        return
    end
    local ok_cmd = pcall(State.Native.SyncMultipliers)
    if not ok_cmd then
        log("WARNING: Native CmdSyncMultipliers threw an error.")
        note_sync_failure("sync_multipliers_error")
        return
    end
    local ok_ack, ack_err = verify_native_sync("mult_gen", cand_gen)
    if ok_ack then
        State.Native.MultGen = cand_gen
        State.LastMultSig = sig_body
        State.Native.LastPushedEnabled = enabled_flag
        note_sync_success()
    else
        note_sync_failure(ack_err)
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

    -- L30: show the badge in the lobby (phase 0) and in general whenever the
    -- GameState exists / we have authority, so users can see WHY scaling is off.
    local should_show = is_valid(gs) and is_valid(pc) and is_valid(world)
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

    -- M15: never display ACTIVE while the native hook is disarmed/known-bad.
    local native_bad = (not State.DegradedMode)
        and (State.Native.RestartRequired or (State.Native.HealthKnown and State.Native.AbiOk == false))

    if native_bad then
        text_str = "SizeScore: OFF (native_disarmed)"
        col = { R = 0.88, G = 0.42, B = 0.42, A = 1.0 }
    elseif not allowed then
        text_str = string.format("SizeScore: OFF (%s)", tostring(State.PolicyReason))
        col = { R = 0.88, G = 0.42, B = 0.42, A = 1.0 }
    elseif State.DegradedMode then
        text_str = "SizeScore: DEGRADED (LookState only)"
        col = { R = 0.95, G = 0.78, B = 0.28, A = 1.0 }
    elseif not mode_valid then
        text_str = "SizeScore: IDLE (Mode N/A)"
        col = { R = 0.70, G = 0.74, B = 0.80, A = 1.0 }
    elseif phase == 0 or phase == -1 then
        -- L30: lobby / neutral phase indicator.
        text_str = "SizeScore: READY (lobby)"
        col = { R = 0.55, G = 0.82, B = 1.0, A = 1.0 }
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
    State.TrailStage = "sync_start"
    write_trail(false)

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
        State.SawSession = false
        State.NoSessionStreak = 0
        State.LastSizeByPS = {}
        State.FallbackCarry = {}
        State.FallbackMultByPS = {}
        State.MultMemory = {}
        State.LastRosterSig = ""
        State.PolicyAllowed = false
        State.PolicyReason = "no_game_state"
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
        -- M16: still expose the disabled state when no GameState exists.
        if force or (State.SyncTick - State.Status.LastWriteTick) >= STATUS_WRITE_INTERVAL_TICKS then
            write_status_file(-1, -1, 0, false, false, "no_game_state")
        end
        return
    end

    local w_addr = addr_hex(world)
    if w_addr and w_addr ~= State.LastWorldAddr then
        destroy_hud()
        State.LastWorldAddr = w_addr
        -- M3: a new world means a fresh session history.
        State.SawSession = false
        State.NoSessionStreak = 0
        State.RoundToken = State.RoundToken + 1
        State.FallbackCarry = {}
        State.FallbackMultByPS = {}
        State.MultMemory = {}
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

    local phase, mode = read_phase_and_mode(gs)

    if State.Native.Loaded and (force or (phase == 2 and (State.SyncTick - State.LastAbiPollTick) >= NATIVE_ABI_POLL_TICKS)) then
        State.LastAbiPollTick = State.SyncTick
        local ok_ws = pcall(State.Native.WriteStats)
        if ok_ws then
            local st = read_native_stats_status()
            if st and stats_identity_ok(st) then
                State.Native.HealthKnown = true
                absorb_native_stats(st, true)
                -- M9: foreign config instance => OFF without latching.
                handle_foreign_instance_status(st)
                if st.restart_required == "1" or st.abi_ok == "0" or State.Native.RestartKind == "data" then
                    st = refresh_after_data_reenable(st)
                    if State.Native.RestartKind == "data" then
                        -- M6: recoverable latch that CmdReenable could not clear.
                        State.FallbackDisabledReason = "native_data_latch"
                        log_once("native_data_latch",
                            "WARNING: Native data-only latch could not be reset (CmdReenable); scaling OFF (reason=native_data_latch).")
                    elseif st.restart_required == "1" or st.abi_ok == "0" then
                        if State.Native.Disable then pcall(State.Native.Disable) end
                        State.Native.RestartRequired = true
                        handle_native_unavailable("runtime_abi:" .. tostring(st.abi_status or "error"))
                    end
                end
            elseif st then
                -- L28: foreign/stale stats file: ignore it (no latch), log throttled.
                log_once("foreign_stats_instance",
                    "WARNING: stats.txt instance_id does not match this game instance; ignoring foreign/stale native health snapshot.")
            end
        end
    end

    local phase_changed = (phase ~= State.LastMainPhase)
    local mode_changed = (mode ~= State.LastGameMode)
    if phase == 2 and State.LastMainPhase ~= 2 then
        -- Round start: reset carry and multiplier hysteresis memory.
        State.RoundToken = State.RoundToken + 1
        State.FallbackCarry = {}
        State.FallbackMultByPS = {}
        State.MultMemory = {}
    end
    State.LastMainPhase = phase
    State.LastGameMode = mode

    local has_auth = check_has_authority(gs)
    State.HasAuthority = has_auth
    local session_info = read_session_info_cached(gs, force or phase_changed or mode_changed, phase, mode, has_auth, pc)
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

    -- Body-change hardening: written BEFORE the scan so a crash inside pawn access leaves
    -- stage=survivors in runtime\trail.prev.txt on the next launch.
    State.TrailStage = "survivors"
    write_trail(true)
    refresh_survivors(gs, force, phase, has_auth, pc)

    local mode_valid = (mode == 0 or mode == 1 or mode == 3 or mode == 4)
    local active = allowed and (phase == 2) and mode_valid
    local enabled_flag = (active and State.Native.Loaded and State.Native.AbiOk) and 1 or 0

    push_native_config(enabled_flag)
    push_native_multipliers(enabled_flag)
    State.TrailStage = "native_push"
    -- H1/M9: a native-side fail-closed reason (write-failure disarm, foreign
    -- instance, internal error) always wins over the policy reason for the
    -- HUD/status display, because the native side may still be armed otherwise.
    if State.FallbackDisabledReason then
        allowed = false
        reason = State.FallbackDisabledReason
        active = false
        State.PolicyAllowed = false
        State.PolicyReason = reason
    end

    -- M10: native hook armed + active, but never matched the target UFunction.
    local native_armed = State.Native.Loaded and State.Native.AbiOk and not State.Native.RestartRequired
    if active and native_armed then
        if (State.Native.TargetMatches or 0) <= 0 then
            if State.HookNeverMatchedSince == nil then
                State.HookNeverMatchedSince = State.SyncTick
            elseif not State.HookNeverMatchedWarned
                and (State.SyncTick - State.HookNeverMatchedSince) >= HOOK_NEVER_MATCHED_TICKS then
                State.HookNeverMatchedWarned = true
                State.HookNeverMatched = true
                log("WARNING: hook_never_matched: native hook has been armed and active for " ..
                    tostring(math.floor(HOOK_NEVER_MATCHED_TICKS / 4)) ..
                    "s but matched no target call (target_matches=0).")
            end
        else
            State.HookNeverMatchedSince = nil
            State.HookNeverMatched = false
        end
    else
        State.HookNeverMatchedSince = nil
        State.HookNeverMatched = false
    end

    State.TrailStage = "hud"
    write_trail(false)
    update_hud(gs, pc, world, phase, mode_valid, allowed, active)

    -- M16: runtime\status.txt at most every ~2 s, and on forced sync.
    if force or (State.SyncTick - State.Status.LastWriteTick) >= STATUS_WRITE_INTERVAL_TICKS then
        write_status_file(phase, mode, session_info and session_info.player_count or -1, allowed, active, reason)
    end
    State.TrailStage = "sync_end"
    write_trail(false)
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
        local phase, mode = read_phase_and_mode(gs)
        -- M2: apply the SAME mode validity as the native path. Chain Tag (mode==2)
        -- is deliberately excluded there, so the degraded fallback must not scale
        -- in it either.
        local mode_valid = (mode == 0 or mode == 1 or mode == 3 or mode == 4)
        if phase ~= 2 or not mode_valid then return end
        -- M2: also require native health (no latched/disarmed native side), and the
        -- global fail-closed reason (e.g. H1 write failure / foreign instance).
        if State.Native.RestartRequired or State.Native.AbiOk then return end
        if State.FallbackDisabledReason then return end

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
                -- L10: mirror the native behaviour (SizeScoreHook.cpp): reset the
                -- carry when this player's multiplier changes, otherwise the sum of
                -- scaled points drifts by one point after a resize/class change.
                local prev_mult = State.FallbackMultByPS[ps_hex]
                local carry = 0.0
                if type(prev_mult) == "number" and math.abs(prev_mult - info.mult) < 1e-9 then
                    carry = State.FallbackCarry[ps_hex] or 0.0
                end
                State.FallbackMultByPS[ps_hex] = info.mult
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
                    -- L11: recreate the HUD so changed hud_offset_x/y apply at once
                    -- (the widget used to keep the offsets from its creation time).
                    destroy_hud()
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
                    State.FallbackMultByPS = {}
                    State.MultMemory = {}
                    if State.Native.Loaded then pcall(State.Native.ResetStats) end
                    sync_state(true)
                    reply("SizeScoreMod round stats/carries reset.")
                end)
                return true
            else
                ExecuteInGameThread(function()
                    sync_state(true)
                    if State.Native.Loaded then pcall(State.Native.WriteStats) end
                    local mode_lbl = current_mode_label()
                    reply(string.format("mode=%s allowed=%s (%s) round=%d restart_required=%s restart_kind=%s",
                        mode_lbl, tostring(State.PolicyAllowed), tostring(State.PolicyReason),
                        State.RoundToken, tostring(State.Native.RestartRequired),
                        tostring(normalize_restart_kind(State.Native.RestartKind))))
                    reply(string.format("native: warn_count=%d last_warn_status=%s target_matches=%d target_skips=%d param_sizes=%s sync_fail_count=%d last_sync_status=%s",
                        State.Native.WarnCount or 0, tostring(State.Native.LastWarnStatus or ""),
                        State.Native.TargetMatches or 0, State.Native.TargetSkips or 0,
                        tostring(State.Native.ParamSizes or ""),
                        State.Native.SyncFailCount or 0, tostring(State.Native.LastSyncStatus or "")))
                    for _, ps_hex in ipairs((function()
                        local keys = {}
                        for k in pairs(State.LastSizeByPS) do keys[#keys + 1] = k end
                        table.sort(keys)
                        return keys
                    end)()) do
                        local info = State.LastSizeByPS[ps_hex]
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

-- H3: the refresh loop must never die. Each tick is pcall-protected, errors are
-- logged once per unique message, and SyncQueued prevents a long GameThread stall
-- from accumulating queued callbacks (one tick in flight at a time).
local function run_refresh_tick()
    if State.SyncQueued then return end
    State.SyncQueued = true
    local ok_enqueue = pcall(ExecuteInGameThread, function()
        State.SyncQueued = false
        local ok_hooks, hooks_err = pcall(install_lifecycle_hooks)
        if not ok_hooks then
            State.LoopErrorCount = State.LoopErrorCount + 1
            log_once("hook_error:" .. tostring(hooks_err),
                "ERROR: install_lifecycle_hooks failed (logged once): " .. tostring(hooks_err))
        end
        local ok_sync, sync_err = pcall(sync_state, false)
        if not ok_sync then
            State.LoopErrorCount = State.LoopErrorCount + 1
            log_once("sync_error:" .. tostring(sync_err),
                "ERROR: sync_state failed (logged once): " .. tostring(sync_err))
            -- Fail closed after repeated internal failures: if policy cannot be
            -- evaluated the native side must not keep scaling.
            if State.LoopErrorCount >= 3 and not State.FallbackDisabledReason then
                State.FallbackDisabledReason = "internal_error"
                log("ERROR: refresh loop failed " .. tostring(State.LoopErrorCount) ..
                    " times in a row; scaling disabled (reason=internal_error).")
                if State.Native.Loaded and State.Native.Disable then
                    pcall(State.Native.Disable)
                    State.Native.RestartRequired = true
                    State.Native.AbiOk = false
                    State.Native.Loaded = false
                end
            end
        else
            State.LoopErrorCount = 0
        end
        State.SyncQueued = false
    end)
    if not ok_enqueue then
        State.SyncQueued = false
        State.LoopErrorCount = State.LoopErrorCount + 1
        log_once("enqueue_error:" .. tostring(ok_enqueue),
            "ERROR: ExecuteInGameThread failed in refresh loop: " .. tostring(ok_enqueue))
    end
end

local function refresh_loop()
    run_refresh_tick()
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
