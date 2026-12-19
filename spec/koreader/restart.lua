-- Stage 4 exit check (review r4 P2-8): queued downloads survive a real process restart. Separate
-- KOReader processes with the production plugin (PluginLoader) and one loopback Novelia that outlives
-- them; nothing is shared but the files on disk:
--   enqueue  job A (chapters 1, 2) and job B (chapter 3) under two different language settings, so each
--            carries its own fixed profile; the settings are then changed a third time. The process
--            ends while A is running (its first chapter request is held by the server), without
--            shutting anything down.
--   resume   a new process loads the plugin and touches nothing: after the start-up delay the queue
--            runs A (recorded as running) and then B, each once, each with the profile it was queued
--            with, not the current settings.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local source = assert(os.getenv("KOVELIA_SOURCE_DIR"))
local evidence = assert(os.getenv("KOVELIA_EVIDENCE_DIR"))
local result_file = os.getenv("KOVELIA_RESULT_FILE")
local phase = os.getenv("KOVELIA_RESTART_PHASE")
package.path = source .. "/?.lua;" .. package.path
local rapidjson = require("rapidjson")
local ffi = require("ffi")
pcall(ffi.cdef, "int setenv(const char *name, const char *value, int overwrite);")
local socket = require("socket")
local http = require("socket.http")
local ltn12 = require("ltn12")

