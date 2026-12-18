-- Standalone clean-exec persistent LuaJIT worker.
-- Launched via: luajit <plugin_root>/kovelia/core/worker/entry.lua <plugin_root> <koreader_root>
--               <epoch_staging_dir> <idle_s> <rss_kb> <bootstrap_module> <options_json>
-- FD 3 carries parent->worker frames and FD 4 worker->parent frames (64 KiB length-prefixed JSON).
-- Never opens SDL, UIManager, the framebuffer or SQLite.
-- The bootstrap module returns function(registry, options) and registers every task; core knows
-- no task by name except the built-in ping. Each job owns <epoch_staging_dir>/<job_id>/; the parent
-- removes that directory once the result is delivered or discarded.
local plugin_root = assert(arg[1], "plugin_root required")
local koreader_root = arg[2] or ""
local staging_dir = assert(arg[3], "staging_dir required")
local idle_timeout_s = tonumber(arg[4]) or 60
local rss_recycle_kb = tonumber(arg[5]) or (48 * 1024)
local bootstrap_module = assert(arg[6], "bootstrap module required")
local options_json = arg[7] or "{}"

if koreader_root ~= "" then
    package.path = koreader_root .. "/?.lua;" .. koreader_root .. "/common/?.lua;" .. koreader_root .. "/common/?/init.lua;" .. package.path
    package.cpath = koreader_root .. "/common/?.so;" .. koreader_root .. "/libs/?.so;" .. package.cpath
    pcall(require, "setupkoenv")
end
package.path = plugin_root .. "/?.lua;" .. package.path

local bit = require("bit")
local PosixIpc = require("kovelia.core.worker.posix_ipc")
local Protocol = require("kovelia.core.worker.protocol")
local Registry = require("kovelia.core.worker.registry")
local Http = require("kovelia.core.infra.http")
local Http11 = require("kovelia.core.infra.http11")
local Hash = require("kovelia.core.infra.hash")
local JsonFast = require("kovelia.core.infra.json_fast")
local Telemetry = require("kovelia.core.infra.telemetry")

local FD_IN = 3
local FD_OUT = 4
local MAX_PENDING_JOBS = 32
local LANE_PRIORITY = {interactive = 1, cover = 2, sync = 3, background = 4}

PosixIpc.ignoreSigpipe()
if not PosixIpc.setNonBlocking(FD_IN) or not PosixIpc.setNonBlocking(FD_OUT) then
    os.exit(125)
end

local function clock_now()
    return Telemetry.monotonicNow() or Telemetry.now()
end

local options = JsonFast.decode(options_json) or {}
local registry = Registry.new()
require(bootstrap_module)(registry, options)

local reader = Protocol.newReader(Protocol.MAX_FRAME_BYTES)
local writer = Protocol.newWriter(Protocol.MAX_WORKER_TX_BYTES)

local worker_epoch = 0
local current_gen = 0
local pool = Http11.newPool{idle_ttl = 30, max_idle = 6, clock = clock_now}
-- Credentials of the current session generation and transport settings from the parent.
local session = {token = nil, cookies = {}}
local config = {test_mode = false, cafile = nil}
-- Shared across tasks: per-origin pacing and Retry-After limits (monotonic seconds).
local rate_limits = {}
local last_request = {}

local pending_queue = {}
local active_tasks = {}
local active_count = 0
local pending_results = {}
local pr_head, pr_tail = 1, 0
local exclusive_busy = false
local slot_active = {}
local last_activity = clock_now()
-- Request frames received from the parent; reported in every bye, so the parent can resubmit the
-- requests that were still in the pipe when the worker decided to exit.
local requests_received = 0
local shutdown_requested = false
local shutdown_reason = nil
local poll_wakeups = 0
-- Why poll() returned: zero timeout requested, a task fd ready, the parent pipe, or a timeout (diagnostics).
local wake_reasons = {zero = 0, task_fd = 0, ipc = 0, timeout = 0, other = 0}

