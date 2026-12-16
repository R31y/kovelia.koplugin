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
local function polls() return Telemetry.snapshot().counters.ipc_polls or 0 end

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
    local id = bus:submit(op, payload, opts, function(v, e, info)
        if inspect then inspect(v, e, info) end
        done, value, err = true, v, e
    end)
    wait_until(function() return done end, 15, op)
    return value, err, id
end

scenario = function()
    -- 0. A dead process's staging tree is swept when the bus creates its own directory.
    local stale = staging .. "/kovelia-bus-999999-1-1"
    lfs.mkdir(stale); lfs.mkdir(stale .. "/e1"); lfs.mkdir(stale .. "/e1/j-1-1")
    local orphan = assert(io.open(stale .. "/e1/j-1-1/x.bin", "wb")); orphan:write("x"); orphan:close()

    bus = Bus.new{plugin_root = root, staging_dir = staging, idle_timeout_s = 3, rss_recycle_kb = 64 * 1024,
        bootstrap_module = "spec.helpers.stage2_bootstrap",
        worker_options = {test_origin = "http://127.0.0.1:" .. port, cover_slots = 2},
        config = {test_mode = true, token = "token-A"}}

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
    assert((await("no_token_probe", {})).session_visible == false, "tasks without credentials never see the session")
    print("PASS worker: registry, staged result " .. #big.items .. " items, job dirs removed after callbacks")

    -- 3. P5 controlled: keep-alive reuse, gzip, Bearer only under /api/.
    local before = server_stats()
    local reused = 0
    for i = 1, 5 do
        local r = assert(await("api", {origin = "api", path = "/api/item/" .. i}))
        assert(r.status == 200 and r.body == "ok:/api/item/" .. i)
        if r.reused then reused = reused + 1 end
    end
    local after = server_stats()
    assert(after.connections - before.connections == 1, "5 requests on one connection")
    assert(reused == 4, "reused " .. reused)
    assert(after.auth["/api/item/5"] == "Bearer token-A")
    results.p5_controlled = {requests = 5, connections = after.connections - before.connections, reuse_rate = reused / 4}
    local gz = assert(await("api", {origin = "api", path = "/api/gzip"}))
    assert(gz.decoded_bytes > gz.wire_bytes * 5 and #gz.body == gz.decoded_bytes)
    results.p5_gzip = {wire = gz.wire_bytes, decoded = gz.decoded_bytes}
    local bigjson = assert(await("api", {origin = "api", path = "/api/big-json"}))
    assert(#bigjson.body > 100000 and rapidjson.decode(bigjson.body).toc[3000].chapterId == "2999")
    local closing = assert(await("api", {origin = "api", path = "/api/close"}))
    local reopened = assert(await("api", {origin = "api", path = "/api/item/6"}))
    assert(closing.body == "closing" and reopened.reused == false, "Connection: close is honoured")
    local anon = assert(await("api", {origin = "api", path = "/api/item/7", anonymous = true}))
    assert(anon.status == 200 and server_stats().auth["/api/item/7"] == "", "anonymous request carries no token")
    print(string.format("PASS transport: 5 requests / 1 connection, gzip %d -> %d bytes, Bearer only when credentialed",
        gz.wire_bytes, gz.decoded_bytes))

    -- 4. Errors: 404 plain text, cross-origin redirect, write redirect, 429 scope.
    local _, e404 = await("api", {origin = "api", path = "/api/missing"})
    assert(e404.code == "NOT_FOUND" and e404.status == 404 and e404.body == "未找到小说")
    local _, ex = await("api", {origin = "api", path = "/api/xredirect"})
    assert(ex.code == "REDIRECT_REJECTED")
    local _, ew = await("api", {origin = "api", path = "/api/write-redirect", method = "PUT", body = "12"})
    assert(ew.code == "WRITE_UNCERTAIN")
    local _, er = await("api", {origin = "api", path = "/api/rate"})
    assert(er.code == "RATE_LIMITED" and er.rate_scope == "auth:api")
    assert(bus:rateLimitUntil("auth:api"), "bus keeps the credentialed limit")
    local requests = server_stats().requests
    local _, er2 = await("api", {origin = "api", path = "/api/item/8"})
    assert(er2.code == "RATE_LIMITED" and server_stats().requests == requests, "limited scope is not contacted")
    assert((await("api", {origin = "api", path = "/api/item/8", anonymous = true})).status == 200, "anonymous scope is separate")
    print("PASS transport: 404 text, cross-origin and write redirects rejected, 429 scoped to auth:api")

    -- 5. Account change drops credentialed limits and the token; the auth host keeps its own cookies.
    bus:onSessionChanged(nil, {token = "token-B"})
    assert(bus:rateLimitUntil("auth:api") == nil)
    assert((await("api", {origin = "api", path = "/api/item/9"})).status == 200)
    assert(server_stats().auth["/api/item/9"] == "Bearer token-B")
    local refreshed = assert(await("auth", {path = "/api/v1/auth/refresh"}))
    assert(refreshed.cookies[1].name == "refresh" and server_stats().auth["/api/v1/auth/refresh"] == "", "no Bearer to the auth host")
    assert((await("auth", {path = "/api/v1/auth/cookie"})).body == "refresh=r2", "renewed cookie replayed to the auth host")
    assert((await("api", {origin = "api", path = "/api/item/10"})).status == 200)
    print("PASS session: account change clears token and credentialed limits; cookies stay on the auth host")

    -- 6. Wenku transport: 302 out of /api/ drops Bearer, redirect body never reaches the file.
    local expect = server_stats()
    local vol = assert(await("wenku_volume", {path = "/api/wenku/volume"}, {lane = "background"}, function(v)
        assert(lfs.attributes(v.path, "size") == 4 * 1024 * 1024)
        local f = assert(io.open(v.path, "rb")); local h = Hash.newSha256()
        while true do local c = f:read(262144); if not c then break end; h:update(c) end
        f:close()
        assert(h:finish() == v.sha256, "streamed digest equals the file digest")
    end))
    local st = server_stats()
    assert(vol.sha256 == expect.volume_sha256 and vol.bytes == 4 * 1024 * 1024 and vol.final_path == "/files-temp/volume.bin")
    assert(st.auth["/api/wenku/volume"] == "Bearer token-B" and st.auth["/files-temp/volume.bin"] == "", "Bearer stripped after leaving /api/")
    local _, et = await("wenku_volume", {path = "/api/stall", timeout = 1})
    assert(et.code == "TIMEOUT", "per-request timeout " .. tostring(et.code))
    -- E7: a foreground request during a slow credentialed download costs at most 1.5x the idle latency.
    local idle_samples = {}
    for i = 1, 5 do
        local t = Telemetry.monotonicNow()
        assert((await("api", {origin = "api", path = "/api/item/idle" .. i})).status == 200)
        idle_samples[i] = (Telemetry.monotonicNow() - t) * 1000
    end
    table.sort(idle_samples)
    local idle_ms = idle_samples[3]
    local slow_done, slow_value
    bus:submit("wenku_volume", {path = "/api/wenku/slow"}, {lane = "background"}, function(v) slow_done, slow_value = true, v end)
    sleep(0.3)
    local busy_samples = {}
    for i = 1, 5 do
        local t = Telemetry.monotonicNow()
        assert((await("api", {origin = "api", path = "/api/item/busy" .. i})).status == 200)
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

    -- 7. P7: timer rates (bus polls are the only bus timers) and worker wake-ups.
    local function rate(op, lane, seconds)
        local id = bus:submit(op, {seconds = seconds + 5}, {lane = lane})
        local p0, t0 = polls(), Telemetry.monotonicNow()
        sleep(seconds)
        local hz = (polls() - p0) / (Telemetry.monotonicNow() - t0)
        bus:cancel(id)
        return hz
    end
    results.p7_background_hz = rate("slow", "background", 4)
    wait_until(function() return not bus:hasActiveTimer() end, 5, "timer stops after cancel ack")
    local before_idle = assert(await("ping", {}))
    local p0 = polls()
    sleep(2)
    results.p7_idle_parent_polls_2s = polls() - p0
    results.p7_idle_has_timer = bus:hasActiveTimer()
    local after_idle = assert(await("ping", {}))
    results.p7_idle_worker_wakeups_2s = after_idle.poll_wakeups - before_idle.poll_wakeups - 1
    assert(results.p7_background_hz <= 2, "background polling " .. results.p7_background_hz .. " Hz")
    assert(results.p7_idle_parent_polls_2s == 0 and results.p7_idle_has_timer == false, "no timer while idle")
    -- Foreground: an interactive request that takes a while (server stalls 3 s).
    local fg_done = false
    local q0, s0 = polls(), Telemetry.monotonicNow()
    bus:submit("api", {origin = "api", path = "/api/stall", timeout = 10}, nil, function() fg_done = true end)
    wait_until(function() return fg_done end, 10, "stall")
    results.p7_foreground_hz = (polls() - q0) / (Telemetry.monotonicNow() - s0)
    assert(results.p7_foreground_hz >= 2 and results.p7_foreground_hz <= 10, "foreground polling " .. results.p7_foreground_hz .. " Hz")
    print(string.format("PASS P7: foreground %.1f Hz, background %.1f Hz, idle 0 parent polls / %d worker wake-ups in 2 s",
        results.p7_foreground_hz, results.p7_background_hz, results.p7_idle_worker_wakeups_2s))

    -- 8. Cancellation removes the job directory when the ack arrives.
    local cancelled_called = false
    local cid = bus:submit("slow", {seconds = 30}, {lane = "background"}, function() cancelled_called = true end)
    sleep(0.5)
    local cdir = bus:jobDir(bus:epoch(), cid)
    assert(exists(cdir .. "/partial.bin"))
    bus:cancel(cid)
    wait_until(function() return not exists(cdir) end, 5, "cancelled job dir removed")
    assert(not cancelled_called, "a cancelled job gets no callback")

    -- 9. Account change, network loss and suspend fail in-flight work with lifecycle errors.
    local function lifecycle(trigger, code)
        local got
        bus:submit("slow", {seconds = 30}, {lane = "background"}, function(_, e) got = e end)
        sleep(0.3)
        trigger()
        wait_until(function() return got ~= nil end, 5, code)
        assert(got.code == code, "expected " .. code .. ", got " .. tostring(got.code))
    end
    lifecycle(function() bus:onSessionChanged(nil, {token = "token-C"}) end, "ACCOUNT_CHANGED")
    lifecycle(function() bus:onNetworkDisconnected() end, "NETWORK_OFFLINE")
    local _, offline = await("api", {origin = "api", path = "/api/item/12"})
    assert(offline.code == "NETWORK_OFFLINE")
    bus:onNetworkConnected()
    assert((await("api", {origin = "api", path = "/api/item/12"})).status == 200)
    lifecycle(function() bus:onSuspend() end, "SUSPENDED")
    local p1 = polls()
    sleep(1)
    assert(polls() == p1 and not bus:hasActiveTimer(), "no polling while suspended")
    bus:onResume()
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
    assert(not exists("/proc/" .. pid .. "/cmdline") or io.open("/proc/" .. pid .. "/cmdline"):read("*a") == "", "worker exited when idle")
    local again = assert(await("ping", {}))
    assert(again.pid ~= pid)
    local dir = bus:stagingDir()
    bus:shutdown()
    assert(not exists(dir), "shutdown removes the bus staging directory")
    print("PASS idle exit and shutdown")
end

local co = coroutine.create(scenario)
local finished, failure = false, nil
local function tick()
    local ok, e = coroutine.resume(co)
    if not ok then failure = debug.traceback(co, e) end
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
