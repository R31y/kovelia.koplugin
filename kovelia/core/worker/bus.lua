-- Parent-side single persistent on-demand worker bus with adaptive zero-idle-timer polling.
-- Spawns ONE clean exec'd LuaJIT worker lazily; polls ONLY while in_flight or acks remain;
-- settles decoded batches before callbacks and fences bye/res to the exact worker epoch and
-- session generation.
-- Staging: every bus owns a private 0700 directory <base>/<temp_prefix><pid>-<seq>-<n>; each worker
-- epoch gets e<epoch>/ inside it and each job e<epoch>/<job_id>/. Staged files are valid only while
-- the job's on_done callback runs (callers move what they keep); the bus then removes the job
-- directory, and removes whole epoch directories once that worker is gone.
local bit = require("bit")
local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
if not ok_lfs then lfs = require("lfs") end
local Config = require("kovelia.core.config")
local PosixIpc = require("kovelia.core.worker.posix_ipc")
local Protocol = require("kovelia.core.worker.protocol")
local Hash = require("kovelia.core.infra.hash")
local JsonFast = require("kovelia.core.infra.json_fast")
local Telemetry = require("kovelia.core.infra.telemetry")

local Bus = {}
Bus.__index = Bus

local INTERACTIVE_STEPS = {0.10, 0.25, 0.50}
local BACKGROUND_STEPS = {0.50, 1.00}
-- First looks after a foreground submission, at these times after it: short jobs (a chapter, its
-- illustrations) are often done by then. Deadlines, not counts: a poll for another reason in between
-- does not use one up. They apply only while a foreground job is in flight; the pace afterwards stays
-- INTERACTIVE_STEPS.
local FOREGROUND_EARLY = {0.03, 0.06}
-- Interactive API responses can be ready within one frame. Move the first look forward
-- without adding a poll or changing the cadence for chapter, cover and download work.
local INTERACTIVE_EARLY = {0.006, 0.06}
local DEFAULT_MAX_IN_FLIGHT = 32
local bus_instance_seq = 0

local function ui_manager()
    return require("ui/uimanager")
end

local function fail(code, message, retryable)
    return nil, {code = code, message = message, retryable = retryable or false}
end

local function default_plugin_root()
    local info = debug.getinfo(1, "S")
    local src = info and info.source or ""
    local path = src:match("^@(.+)/kovelia/core/worker/bus%.lua$")
    return path or "."
end

local function default_koreader_root()
    local env = os.getenv("KOREADER_DIR")
    if env and #env > 0 then return env end
    local exe = PosixIpc.selfExecutable()
    local dir = exe and exe:match("^(.+)/[^/]+$")
    return dir or ""
end

function Bus.new(opts)
    opts = opts or {}
    bus_instance_seq = bus_instance_seq + 1
    local base_stage = opts.staging_dir or "/tmp"
    local self = setmetatable({
        _plugin_root = opts.plugin_root or default_plugin_root(),
        _koreader_root = opts.koreader_root ~= nil and opts.koreader_root or default_koreader_root(),
        _staging_base = base_stage,
        _staging_dir = nil,
        _owns_staging_dir = false,
        _staging_attempt = 0,
        -- Directories of gone workers (and roots of shut-down buses), removed once no callback runs.
        _retired_dirs = {},
        _delivering = 0,
        _idle_timeout_s = tonumber(opts.idle_timeout_s) or 60,
        _rss_recycle_kb = tonumber(opts.rss_recycle_kb) or (48 * 1024),
        -- Worker composition root and its options (JSON-encoded onto the exec command line).
        _bootstrap_module = opts.bootstrap_module or (Config.namespace .. ".worker_bootstrap"),
        -- op -> lane, from the same task declarations the worker registers; the lane decides
        -- polling cadence and cancelLane on this side and dispatch priority on the worker side.
        _task_lanes = opts.task_lanes or {},
        _worker_options = opts.worker_options or {},
        _max_in_flight = tonumber(opts.max_in_flight) or DEFAULT_MAX_IN_FLIGHT,
        _schedule = opts.schedule or function(delay, fn) ui_manager():scheduleIn(delay, fn) end,
        _unschedule = opts.unschedule or function(fn) ui_manager():unschedule(fn) end,
        _spawn_fn = opts.spawn_fn,
        _config = opts.config or {},

        _pid = nil,
        _read_fd = nil,
        _write_fd = nil,
        _reader = nil,
        _writer = nil,
        _epoch = 0,
        _session_gen = tonumber(opts.session_gen) or 0,
        -- scope -> {t = monotonic seconds, gen = session generation or nil for anonymous scopes}
        _rate_limits = {},
        _job_seq = 0,
        _jobs = {}, _handoff = {},
        _in_flight = 0,
        _cancelled_acks = {}, -- job_id -> true (for current worker epoch only)
        _poll_timer = nil,
        _poll_step = 1,
        _suspended = false,
        _network_down = false,
        _shutting_down = false,
        _shutdown_seq = 0,
        _reap_pids = {},
    }, Bus)
    return self
end

local function monotonic()
    return Telemetry.monotonicNow() or Telemetry.now()
end

-- Credentialed scopes ("auth:...") belong to the session generation that learned them.
function Bus:noteRateLimit(scope, t)
    t = tonumber(t)
    if type(scope) ~= "string" or not t then return end
    local gen = scope:sub(1, 5) == "auth:" and self._session_gen or nil
    local old = self._rate_limits[scope]
    if not old or old.gen ~= gen or t > old.t then self._rate_limits[scope] = {t = t, gen = gen} end
end

-- Monotonic time until which a scope is throttled, or nil.
function Bus:rateLimitUntil(scope)
    local item = self._rate_limits[scope]
    if not item or (item.gen ~= nil and item.gen ~= self._session_gen) or item.t <= monotonic() then return nil end
    return item.t
end

-- True while suspended or disconnected (lifecycle cancellations, not ordinary request failures).
function Bus:isPaused()
    return self._suspended == true or self._network_down == true
end

function Bus:inFlightCount()
    return self._in_flight
end

function Bus:isRunning()
    return self._pid ~= nil and self._read_fd ~= nil and self._write_fd ~= nil