local function lifecycle_error(code)
    local messages = {CANCELLED = "操作已取消", SUSPENDED = "设备休眠，已暂停网络操作",
        NETWORK_OFFLINE = "网络已断开", ACCOUNT_CHANGED = "账号已切换"}
    return {code = code, message = messages[code] or "操作已取消", retryable = code ~= "CANCELLED" and code ~= "ACCOUNT_CHANGED",
        lifecycle = true}
end

-- A recycling worker's bye must reach the parent (it carries requests_received): the worker waits until
-- it is written completely or the parent is gone (EPIPE, hang-up, shutdown) — never exits with it
-- unwritten, so the parent never mistakes the exit for a crash with requests unaccounted for.
local flush_writer
-- The wait is on the pipe alone (writable, or the parent's end closed): no periodic wake-up while the
-- parent is not reading (asleep); each wake-up is counted like the main loop's.
local function flush_bye()
    flush_writer()
    while writer:hasPending() and not shutdown_requested do
        local entry = {fd = FD_OUT, events = PosixIpc.POLLOUT}
        local rc = PosixIpc.poll({entry}, -1)
        poll_wakeups = poll_wakeups + 1
        if not rc or bit.band(entry.revents or 0, PosixIpc.POLLHUP + PosixIpc.POLLERR) ~= 0 then return end
        flush_writer()
    end
end

local function drain_pending_results()
    while pr_head <= pr_tail do
        local msg = pending_results[pr_head]
        local ok, err = writer:enqueue(msg)
        if ok then
            pending_results[pr_head] = nil
            pr_head = pr_head + 1
        elseif err and err.code == "IPC_BACKPRESSURE" then
            return true
        else
            shutdown_requested = true
            shutdown_reason = err and err.code or "ipc_encode_fatal"
            return false
        end
    end
    pending_results = {}
    pr_head, pr_tail = 1, 0
    return true
end

local function queue_frame(msg)
    msg.v = Protocol.VERSION
    msg.epoch = worker_epoch
    if pr_head <= pr_tail then
        pr_tail = pr_tail + 1
        pending_results[pr_tail] = msg
        return drain_pending_results()
    end
    local ok, err = writer:enqueue(msg)
    if ok then return true end
    if err and err.code == "IPC_BACKPRESSURE" then
        pr_tail = pr_tail + 1
        pending_results[pr_tail] = msg
        return true
    end
    return nil, err
end

flush_writer = function()
    drain_pending_results()
    if shutdown_requested then return false end
    if not writer:hasPending() then return true end
    local res, err = writer:flush(function(slice)
        return PosixIpc.writeNonBlocking(FD_OUT, slice)
    end)
    if not res then
        shutdown_requested = true
        shutdown_reason = err and err.code or "ipc_write_failed"
        return false
    end
    drain_pending_results()
    return not shutdown_requested
end

local function job_dir(task)
    if not task.dir then
        local dir = staging_dir .. "/" .. task.job_id
        local ok, e = PosixIpc.mkdirPrivateExclusive(dir)
        if not ok then return nil, {code = "DISK_FULL", message = "无法创建暂存目录：" .. tostring(e), retryable = false} end
        task.dir = dir
    end
    return task.dir
end

local function safe_name(name)
    return type(name) == "string" and name:match("^[%w][%w_.%-]*$") ~= nil and #name <= 128
end

-- Everything a task sees. Credentials are handed out only to tasks declared as using them.
local function make_ctx(task)
    local ctx = {job_id = task.job_id, gen = task.gen, options = options}
    function ctx.cancelled() return task.cancelled == true end
    function ctx.testMode() return config.test_mode end
    -- Cooperative yield; resumes on the next loop iteration unless the job is cancelled.
    function ctx.yield(wake_at)
        if task.cancelled then return nil, lifecycle_error(task.cancel_reason or "CANCELLED") end
        return coroutine.yield({wake_at = wake_at or clock_now()})
    end
    function ctx.session()
        if not task.uses_credentials then return nil end
        return {token = session.token, cookies = session.cookies}
    end
    -- Adopt renewed cookies for the rest of this generation (e.g. after a refresh).
    function ctx.setCookies(cookies)
        if task.uses_credentials and task.gen == current_gen and type(cookies) == "table" then session.cookies = cookies end
    end
    function ctx.http(opts)
        opts = opts or {}
        return Http.new{
            origins = opts.origins, test_mode = config.test_mode, cafile = config.cafile,
            token = task.uses_credentials and session.token or nil,
            jar = opts.jar, user_agent = opts.user_agent, timeout = opts.timeout, min_interval = opts.min_interval,
            asset_test_origin = opts.asset_test_origin,
            pool = pool, clock = clock_now, rate_limits = rate_limits, last_request = last_request,
            is_cancelled = ctx.cancelled,
            on_wait = function(sock, want_r, want_w, deadline)
                if task.cancelled then return nil, lifecycle_error(task.cancel_reason or "CANCELLED") end
                local fd = sock and type(sock.getfd) == "function" and sock:getfd() or nil
                return coroutine.yield({fd = fd, want_r = want_r == true, want_w = want_w == true, wake_at = deadline})
            end,
        }
    end
    -- Path for a staged file of this job (the directory is created on first use).
    function ctx.stagePath(name)
        if not safe_name(name) then return nil, {code = "INVALID_PATH", message = "无效的暂存文件名", retryable = false} end
        local dir, e = job_dir(task)
        if not dir then return nil, e end
        return dir .. "/" .. name
    end
    function ctx.stage(name, bytes)
        local path, e = ctx.stagePath(name)
        if not path then return nil, e end
        local ok, we = PosixIpc.writeExclusiveFile(path, bytes)
        if not ok then return nil, {code = "DISK_FULL", message = "写入暂存文件失败：" .. tostring(we), retryable = false} end
        return path
    end
    function ctx.progress(payload)
        queue_frame({kind = "prog", job_id = task.job_id, gen = task.gen, payload = payload})
    end
    return ctx
end

-- Results whose encoded frame would exceed the threshold travel as a staged JSON file.
local function maybe_stage_result(task, value)
    local probe = {v = Protocol.VERSION, kind = "res", epoch = worker_epoch, job_id = task.job_id, gen = task.gen,
        payload = {ok = true, value = value}}
    local frame = Protocol.encodeFrame(probe)
    if frame and #frame <= Protocol.STAGE_THRESHOLD then return value end
    local json, je = JsonFast.encode(value, {max_bytes = Protocol.MAX_STAGED_RESULT_BYTES})
    if not json then return nil, je end
    local path, se = make_ctx(task).stage("result.json", json)
    if not path then return nil, se end
    return {staged_result = path, sha256 = Hash.sha256(json), bytes = #json}
end

local function execute_job(task)
    if task.op == "ping" then
        return {pong = true, pid = PosixIpc.getpid(), rss_kb = PosixIpc.readRssKb(), pool = pool:stats(),
            gen = current_gen, poll_wakeups = poll_wakeups, epoch = worker_epoch,
            -- A copy: the frame may be encoded later, under IPC backpressure.
            wake_reasons = {zero = wake_reasons.zero, task_fd = wake_reasons.task_fd, ipc = wake_reasons.ipc,
                timeout = wake_reasons.timeout, other = wake_reasons.other},
            active = active_count, queued = #pending_queue}
    end
    local value, err = task.spec.run(make_ctx(task), task.payload or {})
    if value == nil then
        return nil, err or {code = "WORKER_FAILED", message = "操作失败", retryable = false}
    end
    return maybe_stage_result(task, value)
end

local function can_start(spec)
    if spec.spec and spec.spec.exclusive and exclusive_busy then return false end
    local slot = spec.spec and spec.spec.slot
    if slot then return (slot_active[slot] or 0) < registry.slots[slot] end
    return true
end

local function acquire_slots(task)
    if task.spec and task.spec.exclusive then exclusive_busy = true end
    local slot = task.spec and task.spec.slot
    if slot then slot_active[slot] = (slot_active[slot] or 0) + 1 end
end

local function release_slots(task)
    if task.spec and task.spec.exclusive then exclusive_busy = false end
    local slot = task.spec and task.spec.slot
    if slot then slot_active[slot] = math.max(0, (slot_active[slot] or 0) - 1) end
end

local function deliver_terminal(job_id, gen, ok_flag, value_or_err)
    local msg = {kind = "res", job_id = job_id, gen = gen,
        payload = ok_flag and {ok = true, value = value_or_err} or {ok = false, error = value_or_err}}
    local queued, err = queue_frame(msg)
    if queued then return true end
    local compact = {kind = "res", job_id = job_id, gen = gen,
        payload = {ok = false, error = {code = err and err.code or "IPC_FRAME_TOO_LARGE", message = "响应超过 IPC 上限", retryable = false}}}
    if not queue_frame(compact) then
        shutdown_requested = true
        shutdown_reason = "ipc_delivery_failed"
        return false
    end
    return true
end

local function finish_task(task)
    release_slots(task)
    if active_tasks[task.job_id] then
        active_tasks[task.job_id] = nil
        active_count = math.max(0, active_count - 1)
    end
    last_activity = clock_now()
end

-- After the last task of a burst: return the heap to the idle size (ARCHITECTURE 9: back within 2 MiB of
-- idle). Large decoded images and EPUB buffers are freed by the collector; glibc keeps freed pages
-- unless asked to trim.
local trim_ok, trim_ffi = pcall(require, "ffi")
if trim_ok then pcall(trim_ffi.cdef, "int malloc_trim(size_t pad);") end
local function settle_memory()
    if active_count > 0 or #pending_queue > 0 then return end
    collectgarbage("collect")
    collectgarbage("collect")
    if trim_ok then pcall(function() trim_ffi.C.malloc_trim(0) end) end
end

local function step_task(task, resume_ok, resume_err)
    local ok, yielded, err_res = coroutine.resume(task.co, resume_ok, resume_err)
    if not ok then
        finish_task(task)
        deliver_terminal(task.job_id, task.gen, false, {code = "WORKER_FAILED", message = tostring(yielded), retryable = false})
        return
    end
    if coroutine.status(task.co) == "dead" then
        finish_task(task)
        -- A task cancelled for a lifecycle reason ends with that reason, however its code wrapped the
        -- cancellation (EPUB writer, archive check) and also when it returned a result anyway (a chapter
        -- whose last illustration was cut off by the cancellation is not a complete chapter). Its own
        -- error, if any, is kept as the cause.
        local reason = task.cancelled and task.cancel_reason
        if reason then
            local e = lifecycle_error(reason)
            if yielded == nil and type(err_res) == "table" and err_res.code ~= reason and err_res.code ~= "CANCELLED" then
                e.cause = err_res.code
            end
            deliver_terminal(task.job_id, task.gen, false, e)
        elseif yielded ~= nil then
            deliver_terminal(task.job_id, task.gen, true, yielded)
        else
            deliver_terminal(task.job_id, task.gen, false, err_res or {code = "WORKER_FAILED", message = "操作失败", retryable = false})
        end
        yielded, err_res = nil, nil -- luacheck: ignore 311 (drop the result before collecting)
        settle_memory()
        return
    end
    if type(yielded) == "table" then
        task.wait_fd = yielded.fd
        task.wait_r = yielded.want_r == true
        task.wait_w = yielded.want_w == true
        task.wake_at = yielded.wake_at
    else
        task.wait_fd, task.wait_r, task.wait_w, task.wake_at = nil, false, false, clock_now()
    end
end

local function dispatch_queued()
    if #pending_queue == 0 then return end
    table.sort(pending_queue, function(a, b)
        local pa, pb = LANE_PRIORITY[a.lane] or 9, LANE_PRIORITY[b.lane] or 9
        if pa ~= pb then return pa < pb end
        return a.seq < b.seq
    end)
    local i = 1
    while i <= #pending_queue do
        local spec = pending_queue[i]
        if can_start(spec) then
            table.remove(pending_queue, i)
            local task = {job_id = spec.job_id, op = spec.op, spec = spec.spec, lane = spec.lane,
                uses_credentials = spec.uses_credentials, gen = spec.gen, payload = spec.payload, cancelled = false}
            acquire_slots(task)
            task.co = coroutine.create(function() return execute_job(task) end)
            active_tasks[task.job_id] = task
            active_count = active_count + 1
            step_task(task, true)
        else
            i = i + 1
        end
    end
end

local function cancel_all(predicate, reason_code)
    for i = #pending_queue, 1, -1 do
        local spec = pending_queue[i]
        if not predicate or predicate(spec) then
            table.remove(pending_queue, i)
            deliver_terminal(spec.job_id, spec.gen, false, lifecycle_error(reason_code))
        end
    end
    local ids = {}
    for id, task in pairs(active_tasks) do
        if not predicate or predicate(task) then ids[#ids + 1] = id end
    end
    for _, id in ipairs(ids) do
        local task = active_tasks[id]
        if task then
            task.cancelled = true
            task.cancel_reason = task.cancel_reason or reason_code
            step_task(task, nil, lifecycle_error(reason_code))
        end
    end
end

local function drop_credentialed_limits()
    for scope in pairs(rate_limits) do
        if scope:sub(1, 5) == "auth:" then rate_limits[scope] = nil end
    end
end

local function merge_limits(limits)
    for scope, t in pairs(type(limits) == "table" and limits or {}) do
        t = tonumber(t)
        if type(scope) == "string" and t and t > (rate_limits[scope] or 0) then rate_limits[scope] = t end
    end
end

local req_seq = 0
local function handle_message(msg)
    last_activity = clock_now()
    if msg.kind == "ctl" then
        local op, p = msg.op, msg.payload or {}
        if op == "configure" then
            if msg.epoch ~= nil then worker_epoch = msg.epoch end
            if p.test_mode ~= nil then config.test_mode = p.test_mode == true end
            if p.cafile ~= nil then config.cafile = p.cafile end
            if p.token ~= nil then session.token = p.token ~= false and p.token or nil end
            if p.cookies ~= nil then session.cookies = p.cookies end
            merge_limits(p.rate_limits)
            if msg.gen ~= nil then current_gen = msg.gen end
        elseif op == "reset_session" then
            local new_gen = msg.gen or (current_gen + 1)
            current_gen = new_gen
            pool:closeLane("auth")
            session = {token = p.token, cookies = p.cookies or {}}
            drop_credentialed_limits()
            cancel_all(function(item) return item.gen ~= new_gen end, "ACCOUNT_CHANGED")
        elseif op == "suspend" or op == "network_down" then
            cancel_all(nil, op == "suspend" and "SUSPENDED" or "NETWORK_OFFLINE")
            pool:closeAll()
        elseif op == "cancel_lane" then
            if p.lane then cancel_all(function(item) return item.lane == p.lane end, "CANCELLED") end
        elseif op == "shutdown" then
            cancel_all(nil, "CANCELLED")
            pool:closeAll()
            shutdown_requested = true
            shutdown_reason = "requested"
        end
    elseif msg.kind == "cancel" then
        if msg.job_id then cancel_all(function(item) return item.job_id == msg.job_id end, "CANCELLED") end
    elseif msg.kind == "req" then
        requests_received = requests_received + 1
        -- Exact generation match: no request runs under mismatched credentials.
        if msg.gen == nil or msg.gen ~= current_gen then
            deliver_terminal(msg.job_id, msg.gen, false, lifecycle_error("ACCOUNT_CHANGED"))
            return
        end
        if type(msg.job_id) ~= "string" or not msg.job_id:match("^[%w_%-]+$") then
            deliver_terminal(msg.job_id, msg.gen, false, {code = "INVALID_REQUEST", message = "无效的任务编号", retryable = false})
            return
        end
        local spec = msg.op ~= "ping" and registry:get(msg.op) or nil
        if msg.op ~= "ping" and not spec then
            deliver_terminal(msg.job_id, msg.gen, false, {code = "UNKNOWN_OP", message = "不支持的后台操作：" .. tostring(msg.op), retryable = false})
            return
        end
        if (#pending_queue + active_count) >= MAX_PENDING_JOBS then
            deliver_terminal(msg.job_id, msg.gen, false, {code = "IPC_BACKPRESSURE", message = "后台队列已满，请稍候", retryable = true})
            return
        end
        req_seq = req_seq + 1
        local p = msg.payload or {}
        pending_queue[#pending_queue + 1] = {seq = req_seq, job_id = msg.job_id, op = msg.op, spec = spec,
            lane = spec and spec.lane or "interactive", gen = msg.gen, payload = p,
            uses_credentials = spec ~= nil and registry:usesCredentials(spec, p)}
        dispatch_queued()
    end
end

local function has_any_work()
    return #pending_queue > 0 or next(active_tasks) ~= nil or pr_head <= pr_tail
end

-- Heap after start-up. A heap that stays more than heap_margin_kb above it once the worker is idle
-- (LuaJIT's allocator keeps freed segments) ends the worker; the next request starts a fresh one.
collectgarbage("collect")
local heap_baseline_kb = PosixIpc.readAnonKb()
local heap_margin_kb = tonumber(options.heap_margin_kb) or 2048

-- Test mode only: a pause between the decision to recycle and the bye, so a test can place requests
-- in the pipe that this worker will never read (the parent must hand them to the next worker).
local function recycle_pause()
    local ms = config.test_mode == true and tonumber(options.test_recycle_pause_ms) or nil
    if ms and ms > 0 then PosixIpc.poll({{fd = FD_OUT, events = 0}}, ms) end
end
-- Test mode only: padding that keeps an exit bye from fitting into a pipe still holding unread
-- results, so a test can watch the wait for the parent to read.
local function queue_bye(payload)
    local pad = config.test_mode == true and tonumber(options.test_bye_pad_bytes) or nil
    if pad and pad > 0 then payload.test_pad = string.rep("x", math.min(pad, 60000)) end
    return queue_frame({kind = "bye", payload = payload})
end
queue_frame({kind = "hello", payload = {pid = PosixIpc.getpid(), rss_kb = PosixIpc.readRssKb(), anon_kb = heap_baseline_kb}})
flush_writer()

while not shutdown_requested do
    dispatch_queued()
    flush_writer()
    if shutdown_requested then break end

    local now = clock_now()
    pool:evictExpired(now)

    -- A partly received request means the parent is sending: no exit decision now.
    if not has_any_work() and not writer:hasPending() and reader:bufferedBytes() == 0 then
        local rss = PosixIpc.readRssKb()
        if rss and rss > rss_recycle_kb then
            recycle_pause()
            queue_bye({reason = "rss_recycle", rss_kb = rss, poll_wakeups = poll_wakeups,
                requests_received = requests_received, hwm_kb = PosixIpc.readHwmKb()})
            flush_bye()
            break
        end
        local anon = heap_baseline_kb and PosixIpc.readAnonKb()
        if anon and anon > heap_baseline_kb + heap_margin_kb then
            recycle_pause()
            queue_bye({reason = "heap_recycle", anon_kb = anon, baseline_kb = heap_baseline_kb,
                poll_wakeups = poll_wakeups, requests_received = requests_received, hwm_kb = PosixIpc.readHwmKb()})
            flush_bye()
            break
        end
        if now - last_activity >= idle_timeout_s then
            queue_bye({reason = "idle", poll_wakeups = poll_wakeups,
                requests_received = requests_received, hwm_kb = PosixIpc.readHwmKb()})
            flush_bye()
            break
        end
    end

    local poll_list = {{fd = FD_IN, events = PosixIpc.POLLIN}}
    local out_idx
    if writer:hasPending() or pr_head <= pr_tail then
        out_idx = #poll_list + 1
        poll_list[out_idx] = {fd = FD_OUT, events = PosixIpc.POLLOUT}
    end

    local task_poll_map = {}
    -- Idle: sleep until the idle deadline; busy: at most one second between deadline checks.
    local min_wake_ms = has_any_work() and 1000 or math.max(50, math.floor((idle_timeout_s - (now - last_activity)) * 1000))
    for _, task in pairs(active_tasks) do
        if task.wake_at then
            -- Round up: a sub-millisecond remainder rounded down to 0 made poll() spin until wake_at.
            local rem_ms = math.ceil((task.wake_at - now) * 1000)
            if rem_ms <= 0 then min_wake_ms = 0
            elseif rem_ms < min_wake_ms then min_wake_ms = rem_ms end
        end
        if task.wait_fd and task.wait_fd >= 0 then
            local ev = 0
            if task.wait_r then ev = bit.bor(ev, PosixIpc.POLLIN) end
            if task.wait_w then ev = bit.bor(ev, PosixIpc.POLLOUT) end
            if ev ~= 0 then
                local idx = #poll_list + 1
                poll_list[idx] = {fd = task.wait_fd, events = ev}
                task_poll_map[idx] = task
            end
        end
    end

    local timeout_ms = math.min(min_wake_ms, 60000)
    local rc = PosixIpc.poll(poll_list, timeout_ms)
    if not rc then break end
    poll_wakeups = poll_wakeups + 1
    if timeout_ms == 0 then wake_reasons.zero = wake_reasons.zero + 1
    elseif rc == 0 then wake_reasons.timeout = wake_reasons.timeout + 1
    elseif poll_list[1].revents ~= 0 then wake_reasons.ipc = wake_reasons.ipc + 1
    else
        local task_ready = false
        for idx in pairs(task_poll_map) do
            if poll_list[idx].revents ~= 0 then task_ready = true; break end
        end
        if task_ready then wake_reasons.task_fd = wake_reasons.task_fd + 1 else wake_reasons.other = wake_reasons.other + 1 end
    end

    local in_rev = poll_list[1].revents
    if bit.band(in_rev, PosixIpc.POLLIN) ~= 0 then
        while true do
            local chunk, rerr = PosixIpc.readNonBlocking(FD_IN, 16384)
            if chunk == "" then
                shutdown_requested, shutdown_reason = true, "parent_eof"
                break
            elseif chunk == nil then
                if rerr == "EAGAIN" or rerr == "EINTR" then break end
                shutdown_requested, shutdown_reason = true, tostring(rerr)
                break
            else
                local frames, perr = reader:push(chunk)
                if not frames then
                    shutdown_requested, shutdown_reason = true, perr and perr.code or "ipc_protocol"
                    break
                end
                for i = 1, #frames do
                    handle_message(frames[i])
                    if shutdown_requested then break end
                end
            end
        end
    elseif bit.band(in_rev, bit.bor(PosixIpc.POLLHUP, PosixIpc.POLLERR)) ~= 0 then
        shutdown_requested, shutdown_reason = true, "parent_hup"
    end
    if shutdown_requested then break end

    if out_idx and bit.band(poll_list[out_idx].revents, bit.bor(PosixIpc.POLLOUT, PosixIpc.POLLERR, PosixIpc.POLLHUP)) ~= 0 then
        flush_writer()
        if shutdown_requested then break end
    end

    local after_now = clock_now()
    local ready, seen = {}, {}
    for idx, task in pairs(task_poll_map) do
        if poll_list[idx].revents ~= 0 and active_tasks[task.job_id] then
            seen[task.job_id] = true
            ready[#ready + 1] = task
        end
    end
    for id, task in pairs(active_tasks) do
        if not seen[id] and task.wake_at and after_now >= task.wake_at then ready[#ready + 1] = task end
    end
    for i = 1, #ready do
        if active_tasks[ready[i].job_id] then step_task(ready[i], true) end
    end
end

pool:closeAll()
if shutdown_reason == "requested" then
    queue_frame({kind = "bye", payload = {reason = "requested"}})
    flush_writer()
end
PosixIpc.close(FD_IN)
PosixIpc.close(FD_OUT)
