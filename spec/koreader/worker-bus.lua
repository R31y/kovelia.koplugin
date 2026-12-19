-- Stage 2 native verification inside a real KOReader UIManager loop: clean fork->exec worker,
-- registry-driven tasks, per-job staging, staged JSON results, HTTP/1.1 keep-alive and gzip,
-- Bearer stripping on a redirect out of /api/, streaming SHA-256 download, 429 scopes, timeouts,
-- cancellation, account change, network loss, suspend, crash recovery, idle exit, and the
-- timer/wake-up rates (P7) and worker memory (P6). Writes measurements to KOVELIA_RESULT_FILE.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root = assert(os.getenv("KOVELIA_SOURCE_DIR"))
local evidence = assert(os.getenv("KOVELIA_EVIDENCE_DIR"))
local result_file = os.getenv("KOVELIA_RESULT_FILE")
package.path = root .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
local Device = require("device")
require("document/canvascontext"):init(Device)
local UIManager = require("ui/uimanager")
local socket = require("socket")
local lfs = require("libs/libkoreader-lfs")
local rapidjson = require("rapidjson")
local Bus = require("kovelia.core.worker.bus")
local Telemetry = require("kovelia.core.infra.telemetry")
local Hash = require("kovelia.core.infra.hash")
local Specs = require("kovelia.adapters.novelia.tasks.specs")
local Fixtures = require("spec.helpers.stage2_fixtures")
local LANES = Specs.lanes(Fixtures.specs)
local TOKEN_A = "token-A"

Telemetry.setEnabled(true)
local results = {}

-- Loopback server ------------------------------------------------------------------
local port_file, stats_file, pid_file = evidence .. "/srv.port", evidence .. "/srv.stats", evidence .. "/srv.pid"
os.execute(string.format("python3 %q %q %q >%q 2>&1 & echo $! > %q", root .. "/spec/helpers/stage2_server.py",
    port_file, stats_file, evidence .. "/srv.log", pid_file))
local port
for _ = 1, 100 do
    local f = io.open(port_file, "rb")
    if f then port = tonumber(f:read("*a")); f:close() end
    if port then break end
    socket.sleep(0.05)
end
assert(port, "loopback server did not start")
local function server_stats()
    local f = assert(io.open(stats_file, "rb")); local s = f:read("*a"); f:close()
    return rapidjson.decode(s)
end
local function kill_server()
    local f = io.open(pid_file, "rb")
    local pid = f and tonumber(f:read("*a"))
    if f then f:close() end
    if pid then os.execute("kill " .. pid .. " >/dev/null 2>&1") end
end

local staging = evidence .. "/staging"
lfs.mkdir(staging)
local function exists(path) return path and lfs.attributes(path) ~= nil end
-- P7: timer callbacks the bus actually executed (synchronous probes are not timers).
local function timer_callbacks() return Telemetry.snapshot().counters.bus_timer_callbacks or 0 end
-- Exited, or a zombie awaiting the reap that the bus does on its next use (no timer runs while idle).
local function worker_gone(pid)
    local f = io.open("/proc/" .. pid .. "/status", "rb")
    if not f then return true end
    local text = f:read("*a"); f:close()
    return text:match("State:%s*Z") ~= nil
end

-- Test driver: the scenario runs in a coroutine; waits hand control back to UIManager so only the
-- bus's own timers poll the worker.
local scenario
local function wait_until(pred, timeout, what)
    local deadline = Telemetry.monotonicNow() + (timeout or 10)
    while not pred() do
        assert(Telemetry.monotonicNow() < deadline, "timed out: " .. tostring(what))
        coroutine.yield()
    end
end
local function sleep(seconds)
    local t = Telemetry.monotonicNow() + seconds
    while Telemetry.monotonicNow() < t do coroutine.yield() end
end

local bus
local function await(op, payload, opts, inspect)
    local done, value, err = false, nil, nil
    local inspect_ok, inspect_error = true, nil
    local id = bus:submit(op, payload, opts, function(v, e, info)
        -- The bus runs callbacks under pcall; record a failed check (any error value) and raise it outside.
        if inspect then inspect_ok, inspect_error = pcall(inspect, v, e, info) end
        done, value, err = true, v, e
    end)
    wait_until(function() return done end, 15, op)
    assert(inspect_ok, "check failed in callback: " .. tostring(inspect_error))
    return value, err, id
end