end

function Bus:hasActiveTimer()
    return self._poll_timer ~= nil
end

function Bus:epoch()
    return self._epoch
end

-- Payload of the last bye frame (reason, poll_wakeups) from a worker that exited on its own.
function Bus:lastBye()
    return self._last_bye
end

function Bus:stagingDir()
    return self._staging_dir
end

-- Removes a directory tree we created; never follows symbolic links and stops at `depth`.
local function rm_tree(path, depth)
    local attr = lfs.symlinkattributes(path)
    if not attr then return end
    if attr.mode ~= "directory" then os.remove(path); return end
    if depth > 0 then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then rm_tree(path .. "/" .. name, depth - 1) end
        end
    end
    pcall(lfs.rmdir, path)
end
Bus._rmTree = rm_tree

function Bus:epochDir(epoch)
    return self._owns_staging_dir and self._staging_dir and (self._staging_dir .. "/e" .. tostring(epoch)) or nil
end

function Bus:jobDir(epoch, job_id)
    local dir = self:epochDir(epoch)
    if not dir or type(job_id) ~= "string" or not job_id:match("^[%w_%-]+$") then return nil end
    return dir .. "/" .. job_id
end

function Bus:_removeJobDir(epoch, job_id)
    local dir = self:jobDir(epoch, job_id)
    if dir then rm_tree(dir, 1) end
end

-- Runs only between callback batches: a callback may still be reading files of a retired epoch.
-- Runs only between callback batches: a callback may still be reading files of a retired worker.
function Bus:_sweepRetired()
    if self._delivering > 0 then return end
    for dir, depth in pairs(self._retired_dirs) do
        rm_tree(dir, depth)
        self._retired_dirs[dir] = nil
    end
end




function Bus:_reapZombies()
    for i = #self._reap_pids, 1, -1 do
        if PosixIpc.waitpidNoHang(self._reap_pids[i]) then
            table.remove(self._reap_pids, i)
        end
    end
end

function Bus:_stopTimer()
    if self._poll_timer then
        self._unschedule(self._poll_timer)
        self._poll_timer = nil
    end
    -- Early looks belong to the jobs that started them; a later background batch starts plain.
    self._early_at = nil
end

function Bus:_hasInteractiveInFlight()
    for _, job in pairs(self._jobs) do
        if job.lane == "interactive" or job.foreground then return true end
    end
    return false
end

function Bus:_needsPoll()
    return self._in_flight > 0
        or next(self._cancelled_acks) ~= nil
        or (self._writer ~= nil and self._writer:hasPending())
end

