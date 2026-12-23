-- Stage 3 native verification in a real KOReader UIManager loop with the production worker tasks
-- against the loopback Novelia (spec/helpers/novelia_server.py): every endpoint through the `api` and
-- `auth` tasks, sign-in and renewal, account-partitioned caches in four account states, and the sync
-- outbox: offline replay, uncertain read-back, conflicts with and without an intent, a paused account,
-- 401 renewal, 429 and 5xx back-off with one retry timer, favorites moved across folders, account
-- isolation of intents. Writes measurements to KOVELIA_RESULT_FILE.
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
local http = require("socket.http")
local ltn12 = require("ltn12")
local lfs = require("libs/libkoreader-lfs")
local rapidjson = require("rapidjson")
local Bus = require("kovelia.core.worker.bus")
local Telemetry = require("kovelia.core.infra.telemetry")
local Identity = require("kovelia.domain.identity")
local Specs = require("kovelia.adapters.novelia.tasks.specs")
local Source = require("kovelia.adapters.novelia.data_source")
local Application = require("kovelia.services.application")
local Catalog = require("kovelia.services.catalog")

local results = {}
-- Application data on a Linux filesystem: the evidence directory may sit on a Windows mount where
-- owner-only permissions cannot be expressed.
local data_dir = (os.getenv("KOVELIA_DATA_TMP") or "/tmp") .. "/kovelia-sync-" .. os.time() .. "-" .. math.random(1e6)

-- Loopback Novelia ------------------------------------------------------------------
local port_file, pid_file = evidence .. "/novelia.port", evidence .. "/novelia.pid"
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
local function kill_server()
    local f = io.open(pid_file, "rb")
    local pid = f and tonumber(f:read("*a"))
    if f then f:close() end
    if pid then os.execute("kill " .. pid .. " >/dev/null 2>&1") end