scenario = function()
    -- 0. A dead process's staging tree is swept when the bus creates its own directory.
    local stale = staging .. "/kovelia-bus-999999-1-1"
    lfs.mkdir(stale); lfs.mkdir(stale .. "/e1"); lfs.mkdir(stale .. "/e1/j-1-1")
    local orphan = assert(io.open(stale .. "/e1/j-1-1/x.bin", "wb")); orphan:write("x"); orphan:close()

    bus = Bus.new{plugin_root = root, staging_dir = staging, idle_timeout_s = 3, rss_recycle_kb = 64 * 1024,
        bootstrap_module = "spec.helpers.stage2_bootstrap", task_lanes = LANES,
        worker_options = {test_origin = "http://127.0.0.1:" .. port, cover_slots = 2},
        config = {test_mode = true, token = TOKEN_A}}

    -- 1. Clean exec, P6 idle memory.
    local pong = assert(await("ping", {}))
    assert(pong.pong and pong.pid > 0 and pong.epoch == 1)
    assert(not exists(stale), "stale staging tree removed")
    sleep(0.5)
    pong = assert(await("ping", {}))
    results.p6_worker_idle_rss_kib = pong.rss_kb
    assert(pong.rss_kb <= 8192, "worker idle RSS " .. tostring(pong.rss_kb) .. " KiB exceeds 8 MiB")
    assert(Telemetry.snapshot().counters.worker_spawns == 1)
    print("PASS worker: clean exec, idle RSS " .. pong.rss_kb .. " KiB")

    -- 2. Registry fixtures, staged JSON result and per-job directory lifetime.
    assert((await("echo", {value = "你好"})).echo == "你好")
    local seen_dir
    local big = assert(await("big", {count = 4000}, nil, function(_, _, info)
        seen_dir = info.job_dir
        assert(exists(info.job_dir .. "/result.json"), "staged result exists during the callback")
    end))
    assert(#big.items == 4000 and big.items[4000].title == "第 4000 话 合成标题")
    assert(not exists(seen_dir), "job directory removed after the callback")
    local staged_path
    assert(await("stage_file", {bytes = 70000}, nil, function(v)
        staged_path = v.path
        assert(lfs.attributes(v.path, "size") == 70000)
    end))
    assert(not exists(staged_path))
    local _, unknown = await("nope", {})
    assert(unknown.code == "UNKNOWN_OP")
    local tp = assert(await("token_probe", {}))
    assert(tp.has_token and tp.token_len == 7)
    local nt = assert(await("no_token_probe", {}))
    assert(nt.session_visible == false and nt.http_token == false, "tasks without credentials never see the session")
    print("PASS worker: registry, staged result " .. #big.items .. " items, job dirs removed after callbacks")

    -- 3. P5 controlled: keep-alive reuse, gzip, Bearer only under /api/.
    local before = server_stats()
    local reused = 0
    for i = 1, 5 do
        local r = assert(await("raw_api", {origin = "api", path = "/api/item/" .. i}))
        assert(r.status == 200 and r.body == "ok:/api/item/" .. i)
        if r.reused then reused = reused + 1 end
    end
    local after = server_stats()
    assert(after.connections - before.connections == 1, "5 requests on one connection")
    assert(reused == 4, "reused " .. reused)
    assert(after.auth["/api/item/5"] == "Bearer token-A")
    results.p5_controlled = {requests = 5, connections = after.connections - before.connections, reuse_rate = reused / 4}
    local gz = assert(await("raw_api", {origin = "api", path = "/api/gzip"}))
    assert(gz.decoded_bytes > gz.wire_bytes * 5 and #gz.body == gz.decoded_bytes)
    results.p5_gzip = {wire = gz.wire_bytes, decoded = gz.decoded_bytes}
    local bigjson = assert(await("raw_api", {origin = "api", path = "/api/big-json"}, nil, function(_, _, info)
        local f = assert(io.open(info.job_dir .. "/result.json", "rb")); local staged = f:read("*a"); f:close()
        assert(not staged:find(TOKEN_A, 1, true), "the token never reaches a staged result")
    end))
    assert(#bigjson.body > 100000 and rapidjson.decode(bigjson.body).toc[3000].chapterId == "2999")
    local closing = assert(await("raw_api", {origin = "api", path = "/api/close"}))
    local reopened = assert(await("raw_api", {origin = "api", path = "/api/item/6"}))
    assert(closing.body == "closing" and reopened.reused == false, "Connection: close is honoured")
    local anon = assert(await("raw_api", {origin = "api", path = "/api/item/7", anonymous = true}))
    assert(anon.status == 200 and server_stats().auth["/api/item/7"] == "", "anonymous request carries no token")
    print(string.format("PASS transport: 5 requests / 1 connection, gzip %d -> %d bytes, Bearer only when credentialed",
        gz.wire_bytes, gz.decoded_bytes))

    -- 4. Errors: 404 plain text, cross-origin redirect, write redirect, 429 scope.
    local _, e404 = await("raw_api", {origin = "api", path = "/api/missing"})
    assert(e404.code == "NOT_FOUND" and e404.status == 404 and e404.body == "未找到小说")
    local _, ex = await("raw_api", {origin = "api", path = "/api/xredirect"})
    assert(ex.code == "REDIRECT_REJECTED")
    local _, ew = await("raw_api", {origin = "api", path = "/api/write-redirect", method = "PUT", body = "12"})
    assert(ew.code == "WRITE_UNCERTAIN")
    for _, e in ipairs({e404, ex, ew}) do
        assert(not rapidjson.encode(e):find(TOKEN_A, 1, true), "the token never reaches an error")
    end
    local _, er = await("raw_api", {origin = "api", path = "/api/rate"})
    assert(er.code == "RATE_LIMITED" and er.rate_scope == "auth:api")
    assert(bus:rateLimitUntil("auth:api"), "bus keeps the credentialed limit")
    local requests = server_stats().requests
    local _, er2 = await("raw_api", {origin = "api", path = "/api/item/8"})
    assert(er2.code == "RATE_LIMITED" and server_stats().requests == requests, "limited scope is not contacted")
    assert((await("raw_api", {origin = "api", path = "/api/item/8", anonymous = true})).status == 200, "anonymous scope is separate")
    print("PASS transport: 404 text, cross-origin and write redirects rejected, 429 scoped to auth:api")

    -- 5. Account change drops credentialed limits and the token; the auth host keeps its own cookies.
    bus:onSessionChanged(nil, {token = "token-B"})
    assert(bus:rateLimitUntil("auth:api") == nil)
    assert((await("raw_api", {origin = "api", path = "/api/item/9"})).status == 200)
    assert(server_stats().auth["/api/item/9"] == "Bearer token-B")
    local refreshed = assert(await("raw_auth", {path = "/api/v1/auth/refresh"}))
    assert(refreshed.cookies[1].name == "refresh" and server_stats().auth["/api/v1/auth/refresh"] == "", "no Bearer to the auth host")
    assert((await("raw_auth", {path = "/api/v1/auth/cookie"})).body == "refresh=r2", "renewed cookie replayed to the auth host")
    assert((await("raw_api", {origin = "api", path = "/api/item/10"})).status == 200)
    print("PASS session: account change clears token and credentialed limits; cookies stay on the auth host")

    -- 6. Wenku transport: 302 out of /api/ drops Bearer, redirect body never reaches the file.
    local expect = server_stats()
    local vol = assert(await("raw_download", {path = "/api/wenku/volume"}, nil, function(v)
        assert(lfs.attributes(v.path, "size") == 4 * 1024 * 1024)
        local f = assert(io.open(v.path, "rb")); local h = Hash.newSha256()
        while true do local c = f:read(262144); if not c then break end; h:update(c) end
        f:close()
        assert(h:finish() == v.sha256, "streamed digest equals the file digest")
    end))
    local st = server_stats()
    assert(vol.sha256 == expect.volume_sha256 and vol.bytes == 4 * 1024 * 1024 and vol.final_path == "/files-temp/volume.bin")
    assert(st.auth["/api/wenku/volume"] == "Bearer token-B" and st.auth["/files-temp/volume.bin"] == "", "Bearer stripped after leaving /api/")
    local _, et = await("raw_download", {path = "/api/stall", timeout = 1})
    assert(et.code == "TIMEOUT", "per-request timeout " .. tostring(et.code))
    -- E7: a foreground request during a slow credentialed download costs at most 1.5x the idle latency.
    local idle_samples = {}
    for i = 1, 5 do
        local t = Telemetry.monotonicNow()
        assert((await("raw_api", {origin = "api", path = "/api/item/idle" .. i})).status == 200)
        idle_samples[i] = (Telemetry.monotonicNow() - t) * 1000
    end
    table.sort(idle_samples)
    local idle_ms = idle_samples[3]
    local slow_done, slow_value
    bus:submit("raw_download", {path = "/api/wenku/slow"}, nil, function(v) slow_done, slow_value = true, v end)
    sleep(0.3)
    local busy_samples = {}
    for i = 1, 5 do
        local t = Telemetry.monotonicNow()
        assert((await("raw_api", {origin = "api", path = "/api/item/busy" .. i})).status == 200)
        busy_samples[i] = (Telemetry.monotonicNow() - t) * 1000
    end
    table.sort(busy_samples)
    local fg_ms = busy_samples[3]
    assert(not slow_done, "foreground requests finished before the download")
    assert(fg_ms <= idle_ms * 1.5, string.format("foreground %.0f ms during download vs %.0f ms idle", fg_ms, idle_ms))
    results.e7_foreground_idle_ms = idle_ms
    wait_until(function() return slow_done end, 20, "slow download")
    assert(slow_value and slow_value.sha256 == expect.slow_sha256)
    results.e7_foreground_during_download_ms = fg_ms
    print(string.format("PASS wenku transport: 4 MiB streamed + SHA-256, Bearer stripped, timeout; foreground median %.0f ms during download vs %.0f ms idle", fg_ms, idle_ms))

    -- 7. P7 per BENCHMARK 1.1: parent timer callbacks actually executed, and the worker's own poll()
    -- wake-up counter (entry.lua). Reading the counter takes a ping; its cost is measured and removed.
    local function worker_polls() return assert(await("ping", {})).poll_wakeups end
    local ping_cost
    do
        local a0 = worker_polls(); local a1 = worker_polls(); local a2 = worker_polls(); local a3 = worker_polls()
        ping_cost = math.max(a1 - a0, a2 - a1, a3 - a2)
    end
    results.p7_ping_cost_wakeups = ping_cost
    -- `before_read` runs after the measured interval and before the worker counter is read (resume).
    -- The counters are per worker process: the window is valid only if the same worker (pid and epoch)
    -- answers before and after it.
    local function window(start, seconds, finished, before_read)
        local p0 = assert(await("ping", {}))
        local e0, w0 = bus:epoch(), p0.poll_wakeups
        local cb0, t0 = timer_callbacks(), Telemetry.monotonicNow()
        if start then start() end
        if finished then wait_until(finished, seconds + 15, "P7 scenario") else sleep(seconds) end
        local dt = Telemetry.monotonicNow() - t0
        local cbs = timer_callbacks() - cb0
        if before_read then before_read() end
        local p1 = assert(await("ping", {}))
        assert(p1.pid == p0.pid and bus:epoch() == e0, "worker replaced inside a P7 window")
        local w1 = p1.poll_wakeups
        local reasons = {}
        for k, v in pairs(p1.wake_reasons or {}) do reasons[k] = v - ((p0.wake_reasons or {})[k] or 0) end
        return {seconds = dt, parent_hz = cbs / dt, parent_callbacks = cbs, wake_reasons = reasons,
            worker_wakeups = math.max(0, w1 - w0 - ping_cost), worker_hz = math.max(0, w1 - w0 - ping_cost) / dt}
    end
    local fg_done = false
    results.p7_foreground = window(function()
        bus:submit("slow_fg", {seconds = 4}, nil, function() fg_done = true end)
    end, 4, function() return fg_done end)
    local bg_done, bg_value, bg_err = false, nil, nil
    results.p7_background_download = window(function()
        bus:submit("raw_download", {path = "/api/wenku/trickle"}, nil, function(v, e) bg_done, bg_value, bg_err = true, v, e end)
    end, 6, function() return bg_done end)
    assert(bg_value and bg_value.bytes == 24 * 131072, "background download failed: " .. tostring(bg_err and bg_err.code))
    assert(results.p7_foreground.parent_hz >= 2 and results.p7_foreground.parent_hz <= 10, "foreground " .. results.p7_foreground.parent_hz)
    assert(results.p7_background_download.parent_hz <= 2, "background " .. results.p7_background_download.parent_hz)
    -- Zero-timeout polls: the download yields once per 256 KiB on purpose (3 MiB -> 12); anything beyond
    -- that plus a couple of exactly-due deadlines is a busy spin.
    local allowed = {p7_foreground = 2, p7_background_download = 24 * 131072 / 262144 + 2}
    for name, limit in pairs(allowed) do
        local zero = results[name].wake_reasons.zero or 0
        assert(zero <= limit, name .. ": " .. zero .. " zero-timeout worker polls (busy spin)")
    end
    -- Suspend during a download: no parent timer until resume; the worker cancels and goes quiet.
    local susp_err
    bus:submit("raw_download", {path = "/api/wenku/trickle"}, nil, function(_, e) susp_err = e end)
    sleep(0.5)
    -- 2 s: shorter than the main worker's 3 s idle exit, which counts from the suspend control frame.
    results.p7_suspended = window(function() bus:onSuspend() end, 2, nil, function() bus:onResume() end)
    assert(susp_err and susp_err.code == "SUSPENDED")
    assert(results.p7_suspended.parent_callbacks == 0, "no polling while suspended")
    -- Idle for KOVELIA_P7_IDLE_SECONDS on a production-like worker (60 s idle exit). The worker's count
    -- until it exits comes from its bye frame, read when the next request reaps it.
    local idle_seconds = tonumber(os.getenv("KOVELIA_P7_IDLE_SECONDS")) or 10
    local idle_bus = Bus.new{plugin_root = root, staging_dir = staging, idle_timeout_s = 60,
        bootstrap_module = "spec.helpers.stage2_bootstrap", task_lanes = LANES,
        worker_options = {test_origin = "http://127.0.0.1:" .. port}, config = {test_mode = true}}
    local main_bus = bus
    -- The main bus may still be collecting the suspend-cancelled acknowledgement; counters are global.
    wait_until(function() return not main_bus:hasActiveTimer() end, 10, "main bus settles")
    bus = idle_bus
    local idle_start = assert(await("ping", {}))
    wait_until(function() return not bus:hasActiveTimer() end, 5, "idle bus settles")
    local cb0, t0 = timer_callbacks(), Telemetry.monotonicNow()
    sleep(idle_seconds)
    local idle = {seconds = Telemetry.monotonicNow() - t0, parent_callbacks = timer_callbacks() - cb0}
    assert(idle.parent_callbacks == 0 and not bus:hasActiveTimer() and not main_bus:hasActiveTimer(),
        string.format("no timer while idle: %d callbacks, idle bus timer %s, main bus timer %s",
            idle.parent_callbacks, tostring(bus:hasActiveTimer()), tostring(main_bus:hasActiveTimer())))
    local idle_end = assert(await("ping", {}))
    if idle_seconds > 65 then
        local bye = assert(bus:lastBye(), "idle worker sent bye")
        assert(bye.reason == "idle" and idle_end.pid ~= idle_start.pid, "idle worker exited after 60 s and was replaced")
        -- Wake-ups from the ping reply until exit, including the wake-up that ended it.
        idle.worker_wakeups_until_exit = bye.poll_wakeups - idle_start.poll_wakeups
        idle.worker_exited = true
        assert(idle.worker_wakeups_until_exit <= ping_cost + 2, "idle worker wake-ups " .. idle.worker_wakeups_until_exit)
    else
        assert(idle_end.pid == idle_start.pid, "worker still alive inside its idle timeout")
        idle.worker_wakeups = math.max(0, idle_end.poll_wakeups - idle_start.poll_wakeups - ping_cost)
        assert(idle.worker_wakeups <= 1, "idle worker wake-ups " .. idle.worker_wakeups)
    end
    results.p7_idle = idle
    idle_bus:shutdown()

    -- A worker that recycles itself while requests are still in the pipe: a task leaves its heap high;
    -- the worker sends the result, decides to recycle and (test_recycle_pause_ms) waits 2 s before its
    -- bye, longer than the parent's slowest interactive poll step.
    -- Three requests (40 KB each, more than the pipe holds) submitted from the result callback are
    -- never read by it; they move to the next worker under their own job ids and complete once.
    local recycle_bus = Bus.new{plugin_root = root, staging_dir = staging, idle_timeout_s = 30,
        bootstrap_module = "spec.helpers.stage2_bootstrap", task_lanes = LANES,
        worker_options = {test_origin = "http://127.0.0.1:" .. port, heap_margin_kb = 256, test_recycle_pause_ms = 2000},
        config = {test_mode = true}}
    bus = recycle_bus
    local first = assert(await("ping", {}))
    local resubmits0 = Telemetry.snapshot().counters.worker_resubmits or 0
    local big_done, echoes, calls = false, {}, {}
    local submitted = 0
    bus:submit("hog", {seconds = 0.3}, nil, function(v, e)
        big_done = v ~= nil and not e
        for i = 1, 3 do
            local value = string.rep(tostring(i), 40000)
            local id = bus:submit("echo", {value = value}, nil, function(ev, ee)
                calls[i] = (calls[i] or 0) + 1
                echoes[i] = {ok = ev ~= nil and ev.echo == value, code = ee and ee.code}
            end)
            if id then submitted = submitted + 1 end
        end
    end)
    wait_until(function() return big_done and echoes[1] and echoes[2] and echoes[3] end, 30, "recycled worker requests")
    assert(submitted == 3)
    sleep(0.3)
    for i = 1, 3 do
        assert(calls[i] == 1 and echoes[i].ok, string.format("request %d settled once and right (%s, %s)", i,
            tostring(calls[i]), tostring(echoes[i].code)))
    end
    local bye = assert(bus:lastBye(), "the first worker said bye")
    local moved = (Telemetry.snapshot().counters.worker_resubmits or 0) - resubmits0
    assert(bye.reason == "heap_recycle" or bye.reason == "rss_recycle", "recycled for its memory: " .. tostring(bye.reason))
    assert(moved >= 1, "requests left in the pipe moved to the next worker")
    local next_pong = assert(await("ping", {}))
    assert(next_pong.pid ~= first.pid)
    results.recycle_handoff = {moved = moved, requests_received = bye.requests_received}
    print(string.format("PASS worker: memory recycle (%s) with %d requests in the pipe, all moved and settled once", bye.reason, moved))
    recycle_bus:shutdown()

    -- Break the pipe on the second resend. Only the first request's teardown callback
    -- changes session, shuts down or cancels the lane, inside the failed send.
    for _, action in ipairs({"session", "shutdown", "lane"}) do
        local hb = Bus.new{plugin_root = root, staging_dir = staging, idle_timeout_s = 30,
            bootstrap_module = "spec.helpers.stage2_bootstrap", task_lanes = LANES,
            worker_options = {test_origin = "http://127.0.0.1:" .. port, heap_margin_kb = 256, test_recycle_pause_ms = 2000},
            config = {test_mode = true}}
        bus = hb
        assert(await("ping", {}))
        local ids, resend_calls, sending, reentered, failed = {}, {{}, {}, {}}
        local send = hb._sendReq
        hb._sendReq = function(self_, id, job)
            if id ~= ids[2] or not job.resubmits then return send(self_, id, job) end
            require("kovelia.core.worker.posix_ipc").close(self_._write_fd)
            self_._write_fd = -1
            sending = true
            local ok, err = send(self_, id, job)
            sending, failed = false, not ok and err ~= nil
            return ok, err
        end
        hb:submit("hog", {seconds = 0.3}, nil, function(v)
            assert(v)
            for i = 1, 3 do
                ids[i] = hb:submit("echo", {value = string.rep(tostring(i), 40000)}, nil, function(value, err)
                    table.insert(resend_calls[i], value and "ok" or err.code)
                    if i == 1 then
                        reentered = sending
                        if action == "session" then hb:onSessionChanged()
                        elseif action == "shutdown" then hb:shutdown()
                        else hb:cancelLane("interactive") end
                    end
                end)
            end
        end)
        wait_until(function() return failed end, 30, action .. ": failed resend")
        assert(reentered and table.concat(resend_calls[1]) == "WORKER_RESTARTED", "teardown callback inside real send failure")
        for i = 2, 3 do
            local expected = action == "session" and "ACCOUNT_CHANGED" or action == "shutdown" and "CANCELLED" or ""
            assert(table.concat(resend_calls[i], ",") == expected, action .. ": request " .. i .. " got " .. table.concat(resend_calls[i], ","))
        end
        assert(not next(hb._jobs) and not next(hb._handoff) and hb._in_flight == 0, "nothing left after " .. action)
        hb:shutdown()
    end
    print("PASS worker: failed resend reentered by session change, shutdown and lane cancellation")

    -- Review r5 P1-8: callbacks run while a handed-off request is being sent again (as on a failed send)
    -- cancel it and another one, or shut the bus down. A cancelled request is never called back and is
    -- not left registered; after a shutdown every request is settled exactly once, none as success.
    for _, mode in ipairs({"cancel", "shutdown"}) do
        local hb = Bus.new{plugin_root = root, staging_dir = staging, idle_timeout_s = 30,
            bootstrap_module = "spec.helpers.stage2_bootstrap", task_lanes = LANES,
            worker_options = {test_origin = "http://127.0.0.1:" .. port, heap_margin_kb = 256, test_recycle_pause_ms = 2000},
            config = {test_mode = true}}
        bus = hb
        assert(await("ping", {}))
        local ids, got, hog_done = {}, {}, false
        local real_send = hb._sendReq
        local injected = false
        hb._sendReq = function(self_, job_id, job)
            if not injected and job_id == ids[1] and (job.resubmits or 0) >= 1 then
                injected = true
                if mode == "cancel" then
                    self_:cancel(ids[1])
                    self_:cancel(ids[2])
                else
                    self_:shutdown()
                end
            end
            return real_send(self_, job_id, job)
        end
        hb:submit("hog", {seconds = 0.3}, nil, function(v)
            hog_done = v ~= nil
            for i = 1, 3 do
                ids[i] = hb:submit("echo", {value = string.rep(tostring(i), 40000)}, nil, function(ev, ee)
                    got[i] = got[i] or {}
                    got[i][#got[i] + 1] = ev ~= nil and "ok" or (ee and ee.code or "?")
                end)
            end
        end)
        wait_until(function() return hog_done and injected end, 30, mode .. ": a hand-off resend")
        sleep(2)
        if mode == "cancel" then
            assert(got[1] == nil and got[2] == nil, "cancelled requests are not called back")
            assert(got[3] and #got[3] == 1 and got[3][1] == "ok", "the other request completes once")
            assert(hb._jobs[ids[1]] == nil and hb._handoff[ids[1]] == nil, "nothing left of the cancelled request")
        else
            for i = 1, 3 do
                -- Review r6 P1-9: the shutdown is the cause, also for the request whose resend failed.
                assert(got[i] and #got[i] == 1 and got[i][1] == "CANCELLED", string.format("request %d settled once after the shutdown: %s", i,
                    got[i] and table.concat(got[i], ",") or "never"))
            end
        end
        hb:shutdown()
    end
    print("PASS worker: hand-off resend with a cancel or shutdown run meanwhile")

    -- Review r5 P2-2: a recycling worker whose bye sits behind results the parent is not reading (the
    -- parent asleep) waits on the pipe only: no periodic wake-ups; once the parent reads again every
    -- request is settled once.
    do
        local bb = Bus.new{plugin_root = root, staging_dir = staging, idle_timeout_s = 30,
            bootstrap_module = "spec.helpers.stage2_bootstrap", task_lanes = LANES,
            worker_options = {test_origin = "http://127.0.0.1:" .. port, heap_margin_kb = 256, test_bye_pad_bytes = 60000},
            config = {test_mode = true}}
        bus = bb
        local wpid = assert(await("ping", {})).pid
        local function switches()
            local f = io.open("/proc/" .. wpid .. "/status", "rb")
            if not f then return nil end
            local text = f:read("*a"); f:close()
            return tonumber(text:match("voluntary_ctxt_switches:%s*(%d+)"))
        end
        -- The parent stops reading (no poll timer).
        local real_schedule = bb._schedulePoll
        bb:_stopTimer()
        bb._schedulePoll = function() end
        local settled = {}
        bb:submit("hog", {seconds = 0.2}, nil, function(v, e) settled.hog = (settled.hog or 0) + 1; settled.hog_ok = v ~= nil and not e end)
        -- One unread 40 KB result in the pipe; the padded bye does not fit behind it.
        for i = 1, 1 do
            bb:submit("echo", {value = string.rep(tostring(i), 40000)}, nil, function(v, e)
                settled[i] = (settled[i] or 0) + 1
                settled["ok" .. i] = v ~= nil and not e
            end)
        end
        socket.sleep(1.5)
        local s0 = switches()
        socket.sleep(2)
        local s1 = switches()
        assert(s0 and s1, "the worker is waiting (still alive)")
        assert(s1 - s0 <= 2, "no periodic wake-ups while the parent does not read: " .. (s1 - s0))
        bb._schedulePoll = real_schedule
        bb:_schedulePoll(true)
        wait_until(function() return settled.hog and settled[1] end, 30, "settled after reading again")
        sleep(0.5)
        assert(settled.hog == 1 and settled.hog_ok, "hog once")
        assert(settled[1] == 1, "the request settled once")
        local padded_bye = bb:lastBye()
        assert(padded_bye and (padded_bye.reason == "heap_recycle" or padded_bye.reason == "rss_recycle"),
            "the measured worker was recycling: " .. tostring(padded_bye and padded_bye.reason))
        assert(assert(await("ping", {})).pid ~= wpid, "a new worker after it")
        results.recycle_backpressure_switches = s1 - s0
        bb:shutdown()
        print(string.format("PASS worker: recycle behind unread results waits on the pipe (%d wake-ups in 2 s)", s1 - s0))
    end
    bus = main_bus
    print(string.format("PASS P7: foreground %.1f Hz (worker %.1f/s), background download %.1f Hz (worker %.1f/s), "
        .. "suspended 0 callbacks (worker %d in %.0f s), idle %.0f s: 0 callbacks, worker %s wake-ups",
        results.p7_foreground.parent_hz, results.p7_foreground.worker_hz, results.p7_background_download.parent_hz,
        results.p7_background_download.worker_hz, results.p7_suspended.worker_wakeups, results.p7_suspended.seconds,
        idle.seconds, tostring(idle.worker_wakeups_until_exit or idle.worker_wakeups)))

    -- 7b. Lanes agree on both sides: a wenku download submitted without a lane is cancelled by
    -- cancelLane("background"); the foreground slot runs one interactive request at a time.
    local lane_cb = false
    local vid = bus:submit("raw_download", {path = "/api/wenku/trickle"}, nil, function() lane_cb = true end)
    sleep(0.3)
    local vdir = bus:jobDir(bus:epoch(), vid)
    assert(bus:cancelLane("background") == 1, "the download is on the background lane")
    wait_until(function() return not exists(vdir) end, 5, "cancelled download staging removed")
    assert(not lane_cb)
    local order = {}
    bus:submit("slow_fg", {seconds = 1}, nil, function() order[#order + 1] = "slow" end)
    bus:submit("raw_api", {origin = "api", path = "/api/item/serial"}, nil, function() order[#order + 1] = "api" end)
    wait_until(function() return #order == 2 end, 10, "foreground serialization")
    assert(order[1] == "slow" and order[2] == "api", "foreground slot runs one request at a time")

    -- 8. Cancellation removes the job directory when the ack arrives.
    local cancelled_called = false
    local cid = bus:submit("slow", {seconds = 30}, nil, function() cancelled_called = true end)
    sleep(0.5)
    local cdir = bus:jobDir(bus:epoch(), cid)
    assert(exists(cdir .. "/partial.bin"))
    bus:cancel(cid)
    wait_until(function() return not exists(cdir) end, 5, "cancelled job dir removed")
    assert(not cancelled_called, "a cancelled job gets no callback")

    -- 9. Account change, network loss and suspend fail in-flight work with lifecycle errors.
    -- The reason survives whatever the task makes of the cancellation (op "wrapped" returns a plain
    -- CANCELLED of its own).
    local function lifecycle(trigger, code, op)
        local got
        bus:submit(op or "slow", {seconds = 30}, nil, function(_, e) got = e end)
        sleep(0.3)
        trigger()
        wait_until(function() return got ~= nil end, 5, code)
        -- Suspend and network loss are lifecycle cancellations (the work resumes later); an account
        -- change is its own code.
        local want_lifecycle = code ~= "ACCOUNT_CHANGED"
        assert(got.code == code and (got.lifecycle == true) == want_lifecycle, "expected " .. code .. ", got " .. tostring(got.code)
            .. " " .. tostring(got.lifecycle))
    end
    lifecycle(function() bus:onSessionChanged(nil, {token = "token-C"}) end, "ACCOUNT_CHANGED")
    lifecycle(function() bus:onNetworkDisconnected() end, "NETWORK_OFFLINE")
    local _, offline = await("raw_api", {origin = "api", path = "/api/item/12"})
    assert(offline.code == "NETWORK_OFFLINE")
    bus:onNetworkConnected()
    assert((await("raw_api", {origin = "api", path = "/api/item/12"})).status == 200)
    lifecycle(function() bus:onSuspend() end, "SUSPENDED")
    bus:onResume()
    lifecycle(function() bus:onNetworkDisconnected() end, "NETWORK_OFFLINE", "wrapped")
    bus:onNetworkConnected()
    lifecycle(function() bus:onSuspend() end, "SUSPENDED", "wrapped")
    bus:onResume()
    lifecycle(function() bus:onNetworkDisconnected() end, "NETWORK_OFFLINE", "finishes")
    bus:onNetworkConnected()
    print("PASS lifecycle: cancel, account change, network loss, suspend (0 polls while suspended)")

    -- 10. Crash: in-flight work fails retryably, the crashed epoch's staging goes, a new worker starts.
    local old_epoch = bus:epoch()
    local _, crash = await("crash", {})
    assert(crash.code == "WORKER_RESTARTED" and crash.retryable)
    assert(not exists(bus:epochDir(old_epoch)), "crashed epoch staging removed")
    local fresh = assert(await("ping", {}))
    assert(fresh.epoch == old_epoch + 1 and bus:epoch() == old_epoch + 1)
    print("PASS crash recovery: epoch " .. old_epoch .. " -> " .. fresh.epoch)

    -- 11. Idle exit: the worker leaves after idle_timeout_s; the next request starts a new one.
    local pid = fresh.pid
    sleep(4)
    assert(worker_gone(pid), "worker exited when idle")
    local again = assert(await("ping", {}))
    assert(again.pid ~= pid)
    -- Re-entrant shutdown + submit from a callback: the new worker gets a fresh root that survives the batch.
    local old_root = bus:stagingDir()
    local echoed
    assert(await("echo", {value = 1}, nil, function()
        bus:shutdown()
        bus:submit("echo", {value = 2}, nil, function(v) echoed = v end)
    end))
    local new_root = bus:stagingDir()
    assert(new_root and new_root ~= old_root and not exists(old_root), "old root removed, new root separate")
    assert(exists(bus:epochDir(bus:epoch())), "the new worker's staging survives the callback batch")
    wait_until(function() return echoed ~= nil end, 10, "echo after re-entrant shutdown")
    assert(echoed.echo == 2)
    bus:shutdown()
    assert(not exists(new_root), "shutdown removes the bus staging directory")
    print("PASS idle exit, re-entrant shutdown and shutdown")
end

local co = coroutine.create(scenario)
local finished, failure = false, nil
local function tick()
    local ok, e = coroutine.resume(co)
    -- Any error, whatever its value (even nil), is a failure with a readable message.
    if not ok then
        local message = type(e) == "table" and ("error " .. tostring(e.code) .. ": " .. tostring(e.message)) or tostring(e)
        failure = debug.traceback(co, message) or message
    end
    if not ok or coroutine.status(co) == "dead" then
        finished = true
        UIManager:quit(0)
        return
    end
    UIManager:scheduleIn(0.02, tick)
end
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen = Device.screen:getSize():copy()})
UIManager:scheduleIn(0.05, tick)
UIManager:run()
kill_server()
if bus then pcall(bus.shutdown, bus) end
if result_file then
    local f = assert(io.open(result_file, "w")); f:write(rapidjson.encode(results)); f:close()
end
assert(finished and not failure, failure or "scenario did not finish")
print("PASS worker-bus: all Stage 2 native checks")
os.exit(0)
