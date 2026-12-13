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
local DLL_PATH = MOD_ROOT .. "\\bin\\SizeScoreHook.dll"
local LEGACY_RUNTIME_DIR = MOD_ROOT .. "\\runtime"

local function log(msg)
    print("[SizeScoreMod] " .. tostring(msg) .. "\n")
end

-- AUDIT-12 (final contract): per-process instance runtime directory, published by
-- CmdGetInstanceId through the shared CRT environment:
--   SIZESCORE_INSTANCE_TOKEN = 8 lowercase hex chars (PID + process creation time)
--   SIZESCORE_INSTANCE_DIR   = absolute <MOD_ROOT>\runtime\i_<token>
-- The vars are read after CmdGetInstanceId runs, before any runtime write. All IPC
-- files (config.cfg, multipliers.cfg, stats.txt, status.txt, status.stage,
-- trail.txt, trail.prev.txt and every .tmp/.bak/.prev) live in that directory, so
-- two game processes on one machine never share or restore each other's files or
-- generation counters. If the DLL cannot be loaded / the vars are absent or
-- invalid, the legacy shared runtime\ directory is used with a non-latching
-- single_instance_fallback diagnostic (native scaling and isolation unavailable).
local INSTANCE_TOKEN = nil
local INSTANCE_ISOLATED = false
local INSTANCE_PATHS_READY = false
local INSTANCE_FALLBACK_LOGGED = false
local RUNTIME_DIR = LEGACY_RUNTIME_DIR
local CONFIG_PATH = RUNTIME_DIR .. "\\config.cfg"
local MULTIPLIERS_PATH = RUNTIME_DIR .. "\\multipliers.cfg"
local STATS_PATH = RUNTIME_DIR .. "\\stats.txt"
local STATUS_PATH = RUNTIME_DIR .. "\\status.txt"
local STATUS_STAGE_PATH = RUNTIME_DIR .. "\\status.stage"
local TRAIL_PATH = RUNTIME_DIR .. "\\trail.txt"
local TRAIL_PREV_PATH = RUNTIME_DIR .. "\\trail.prev.txt"

-- LOW-8: dofile() used to run bare, so a missing/corrupt size_math.lua killed the
-- whole chunk with a raw Lua error and no path in the log (fallback MOD_ROOT is
-- relative to the game's Win64 working directory). Load it defensively, report
-- the attempted path and stop cleanly. LOW-1: the version comes from
-- size_math.M.VERSION so every artifact reports the same value.
local SIZE_MATH_PATH = MOD_ROOT .. "\\Scripts\\size_math.lua"
local SizeMath
do
    local ok_load, loaded = pcall(dofile, SIZE_MATH_PATH)
    if not ok_load then
        log("FATAL: failed to load size_math.lua from '" .. SIZE_MATH_PATH .. "': " .. tostring(loaded) ..
            " -- SizeScoreMod cannot start. Reinstall the mod (the file must exist next to main.lua).")
        return
    end
    if type(loaded) ~= "table" then
        log("FATAL: size_math.lua from '" .. SIZE_MATH_PATH .. "' did not return a table (got " ..
            type(loaded) .. ") -- SizeScoreMod cannot start. Reinstall the mod.")
        return
    end
    SizeMath = loaded
end
local MOD_VERSION = tostring(SizeMath.VERSION or "unknown")
local Config = {}
local ConfigState = { valid = false, last_error = nil }

local function dlog(msg)
    if Config.debug_log then
        print("[SizeScoreMod:debug] " .. tostring(msg) .. "\n")
    end
end

-- Crash-trail "load" rotation is DEFERRED until the DLL has been loaded and the
-- per-process runtime directory is known (AUDIT-12): no runtime path is touched
-- before that. In isolated mode a previous process's trail belongs to another
-- instance directory and is intentionally left untouched.
local function rotate_legacy_trail_once()
    if INSTANCE_ISOLATED then return end
    pcall(function()
        local f = io.open(TRAIL_PATH, "rb")
        if f then
            f:close()
            os.remove(TRAIL_PREV_PATH)
            os.rename(TRAIL_PATH, TRAIL_PREV_PATH)
        end
    end)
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

-- AUDIT-09: load and validate a COMPLETE candidate config before replacing the
-- active settings. A missing config.lua is normal (defaults apply); a present but
-- unparsable / non-table config.lua is a hard config error, never a silent reset
-- to enabled defaults (the old behaviour turned a disabled mod back ON).
local function read_user_config_file()
    local path = MOD_ROOT .. "\\Scripts\\config.lua"
    local f, open_err, open_errno = io.open(path, "r")
    if not f then
        -- AUDIT-02: a CONFIRMED absence is normal (defaults apply); any other open
        -- failure is a hard error. The old code treated a permission/sharing/I-O
        -- failure as "no user overrides" and then applied the built-in defaults,
        -- which could silently replace a user's enabled=false with enabled=true.
        -- Only errno 2 (ENOENT) - or an equivalent "no such file" message from a
        -- minimal io implementation - proves absence.
        local absent = (open_errno == 2)
        if not absent and type(open_err) == "string" then
            absent = (open_err:lower():find("no such file", 1, true) ~= nil)
        end
        if absent then
            return nil, nil -- confirmed absent: no user overrides, not an error
        end
        return nil, string.format("config_unreadable: %s (errno=%s)",
            tostring(open_err or "io.open returned no handle"), tostring(open_errno or "?"))
    end
    f:close()
    local ok_file, user = pcall(dofile, path)
    if not ok_file then
        return nil, "config_parse_failed: " .. tostring(user)
    end
    if type(user) ~= "table" then
        return nil, "config.lua did not return a table (got " .. type(user) .. ")"
    end
    return user, nil
end

local function build_config()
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
    local user, user_err = read_user_config_file()
    if user_err then
        return nil, "config_load_failed: " .. tostring(user_err)
    end
    if user then
        merge_config(merged, user)
    end

    local clean, warnings = SizeMath.validate_and_normalize_config(merged, SizeMath.DEFAULT_CONFIG)
    for _, w in ipairs(warnings) do
        log("WARNING: Config validation: " .. tostring(w))
    end
    return clean, nil
end

-- Returns (ok, err). On failure the previous valid Config table is left untouched;
-- at startup (no valid config yet) the mod is forced OFF.
local function load_config()
    local candidate, err = build_config()
    if not candidate then
        ConfigState.last_error = err
        if not ConfigState.valid then
            local safe = copy_defaults()
            safe.enabled = false
            Config = SizeMath.validate_and_normalize_config(safe, SizeMath.DEFAULT_CONFIG)
            Config.enabled = false
        end
        log("ERROR: config load/reload rejected; keeping the last valid settings. Cause: " .. tostring(err))
        return false, err
    end
    Config = candidate
    ConfigState.valid = true
    ConfigState.last_error = nil
    return true, nil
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
-- AUDIT-16: an ALLOW decision is short-lived (2 ticks = ~0.5 s) so a privacy or
-- "no mods" metadata change without a phase/player-count change is revoked
-- promptly. The old 8-tick TTL kept a stale allow alive for ~2 s.
local SESSION_CACHE_TICKS_ACTIVE = 2
local SESSION_CACHE_TICKS_LOBBY = 2
local SURVIVOR_GEOM_REFRESH_TICKS = 4
local NATIVE_ABI_POLL_TICKS = 8
local HOOK_RETRY_MAX_ATTEMPTS = 12          -- AUDIT-27: HARD registration errors only
local HOOK_RETRY_MAX_DELAY_TICKS = 32
local HOOK_MISSING_MAX_DELAY_TICKS = 32     -- AUDIT-27: missing assets retry for the whole session
local STATUS_WRITE_INTERVAL_TICKS = 8       -- M16: ~2 s at the 250 ms loop interval
local HOOK_NEVER_MATCHED_TICKS = 120        -- M10/AUDIT-37: 30 s at the 250 ms loop interval
local MULT_HYSTERESIS_RATIO = 0.05          -- M4: ignore <= 5% multiplier jitter (crouch)
local NATIVE_WRITE_FAIL_DISARM_COUNT = 3    -- H1: consecutive IPC write failures before latching OFF
local ACK_BACKOFF_SCHEDULE = { 1, 2, 4, 8, 16 } -- M5: bounded retry backoff in ticks
-- HIGH-4: automatic native-hook init retry (sync loop is 250 ms per tick).
local INIT_RETRY_BASE_TICKS = 4             -- ~1 s, doubled per attempt
local INIT_RETRY_MAX_DELAY_TICKS = 120      -- ~30 s cap for transient causes
local INIT_RETRY_HARD_DELAY_TICKS = 120     -- dll_missing / missing_exports: re-check ~30 s
local INIT_RETRY_LOG_EVERY = 5              -- log one line every Nth retry
-- MED-16: fail-closed when a scaling-enabled multipliers table is never acknowledged.
local MULT_STALE_DISARM_TICKS = 40          -- ~10 s without ack generation advance
-- MED-15: retry console-command registration when UE4SS is not ready yet.
local CONTROL_RETRY_BASE_TICKS = 4          -- ~1 s, doubled per attempt
local CONTROL_RETRY_MAX_DELAY_TICKS = 80    -- ~20 s cap
-- LOW-6: `sizescore status` prints a short summary instead of the whole stats file.
local STATUS_SUMMARY_LINES = 20
-- AUDIT-04: native lease contract. Accepted CmdConfigure/CmdSyncMultipliers/
-- CmdWriteStats refresh a 6000 ms native lease; when the lease expires the native
-- side stops scaling non-latchingly. Lua therefore:
--   * refreshes the lease (CmdWriteStats) at least every ~1 s while scaling must
--     stay ACTIVE, and
--   * STOPS all lease-refreshing traffic when the effective enablement is 0, so a
--     rejected/ignored disable can only survive for the lease duration.
local NATIVE_LEASE_REFRESH_TICKS = 4        -- ~1 s keep-alive while scaling is wanted
local NATIVE_EFFECTIVE_TTL_TICKS = 32       -- confirmed state older than ~8 s is not "active"
local DISARM_MAX_ATTEMPTS = 3               -- bounded explicit reversible-disable attempts
local DISARM_CONFIRM_WINDOW_TICKS = 2       -- stats traffic allowed only briefly after a disable request
local NATIVE_DEBUG_LOG_EVERY = 40           -- diagnostics only
-- AUDIT-35: hotkey retry schedule (independent of console registration).
local HOTKEY_RETRY_MAX_DELAY_TICKS = 40     -- ~10 s cap, retried for the whole session
-- AUDIT-36: bounded scheduler failure handling.
local SCHEDULER_FAIL_DISARM_COUNT = 3
-- AUDIT-11: sanity bound for GameState.PlayerArray. A PlayerArray longer than this
-- is not a real lobby array; treating it as unreadable keeps the roster fail-closed
-- instead of walking an arbitrary number of slots.
local MAX_ROSTER_ENTRIES = 1024
-- AUDIT-14: the native hook discards a whole frame when the PlayerStates/Points
-- arrays are longer than MAX_ARRAY_ELEMENTS (SizeScoreHook.cpp). The degraded Lua
-- fallback must apply the same limit.
local MAX_FRAME_ENTRIES = 1024
-- AUDIT-12: how long a previously valid body-variation snapshot is kept while the
-- GameState arrays are still empty (late array population), ~10 s at the 250 ms tick.
local VARIATION_EMPTY_GRACE_TICKS = 40
-- AUDIT-09: mode-3 detached bodies take their size from PlayerState.CurrentBodyClass;
-- the class identity is part of the roster signature so a size change is visible on
-- the next tick instead of waiting for the periodic full scan.
local MODE3_BODY_CLASS_PHASE = 2
-- AUDIT-37: how many ticks of "active but no new target_matches" trigger the warning.
-- CROSS-FILE CONTRACT v1.1.3: new native status tokens (per-process instance
-- isolation, lease, status commit, roster readability). They are all explicitly
-- NON-latching: none of them may ever latch a restart or a persistent disable.
local NON_LATCHING_NATIVE_STATUSES = {
    offset_override_ignored = true,
    outparm_scan_limit = true,
    mult_empty_roster = true,
    config_gen_stale = true,
    mult_gen_stale = true,
    locale_unavailable = true,
    -- HIGH-1 / NIT-10b: accepted-sync diagnostics (native side confirms ack).
    mult_param_types_pending = true,
    mult_duplicate_row = true,
    -- CROSS-FILE CONTRACT v1.1.3 (AUDIT-04/10/11/12/30).
    no_instance = true,
    lease_expired = true,
    reenabled = true,
    mult_unreadable = true,
}
-- Tokens this Lua build knows are handled elsewhere (latches come from
-- restart_required/restart_kind, never from a bare status string). Used only to
-- avoid mislabelling them as "unknown" in the one-time diagnostic log.
local KNOWN_NATIVE_STATUSES = {
    ok = true,
    none = true,
    unknown = true,
    ["not_initialized"] = true,
    ["not_ready"] = true,
    ["not_ok"] = true,
    disabled_by_lua = true,
    fframe_object_mismatch = true,
    param_type_mismatch = true,
    missing_prop_identity = true,
    foreign_config_instance = true,
    config_checksum_mismatch = true,
    mult_checksum_mismatch = true,
    config_malformed = true,
    mult_invalid = true,
    hook_registration_failed = true,
    missing_ue4ss_dll = true,
    unsupported_ue4ss_version = true,
    missing_is_in_game_thread_export = true,
    register_seh_fault = true,
    array_bounds_mismatch = true,
    duplicate_ps_outparm = true,
    unmatched_outparm_props = true,
    stale_stats_file = true,
    disabled = true,
    abi_disarmed = true,
    no_instance = true,
    lease_expired = true,
    reenabled = true,
    mult_unreadable = true,
}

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
        ReenableAttempts = 0,        -- M6: bounded CmdReenable attempts
        -- HIGH-4: automatic init retry scheduler (sync_state drives it).
        InitRetryAttempts = 0,
        InitRetryNextTick = 0,
        InitRetryLastReason = "",
        -- MED-17: initial stats.txt identity requires freshness; "accept at most once".
        StatsWritesByUs = 0,
        SeqBeforeOwnWrite = nil,
        InitialStatsAccepted = false,
        InitialStatsRenamed = false,
        InitialUnverifiedAccepted = false,
        -- MED-16: acked multipliers generation tracking (fail-closed when stale).
        LastAckedMultGen = 0,
        PendingMultGen = nil,
        PendingMultSinceTick = nil,
        MultStaleWarned = false,
        -- AUDIT-01/03/04: last SENT generation is tracked separately from the last
        -- ACKNOWLEDGED one. When a command is sent but its reply cannot be read, the
        -- native side may already have accepted that generation; the next attempt must
        -- therefore use a generation greater than the highest one we ever sent, and the
        -- content signature must not suppress the retry.
        LastSentConfigGen = 0,
        LastSentConfigSig = nil,
        LastSentMultGen = 0,
        LastSentMultSig = nil,
        PendingMultSig = nil,
        ConfigAckUnknown = false,    -- a command was sent but no usable reply was read
        MultAckUnknown = false,
        -- HIGH-2/HIGH-3/MED-6: a NON-latching block (foreign config, soft ABI
        -- disarmed, data quarantine) disables scaling for now but is cleared
        -- automatically as soon as the native side reports/re-acks a good state.
        NonLatchingBlock = nil,
        -- MED-15: retry schedule for RegisterConsoleCommandHandler.
        ControlRetryAttempts = 0,
        ControlRetryNextTick = 0,
        -- AUDIT-12: per-process instance identity (CmdGetInstanceId) and readiness.
        InstanceToken = INSTANCE_TOKEN,
        InstanceIsolated = INSTANCE_ISOLATED,
        PathsReady = false,          -- AUDIT-12: no IPC write before path resolution
        InstanceReady = false,       -- stats.txt in our instance dir carries our token
        -- AUDIT-30: native status commit export.
        CommitStatus = nil,
        StatusCommitFailures = 0,
        -- AUDIT-04/15: what the native side has ACTUALLY acknowledged.
        ConfigAckedEnabled = nil,    -- last acked enabled value from config.cfg
        MultAckedEnabled = nil,      -- last acked enabled value from multipliers.cfg
        LastAckedConfigGen = 0,
        EffectiveTick = -1000,       -- SyncTick of the last accepted config+roster pair
        AckedRoster = {},            -- AUDIT-15: [{size,mult,class_name,label}] from last ack
        -- AUDIT-04: separate config/roster retry budgets (the shared backoff used to
        -- let endless config retries block the roster and the reversible disable).
        ConfigRetryFail = 0,
        ConfigRetryNext = 0,
        MultRetryFail = 0,
        MultRetryNext = 0,
        -- AUDIT-04: reversible disable + lease silence state machine.
        DesiredEnabled = 0,
        DisarmPending = false,
        DisarmSinceTick = nil,
        DisarmAttempts = 0,
        DisarmConfirmed = true,
        LeaseLastRefreshTick = -1000,
        LeaseExpiredSeen = false,
        -- AUDIT-05: authority/world-teardown revocation (CmdDisable) and recovery.
        Revoked = false,
        RevokedReason = nil,
        RevokedTick = nil,
        ReenabledFromRevoke = false,
        -- AUDIT-10: CmdReenable generation bookkeeping.
        ReenableCount = nil,
        -- AUDIT-37: match-epoch baseline for the hook-never-matched warning.
        MatchEpoch = 0,
        MatchBaseline = 0,
        -- CROSS-FILE CONTRACT v1.1.3: new stats fields.
        RosterRows = 0,
        LastRosterRowsSent = 0,
    },
    Hooked = {},
    HookRetry = {},
    DegradedMode = false,
    FallbackDisabledReason = nil,
    ClassSizeMap = {},
    ClassMetaCache = {},     -- [clsHex] = { class_size, cdo_hh, cls_name }
    VariationsLoaded = false,
    VariablesIndexed = 0,    -- LOW-5: number of body variations indexed from the GameState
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
    HostAuthority = nil,     -- AUDIT-05: previous tick's authority for transition detection
    LastMatchEpoch = 0,      -- AUDIT-37: native match_epoch context marker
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
    -- AUDIT-19: the FINAL effective scoring state (switch + policy + native ack) is
    -- logged separately from the preliminary session-policy verdict.
    LastScoringStateLog = "",
    EffectiveActive = false,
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
    SchedulerFailCount = 0,  -- AUDIT-36: consecutive ExecuteInGameThread failures
    RescheduleFailCount = 0, -- AUDIT-36: consecutive timer scheduling failures
    RefreshRequested = false,
    LoggedOnce = {},         -- H3/L28: throttled log messages
    HookNeverMatchedSince = nil, -- M10
    HookNeverMatched = false,
    HookNeverMatchedWarned = false,
    Status = { Seq = 0, LastWriteTick = -100, LastReason = nil, Dirty = false }, -- M16/AUDIT-30: runtime\status.txt
    TrailWritesThisTick = 0,   -- AUDIT-31: bounded crash-trail writes per tick
    TrailCounter = 0,          -- AUDIT-31: diagnostics for the write-rate checks
    -- AUDIT-11: distinguish a trustworthy empty roster from a failed read.
    RosterReadOk = true,
    -- AUDIT-16: short renewable allow lifetime + invalidation hooks.
    SettingsSource = nil,      -- config source signature (reload invalidates the cache)
    -- AUDIT-17: current possession map [psHex] = pawnHex for stale-row exclusion.
    CurrentPawnByPS = {},
    -- AUDIT-26: per-GameState size-map snapshot + bounded variation re-index.
    VariationSig = "",
    VariationRetryTick = -100,
    VariationLastIndexed = 0,
    -- AUDIT-12: the GameState the size map belongs to, plus the last known-good
    -- snapshot kept for a bounded interval when a later traversal is empty/partial.
    VariationOwner = nil,
    VariationGoodMap = nil,
    VariationGoodTick = nil,
    -- AUDIT-27: hook availability bookkeeping.
    HookAssetSeen = {},
    -- AUDIT-35: hotkey registration state machine.
    Hotkey = { DesiredName = nil, BoundName = nil, Attempts = 0, NextTick = 0, LastError = nil },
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

