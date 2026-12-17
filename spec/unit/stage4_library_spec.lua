-- Stage 4: account files (ARCHITECTURE 4.2, 4.3) on a real AccountDB through SqlStore: two revisions
-- per family, protected revisions archived instead of deleted, the prefetch budget and the profile
-- demotion, fragment placement by content, reading-checkpoint access time, publication generation.
local SqlStore = require("kovelia.core.infra.sql_store")
local AccountDB = require("kovelia.services.storage.account_db")
local Library = require("kovelia.services.library")
local lfs = require("lfs")

local tmp = (os.getenv("KOVELIA_TEST_TMP") or ".work/unit-native") .. "/stage4-lib-" .. os.time() .. "-" .. math.floor(os.clock() * 1e6)
local function mkdirs(path)
    local acc = path:sub(1, 1) == "/" and "" or "."
    for part in path:gmatch("[^/]+") do acc = acc .. "/" .. part; lfs.mkdir(acc) end
end
local function write(path, data) local f = assert(io.open(path, "wb")); f:write(data); f:close() end
local function exists(path) return lfs.attributes(path, "mode") == "file" end

local seq, now = 0, 1000
local function account()
    seq = seq + 1
    local root = tmp .. "/acc" .. seq
    mkdirs(root)
    local clock = function() return now end
    return SqlStore.new{root = root, methods = AccountDB.STORE_METHODS, generation_methods = AccountDB.GENERATION_METHODS,
        open = function() return AccountDB.open(root .. "/account.sqlite3", {account_key = "acct", clock = clock}) end}
end
local function staged(name, data)
    local path = tmp .. "/stage-" .. name
    write(path, data or string.rep(name, 100))
    return path
end
local function meta(family, profile, pinned)
    return {book_key = "web:hameln:1", kind = "volume", family_key = family, profile_key = profile or "p1", title = "t",
        chapters = {{chapter_id = "1", title = "一"}, {chapter_id = "2", title = "二"}}, pinned = pinned ~= false, format = "epub"}
end