end
local function ctl(op)
    local body = rapidjson.encode(op)
    local ok, code = http.request{url = base .. "/__ctl", method = "POST", source = ltn12.source.string(body),
        headers = {["Content-Type"] = "application/json", ["Content-Length"] = tostring(#body)}, sink = ltn12.sink.null()}
    assert(ok and code == 200, "control " .. tostring(op.op))
end
local function server()
    local out = {}
    local ok, code = http.request{url = base .. "/__ctl/state", sink = ltn12.sink.table(out)}
    assert(ok and code == 200)
    return rapidjson.decode(table.concat(out))
end
local function requests(method, prefix)
    local out = {}
    for _, r in ipairs(server().log) do
        if r.method == method and r.path:sub(1, #prefix) == prefix then out[#out + 1] = r end
    end
    return out
end

-- Driver -------------------------------------------------------------------------------
local function wait_until(pred, timeout, what)
    local deadline = Telemetry.monotonicNow() + (timeout or 15)
    while not pred() do
        assert(Telemetry.monotonicNow() < deadline, "timed out: " .. tostring(what))
        coroutine.yield()
    end
end

-- Runs fn(cb) and waits for cb(value, err, meta).
local function call(fn, what)
    local done, v, e, m = false, nil, nil, nil
    fn(function(a, b, c) done, v, e, m = true, a, b, c end)
    wait_until(function() return done end, 20, what)
    return v, e, m
end

local bus, app
local function settled()
    wait_until(function() return not app.sync.running end, 20, "sync pass")
    call(function(cb) app.sync:flush(function() cb(true) end) end, "flush")
    wait_until(function() return not app.sync.running end, 20, "sync pass")
end
local function account() return (app:account()) end
-- Waits for the pass started by an enqueue (recordReading / setFavorite) without starting another.
local function pass_done()
    wait_until(function() return not app.sync.running end, 20, "sync pass")
end

local HAMELN = Identity.book("web", "hameln", "100")
local SYOSETU = Identity.book("web", "syosetu", "n200")
local WENKU_ID = "64a0000000000000000000a1"
local WENKU = Identity.book("wenku", nil, WENKU_ID)

local scenario = function()
    local staging = evidence .. "/staging"
    lfs.mkdir(staging)
    bus = Bus.new{plugin_root = root, staging_dir = staging, idle_timeout_s = 30,
        task_lanes = Specs.lanes(), worker_options = {test_origin = base}, config = {test_mode = true}}
    local source = Source.new{bus = bus, capabilities = {progress_write = "verified", favorite_write = "verified"}}
    local timers = {}
    local scheduler = {
        schedule = function(seconds, fn)
            local h = function() timers[fn] = nil; fn() end
            timers[fn] = h
            UIManager:scheduleIn(seconds, h)
            return fn
        end,
        cancel = function(fn) if timers[fn] then UIManager:unschedule(timers[fn]); timers[fn] = nil end end,
    }
    local function timer_count() local n = 0; for _ in pairs(timers) do n = n + 1 end; return n end
    app = Application.new{data_dir = data_dir, source = source, bus = bus, scheduler = scheduler,
        is_offline = function() return bus:isNetworkDown() end}
    local C, S = app.catalog, app.sync

    -- 1. Guest: every read endpoint through the production `api` task.
    assert(app.session:accountKey() == "guest")
    local list = assert(call(function(cb) C:webList({}, cb) end))
    assert(#list.items == 3 and list.page_count == 1 and not list.has_more)
    local q = requests("GET", "/api/novel")[1]
    assert(q.query:find("sort=0", 1, true) and q.query:find("level=1", 1, true) and not q.bearer, "guest list query")
    assert(#assert(call(function(cb) app.search:search("web", " 第二 ", {}, cb) end)).items == 1)
    assert(#assert(call(function(cb) app.search:search("wenku", "测试", {}, cb) end)).items == 1)
    assert(app.search:history("web")[1] == "第二" and #app.search:history("wenku") == 1, "search history per kind")
    local before = #server().log
    assert(#assert(call(function(cb) C:webList({providers = ""}, cb) end)).items == 0)
    assert(#server().log == before, "an empty provider set is answered locally")
    local _, gated = call(function(cb) C:webList({level = 0}, cb) end)
    assert(gated and gated.code == "AUTH_REQUIRED" and gated.message == "游客没有权限执行此操作", "guest level gate")
    local rank = assert(call(function(cb) C:rank({provider_id = "syosetu", type = "综合", range = "每日", status = "全部", page = 1}, cb) end))
    assert(rank.items[1].extra == "page 2" and rank.page_index == 1 and rank.has_more, "syosetu rank page is one-based upstream")
    local kk = assert(call(function(cb) C:rank({provider_id = "kakuyomu", range = "每日", status = "全部"}, cb) end))
    assert(#kk.items == 1 and not kk.has_more)
    before = #server().log
    assert(#assert(call(function(cb) C:rank({provider_id = "hameln", range = "每日", status = "全部"}, cb) end)).items == 0)
    assert(#server().log == before, "a source without rankings is answered locally")
    local book = assert(call(function(cb) C:webDetail({provider_id = "hameln", novel_id = "100"}, cb) end))
    assert(book.detail.favored == nil and book.detail.last_read_chapter_id == nil and #book.toc.chapters == 8)
    assert(#book.toc.volumes == 1 and book.toc.volumes[1].title == "第一章")
    assert(account():getTocState(HAMELN.key).volumes[1].key == book.toc.volumes[1].key, "grouping state persisted")
    assert(call(function(cb) C:webDetail({provider_id = "syosetu", novel_id = "N200"}, cb) end), "syosetu id lowercased")
    local chapter = assert(call(function(cb) source.catalog:chapter({provider_id = "hameln", novel_id = "100", chapter_id = "2"}, cb) end))
    assert(chapter.paragraphs[1] == "第2話の本文 1 & <tag>" and chapter.translations.sakura[1] == "第2话正文 1 & <tag>" and chapter.next_id == "3")
    assert(assert(call(function(cb) source.catalog:exists({kind = "web", provider_id = "hameln", novel_id = "100"}, cb) end)).exists)
    assert(not assert(call(function(cb) source.catalog:exists({kind = "web", provider_id = "hameln", novel_id = "404"}, cb) end)).exists)
    assert(assert(call(function(cb) source.catalog:exists({kind = "wenku", novel_id = WENKU_ID}, cb) end)).exists)
    local _, missing = call(function(cb) C:webDetail({provider_id = "hameln", novel_id = "404"}, cb) end)
    assert(missing.code == "NOT_FOUND" and missing.message == "小说不存在", "plain-text reason")
    assert(#assert(call(function(cb) C:wenkuList({}, cb) end)).items == 1)
    local wd = assert(call(function(cb) C:wenkuDetail({novel_id = WENKU_ID}, cb) end))
    assert(#wd.detail.volumes == 2 and wd.detail.favored == nil)
    local comments = assert(call(function(cb) C:comments({kind = "web", provider_id = "hameln", novel_id = "100", page = 1, page_size = 2}, cb) end))
    assert(#comments.items == 1 and comments.items[1].content == "[屏蔽]" and not comments.has_more)
    assert(requests("GET", "/api/v1/external/comment/novel/web-hameln-100")[1].query:find("page=2", 1, true))
    local _, guest_folders = call(function(cb) C:folders(cb) end)
    assert(guest_folders.code == "AUTH_REQUIRED")
    for _, r in ipairs(server().log) do assert(not r.bearer, "guest requests carry no token: " .. r.path) end
    print("PASS contract (guest): lists, rank paging, details + grouping state, chapter, exist, wenku, comments, plain-text errors")

    -- 2. Sign-in: a wrong password changes nothing; the session file is owner-only; verified by a read.
    local _, bad = call(function(cb) app.session:login("alice", "nope", cb) end)
    -- Answers of the authentication host are not shown (they may echo the submitted credentials).
    assert(bad and bad.code == "AUTH_REQUIRED" and bad.message ~= "用户名或密码错误" and app.session:accountKey() == "guest")
    assert(call(function(cb) app.session:login("alice", "pw-a", cb) end))
    local alice_key = app.session:accountKey()
    assert(alice_key == Identity.account("u-alice") and account():accountKey() == alice_key)
    local perms = lfs.attributes(data_dir .. "/session/session.json", "permissions")
    assert(perms == "rw-------", "session file permissions " .. tostring(perms))
    assert(app.session:fileProtected() == true)
    assert(lfs.attributes(data_dir .. "/session", "permissions") == "rwx------")
    local sf = assert(io.open(data_dir .. "/session/session.json", "rb")); local stext = sf:read("*a"); sf:close()
    assert(not stext:find("pw-a", 1, true), "password never stored")
    assert(requests("GET", "/api/user/favored")[1].user == "alice", "sign-in verified with an authenticated read")
    local folders = assert(call(function(cb) C:folders(cb) end))
    assert(folders.web[2].id == "fb")
    local created = assert(call(function(cb) source.favorites:createFolder({kind = "web", title = "新收藏夹"}, cb) end))
    assert(created.text:match("^f%d+$"))
    assert(call(function(cb) source.favorites:renameFolder({kind = "web", folder_id = created.text, title = "改名"}, cb) end))
    assert(call(function(cb) source.favorites:deleteFolder({kind = "web", folder_id = created.text}, cb) end))
    local wf = assert(call(function(cb) source.favorites:createFolder({kind = "wenku", title = "文库夹"}, cb) end))
    assert(call(function(cb) source.favorites:renameFolder({kind = "wenku", folder_id = wf.text, title = "文库夹2"}, cb) end))
    local wenku_titles = {}
    for _, f in ipairs(server().users.alice.folders_wenku) do wenku_titles[f.id] = f.title end
    assert(wenku_titles[wf.text] == "文库夹2", "wenku folder renamed")
    assert(call(function(cb) source.favorites:deleteFolder({kind = "wenku", folder_id = wf.text}, cb) end))
    assert(#server().users.alice.folders_wenku == 1, "wenku folder deleted")
    local _, undeletable = call(function(cb) source.favorites:deleteFolder({kind = "web", folder_id = "default"}, cb) end)
    assert(undeletable.code == "INVALID_REQUEST")
    local _, toolong = call(function(cb) source.favorites:createFolder({kind = "web", title = string.rep("长", 21)}, cb) end)
    assert(toolong.code == "INVALID_REQUEST")
    assert(#assert(call(function(cb) C:favorites({kind = "web", folder_id = "all"}, cb) end)).items == 0)
    assert(#assert(call(function(cb) C:favorites({kind = "wenku", folder_id = "default", sort = "create"}, cb) end)).items == 0)
    assert(assert(call(function(cb) source.progress:paused({}, cb) end)).paused == false)
    assert(#assert(call(function(cb) C:history({}, cb) end)).items == 0)
    assert(requests("GET", "/api/user/favored-wenku/default")[1].query:find("sort=create", 1, true))
    print("PASS sign-in: wrong password, owner-only session without password, verified read, folder CRUD, favorites lists, paused, history")

    -- 3a. Progress: intent -> paused check -> detail -> PUT raw text; baseline and cache invalidation.
    assert(call(function(cb) C:history({}, cb) end))
    assert(account():getCache(Catalog.historyFirstPageKey()), "history page 0 cached")
    assert(S:recordReading(HAMELN, "2", {xp = "/body/1"}, "测试网络小说"))
    settled()
    local puts = requests("PUT", "/api/user/read-history/hameln/100")
    assert(#puts == 1 and puts[1].body == "2" and puts[1].ctype:find("text/plain", 1, true), "raw text body")
    assert(server().users.alice.history["hameln/100"] == "2")
    assert(account():getSyncState(HAMELN.key).baseline_chapter == "2" and #account():listOutbox() == 0)
    assert(account():getCache(Catalog.historyFirstPageKey()) == nil, "history page 0 invalidated")
    assert(#requests("GET", "/api/user/read-history/paused") == 2, "paused read once per network session (plus the probe)")

    -- One request per sample: the progress already matches and DELETE needs no folder lookup.
    local function polling()
        Telemetry.setEnabled(true)
        results.polling = {}
        local function callbacks() return Telemetry.snapshot().counters.bus_timer_callbacks or 0 end
        local function sample(kind, delay, path, start)
            ctl{op = "delay", prefix = path, seconds = delay / 1000}
            local before_count, elapsed = callbacks()
            local count = #server().log
            local t0 = Telemetry.monotonicNow()
            start(function() elapsed = (Telemetry.monotonicNow() - t0) * 1000 end)
            local times = bus._early_at
            local expected = kind == "query" and {6, 30, 60} or {30, 60}
            assert(#times == #expected, kind .. " poll count")
            for i, ms in ipairs(expected) do
                assert(math.abs((times[i] - times[#times]) * 1000 + 60 - ms) < 0.01, kind .. " poll deadline")
            end
            wait_until(function() return elapsed end, 5, kind)
            local n = callbacks() - before_count
            assert(#server().log == count + 1 and n > 0 and elapsed >= delay and #account():listOutbox() == 0, kind)
            results.polling[#results.polling + 1] = {kind = kind, delay_ms = delay, callbacks = n, elapsed_ms = elapsed}
            print(string.format("PASS polling %s %d ms: %d callbacks %.2f ms", kind, delay, n, elapsed))
        end
        for _, delay in ipairs({5, 20, 45}) do
            sample("query", delay, "/api/novel/hameln/100", function(done) C:freshDetail(HAMELN, done) end)
            sample("progress", delay, "/api/novel/hameln/100", function(done)
                assert(S:recordReading(HAMELN, "2", nil, nil, {intent_only = true}))
                S:flush(done)
            end)
            sample("favorite", delay, "/api/user/favored-web/all/hameln/100", function(done)
                assert(S:setFavorite(HAMELN, nil))
                S:flush(done)
            end)
        end
    end
    polling()

    -- 3b. Offline: the intent waits; reconnecting replays it.
    bus:onNetworkDisconnected()
    assert(S:recordReading(HAMELN, "3"))
    settled()
    assert(#requests("PUT", "/api/user/read-history/hameln/100") == 1 and account():getIntent("progress", HAMELN.key).state == "pending")
    bus:onNetworkConnected(); app:onNetworkConnected()
    settled()
    assert(server().users.alice.history["hameln/100"] == "3" and #account():listOutbox() == 0, "offline replay")

    -- 3c. Uncertain: the write lands but the answer is lost; the next pass reads back instead of resending.
    ctl{op = "drop", method = "PUT", prefix = "/api/user/read-history/hameln"}
    assert(S:recordReading(HAMELN, "4"))
    pass_done()
    local lost = account():getIntent("progress", HAMELN.key)
    assert(lost and lost.state == "uncertain", "lost answer -> uncertain: " .. tostring(lost and lost.state))
    assert(server().users.alice.history["hameln/100"] == "4")
    local put_count = #requests("PUT", "/api/user/read-history/hameln/100")
    settled()
    assert(#requests("PUT", "/api/user/read-history/hameln/100") == put_count, "read back, not resent")
    assert(#account():listOutbox() == 0 and account():getSyncState(HAMELN.key).baseline_chapter == "4")
    -- A newer chapter read while the pre-read of the older one runs: the older write is not sent.
    ctl{op = "clear_log"}
    ctl{op = "delay", method = "GET", prefix = "/api/novel/hameln/100", seconds = 1}
    assert(S:recordReading(HAMELN, "1"))
    wait_until(function() return #requests("GET", "/api/novel/hameln/100") > 0 end, 10, "pre-read started")
    assert(S:recordReading(HAMELN, "2"))
    settled()
    local bodies = {}
    for _, r in ipairs(requests("PUT", "/api/user/read-history/hameln/100")) do bodies[#bodies + 1] = r.body end
    assert(table.concat(bodies, ",") == "2", "superseded intent not written: " .. table.concat(bodies, ","))
    assert(server().users.alice.history["hameln/100"] == "2" and #account():listOutbox() == 0)
    print("PASS progress: raw text PUT, baseline + history page invalidated, offline replay, uncertain read back without resend, superseded intent not written")

    -- 3d. Conflict with an intent: another device moved the site; nothing is overwritten.
    ctl{op = "set_history", user = "alice", key = "hameln/100", chapter = "1"}
    assert(S:recordReading(HAMELN, "5"))
    settled()
    local cf = assert(S:conflict(HAMELN))
    assert(cf.site_chapter == "1" and cf.local_chapter == "5" and account():getIntent("progress", HAMELN.key).state == "conflict")
    assert(server().users.alice.history["hameln/100"] == "1", "conflict never overwrites")
    assert(S:resolveUseLocal(HAMELN))
    settled()
    assert(server().users.alice.history["hameln/100"] == "5" and S:conflict(HAMELN) == nil)
    -- 3e. Conflict without an intent: detected on the next signed-in detail; "use website" keeps the site.
    ctl{op = "set_history", user = "alice", key = "hameln/100", chapter = "2"}
    local seen = assert(call(function(cb) C:webDetail({provider_id = "hameln", novel_id = "100"}, cb) end))
    assert(seen.detail.last_read_chapter_id == "2")
    cf = assert(S:conflict(HAMELN), "conflict detected without an intent")
    assert(cf.site_chapter == "2" and cf.local_chapter == "5")
    ctl{op = "set_history", user = "alice", key = "hameln/100", chapter = nil}
    assert(call(function(cb) C:webDetail({provider_id = "hameln", novel_id = "100"}, cb) end))
    assert(S:conflict(HAMELN) == nil, "a cleared site record clears the conflict")
    ctl{op = "set_history", user = "alice", key = "hameln/100", chapter = "2"}
    assert(call(function(cb) C:webDetail({provider_id = "hameln", novel_id = "100"}, cb) end))
    assert(S:conflict(HAMELN) ~= nil)
    assert(S:resolveUseSite(HAMELN) == "2" and S:conflict(HAMELN) == nil)
    assert(account():getSyncState(HAMELN.key).baseline_chapter == "2")
    -- A work never read here adopts the site's chapter silently.
    ctl{op = "set_history", user = "alice", key = "syosetu/n200", chapter = "a2"}
    assert(call(function(cb) C:webDetail({provider_id = "syosetu", novel_id = "n200"}, cb) end))
    assert(S:conflict(SYOSETU) == nil and account():getSyncState(SYOSETU.key).baseline_chapter == "a2")
    print("PASS conflicts: with an intent (use this device sends), without an intent (use website keeps), unread work adopts")

    -- 3f. Paused account: writes would be dropped silently, so progress intents are skipped and not sent.
    ctl{op = "set_paused", user = "alice", value = true}
    app:onNetworkConnected()
    put_count = #requests("PUT", "/api/user/read-history/hameln/100")
    assert(S:recordReading(HAMELN, "3"))
    settled()
    assert(#requests("PUT", "/api/user/read-history/hameln/100") == put_count and #account():listOutbox() == 0, "paused_skip")
    ctl{op = "set_paused", user = "alice", value = false}
    app:onNetworkConnected()
    print("PASS paused: progress intents skipped, nothing sent")

    -- 3g. 401: renewal through the authentication cookie, then one retry.
    local old_token = app.session.state.token
    ctl{op = "expire_tokens"}
    assert(call(function(cb) C:folders(cb) end), "renewed after 401")
    assert(app.session.state.token ~= old_token and #requests("POST", "/api/v1/auth/refresh") == 1)
    -- Renewal refused (paused already known, so the detail read meets the 401): the intent waits for a
    -- new sign-in, which releases it at once; an expired session arms no timer.
    assert(call(function(cb) S:_readPaused(cb) end) == false, "paused known for this network session")
    ctl{op = "expire_tokens"}; ctl{op = "revoke_refresh", user = "alice"}
    assert(S:recordReading(HAMELN, "4"))
    settled()
    local waiting = account():getIntent("progress", HAMELN.key)
    assert(waiting.state == "retry_wait" and waiting.last_error:find("AUTH_REQUIRED", 1, true) and app.session:isExpired())
    assert(timer_count() == 0, "no timer while the session is expired")
    assert(call(function(cb) app.session:login("alice", "pw-a", cb) end))
    settled()
    assert(server().users.alice.history["hameln/100"] == "4" and #account():listOutbox() == 0, "released by sign-in")
    assert(timer_count() == 0, "no timer when nothing waits")
    -- An unreadable `paused` leaves a progress intent pending and unsent.
    ctl{op = "status", method = "GET", prefix = "/api/user/read-history/paused", status = 503}
    app:onNetworkConnected()
    put_count = #requests("PUT", "/api/user/read-history/hameln/100")
    assert(S:recordReading(HAMELN, "3"))
    pass_done()
    assert(account():getIntent("progress", HAMELN.key).state == "pending" and #requests("PUT", "/api/user/read-history/hameln/100") == put_count)
    settled()
    assert(server().users.alice.history["hameln/100"] == "3" and #account():listOutbox() == 0)
    print("PASS 401: renewal + retry; refused renewal waits without a timer and a new sign-in sends it; unreadable paused keeps the intent")

    -- 3h. 429 with Retry-After: one timer at the retry time, then sent.
    ctl{op = "status", method = "PUT", prefix = "/api/user/read-history/hameln", status = 429, retry_after = 2}
    local t429 = os.time()
    assert(S:recordReading(HAMELN, "5"))
    settled()
    waiting = account():getIntent("progress", HAMELN.key)
    assert(waiting.state == "retry_wait" and waiting.retry_at - t429 >= 1 and waiting.retry_at - t429 <= 4, "Retry-After honoured")
    assert(timer_count() == 1)
    wait_until(function() return server().users.alice.history["hameln/100"] == "5" end, 15, "timer replay")
    wait_until(function() return not S.running end)
    assert(#account():listOutbox() == 0 and timer_count() == 0)
    -- A waiting intent whose `paused` read fails moves its retry time on instead of firing every second.
    ctl{op = "status", method = "PUT", prefix = "/api/user/read-history/hameln", status = 429, retry_after = 2}
    assert(S:recordReading(HAMELN, "4"))
    pass_done()
    assert(account():getIntent("progress", HAMELN.key).state == "retry_wait")
    app.sync:resetNetworkSession()
    ctl{op = "status", method = "GET", prefix = "/api/user/read-history/paused", status = 503}
    wait_until(function() return #requests("GET", "/api/user/read-history/paused") > 0 and
        account():getIntent("progress", HAMELN.key).last_error:find("SERVER_ERROR", 1, true) ~= nil end, 15, "timer pass")
    pass_done()
    local moved = account():getIntent("progress", HAMELN.key)
    assert(moved.state == "retry_wait" and moved.retry_at - os.time() >= 55, "retry time moved on")
    assert(timer_count() == 1)
    assert(account():dropIntent("progress", HAMELN.key)); app.sync:_armTimer()
    -- The same, when the `paused` read meets a 401 whose renewal is refused: the code stays
    -- AUTH_REQUIRED, so the next sign-in releases the intent at once.
    ctl{op = "status", method = "PUT", prefix = "/api/user/read-history/hameln", status = 429, retry_after = 2}
    assert(S:recordReading(HAMELN, "1"))
    pass_done()
    app.sync:resetNetworkSession()
    ctl{op = "expire_tokens"}; ctl{op = "revoke_refresh", user = "alice"}
    wait_until(function() return app.session:isExpired() end, 15, "timer pass meets the refused renewal")
    pass_done()
    local auth_wait = account():getIntent("progress", HAMELN.key)
    assert(auth_wait.state == "retry_wait" and auth_wait.last_error:find("AUTH_REQUIRED", 1, true), tostring(auth_wait.last_error))
    assert(call(function(cb) app.session:login("alice", "pw-a", cb) end))
    settled()
    assert(server().users.alice.history["hameln/100"] == "1" and #account():listOutbox() == 0, "released by sign-in")
    -- 5xx backs off one minute, then doubles.
    ctl{op = "status", method = "PUT", prefix = "/api/user/read-history/hameln", status = 503}
    local t5 = os.time()
    assert(S:recordReading(HAMELN, "3"))
    settled()
    waiting = account():getIntent("progress", HAMELN.key)
    assert(waiting.state == "retry_wait" and waiting.retry_at - t5 >= 59 and waiting.retry_at - t5 <= 62, "5xx backoff")
    assert(account():dropIntent("progress", HAMELN.key)); app.sync:_armTimer()
    assert(timer_count() == 0)
    print("PASS back-off: 429 Retry-After with one timer, 5xx one minute")

    -- 3i. Favorites: moved across folders, only the final folder counts; uncertain read back; removal.
    assert(call(function(cb) C:favorites({kind = "web", folder_id = "all"}, cb) end))
    ctl{op = "clear_log"}
    assert(S:setFavorite(HAMELN, "default"))
    assert(S:setFavorite(HAMELN, "fb"))
    assert(S:pendingFavorite(HAMELN).folder_id == "fb")
    settled()
    local favs = {}
    for _, r in ipairs(server().log) do
        if r.path:find("^/api/user/favored%-web/") and r.method ~= "GET" then favs[#favs + 1] = r.method .. " " .. r.path end
    end
    -- The first click may already be on the wire; the last request is always the final folder.
    assert(#favs >= 1 and #favs <= 2 and favs[#favs] == "PUT /api/user/favored-web/fb/hameln/100", table.concat(favs, "; "))
    assert(server().users.alice.fav_web["hameln/100"] == "fb" and #account():listOutbox() == 0, "final folder wins")
    assert(account():getCache(Catalog.cacheKey("favorites", {kind = "web", folder_id = "all"})) == nil, "favorites invalidated")
    ctl{op = "drop", method = "PUT", prefix = "/api/user/favored-wenku"}
    assert(S:setFavorite(WENKU, "default"))
    pass_done()
    assert(account():getIntent("favorite", WENKU.key).state == "uncertain")
    local fput = #requests("PUT", "/api/user/favored-wenku/default/" .. WENKU_ID)
    settled()
    assert(#requests("PUT", "/api/user/favored-wenku/default/" .. WENKU_ID) == fput and #account():listOutbox() == 0)
    assert(server().users.alice.fav_wenku[WENKU_ID] == "default")
    -- A read-back that fails with 503 keeps the read-back requirement through retry_wait.
    ctl{op = "drop", method = "DELETE", prefix = "/api/user/favored-wenku"}
    assert(S:setFavorite(WENKU, nil))
    pass_done()
    ctl{op = "status", method = "GET", prefix = "/api/wenku/" .. WENKU_ID, status = 503}
    settled()
    local rb = account():getIntent("favorite", WENKU.key)
    assert(rb.state == "retry_wait" and rb.readback == true, "read-back kept: " .. tostring(rb.state))
    assert(account():dropIntent("favorite", WENKU.key)); app.sync:_armTimer()
    assert(S:setFavorite(HAMELN, nil))
    settled()
    assert(server().users.alice.fav_web["hameln/100"] == nil)
    assert(requests("DELETE", "/api/user/favored-web/all/hameln/100")[1], "DELETE ignores the folder")
    assert(S:setFavorite(SYOSETU, "gone"))
    settled()
    local gone = account():getIntent("favorite", SYOSETU.key)
    assert(gone.state == "failed" and gone.last_error:find("FOLDER_MISSING", 1, true))
    assert(account():dropIntent("favorite", SYOSETU.key))
    print("PASS favorites: cross-folder move keeps the final folder, uncertain read back, DELETE, missing folder fails")

    -- 4. Four account states: caches and intents stay in their partition.
    local alice_detail = assert(call(function(cb) C:webDetail({provider_id = "hameln", novel_id = "100"}, cb) end))
    assert(alice_detail.detail.last_read_chapter_id ~= nil)
    bus:onNetworkDisconnected()
    assert(S:recordReading(HAMELN, "2"))
    assert(account():getIntent("progress", HAMELN.key).state == "pending")
    local alice_store = account()
    assert(app.session:logout())
    assert(app.session:accountKey() == "guest" and alice_store.retired, "previous account handle retired")
    local offline_guest, _, meta = call(function(cb) C:webDetail({provider_id = "hameln", novel_id = "100"}, cb) end)
    assert(offline_guest and meta.stale and offline_guest.detail.last_read_chapter_id == nil, "signed out offline: guest cache only")
    bus:onNetworkConnected()
    -- While B's sign-in is verified the worker holds B's token but the partition is A's: nothing runs.
    ctl{op = "delay", method = "GET", prefix = "/api/user/favored", seconds = 1.5}
    ctl{op = "clear_log"}
    local login_done, login_ok = false, nil
    app.session:login("bob", "pw-b", function(ok) login_done, login_ok = true, ok end)
    wait_until(function() return app.session:isVerifying() end, 10, "verification window")
    local _, blocked = call(function(cb) C:webList({}, cb) end)
    assert(blocked and blocked.code == "ACCOUNT_CHANGED", "no request while verifying")
    app.sync:flush()
    assert(not app.sync.running)
    wait_until(function() return login_done end, 15, "bob signed in")
    assert(login_ok)
    for _, r in ipairs(server().log) do
        assert(r.method == "GET" or r.path:find("^/api/v1/auth/"), "no write during or after B's sign-in: " .. r.method .. " " .. r.path)
    end
    assert(account():getCache(Catalog.cacheKey("web_detail", {provider_id = "hameln", novel_id = "100"})) == nil, "B has no A cache")
    assert(#app.search:history("web") == 0, "search history belongs to the account partition")
    local bob_detail = assert(call(function(cb) C:webDetail({provider_id = "hameln", novel_id = "100"}, cb) end))
    assert(bob_detail.detail.last_read_chapter_id == nil and bob_detail.detail.favored == nil)
    settled()
    for _, r in ipairs(requests("PUT", "/api/user/read-history/")) do assert(r.user ~= "bob", "A's intent never sent as B") end
    assert(server().users.bob.history["hameln/100"] == nil)
    assert(call(function(cb) app.session:login("alice", "pw-a", cb) end))
    settled()
    assert(server().users.alice.history["hameln/100"] == "2", "A's intent sent after A signs in again")
    -- Switching from A straight to B: A's waiting write is not sent with B's token during verification.
    bus:onNetworkDisconnected()
    assert(S:setFavorite(HAMELN, "fb"))
    bus:onNetworkConnected()
    ctl{op = "delay", method = "GET", prefix = "/api/user/favored", seconds = 1.5}
    ctl{op = "clear_log"}
    local switched = false
    app.session:login("bob", "pw-b", function(ok) switched = ok end)
    wait_until(function() return app.session:isVerifying() end, 10, "verification window A -> B")
    app.sync:flush(); app:onResume()
    assert(not app.sync.running, "no sync pass while verifying")
    wait_until(function() return switched end, 15, "A -> B")
    settled()
    for _, r in ipairs(server().log) do
        assert(r.method == "GET" or r.path:find("^/api/v1/auth/"), "A's write never sent around the switch: " .. r.method .. " " .. r.path)
    end
    assert(server().users.bob.fav_web["hameln/100"] == nil and server().users.alice.fav_web["hameln/100"] == nil)
    assert(call(function(cb) app.session:login("alice", "pw-a", cb) end))
    settled()
    assert(server().users.alice.fav_web["hameln/100"] == "fb", "A's write sent once A is back")
    -- A second sign-in while the first is verified: the worker returns to A, the failed attempt leaves A in place.
    ctl{op = "delay", method = "GET", prefix = "/api/user/favored", seconds = 1.5}
    local first_err
    app.session:login("bob", "pw-b", function(_, e) first_err = e end)
    wait_until(function() return app.session:isVerifying() end, 10, "first verification")
    local _, second = call(function(cb) app.session:login("bob", "wrong", cb) end)
    assert(second and second.code == "AUTH_REQUIRED" and not app.session:isVerifying())
    wait_until(function() return first_err ~= nil end, 15, "first sign-in abandoned")
    assert(first_err.code == "ACCOUNT_CHANGED" and app.session:accountKey() == alice_key)
    ctl{op = "clear_log"}
    assert(call(function(cb) C:folders(cb) end))
    assert(requests("GET", "/api/user/favored")[1].user == "alice", "worker holds A's token again")
    print("PASS isolation: guest, A, B and signed-out offline see only their partition; A's intents wait for A, also across a direct A -> B switch")

    results.requests = #server().log
    results.worker_epoch = bus:epoch()
    app:close()
end

local co = coroutine.create(scenario)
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
print("PASS sync: all Stage 3 native checks")
os.exit(0)
