-- Stage 4 native check of grid images in a real KOReader with the production worker `cover` task and
-- the loopback Novelia: covers of the visible view fetched, stored (BB8+ZSTD in GlobalDB) and reported
-- by id for a partial repaint; memory and disk LRU; showing images writes nothing; title pages drawn
-- once and then only decompressed (also from disk in a fresh Covers); suspend pauses the queue and
-- resume continues it. P6 (with KOVELIA_COVER_DIR, real cover JPEGs kept outside the repository):
-- increase of the process group's PSS (parent + worker, smaps_rollup) from before the worker exists to
-- the peak while ten covers load and are shown once, against v0.1 in the same scenario
-- (benchmarks/v01/covers.lua -> KOVELIA_V01_COVER_INCREASE_KIB). The group is sampled every 5 ms by an
-- outside process (KOVELIA_PSS_SAMPLER, benchmarks/stage4/pss_sampler.py), the same tool as for v0.1.
-- Results to KOVELIA_RESULT_FILE. Title page PNGs go to the evidence directory for inspection.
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
require("ui/bidi").setup("zh_CN")
local UIManager = require("ui/uimanager")
local socket = require("socket")
local rapidjson = require("rapidjson")
local Bus = require("kovelia.core.worker.bus")
local Telemetry = require("kovelia.core.infra.telemetry")
local Hash = require("kovelia.core.infra.hash")
local CoverCodec = require("kovelia.core.infra.cover_codec")
local Specs = require("kovelia.adapters.novelia.tasks.specs")
local Source = require("kovelia.adapters.novelia.data_source")
local Application = require("kovelia.services.application")
local Covers = require("kovelia.services.covers")
local TitlePage = require("kovelia.core.ui.title_page")
local Meta = require("kovelia.domain.novelia_meta")
TitlePage.setSources(Meta.sources, Meta.wenku)

local port_file, pid_file = evidence .. "/novelia.port", evidence .. "/novelia.pid"
local cover_dir = os.getenv("KOVELIA_COVER_DIR")
local v01_increase = tonumber(os.getenv("KOVELIA_V01_COVER_INCREASE_KIB"))
local sampler = os.getenv("KOVELIA_PSS_SAMPLER")
local samples_file, marks_file = evidence .. "/pss.samples", evidence .. "/pss.marks"
if sampler then
    local me = require("kovelia.core.worker.posix_ipc").getpid()
    os.execute(string.format("python3 %q sample %d %q 0.005 >/dev/null 2>&1 &", sampler, me, samples_file))
end
local function pss_mark(name)
    local f = assert(io.open(marks_file, "a")); f:write(string.format("%s %.4f\n", name, require("kovelia.core.infra.telemetry").monotonicNow())); f:close()
end
os.execute(string.format("python3 %q %q >%q 2>&1 & echo $! > %q", root .. "/spec/helpers/novelia_server.py",
    port_file, evidence .. "/novelia.log", pid_file))
local port
for _ = 1, 100 do
    local f = io.open(port_file, "rb")
    if f then port = tonumber(f:read("*a")); f:close() end
    if port then break end
    socket.sleep(0.05)