-- AUDIT-09: startup policy for an invalid user config.lua -> the mod stays OFF
-- (Config.enabled is already false) and the reason is surfaced to HUD/status. A
-- later successful reload clears this reason and applies the fixed settings.
if not ConfigState.valid then
    State.FallbackDisabledReason = "config_load_failed"
    log("WARNING: startup config.lua is invalid; SizeScoreMod stays OFF until the file is fixed and reloaded. Cause: " ..
        tostring(ConfigState.last_error))
end
-- AUDIT-12: fallback diagnostic (non-latching) is emitted only after the DLL load
-- attempt has decided the runtime layout (see resolve_instance_paths).

-- H3/L28: log one line per unique key for the whole session (throttled).
local function log_once(key, msg)
    if State.LoggedOnce[key] then return end
    State.LoggedOnce[key] = true
    log(msg)
end

-- AUDIT-12 (final contract): resolve the per-process instance runtime directory
-- from the environment block published by the native DLL. This is called ONLY after
-- package.loadlib has loaded the DLL (or after proving it missing) and BEFORE any
-- IPC/status/trail write. Hot-reload safe: the env vars persist in the process.
local function apply_runtime_paths(dir)
    RUNTIME_DIR = dir
    CONFIG_PATH = dir .. "\\config.cfg"
    MULTIPLIERS_PATH = dir .. "\\multipliers.cfg"
    STATS_PATH = dir .. "\\stats.txt"
    STATUS_PATH = dir .. "\\status.txt"
    STATUS_STAGE_PATH = dir .. "\\status.stage"
    TRAIL_PATH = dir .. "\\trail.txt"
    TRAIL_PREV_PATH = dir .. "\\trail.prev.txt"
end

local function use_legacy_instance_paths(reason)
    INSTANCE_ISOLATED = false
    INSTANCE_TOKEN = nil
    INSTANCE_PATHS_READY = true
    apply_runtime_paths(LEGACY_RUNTIME_DIR)
    State.Native.PathsReady = true
    State.Native.InstanceToken = nil
    State.Native.InstanceIsolated = false
    State.Native.InstanceId = nil
    if not INSTANCE_FALLBACK_LOGGED then
        INSTANCE_FALLBACK_LOGGED = true
        log("WARNING: " .. tostring(reason) ..
            "; using the legacy shared runtime directory (single_instance_fallback). " ..
            "Native scaling and multi-process isolation are unavailable.")
    end
    rotate_legacy_trail_once()
    return false
end

local function resolve_instance_paths(publish_identity)
    if INSTANCE_ISOLATED then return true end
    if not publish_identity then
        if INSTANCE_PATHS_READY then return false end
        return use_legacy_instance_paths("Native instance identity export is unavailable")
    end
    local published, err = pcall(publish_identity)
    if not published then
        return use_legacy_instance_paths("Native instance identity command failed: " .. tostring(err))
    end
    local token = nil
    pcall(function()
        if type(os.getenv) == "function" then
            local raw = os.getenv("SIZESCORE_INSTANCE_TOKEN")
            if type(raw) == "string" then
                local low = raw:lower()
                if low:match("^%x%x%x%x%x%x%x%x$") then token = low end
            end
        end
    end)
    if not token then
        return use_legacy_instance_paths("SIZESCORE_INSTANCE_TOKEN is absent or invalid")
    end

    local env_dir = nil
    pcall(function()
        if type(os.getenv) == "function" then
            local raw = os.getenv("SIZESCORE_INSTANCE_DIR")
            if type(raw) == "string" and raw ~= "" then env_dir = raw:gsub("/", "\\") end
        end
    end)
    local derived = LEGACY_RUNTIME_DIR .. "\\i_" .. token
    local suffix = "\\runtime\\i_" .. token
    local use_env_dir = false
    if type(env_dir) == "string" then
        local low = env_dir:lower()
        local suffix_low = suffix:lower()
        -- Validate: absolute drive path ending with \runtime\i_<token> for the
        -- token from SIZESCORE_INSTANCE_TOKEN.
        if low:match("^[a-z]:\\") and #low > #suffix_low and low:sub(-#suffix_low) == suffix_low then
            use_env_dir = true
        end
    end
    local target = use_env_dir and env_dir or derived

    INSTANCE_TOKEN = token
    INSTANCE_ISOLATED = true
    INSTANCE_PATHS_READY = true
    apply_runtime_paths(target)
    State.Native.PathsReady = true
    State.Native.InstanceToken = token
    State.Native.InstanceIsolated = true
    State.Native.InstanceId = token
    State.Native.InstanceReady = false
    rotate_legacy_trail_once()
    log("Per-process instance runtime: token=" .. token .. " dir=" .. target)
    return true
end

-- M16: make a value safe for a single "key=value" status.txt line.
-- LOW-3: truncate on a UTF-8 code-point boundary (same helper as sanitize_label)
-- so status.txt never receives a split multi-byte character.
local function sanitize_status_value(v)
    v = tostring(v or "")
    v = v:gsub("[%c]", " "):gsub("|", "/")
    if #v > 160 then v = utf8_safe_truncate(v, 160) end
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

-- M4/AUDIT-25: keep the previously applied multiplier ONLY for multipliers derived
-- from measured geometry (capsule/mesh jitter). A class-derived or config-derived
-- multiplier must apply immediately: the 5% hysteresis used to suppress an
-- intentional 0.50 -> 0.52 config change.
local function apply_mult_hysteresis(ps_hex, new_mult, is_geometry)
    if not ps_hex or not is_geometry then
        if ps_hex then State.MultMemory[ps_hex] = new_mult end
        return new_mult
    end
    local prev = State.MultMemory[ps_hex]
    if type(prev) == "number" and prev > 0
        and math.abs(new_mult - prev) <= MULT_HYSTERESIS_RATIO * prev then
        return prev
    end
    State.MultMemory[ps_hex] = new_mult
    return new_mult
end

-- MED-17: process start time and best-effort file mtime, captured once at load.
-- Used only to decide whether the FIRST stats.txt read is fresh enough to be
-- trusted while our own instance id is still unknown.
local PROCESS_START_COUNTER = os.clock and os.clock() or 0
local PROCESS_START_TIME = nil
pcall(function()
    if type(os.time) == "function" then PROCESS_START_TIME = os.time() end
end)

-- MED-17: best-effort file modification time. UE4SS' Lua has no guaranteed stat
-- API; try the usual optional ones under pcall and return nil when unavailable
-- (callers then fall back to the stats_seq evidence / accept-at-most-once rule).
local function file_mtime_seconds(path)
    if type(path) ~= "string" then return nil end
    local ok, mtime = pcall(function()
        local lfs_mod = rawget(_G, "lfs")
        if type(lfs_mod) == "table" and type(lfs_mod.attributes) == "function" then
            return lfs_mod.attributes(path, "modification")
        end
        if type(os.stat) == "function" then
            local s = os.stat(path)
            if type(s) == "table" then return s.mtime or s.st_mtime end
        end
        return nil
    end)
    if ok and type(mtime) == "number" then return mtime end
    return nil
end

-- MED-17 / LOW-14b helper: all CmdWriteStats calls go through here so the number
-- of writes performed by THIS process is tracked (initial-read freshness).
local function native_write_stats()
    if type(State.Native.WriteStats) ~= "function" then return false end
    local ok = pcall(State.Native.WriteStats)
    if ok then
        State.Native.StatsWritesByUs = (State.Native.StatsWritesByUs or 0) + 1
    end
    return ok
end

-- L28/MED-17: reject stats ack files written by another game instance.
-- Once our instance id is known the check is strict equality (as before). For the
-- initial startup read (id unknown) the old code returned true unconditionally,
-- which let a first stats.txt from ANOTHER copy of the game be adopted as
-- authoritative (including its latches/restart_required). The initial read now
-- requires freshness:
--   * we must have written stats ourselves (CmdWriteStats succeeded), and
--   * stats_seq must have advanced past the sequence read before our own write
--     (or, when a stat API is available, the file mtime must be after our start),
--   * AND only one unverified initial read is accepted for the whole process.
local function stats_identity_ok(st, path)
    if not st then return false end
    -- AUDIT-12 (revised contract): the per-process token is known from startup, so
    -- identity is strict equality from the FIRST read. A stats.txt carrying any
    -- other token belongs to another game process and must never be adopted.
    if type(State.Native.InstanceToken) == "string" and State.Native.InstanceToken ~= "" then
        local file_id = st.instance_id
        if type(file_id) ~= "string" or file_id == "" then
            return false
        end
        return file_id:lower() == State.Native.InstanceToken:lower()
    end
    local id = State.Native.InstanceId
    local file_id = st.instance_id
    if type(id) == "string" and id ~= "" then
        if type(file_id) ~= "string" or file_id == "" then
            return false
        end
        return file_id:lower() == id:lower()
    end

    -- Instance id not known yet: initial startup read.
    if State.Native.InitialStatsAccepted then
        log_once("initial_stats_rejected",
            "WARNING: stats.txt instance identity is still unknown after the initial read; ignoring further unverified native stats.")
        return false
    end

    local seq = tonumber(st.stats_seq)
    local seq_floor = tonumber(State.Native.SeqBeforeOwnWrite) or 0
    local fresh = false
    if (State.Native.StatsWritesByUs or 0) > 0 and seq ~= nil
        and (State.Native.InitialStatsRenamed or seq > seq_floor) then
        -- The pre-existing file was moved away before our own write, so whatever
        -- our post-write read returns was written after this process started.
        fresh = true
    end
    if not fresh then
        local mtime = path and file_mtime_seconds(path) or nil
        if mtime ~= nil and PROCESS_START_TIME ~= nil and mtime >= PROCESS_START_TIME then
            fresh = true
        end
    end
    if not fresh then
        -- No freshness evidence at all (no stats_seq and no mtime API): accept at
        -- most one initial read so a bare fresh install can still arm, but never
        -- adopt a second unverified snapshot. If stats_seq IS present it is
        -- authoritative evidence and a non-advancing value must be rejected.
        if seq == nil and not State.Native.InitialUnverifiedAccepted then
            State.Native.InitialUnverifiedAccepted = true
            log_once("initial_stats_unverified",
                "WARNING: cannot prove stats.txt freshness (no usable freshness API); accepting a single unverified initial native snapshot.")
            State.Native.InitialStatsAccepted = true
            return true
        end
        log_once("initial_stats_stale",
            "WARNING: stats.txt is not fresh (stats_seq did not advance past our own write and mtime is unavailable/old); ignoring it instead of adopting another instance's state.")
        return false
    end
    State.Native.InitialStatsAccepted = true
    return true
end

-- AUDIT-08: THE single freshness rule for every stats snapshot, whichever caller
-- read it (command verification or background health polling). A snapshot is only
-- acceptable when it carries a usable stats_seq that is strictly greater than the
-- last accepted one; LastStatsSeq therefore never moves backwards, and a stale file
-- of the same process can never re-apply old latches/acknowledgements.
local function accept_stats_snapshot(st)
    if type(st) ~= "table" then return nil, "no_snapshot" end
    local seq = tonumber(st.stats_seq)
    if seq == nil then return nil, "missing_stats_seq" end
    local last = tonumber(State.Native.LastStatsSeq) or 0
    if seq <= last then return nil, "stale_stats_seq" end
    State.Native.LastStatsSeq = seq
    return seq, nil
end

-- AUDIT-07: CmdWriteStats returns 0 to Lua on BOTH success and failure (the Lua C
-- return value is a result count, not a status) and pcall only proves the call did
-- not throw. The proof helper lives next to read_native_stats_status() below.