local function read_json(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local text = f:read("*a"); f:close()
    return rapidjson.decode(text)
end
local function write_json(path, value)
    local f = assert(io.open(path, "w")); f:write(rapidjson.encode(value)); f:close()
end

local SETTINGS_A = {mode = "zh", translators = {"sakura"}}
local SETTINGS_B = {mode = "zh", translators = {"gpt", "sakura"}}
local SETTINGS_LATER = {mode = "ja", translators = {"sakura"}}

-- The driver: the loopback site, then one process per phase.
if not phase then
    local root = (os.getenv("KOVELIA_DATA_TMP") or "/tmp") .. "/kovelia-restart-" .. os.time() .. "-" .. math.random(1e6)
    os.execute("mkdir -p '" .. root .. "/data'")
    local port_file, pid_file = root .. "/novelia.port", root .. "/novelia.pid"
    os.execute(string.format("python3 %q %q >%q 2>&1 & echo $! > %q", source .. "/spec/helpers/novelia_server.py",
        port_file, root .. "/novelia.log", pid_file))
    local port
    for _ = 1, 100 do
        local f = io.open(port_file, "rb")
        if f then port = tonumber(f:read("*a")); f:close() end
        if port then break end
        socket.sleep(0.05)
    end
    assert(port, "loopback Novelia did not start")
    local script = arg[0]
    local function run(name)
        local cmd = string.format("KOVELIA_RESTART_PHASE=%s KOVELIA_RESTART_ROOT='%s' KOVELIA_TEST_MODE=1 "
            .. "KOVELIA_TEST_ORIGIN=http://127.0.0.1:%d ./luajit '%s'", name, root, port, script)
        local rc = os.execute(cmd)
        return rc == 0 or rc == true
    end
    local ok_enqueue = run("enqueue")
    -- The worker of the ended process goes with it; the held request is answered into a closed socket
    -- (and logged) before the next process starts.
    socket.sleep(4)
    local ok_resume = ok_enqueue and run("resume")
    local f = io.open(pid_file, "rb")
    local pid = f and tonumber(f:read("*a"))
    if f then f:close() end
    if pid then os.execute("kill " .. pid .. " >/dev/null 2>&1") end
    local results = read_json(root .. "/resume.json")
    os.execute("rm -rf '" .. root .. "'")
    assert(ok_enqueue, "phase enqueue failed")
    assert(ok_resume and results, "phase resume failed")
    if result_file then write_json(result_file, results) end
    print("PASS restart: two queued downloads resumed in order after a process restart, each with its fixed profile")
    os.exit(0)
end

local root = assert(os.getenv("KOVELIA_RESTART_ROOT"))
local base = assert(os.getenv("KOVELIA_TEST_ORIGIN"))
local data_root = root .. "/data"
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(root .. "/settings.reader.lua")
G_reader_settings:saveSetting("extra_plugin_paths", {evidence .. "/plugins"})
G_reader_settings:flush()
local DataStorage = require("datastorage")
DataStorage.getDataDir = function() return data_root end
os.execute("mkdir -p '" .. data_root .. "/cache' '" .. data_root .. "/settings'")

local function ctl(op)
    local body = rapidjson.encode(op)
    local ok, code = http.request{url = base .. "/__ctl", method = "POST", source = ltn12.source.string(body),
        headers = {["Content-Type"] = "application/json", ["Content-Length"] = tostring(#body)}, sink = ltn12.sink.null()}
    assert(ok and code == 200, "control " .. tostring(op.op))
end
local function server_log()
    local out = {}
    local ok, code = http.request{url = base .. "/__ctl/state", sink = ltn12.sink.table(out)}
    assert(ok and code == 200)
    return rapidjson.decode(table.concat(out)).log
end

local Device = require("device")
require("document/canvascontext"):init(Device)
require("ui/network/manager").isConnected = function() return true end
local UIManager = require("ui/uimanager")
local PluginLoader = require("pluginloader")
local Telemetry = require("kovelia.core.infra.telemetry")
local now = Telemetry.monotonicNow

local K
for _, p in ipairs(PluginLoader:loadPlugins()) do
    if p.name == "kovelia" then K = p end
end
assert(K, "PluginLoader did not load kovelia")

local function wait_until(pred, timeout, what)
    local deadline = now() + (timeout or 20)
    while not pred() do
        assert(now() < deadline, "timed out: " .. tostring(what))
        coroutine.yield()
    end
end
local function sleep(seconds)
    local t = now() + seconds
    while now() < t do coroutine.yield() end
end
local function call(fn, what)
    local done, v, e = false, nil, nil
    fn(function(a, b) done, v, e = true, a, b end)
    wait_until(function() return done end, 60, what)
    return v, e
end
local function chapter_of(path) return path:match("^/api/novel/hameln/100/chapter/([^/?]+)") end

local scenarios = {}

function scenarios.enqueue()
    local app = K.app()
    local book = assert(call(function(cb) app.catalog:webDetail({provider_id = "hameln", novel_id = "100"}, cb) end, "detail"))
    -- A's first chapter is held long enough for the process to end with A running.
    ctl{op = "delay", prefix = "/api/novel/hameln/100/chapter/1", seconds = 2, times = 1}
    assert(app:setLanguageSettings(SETTINGS_A))
    local a = assert(app.download:enqueue(book, {kind = "range", title = "重启 A", chapter_ids = {"1", "2"}, family_key = "restartA"}))
    assert(app:setLanguageSettings(SETTINGS_B))
    local b = assert(app.download:enqueue(book, {kind = "range", title = "重启 B", chapter_ids = {"3"}, family_key = "restartB"}))
    assert(app:setLanguageSettings(SETTINGS_LATER))
    local store = app:account()
    wait_until(function() return store:getJob(a.job_id).state == "running" end, 20, "A running")
    sleep(0.3)
    local ja, jb = store:getJob(a.job_id), store:getJob(b.job_id)
    assert(ja.state == "running" and jb.state == "queued", "A running, B queued at the end: " .. ja.state .. " " .. jb.state)
    assert(ja.spec.profile.key ~= jb.spec.profile.key, "two different fixed profiles")
    local later = assert(app.reading:profile(book))
    assert(later.key ~= ja.spec.profile.key and later.key ~= jb.spec.profile.key, "the current settings name a third profile")
    write_json(root .. "/enqueue.json", {a = a.job_id, b = b.job_id, book_key = book.ref.key,
        profile_a = ja.spec.profile.key, profile_b = jb.spec.profile.key, later = later.key})
    -- The process ends here, as on a crash or power loss: no shutdown, no state written.
    print("PASS restart enqueue: A running, B queued, settings changed afterwards")
    io.stdout:flush()
    os.exit(0)
end

function scenarios.resume()
    local before = assert(read_json(root .. "/enqueue.json"))
    local mark = #server_log()
    local t0 = now()
    -- Trigger composition root as in production (creating the plugin's Application once the user
    -- opens Kovelia or a Kovelia file); verify nothing hits the site before start_delay elapses.
    local app = K.app()
    local store = app:account()
    local first_req_s
    wait_until(function()
        if not first_req_s then
            local log = server_log()
            for i = mark + 1, #log do
                if chapter_of(log[i].path) then first_req_s = (log[i].arrived or log[i].ts) - t0; break end
            end
        end
        local ja, jb = store:getJob(before.a), store:getJob(before.b)
        return ja and jb and ja.state == "done" and jb.state == "done"
    end, 60, "both jobs done after the restart")
    local resumed_s = now() - t0
    assert(first_req_s and first_req_s >= app.start_delay - 0.05,
        string.format("first fetch waited for start_delay (first=%.2f s, delay=%.2f s)", first_req_s or -1, app.start_delay))
    sleep(1)
    -- Order and count of the chapter fetches of the new process.
    local seen, last_a, first_b = {}, 0, math.huge
    local log = server_log()
    for i = mark + 1, #log do
        local id = chapter_of(log[i].path)
        if id then
            seen[id] = (seen[id] or 0) + 1
            if id == "1" or id == "2" then last_a = math.max(last_a, i) end
            if id == "3" then first_b = math.min(first_b, i) end
        end
    end
    assert(seen["1"] == 1 and seen["2"] == 1 and seen["3"] == 1, string.format("each chapter fetched once: 1=%s 2=%s 3=%s",
        tostring(seen["1"]), tostring(seen["2"]), tostring(seen["3"])))
    assert(last_a < first_b, "A finished its fetches before B started")
    -- Each job made its book with the profile it was queued with; nothing under the current settings.
    local function books(profile_key, family)
        local out = {}
        for _, pub in ipairs(store:listPublications(before.book_key, profile_key) or {}) do
            if pub.family_key:sub(1, #family) == family then
                local ids = {}
                for _, c in ipairs(pub.chapters) do ids[#ids + 1] = c.chapter_id end
                out[#out + 1] = table.concat(ids, ",")
            end
        end
        return out
    end
    local a_books, b_books = books(before.profile_a, "restartA"), books(before.profile_b, "restartB")
    assert(#a_books == 1 and a_books[1] == "1,2", "A's book under its profile: " .. table.concat(a_books, " | "))
    assert(#b_books == 1 and b_books[1] == "3", "B's book under its profile: " .. table.concat(b_books, " | "))
    assert(#books(before.later, "restart") == 0, "nothing under the current settings")
    write_json(root .. "/resume.json", {first_request_after_s = first_req_s, resumed_after_s = resumed_s,
        start_delay_s = app.start_delay, fetches = seen, a_book = a_books[1], b_book = b_books[1]})
    print(string.format("PASS restart resume: A then B done %.1f s after start (delay %.0f s), each chapter fetched once",
        resumed_s, app.start_delay))
    K.bus():shutdown()
end

local co = coroutine.create(assert(scenarios[phase], "unknown phase " .. tostring(phase)))
local finished, failure = false, nil
local function tick()
    local ok, e = coroutine.resume(co)
    if not ok then
        local message = type(e) == "table" and ("error " .. tostring(e.code) .. ": " .. tostring(e.message)) or tostring(e)
        failure = debug.traceback(co, message) or message
    end
    if not ok or coroutine.status(co) == "dead" then
        finished = true
        UIManager:quit(0)
        return
    end
    UIManager:scheduleIn(0.01, tick)
end
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen = Device.screen:getSize():copy(), covers_fullscreen = true})
UIManager:scheduleIn(0.05, tick)
UIManager:run()
if failure then io.stderr:write(failure, "\n") end
os.exit(finished and not failure and 0 or 1)