return function(t)
    mkdirs(tmp)

    t.test("Library: a family keeps its newest two revisions; an older protected one is archived, not deleted", function()
        local store = account()
        local protected = {}
        local lib = Library.new{account = function() return store end, is_protected = function(p) return protected[p] end}
        local gen0 = store:publicationGen()
        now = 1001; local r1 = assert(lib:commitPublication(meta("v1"), staged("a1"), "sha-a1", 100))
        now = 1002; local r2 = assert(lib:commitPublication(meta("v1"), staged("a2"), "sha-a2", 100))
        assert(store:publicationGen() > gen0, "a commit changes the publication generation")
        now = 1003; local r3 = assert(lib:commitPublication(meta("v1"), staged("a3"), "sha-a3", 100))
        t.ok(not exists(r1.path) and store:getPublication(r1.pub_id) == nil, "oldest revision deleted")
        t.ok(exists(r2.path) and exists(r3.path))
        protected[r2.path] = true
        now = 1004; local r4 = assert(lib:commitPublication(meta("v1"), staged("a4"), "sha-a4", 100))
        local kept = store:getPublication(r2.pub_id)
        t.ok(kept and kept.archived and exists(r2.path), "protected revision archived, file kept")
        local readable = store:listPublications("web:hameln:1", "p1")
        t.eq(#readable, 2); t.eq(readable[1].pub_id, r4.pub_id); t.eq(readable[2].pub_id, r3.pub_id)
        -- Another family or profile is not counted against this one.
        assert(lib:commitPublication(meta("v2"), staged("b1"), "sha-b1", 100))
        assert(lib:commitPublication(meta("v1", "p2"), staged("c1"), "sha-c1", 100))
        t.ok(exists(r3.path) and exists(r4.path))
    end)

    t.test("Library: the same content is one file; a re-commit only renews it", function()
        local store = account()
        local lib = Library.new{account = function() return store end}
        local a = assert(lib:commitPublication(meta("v1"), staged("same", "X"), "sha-same", 1))
        local b = assert(lib:commitPublication(meta("v1"), staged("same2", "X"), "sha-same", 1))
        t.eq(a.pub_id, b.pub_id); t.eq(#store:listPublications("web:hameln:1", "p1"), 1)
        t.ok(not exists(tmp .. "/stage-same2"), "the duplicate staged file is dropped")
    end)

    t.test("Library: unpinned files share the prefetch budget, least recently read first; other profiles go first", function()
        local store = account()
        local lib = Library.new{account = function() return store end, prefetch_budget = 250}
        local function chapter(id, profile, at)
            now = at
            local m = {book_key = "web:hameln:1", kind = "chapter", family_key = id, profile_key = profile, title = id,
                chapters = {{chapter_id = id, title = id}}, pinned = false, format = "epub"}
            return assert(lib:commitPublication(m, staged(id .. profile, string.rep("x", 100)), "sha-" .. id .. profile, 100))
        end
        local c1 = chapter("1", "p1", 2001)
        local c2 = chapter("2", "p1", 2002)
        -- Reading chapter 1 renews it (the reading checkpoint transaction), so chapter 2 is older now.
        now = 2003
        assert(store:recordProgress({book_key = "web:hameln:1", kind = "web", provider_id = "hameln", novel_id = "1",
            chapter_id = "1", position = {pub_id = c1.pub_id}}))
        local c3 = chapter("3", "p1", 2004)
        t.ok(exists(c1.path) and not exists(c2.path) and exists(c3.path), "least recently read evicted")
        -- A pinned download is never part of the budget.
        now = 2005
        local pinned = assert(lib:commitPublication(meta("v9"), staged("pin", string.rep("p", 400)), "sha-pin", 400))
        t.ok(exists(pinned.path))
        -- After a profile change the other profile's prefetched files go first, however recent.
        now = 2006
        assert(store:demotePrefetch("p2"))
        local d1 = chapter("4", "p2", 2007)
        local d2 = chapter("5", "p2", 2008)
        t.ok(not exists(c1.path) and not exists(c3.path), "previous profile's prefetch evicted first")
        t.ok(exists(d1.path) and exists(d2.path))
    end)

    t.test("Library: fragments and illustrations are stored by content; a missing file is not offered", function()
        local store = account()
        local lib = Library.new{account = function() return store end}
        local x = staged("frag", "<p>正文</p>")
        local img = staged("img", "PNGDATA")
        local res = {xhtml_path = x, xhtml_sha256 = string.rep("a", 64), chapter_id = "7", profile_key = "p1",
            content_revision = "00000000-b", bytes = 11, title = "第七话", complete = true,
            assets = {{name = "images/abc.png", path = img, sha256 = string.rep("b", 64), media_type = "image/png",
                content_revision = "00000000-7", bytes = 7}}}
        local rec = assert(lib:commitFragment("web:hameln:1", res))
        t.ok(rec.path:find("/content/fragments/" .. string.rep("a", 64) .. ".xhtml", 1, true))
        t.ok(rec.assets[1].path:find("/content/assets/" .. string.rep("b", 64) .. ".png", 1, true))
        t.ok(lib:fragment("web:hameln:1", "7", "p1"))
        os.remove(rec.assets[1].path)
        t.eq(lib:fragment("web:hameln:1", "7", "p1"), nil)
    end)

    t.test("Library: a downloaded volume is preferred to a single-chapter file for the same chapter", function()
        local store = account()
        local lib = Library.new{account = function() return store end}
        now = 3001
        assert(lib:commitPublication({book_key = "web:hameln:1", kind = "chapter", family_key = "2", profile_key = "p1", title = "2",
            chapters = {{chapter_id = "2", title = "二"}}, pinned = false}, staged("single"), "sha-single", 10))
        now = 3002
        local vol = assert(lib:commitPublication(meta("v1"), staged("vol"), "sha-vol", 10))
        local pub, index = lib:findChapter("web:hameln:1", "2", "p1")
        t.eq(pub.pub_id, vol.pub_id); t.eq(index, 2)
        t.eq(lib:findChapter("web:hameln:1", "2", "p2"), nil, "another profile has no file")
    end)
end