-- CROSS-FILE CONTRACT v1.1.2 (#5): log any native status token we do not handle
-- as a latch. Unknown tokens are explicitly non-fatal (never latch); known
-- non-latching tokens are acknowledged once. May be called on every snapshot.
local function note_native_status_tokens(st)
    if not st then return end
    local function note(token)
        if type(token) ~= "string" or token == "" then return end
        if KNOWN_NATIVE_STATUSES[token] then return end
        if NON_LATCHING_NATIVE_STATUSES[token] then
            log_once("native_status_nonlatching:" .. token,
                "Native status '" .. token .. "' is non-latching; continuing.")
        else
            log_once("native_status_unknown:" .. token,
                "Native status '" .. token .. "' is unknown to this Lua version; treated as non-fatal (non-latching).")
        end
    end
    note(st.abi_status)
    note(st.last_cmd_status)
    note(st.last_warn_status)
end

-- M6/M10/M15: absorb validated native diagnostics from stats.txt.
-- CROSS-FILE CONTRACT v1.1.3: also absorb reenable_count / match_epoch /
-- lease_expired / roster_rows / version.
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
    State.Native.RosterRows = tonumber(st.roster_rows) or State.Native.RosterRows or 0
    local epoch = tonumber(st.match_epoch)
    if epoch ~= nil then State.Native.MatchEpoch = epoch end

    -- AUDIT-10 / CROSS-FILE CONTRACT: a changed reenable_count means CmdReenable ran
    -- (ours or another actor's). Both payload acknowledgements are invalid and BOTH
    -- config and roster must be re-sent even if their content is unchanged.
    local reenable = tonumber(st.reenable_count)
    if reenable ~= nil then
        if State.Native.ReenableCount ~= nil and reenable ~= State.Native.ReenableCount then
            State.LastConfigSig = ""
            State.LastMultSig = ""
            State.Native.ConfigAckedEnabled = nil
            State.Native.MultAckedEnabled = nil
            State.Native.EffectiveTick = -1000
            State.Native.AckedRoster = {}
            State.Native.ConfigRetryNext = 0
            State.Native.MultRetryNext = 0
            log("Native reenable_count changed (" .. tostring(State.Native.ReenableCount) .. " -> " ..
                tostring(reenable) .. "); invalidating both payload acknowledgements and resending config+roster.")
        end
        State.Native.ReenableCount = reenable
    end

    -- AUDIT-04: lease expiry is the bound that makes a rejected/lost disable safe.
    if st.lease_expired == "1" then
        State.Native.LeaseExpiredSeen = true
        State.Native.EffectiveTick = -1000
        if State.Native.DesiredEnabled == 1 then
            -- The lease lapsed while scaling was requested: our keep-alive did not
            -- reach the native side. Force a fresh enable handshake (both files).
            State.LastConfigSig = ""
            State.LastMultSig = ""
            State.Native.ConfigAckedEnabled = nil
            State.Native.MultAckedEnabled = nil
            log_once("lease_lapsed_while_active",
                "WARNING: native lease expired while scaling was requested; forcing a fresh config+roster sync.")
        else
            State.Native.DisarmPending = false
            State.Native.DisarmAttempts = 0
            State.Native.DisarmConfirmed = true
            State.Native.ConfigAckedEnabled = 0
            State.Native.MultAckedEnabled = 0
            log_once("lease_expired_confirmed_off",
                "Native lease expired: native scoring is confirmed OFF (non-latching).")
        end
    end
    note_native_status_tokens(st)
    if mark_health then State.Native.HealthKnown = true end
end

-- M9/HIGH-3: the native side rejected our IPC file because its instance_id
-- belongs to another game process. This is explicitly NON-LATCHING on the native
-- side and disables scoring immediately. The next sync can hand the native
-- side a correct file without latching or exhausting the disable budget.
local function handle_foreign_instance_status(st)
    if not st or st.last_cmd_status ~= "foreign_config_instance" then return false end
    local N = State.Native
    N.NonLatchingBlock = "foreign_instance_config"
    if st.enabled == "0" then
        N.ConfigAckedEnabled = 0
        N.MultAckedEnabled = nil
        N.DisarmPending = false
        N.DisarmAttempts = 0
        N.DisarmConfirmed = true
    end
    -- Force the next sync to rewrite + re-send both IPC files (same generations,
    -- new content): the native side accepts a correct file on the next poll.
    State.LastConfigSig = ""
    State.LastMultSig = ""
    log_once("foreign_instance_config",
        "WARNING: Native side rejected IPC files as belonging to another game instance (last_cmd_status=foreign_config_instance); non-latching, scaling OFF until the native side accepts a file from this instance.")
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
    -- LOW-14b: success resets the bounded re-enable budget.
    State.Native.ReenableAttempts = 0
    return true
end

local function read_native_stats_status()
    local sf = io.open(STATS_PATH, "r")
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

-- AUDIT-07: CmdWriteStats returns 0 to Lua on BOTH success and failure (the Lua C
-- return value is a result count, not a status) and pcall only proves the call did
-- not throw. A lease refresh is therefore confirmed ONLY by observing stats.txt for
-- THIS instance whose stats_seq advanced past the last accepted sequence.
-- Returns (true, snapshot) or (false, reason).
local function native_write_stats_proved()
    if not native_write_stats() then
        return false, "stats_write_call_failed"
    end
    local st, st_err = read_native_stats_status()
    if not st then
        return false, "stats_read_failed:" .. tostring(st_err)
    end
    if not stats_identity_ok(st, STATS_PATH) then
        State.Native.InstanceReady = false
        return false, "foreign_stats_instance"
    end
    local seq, seq_err = accept_stats_snapshot(st)
    if not seq then
        return false, seq_err
    end
    State.Native.HealthKnown = true
    State.Native.InstanceReady = true
    return true, st
end

-- M6: if the native side reports a data-only latch (restart_kind=data), try the
-- in-process CmdReenable and return a refreshed snapshot. ABI latches are left
-- alone (they genuinely need a game restart).
local function refresh_after_data_reenable(st, path)
    if not st or State.Native.RestartKind ~= "data" then return st end
    if not try_data_reenable() then return st end
    if not native_write_stats() then return st end
    local st2 = read_native_stats_status()
    if st2 and stats_identity_ok(st2, path or STATS_PATH) then
        -- AUDIT-08: the refreshed snapshot must pass the SAME freshness rule before
        -- it can mutate any state.
        local seq = accept_stats_snapshot(st2)
        if seq then
            absorb_native_stats(st2, true)
            return st2
        end
    end
    return st
end

-- HIGH-2: when the native side re-verifies its ABI after a NON-latching soft
-- failure, Lua must drop the soft-disarmed display state and resume automatically.
local function clear_soft_disarm_on_recovery(abi_ok)
    if abi_ok and State.Native.NonLatchingBlock == "native_disarmed" then
        State.Native.NonLatchingBlock = nil
        -- Force a status.txt refresh so a stale soft-disarm reason does not linger
        -- for up to STATUS_WRITE_INTERVAL_TICKS after recovery.
        State.Status.LastWriteTick = -100
        log_once("native_recovered",
            "Native ABI re-verified; scaling re-enabled automatically.")
    end
end

-- MED-16/H1: shared fail-closed disarm. A genuine latch is required: CmdDisable
-- latches an ABI restart on the native side, so this is only used for conditions
-- that make continued scaling unsafe (unwritable IPC / stale multipliers table).
local function disarm_native(reason, message)
    if State.Native.WriteFailDisarmed then return end
    State.Native.WriteFailDisarmed = true
    State.Native.RestartRequired = true
    State.Native.AbiOk = false
    State.Native.AbiStatus = reason
    State.Native.Loaded = false
    -- AUDIT-04: a terminal disarm also invalidates the acknowledged payload state
    -- and stops all lease-refreshing traffic (no resurrection of scaling).
    State.Native.DesiredEnabled = 0
    State.Native.ConfigAckedEnabled = nil
    State.Native.MultAckedEnabled = nil
    State.Native.EffectiveTick = -1000
    State.Native.AckedRoster = {}
    State.Native.LeaseLastRefreshTick = -1000
    State.LastConfigSig = ""
    State.LastMultSig = ""
    State.FallbackDisabledReason = reason
    if State.Native.Disable then pcall(State.Native.Disable) end
    log("ERROR: " .. tostring(message) .. " (reason=" .. tostring(reason) .. ").")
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

-- =========================================================================
-- AUDIT-04/05/10/15: effective native state, lease and revocation helpers.
-- The native side is the authority on what it actually applies; Lua keeps a
-- separate "last acknowledged" snapshot and never reports ACTIVE from a proposed
-- payload that the native side has not accepted.
-- =========================================================================

-- True only when the native side explicitly accepted BOTH the config and the
-- roster with enabled=1 recently enough that the 6 s lease cannot have lapsed.
local function native_effective_enabled()
    local N = State.Native
    if not N.Loaded or not N.AbiOk or N.RestartRequired then return false end
    if N.NonLatchingBlock ~= nil then return false end
    if N.ConfigAckedEnabled ~= 1 or N.MultAckedEnabled ~= 1 then return false end
    if (State.SyncTick - (N.EffectiveTick or -1000)) > NATIVE_EFFECTIVE_TTL_TICKS then return false end
    return true
end

-- AUDIT-15: the roster entry the native side acknowledged (for HUD/status).
local function native_acked_roster_entry(ps_hex)
    if type(ps_hex) ~= "string" then return nil end
    return State.Native.AckedRoster[ps_hex]
end

-- AUDIT-04/15: record an accepted payload generation and its enabled flag. The
-- effective ACTIVE state is derived exclusively from these acknowledgements.
local function note_ack(kind, enabled_flag, cand_gen)
    local N = State.Native
    if kind == "config" then
        N.ConfigAckedEnabled = enabled_flag
        N.LastAckedConfigGen = cand_gen
        N.ConfigRetryFail = 0
        N.ConfigRetryNext = 0
    else
        N.MultAckedEnabled = enabled_flag
        N.LastAckedMultGen = cand_gen
        N.MultRetryFail = 0
        N.MultRetryNext = 0
    end
    if enabled_flag == 1 then
        N.DisarmPending = false
        N.DisarmAttempts = 0
        N.DisarmSinceTick = nil
        N.DisarmConfirmed = false
    else
        N.DisarmPending = false
        N.DisarmAttempts = 0
        N.DisarmSinceTick = nil
        N.DisarmConfirmed = true
    end
    N.EffectiveTick = State.SyncTick
    N.LastPushedEnabled = enabled_flag
    N.LeaseExpiredSeen = false
end

-- AUDIT-15: snapshot exactly what the native side accepted; the HUD/displayed
-- multiplier must come from this, never from the proposed payload.
local function snapshot_acked_roster()
    local snap = {}
    for ps_hex, info in pairs(State.LastSizeByPS) do
        if info and type(info.size) == "number" and type(info.mult) == "number" then
            snap[ps_hex] = {
                size = info.size,
                mult = info.mult,
                class_name = info.class_name,
                label = info.label,
            }
        end
    end
    State.Native.AckedRoster = snap
end

-- AUDIT-04: separate retry budgets per payload class. The old single shared
-- backoff let endless config retries starve the roster (and the disable) path.
local function note_sync_failure(kind, err)
    local N = State.Native
    N.SyncFailCount = (N.SyncFailCount or 0) + 1
    N.LastSyncStatus = tostring(err or "unknown")
    if kind == "config" then
        N.ConfigRetryFail = (N.ConfigRetryFail or 0) + 1
        local cidx = math.min(#ACK_BACKOFF_SCHEDULE, N.ConfigRetryFail)
        N.ConfigRetryNext = State.SyncTick + (ACK_BACKOFF_SCHEDULE[cidx] or ACK_BACKOFF_SCHEDULE[#ACK_BACKOFF_SCHEDULE])
    elseif kind == "multipliers" then
        N.MultRetryFail = (N.MultRetryFail or 0) + 1
        local midx = math.min(#ACK_BACKOFF_SCHEDULE, N.MultRetryFail)
        N.MultRetryNext = State.SyncTick + (ACK_BACKOFF_SCHEDULE[midx] or ACK_BACKOFF_SCHEDULE[#ACK_BACKOFF_SCHEDULE])
    end
    if not N.SyncFailWarned then
        N.SyncFailWarned = true
        log("WARNING: Native sync not acknowledged (" .. tostring(err) ..
            ", kind=" .. tostring(kind or "?") .. "); retrying with bounded backoff " ..
            "(separate config/roster budgets, consecutive failures=" .. tostring(N.SyncFailCount) .. ").")
    end
end

local function note_sync_success(kind)
    local N = State.Native
    N.SyncFailCount = 0
    N.LastSyncStatus = "ok"
    N.SyncFailWarned = false
    State.SyncErrorWarned = false
    if kind == nil or kind == "config" then
        N.ConfigRetryFail = 0
        N.ConfigRetryNext = 0
    end
    if kind == nil or kind == "multipliers" then
        N.MultRetryFail = 0
        N.MultRetryNext = 0
    end
    -- LOW-14b: a successful native sync resets the bounded CmdReenable budget so
    -- the recovery path can never be exhausted for the rest of the process.
    N.ReenableAttempts = 0
end

-- AUDIT-04: one CmdWriteStats refreshes the native lease AND rewrites stats.txt.
-- All lease-refreshing traffic goes through this helper.
local function native_lease_refresh(force)
    if not State.Native.Loaded then return false end
    if not force
        and (State.SyncTick - (State.Native.LeaseLastRefreshTick or -1000)) < NATIVE_LEASE_REFRESH_TICKS then
        return false
    end
    -- AUDIT-07: pcall success is NOT proof of a write. Only a new stats_seq for this
    -- instance confirms that the native side accepted the command and refreshed the
    -- lease; otherwise the HUD would keep claiming ACTIVE after the lease expired.
    local proved = native_write_stats_proved()
    if not proved then return false end
    State.Native.LeaseLastRefreshTick = State.SyncTick
    -- AUDIT-15: a renewed lease with the acknowledged enabled=1 config+roster means
    -- the confirmed state is still in force (unchanged content keeps applying).
    if State.Native.ConfigAckedEnabled == 1 and State.Native.MultAckedEnabled == 1 then
        State.Native.EffectiveTick = State.SyncTick
    end
    return true
end

-- AUDIT-04: stats/lease traffic is allowed only while scaling is WANTED, and for a
-- short bounded window after a reversible-disable request so the acknowledge can be
-- observed. Otherwise the native 6 s lease is left to expire: that is what bounds
-- how long a rejected/ignored/lost disable can keep the old points scaling.
local function native_stats_traffic_allowed()
    if State.Native.Revoked then return false end
    if State.Native.DesiredEnabled == 1 then return true end
    -- AUDIT-04: a soft disarm (abi not currently usable) or a property-identity
    -- retry cannot be scaling, so reading stats while blocked is safe and lets the
    -- auto-recovery path see the native side re-verify. Blocks where the native
    -- side may STILL be scaling are deliberately excluded: their lease must expire.
    local block = State.Native.NonLatchingBlock
    if block == "native_disarmed" or block == "missing_prop_identity" then
        return true
    end
    if State.Native.DisarmPending then
        local since = State.Native.DisarmSinceTick or State.SyncTick
        return (State.SyncTick - since) <= DISARM_CONFIRM_WINDOW_TICKS
    end
    return false
end

-- AUDIT-05: explicit revocation of the confirmed native state on authority loss,
-- GameState loss and world teardown. CmdDisable is the terminal revoke; the old
-- roster and BOTH payload acknowledgements are cleared so a later authoritative
-- session must pass a fresh authority check + full config/roster sync (with
-- CmdReenable) before scaling can be restored.
local function revoke_native_state(reason, message)
    local N = State.Native
    local had_privilege = N.Loaded or N.ConfigAckedEnabled == 1 or N.MultAckedEnabled == 1
    N.Revoked = true
    N.RevokedReason = tostring(reason)
    N.RevokedTick = State.SyncTick
    N.ReenabledFromRevoke = false
    N.ConfigAckedEnabled = nil
    N.MultAckedEnabled = nil
    N.EffectiveTick = -1000
    N.AckedRoster = {}
    N.LastPushedEnabled = nil
    N.DesiredEnabled = 0
    N.DisarmPending = false
    N.DisarmAttempts = 0
    N.DisarmConfirmed = true
    N.LeaseLastRefreshTick = -1000
    N.PendingMultGen = nil
    N.PendingMultSinceTick = nil
    State.LastConfigSig = ""
    State.LastMultSig = ""
    State.LastSizeByPS = {}
    State.LastRosterSig = ""
    State.CurrentPawnByPS = {}
    State.RoundToken = State.RoundToken + 1
    if had_privilege and N.Disable then
        pcall(N.Disable)
    end
    log("WARNING: revoking confirmed native scaling state (reason=" .. tostring(reason) .. ")" ..
        (message and (": " .. tostring(message)) or "") ..
        "; CmdDisable issued, old roster and both payload acknowledgements cleared.")
end

-- AUDIT-05: a new authoritative session must pass an authority re-check (done by
-- the caller) and then go through CmdReenable + a full fresh sync before ACTIVE.
local function recover_from_revoke()
    local N = State.Native
    if not N.Revoked then return false end
    if N.ReenabledFromRevoke then return false end
    if N.Reenable then
        local ok = pcall(N.Reenable)
        if not ok then
            log_once("revoke_reenable_error",
                "WARNING: CmdReenable failed after a native revoke; scaling stays OFF.")
            return false
        end
    end
    N.Revoked = false
    N.ReenabledFromRevoke = true
    N.RestartRequired = false
    N.ConfigAckedEnabled = nil
    N.MultAckedEnabled = nil
    N.EffectiveTick = -1000
    N.LeaseLastRefreshTick = -1000
    State.LastConfigSig = ""
    State.LastMultSig = ""
    log("Native state recovery after revoke: CmdReenable issued; forcing a fresh config+roster sync before ACTIVE.")
    return true
end


--   1. write the full new content to <path>.tmp (flush+close, abort on failure);
--   2. move the live file to <path>.bak; if that rename fails, ABORT and keep the
--      original live file untouched (the old code removed it, losing config.cfg);
--   3. rename tmp -> path; on failure restore .bak -> path and abort;
--   4. only after a successful swap remove the .bak.
-- Returns true on success, false on any failure (callers surface the failure).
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
            -- LOW-2: do NOT delete the live file when we cannot move it aside.
            os.remove(tmp_path)
            if not State.WriteWarned then
                State.WriteWarned = true
                log("WARNING: cannot move existing " .. tostring(path) ..
                    " aside for replacement; keeping the original file (write aborted).")
            end
            dlog("write_text_file rename(path->bak) failed for " .. tostring(path))
            return false
        end
    end

    local ok_ren, ren_err = os.rename(tmp_path, path)
    if not ok_ren then
        if moved_bak then
            if os.rename(bak_path, path) ~= true then
                -- Restore failed: keep the .bak on disk (recoverable by hand)
                -- instead of silently losing the previous content.
                log("WARNING: failed restoring " .. tostring(path) .. " from " .. tostring(bak_path) ..
                    "; previous content preserved there.")
            end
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

-- M16/AUDIT-30: console-free diagnostics. Publication path:
--   1. (preferred) write the complete text to status.stage, flush+close, then call
--      the native CmdCommitStatus export which atomically replaces status.txt and
--      returns 0. LastWriteTick/LastReason/Seq advance ONLY after that success;
--      status.stage keeps the last complete copy as the recoverable copy until
--      the next successful commit.
--   2. (fallback when the export is unavailable) tmp -> rename with a preserved
--      .bak; the old .bak is only replaced once the new content can be installed,
--      and the same success-only bookkeeping applies.
-- Required "key=value" schema (ASCII keys, sanitized values, one per line):
--   version, seq, mode, allowed, reason, phase, game_mode, players, active,
--   native_hook, abi_ok, restart_kind, target_matches, sync_fail_count, hiders,
--   hider=<ps_hex>|size=<invariant>|mult=<invariant>  (zero or more)
-- M5/M10 additionally append last_sync_status=... and hook_never_matched=0|1.
-- LOW-1 adds version= as the FIRST key; LOW-5 adds variables_indexed=<n>.
local function write_status_fallback(content)
    local tmp_path = STATUS_PATH .. ".tmp"
    local bak_path = STATUS_PATH .. ".bak"
    local f, err = io.open(tmp_path, "w")
    if not f then return false, "open:" .. tostring(err) end
    local ok_w = f:write(content)
    local ok_fl = ok_w and f:flush()
    local ok_cl = f:close()
    if not ok_w or not ok_fl or not ok_cl then
        os.remove(tmp_path)
        return false, "write_failed"
    end
    local had_old = false
    local ef = io.open(STATUS_PATH, "r")
    if ef then
        had_old = true
        ef:close()
    end
    -- AUDIT-30: rotate the live file to .bak but never delete a previous recoverable
    -- copy before the replacement is installed.
    if had_old then
        os.remove(bak_path)
        if os.rename(STATUS_PATH, bak_path) ~= true then
            os.remove(tmp_path)
            return false, "rotate_failed"
        end
    end
    if os.rename(tmp_path, STATUS_PATH) ~= true then
        if had_old then os.rename(bak_path, STATUS_PATH) end
        os.remove(tmp_path)
        return false, "install_failed"
    end
    return true, nil
end

local function write_status_file(phase, mode, players, allowed, active, reason)
    -- AUDIT-12: until the DLL has been loaded and the per-process runtime directory
    -- resolved, no runtime path may be written at all.
    if not INSTANCE_PATHS_READY then
        State.Status.Dirty = true
        return false
    end
    -- AUDIT-12: in isolated mode no IPC file is written before the native side has
    -- confirmed our per-process instance directory (stats.txt identity ack).
    if INSTANCE_ISOLATED and not State.Native.InstanceReady then
        State.Status.Dirty = true
        return false
    end
    local lines = {}
    local function add(k, v)
        lines[#lines + 1] = k .. "=" .. sanitize_status_value(v)
    end
    -- LOW-1/CONTRACT #1: version must be the first line of status.txt.
    add("version", MOD_VERSION)
    local cand_seq = (State.Status.Seq or 0) + 1
    add("seq", cand_seq)
    add("mode", current_mode_label())
    add("allowed", allowed and "1" or "0")
    add("reason", reason or "")
    add("phase", phase)
    add("game_mode", mode)
    add("players", players)
    add("active", active and "1" or "0")
    add("desired_active", State.Native.DesiredEnabled == 1 and "1" or "0")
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
        -- AUDIT-18: invariant decimals only (status.txt must stay parseable by
        -- locale-independent tooling).
        lines[#lines + 1] = string.format("hider=%s|size=%s|mult=%s", tostring(ps_hex),
            SizeMath.format_invariant(info.size, 2), SizeMath.format_invariant(info.mult, 2))
    end
    add("last_sync_status", State.Native.LastSyncStatus ~= "" and State.Native.LastSyncStatus or "unknown")
    add("hook_never_matched", State.HookNeverMatched and "1" or "0")
    -- LOW-5: how many body variations were indexed; 0 makes "multipliers are all
    -- 1.0" diagnosable (the mangled Blueprint property names changed).
    add("variables_indexed", State.VariablesIndexed or 0)
    add("instance_id", State.Native.InstanceToken or "legacy")
    add("instance_ready", State.Native.InstanceReady and "1" or "0")
    add("instance_isolated", State.Native.InstanceIsolated and "1" or "0")
    add("lease_refresh_tick", State.Native.LeaseLastRefreshTick or -1)
    add("roster_read", State.RosterReadOk and "ok" or "unreadable")
    add("reenable_count", State.Native.ReenableCount or -1)
    add("commit_failures", State.Native.StatusCommitFailures or 0)

    local content = table.concat(lines, "\n") .. "\n"
    local ok_pub, pub_err
    local commit = State.Native.CommitStatus
    if type(commit) == "function" then
        local sf, sf_err = io.open(STATUS_STAGE_PATH, "wb")
        if not sf then
            ok_pub, pub_err = false, "stage_open:" .. tostring(sf_err)
        else
            local ok_w = sf:write(content)
            local ok_fl = ok_w and sf:flush()
            local ok_cl = sf:close()
            if not ok_w or not ok_fl or not ok_cl then
                ok_pub, pub_err = false, "stage_write_failed"
            else
                -- CROSS-FILE CONTRACT (AUDIT-30 final): a Lua C function returns the
                -- RESULT COUNT, not a status, so the call's return value is ignored.
                -- Success is verified by reading status.txt back and comparing it
                -- byte-for-byte with the text written to status.stage.
                local ok_call = pcall(commit)
                local readback = nil
                if ok_call then
                    local rf = io.open(STATUS_PATH, "rb")
                    if rf then
                        readback = rf:read("*a")
                        rf:close()
                    end
                end
                if ok_call and readback == content then
                    ok_pub = true
                elseif not ok_call then
                    ok_pub, pub_err = false, "commit_error"
                else
                    ok_pub, pub_err = false, "commit_readback_mismatch"
                end
            end
        end
    else
        ok_pub, pub_err = write_status_fallback(content)
    end

    if ok_pub then
        State.Native.StatusCommitFailures = 0
        State.Status.Dirty = false
        State.Status.Seq = cand_seq
        State.Status.LastWriteTick = State.SyncTick
        State.Status.LastReason = reason or ""
        return true
    end
    State.Native.StatusCommitFailures = (State.Native.StatusCommitFailures or 0) + 1
    State.Status.Dirty = true
    -- AUDIT-30: a failed publication must be retried at the FIRST opportunity
    -- (status_write_due returns true while Dirty), not after the periodic interval.
    log_once("status_publish_failed:" .. tostring(pub_err),
        "WARNING: status.txt publication failed (" .. tostring(pub_err) ..
        "); the previous valid status stays recoverable and the write is retried at the first opportunity.")
    return false
end

-- M16/AUDIT-30: status.txt is periodic (~2 s), forced on demand, retried
-- immediately while Dirty, and written immediately when the reason changes so a
-- recovered/non-latching reason cannot linger stale.
local function status_write_due(force, reason)
    if State.Status.Dirty then return true end
    if force then return true end
    if (State.SyncTick - State.Status.LastWriteTick) >= STATUS_WRITE_INTERVAL_TICKS then return true end
    return (reason or "") ~= (State.Status.LastReason or "")
end

-- AUDIT-31: crash trail. High-risk operations get a checkpoint written BEFORE they
-- run (survivor/pawn access, native IPC); routine stage churn is coalesced so at
-- most TRAIL_MAX_WRITES_PER_TICK tiny files are written per tick (previously ~4-5).
local TRAIL_WRITE_INTERVAL_TICKS = 4
local TRAIL_MAX_WRITES_PER_TICK = 2
local function trail_io_ready()
    return INSTANCE_PATHS_READY and ((not INSTANCE_ISOLATED) or State.Native.InstanceReady)
end
local function write_trail(force)
    if not trail_io_ready() then return false end
    if (State.TrailWritesThisTick or 0) >= TRAIL_MAX_WRITES_PER_TICK then return false end
    local due_periodic = (State.SyncTick - (State.TrailLastWriteTick or -100)) >= TRAIL_WRITE_INTERVAL_TICKS
    if not force and not due_periodic then return false end
    State.TrailLastWriteTick = State.SyncTick
    State.TrailLastStage = State.TrailStage
    local players = 0
    for _ in pairs(State.LastSizeByPS) do players = players + 1 end
    local lines = {
        "instance_id=" .. tostring(State.Native.InstanceToken or State.Native.InstanceId or ""),
        "tick=" .. tostring(State.SyncTick),
        "stage=" .. tostring(State.TrailStage),
        "phase=" .. tostring(State.LastMainPhase),
        "players=" .. tostring(players),
        "policy=" .. tostring(State.PolicyReason),
        "native=" .. tostring(State.Native.Loaded and "1" or "0"),
        "restart_kind=" .. tostring(State.Native.RestartKind or "none"),
        "writes=" .. tostring(State.TrailCounter or 0),
    }
    write_text_file(TRAIL_PATH, table.concat(lines, "\n") .. "\n")
    State.TrailWritesThisTick = (State.TrailWritesThisTick or 0) + 1
    State.TrailCounter = (State.TrailCounter or 0) + 1
    return true
end

-- Load native pre-hook companion DLL.
-- HIGH-2: abi_ok=0 alone is NOT a latch: a registered hook whose ABI is not
--   currently usable leaves the session soft-disarmed (Loaded=true, AbiOk=false)
--   so ABI polling can recover it without a game restart and without CmdDisable.
-- HIGH-3/HIGH-4: every failure is retryable; the caller (sync_state) schedules
--   init_native_hook again with bounded backoff. CmdDisable is only called for a
--   genuine restart_required/restart_kind=abi latch reported by the native side.
-- AUDIT-12 (revised): the instance token is known from startup, so the readiness
--   handshake is simply "stats.txt in OUR instance dir carries OUR token". The
--   native side creates the directory and writes stats.txt; until then we stay
--   non-latching OFF (instance_not_ready) and retry.
local function init_native_hook()
    if State.Native.RestartRequired then
        log("ERROR: Native pre-hook was disarmed in this process; restart the game to re-arm it.")
        return false
    end

    -- MED-17: each init attempt gets one chance to accept a fresh initial
    -- stats.txt; the previous sequence is the freshness floor for that read.
    State.Native.InitialStatsAccepted = false
    State.Native.InitialStatsRenamed = false
    State.Native.InitRetryLastReason = "in_progress"

    local dll_path = DLL_PATH
    local f = io.open(dll_path, "rb")
    if not f then
        -- AUDIT-12: the DLL never loaded, so the native side cannot publish the
        -- per-process environment block: use the legacy shared runtime directory.
        resolve_instance_paths()
        State.Native.InitRetryLastReason = "dll_missing"
        handle_native_unavailable("dll_missing")
        return false
    end
    f:close()

    local ensure_fn, err = package.loadlib(dll_path, "CmdEnsureHook")
    if not ensure_fn then
        resolve_instance_paths()
        State.Native.InitRetryLastReason = "loadlib_failed:" .. tostring(err)
        handle_native_unavailable("loadlib_failed:" .. tostring(err))
        return false
    end

    -- Publish explicitly: Lua's CRT getenv may have cached the environment
    -- before the DLL was loaded. Never sync native state through the legacy path.
    local publish_identity = package.loadlib(dll_path, "CmdGetInstanceId")
    if not resolve_instance_paths(publish_identity) then
        State.Native.InitRetryLastReason = "instance_identity_unavailable"
        handle_native_unavailable("instance_identity_unavailable")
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
    -- AUDIT-30: optional atomic status.txt commit export.
    local commit_fn = package.loadlib(dll_path, "CmdCommitStatus")
    if commit_fn then
        State.Native.CommitStatus = commit_fn
    end

    if not ok_syms then
        State.Native.InitRetryLastReason = "missing_exports"
        handle_native_unavailable("missing_exports")
        return false
    end

    -- L27: keep the previous run's stats.txt as stats.txt.prev and restore it if
    -- hook/stats initialisation fails (previously it was deleted outright, losing
    -- the last session's diagnostics and making the failure look like corruption).
    local prev_stats_path = STATS_PATH .. ".prev"
    local prev_st = read_native_stats_status()
    local prev_seq = (prev_st and tonumber(prev_st.stats_seq)) or State.Native.LastStatsSeq or 0
    State.Native.SeqBeforeOwnWrite = prev_seq
    os.remove(prev_stats_path)
    local prev_renamed = (os.rename(STATS_PATH, prev_stats_path) == true)
    State.Native.InitialStatsRenamed = prev_renamed
    local function restore_prev_stats()
        if not prev_renamed then return end
        os.remove(STATS_PATH)
        if os.rename(prev_stats_path, STATS_PATH) ~= true then
            dlog("Failed to restore previous stats.txt from stats.txt.prev")
        end
    end
    local function fail_init(reason)
        restore_prev_stats()
        State.Native.InitRetryLastReason = tostring(reason)
        handle_native_unavailable(reason)
        return false
    end

    local ok_call, call_err = pcall(ensure_fn)
    if not ok_call then
        return fail_init("ensure_hook_error:" .. tostring(call_err))
    end

    -- HIGH-2: do NOT call CmdDisable on transient stats/IPC failures: CmdDisable
    -- latches a permanent ABI restart, turning a retryable problem into a
    -- "restart the game" for the rest of the session.
    local ok_ws, ws_err = native_write_stats()
    if not ok_ws then
        -- Non-latching init failure; CmdDisable is deliberately NOT called here.
        return fail_init("stats_write_failed:write_error:" .. tostring(ws_err))
    end

    local st, st_err = read_native_stats_status()
    if not st then
        -- AUDIT-12: the native side has not created/written our per-process instance
        -- directory yet. This is a TRANSIENT, non-latching condition: keep retrying
        -- with backoff, keep scaling OFF, and never degrade/disable permanently.
        restore_prev_stats()
        State.Native.Loaded = false
        State.Native.AbiOk = false
        State.Native.AbiStatus = "instance_not_ready"
        State.Native.InstanceReady = false
        State.Native.NonLatchingBlock = "instance_not_ready"
        State.Native.InitRetryLastReason = "instance_not_ready:" .. tostring(st_err)
        log_once("instance_not_ready",
            "Native instance directory is not ready yet (" .. tostring(st_err) ..
            "); waiting for the native side to write stats.txt for token " ..
            tostring(State.Native.InstanceToken or "<legacy>") .. " (non-latching, retrying).")
        return false
    end

    -- MED-17: verify freshness/identity BEFORE absorbing anything from the file.
    local new_seq = tonumber(st.stats_seq)
    if not prev_renamed and new_seq ~= nil and new_seq <= prev_seq then
        return fail_init("stale_stats_file")
    end
    if not stats_identity_ok(st, STATS_PATH) then
        return fail_init("stale_stats_file")
    end
    -- AUDIT-12: our per-process stats.txt exists and carries our token -> ready.
    State.Native.InstanceReady = true
    State.Native.NonLatchingBlock = nil
    State.Native.LeaseLastRefreshTick = State.SyncTick
    absorb_native_stats(st)
    -- MED-17: the fresh initial read is the only place where an unknown instance
    -- id can be learned.
    if type(st.instance_id) == "string" and st.instance_id ~= "" then
        State.Native.InstanceId = st.instance_id
    end

    -- M6: a data-only latch (restart_kind=data) is recoverable in-process; try
    -- CmdReenable instead of staying disabled / latching "restart the game".
    if State.Native.RestartKind == "data" then
        st = refresh_after_data_reenable(st, STATS_PATH)
    end

    if st.restart_required == "1" or normalize_restart_kind(st.restart_kind) == "abi" then
        -- Genuine ABI-class latch: restart required (only here is CmdDisable used
        -- as a recovery action; the native side has already latched the fault).
        if State.Native.Disable then pcall(State.Native.Disable) end
        State.Native.RestartRequired = true
        return fail_init(st.abi_status or "restart_required")
    end
    if normalize_restart_kind(st.restart_kind) == "data" then
        -- Data-only latch that CmdReenable could not clear: fail closed WITHOUT
        -- the permanent restart latch; the retry scheduler keeps trying (and the
        -- CmdReenable budget is reset on the next round/world or sync success).
        restore_prev_stats()
        State.Native.Loaded = false
        State.Native.AbiOk = false
        State.Native.AbiStatus = st.abi_status or "data_latch"
        State.Native.RestartRequired = false
        State.DegradedMode = false
        State.Native.NonLatchingBlock = "native_data_latch"
        State.Native.InitRetryLastReason = "native_data_latch"
        log_once("native_data_latch",
            "WARNING: Native data-only latch could not be reset (CmdReenable unavailable/failed); scaling OFF (reason=native_data_latch, auto-retry active).")
        return false
    end

    if st.hook_registered ~= "1" then
        -- Registration failure is explicitly NOT a latch (native contract): it can
        -- be retried once the loader situation changes.
        return fail_init(st.abi_status or "hook_registration_failed")
    end

    -- HIGH-2: the hook is registered. abi_ok is CURRENT ability, not history:
    -- when it is 0 without a restart latch we stay loaded but soft-disarmed, and
    -- the sync loop keeps polling so the native side can re-verify and recover.
    State.Native.Loaded = true
    State.Native.AbiOk = (st.abi_ok == "1")
    State.Native.AbiStatus = st.abi_status or (State.Native.AbiOk and "ok" or "not_ok")
    State.Native.RestartRequired = false
    State.Native.HealthKnown = true
    State.Native.LastStatsSeq = new_seq or State.Native.LastStatsSeq
    State.Native.InstanceId = st.instance_id or State.Native.InstanceToken
    State.Native.ConfigGen = tonumber(st.config_gen) or State.Native.ConfigGen
    State.Native.MultGen = tonumber(st.mult_gen) or State.Native.MultGen
    State.Native.InitRetryAttempts = 0
    State.Native.InitRetryNextTick = 0
    State.Native.InitRetryLastReason = "ok"
    State.Native.ReenableAttempts = 0
    State.LastConfigSig = ""
    State.LastMultSig = ""
    State.DegradedMode = false
    -- AUDIT-09: a successful native init clears only native-unavailability reasons;
    -- a fail-closed CONFIG reason must survive so a broken config keeps the mod OFF.
    if State.FallbackDisabledReason
        and State.FallbackDisabledReason:find("^native_hook_unavailable:") then
        State.FallbackDisabledReason = nil
    end
    -- L27: this run's stats.txt is authoritative once the hook is armed.
    os.remove(prev_stats_path)
    if not State.Native.AbiOk then
        State.Native.NonLatchingBlock = "native_disarmed"
        log(string.format("Native ProcessLocalScriptFunction pre-hook registered but ABI is not currently usable (ue4ss=%s, abi_status=%s, instance=%s); scaling idle, auto-recovery polling enabled.",
            tostring(st.ue4ss_version or "?"), tostring(State.Native.AbiStatus), tostring(st.instance_id or "?")))
        return true
    end
    log(string.format("Native ProcessLocalScriptFunction pre-hook armed (ue4ss=%s, abi=%s, instance=%s).",
        tostring(st.ue4ss_version or "?"), State.Native.AbiStatus, tostring(st.instance_id or "?")))
    return true
end

-- HIGH-4: retry init_native_hook from sync_state with exponential backoff instead
-- of requiring the (usually disabled) UE4SS console `sizescore reload`.
-- dll_missing / missing_exports are terminal-until-environment-changes causes:
-- they are re-checked at most every ~30 s, not on every tick.
local function native_init_retry_delay_ticks(reason)
    local r = tostring(reason or "")
    if r:find("dll_missing", 1, true) or r:find("missing_exports", 1, true) then
        return INIT_RETRY_HARD_DELAY_TICKS
    end
    local attempts = math.max(1, State.Native.InitRetryAttempts or 0)
    local delay = INIT_RETRY_BASE_TICKS
    for _ = 2, attempts do
        delay = delay * 2
        if delay >= INIT_RETRY_MAX_DELAY_TICKS then return INIT_RETRY_MAX_DELAY_TICKS end
    end
    return math.min(INIT_RETRY_MAX_DELAY_TICKS, delay)
end

local function schedule_native_init_retry(reason)
    local cause = tostring(reason or State.Native.InitRetryLastReason or "unknown")
    State.Native.InitRetryAttempts = (State.Native.InitRetryAttempts or 0) + 1
    local delay = native_init_retry_delay_ticks(cause)
    State.Native.InitRetryNextTick = State.SyncTick + delay
    State.Native.InitRetryLastReason = cause
    log_once("native_init_retry:" .. cause,
        "WARNING: Native pre-hook unavailable (" .. cause .. "); will retry automatically with backoff (no console needed).")
    if State.Native.InitRetryAttempts % INIT_RETRY_LOG_EVERY == 0 then
        local seconds = math.floor((delay * 250) / 100) / 10
        log(string.format("Native pre-hook init retry #%d scheduled in %.1f s (reason=%s).",
            State.Native.InitRetryAttempts, seconds, cause))
    end
end

-- Calls init_native_hook (pcall-protected) and schedules the next automatic retry
-- when it did not succeed. Used at boot, from sync_state and by `sizescore reload`.
local function try_init_native_hook()
    local ok, err = pcall(init_native_hook)
    if not ok then
        State.Native.InitRetryLastReason = "init_error:" .. tostring(err)
        handle_native_unavailable(State.Native.InitRetryLastReason)
        log("WARNING: Native pre-hook init raised an error: " .. tostring(err))
    end
    if not State.Native.Loaded and not State.Native.RestartRequired then
        schedule_native_init_retry(State.Native.InitRetryLastReason)
    end
    return State.Native.Loaded
end

-- HIGH-4: driven from sync_state (the existing 250 ms loop; never a busy loop).
local function maybe_retry_native_init()
    if State.Native.Loaded or State.Native.RestartRequired then return end
    if State.FallbackDisabledReason ~= nil
        and (State.FallbackDisabledReason == "internal_error"
            or State.FallbackDisabledReason == "native_config_write_failed"
            or State.FallbackDisabledReason == "native_multipliers_stale") then
        return -- terminal fail-closed latch: a retry must not resurrect scaling
    end
    if State.SyncTick < (State.Native.InitRetryNextTick or 0) then return end
    local attempt_no = (State.Native.InitRetryAttempts or 0) + 1
    if attempt_no <= 3 or attempt_no % INIT_RETRY_LOG_EVERY == 0 then
        log(string.format("Native pre-hook init retry (attempt %d, reason=%s).",
            attempt_no, tostring(State.Native.InitRetryLastReason or "unknown")))
    end
    try_init_native_hook()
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

-- AUDIT-05: ownership proof for an object that is supposed to belong to a world.
-- During a transition a globally found object may still be the previous/other
-- GameInstance's instance; comparing worlds is the only ownership evidence available
-- from Lua without touching engine internals.
local function object_in_world(obj, world_hex)
    if not is_valid(obj) or world_hex == nil then return false end
    local ok, w = pcall(function() return obj:GetWorld() end)
    if not ok or not is_valid(w) then return false end
    local hex = addr_hex(w)
    return hex ~= nil and hex == world_hex
end

-- M1: resolve the live session subsystem from the current GameState/GameInstance
-- instead of trusting FindFirstOf (which can return a CDO or an object belonging
-- to another GameInstance). Re-resolved on every session-cache refresh.
local function resolve_session_subsystem(gs)
    local sub = nil
    local world_hex = nil
    if is_valid(gs) then
        pcall(function()
            local w = gs:GetWorld()
            if is_valid(w) then world_hex = addr_hex(w) end
        end)
        pcall(function()
            local sbl = StaticFindObject("/Script/Engine.Default__SubsystemBlueprintLibrary")
            local sub_cls = StaticFindObject("/Script/OnlineSubsystemBlueprints.OnlineSessionSubsystem")
            if is_valid(sbl) and is_valid(sub_cls) then
                local candidate = sbl:GetGameInstanceSubsystem(gs, sub_cls)
                if is_valid(candidate) then sub = candidate end
            end
        end)
    end
    if is_valid(sub) then
        -- The subsystem was resolved THROUGH this GameState, so it belongs to this
        -- GameInstance by construction; when the world is readable, verify it anyway.
        if world_hex == nil or object_in_world(sub, world_hex) then
            return sub
        end
        log_once("session_subsystem_world_mismatch",
            "WARNING: session subsystem resolved through the GameState lives in a different world; treating session policy as unverified (fail-closed).")
        return nil
    end
    -- AUDIT-05: a global search cannot prove WHICH GameInstance the object belongs to.
    -- It used to be accepted unconditionally, so during a world transition a valid
    -- object from another/previous world could supply this world's privacy and
    -- no-mods policy. Accept it only when it is provably in the current world;
    -- otherwise the session state is ambiguous and scaling must stay blocked.
    local fallback = FindFirstOf("OnlineSessionSubsystem")
    if is_valid(fallback) then
        if object_in_world(fallback, world_hex) then
            return fallback
        end
        log_once("session_subsystem_unowned",
            "WARNING: OnlineSessionSubsystem was only found through a global search and cannot be proven to belong to the current world; treating session policy as unverified (fail-closed).")
        return nil
    end
    return nil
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
    -- AUDIT-11: the PlayerArray property access must be inside the protected region
    -- (a throwing getter used to escape here) and the count must be a finite integer
    -- in range before it is treated as a player count.
    if is_valid(gs) then
        local ok_cnt, cnt = pcall(function()
            local arr = gs.PlayerArray
            if arr == nil then return nil end
            return arr:GetArrayNum()
        end)
        if ok_cnt and type(cnt) == "number" and cnt == math.floor(cnt) and cnt >= 0
            and cnt <= MAX_ROSTER_ENTRIES then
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
            -- AUDIT-08: accept ONLY a real boolean or an exact supported serialized
            -- token. The old fallback substring-matched "true" anywhere in the text
            -- (e.g. "untrue" passed the privacy gate). Unknown -> nil, which the
            -- policy reports as privacy_unknown_blocked.
            local raw_bool = nil
            local raw_text = nil
            pcall(function()
                local b = setting_struct.Data.AsBool
                if type(b) == "boolean" then raw_bool = b end
            end)
            if raw_bool == nil then
                local v_str = converted_string(setting_struct)
                if type(v_str) == "string" then raw_text = v_str end
            end
            local parsed = SizeMath.parse_private_setting(raw_bool, raw_text)
            if type(parsed) == "boolean" then info.is_private = parsed end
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
    -- AUDIT-11: the property access belongs INSIDE the protected region; a throwing
    -- PlayerArray getter must not escape this cache helper.
    if is_valid(gs) then
        local ok_n, n = pcall(function()
            local arr = gs.PlayerArray
            if arr == nil then return nil end
            return arr:GetArrayNum()
        end)
        if ok_n and type(n) == "number" and n == math.floor(n) and n >= 0 and n <= MAX_ROSTER_ENTRIES then
            player_count = n
        end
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
    -- AUDIT-16: an ALLOW decision is short-lived (2 ticks). A privacy/no-mods change
    -- that does not alter the phase, player count or GameState is therefore revoked
    -- well inside the documented interval, and a config/settings-source change
    -- invalidates the cache immediately.
    local ttl = (phase == 2 and cache.info and cache.info.has_session and State.PolicyAllowed)
        and SESSION_CACHE_TICKS_ACTIVE
        or SESSION_CACHE_TICKS_LOBBY
    local stale_time = (not cache.info) or ((State.SyncTick - (cache.tick or 0)) >= ttl)
    local stale_players = (cache.players ~= player_count)
    local stale_phase = (cache.phase ~= phase) or (cache.mode ~= mode)
    local stale_source = (cache.source ~= State.SettingsSource)
    if force or stale_time or stale_players or stale_phase or stale_source
        or not gs_addr or cache.gs_addr ~= gs_addr then
        local fresh = read_session_info(gs, pc)
        -- M3: track the session history for this world. An online session that was
        -- ever seen means a later "no session" read is a transient gap, never
        -- offline play.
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
        cache.source = State.SettingsSource
    end
    local info = cache.info
    if type(info) == "table" then
        info.saw_session = State.SawSession == true
        info.no_session_streak = State.NoSessionStreak or 0
    end
    return info
end

-- AUDIT-26: build the body-variation size map for the CURRENT GameState as a fresh
-- snapshot, then swap it in. The old code accumulated entries into a persistent map
-- that survived world changes (a missing class kept the previous world's size) and
-- stopped re-indexing after the first partially loaded array (late rows stayed
-- unindexed). Re-indexing now happens when either array changes (address/length
-- signature) or at a bounded retry rate while the map is still partial.
local function load_variations_from_gs(gs)
    if not is_valid(gs) then return false end

    -- AUDIT-12: the snapshot belongs to ONE GameState. A new world drops the cached
    -- map, the "last known good" recovery copy and the loaded flag immediately, so
    -- another world's sizes can never survive a transition.
    local gs_hex = addr_hex(gs) or "?"
    if State.VariationOwner ~= gs_hex then
        State.VariationOwner = gs_hex
        State.ClassSizeMap = {}
        State.ClassMetaCache = {}
        State.VariationGoodMap = nil
        State.VariationGoodTick = nil
        State.VariationsLoaded = false
        State.VariationSig = nil
        State.VariationLastIndexed = 0
    end

    local function array_len(arr)
        if not arr then return nil end
        local ok_n, n = pcall(function() return arr:GetArrayNum() end)
        if not ok_n or type(n) ~= "number" or n ~= math.floor(n) or n < 0 or n > MAX_ROSTER_ENTRIES then
            return nil
        end
        return n
    end

    local survivor_len = array_len(gs.SurvivorVariations)
    local mini_len = array_len(gs.MiniSurvivors)
    local sig = tostring(addr_hex(gs.SurvivorVariations) or "?") .. ":" .. tostring(survivor_len)
        .. "|" .. tostring(addr_hex(gs.MiniSurvivors) or "?") .. ":" .. tostring(mini_len)
    local changed = (sig ~= State.VariationSig)
    local retry_due = (State.SyncTick - (State.VariationRetryTick or -100)) >= SURVIVOR_GEOM_REFRESH_TICKS
    if not changed then
        -- AUDIT-26: no re-walk of the arrays when nothing changed and the last
        -- index already succeeded; bounded retry while the map is still partial.
        if State.VariationLastIndexed > 0 and not retry_due then return false end
        if State.VariationLastIndexed == 0 and State.VariationSig == sig and not retry_due then return false end
    end

    local built = {}
    local count = 0
    local ingest_errors = 0
    local function ingest(arr, len)
        if len == nil then
            -- A missing/unreadable array is a partial traversal, not a valid empty one.
            ingest_errors = ingest_errors + 1
            return
        end
        for i = 1, len do
            local ok_item = pcall(function()
                local item = arr[i]
                local cls = item.Class_2_122E65BB4F4033C2254DE1B1CBBC67DA
                local txt = item.ShowText_5_121F4DEB4CBC58F3C3591CA00A436D2B
                if is_valid(cls) then
                    local cls_name = cls:GetFullName()
                    local show_str = txt and txt:ToString() or ""
                    local sz = SizeMath.parse_size_from_show_text(show_str) or SizeMath.parse_size_from_class_name(cls_name)
                    if sz and cls_name ~= "" then
                        -- Deterministic snapshot content: the first indexed row for a
                        -- class wins, so a partial array cannot flip the map.
                        if built[cls_name] == nil then
                            built[cls_name] = sz
                            count = count + 1
                        end
                    end
                end
            end)
            if not ok_item then ingest_errors = ingest_errors + 1 end
        end
    end

    ingest(gs.SurvivorVariations, survivor_len)
    ingest(gs.MiniSurvivors, mini_len)

    State.VariationSig = sig
    State.VariationRetryTick = State.SyncTick

    -- AUDIT-12: a traversal that raised an error (unreadable array, throwing item)
    -- is FAILED/partial - it must never replace a previously valid snapshot, and it
    -- must not claim to be loaded. Retry at the bounded rate.
    if ingest_errors > 0 then
        State.VariationLastIndexed = 0
        log_once("variables_index_partial",
            "WARNING: body-variation indexing failed partially (" .. tostring(ingest_errors) ..
            " unreadable entries); keeping the last known-good size map and retrying (status.txt variables_indexed=" ..
            tostring(State.VariablesIndexed or 0) .. ").")
        return false
    end

    State.VariationLastIndexed = count
    if count > 0 then
        -- AUDIT-26: swap the per-GameState map as a snapshot and drop class metadata
        -- caches so every class re-resolves against the new world's data.
        State.ClassSizeMap = built
        State.ClassMetaCache = {}
        State.VariationsLoaded = true
        State.VariablesIndexed = count
        State.VariationGoodMap = built
        State.VariationGoodTick = State.SyncTick
        dlog("Indexed " .. tostring(count) .. " body variations (snapshot swapped).")
        return true
    end

    -- Complete traversal with zero rows. This is only trustworthy when no previous
    -- good snapshot exists for this GameState, or when it is old enough that the
    -- game has had ample time to populate the arrays (late-loading arrays are the
    -- normal case, so the last known-good map is preserved for a bounded interval).
    local good = State.VariationGoodMap
    local good_tick = State.VariationGoodTick
    local within_grace = good ~= nil and good_tick ~= nil
        and (State.SyncTick - good_tick) <= VARIATION_EMPTY_GRACE_TICKS
    if within_grace then
        State.VariationLastIndexed = 0
        log_once("variables_indexed_zero_pending",
            "WARNING: body-variation arrays are still empty; keeping the last known-good size map for this world while retrying.")
        return false
    end
    -- Accept a genuinely empty map for this GameState.
    State.ClassSizeMap = built
    State.VariationGoodMap = nil
    State.VariationGoodTick = nil
    State.VariationsLoaded = false
    State.VariablesIndexed = 0
    log_once("variables_indexed_zero",
        "WARNING: indexed 0 body variations from GameState (SurvivorVariations/MiniSurvivors empty or the Blueprint property names changed); sizes fall back to class-name/geometry parsing and multipliers may stay 1.0 (status.txt variables_indexed=0).")
    return false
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

local function resolve_pawn_size(pawn, known_class)
    if not is_valid(pawn) then return nil, "" end
    local cls_name = ""
    local class_size = nil
    local cdo_hh = nil

    local cls = known_class
    if not cls then pcall(function() cls = pawn:GetClass() end) end
    if is_valid(cls) then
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
    local is_geometry = false
    if class_size then
        local cap_ratio = 1.0
        if hh and cdo_hh and cdo_hh > 1.0 and math.abs(hh - cdo_hh) > 0.5 then
            cap_ratio = hh / cdo_hh
        end
        eff_size = math.floor(class_size * cap_ratio * actor_sz * 100 + 0.5) / 100
    else
        eff_size = SizeMath.compute_scale_from_geometry(hh, mesh_sx, actor_sz) or 1.0
        is_geometry = true
    end
    return eff_size, cls_name, is_geometry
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

local function get_possessed_pawn(ps)
    local ok, pawn = pcall(function() return ps:GetPawn() end)
    if ok and is_valid(pawn) then return pawn end
    ok, pawn = pcall(function() return ps.PawnPrivate end)
    if ok and is_valid(pawn) then return pawn end

    -- Some respawns expose the controller's new pawn before PawnPrivate is
    -- readable. Require the controller to own this exact PlayerState.
    local owner_ok, controller = pcall(function() return ps:GetPlayerController() end)
    if owner_ok and is_valid(controller) then
        local ctrl_ok, ctrl_ps, ctrl_pawn = pcall(function()
            return controller.PlayerState, controller.Pawn
        end)
        if ctrl_ok and addr_hex(ctrl_ps) == addr_hex(ps) and is_valid(ctrl_pawn) then
            return ctrl_pawn
        end
    end
end

local function get_survivor_class(pawn)
    if not is_valid(pawn) then return nil end
    local ok, cls, name = pcall(function()
        local current = pawn:GetClass()
        if is_valid(current) then return current, current:GetFullName() end
    end)
    if not ok or not cls or type(name) ~= "string" or name:find("Hunter", 1, true) then return nil end
    if State.ClassSizeMap[name] or name:find("Survivor", 1, true) or name:find("Cube_", 1, true) then
        return cls
    end
    local survivor_base = StaticFindObject("/Game/BluePrints/cLeon/BP_FirstPersonCharacter_cLeon_Character_Survivor.BP_FirstPersonCharacter_cLeon_Character_Survivor_C")
    if is_valid(survivor_base) then
        local inherits, result = pcall(function() return pawn:IsA(survivor_base) end)
        if inherits and result == true then return cls end
    end
end

local function get_selected_body_size(ps)
    local ok, name = pcall(function()
        local body = ps.CurrentBodyClass
        if is_valid(body) then return body:GetFullName() end
    end)
    if not ok or type(name) ~= "string" then return nil end
    local size = State.ClassSizeMap[name]
    if not size and (name:find("Survivor", 1, true) or name:find("Cube_", 1, true)) then
        size = SizeMath.parse_size_from_class_name(name)
    end
    return size, name
end

-- AUDIT-11/17: roster refresh. Returns true when the roster was read successfully.
-- A failed PlayerArray read is NOT a trustworthy empty roster: the previous roster
-- is kept, RosterReadOk=false stops scaling and the caller applies the AUDIT-04
-- bounded lease lifetime instead of publishing an empty/partial roster.
-- Take one possession snapshot for each active PlayerState. Mode 3 leaves
-- survivor bodies behind when controllers switch to hunters or spectators.
-- For those targets the game's CurrentBodyClass still gives the selected size.
local function refresh_survivors(gs, force, phase, mode, has_auth, pc, world)
    local active_ps = {}
    local active_pawns = {}
    local active_ps_read = false
    local roster_parts = {}
    local current_pawn_by_ps = {}
    local world_hex = addr_hex(world)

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
            local sz, cls_name, is_geom = resolve_pawn_size(my_pawn)
            if sz then
                next_client[ps_hex] = {
                    ps = my_ps,
                    size = sz,
                    mult = apply_mult_hysteresis(ps_hex, SizeMath.resolve_multiplier(sz, Config, cls_name), is_geom),
                    class_name = cls_name,
                    label = get_player_label(my_ps, cls_name),
                }
            end
        end
        State.LastSizeByPS = next_client
        State.CurrentPawnByPS = {}
        State.RosterReadOk = true
        -- LOW-4: the client branch must prune ALL caches the host branch prunes
        -- (it used to clear only FallbackCarry, leaking stale hysteresis/degraded
        -- multipliers for players that are gone).
        for ps_hex in pairs(State.FallbackCarry) do
            if not next_client[ps_hex] then State.FallbackCarry[ps_hex] = nil end
        end
        for ps_hex in pairs(State.FallbackMultByPS) do
            if not next_client[ps_hex] then State.FallbackMultByPS[ps_hex] = nil end
        end
        for ps_hex in pairs(State.MultMemory) do
            if not next_client[ps_hex] then State.MultMemory[ps_hex] = nil end
        end
        return true
    end

    -- AUDIT-11: read the property, the length and every entry inside ONE protected
    -- operation. `gs.PlayerArray` used to be touched in the `if` CONDITION, so a
    -- throwing getter escaped this pcall and aborted the whole sync_state (after three
    -- such ticks the generic internal_error disarm replaced the recoverable
    -- roster_unreadable path). The property type, the length type, its integrality and
    -- its range are all validated before a single slot is touched.
    -- AUDIT-10: a slot that yields a VALID object without a readable address is a
    -- transient address failure, not a departed player. Publishing the shortened list
    -- would be a partial authoritative roster (and produce missing_entry later), so
    -- such a read is rejected and retried; a genuinely departed player is simply not
    -- present in the array (or is an invalid object) and is removed normally.
    local function read_player_roster()
        local ps_map, pawn_map, pawn_hex_map, parts = {}, {}, {}, {}
        local ok_read, read_err = pcall(function()
            local arr = gs.PlayerArray
            if arr == nil then error("no PlayerArray") end
            local n = arr:GetArrayNum()
            if type(n) ~= "number" or n ~= math.floor(n) or n < 0 or n > MAX_ROSTER_ENTRIES then
                error("bad array length")
            end
            for i = 1, n do
                local ps = arr[i]
                local ps_hex = addr_hex(ps)
                if ps_hex then
                    ps_map[ps_hex] = ps
                    local pawn = get_possessed_pawn(ps)
                    pawn_map[ps_hex] = pawn
                    local pawn_hex = addr_hex(pawn)
                    pawn_hex_map[ps_hex] = pawn_hex or "0"
                    -- AUDIT-09: in mode 3 a detached survivor body keeps its size in
                    -- PlayerState.CurrentBodyClass. The class identity must be part of
                    -- the change signature, otherwise a body change with unchanged
                    -- PlayerState/Pawn addresses stays invisible until the next full
                    -- scan (SURVIVOR_GEOM_REFRESH_TICKS), delaying e.g. 45 -> 63.
                    local body_id = "-"
                    if mode == 3 and phase == MODE3_BODY_CLASS_PHASE then
                        local body_size, body_name = get_selected_body_size(ps)
                        if body_name then body_id = body_name end
                        if body_size then body_id = body_id .. "@" .. tostring(body_size) end
                    end
                    parts[#parts + 1] = ps_hex .. ":" .. (pawn_hex or "0") .. ":" .. body_id
                elseif is_valid(ps) then
                    error("transient_playerstate_address")
                end
            end
        end)
        return ok_read, ps_map, pawn_map, pawn_hex_map, parts, read_err
    end

    if is_valid(gs) then
        local ok_read, ps_map, pawn_map, pawn_hex_map, parts, read_err = read_player_roster()
        if not ok_read then
            -- AUDIT-10: one bounded retry before declaring the roster unreadable.
            dlog("roster read failed (" .. tostring(read_err) .. "); retrying once")
            ok_read, ps_map, pawn_map, pawn_hex_map, parts = read_player_roster()
        end
        if ok_read then
            active_ps_read = true
            active_ps = ps_map
            active_pawns = pawn_map
            current_pawn_by_ps = pawn_hex_map
            roster_parts = parts
        end
    end

    if not active_ps_read then
        -- AUDIT-11: keep the previous roster; treat this as an unreadable roster
        -- (the caller stops scaling and lets the native lease expire).
        if State.RosterReadOk ~= false then
            log_once("roster_read_failed",
                "WARNING: GameState.PlayerArray could not be read; keeping the previous roster, scaling OFF (bounded by the native lease).")
        end
        State.RosterReadOk = false
        State.LastRosterSig = ""
        return false
    end
    State.RosterReadOk = true
    table.sort(roster_parts)
    local roster_sig = table.concat(roster_parts, "|")
    local roster_changed = (roster_sig ~= State.LastRosterSig)
    local geom_due = (phase == 1 or phase == 2) and ((State.SyncTick - State.LastFullSurvivorTick) >= SURVIVOR_GEOM_REFRESH_TICKS)

    local next_by_ps = {}
    if force or roster_changed or geom_due then
        State.LastFullSurvivorTick = State.SyncTick
        State.LastRosterSig = roster_sig

        for ps_hex, ps in pairs(active_ps) do
            local pawn = active_pawns[ps_hex]
            local size, class_name, geometry
            if pawn then
                local pawn_world = nil
                pcall(function() pawn_world = addr_hex(pawn:GetWorld()) end)
                local cls = (not world_hex or not pawn_world or pawn_world == world_hex)
                    and get_survivor_class(pawn)
                if cls then size, class_name, geometry = resolve_pawn_size(pawn, cls) end
            end
            if not size and mode == 3 and phase == 2 then
                size, class_name = get_selected_body_size(ps)
            end
            if size then
                next_by_ps[ps_hex] = {
                    ps = ps,
                    size = size,
                    mult = apply_mult_hysteresis(ps_hex,
                        SizeMath.resolve_multiplier(size, Config, class_name), geometry),
                    class_name = class_name,
                    label = get_player_label(ps, class_name),
                }
            end
        end
    else
        -- Steady-state fast path: reconcile existing entries against active PlayerArray
        -- and drop rows whose possession moved to a different pawn.
        for ps_hex, info in pairs(State.LastSizeByPS) do
            if is_valid(info.ps) and active_ps[ps_hex] then
                local current = current_pawn_by_ps[ps_hex]
                local old_hex = State.CurrentPawnByPS and State.CurrentPawnByPS[ps_hex]
                if current == nil or old_hex == nil or current == old_hex then
                    next_by_ps[ps_hex] = info
                end
            end
        end
    end

    State.CurrentPawnByPS = current_pawn_by_ps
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
    return true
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

-- HIGH-2: derive restart/fatal state ONLY from the native latch fields
-- (restart_required=1 or restart_kind abi/data). abi_ok is CURRENT ability, so a
-- lone abi_ok=0 is a soft, auto-recovering disarmed state, never a latch.
local function apply_latched_native_state(st, path)
    if not st then return false end
    -- AUDIT-05: the restart latch produced by our own revoke CmdDisable is expected;
    -- it must not be converted into a terminal "restart the game" state.
    if State.Native.Revoked then
        if stats_identity_ok(st, path or STATS_PATH) then
            -- AUDIT-08: even this diagnostics-only path may not absorb a stale file.
            if accept_stats_snapshot(st) then
                State.Native.InstanceReady = true
                absorb_native_stats(st, false)
            end
        end
        return false
    end
    if not stats_identity_ok(st, path or STATS_PATH) then
        log_once("foreign_stats_instance",
            "WARNING: stats.txt instance_id does not match this game instance; ignoring foreign/stale native state.")
        return false
    end
    -- AUDIT-08: THE freshness rule runs before any snapshot mutates diagnostics,
    -- latches, acknowledgements or the effective state on this background path too.
    -- A stale same-instance file can therefore never move LastStatsSeq backwards.
    if not accept_stats_snapshot(st) then
        return false
    end
    State.Native.HealthKnown = true
    -- AUDIT-12: a stats snapshot with our per-process token also confirms that the
    -- instance directory/identity handshake is complete.
    State.Native.InstanceReady = true
    absorb_native_stats(st, true)

    -- M9/HIGH-3: foreign IPC file -> non-latching block (forces a fresh push).
    if handle_foreign_instance_status(st) then
        return false
    end
    -- AUDIT-12: the native side does not know our instance directory yet.
    if st.last_cmd_status == "no_instance" then
        State.Native.NonLatchingBlock = "instance_not_ready"
        State.Native.InstanceReady = false
        return false
    end
    -- AUDIT-11: the roster file was unreadable; state did not advance.
    if st.last_cmd_status == "mult_unreadable" then
        State.Native.NonLatchingBlock = "mult_unreadable"
        State.LastMultSig = ""
        return false
    end

    -- Transient blocks clear automatically once the native side reports a good
    -- snapshot again (no_instance / mult_unreadable / soft ABI disarm).
    local status_token = st.last_cmd_status
    if status_token == "ok" or status_token == "reenabled" then
        local b = State.Native.NonLatchingBlock
        if b == "native_disarmed" then
            clear_soft_disarm_on_recovery(true)
            State.Status.LastWriteTick = -100
        elseif b == "instance_not_ready" or b == "mult_unreadable" then
            State.Native.NonLatchingBlock = nil
            State.Status.LastWriteTick = -100
        end
    end

    local kind = normalize_restart_kind(st.restart_kind)
    local restart_required = (st.restart_required == "1")
    if kind == "data" then
        st = refresh_after_data_reenable(st, path) or st
        kind = normalize_restart_kind(st.restart_kind)
        restart_required = (st.restart_required == "1")
    end

    if kind == "abi" or restart_required then
        -- Genuine latch: keep CmdDisable + "restart the game" here only.
        if State.Native.Disable then pcall(State.Native.Disable) end
        State.Native.RestartRequired = true
        handle_native_unavailable("runtime_abi:" .. tostring(st.abi_status or "error"))
        return false
    end
    if kind == "data" then
        -- Recoverable data-only quarantine that CmdReenable could not clear:
        -- NON-terminal, auto-retried; never CmdDisable.
        State.Native.NonLatchingBlock = "native_data_latch"
        log_once("native_data_latch",
            "WARNING: Native data-only latch could not be reset (CmdReenable); scaling OFF (reason=native_data_latch, auto-retry active).")
        return false
    end

    -- Latch cleared: the re-enable budget is usable again (LOW-14b).
    if State.Native.NonLatchingBlock == "native_data_latch" then
        State.Native.NonLatchingBlock = nil
        State.Status.LastWriteTick = -100
    end
    State.Native.AbiOk = (st.abi_ok == "1")
    State.Native.AbiStatus = tostring(st.abi_status or (State.Native.AbiOk and "ok" or "not_ok"))
    -- AUDIT-15: a fresh health snapshot that still reports enabled=1 for the
    -- acknowledged payload confirms the effective state is in force.
    if State.Native.AbiOk and st.enabled == "1"
        and State.Native.ConfigAckedEnabled == 1 and State.Native.MultAckedEnabled == 1 then
        State.Native.EffectiveTick = State.SyncTick
    end
    clear_soft_disarm_on_recovery(State.Native.AbiOk)
    return true
end

-- AUDIT-04/10/12: native status tokens that still permit treating the submitted
-- generation as accepted (they describe auxiliary commands, not a rejected sync).
local BENIGN_ACK_STATUSES = {
    ok = true,
    reenabled = true,
}

local function verify_native_sync(field_name, expected_val, kind, enabled_flag)
    -- AUDIT-05: while the native state is revoked (CmdDisable issued after an
    -- authority/world transition) no command is processed and the latch reported by
    -- our own CmdDisable must not be mistaken for an ABI fault. recover_from_revoke
    -- clears this flag after CmdReenable.
    if State.Native.Revoked then
        return false, "native_state_revoked"
    end
    -- AUDIT-07/08: one call that (a) proves CmdWriteStats actually produced a new
    -- stats.txt for THIS instance and (b) applies the single freshness rule.
    local proved, proved_st = native_write_stats_proved()
    if not proved then
        if proved_st == "foreign_stats_instance" then
            log_once("foreign_stats_instance",
                "WARNING: stats.txt instance_id does not match this game instance; ignoring foreign/stale native ack.")
        end
        return false, proved_st
    end
    -- An accepted CmdWriteStats refreshes the native lease; record it so the
    -- keep-alive logic does not double-refresh.
    State.Native.LeaseLastRefreshTick = State.SyncTick
    local st = proved_st
    absorb_native_stats(st, true)

    -- M9/HIGH-3: native rejected our IPC file as belonging to another instance.
    if handle_foreign_instance_status(st) then
        return false, "foreign_instance_config"
    end

    -- AUDIT-12: the native side does not know our instance yet (directory/identity
    -- not established) -> transient non-latching condition.
    if st.last_cmd_status == "no_instance" then
        State.Native.NonLatchingBlock = "instance_not_ready"
        State.Native.InstanceReady = false
        return false, "no_instance"
    end
    -- AUDIT-11: the native side could not read the roster file -> data-class
    -- failure that does NOT advance state. Force a rewrite and stay OFF this tick.
    if st.last_cmd_status == "mult_unreadable" then
        State.Native.NonLatchingBlock = "mult_unreadable"
        State.LastMultSig = ""
        return false, "mult_unreadable"
    end

    -- HIGH-2: only restart_required / restart_kind may latch.
    local kind_now = normalize_restart_kind(st.restart_kind)
    local restart_required = (st.restart_required == "1")
    if kind_now == "data" then
        st = refresh_after_data_reenable(st, STATS_PATH) or st
        kind_now = normalize_restart_kind(st.restart_kind)
        restart_required = (st.restart_required == "1")
    end
    if kind_now == "data" then
        State.Native.NonLatchingBlock = "native_data_latch"
        log_once("native_data_latch",
            "WARNING: Native data-only latch could not be reset (CmdReenable); scaling OFF (reason=native_data_latch, auto-retry active).")
        return false, "abi_disarmed_data"
    end
    if kind_now == "abi" or restart_required then
        if State.Native.Disable then pcall(State.Native.Disable) end
        State.Native.RestartRequired = true
        handle_native_unavailable("runtime_abi:" .. tostring(st.abi_status or "error"))
        return false, "abi_disarmed"
    end
    if st.abi_ok ~= "1" then
        -- HIGH-2: current ability is false but nothing latched: soft-disarm for
        -- this tick, keep polling, recover automatically once native re-verifies.
        State.Native.NonLatchingBlock = "native_disarmed"
        return false, "native_abi_not_ready"
    end

    if st[field_name] ~= tostring(expected_val) then
        local status = st.last_cmd_status
        if status == "missing_prop_identity" then
            -- Property-identity drift is recoverable/retryable state, not a
            -- permanent latch: never CmdDisable from here (HIGH-2).
            State.Native.NonLatchingBlock = "missing_prop_identity"
            log_once("missing_prop_identity",
                "WARNING: Native side reports missing_prop_identity (property-layout drift); scaling stays idle and is retried automatically.")
            return false, "missing_prop_identity"
        end
        return false, "gen_mismatch:" .. tostring(status or "unknown")
    end
    if not BENIGN_ACK_STATUSES[st.last_cmd_status] then
        return false, "cmd_status:" .. tostring(st.last_cmd_status)
    end

    -- Retire transient blocks only after the current generation is accepted.
    if State.Native.NonLatchingBlock == "foreign_instance_config" then
        State.Native.NonLatchingBlock = nil
        State.Status.LastWriteTick = -100
        log_once("foreign_config_recovered",
            "Native side accepted this instance's IPC file again; scaling may resume after a fresh policy check.")
    end
    local transient = {
        missing_prop_identity = true,
        instance_not_ready = true,
        mult_unreadable = true,
        native_disarmed = true,
    }
    if transient[State.Native.NonLatchingBlock] then
        if State.Native.NonLatchingBlock == "native_disarmed" then
            clear_soft_disarm_on_recovery(true)
        else
            State.Native.NonLatchingBlock = nil
        end
        State.Status.LastWriteTick = -100
    end
    State.Native.InstanceReady = true
    State.Native.AbiOk = true
    clear_soft_disarm_on_recovery(true)
    return true, nil
end

-- H1/MED-16: consecutive native IPC write failures must not fail open.
--   * enabled_flag == 0 while the native side was last armed with 1: cannot tell
--     it to stop -> CmdDisable after NATIVE_WRITE_FAIL_DISARM_COUNT failures;
--   * enabled_flag == 1 while the native side was last armed with 1: it keeps
--     scaling with the previous table (MED-16). multipliers.cfg -> stale table,
--     config.cfg -> stale config: disarm with the matching reason.
local function note_native_write_result(ok, enabled_flag, kind)
    if ok then
        State.Native.WriteFailStreak = 0
        return true
    end
    State.Native.WriteFailStreak = State.Native.WriteFailStreak + 1
    if State.Native.LastPushedEnabled == 1
        and State.Native.WriteFailStreak >= NATIVE_WRITE_FAIL_DISARM_COUNT
        and not State.Native.WriteFailDisarmed then
        if enabled_flag == 0 then
            disarm_native("native_config_write_failed",
                "Native IPC write failed " .. tostring(State.Native.WriteFailStreak) ..
                " times in a row while disabling scaling; called CmdDisable to latch a safe state")
        elseif kind == "multipliers" then
            disarm_native("native_multipliers_stale",
                "Native multipliers IPC write failed " .. tostring(State.Native.WriteFailStreak) ..
                " times in a row while scaling was enabled; native table is stale, called CmdDisable")
        else
            disarm_native("native_config_write_failed",
                "Native config IPC write failed " .. tostring(State.Native.WriteFailStreak) ..
                " times in a row while scaling was enabled; called CmdDisable to latch a safe state")
        end
    end
    return false
end

-- M9/AUDIT-12: instance_id is MANDATORY in every IPC payload. In isolated mode it
-- is our per-process token (known from startup); legacy fallback keeps the old
-- behaviour of stamping whatever identity the native side reported.
local function append_instance_id_line(lines)
    local id = State.Native.InstanceToken or State.Native.InstanceId
    if type(id) == "string" and id ~= "" then
        table.insert(lines, "instance_id=" .. id)
    end
end

-- AUDIT-01/04: choose the generation for the next IPC payload.
-- * The native side rejects DIFFERENT content that reuses a generation it already
--   accepted, and accepts identical content again with the same generation.
-- * When a command was written but its reply could not be read, the native side may
--   already have accepted that generation, so the next attempt must be strictly
--   greater than every generation we ever SENT - not only the acknowledged one.
local function next_payload_gen(last_acked, last_sent, last_sent_sig, sig)
    last_acked = tonumber(last_acked) or 0
    last_sent = tonumber(last_sent) or 0
    if last_sent_sig == sig and last_sent > last_acked then
        return last_sent -- identical content: safe idempotent retry of the same gen
    end
    return math.max(last_acked, last_sent) + 1
end

local function push_native_config(enabled_flag)
    if not State.Native.Loaded then return end
    -- AUDIT-05: a revoked state is re-enabled only through recover_from_revoke()
    -- (authority re-check + CmdReenable + fresh sync), never by a stale push.
    if State.Native.Revoked then return end
    if not State.Native.InstanceReady then return end
    -- Multi-instance safety: only the authority instance owns its instance config.
    if State.HasAuthority ~= true then return end
    local N = State.Native

    -- AUDIT-04: the reversible, direct native disable. When the native side may
    -- still be enabled but the effective policy wants it OFF, force an explicit
    -- disable payload regardless of content
    -- signatures, and stop trying after a small bounded number of attempts: the
    -- 6 s native lease then expires and the native side stops scaling on its own.
    local disarm_forced = false
    if enabled_flag == 0 and (N.ConfigAckedEnabled ~= 0 or N.DisarmPending) then
        if N.DisarmAttempts >= DISARM_MAX_ATTEMPTS then
            if not N.DisarmPending then N.DisarmPending = true end
            return
        end
        if not N.DisarmPending then
            N.DisarmPending = true
            N.DisarmSinceTick = State.SyncTick
            N.DisarmAttempts = 0
            N.DisarmConfirmed = false
        end
        disarm_forced = true
    elseif enabled_flag == 1 then
        N.DisarmPending = false
        N.DisarmAttempts = 0
        N.DisarmSinceTick = nil
    end

    local hu_hex, ps_hex, pts_hex = resolve_hunter_fn_and_props()
    local rounding = tostring(Config.rounding or "carry")
    local min_pts = tonumber(Config.min_points) or 0
    local sig = table.concat({ hu_hex, ps_hex, pts_hex, tostring(enabled_flag), rounding, tostring(min_pts) }, "|")
    -- AUDIT-03/04: a command whose reply was unreadable, or a generation that was sent
    -- but never acknowledged, is UNKNOWN state. The content signature must not suppress
    -- the fresh handshake in that case (a quick disable -> enable used to be swallowed
    -- here and the native side could stay disabled).
    local config_unresolved = N.ConfigAckUnknown
        or (tonumber(N.LastSentConfigGen) or 0) > (tonumber(N.ConfigGen) or 0)
    if not disarm_forced and not config_unresolved and sig == State.LastConfigSig then return end
    if State.SyncTick < (N.ConfigRetryNext or 0) then return end

    -- AUDIT-04: never reuse a generation the native side may already have accepted.
    local cand_gen = next_payload_gen(N.ConfigGen, N.LastSentConfigGen, N.LastSentConfigSig, sig)
    local lines = {
        "config_gen=" .. tostring(cand_gen),
        "hu_fn=" .. hu_hex,
        "ps_prop=" .. ps_hex,
        "pts_prop=" .. pts_hex,
        "enabled=" .. tostring(enabled_flag),
        "rounding=" .. rounding,
        "min_points=" .. tostring(math.floor(min_pts)),
    }
    -- M9: checksum covers ALL lines including instance_id.
    append_instance_id_line(lines)
    table.insert(lines, "checksum=" .. SizeMath.fnv1a_32_lines(lines))
    local payload = table.concat(lines, "\n") .. "\n"

    if disarm_forced then N.DisarmAttempts = N.DisarmAttempts + 1 end

    if not note_native_write_result(write_text_file(CONFIG_PATH, payload), enabled_flag, "config") then
        return
    end
    -- The payload is on disk and the native side may poll it even if the command
    -- below fails, so the sent generation is recorded BEFORE the command call.
    N.LastSentConfigGen = cand_gen
    N.LastSentConfigSig = sig
    local ok_cmd = pcall(N.Configure)
    if not ok_cmd then
        log("WARNING: Native CmdConfigure threw an error.")
        N.ConfigAckUnknown = true
        note_sync_failure("config", "configure_error")
        return
    end
    local ok_ack, ack_err = verify_native_sync("config_gen", cand_gen, "config", enabled_flag)
    if ok_ack then
        N.ConfigGen = cand_gen
        N.ConfigAckUnknown = false
        State.LastConfigSig = sig
        note_ack("config", enabled_flag, cand_gen)
        note_sync_success("config")
        if enabled_flag == 0 then
            N.DisarmAttempts = 0
            N.DisarmConfirmed = true
        end
        dlog("Pushed native config: " .. sig)
    else
        N.ConfigAckUnknown = true
        note_sync_failure("config", ack_err)
    end
end

local function push_native_multipliers(enabled_flag)
    if not State.Native.Loaded then return end
    if State.Native.Revoked then return end
    if not State.Native.InstanceReady then return end
    -- Multi-instance safety: only the authority instance owns its roster file.
    if State.HasAuthority ~= true then return end
    local N = State.Native
    -- AUDIT-04: the reversible disable is driven by the CONFIG payload only; while
    -- the native side has not acknowledged enabled=0 the roster must not keep
    -- refreshing the native lease (that would let a rejected disable survive).
    if enabled_flag == 0 and State.Native.ConfigAckedEnabled ~= 0 then return end
    -- AUDIT-11: a failed roster read must never be published as an empty/partial
    -- roster (that would let the native side advance to a round with no rows).
    if not State.RosterReadOk then return end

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
            -- AUDIT-18: every decimal field is emitted in the invariant format
            -- ('.' separator) regardless of the process locale.
            table.insert(payload_lines, string.format("ps=%s|%s|%s|%s", ps_hex,
                SizeMath.format_invariant(info.mult, 4),
                SizeMath.format_invariant(info.size, 4),
                info.label))
        end
    end
    -- M9: instance_id is part of the signed body (constant for this process).
    append_instance_id_line(payload_lines)
    local sig_body = table.concat(payload_lines, "\n") .. "\n"
    -- AUDIT-01: while the latest desired roster generation is unresolved (sent but
    -- not acknowledged, or the reply could not be read) the content signature must
    -- NOT suppress the retry. The old dedup matched the last ACKED signature and
    -- silently stopped retrying, so a roster acknowledged as B could keep scaling
    -- after the user returned to A, until the stale timer disarmed the hook.
    local mult_unresolved = N.MultAckUnknown or N.PendingMultGen ~= nil
        or (tonumber(N.LastSentMultGen) or 0) > (tonumber(N.MultGen) or 0)
    if not mult_unresolved and sig_body == State.LastMultSig then return end
    if State.SyncTick < (N.MultRetryNext or 0) then return end

    -- AUDIT-04: a generation the native side may already have accepted is never reused
    -- for different content; identical content may retry the same generation.
    local cand_gen = next_payload_gen(N.MultGen, N.LastSentMultGen, N.LastSentMultSig, sig_body)
    local full_lines = { "mult_gen=" .. tostring(cand_gen) }
    for _, l in ipairs(payload_lines) do
        table.insert(full_lines, l)
    end
    table.insert(full_lines, "checksum=" .. SizeMath.fnv1a_32_lines(full_lines))
    local body = table.concat(full_lines, "\n") .. "\n"

    if not note_native_write_result(write_text_file(MULTIPLIERS_PATH, body), enabled_flag, "multipliers") then
        return
    end
    -- Recorded before the command: the native side may poll the file even if the
    -- command fails, so this generation counts as "possibly accepted" from now on.
    N.LastSentMultGen = cand_gen
    N.LastSentMultSig = sig_body
    local ok_cmd = pcall(N.SyncMultipliers)
    if not ok_cmd then
        log("WARNING: Native CmdSyncMultipliers threw an error.")
        -- The file was written but never applied: the native side may still be
        -- scaling with the previous table (MED-16). Start the stale timer and keep
        -- the payload/generation open so the retry is not deduplicated away.
        N.PendingMultGen = cand_gen
        N.PendingMultSig = sig_body
        N.MultAckUnknown = true
        if N.PendingMultSinceTick == nil then
            N.PendingMultSinceTick = State.SyncTick
        end
        note_sync_failure("multipliers", "sync_multipliers_error")
        return
    end
    local ok_ack, ack_err = verify_native_sync("mult_gen", cand_gen, "multipliers", enabled_flag)
    if ok_ack then
        N.MultGen = cand_gen
        N.LastAckedMultGen = cand_gen
        N.PendingMultGen = nil
        N.PendingMultSig = nil
        N.MultAckUnknown = false
        N.PendingMultSinceTick = nil
        State.LastMultSig = sig_body
        N.LastRosterRowsSent = #keys
        -- AUDIT-15: remember the roster the native side actually accepted; the HUD
        -- and displayed multiplier must come from this snapshot, not the proposal.
        snapshot_acked_roster()
        note_ack("multipliers", enabled_flag, cand_gen)
        note_sync_success("multipliers")
    else
        -- MED-16: the generation was written but the ack did not advance. Keep a
        -- bounded timer so a permanently stale table is disarmed instead of scaled,
        -- and keep the exact payload/generation pair so the retry resends THIS roster.
        N.PendingMultGen = cand_gen
        N.PendingMultSig = sig_body
        N.MultAckUnknown = true
        if N.PendingMultSinceTick == nil then
            N.PendingMultSinceTick = State.SyncTick
        end
        note_sync_failure("multipliers", ack_err)
    end
end

-- MED-16/AUDIT-04: fail-closed on stale multipliers while scaling is wanted. If
-- the native side was already armed with enabled=1 and our latest multipliers
-- generation has stayed unacknowledged for MULT_STALE_DISARM_TICKS (~10 s), the
-- native keeps scaling players by a table we could not publish -> disarm instead
-- of showing ACTIVE. While the effective state is OFF the lease bound (AUDIT-04)
-- handles the stale table, so the terminal CmdDisable latch is not used.
local function enforce_multipliers_freshness()
    if State.Native.DesiredEnabled ~= 1 then return end
    if State.Native.PendingMultSinceTick == nil then return end
    if State.Native.LastPushedEnabled ~= 1 then
        -- Native never acked enabled=1, so it cannot be scaling yet: not stale.
        return
    end
    if State.Native.WriteFailDisarmed then return end
    local age = State.SyncTick - State.Native.PendingMultSinceTick
    if age < MULT_STALE_DISARM_TICKS then return end
    disarm_native("native_multipliers_stale",
        "Native multipliers generation stayed unacknowledged for " .. tostring(age) ..
        " ticks while scaling was enabled; native table is stale, called CmdDisable")
    State.Native.PendingMultGen = nil
    State.Native.PendingMultSinceTick = nil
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

local function update_hud(gs, pc, world, phase, mode_valid, allowed, desired_active)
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
    -- AUDIT-15: the PROPOSED row (Lua policy) and the ACKNOWLEDGED row (native) are
    -- kept separate; the displayed multiplier always comes from the acknowledged
    -- snapshot, and a pending difference is labelled instead of shown as effective.
    local proposed = my_ps_hex and State.LastSizeByPS[my_ps_hex] or nil
    local acked = my_ps_hex and native_acked_roster_entry(my_ps_hex) or nil
    local effective = native_effective_enabled()
    local count = 0
    for _ in pairs(State.LastSizeByPS) do count = count + 1 end
    local acked_count = 0
    for _ in pairs(State.Native.AckedRoster) do acked_count = acked_count + 1 end

    -- M15: never display ACTIVE while the native hook is disarmed/known-bad.
    local native_bad = (not State.DegradedMode)
        and (State.Native.RestartRequired or (State.Native.HealthKnown and State.Native.AbiOk == false))

    if native_bad then
        text_str = "SizeScore: OFF (native_disarmed)"
        col = { R = 0.88, G = 0.42, B = 0.42, A = 1.0 }
    elseif not allowed then
        if effective then
            -- AUDIT-04/15: native still acknowledged as enabled while a disable is
            -- in flight: say so instead of pretending the stop already happened.
            text_str = "SizeScore: OFF (native_stopping)"
            col = { R = 0.95, G = 0.78, B = 0.28, A = 1.0 }
        else
            text_str = string.format("SizeScore: OFF (%s)", tostring(State.PolicyReason))
            col = { R = 0.88, G = 0.42, B = 0.42, A = 1.0 }
        end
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
        if proposed and get_survivor_class(my_pawn) then
            -- LOW-7 / CONTRACT #6: two decimals so the badge matches status.txt.
            text_str = string.format("Size x%s  |  Ready (x%s)",
                SizeMath.format_invariant(proposed.size, 2),
                SizeMath.format_invariant(proposed.mult, 2))
        else
            text_str = string.format("SizeScore: READY (%d hiders)", count)
        end
        col = { R = 0.55, G = 0.82, B = 1.0, A = 1.0 }
    elseif phase == 3 then
        text_str = "SizeScore: ROUND END"
        col = { R = 0.76, G = 0.80, B = 0.86, A = 1.0 }
    elseif effective then
        local shown = acked
        local pending = false
        if proposed and acked then
            pending = math.abs(proposed.size - acked.size) > 0.004
                or math.abs(proposed.mult - acked.mult) > 0.00004
        end
        if shown and get_survivor_class(my_pawn) then
            -- LOW-7 / CONTRACT #6: "Size x%.2f  |  Score x%.2f" exactly; the
            -- "(pending)" marker appears only while the native side still applies
            -- the previously acknowledged value.
            text_str = string.format("Size x%s  |  Score x%s%s",
                SizeMath.format_invariant(shown.size, 2),
                SizeMath.format_invariant(shown.mult, 2),
                pending and " (pending)" or "")
            if shown.mult < 0.99 then
                col = { R = 0.35, G = 0.95, B = 0.45, A = 1.0 }
            elseif shown.mult > 1.01 then
                col = { R = 1.0, G = 0.72, B = 0.22, A = 1.0 }
            else
                col = { R = 0.92, G = 0.96, B = 1.0, A = 1.0 }
            end
        else
            text_str = string.format("SizeScore: ACTIVE (%d hiders)", acked_count)
            col = { R = 0.45, G = 0.85, B = 1.0, A = 1.0 }
        end
    elseif desired_active then
        -- AUDIT-15: OFF/badges must reflect the acknowledged state, not the request.
        if (State.Native.SyncFailCount or 0) > 0 then
            text_str = string.format("SizeScore: SYNC FAILED (%s)", tostring(State.Native.LastSyncStatus or "unknown"))
            col = { R = 0.88, G = 0.42, B = 0.42, A = 1.0 }
        else
            text_str = "SizeScore: PENDING (native)"
            col = { R = 0.95, G = 0.78, B = 0.28, A = 1.0 }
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

-- MED-15: forward declarations; the actual bodies are defined after the console
-- handlers but sync_state must be able to retry registration / hotkey binding.
local register_controls
local ensure_hotkey
local renew_hook_retry_budget

-- AUDIT-11: a new round starts with no previous-round roster/carry bookkeeping, so
-- an empty roster in the new round can never preserve old PlayerState addresses.
local function clear_round_roster_state()
    State.RoundToken = State.RoundToken + 1
    State.FallbackCarry = {}
    State.FallbackMultByPS = {}
    State.MultMemory = {}
    State.LastSizeByPS = {}
    State.LastRosterSig = ""
    State.CurrentPawnByPS = {}
    State.Native.ReenableAttempts = 0
    State.HookNeverMatchedSince = nil
    State.HookNeverMatched = false
    State.HookNeverMatchedWarned = false
    State.Native.MatchBaseline = State.Native.TargetMatches or 0
end

-- Core state synchronization (runs on GameThread)
local function sync_state(force)
    State.SyncTick = State.SyncTick + 1
    State.TrailWritesThisTick = 0
    State.TrailStage = "sync_start"

    -- HIGH-4/MED-15/H3: retry boot-time failures from the existing 250 ms loop
    -- (bounded backoff, never a busy loop).
    maybe_retry_native_init()
    if not State.ControlsRegistered and State.SyncTick >= (State.Native.ControlRetryNextTick or 0) then
        register_controls()
    end
    -- AUDIT-35: hotkey binding is retried independently of the console handler.
    if ensure_hotkey then ensure_hotkey() end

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
        -- AUDIT-05: GameState loss explicitly revokes the confirmed native state.
        if not State.Native.Revoked
            and (State.Native.Loaded or State.Native.ConfigAckedEnabled == 1) then
            revoke_native_state("game_state_lost", "GameState is no longer valid")
        end
        State.SessionCache.info = nil
        State.SawSession = false
        State.NoSessionStreak = 0
        State.LastSizeByPS = {}
        State.FallbackCarry = {}
        State.FallbackMultByPS = {}
        State.MultMemory = {}
        State.LastRosterSig = ""
        State.CurrentPawnByPS = {}
        State.RosterReadOk = true
        State.PolicyAllowed = false
        State.PolicyReason = "no_game_state"
        State.Native.DesiredEnabled = 0
        if State.LastPolicyLog ~= "no_game_state" then
            State.LastPolicyLog = "no_game_state"
            log("Policy state: allowed=false reason=no_game_state")
        end
        if not is_valid(world) and State.LastWorldAddr ~= nil then
            destroy_hud()
            State.LastWorldAddr = nil
            State.CachedHunterFn = nil
            State.CachedPropHex = { ps = "0", pts = "0" }
            State.ClassMetaCache = {}
        end
        update_hud(nil, pc, world, -1, false, false, false)
        if status_write_due(force, "no_game_state") then
            write_status_file(-1, -1, 0, false, false, "no_game_state")
        end
        return
    end

    local w_addr = addr_hex(world)
    if w_addr and w_addr ~= State.LastWorldAddr then
        local first_world = (State.LastWorldAddr == nil)
        destroy_hud()
        State.LastWorldAddr = w_addr
        -- M3: a new world means a fresh session history.
        State.SawSession = false
        State.NoSessionStreak = 0
        State.SessionCache.info = nil
        if first_world then
            -- At boot there is no previously acknowledged native state to revoke.
            clear_round_roster_state()
        else
            -- AUDIT-05: world teardown revokes the previous world's native state.
            revoke_native_state("world_changed", "world teardown")
        end
        State.FallbackCarry = {}
        State.FallbackMultByPS = {}
        State.MultMemory = {}
        State.LastSizeByPS = {}
        State.LastRosterSig = ""
        State.CurrentPawnByPS = {}
        State.VariationsLoaded = false
        State.CachedHunterFn = nil
        State.CachedPropHex = { ps = "0", pts = "0" }
        State.ClassMetaCache = {}
        -- AUDIT-26: a new world starts with a fresh per-GameState size map snapshot.
        State.ClassSizeMap = {}
        State.VariationSig = ""
        State.VariationLastIndexed = 0
        State.VariationRetryTick = -100
        State.VariablesIndexed = 0
        State.LastFullSurvivorTick = -100
        State.Native.ReenableAttempts = 0
        State.Native.MatchBaseline = State.Native.TargetMatches or 0
        -- AUDIT-27: a world change renews the hook retry budget.
        renew_hook_retry_budget("world change")
        -- LOW-14b: a new world/round token makes the bounded CmdReenable budget
        -- usable again instead of dead for the rest of the process.
    end

    -- AUDIT-26: bounded-rate per-GameState size-map snapshot re-index. The function
    -- itself only walks the arrays when the signature changed or a retry is due.
    load_variations_from_gs(gs)

    local phase, mode = read_phase_and_mode(gs)

    -- HIGH-2/HIGH-3/MED-16: poll native health in-phase and while blocked so
    -- recovery is automatic (never a latch). AUDIT-04: only while lease-refreshing
    -- traffic is allowed (otherwise the 6 s lease is deliberately left to expire).
    if State.Native.Loaded and native_stats_traffic_allowed()
        and (force
            or ((phase == 2 or not State.Native.AbiOk or State.Native.NonLatchingBlock ~= nil)
                and (State.SyncTick - State.LastAbiPollTick) >= NATIVE_ABI_POLL_TICKS)) then
        State.LastAbiPollTick = State.SyncTick
        if native_write_stats() then
            State.Native.LeaseLastRefreshTick = State.SyncTick
            local st = read_native_stats_status()
            if st then
                apply_latched_native_state(st, STATS_PATH)
            end
        end
    end

    local phase_changed = (phase ~= State.LastMainPhase)
    local mode_changed = (mode ~= State.LastGameMode)
    if phase == 2 and State.LastMainPhase ~= 2 then
        -- AUDIT-11: a new round starts with no previous-round roster/carry entries.
        clear_round_roster_state()
        log("Round start: new round token " .. tostring(State.RoundToken) .. " (old roster/carry cleared).")
    end
    State.LastMainPhase = phase
    State.LastGameMode = mode

    local has_auth = check_has_authority(gs)
    -- AUDIT-05: host -> client authority loss explicitly revokes the native state.
    if State.HostAuthority == true and has_auth ~= true then
        revoke_native_state("authority_lost", "lost authority (host -> client)")
    end
    State.HasAuthority = has_auth
    State.HostAuthority = has_auth

    local session_info = read_session_info_cached(gs, force or phase_changed or mode_changed, phase, mode, has_auth, pc)
    local runtime_cfg = {}
    for k, v in pairs(Config) do runtime_cfg[k] = v end
    runtime_cfg.enabled = (Config.enabled ~= false) and State.RuntimeEnabled

    local allowed, reason = SizeMath.evaluate_session_policy(session_info, has_auth, runtime_cfg)
    local block_reason = State.FallbackDisabledReason or State.Native.NonLatchingBlock
    if allowed and block_reason then
        allowed = false
        reason = block_reason
    end
    State.PolicyAllowed = allowed
    State.PolicyReason = reason
    if reason ~= State.LastPolicyLog then
        State.LastPolicyLog = reason
        -- AUDIT-19: this is the SESSION-POLICY verdict, evaluated before the roster and
        -- native state are confirmed. It is labelled explicitly so a log reader cannot
        -- mistake it for "scoring is active"; the authoritative line is logged below.
        log("Session policy: allowed=" .. tostring(allowed) .. " reason=" .. tostring(reason) ..
            " (preliminary; final scoring state follows the roster/native checks)")
    end

    local mode_valid = (mode == 0 or mode == 1 or mode == 3 or mode == 4)

    -- AUDIT-31: checkpoint BEFORE the high-risk survivor/pawn scan so a crash inside
    -- pawn access leaves stage=survivors in trail.txt.
    State.TrailStage = "survivors"
    write_trail(true)
    local roster_ok = refresh_survivors(gs, force or phase_changed or mode_changed, phase, mode, has_auth, pc, world)
    State.RosterReadOk = roster_ok

    -- AUDIT-05: a new authoritative session (authority re-checked above) may
    -- recover a revoked native state; a fresh config+roster sync follows below.
    local policy_wants_active = allowed and phase == 2 and mode_valid and roster_ok and not block_reason
    if has_auth and State.Native.Revoked and policy_wants_active then
        recover_from_revoke()
        block_reason = State.FallbackDisabledReason or State.Native.NonLatchingBlock
        if block_reason then
            allowed = false
            reason = block_reason
            State.PolicyAllowed = false
            State.PolicyReason = reason
        end
    end

    -- AUDIT-11: an unreadable roster is a first-class policy block (never publish a
    -- fabricated empty roster; the AUDIT-04 lease bound stops the old state).
    if not roster_ok then
        allowed = false
        reason = "roster_unreadable"
        State.PolicyAllowed = false
        State.PolicyReason = reason
    end

    local desired_active = allowed and phase == 2 and mode_valid and roster_ok
    local enabled_flag = (desired_active and State.Native.Loaded and State.Native.AbiOk
        and not State.Native.NonLatchingBlock and not State.Native.Revoked) and 1 or 0
    State.Native.DesiredEnabled = enabled_flag

    -- AUDIT-04: keep the native lease alive while scaling must stay ACTIVE. When the
    -- desired state is OFF the keep-alive stops so a rejected disable still expires.
    if enabled_flag == 1 then
        native_lease_refresh(false)
    end

    -- AUDIT-31: checkpoint BEFORE the high-risk native IPC operations.
    State.TrailStage = "native_push"
    write_trail(true)
    push_native_config(enabled_flag)
    push_native_multipliers(enabled_flag)
    -- MED-16: if scaling was enabled but our table gen never acked, disarm.
    enforce_multipliers_freshness()

    -- AUDIT-15: the reported active state comes from the ACKNOWLEDGED native state.
    local effective_active = native_effective_enabled() and desired_active
    -- H1/M9/MED-16: a native-side fail-closed reason (write-failure disarm, stale
    -- multipliers, internal error) always wins over the policy reason; the
    -- NON-latching blocks win over the policy too but clear automatically.
    block_reason = State.FallbackDisabledReason or State.Native.NonLatchingBlock
    if block_reason then
        allowed = false
        reason = block_reason
        State.PolicyAllowed = false
        State.PolicyReason = reason
    end

    -- AUDIT-19: one authoritative line separating the requested switch, the final
    -- session/native permission and the EFFECTIVE scoring state. The preliminary
    -- "Session policy" line above cannot claim activity on its own.
    local scoring_state = effective_active and "active" or "inactive"
    local scoring_line = string.format("switch=%s allowed=%s reason=%s scoring=%s",
        State.RuntimeEnabled and "on" or "off",
        allowed and "1" or "0",
        tostring(reason),
        scoring_state)
    if scoring_line ~= State.LastScoringStateLog then
        State.LastScoringStateLog = scoring_line
        log("Scoring state: " .. scoring_line)
    end
    State.EffectiveActive = effective_active

    -- AUDIT-37: compare target_matches growth against the CURRENT world/round/
    -- match_epoch baseline (a lifetime counter once matched forever used to hide
    -- later match loss).
    local match_epoch = State.Native.MatchEpoch or 0
    if match_epoch ~= (State.LastMatchEpoch or 0) then
        State.LastMatchEpoch = match_epoch
        State.Native.MatchBaseline = State.Native.TargetMatches or 0
        State.HookNeverMatchedSince = nil
        State.HookNeverMatched = false
        State.HookNeverMatchedWarned = false
    end
    local native_armed = State.Native.Loaded and State.Native.AbiOk and not State.Native.RestartRequired
    if effective_active and native_armed then
        local growth = (State.Native.TargetMatches or 0) - (State.Native.MatchBaseline or 0)
        if growth > 0 then
            -- Matches resumed: restart the timer/warning state for this context.
            State.Native.MatchBaseline = State.Native.TargetMatches or 0
            State.HookNeverMatchedSince = State.SyncTick
            State.HookNeverMatched = false
            if State.HookNeverMatchedWarned then
                State.HookNeverMatchedWarned = false
                State.Status.LastWriteTick = -100
            end
        elseif State.HookNeverMatchedSince == nil then
            State.HookNeverMatchedSince = State.SyncTick
        elseif not State.HookNeverMatchedWarned
            and (State.SyncTick - State.HookNeverMatchedSince) >= HOOK_NEVER_MATCHED_TICKS then
            State.HookNeverMatchedWarned = true
            State.HookNeverMatched = true
            log("WARNING: hook_never_matched: native hook has been armed and active for " ..
                tostring(math.floor(HOOK_NEVER_MATCHED_TICKS / 4)) ..
                "s but no new target call was observed in this world/round (target_matches=" ..
                tostring(State.Native.TargetMatches or 0) .. ", baseline=" ..
                tostring(State.Native.MatchBaseline or 0) .. ").")
        end
    else
        State.HookNeverMatchedSince = nil
        State.HookNeverMatched = false
    end

    update_hud(gs, pc, world, phase, mode_valid, allowed, desired_active)

    -- M16: runtime\status.txt at most every ~2 s, on forced sync, immediately when
    -- the reason changes, and while a failed publication is dirty.
    if status_write_due(force, reason) then
        write_status_file(phase, mode, session_info and session_info.player_count or -1,
            allowed, effective_active, reason)
    end
    State.TrailStage = "sync_end"
    write_trail(false)
end

local function sync_safely(force)
    local ok, err = pcall(sync_state, force)
    if ok then
        State.LoopErrorCount = 0
        return
    end
    State.LoopErrorCount = State.LoopErrorCount + 1
    log_once("sync_error:" .. tostring(err),
        "ERROR: sync_state failed (logged once): " .. tostring(err))
    if State.LoopErrorCount >= 3 and not State.FallbackDisabledReason then
        disarm_native("internal_error", "refresh loop failed repeatedly")
    end
end

-- AUDIT-27: hook retry bookkeeping. A MISSING UFunction/asset is not a hard
-- registration error: it is retried for the whole session with a bounded delay and
-- the budget is renewed on world/config/asset-availability changes. Only HARD
-- registration errors count toward HOOK_RETRY_MAX_ATTEMPTS.
local function can_attempt_hook(id)
    if State.Hooked[id] then return false end
    local r = State.HookRetry[id]
    if not r then return true end
    if r.exhausted then return false end
    return State.SyncTick >= (r.next_tick or 0)
end

renew_hook_retry_budget = function(reason)
    local renewed = 0
    for _, r in pairs(State.HookRetry) do
        if r.exhausted then
            r.exhausted = false
            r.attempts = 0
            r.hard_errors = 0
            renewed = renewed + 1
        end
        if r.asset_missing then
            r.next_tick = 0
        end
    end
    State.HookAssetSeen = {}
    if renewed > 0 then
        log("Hook retry budget renewed for " .. tostring(renewed) .. " hook(s) after " .. tostring(reason) .. ".")
    end
end

local function record_hook_attempt(id, succeeded, err_msg)
    if succeeded then
        State.Hooked[id] = true
        State.HookRetry[id] = nil
        State.HookAssetSeen[id] = true
        return
    end
    local r = State.HookRetry[id] or {
        attempts = 0, next_tick = 0, exhausted = false, hard_errors = 0, asset_missing = false,
    }
    local missing = (err_msg == "ufunction_not_found" or err_msg == "notify_ufunction_not_found")
    if missing then
        -- AUDIT-27: never exhaust on a missing asset; bounded session-long delay.
        r.asset_missing = true
        r.attempts = math.min((r.attempts or 0) + 1, 1000000)
        local exp = math.min(r.attempts, 4)
        r.next_tick = State.SyncTick + math.min(HOOK_MISSING_MAX_DELAY_TICKS, 2 ^ exp)
        if r.attempts == 1 then
            log("WARNING: Hook target '" .. tostring(id) ..
                "' is not available yet (" .. tostring(err_msg) .. "); retrying for the whole session (bounded delay).")
        end
    else
        r.asset_missing = false
        r.attempts = (r.attempts or 0) + 1
        r.hard_errors = (r.hard_errors or 0) + 1
        if r.hard_errors == 1 then
            log("WARNING: Failed to register hook '" .. tostring(id) .. "' (" .. tostring(err_msg or "unavailable") ..
                "); retrying with backoff (hard errors=" .. tostring(r.hard_errors) .. ").")
        end
        if r.hard_errors >= HOOK_RETRY_MAX_ATTEMPTS then
            if not r.exhausted then
                log("ERROR: Exhausted retries registering hook '" .. tostring(id) ..
                    "' (hard registration errors=" .. tostring(r.hard_errors) .. ").")
            end
            r.exhausted = true
        else
            r.next_tick = State.SyncTick + math.min(HOOK_RETRY_MAX_DELAY_TICKS, 2 ^ math.min(r.attempts - 1, 5))
        end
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

        -- AUDIT-13: validate the arrays BEFORE computing any delta.
        local ok_ps, ps_arr = pcall(function() return PlayerStates:get() end)
        local ok_pt, pt_arr = pcall(function() return Points:get() end)
        if not ok_ps or not ok_pt then return end
        if type(ps_arr) ~= "table" and type(ps_arr) ~= "userdata" then return end
        if type(pt_arr) ~= "table" and type(pt_arr) ~= "userdata" then return end
        local ok_n1, n1 = pcall(function() return ps_arr:GetArrayNum() end)
        local ok_n2, n2 = pcall(function() return pt_arr:GetArrayNum() end)
        -- AUDIT-14: mirror the native frame validation exactly (SizeScoreHook.cpp
        -- MAX_ARRAY_ELEMENTS). Mismatched lengths, non-integral/negative counts and
        -- counts above the cap reject the WHOLE frame BEFORE any LookState mutation;
        -- the old math.min() scaled just the shared prefix of a corrupt frame.
        if not ok_n1 or not ok_n2 then return end
        if type(n1) ~= "number" or type(n2) ~= "number" then return end
        if n1 ~= math.floor(n1) or n2 ~= math.floor(n2) then return end
        if n1 < 0 or n2 < 0 or n1 > MAX_FRAME_ENTRIES or n2 > MAX_FRAME_ENTRIES then return end
        if n1 ~= n2 then return end
        local n = n1
        local look = gs.LookState
        if not is_valid(look) then return end

        -- AUDIT-31: one checkpoint before the high-risk LookState write loop.
        State.TrailStage = "degraded_lookstate"
        write_trail(true)

        for i = 1, n do
            local ps = ps_arr[i]
            local base_pts = pt_arr[i]
            local ps_hex = addr_hex(ps)
            local info = ps_hex and State.LastSizeByPS[ps_hex] or nil
            local base_ok = type(base_pts) == "number" and base_pts > 0
                and base_pts == math.floor(base_pts) and base_pts <= SizeMath.MAX_BASE_POINTS
            if ps_hex and info and base_ok then
                -- L10: mirror the native behaviour (SizeScoreHook.cpp): reset the
                -- carry when this player's multiplier changes, otherwise the sum of
                -- scaled points drifts by one point after a resize/class change.
                local prev_mult = State.FallbackMultByPS[ps_hex]
                local carry = 0.0
                if type(prev_mult) == "number" and math.abs(prev_mult - info.mult) < 1e-9 then
                    carry = State.FallbackCarry[ps_hex] or 0.0
                end
                local scaled, nc = SizeMath.scale_points(base_pts, info.mult, carry, Config.rounding, Config.min_points)
                if type(scaled) == "number" and scaled >= 0 and type(nc) == "number" then
                    local delta = scaled - base_pts
                    if delta == 0 then
                        -- No LookState write required, but the carry result is exact.
                        State.FallbackCarry[ps_hex] = nc
                        State.FallbackMultByPS[ps_hex] = info.mult
                    else
                        -- AUDIT-13: require a SUCCESSFULLY read existing total; never
                        -- fabricate a zero when :Find fails (that overwrote a valid
                        -- 90 with 22).
                        local ok_find, cur = pcall(function()
                            local found = look:Find(ps)
                            if not found then return nil end
                            local valid = true
                            if type(found.IsValid) == "function" then valid = found:IsValid() == true end
                            if not valid then return nil end
                            return found:get()
                        end)
                        if ok_find and type(cur) == "number" and cur >= 0 and cur == cur then
                            local adjusted = math.max(0, cur + delta)
                            -- AUDIT-13: commit carry only after the write is confirmed.
                            local ok_add = pcall(function() look:Add(ps, adjusted) end)
                            if ok_add then
                                State.FallbackCarry[ps_hex] = nc
                                State.FallbackMultByPS[ps_hex] = info.mult
                            end
                        end
                    end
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

-- Respawns and phase changes can dispatch several callbacks together. Re-read
-- the current world once on the next protected game-thread refresh.
local function request_refresh()
    State.RefreshRequested = true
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
                local ok, pre_id, post_id = pcall(RegisterHook, h.path, request_refresh)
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
            request_refresh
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
    sync_safely(true)
end

-- AUDIT-35: hotkey registration tracked independently of the console handler.
-- A missing Key table, an unknown/missing enum, an externally bound key or a
-- RegisterKeyBind error is retried with bounded backoff for the whole session; a
-- callback that is already bound is never registered a second time.
local function try_bind_hotkey()
    local target = Config.hotkey_toggle
    local H = State.Hotkey
    if target ~= H.DesiredName then
        H.DesiredName = target
        H.Attempts = 0
        H.NextTick = 0
        H.LastError = nil
        if State.BoundHotkeyName and State.BoundHotkeyName ~= target then
            if target == false then
                log("Hotkey '" .. tostring(State.BoundHotkeyName) .. "' disabled via config (callback inert until restart).")
            else
                log("Hotkey changed from '" .. tostring(State.BoundHotkeyName) .. "' to '" .. tostring(target) ..
                    "' (old callback inert; UE4SS unregisters OS keybinds on restart).")
            end
        end
    end

    if type(target) ~= "string" or target == "" then
        State.BoundHotkeyName = nil
        H.BoundName = nil
        H.Attempts = 0
        H.NextTick = 0
        return true
    end
    if State.BoundHotkeys[target] then
        State.BoundHotkeyName = target
        H.BoundName = target
        return true
    end
    if State.SyncTick < (H.NextTick or 0) then return false end

    local function fail(reason)
        H.Attempts = (H.Attempts or 0) + 1
        H.LastError = reason
        H.NextTick = State.SyncTick + math.min(HOTKEY_RETRY_MAX_DELAY_TICKS, 2 ^ math.min(H.Attempts, 5))
        if H.Attempts == 1 or H.Attempts % 10 == 0 then
            log("WARNING: Hotkey '" .. tostring(target) .. "' not bound yet (" .. tostring(reason) ..
                "); retrying with backoff (attempt " .. tostring(H.Attempts) .. ").")
        end
        return false
    end

    local key_table = rawget(_G, "Key")
    if type(key_table) ~= "table" then return fail("Key enum table unavailable") end
    local key_enum = key_table[target]
    if key_enum == nil then return fail("unknown Key enum '" .. tostring(target) .. "'") end
    if type(rawget(_G, "IsKeyBindRegistered")) == "function" then
        local ok_chk, res_chk = pcall(IsKeyBindRegistered, key_enum)
        if ok_chk and res_chk == true then return fail("key already registered by another mod") end
    end
    if type(rawget(_G, "RegisterKeyBind")) ~= "function" then return fail("RegisterKeyBind unavailable") end

    local bound_key = target
    local ok_bind, bind_err = pcall(RegisterKeyBind, key_enum, function()
        if Config.hotkey_toggle == bound_key then
            ExecuteInGameThread(toggle_runtime)
        end
    end)
    if ok_bind then
        State.BoundHotkeys[target] = true
        State.BoundHotkeyName = target
        H.BoundName = target
        H.Attempts = 0
        H.NextTick = 0
        H.LastError = nil
        log("Bound hotkey " .. target .. " to toggle SizeScoreMod.")
        return true
    end
    return fail("RegisterKeyBind error: " .. tostring(bind_err))
end

-- Force one immediate binding attempt (used by `sizescore reload`).
local function rebind_hotkey()
    State.Hotkey.DesiredName = nil
    State.Hotkey.NextTick = 0
    return try_bind_hotkey()
end

-- AUDIT-35: driven every sync tick, independent of console registration state.
ensure_hotkey = function()
    return try_bind_hotkey()
end

-- AUDIT-09/25/27/16: `sizescore reload` applies a fully validated config or keeps
-- the previous one; on success it resets the multiplier memory (small explicit
-- changes are no longer suppressed by hysteresis), invalidates the session allow
-- cache (settings-source change), and renews hook retry budgets.
local function perform_config_reload()
    local ok_reload, reload_err = load_config()
    if not ok_reload then
        -- Keep the last valid settings; never re-enable a disabled mod because of a
        -- broken config file.
        destroy_hud()
        sync_safely(true)
        return false, reload_err
    end
    State.MultMemory = {}
    State.LastConfigSig = ""
    State.LastMultSig = ""
    State.SettingsSource = (State.SettingsSource or 0) + 1
    State.SessionCache.info = nil
    -- AUDIT-09: a valid config now exists again; clear the startup-invalid latch so
    -- the fixed settings actually take effect.
    if State.FallbackDisabledReason == "config_load_failed" then
        State.FallbackDisabledReason = nil
        State.Status.LastWriteTick = -100
    end
    renew_hook_retry_budget("config reload")
    -- L11: recreate the HUD so changed hud_offset_x/y apply at once.
    destroy_hud()
    rebind_hotkey()
    if not State.Native.Loaded then
        if State.Native.RestartRequired then
            log("WARNING: Native pre-hook is disarmed (restart game to re-arm). Config reloaded.")
        else
            -- Force an immediate native init retry, bypassing the backoff.
            State.Native.InitRetryAttempts = 0
            State.Native.InitRetryNextTick = 0
            log("sizescore reload: retrying native pre-hook init now.")
            try_init_native_hook()
        end
    end
    sync_safely(true)
    return true, nil
end

register_controls = function()
    rebind_hotkey()
    if State.ControlsRegistered then return true end

    local handler = function(full_cmd, args, output_dev)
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
                -- AUDIT-19: the switch position is NOT the scoring state. Report the
                -- requested toggle, the final policy reason and the confirmed score
                -- state separately, so "enabled" can never imply scoring is running.
                local desired = (State.Native.DesiredEnabled == 1)
                local confirmed = desired and native_effective_enabled()
                local detail = "reason=" .. tostring(State.PolicyReason or "unknown")
                if desired and not confirmed then
                    detail = detail .. ", pending native acknowledgement"
                end
                reply(string.format("SizeScoreMod switch=%s; scoring=%s (%s)",
                    State.RuntimeEnabled and "on" or "off",
                    confirmed and "active" or "inactive",
                    detail))
            end)
            return true
        elseif sub == "reload" then
            ExecuteInGameThread(function()
                local ok_reload, reload_err = perform_config_reload()
                if ok_reload then
                    if State.Native.RestartRequired then
                        reply("WARNING: Native pre-hook is disarmed (restart game to re-arm). Config reloaded.")
                    else
                        reply("SizeScoreMod config reloaded.")
                    end
                else
                    reply("WARNING: config reload rejected; keeping the last valid settings. Cause: " ..
                        tostring(reload_err))
                end
            end)
            return true
        elseif sub == "reset" then
            ExecuteInGameThread(function()
                clear_round_roster_state()
                if State.Native.Loaded then pcall(State.Native.ResetStats) end
                State.LastMultSig = ""
                State.LastConfigSig = ""
                sync_safely(true)
                reply("SizeScoreMod round stats/carries reset.")
            end)
            return true
        else
            ExecuteInGameThread(function()
                sync_safely(true)
                if State.Native.Loaded and native_stats_traffic_allowed() then native_write_stats() end
                local mode_lbl = current_mode_label()
                -- AUDIT-19: `switch` is the requested toggle, `scoring` is the final
                -- confirmed state; `allowed` alone must not be read as "scoring active".
                reply(string.format(
                    "switch=%s scoring=%s mode=%s allowed=%s (%s) round=%d restart_required=%s restart_kind=%s token=%s",
                    State.RuntimeEnabled and "on" or "off",
                    State.EffectiveActive and "active" or "inactive",
                    mode_lbl, tostring(State.PolicyAllowed), tostring(State.PolicyReason),
                    State.RoundToken, tostring(State.Native.RestartRequired),
                    tostring(normalize_restart_kind(State.Native.RestartKind)),
                    tostring(State.Native.InstanceToken or "legacy")))
                reply(string.format("native: warn_count=%d last_warn_status=%s target_matches=%d target_skips=%d param_sizes=%s sync_fail_count=%d last_sync_status=%s effective=%s",
                    State.Native.WarnCount or 0, tostring(State.Native.LastWarnStatus or ""),
                    State.Native.TargetMatches or 0, State.Native.TargetSkips or 0,
                    tostring(State.Native.ParamSizes or ""),
                    State.Native.SyncFailCount or 0, tostring(State.Native.LastSyncStatus or ""),
                    tostring(native_effective_enabled())))
                for _, ps_hex in ipairs((function()
                    local keys = {}
                    for k in pairs(State.LastSizeByPS) do keys[#keys + 1] = k end
                    table.sort(keys)
                    return keys
                end)()) do
                    local info = State.LastSizeByPS[ps_hex]
                    reply(string.format("  ps=%s name=%s size=%s mult=%s", ps_hex, info.label,
                        SizeMath.format_invariant(info.size, 2), SizeMath.format_invariant(info.mult, 2)))
                end
                -- LOW-6: do not dump the whole stats.txt into UE4SS.log.
                local sf = io.open(STATS_PATH, "r")
                if sf then
                    local all = {}
                    for line in sf:lines() do all[#all + 1] = line end
                    sf:close()
                    local shown = math.min(STATUS_SUMMARY_LINES, #all)
                    for i = 1, shown do
                        reply("  [native] " .. all[i])
                    end
                    if #all > shown then
                        reply(string.format("  [native] ... (%d more lines not shown)", #all - shown))
                    end
                    reply(string.format("stats.txt: %s (%d lines, showing first %d)",
                        STATS_PATH, #all, shown))
                else
                    reply("stats.txt: " .. STATS_PATH .. " (missing)")
                end
            end)
            return true
        end
    end

    -- MED-15: pcall only catches exceptions; check the result too and retry with
    -- backoff from sync_state when the handler is not ready.
    local ok_cmd, reg_res = pcall(RegisterConsoleCommandHandler, "sizescore", handler)
    if ok_cmd and (reg_res == true or reg_res == nil) then
        if reg_res ~= true then
            log_once("console_register_nil",
                "Console command handler registration returned no value (older UE4SS build); assuming success.")
        end
        State.ControlsRegistered = true
        State.Native.ControlRetryAttempts = 0
        State.Native.ControlRetryNextTick = 0
        return true
    end

    State.Native.ControlRetryAttempts = (State.Native.ControlRetryAttempts or 0) + 1
    local attempts = State.Native.ControlRetryAttempts
    local delay = CONTROL_RETRY_BASE_TICKS * (2 ^ math.min(attempts - 1, 6))
    delay = math.min(CONTROL_RETRY_MAX_DELAY_TICKS, delay)
    State.Native.ControlRetryNextTick = State.SyncTick + delay
    if attempts == 1 or attempts % 5 == 0 then
        log("WARNING: RegisterConsoleCommandHandler('sizescore') failed (" ..
            tostring(ok_cmd and reg_res or reg_res) .. "); retrying with backoff (attempt " ..
            tostring(attempts) .. ").")
    end
    return false
end

-- AUDIT-36: enqueue and reschedule failures have SEPARATE bounded counters (a
-- successful schedule must not reset an unresolved enqueue-failure streak).
local function fail_closed_scheduler(where, err)
    State.LoopErrorCount = State.LoopErrorCount + 1
    log("ERROR: refresh scheduler failure (" .. tostring(where) .. "): " .. tostring(err) ..
        " (consecutive=" .. tostring(State.SchedulerFailCount) .. ").")
    if not State.FallbackDisabledReason then
        disarm_native("internal_error", "refresh scheduler failed repeatedly (" .. tostring(where) .. ")")
    end
end

-- H3: the refresh loop must never die. Each tick is pcall-protected, errors are
-- logged once per unique message, and SyncQueued prevents a long GameThread stall
-- from accumulating queued callbacks (one tick in flight at a time).
local function refresh_on_game_thread()
    State.SyncQueued = false
    local force = State.RefreshRequested
    State.RefreshRequested = false
    local ok_hooks, hooks_err = pcall(install_lifecycle_hooks)
    if not ok_hooks then
        log_once("hook_error:" .. tostring(hooks_err),
            "ERROR: install_lifecycle_hooks failed (logged once): " .. tostring(hooks_err))
    end
    sync_safely(force)
end

local function enqueue_legacy_refresh()
    if State.SyncQueued then return end
    State.SyncQueued = true
    local ok_enqueue, enqueue_err = pcall(ExecuteInGameThread, refresh_on_game_thread)
    if not ok_enqueue then
        State.SyncQueued = false
        State.SchedulerFailCount = (State.SchedulerFailCount or 0) + 1
        log_once("enqueue_error:" .. tostring(enqueue_err),
            "ERROR: ExecuteInGameThread failed in refresh loop: " .. tostring(enqueue_err))
        if State.SchedulerFailCount >= SCHEDULER_FAIL_DISARM_COUNT then
            fail_closed_scheduler("enqueue", enqueue_err)
            State.SchedulerFailCount = 0
        end
    else
        State.SchedulerFailCount = 0
    end
end

-- Use UE4SS 4's game-thread timer directly. Keep the supervised async bridge
-- for loaders without the timer API, where the Lua-only fallback can still run.
local game_thread_timer = type(ExecuteInGameThreadWithDelay) == "function"
    and ExecuteInGameThreadWithDelay or nil
local refresh_timer = game_thread_timer or ExecuteWithDelay
local refresh_loop
local function schedule_next_tick(delay_ms, callback, where)
    for _ = 1, SCHEDULER_FAIL_DISARM_COUNT do
        local ok, result = pcall(refresh_timer, delay_ms, callback)
        if ok and (not game_thread_timer or type(result) == "number") then
            State.RescheduleFailCount = 0
            return true
        end
        local err = ok and "game-thread timer returned no handle" or result
        State.RescheduleFailCount = (State.RescheduleFailCount or 0) + 1
        log_once("reschedule_error:" .. tostring(err),
            "ERROR: could not schedule the next refresh tick: " .. tostring(err))
        if State.RescheduleFailCount >= SCHEDULER_FAIL_DISARM_COUNT then
            fail_closed_scheduler(where or "reschedule", err)
            State.RescheduleFailCount = 0
            return false
        end
    end
    return false
end

refresh_loop = function()
    if game_thread_timer then
        refresh_on_game_thread()
    else
        enqueue_legacy_refresh()
    end
    schedule_next_tick(250, refresh_loop, "refresh_loop")
end

try_init_native_hook()
register_controls()

schedule_next_tick(1000, function()
    if not State.LoopRunning then
        State.LoopRunning = true
        refresh_loop()
    end
end, "startup")

log("SizeScoreMod v" .. MOD_VERSION .. " initialized (root=" .. MOD_ROOT ..
    ", token=" .. tostring(INSTANCE_TOKEN or "legacy") .. ").")
