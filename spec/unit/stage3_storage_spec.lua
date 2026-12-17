-- Stage 3: GlobalDB / AccountDB on the real SQLite, outbox state machine, crash and kill -9 recovery.
local Db = require("kovelia.core.infra.db")
local AccountDB = require("kovelia.services.storage.account_db")
local GlobalDB = require("kovelia.services.storage.global_db")
local Toc = require("kovelia.domain.toc")
local lfs = require("lfs")

local root = assert(arg[1])
local tmp = (os.getenv("KOVELIA_TEST_TMP") or ".work/unit-native") .. "/stage3-" .. os.time() .. "-" .. math.floor(os.clock() * 1e6)
local function mkdirs(path)
    local acc = path:sub(1, 1) == "/" and "" or "."
    for part in path:gmatch("[^/]+") do acc = acc .. "/" .. part; lfs.mkdir(acc) end
end

local seq = 0
local function fresh(key, clock)
    seq = seq + 1
    return assert(AccountDB.open(tmp .. "/acc" .. seq .. "/account.sqlite3", {account_key = key or "acct-a", clock = clock}))
end

local function count(db, sql, ...)
    return db.db:queryOne(sql, {...})[1]
end

return function(t)
    if not Db.available() then
        t.test("Stage 3 storage", function() t.skip("lua-ljsqlite3 unavailable", true) end)
        return
    end
    mkdirs(tmp)

    t.test("AccountDB: owner recorded on creation, another account's file refused; GlobalDB keeps typed preferences", function()
        local path = tmp .. "/owner/account.sqlite3"
        local a = assert(AccountDB.open(path, {account_key = "acct-a"}))
        t.eq(a:accountKey(), "acct-a"); a:close()
        local b, e = AccountDB.open(path, {account_key = "acct-b"})
        t.eq(b, nil); t.eq(e.code, "ACCOUNT_MISMATCH")
        local g = assert(GlobalDB.open(tmp .. "/global.sqlite3"))
        assert(g:setPref("flag", false)); assert(g:setPref("lang", {mode = "zh_ja", translators = {"gpt"}}))
        t.eq(g:getPref("flag", true), false); t.eq(g:getPref("lang").translators[1], "gpt")
        t.eq(g:getPref("missing", "d"), "d")
        assert(g:setPref("flag", nil)); t.eq(g:getPref("flag", "gone"), "gone")
        g:close()
        local wrong, we = AccountDB.open(tmp .. "/global.sqlite3", {account_key = "acct-a"})
        t.eq(wrong, nil); t.ok(we.code == "DB_CORRUPT" or we.code == "ACCOUNT_MISMATCH")
    end)

    t.test("AccountDB: cache invalidation by kind, work and key; grouping state outlives the cache", function()
        local db = fresh()
        assert(db:putCache("web_detail:a", "detail", "book-a", {favored = "f1"}, 100))
        assert(db:putCache("favorites:1", "favorites", nil, {items = {}}, 100))
        assert(db:putCache("history:0", "history", nil, {items = {1}}, 100))
        assert(db:putCache("web_list:1", "list", nil, {items = {2}}, 100))
        t.eq(db:getCache("web_detail:a").value.favored, "f1"); t.eq(db:getCache("web_detail:a").fetched_at, 100)
        local toc = Toc.normalize({{titleJp = "一", chapterId = "1"}, {titleJp = "二", chapterId = "2"}}, nil)
        assert(db:putTocState("book-a", toc.state))
        assert(db:invalidateCache{kinds = {"favorites"}, book_key = "book-a", keys = {"history:0"}})
        t.eq(db:getCache("web_detail:a"), nil); t.eq(db:getCache("favorites:1"), nil); t.eq(db:getCache("history:0"), nil)
        t.ok(db:getCache("web_list:1") ~= nil)
        assert(db:clearCache())
        t.eq(db:cacheStats().entries, 0)
        t.eq(db:getTocState("book-a").volumes[1].key, toc.state.volumes[1].key)
        db:close()
    end)

    t.test("Outbox: one row per target, newer intents supersede, receipts settle only their own intent", function()
        local now = 1000
        local db = fresh("acct-a", function() return now end)
        local res = assert(db:recordProgress({book_key = "b", kind = "web", provider_id = "hameln", novel_id = "1",
            chapter_id = "c1", position = {x = 1}}, {provider_id = "hameln", novel_id = "1", chapter_id = "c1"}))
        local first = res.intent_id
        t.eq(db:getProgress("b").local_seq, 1); t.eq(db:getProgress("b").position.x, 1)
        local second = assert(db:recordProgress({book_key = "b", kind = "web", provider_id = "hameln", novel_id = "1",
            chapter_id = "c2"}, {provider_id = "hameln", novel_id = "1", chapter_id = "c2"})).intent_id
        t.ok(second > first); t.eq(db:getProgress("b").local_seq, 2)
        t.eq(#db:listOutbox(), 1); t.eq(db:getIntent("progress", "b").payload.chapter_id, "c2")
        -- Sending c2; meanwhile c3 is read. c2's receipt must not settle c3, and c3 waits for c2's request.
        t.ok(db:markInFlight("progress", "b", second))
        t.ok(not db:markInFlight("progress", "b", second))
        local third = assert(db:enqueueIntent("progress", "b", {provider_id = "hameln", novel_id = "1", chapter_id = "c3"}))
        t.eq(#db:dueIntents(now), 0)
        t.eq(db:settleIntent("progress", "b", second, {state = "done"}, {baseline = {book_key = "b", chapter = "c2"}}), "stale")
        t.eq(db:getSyncState("b"), nil)
        local due = db:dueIntents(now)
        t.eq(#due, 1); t.eq(due[1].intent_id, third); t.eq(due[1].state, "pending")
        t.ok(db:markInFlight("progress", "b", third))
        t.eq(db:settleIntent("progress", "b", third, {state = "done"}, {baseline = {book_key = "b", chapter = "c3"},
            invalidate = {keys = {"history:0"}}}), "applied")
        t.eq(#db:listOutbox(), 0); t.eq(db:getSyncState("b").baseline_chapter, "c3")
        db:close()
    end)

    t.test("Outbox: retry_wait becomes due at retry_at; conflict and failed never resend; one earliest retry", function()
        local now = 1000
        local db = fresh("acct-a", function() return now end)
        local a = assert(db:enqueueIntent("favorite", "w1", {kind = "wenku", novel_id = "1", folder_id = "f"}))
        local b = assert(db:enqueueIntent("progress", "p1", {chapter_id = "x"}))
        local c = assert(db:enqueueIntent("progress", "p2", {chapter_id = "y"}))
        for _, row in ipairs({{"favorite", "w1", a}, {"progress", "p1", b}, {"progress", "p2", c}}) do
            t.ok(db:markInFlight(row[1], row[2], row[3]))
        end
        db:settleIntent("favorite", "w1", a, {state = "retry_wait", retry_at = 1120, error = {code = "RATE_LIMITED"}})
        db:settleIntent("progress", "p1", b, {state = "conflict"}, {conflict = {book_key = "p1", site_chapter = "s", local_chapter = "x"}})
        db:settleIntent("progress", "p2", c, {state = "failed", error = {code = "HTTP_ERROR"}})
        t.eq(#db:dueIntents(now), 0); t.eq(db:nextRetryAt(), 1120)
        now = 1120
        t.eq(#db:dueIntents(now), 1)
        t.eq(db:getSyncState("p1").conflict.site_chapter, "s"); t.eq(#db:listConflicts(), 1)
        assert(db:setBaseline("p1", "s"))
        t.eq(db:getSyncState("p1").conflict, nil); t.eq(db:getSyncState("p1").baseline_chapter, "s")
        t.eq(db:getIntent("progress", "p2").last_error ~= nil, true)
        assert(db:dropIntent("progress", "p1"))
        t.eq(db:getIntent("progress", "p1"), nil)
        db:close()
    end)

    t.test("Crash: an intent left in flight comes back uncertain after reopening", function()
        local path = tmp .. "/crash/account.sqlite3"
        local db = assert(AccountDB.open(path, {account_key = "acct-a"}))
        local id = assert(db:enqueueIntent("favorite", "w", {kind = "wenku", novel_id = "1", folder_id = "f"}))
        t.ok(db:markInFlight("favorite", "w", id))
        local newer = assert(db:enqueueIntent("progress", "p", {chapter_id = "1"}))
        t.ok(db:markInFlight("progress", "p", newer))
        assert(db:enqueueIntent("progress", "p", {chapter_id = "2"}))
        db:close()
        db = assert(AccountDB.open(path, {account_key = "acct-a"}))
        assert(db:recoverInFlight())
        t.eq(db:getIntent("favorite", "w").state, "uncertain"); t.eq(db:getIntent("favorite", "w").sent_intent, nil)
        t.eq(db:getIntent("favorite", "w").readback, true)
        t.eq(db:getIntent("progress", "p").state, "pending"); t.eq(db:getIntent("progress", "p").sent_intent, nil)
        t.eq(#db:dueIntents(os.time()), 2)
        -- The read-back requirement survives a failed read-back that sends the intent to retry_wait.
        t.ok(db:markInFlight("favorite", "w", id))
        db:settleIntent("favorite", "w", id, {state = "retry_wait", retry_at = os.time() + 60, error = {code = "SERVER_ERROR"}})
        t.eq(db:getIntent("favorite", "w").readback, true)
        db:close()
    end)

    t.test("kill -9 inside a transaction leaves nothing of it; after commit everything survives (synchronous=FULL)", function()
        local child = tmp .. "/child.lua"
        local f = assert(io.open(child, "wb"))
        f:write([[
local root, path, mode = arg[1], arg[2], arg[3]
pcall(require, "setupkoenv")
package.path = root .. "/?.lua;" .. package.path
if not pcall(require, "lfs") then package.loaded.lfs = require("libs/libkoreader-lfs") end
local ffi = require("ffi")
pcall(ffi.cdef, "int kill(int pid, int sig);")
local PosixIpc = require("kovelia.core.worker.posix_ipc")
local AccountDB = require("kovelia.services.storage.account_db")
local db = assert(AccountDB.open(path, {account_key = "acct-k"}))
local function die()
    local marker = assert(io.open(path .. ".killed", "wb")); marker:write(mode); marker:close()
    ffi.C.kill(PosixIpc.getpid(), 9)
    os.exit(0)
end
if mode == "inside" then
    db.db:transaction(function()
        for i = 1, 50 do
            assert(db:recordProgress({book_key = "b" .. i, kind = "web", provider_id = "p", novel_id = tostring(i),
                chapter_id = "c"}, {chapter_id = "c"}))
        end
        die()
    end)
else
    for i = 1, 50 do
        assert(db:recordProgress({book_key = "b" .. i, kind = "web", provider_id = "p", novel_id = tostring(i),
            chapter_id = "c"}, {chapter_id = "c"}))
    end
    die()
end
]])
        f:close()
        local luajit = lfs.attributes("./luajit") and "./luajit" or "luajit"
        -- The child must die by SIGKILL at the marked point: the shell reports 128 + 9.
        local function run(path, mode)
            local status_file = path .. ".status"
            os.execute(string.format("sh -c '%s \"$@\" >/dev/null 2>&1; echo $? > %s' sh %q %q %q %q", luajit, status_file,
                child, root, path, mode))
            local sf = assert(io.open(status_file, "rb")); local status = sf:read("*a"):match("%d+"); sf:close()
            t.eq(status, "137")
            local mf = assert(io.open(path .. ".killed", "rb"), "child reached the kill point"); t.eq(mf:read("*a"), mode); mf:close()
        end
        local inside = tmp .. "/kill-inside/account.sqlite3"
        assert(AccountDB.open(inside, {account_key = "acct-k"})):close()
        run(inside, "inside")
        local db = assert(AccountDB.open(inside, {account_key = "acct-k"}))
        assert(db:integrityCheck())
        t.eq(count(db, "SELECT COUNT(*) FROM progress;"), 0); t.eq(count(db, "SELECT COUNT(*) FROM sync_outbox;"), 0)
        db:close()
        local after = tmp .. "/kill-after/account.sqlite3"
        assert(AccountDB.open(after, {account_key = "acct-k"})):close()
        run(after, "after")
        db = assert(AccountDB.open(after, {account_key = "acct-k"}))
        assert(db:integrityCheck())
        t.eq(count(db, "SELECT COUNT(*) FROM progress;"), 50); t.eq(count(db, "SELECT COUNT(*) FROM sync_outbox;"), 50)
        t.eq(count(db, "SELECT COUNT(DISTINCT intent_id) FROM sync_outbox;"), 50)
        db:close()
    end)

    t.test("Search history keeps the newest entries per kind", function()
        local now = 0
        local db = fresh("acct-a", function() now = now + 1; return now end)
        for i = 1, 5 do assert(db:addSearchHistory("web", "q" .. i, 3)) end
        assert(db:addSearchHistory("web", "q2", 3))
        local h = db:getSearchHistory("web")
        t.eq(#h, 3); t.eq(h[1], "q2"); t.eq(h[2], "q5")
        t.eq(#db:getSearchHistory("wenku"), 0)
        db:close()
    end)
end