function Bus:_schedulePoll(reset_backoff, interactive_submit)
    if self._suspended or self._shutting_down then
        self:_stopTimer()
        return
    end
    if not self:_needsPoll() then
        self:_stopTimer()
        return
    end
    local now = monotonic()
    if reset_backoff then
        self._poll_step = 1
        self._early_at = {}
        for i, t in ipairs(interactive_submit and INTERACTIVE_EARLY or FOREGROUND_EARLY) do self._early_at[i] = now + t end
    end
    local interactive = self:_hasInteractiveInFlight()
    local steps = interactive and INTERACTIVE_STEPS or BACKGROUND_STEPS
    local delay
    if self._early_at and interactive then
        while self._early_at[1] and self._early_at[1] <= now + 0.001 do table.remove(self._early_at, 1) end
        if self._early_at[1] then delay = self._early_at[1] - now end
    end
    if not delay then
        self._early_at = nil
        delay = steps[math.min(self._poll_step, #steps)]
    end
    if self._poll_timer then
        -- A new foreground job must not wait behind a long background poll interval.
        if not reset_backoff or (self._poll_due or 0) <= now + delay then return end
        self._unschedule(self._poll_timer)
        self._poll_timer = nil
    end
    self._poll_timer = function()
        self._poll_timer = nil
        -- Counts executed timer callbacks only (P7); synchronous probes are not timers.
        Telemetry.count("bus_timer_callbacks")
        self:_pollOnce()
    end
    self._poll_due = now + delay
    self._schedule(delay, self._poll_timer)
end


-- A KOReader process that quit (or crashed) cannot remove its private staging directory; the next
-- process removes those whose owning PID no longer exists. Only our own naming pattern, only real
-- directories (never followed links), and only regular files inside them are removed.
function Bus:_sweepStaleStagingDirs()
    local base = self._staging_base
    if lfs.attributes(base, "mode") ~= "directory" then return end
    local me = PosixIpc.getpid()
    local pattern = "^" .. Config.temp_prefix:gsub("%-", "%%-") .. "(%d+)%-%d+%-%d+$"
    for name in lfs.dir(base) do
        local pid = tonumber(name:match(pattern))
        local dir = base .. "/" .. name
        local attr = pid and pid ~= me and lfs.symlinkattributes(dir)
        if attr and attr.mode == "directory" and not lfs.attributes("/proc/" .. pid, "mode") then
            rm_tree(dir, 3)
        end
    end
end

function Bus:_ensureStagingDir()
    if self._owns_staging_dir and self._staging_dir then return true end
    if lfs.attributes(self._staging_base, "mode") ~= "directory" then
        lfs.mkdir(self._staging_base)
    end
    if lfs.attributes(self._staging_base, "mode") ~= "directory" then
        return fail("WORKER_SPAWN_FAILED", "无法创建暂存根目录")
    end
    self:_sweepStaleStagingDirs()
    for _ = 1, 16 do
        self._staging_attempt = self._staging_attempt + 1
        local candidate = string.format("%s/%s%d-%d-%d", self._staging_base, Config.temp_prefix,
            PosixIpc.getpid(), bus_instance_seq, self._staging_attempt)
        local ok = PosixIpc.mkdirPrivateExclusive(candidate)
        if ok then
            self._staging_dir = candidate
            self._owns_staging_dir = true
            return true
        end
    end
    return fail("WORKER_SPAWN_FAILED", "无法独占创建私有暂存目录")
end

-- Tear down worker state and return pending callbacks WITHOUT invoking them yet
-- (allowing callers to settle batch state or shutdown flags before callbacks run).
function Bus:_teardownDetached(fail_code, fail_msg, retryable, kill_child, remove_staging_dir)
    self:_stopTimer()
    if self._read_fd then PosixIpc.close(self._read_fd); self._read_fd = nil end
    if self._write_fd then PosixIpc.close(self._write_fd); self._write_fd = nil end
    if self._pid then
        local pid = self._pid
        self._pid = nil
        if kill_child then PosixIpc.killProcessGroup(pid, 15) end
        if not PosixIpc.waitpidNoHang(pid) then
            self._reap_pids[#self._reap_pids + 1] = pid
        end
    end
    self._reader = nil
    self._writer = nil
    self._cancelled_acks = {}
    self:_reapZombies()
    -- Directories go once the callbacks of this batch have run (see _sweepRetired). A removed root is
    -- detached at once, so a submit from one of those callbacks creates a fresh root.
    local epoch_dir = self:epochDir(self._epoch)
    if epoch_dir then self._retired_dirs[epoch_dir] = 2 end
    if remove_staging_dir and self._owns_staging_dir and self._staging_dir then
        self._retired_dirs[self._staging_dir] = 3
        self._owns_staging_dir = false
        self._staging_dir = nil
    end

    local pending = self._jobs
    self._jobs = {}
    self._in_flight = 0
    local callbacks = {}
    if fail_code then
        -- A teardown for suspend or network loss cancels for a lifecycle reason (the job resumes later).
        local err = {code = fail_code, message = fail_msg or "后台进程已重启", retryable = retryable == true,
            lifecycle = (fail_code == "SUSPENDED" or fail_code == "NETWORK_OFFLINE") or nil}
        for _, job in pairs(pending) do
            if job.on_done then
                callbacks[#callbacks + 1] = {
                    fn = job.on_done,
                    err = err,
                    gen = job.gen,
                    shutdown_seq = self._shutdown_seq,
                    check_gen = true,
                }
            end
        end
    end
    return callbacks
end

-- on_done(value, err, info): info.job_dir is the job's staging directory, removed right after the
-- callback returns. Discarded results (shutdown, stale generation) also lose their directory.
function Bus:_invokeCallbacks(list)
    self._delivering = self._delivering + 1
    for i = 1, #list do
        local item = list[i]
        if item.is_progress then
            local valid = (not item.check_gen)
                or ((not self._shutting_down)
                    and (item.shutdown_seq == nil or item.shutdown_seq == self._shutdown_seq)
                    and (item.gen == nil or item.gen == self._session_gen))
            if valid then
                pcall(item.fn, item.value)
            end
        else
            local info = {job_dir = item.job_dir}
            if item.check_gen and (self._shutting_down or (item.shutdown_seq ~= nil and item.shutdown_seq ~= self._shutdown_seq)) then
                pcall(item.fn, nil, {code = "CANCELLED", message = "后台进程已关闭", retryable = false}, {})
            elseif item.check_gen and item.gen ~= nil and item.gen ~= self._session_gen then
                pcall(item.fn, nil, {code = "ACCOUNT_CHANGED", message = "账号已切换", retryable = false}, {})
            else
                pcall(item.fn, item.value, item.err, info)
            end
            if item.job_dir then rm_tree(item.job_dir, 1) end
        end
    end
    self._delivering = self._delivering - 1
    self:_sweepRetired()
end

function Bus:_teardown(fail_code, fail_msg, retryable, kill_child, remove_staging_dir)
    local callbacks = self:_teardownDetached(fail_code, fail_msg, retryable, kill_child, remove_staging_dir)
    self:_invokeCallbacks(callbacks)
end

function Bus:_buildConfigPayload()
    local cfg = {}
    for k, v in pairs(self._config or {}) do cfg[k] = v end
    local limits, now = {}, monotonic()
    for scope, item in pairs(self._rate_limits) do
        if item.t > now and (item.gen == nil or item.gen == self._session_gen) then limits[scope] = item.t end
    end
    cfg.rate_limits = limits
    return cfg
end

-- Drain ALL unread response frames BEFORE checking waitpidNoHang, fenced strictly to probe_epoch.
function Bus:_probeRunning()
    if not self:isRunning() then return false end
    local probe_epoch = self._epoch
    local p = {{fd = self._read_fd, events = PosixIpc.POLLIN}}
    local rc = PosixIpc.poll(p, 0)
    if rc and rc > 0 and bit.band(p[1].revents, PosixIpc.POLLIN) ~= 0 then
        self:_pollOnce()
        if not self:isRunning() or self._epoch ~= probe_epoch then return self:isRunning() end
    end
    if PosixIpc.waitpidNoHang(self._pid) then
        if self:isRunning() and self._epoch == probe_epoch then self:_pollOnce() end
        if self:isRunning() and self._epoch == probe_epoch then
            self._pid = nil
            self:_teardown("WORKER_RESTARTED", "后台进程已回收", true, false)
        end
        return self:isRunning()
    end
    if rc and rc > 0 and self._epoch == probe_epoch then
        local rev = p[1].revents
        if bit.band(rev, bit.bor(PosixIpc.POLLHUP, PosixIpc.POLLERR, PosixIpc.POLLNVAL)) ~= 0 then
            self:_teardown("WORKER_RESTARTED", "后台进程已结束", true, false)
            return self:isRunning()
        end
    end
    return self:isRunning()
end

function Bus:_ensureStarted()
    self:_reapZombies()
    -- The probe may settle receipts whose callbacks shut the bus down: no worker is started then.
    local seq = self._shutdown_seq
    if self:_probeRunning() then return true end
    if seq ~= self._shutdown_seq then return fail("CANCELLED", "后台进程已关闭") end
    if self:isRunning() then return true end
    if self._shutting_down then return fail("CANCELLED", "后台进程正在关闭") end
    if not PosixIpc.available() then
        return fail("WORKER_UNAVAILABLE", "POSIX worker IPC is unavailable on this host")
    end
    PosixIpc.ignoreSigpipe()

    local ok_dir, dir_err = self:_ensureStagingDir()
    if not ok_dir then return nil, dir_err end
    self:_sweepRetired()
    local next_epoch = self._epoch + 1
    local epoch_dir = self:epochDir(next_epoch)
    rm_tree(epoch_dir, 2)
    if not PosixIpc.mkdirPrivateExclusive(epoch_dir) then
        return fail("WORKER_SPAWN_FAILED", "无法创建后台进程暂存目录")
    end
    local options_json = JsonFast.encode(self._worker_options) or "{}"

    local pid, rfd, wfd
    if self._spawn_fn then
        pid, rfd, wfd = self._spawn_fn()
    else
        local ok_util, ffiutil = pcall(require, "ffi/util")
        if not ok_util or type(ffiutil.runInSubProcess) ~= "function" then
            return fail("WORKER_UNAVAILABLE", "KOReader ffi/util subprocess API unavailable")
        end
        local exe = PosixIpc.selfExecutable()
        local entry_script = self._plugin_root .. "/kovelia/core/worker/entry.lua"
        local argv = {
            exe,
            entry_script,
            self._plugin_root,
            self._koreader_root,
            epoch_dir,
            tostring(self._idle_timeout_s),
            tostring(self._rss_recycle_kb),
            self._bootstrap_module,
            options_json,
        }
        pid, rfd, wfd = ffiutil.runInSubProcess(function(_, child_write_fd, child_read_fd)
            PosixIpc.remapAndExec(child_read_fd, child_write_fd, argv)
        end, "bidi", false)
    end

    if not pid or pid == false or not rfd or not wfd then
        rm_tree(epoch_dir, 2)
        return fail("WORKER_SPAWN_FAILED", "无法启动后台进程：" .. tostring(rfd))
    end

    if not PosixIpc.setNonBlocking(rfd) or not PosixIpc.setNonBlocking(wfd) then
        PosixIpc.close(rfd)
        PosixIpc.close(wfd)
        PosixIpc.killProcessGroup(pid, 15)
        if not PosixIpc.waitpidNoHang(pid) then self._reap_pids[#self._reap_pids + 1] = pid end
        rm_tree(epoch_dir, 2)
        return fail("WORKER_SPAWN_FAILED", "无法将后台进程管道设为非阻塞")
    end
    PosixIpc.setCloexec(rfd, true)
    PosixIpc.setCloexec(wfd, true)

    self._epoch = next_epoch
    self._reqs_sent = 0
    self._pid = pid
    self._read_fd = rfd
    self._write_fd = wfd
    self._reader = Protocol.newReader(Protocol.MAX_FRAME_BYTES)
    self._writer = Protocol.newWriter(Protocol.MAX_PARENT_TX_BYTES)
    self._cancelled_acks = {}
    Telemetry.count("worker_spawns")

    local spawn_epoch = self._epoch
    local cfg_ok, cfg_err, tore_down = self:_sendCtl("configure", self:_buildConfigPayload())
    if not cfg_ok then
        if not tore_down and self._epoch == spawn_epoch then
            self:_teardown(nil, nil, false, true)
        end
        return nil, cfg_err
    end
    return true
end

-- Returns: true | nil, err, tore_down_bool
function Bus:_send(msg)
    if not self:isRunning() then return nil, {code = "WORKER_NOT_RUNNING", message = "Worker not running", retryable = true}, false end
    local send_epoch = self._epoch
    msg.v = Protocol.VERSION
    msg.epoch = send_epoch
    local ok, err = self._writer:enqueue(msg)
    if not ok then return nil, err, false end
    Telemetry.count("ipc_frames_tx")
    local fres, ferr = self._writer:flush(function(slice)
        return PosixIpc.writeNonBlocking(self._write_fd, slice)
    end)
    if not fres then
        -- Drain any unread terminal results sitting in _read_fd BEFORE failing remaining jobs!
        local cbs = self:_drainAndTeardown(send_epoch, "WORKER_RESTARTED", "后台进程连接中断，请重试", true, true)
        self:_invokeCallbacks(cbs)
        return nil, ferr, true
    end
    return true
end

function Bus:_sendCtl(op, payload)
    if not self:isRunning() then return true end
    return self:_send({kind = "ctl", op = op, gen = self._session_gen, payload = payload or {}})
end

function Bus:configure(cfg)
    self._config = cfg or {}
    self._synced_sig = Bus.credentialSignature(self._config)
    if self:isRunning() then
        local epoch = self._epoch
        local ok, err, tore_down = self:_sendCtl("configure", self:_buildConfigPayload())
        if not ok then
            if not tore_down and self._epoch == epoch then
                self:_teardown("WORKER_RESTARTED", "配置后台进程失败", true, true)
            end
            return nil, err
        end
    end
    return true
end

function Bus:_checkAdmission(opts)
    if self._shutting_down then
        return fail("CANCELLED", "后台进程正在关闭")
    end
    if self._suspended then
        local _, e = fail("SUSPENDED", "设备休眠中，已暂停网络操作", true)
        e.lifecycle = true
        return nil, e
    end
    if self._network_down and opts.requires_network ~= false then
        local _, e = fail("NETWORK_OFFLINE", "网络已断线", true)
        e.lifecycle = true
        return nil, e
    end
    if self._in_flight >= self._max_in_flight then
        return fail("IPC_BACKPRESSURE", "后台任务已达上限，请稍候", true)
    end
    return true
end

function Bus:sessionGeneration() return self._session_gen end

-- The request is refused when the session or the bus changed since the caller decided to send it:
-- opts.expected_gen (the caller's session generation), and the generation and shutdown sequence at
-- entry, checked again after _ensureStarted (which may settle receipts, a sign-in among them).
function Bus:_stale(gen, seq, expected)
    if self._shutting_down or seq ~= self._shutdown_seq then return {code = "CANCELLED", message = "后台进程已关闭", retryable = false} end
    if gen ~= self._session_gen or (expected ~= nil and expected ~= self._session_gen) then
        return {code = "ACCOUNT_CHANGED", message = "账号已切换", retryable = false}
    end
end

function Bus:submit(op, payload, opts, on_done, on_progress)
    opts = opts or {}
    local entry_gen, entry_seq = self._session_gen, self._shutdown_seq
    local stale = self:_stale(entry_gen, entry_seq, opts.expected_gen)
    if stale then
        if on_done then on_done(nil, stale) end
        return nil, stale
    end
    local adm_ok, adm_err = self:_checkAdmission(opts)
    if not adm_ok then
        if on_done then on_done(nil, adm_err) end
        return nil, adm_err
    end

    local started, se = self:_ensureStarted()
    if not started then
        if on_done then on_done(nil, se) end
        return nil, se
    end

    stale = self:_stale(entry_gen, entry_seq, opts.expected_gen)
    if stale then
        if on_done then on_done(nil, stale) end
        return nil, stale
    end
    adm_ok, adm_err = self:_checkAdmission(opts)
    if not adm_ok then
        if on_done then on_done(nil, adm_err) end
        return nil, adm_err
    end

    self._job_seq = self._job_seq + 1
    local job_id = "j-" .. tostring(self._epoch) .. "-" .. tostring(self._job_seq)
    local lane = self._task_lanes[op] or opts.lane or "interactive"
    local req_payload = {}
    for k, v in pairs(payload or {}) do req_payload[k] = v end
    req_payload.lane = lane

    local job = {
        lane = lane,
        gen = self._session_gen,
        op = op,
        payload = req_payload,
        on_done = on_done,
        on_progress = on_progress,
        -- The user is waiting for this job: its result is collected at the foreground pace, while the
        -- worker still runs it in its own lane and slot.
        foreground = opts.foreground == true,
        shutdown_seq = entry_seq,
        requires_network = opts.requires_network,
    }
    local ok, err = self:_sendReq(job_id, job)
    if not ok then
        if on_done then on_done(nil, err) end
        return nil, err
    end
    return job_id
end

-- Sends a request of the current worker epoch and registers the job; job.sent is its position among
-- this worker's requests (compared with the count a worker reports when it exits).
function Bus:_sendReq(job_id, job)
    local ok, err = self:_send({kind = "req", job_id = job_id, gen = job.gen, op = job.op, payload = job.payload})
    if not ok then return nil, err end
    self._reqs_sent = (self._reqs_sent or 0) + 1
    job.epoch, job.sent = self._epoch, self._reqs_sent
    self._jobs[job_id] = job
    self._in_flight = self._in_flight + 1
    self:_schedulePoll(job.lane == "interactive" or job.foreground, job.lane == "interactive")
    return true
end

-- A worker that exited by itself (idle, heap or RSS recycle) reports how many requests it received;
-- later requests were still in the pipe and never ran. They move to a new worker under the same job
-- id instead of failing. Returns the deferred callback item that resubmits them, or nil.
function Bus:_takeUnreceived(bye, epoch)
    local received = type(bye) == "table" and tonumber(bye.requests_received)
    if not received then return nil end
    local list = {}
    for job_id, job in pairs(self._jobs) do
        -- At most twice per job: a worker that keeps exiting before reading must not loop forever.
        if job.epoch == epoch and (job.sent or 0) > received and job.gen == self._session_gen
            and (job.resubmits or 0) < 2 then
            job.resubmits = (job.resubmits or 0) + 1
            list[#list + 1] = {id = job_id, job = job}
            self._jobs[job_id] = nil
            self._in_flight = math.max(0, self._in_flight - 1)
            -- Still the caller's job while it waits to move: cancel and cancelLane reach it here.
            self._handoff[job_id] = job
        end
    end
    if #list == 0 then return nil end
    table.sort(list, function(a, b) return a.job.sent < b.job.sent end)
    Telemetry.count("worker_resubmits", #list)
    -- Each job is either sent to the new worker or settled with the reason it cannot be: exactly once.
    -- The same checks as submit, before and after starting the worker (which may run callbacks).
    return {fn = function()
        for _, item in ipairs(list) do
            local job = item.job
            if self._handoff[item.id] == job then
                local admission = {requires_network = job.requires_network}
                -- Ownership first, after every step that may run callbacks: a job cancelled meanwhile is
                -- settled by nobody (like any cancelled job), whatever else changed.
                local function owned() return self._handoff[item.id] == job end
                local function check()
                    if not owned() then return false end
                    local e = self:_stale(job.gen, job.shutdown_seq)
                    if e then return e end
                    local ok, ae = self:_checkAdmission(admission)
                    if not ok then return ae end
                end
                local err = check()
                if err == nil then
                    local started, se = self:_ensureStarted()
                    if not owned() then err = false elseif not started then err = se else err = check() end
                end
                if err == nil then
                    -- Still in _handoff while it is sent: a cancel, lane cancel or shutdown run by the
                    -- callbacks of a failed send finds it there.
                    local ok, e = self:_sendReq(item.id, job)
                    if not owned() then
                        -- Cancelled meanwhile: a job registered by the send is cancelled like any other,
                        -- and nobody is called back.
                        if ok and self._jobs[item.id] == job then self:cancel(item.id) end
                        err = false
                    else
                        self._handoff[item.id] = nil
                        -- Whether _sendReq succeeded or failed (a failed send runs _invokeCallbacks),
                        -- a shutdown or session change that happened meanwhile takes precedence.
                        local late = self:_stale(job.gen, job.shutdown_seq)
                        if late then
                            if ok and self._jobs[item.id] == job then
                                self._jobs[item.id] = nil
                                self._in_flight = math.max(0, self._in_flight - 1)
                                self._cancelled_acks[item.id] = true
                            end
                            err = late
                        elseif not ok then
                            err = e
                        end
                    end
                elseif err ~= false then
                    self._handoff[item.id] = nil
                end
                if err and job.on_done then pcall(job.on_done, nil, err, {}) end
            end
        end
    end}
end

-- A submitted background-lane job the user now waits for: its result is collected at the foreground
-- pace from here on (the worker side is unchanged).
function Bus:promote(job_id)
    local job = self._jobs[job_id]
    if not job or job.foreground then return false end
    job.foreground = true
    self:_schedulePoll(true)
    return true
end

function Bus:cancel(job_id)
    if self._handoff[job_id] then
        self._handoff[job_id] = nil
        return true
    end
    local job = self._jobs[job_id]
    if not job then return false end
    self._jobs[job_id] = nil
    self._in_flight = math.max(0, self._in_flight - 1)
    if self:isRunning() then
        local epoch = self._epoch
        self._cancelled_acks[job_id] = true
        local ok, _, tore_down = self:_send({kind = "cancel", job_id = job_id, gen = job.gen})
        if not ok then
            if not tore_down and self._epoch == epoch then
                self:_teardown("WORKER_RESTARTED", "取消控制送出失败，已重置后台进程", true, true)
            end
            return true
        end
        self:_schedulePoll(false)
    end
    if not self:_needsPoll() then self:_stopTimer() end
    return true
end

function Bus:cancelLane(lane)
    local removed_ids, handed = {}, 0
    for id, job in pairs(self._handoff) do
        if job.lane == lane then self._handoff[id] = nil; handed = handed + 1 end
    end
    for id, job in pairs(self._jobs) do
        if job.lane == lane then
            self._jobs[id] = nil
            self._in_flight = math.max(0, self._in_flight - 1)
            removed_ids[#removed_ids + 1] = id
        end
    end
    if self:isRunning() and #removed_ids > 0 then
        local epoch = self._epoch
        for i = 1, #removed_ids do self._cancelled_acks[removed_ids[i]] = true end
        local ok, _, tore_down = self:_sendCtl("cancel_lane", {lane = lane})
        if not ok then
            if not tore_down and self._epoch == epoch then
                self:_teardown("WORKER_RESTARTED", "取消通道控制送出失败，已重置后台进程", true, true)
            end
            return #removed_ids + handed
        end
        self:_schedulePoll(false)
    end
    if not self:_needsPoll() then self:_stopTimer() end
    return #removed_ids + handed
end

-- Canonical fingerprint of every field that affects Jar:header() matching.
-- Canonical fingerprint of the session credentials: the token and every field that affects
-- cookie matching. The token itself is hashed so the fingerprint can be logged or compared freely.
function Bus.credentialSignature(creds)
    creds = type(creds) == "table" and creds or {}
    local parts = {}
    for _, c in ipairs(type(creds.cookies) == "table" and creds.cookies or {}) do
        if type(c) == "table" then
            parts[#parts + 1] = table.concat({
                tostring(c.name or ""), tostring(c.value or ""), tostring(c.domain or ""), tostring(c.path or ""),
                tostring(c.expires or ""), c.secure == false and "0" or "1", c.host_only == false and "0" or "1",
            }, "\31")
        end
    end
    table.sort(parts)
    local token = type(creds.token) == "string" and Hash.sha256(creds.token) or ""
    return token .. "\29" .. table.concat(parts, "\30")
end

-- Refresh cookies for the SAME generation without clearing Retry-After or resetting the pool.
-- Refresh the credentials of the SAME generation (e.g. a renewed token) without a session reset:
-- Retry-After state and pooled connections stay.
function Bus:updateCredentials(creds)
    creds = creds or {}
    self._config = self._config or {}
    self._config.token = creds.token or false
    self._config.cookies = creds.cookies or {}
    self._synced_sig = Bus.credentialSignature(creds)
    if self:isRunning() then
        local epoch = self._epoch
        local ok, err, tore_down = self:_sendCtl("configure", self:_buildConfigPayload())
        if not ok then
            if not tore_down and self._epoch == epoch then
                self:_teardown("WORKER_RESTARTED", "更新登录凭据失败", true, true)
            end
            return nil, err
        end
    end
    return true
end

-- Bring the worker session in line with the foreground session: another account or foreground
-- generation resets it (strictly advancing the worker generation so queued jobs are always fenced,
-- even if the foreground generation reused the same number); new cookies of the same session are
-- pushed without a reset; an unchanged session costs nothing.
function Bus:ensureSession(account_key, fg_gen, creds)
    fg_gen = tonumber(fg_gen) or 0
    creds = creds or {}
    local sig = Bus.credentialSignature(creds)
    if not self._session_synced or self._synced_account ~= account_key or self._synced_fg_gen ~= fg_gen then
        -- Publish synchronization state BEFORE onSessionChanged fires re-entrant callbacks.
        self._session_synced = true
        self._synced_account = account_key
        self._synced_fg_gen = fg_gen
        self._synced_sig = sig
        self:onSessionChanged(math.max(fg_gen, self._session_gen + 1), creds, true)
    elseif self._synced_sig ~= sig then
        self:updateCredentials(creds)
    end
    return sig
end

function Bus:onSessionChanged(new_gen, creds, keep_sync_meta)
    creds = creds or {}
    if not keep_sync_meta then
        -- Direct reset invalidates ensureSession identity so a subsequent ensureSession re-syncs.
        self._session_synced = false
        self._synced_account = nil
        self._synced_fg_gen = nil
        self._synced_sig = Bus.credentialSignature(creds)
    end
    local target_gen = tonumber(new_gen)
    if not target_gen or target_gen <= self._session_gen then
        target_gen = self._session_gen + 1
    end
    self._session_gen = target_gen
    self._config = self._config or {}
    self._config.token = creds.token or false
    self._config.cookies = creds.cookies or {}
    -- Credentialed Retry-After belongs to the session that received it.
    for scope, item in pairs(self._rate_limits) do
        if item.gen ~= nil then self._rate_limits[scope] = nil end
    end

    local stale_callbacks = {}
    for id, job in pairs(self._jobs) do
        if job.gen ~= self._session_gen then
            self._jobs[id] = nil
            self._in_flight = math.max(0, self._in_flight - 1)
            self._cancelled_acks[id] = true
            if job.on_done then stale_callbacks[#stale_callbacks + 1] = {fn = job.on_done, err = {code = "ACCOUNT_CHANGED", message = "账号已切换", retryable = false}} end
        end
    end

    if self:isRunning() then
        local epoch = self._epoch
        local ok, _, tore_down = self:_sendCtl("reset_session", {token = creds.token, cookies = creds.cookies or {}})
        if not ok and not tore_down and self._epoch == epoch then
            local extra = self:_teardownDetached("ACCOUNT_CHANGED", "账号已切换，后台进程已重置", false, true)
            for i = 1, #extra do stale_callbacks[#stale_callbacks + 1] = extra[i] end
        end
    end

    if self:_needsPoll() then self:_schedulePoll(false) else self:_stopTimer() end
    self:_invokeCallbacks(stale_callbacks)
end

function Bus:onSuspend()
    self._suspended = true
    self:_stopTimer()
    local callbacks = {}
    if self:isRunning() then
        local epoch = self._epoch
        local ok, _, tore_down = self:_sendCtl("suspend", {})
        if tore_down or self._epoch ~= epoch then
            -- Original epoch was already torn down (or replaced inside its teardown callback); do not touch replacement state!
            return
        end
        if not ok or (self._writer and self._writer:hasPending()) then
            -- Read finished results first (they keep e.g. a cover Retry-After deadline).
            callbacks = self:_drainAndTeardown(epoch, "SUSPENDED", "设备进入休眠，已暂停操作", true, true)
            self:_invokeCallbacks(callbacks)
            return
        end
    end
    local pending = self._jobs
    self._jobs = {}
    self._in_flight = 0
    local err = {code = "SUSPENDED", message = "设备进入休眠，已暂停操作", retryable = true, lifecycle = true}
    for id, job in pairs(pending) do
        self._cancelled_acks[id] = true
        if job.on_done then callbacks[#callbacks + 1] = {fn = job.on_done, err = err} end
    end
    self:_invokeCallbacks(callbacks)
end

function Bus:onResume()
    self._suspended = false
    self:_reapZombies()
    if self:isRunning() and self:_needsPoll() then
        self:_schedulePoll(true)
    end
end

function Bus:onNetworkDisconnecting()
    self._network_down = true
    if self:isRunning() then
        local epoch = self._epoch
        local ok, _, tore_down = self:_sendCtl("network_down", {})
        if (not ok or (self._writer and self._writer:hasPending())) and not tore_down and self._epoch == epoch then
            self:_invokeCallbacks(self:_drainAndTeardown(epoch, "NETWORK_OFFLINE", "网络已断线", true, true))
        end
    end
end

function Bus:onNetworkDisconnected()
    self._network_down = true
    if self:isRunning() then
        local epoch = self._epoch
        local ok, _, tore_down = self:_sendCtl("network_down", {})
        if (not ok or (self._writer and self._writer:hasPending())) and not tore_down and self._epoch == epoch then
            self:_invokeCallbacks(self:_drainAndTeardown(epoch, "NETWORK_OFFLINE", "网络已断线", true, true))
        end
    end
end

function Bus:onNetworkConnected()
    self._network_down = false
end

function Bus:isNetworkDown() return self._network_down == true end

-- A reconnect can be broadcast while no plugin host exists (e.g. a document is opening). A new
-- host calls this with KOReader's current state: a stale "offline" is cleared only when
-- is_connected() confirms the connection. Returns true when it was cleared.
function Bus:reconcileNetwork(is_connected)
    if not self._network_down or self._suspended then return false end
    local ok, connected = pcall(is_connected)
    if not (ok and connected) then return false end
    self:onNetworkConnected()
    return true
end

function Bus:shutdown()
    -- Nested shutdown is a strict no-op so outer _shutting_down cannot be cleared prematurely.
    if self._shutting_down then return end
    self._shutting_down = true
    self._shutdown_seq = self._shutdown_seq + 1
    if self:isRunning() then
        pcall(self._sendCtl, self, "shutdown", {})
    end
    local callbacks = self:_teardownDetached("CANCELLED", "后台进程已关闭", false, true, true)
    self:_invokeCallbacks(callbacks)
    self._shutting_down = false
end

-- Settle one decoded frame into bus state WITHOUT invoking user callbacks yet.
-- Appends deferred callback items into `out_cbs`; returns `saw_bye` boolean.
-- A result too large for one frame arrives as {staged_result, sha256, bytes}: a JSON file in the
-- job's own directory. It is read, verified and decoded here, so callers always get the value.
function Bus:_loadStagedResult(value, job_dir)
    if not job_dir or value.staged_result ~= job_dir .. "/result.json" then
        return nil, {code = "STAGED_RESULT_INVALID", message = "后台结果位置异常", retryable = true}
    end
    local f = io.open(value.staged_result, "rb")
    local data = f and f:read("*a")
    if f then f:close() end
    if type(data) ~= "string" or #data ~= value.bytes or Hash.sha256(data) ~= value.sha256 then
        return nil, {code = "STAGED_RESULT_INVALID", message = "后台结果校验失败", retryable = true}
    end
    local decoded, de = JsonFast.decode(data, {max_bytes = Protocol.MAX_STAGED_RESULT_BYTES})
    if decoded == nil then return nil, de or {code = "STAGED_RESULT_INVALID", message = "后台结果无法解析", retryable = true} end
    return decoded
end

-- Settle one decoded frame into bus state WITHOUT invoking user callbacks yet.
-- Appends deferred callback items into `out_cbs`; returns `saw_bye` boolean.
function Bus:_settleFrame(msg, poll_epoch, out_cbs)
    Telemetry.count("ipc_frames_rx")
    if msg.kind == "hello" then
        self._last_hello = msg.payload
        return false
    end
    if msg.kind == "bye" then
        -- Require exact worker epoch match on bye.
        if msg.epoch == poll_epoch then self._last_bye = msg.payload end
        return msg.epoch == poll_epoch
    end
    if msg.epoch ~= nil and msg.epoch ~= poll_epoch then
        return false
    end
    local p = type(msg.payload) == "table" and msg.payload or {}

    -- Keep Retry-After learned by any result, including cancelled or stale ones.
    if msg.kind == "res" and not p.ok and type(p.error) == "table" and type(p.error.rate_scope) == "string" then
        local scope = p.error.rate_scope
        if scope:sub(1, 5) ~= "auth:" or msg.gen == self._session_gen then
            self:noteRateLimit(scope, p.error.retry_until)
        end
    end

    -- Settle cancelled-job acks BEFORE the generation fence so generation rollovers never leak acks.
    if msg.kind == "res" and msg.job_id and self._cancelled_acks[msg.job_id] then
        self._cancelled_acks[msg.job_id] = nil
        self:_removeJobDir(poll_epoch, msg.job_id)
        return false
    end

    local job = msg.job_id and self._jobs[msg.job_id]
    if msg.gen ~= self._session_gen or not job then
        if msg.kind == "res" then self:_removeJobDir(poll_epoch, msg.job_id) end
        return false
    end

    if msg.kind == "prog" then
        if job.on_progress then
            out_cbs[#out_cbs + 1] = {fn = job.on_progress, value = msg.payload, gen = msg.gen,
                shutdown_seq = self._shutdown_seq, check_gen = true, is_progress = true}
        end
        return false
    end
    if msg.kind == "res" then
        self._jobs[msg.job_id] = nil
        self._in_flight = math.max(0, self._in_flight - 1)
        local job_dir = self:jobDir(poll_epoch, msg.job_id)
        local value, err = p.value, nil
        if not p.ok then
            value, err = nil, p.error or {code = "WORKER_FAILED", message = "后台操作失败", retryable = false}
        elseif type(value) == "table" and value.staged_result ~= nil then
            value, err = self:_loadStagedResult(value, job_dir)
        end
        if job.on_done then
            out_cbs[#out_cbs + 1] = {fn = job.on_done, value = value, err = err, gen = msg.gen,
                shutdown_seq = self._shutdown_seq, check_gen = true, job_dir = job_dir}
        elseif job_dir then
            rm_tree(job_dir, 1)
        end
    end
    return false
end

-- Drain readable inbound frames from _read_fd without invoking callbacks yet.
-- Retries EINTR transparently; when drain_all == true (teardown drain), reads all
-- available non-blocking pipe bytes without an artificial read-count cap until EAGAIN/EOF/bye.
function Bus:_readAvailableFrames(poll_epoch, out_cbs, drain_all)
    local received_any = false
    local reads = 0
    while drain_all or reads < 32 do
        if not self:isRunning() or self._epoch ~= poll_epoch then break end
        local chunk, rerr = PosixIpc.readNonBlocking(self._read_fd, 16384)
        if chunk == "" then
            return received_any, "eof", false
        elseif chunk == nil then
            if rerr == "EAGAIN" then
                break
            elseif rerr ~= "EINTR" then
                return received_any, "read_err", true
            end
        else
            reads = reads + 1
            local frames, perr = self._reader:push(chunk)
            if not frames then
                return received_any, "protocol_err:" .. tostring(perr and perr.code), true
            end
            if #frames > 0 then received_any = true end
            for i = 1, #frames do
                local saw_bye = self:_settleFrame(frames[i], poll_epoch, out_cbs)
                if saw_bye then
                    return received_any, "bye", false
                end
            end
        end
    end
    return received_any, nil, false
end

function Bus:_drainAndTeardown(expected_epoch, fail_code, fail_msg, retryable, kill_child)
    local out_cbs = {}
    if self:isRunning() and self._epoch == expected_epoch then
        local _, disconnect = self:_readAvailableFrames(expected_epoch, out_cbs, true)
        -- A worker that said bye before the write failed: what it never read moves to the next one.
        local resubmit = disconnect == "bye" and self:_takeUnreceived(self._last_bye, expected_epoch) or nil
        local td_cbs = self:_teardownDetached(fail_code, fail_msg, retryable, kill_child)
        for i = 1, #td_cbs do out_cbs[#out_cbs + 1] = td_cbs[i] end
        if resubmit then out_cbs[#out_cbs + 1] = resubmit end
    end
    return out_cbs
end

-- Read inbound terminal frames FIRST, settle the entire batch, flush outbound writes,
-- tear down cleanly if EOF/bye/error occurred, and ONLY THEN invoke deferred callbacks!
function Bus:_pollOnce()
    Telemetry.count("ipc_polls")
    self:_reapZombies()
    if not self:isRunning() then
        self:_stopTimer()
        return false
    end

    local poll_epoch = self._epoch
    local deferred_cbs = {}

    -- 1. Drain readable frames BEFORE flushing writes so an unread result before exit/EPIPE is NEVER lost!
    local received_any, disconnect, kill_child = self:_readAvailableFrames(poll_epoch, deferred_cbs, false)

    -- 2. If still connected, flush any pending outbound writes.
    if not disconnect and self:isRunning() and self._epoch == poll_epoch and self._writer:hasPending() then
        local fres = self._writer:flush(function(slice)
            return PosixIpc.writeNonBlocking(self._write_fd, slice)
        end)
        if not fres then
            -- Drain completely (retrying EINTR, full drain budget) before declaring teardown! A bye read
            -- here still hands the unread requests over.
            local _, late = self:_readAvailableFrames(poll_epoch, deferred_cbs, true)
            if late == "bye" then
                disconnect, kill_child = "bye", false
            else
                disconnect, kill_child = "write_err", true
            end
        end
    end

    -- 3. Settle teardown BEFORE invoking any callbacks so re-entrant submits see clean state.
    if disconnect and self._epoch == poll_epoch then
        local msg = disconnect == "bye" and "后台进程已回收" or "后台进程连接中断，请重试"
        local resubmit = disconnect == "bye" and self:_takeUnreceived(self._last_bye, poll_epoch) or nil
        local td_cbs = self:_teardownDetached("WORKER_RESTARTED", msg, true, kill_child)
        for i = 1, #td_cbs do deferred_cbs[#deferred_cbs + 1] = td_cbs[i] end
        if resubmit then deferred_cbs[#deferred_cbs + 1] = resubmit end
    end

    -- 4. Update adaptive timer state before running callbacks.
    if self:isRunning() and self._epoch == poll_epoch then
        if self:_needsPoll() then
            -- Early foreground looks do not count as backoff steps.
            if received_any then
                self._poll_step = 1
            elseif not self._early_at then
                self._poll_step = self._poll_step + 1
            end
            self:_schedulePoll(false)
        else
            self:_stopTimer()
        end
    end

    -- 5. Invoke all settled callbacks safely (rechecking session generation & shutdown state at delivery).
    self:_invokeCallbacks(deferred_cbs)
    return received_any
end

return Bus