end
assert(port, "loopback Novelia did not start")
local base = "http://127.0.0.1:" .. port
local http = require("socket.http")
local ltn12 = require("ltn12")
local function ctl(op)
    local body = rapidjson.encode(op)
    local ok, code = http.request{url = base .. "/__ctl", method = "POST", source = ltn12.source.string(body),
        headers = {["Content-Type"] = "application/json", ["Content-Length"] = tostring(#body)}, sink = ltn12.sink.null()}
    assert(ok and code == 200, "control " .. tostring(op.op))
end
local function server_paths(prefix)
    local out = {}
    local ok, code = http.request{url = base .. "/__ctl/state", sink = ltn12.sink.table(out)}
    assert(ok and code == 200)
    local n = 0
    for _, e in ipairs(rapidjson.decode(table.concat(out)).log) do if e.path:sub(1, #prefix) == prefix then n = n + 1 end end
    return n
end
local function kill_server()
    local f = io.open(pid_file, "rb")
    local pid = f and tonumber(f:read("*a"))
    if f then f:close() end
    if pid then os.execute("kill " .. pid .. " >/dev/null 2>&1") end
end

local now = Telemetry.monotonicNow
local function wait_until(pred, timeout, what)
    local deadline = now() + (timeout or 20)
    while not pred() do
        assert(now() < deadline, "timed out: " .. tostring(what))
        coroutine.yield()
    end
end
local function pss(pid)
    local f = io.open("/proc/" .. pid .. "/smaps_rollup", "rb")
    if not f then return nil end
    local t = f:read("*a"); f:close()
    return tonumber(t:match("\nPss:%s*(%d+)"))
end

local results = {}
local data_dir = (os.getenv("KOVELIA_DATA_TMP") or "/tmp") .. "/kovelia-covers-" .. os.time() .. "-" .. math.random(1e6)

local scenario = function()
    local staging = data_dir .. "-staging"
    local bus = Bus.new{plugin_root = root, staging_dir = staging, idle_timeout_s = 30, task_lanes = Specs.lanes(),
        worker_options = {test_origin = base}, config = {test_mode = true}}
    local scheduler = {schedule = function(s, fn) UIManager:scheduleIn(s, fn); return fn end,
        cancel = function(fn) UIManager:unschedule(fn) end}
    local app = Application.new{data_dir = data_dir, source = Source.new{bus = bus}, bus = bus, scheduler = scheduler,
        is_offline = function() return bus:isNetworkDown() end, cover_slots = 2,
        cover_key = function(url) return Hash.sha256(url) end}
    local covers = app.covers
    -- Store calls on GlobalDB, by name.
    local calls = {}
    local inner = app.global._call
    rawset(app.global, "_call", function(s, name, ...) calls[#calls + 1] = name; return inner(s, name, ...) end)

    -- 1. A view of ten wenku covers: fetched two at a time, each arrival reported by id.
    local books, updates = {}, {}
    -- Nine ordinary covers and one large one: real JPEGs when given, synthetic PNGs otherwise.
    for i = 1, 9 do
        books[i] = {id = "w" .. i, cover_url = cover_dir and string.format("%s/cover/%02d.jpg", base, i - 1) or (base .. "/img/i" .. i .. ".png")}
    end
    books[10] = {id = "w10", cover_url = cover_dir and (base .. "/cover/12.jpg") or (base .. "/img/big.png")}
    local view = {id = "shelf", books = books, priorities = {}, on_update = function(ids)
        for id in pairs(ids) do updates[#updates + 1] = id end
    end}
    local parent_pid = require("kovelia.core.worker.posix_ipc").getpid()
    collectgarbage("collect")
    local settle = now() + 0.2
    while now() < settle do coroutine.yield() end
    pss_mark("start")
    local base_parent = pss(parent_pid)
    local pong
    bus:submit("ping", {}, nil, function(v) pong = v end)
    wait_until(function() return pong end, 15, "worker")
    local base_worker = pss(pong.pid)
    local peak_total, peak_inflight, peak_parent, peak_worker = 0, 0, 0, 0
    covers:schedule(view)
    wait_until(function()
        peak_inflight = math.max(peak_inflight, covers:inFlight())
        local p, w = pss(parent_pid), pss(pong.pid)
        if p and w then peak_total = math.max(peak_total, p + w); peak_parent = math.max(peak_parent, p); peak_worker = math.max(peak_worker, w) end
        return #updates == 10
    end, 60, "ten covers")
    assert(peak_inflight <= 2, "at most two covers in flight")
    -- Shown once each, as a grid cell does: a fresh BB8 painted scaled into a 120x170 cell.
    local ImageWidget = require("ui/widget/imagewidget")
    local cell = require("ffi/blitbuffer").new(120, 170, require("ffi/blitbuffer").TYPE_BB8)
    for _, b in ipairs(books) do
        local bb = assert(covers:image(covers:coverKey(b.cover_url)), "stored " .. b.id)
        assert(bb:getWidth() <= CoverCodec.MAX_W and bb:getHeight() <= CoverCodec.MAX_H)
        local w = ImageWidget:new{image = bb, image_disposable = true, width = 120, height = 170, scale_factor = 0, alpha = false}
        w:paintTo(cell, 0, 0)
        local p, wk = pss(parent_pid), pss(pong.pid)
        if p and wk then peak_total = math.max(peak_total, p + wk) end
        w:free()
    end
    cell:free()
    pss_mark("end")
    local increase = peak_total - base_parent
    results.p6_covers = {real_covers = cover_dir ~= nil, parent_before_kib = base_parent, worker_idle_pss_kib = base_worker,
        peak_parent_pss_kib = peak_parent, peak_worker_pss_kib = peak_worker, ui_sampled_increase_kib = increase,
        v01_group_increase_kib = v01_increase}
    if sampler then
        local t = now() + 0.1
        while now() < t do coroutine.yield() end
        local p = io.popen(string.format("python3 %q summarize %q %q", sampler, samples_file, marks_file))
        local summary = rapidjson.decode(p:read("*a")); p:close()
        results.p6_covers.outside = summary
        increase = summary.increase_kib
    end
    results.p6_covers.group_increase_kib = increase
    if cover_dir and v01_increase then
        assert(increase < v01_increase, "group PSS increase below v0.1: " .. increase .. " KiB vs " .. v01_increase)
    end
    print(string.format("PASS covers: 10 fetched, %d in flight at most, each arrival reported by id; group PSS +%.1f MiB%s",
        peak_inflight, increase / 1024, v01_increase and string.format(" (v0.1 +%.1f MiB)", v01_increase / 1024) or ""))

    -- 2. Showing images: memory first, no store call, no write.
    local mark = #calls
    for _ = 1, 3 do
        for _, b in ipairs(books) do covers:image(covers:coverKey(b.cover_url)):free() end
    end
    assert(#calls == mark, "showing stored images touches no store: " .. table.concat(calls, ",", mark + 1))
    -- Memory LRU: a small budget keeps only recent blocks; older ones are read from disk again, still
    -- without writing.
    covers.memory_budget = 4096
    covers:_remember("x", "grid", {}, string.rep("x", 10))
    assert(covers._mem_bytes <= 4096 + 10, "memory LRU within budget")
    local reads = covers.stats.disk_reads
    for _, b in ipairs(books) do covers:image(covers:coverKey(b.cover_url)):free() end
    assert(covers.stats.disk_reads > reads, "evicted blocks are read again from disk")
    for i = mark + 1, #calls do assert(calls[i] == "getCoverBlob", "reads only: " .. calls[i]) end
    covers.memory_budget = 2 * 1024 * 1024
    print("PASS covers: showing images writes nothing; memory LRU evicts and re-reads from disk")

    -- 3. Disk LRU: a budget for about three blocks keeps the visible first tier and drops the rest.
    local sizes = 0
    for _, b in ipairs(books) do
        local m = app.global:getCoverBlob(covers:coverKey(b.cover_url), "grid")
        sizes = sizes + m.zstd_bytes
    end
    covers.disk_budget = math.floor(sizes * 0.35)
    view.priorities = {}
    for i = 1, 10 do view.priorities["w" .. i] = i <= 3 and 1 or 2 end
    covers:put("filler", "grid", {w = 1, h = 1, bb_type = 1, stride = 1, decoded_bytes = 1, bytes = "z"}, covers:_pinned())
    for i = 1, 3 do assert(covers:has(covers:coverKey(books[i].cover_url)), "first tier kept " .. i) end
    local kept = 0
    for i = 4, 10 do if covers:has(covers:coverKey(books[i].cover_url)) then kept = kept + 1 end end
    assert(kept < 7, "older blocks evicted to the disk budget")
    covers.disk_budget = 32 * 1024 * 1024
    print("PASS covers: disk LRU keeps the visible first tier, evicts " .. (7 - kept) .. " others")

    -- 4. Title pages: drawn once, then only decompressed; a fresh Covers reads the same block from disk.
    local works = {
        {kind = "web", provider_id = "syosetu", title_zh = "嘆息的亡灵想隐退～最弱猎人的最强队伍养成术～", title_jp = "嘆きの亡霊は引退したい", type = "连载中", total = 312},
        {kind = "web", provider_id = "kakuyomu", title_zh = "", title_jp = "カクヨムの長いタイトルの作品は二行以上になるはずです", type = "已完结", total = 48},
        {kind = "web", provider_id = "hameln", title_zh = "短", type = "连载中", total = 5},
        {kind = "web", provider_id = "alphapolis", title_zh = "其他来源的作品标题", total = 120},
    }
    for i, w in ipairs(works) do
        local bb = TitlePage.image(covers, w, 210)
        assert(bb:getWidth() == 210 and bb:getHeight() == math.floor(210 * TitlePage.RATIO))
        CoverCodec.writePng(bb, evidence .. "/title-" .. i .. ".png")
        bb:free()
    end
    local drawn = {layouts = TitlePage.stats.layouts, rasters = TitlePage.stats.rasters}
    mark = #calls
    for _ = 1, 3 do for _, w in ipairs(works) do TitlePage.image(covers, w, 210):free() end end
    assert(TitlePage.stats.layouts == drawn.layouts and TitlePage.stats.rasters == drawn.rasters, "hit: no layout, no raster")
    assert(#calls == mark, "title page hits from memory touch no store")
    local fresh = Covers.new{store = function() return app.global end, bus = bus, key_of = covers.key_of}
    for _, w in ipairs(works) do TitlePage.image(fresh, w, 210):free() end
    assert(TitlePage.stats.layouts == drawn.layouts and TitlePage.stats.rasters == drawn.rasters, "disk hit: no layout, no raster")
    assert(fresh.stats.disk_reads == #works)
    local changed = {kind = "web", provider_id = "hameln", title_zh = "短", type = "连载中", total = 6}
    TitlePage.image(covers, changed, 210):free()
    assert(TitlePage.stats.rasters == drawn.rasters + 1, "a changed input draws a new page")
    results.title_page = {layouts_first = drawn.layouts, rasters_first = drawn.rasters, hit_layouts = 0, hit_rasters = 0}
    print(string.format("PASS title pages: %d drawn (%d layouts), hits from memory and disk with 0 layouts / 0 rasters",
        drawn.rasters, drawn.layouts))

    -- 4b. A cover whose connection keeps failing while the device is online: a bounded number of
    -- attempts with a wait between them, then nothing more is sent and no timer stays armed.
    local saved_delay = Covers.RETRY_DELAY
    Covers.RETRY_DELAY = {0.3, 0.3}
    ctl{op = "drop", prefix = "/img/dead", times = 20}
    local dead_url = base .. "/img/dead.png"
    covers:schedule({id = "dead", books = {{id = "d1", cover_url = dead_url}}})
    local dead_key = covers:coverKey(dead_url)
    wait_until(function() return (covers._failed[dead_key] or 0) >= Covers.MAX_ATTEMPTS end, 20, "dead cover attempts")
    local t_dead = now() + 1.5
    while now() < t_dead do coroutine.yield() end
    -- The HTTP client itself retries a reused connection the peer closed once on a fresh one.
    local sent = server_paths("/img/dead")
    t_dead = now() + 1.5
    while now() < t_dead do coroutine.yield() end
    assert(covers._failed[dead_key] == Covers.MAX_ATTEMPTS, "attempts at a failing cover: " .. tostring(covers._failed[dead_key]))
    assert(sent <= 2 * Covers.MAX_ATTEMPTS and server_paths("/img/dead") == sent, "requests stop: " .. sent)
    assert(covers:inFlight() == 0 and covers._timer_cb == nil and not covers._paused, "no retry pending, queue not paused")
    covers:drop("dead")
    Covers.RETRY_DELAY = saved_delay
    ctl{op = "reset"}
    print(string.format("PASS covers: a failing connection is tried %d times with a wait between, then left", Covers.MAX_ATTEMPTS))

    -- 4c. Storing a title page never evicts the visible first tier of covers.
    covers:schedule(view)
    local first_sizes = 0
    for i = 1, 3 do first_sizes = first_sizes + app.global:getCoverBlob(covers:coverKey(books[i].cover_url), "grid").zstd_bytes end
    covers.disk_budget = first_sizes + 1
    TitlePage.image(covers, {kind = "web", provider_id = "pixiv", title_zh = "淘汰测试用书名页", total = 9}, 210):free()
    for i = 1, 3 do assert(covers:has(covers:coverKey(books[i].cover_url)), "first tier kept after a title page " .. i) end
    covers.disk_budget = 32 * 1024 * 1024
    covers:drop("shelf")
    print("PASS covers: a title page stored under a full budget keeps the visible first tier")

    -- 5. Suspend pauses the queue; resume continues it.
    local more, more_updates = {}, {}
    for i = 1, 6 do more[i] = {id = "m" .. i, cover_url = base .. "/img/i" .. i .. ".png?v=2"} end
    covers:schedule({id = "more", books = more, on_update = function(ids) for id in pairs(ids) do more_updates[id] = true end end})
    bus:onSuspend()
    app:onSuspend()
    local n_before = covers.stats.fetched
    local t = now() + 1
    while now() < t do coroutine.yield() end
    assert(covers:inFlight() == 0 and covers.stats.fetched == n_before, "nothing fetched while suspended")
    bus:onResume()
    app:onResume()
    wait_until(function() local c = 0; for _ in pairs(more_updates) do c = c + 1 end; return c == 6 end, 30, "after resume")
    print("PASS covers: suspend pauses the queue, resume completes it")

    -- TurboJPEG cannot output gray from a four-component JPEG. MuPDF accepts the same bytes.
    ctl{op = "image_file", name = "cmyk.jpg", path = root .. "/spec/fixtures/novelia/cmyk.jpg"}
    local fallback = Covers.new{store = function() return app.global end, bus = bus, key_of = covers.key_of}
    local url = base .. "/img/cmyk.jpg"
    fallback:schedule{id = "cmyk", books = {{id = "cmyk", cover_url = url}}}
    wait_until(function() return fallback:inFlight() == 0 end, 10, "CMYK cover")
    local stats = fallback.stats
    assert(stats.fetched == 1 and server_paths("/img/cmyk.jpg") == 1)
    assert(stats.decode_attempts == 2 and stats.decode_successes == 1, "JPEG fallback missing from decode counts")
    assert(fallback:image(fallback:coverKey(url))):free()
    assert(stats.decodes == 1 and stats.decode_attempts == 2)
    print("PASS covers: CMYK JPEG, 2 attempts, 1 success, 1 commit, 1 cache decompression")
    bus:shutdown()
end

local co = coroutine.create(scenario)
local finished, failure = false, nil
local function tick()
    local ok, e = coroutine.resume(co)
    if not ok then failure = debug.traceback(co, type(e) == "table" and (tostring(e.code) .. ": " .. tostring(e.message)) or tostring(e)) end
    if not ok or coroutine.status(co) == "dead" then
        finished = true
        UIManager:quit(0)
        return
    end
    UIManager:scheduleIn(0.01, tick)
end
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen = Device.screen:getSize():copy()})
UIManager:scheduleIn(0.05, tick)
UIManager:run()
kill_server()
os.execute("rm -rf '" .. data_dir .. "' '" .. data_dir .. "-staging'")
if result_file then local f = assert(io.open(result_file, "w")); f:write(rapidjson.encode(results)); f:close() end
assert(finished and not failure, failure or "scenario did not finish")
print("PASS covers: all Stage 4 image checks")
os.exit(0)
