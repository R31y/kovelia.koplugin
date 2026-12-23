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
        local lib = Library.new{is_protected = function(p) return protected[p] end}
        local gen0 = store:publicationGen()
        now = 1001; local r1 = assert(lib:commitPublication(store, meta("v1"), staged("a1"), "sha-a1", 100))
        now = 1002; local r2 = assert(lib:commitPublication(store, meta("v1"), staged("a2"), "sha-a2", 100))
        assert(store:publicationGen() > gen0, "a commit changes the publication generation")
        now = 1003; local r3 = assert(lib:commitPublication(store, meta("v1"), staged("a3"), "sha-a3", 100))
        t.ok(not exists(r1.path) and store:getPublication(r1.pub_id) == nil, "oldest revision deleted")
        t.ok(exists(r2.path) and exists(r3.path))
        protected[r2.path] = true
        now = 1004; local r4 = assert(lib:commitPublication(store, meta("v1"), staged("a4"), "sha-a4", 100))
        local kept = store:getPublication(r2.pub_id)
        t.ok(kept and kept.archived and exists(r2.path), "protected revision archived, file kept")
        local readable = store:listPublications("web:hameln:1", "p1")
        t.eq(#readable, 2); t.eq(readable[1].pub_id, r4.pub_id); t.eq(readable[2].pub_id, r3.pub_id)
        -- Another family or profile is not counted against this one.
        assert(lib:commitPublication(store, meta("v2"), staged("b1"), "sha-b1", 100))
        assert(lib:commitPublication(store, meta("v1", "p2"), staged("c1"), "sha-c1", 100))
        t.ok(exists(r3.path) and exists(r4.path))
    end)

    t.test("Work titles: missing names cannot overwrite publications or progress", function()
        local store, lib = account(), Library.new{}
        local m = meta("titles")
        local name = "作品 — 副题"
        m.work_title = name
        local pub = assert(lib:commitPublication(store, m, staged("t1", "X"), "sha-title", 1))
        local p = {book_key = pub.book_key, kind = "web", provider_id = "hameln", novel_id = "1", title = name}
        assert(store:recordProgress(p))
        for i, bad in ipairs({"", "　", "未命名作品", " 未命名作品 "}) do
            m.work_title, p.title = bad, bad
            local again = assert(lib:commitPublication(store, m, staged("repeat" .. i, "X"), "sha-title", 1))
            assert(again.work_title == name, "publication title overwritten")
            assert(store:recordProgress(p)); assert(store:getProgress(pub.book_key).title == name, "progress title overwritten")
        end
        assert(store:removePublication(pub.pub_id)); assert(store:restoreArchivedPublication(pub))
        local archived = store:getPublication(pub.pub_id)
        assert(archived.archived and archived.work_title == name)
        assert(store:removePublication(pub.pub_id)); pub.work_title = "未命名作品"
        assert(store:restoreArchivedPublication(pub)); t.eq(store:getPublication(pub.pub_id).work_title, nil)
    end)

    t.test("Library: the same content is one file; a re-commit only renews it", function()
        local store = account()
        local lib = Library.new{}
        local a = assert(lib:commitPublication(store, meta("v1"), staged("same", "X"), "sha-same", 1))
        local b = assert(lib:commitPublication(store, meta("v1"), staged("same2", "X"), "sha-same", 1))
        t.eq(a.pub_id, b.pub_id); t.eq(#store:listPublications("web:hameln:1", "p1"), 1)
        t.ok(not exists(tmp .. "/stage-same2"), "the duplicate staged file is dropped")
    end)

    t.test("Library: unpinned files share the prefetch budget, least recently read first; other profiles go first", function()
        local store = account()
        local lib = Library.new{prefetch_budget = 250}
        local function chapter(id, profile, at)
            now = at
            local m = {book_key = "web:hameln:1", kind = "chapter", family_key = id, profile_key = profile, title = id,
                chapters = {{chapter_id = id, title = id}}, pinned = false, format = "epub"}
            return assert(lib:commitPublication(store, m, staged(id .. profile, string.rep("x", 100)), "sha-" .. id .. profile, 100))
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
        local pinned = assert(lib:commitPublication(store, meta("v9"), staged("pin", string.rep("p", 400)), "sha-pin", 400))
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
        local lib = Library.new{}
        local x = staged("frag", "<p>正文</p>")
        local img = staged("img", "PNGDATA")
        local res = {xhtml_path = x, xhtml_sha256 = string.rep("a", 64), chapter_id = "7", profile_key = "p1",
            content_revision = "00000000-b", bytes = 11, title = "第七话", complete = true,
            assets = {{name = "images/abc.png", path = img, sha256 = string.rep("b", 64), media_type = "image/png",
                content_revision = "00000000-7", bytes = 7}}}
        local rec = assert(lib:commitFragment(store, "web:hameln:1", res))
        t.ok(rec.path:find("/content/fragments/" .. string.rep("a", 64) .. ".xhtml", 1, true))
        t.ok(rec.assets[1].path:find("/content/assets/" .. string.rep("b", 64) .. ".png", 1, true))
        t.ok(lib:fragment(store, "web:hameln:1", "7", "p1"))
        os.remove(rec.assets[1].path)
        t.eq(lib:fragment(store, "web:hameln:1", "7", "p1"), nil)
    end)

    t.test("Library: a failed re-commit of an existing file keeps the file", function()
        local store = account()
        local lib = Library.new{}
        local a = assert(lib:commitPublication(store, meta("v1"), staged("keep1", "K"), "sha-keep", 1))
        store:retire()
        local again, e = lib:commitPublication(store, meta("v1"), staged("keep2", "K"), "sha-keep", 1)
        t.eq(again, nil); t.ok(e ~= nil)
        t.ok(exists(a.path), "the committed file is still there")
    end)

    t.test("Library: evicted prefetch takes its fragments and unshared illustrations along", function()
        local store = account()
        local lib = Library.new{prefetch_budget = 150}
        local shared_img = staged("shared-img", "SHARED")
        local function frag(id, img_name, img_path)
            return assert(lib:commitFragment(store, "web:hameln:1", {xhtml_path = staged("fx" .. id, "<p>" .. id .. "</p>"),
                xhtml_sha256 = string.rep(id, 64):sub(1, 64), chapter_id = id, profile_key = "p1", content_revision = "r" .. id,
                bytes = 9, title = id, complete = true, assets = {{name = "images/" .. img_name .. ".png", path = img_path,
                sha256 = string.rep(img_name, 64):sub(1, 64), media_type = "image/png", content_revision = "c", bytes = 6}}}))
        end
        local f1 = frag("1", "s", shared_img)
        local f2 = frag("2", "s", staged("shared-img2", "SHARED"))
        local f3 = frag("3", "u", staged("own-img", "OWN"))
        local function chapter(id, at)
            now = at
            return assert(lib:commitPublication(store, {book_key = "web:hameln:1", kind = "chapter", family_key = id,
                profile_key = "p1", title = id, chapters = {{chapter_id = id, title = id}}, pinned = false},
                staged("pub" .. id, string.rep("x", 100)), "sha-pub" .. id, 100))
        end
        chapter("1", 4001)
        now = 4002
        assert(lib:commitPublication(store, {book_key = "web:hameln:1", kind = "volume", family_key = "v", profile_key = "p1",
            title = "v", chapters = {{chapter_id = "2", title = "2"}}, pinned = true}, staged("vol2", "V"), "sha-vol2", 1))
        chapter("3", 4003)
        t.eq(lib:fragment(store, "web:hameln:1", "1", "p1"), nil, "fragment of the evicted chapter removed")
        t.ok(not exists(f1.path))
        t.ok(exists(f2.assets[1].path), "an illustration still used by chapter 2 stays")
        t.ok(lib:fragment(store, "web:hameln:1", "2", "p1"), "a fragment of a pinned download stays")
        t.ok(lib:fragment(store, "web:hameln:1", "3", "p1") and exists(f3.assets[1].path))
    end)

    t.test("Library: revisions committed in the same second keep commit order (A, B, A again, C keeps A and C)", function()
        local store = account()
        local lib = Library.new{}
        now = 5000
        local ra = assert(lib:commitPublication(store, meta("same"), staged("sa", "A"), "sha-sa", 1))
        local rb = assert(lib:commitPublication(store, meta("same"), staged("sb", "B"), "sha-sb", 1))
        assert(lib:commitPublication(store, meta("same"), staged("sa2", "A"), "sha-sa", 1))
        local rc = assert(lib:commitPublication(store, meta("same"), staged("sc", "C"), "sha-sc", 1))
        t.ok(exists(ra.path) and exists(rc.path), "A and C kept")
        t.ok(not exists(rb.path) and store:getPublication(rb.pub_id) == nil, "B, the oldest by commit, retired")
    end)

    t.test("Library: a fragment no publication contains counts toward the prefetch budget and is collected first", function()
        local store = account()
        local lib = Library.new{prefetch_budget = 150}
        local orphan = assert(lib:commitFragment(store, "web:hameln:1", {xhtml_path = staged("orph", string.rep("o", 120)),
            xhtml_sha256 = string.rep("9", 64), chapter_id = "77", profile_key = "p1", content_revision = "r77", bytes = 120,
            title = "77", complete = true, assets = {}}))
        t.eq(lib:prefetchUsage(store), 120, "the orphan is counted")
        now = 7001
        local single = assert(lib:commitPublication(store, {book_key = "web:hameln:1", kind = "chapter", family_key = "8",
            profile_key = "p1", title = "8", chapters = {{chapter_id = "8", title = "8"}}, pinned = false},
            staged("one", string.rep("y", 100)), "sha-one", 100))
        t.ok(not exists(orphan.path) and lib:fragment(store, "web:hameln:1", "77", "p1") == nil, "the orphan went first")
        t.ok(exists(single.path), "the publication just added stays")
    end)

    t.test("Library: failed publication settles its orphan after release before evicting a valid publication", function()
        for _, failure in ipairs({"placement", "transaction"}) do
            local store, lib = account(), Library.new{prefetch_budget = 100}
            local a = assert(lib:commitPublication(store, meta("A", "p1", false), staged("A", string.rep("a", 80)), "sha-A", 80))
            local m = meta("B", "p1", false)
            m.chapters = {{chapter_id = "3", title = "B"}}
            local b = assert(lib:commitFragment(store, m.book_key, {xhtml_path = staged("B", string.rep("b", 40)),
                xhtml_sha256 = string.rep("b", 64), chapter_id = "3", profile_key = "p1", content_revision = "r3",
                bytes = 40, title = "B", complete = true, assets = {}}))
            local pins = lib:pinFiles(Library.filesOf(b))
            local path = tmp .. "/missing"
            if failure == "transaction" then
                path = staged("pubB")
                local c = require("lua-ljsqlite3/init").open(store.root .. "/account.sqlite3")
                local stmt = c:prepare("CREATE TRIGGER deny BEFORE INSERT ON publications BEGIN SELECT RAISE(ABORT, 'deny'); END")
                stmt:step(); stmt:close(); c:close()
            end
            local pub, e = lib:commitPublication(store, m, path, "sha-B", 10)
            t.ok(not pub and e and exists(b.path))
            lib:unpinFiles(pins)
            lib:evictPrefetch(store)
            t.ok(exists(a.path) and store:getPublication(a.pub_id), failure .. ": A survives the failed commit")
            t.ok(not exists(b.path) and not store:getFragment(m.book_key, "3", "p1"), "B's orphan went first")
            t.eq(lib:prefetchUsage(store), 80)
            t.eq(lib.budget_pending[store.root], nil)
        end
    end)

    t.test("Library: a fragment whose deletion fails keeps the content file it shares with a deleted one", function()
        local store = account()
        local lib = Library.new{}
        local function orphan(id)
            return assert(lib:commitFragment(store, "web:hameln:1", {xhtml_path = staged("shared" .. id, "<p>same</p>"),
                xhtml_sha256 = string.rep("5", 64), chapter_id = id, profile_key = "p1", content_revision = "r" .. id, bytes = 11,
                title = id, complete = true, assets = {}}))
        end
        local f1, f2 = orphan("s1"), orphan("s2")
        t.eq(f1.path, f2.path, "one content file for both")
        -- A real constraint: the second record cannot be deleted.
        local SQ3 = require("lua-ljsqlite3/init")
        local c = SQ3.open(store.root .. "/account.sqlite3")
        local stmt = c:prepare("CREATE TRIGGER kvl_keep_s2 BEFORE DELETE ON fragments WHEN OLD.chapter_id = 's2' "
            .. "BEGIN SELECT RAISE(ABORT, 'test: kept'); END")
        stmt:step(); stmt:close(); c:close()
        t.eq(lib:collectFragments(store), 1, "one record deleted")
        t.eq(lib:fragment(store, "web:hameln:1", "s1", "p1"), nil)
        t.ok(lib:fragment(store, "web:hameln:1", "s2", "p1") and exists(f2.path), "the remaining record keeps its file")
    end)

    t.test("Library: a failed retirement retried later never removes a revision committed again meanwhile", function()
        local store = account()
        local lib = Library.new{}
        local SQ3 = require("lua-ljsqlite3/init")
        local function on_db(sql)
            local c = SQ3.open(store.root .. "/account.sqlite3")
            local stmt = c:prepare(sql)
            stmt:step(); stmt:close(); c:close()
        end
        now = 9001; local a = assert(lib:commitPublication(store, meta("rc"), staged("rca", "AAAA"), "sha-rca", 4))
        now = 9002; local b = assert(lib:commitPublication(store, meta("rc"), staged("rcb", "BBBB"), "sha-rcb", 4))
        on_db("CREATE TRIGGER kvl_keep_a BEFORE DELETE ON publications WHEN OLD.pub_id = '" .. a.pub_id
            .. "' BEGIN SELECT RAISE(ABORT, 'test: kept'); END")
        now = 9003; assert(lib:commitPublication(store, meta("rc"), staged("rcc", "CCCC"), "sha-rcc", 4))
        t.ok(store:getPublication(a.pub_id) and #lib.retire_retry == 1, "A's retirement failed and waits")
        on_db("DROP TRIGGER kvl_keep_a")
        -- The same content again: A is the newest revision now; B is beyond the newest two.
        now = 9004; local a2 = assert(lib:commitPublication(store, meta("rc"), staged("rca2", "AAAA"), "sha-rca", 4))
        t.eq(a2.pub_id, a.pub_id)
        local kept = store:getPublication(a.pub_id)
        t.ok(kept and not kept.archived and exists(a.path), "A committed again stays readable with its file")
        t.ok(store:getPublication(b.pub_id) == nil and not exists(b.path), "B retired instead")
        t.eq(#lib.retire_retry, 0, "nothing left to retry")
    end)

    t.test("Library: getPublication and listPublications errors retain retirement responsibility", function()
        local store, lib = account(), Library.new{}
        local pub = assert(lib:commitPublication(store, meta("read"), staged("read"), "sha-read", 10))
        local c = require("lua-ljsqlite3/init").open(store.root .. "/account.sqlite3")
        local stmt = c:prepare("CREATE TRIGGER deny BEFORE DELETE ON publications BEGIN SELECT RAISE(ABORT, 'deny'); END")
        stmt:step(); stmt:close()
        assert(not lib:_retire(store, pub, "revision"))
        assert(not lib:_retire(store, pub, "revision"))
        t.eq(#lib.retire_retry, 1, "one retirement per publication")
        c:exec("DROP TRIGGER deny")
        for _, col in ipairs({"title", "seq"}) do
            c:exec("ALTER TABLE publications RENAME COLUMN " .. col .. " TO hidden")
            local stale, e = lib:_stillStale(store, lib.retire_retry[1])
            lib:_maintain(store)
            c:exec("ALTER TABLE publications RENAME COLUMN hidden TO " .. col)
            t.ok(e and stale == nil and #lib.retire_retry == 1, "unverified after missing " .. col)
            t.ok(exists(pub.path) and store:getPublication(pub.pub_id), "no destructive retry")
        end
        lib:_maintain(store)
        t.eq(#lib.retire_retry, 0)
        t.ok(exists(pub.path) and store:getPublication(pub.pub_id))
        c:close()
    end)

    t.test("Library: failed initial slice enumeration retries only the latest unheld family scope", function()
        local store, lib = account(), Library.new{}
        local job = {book_key = "web:hameln:1", spec = {kind = "volume", family_key = "vol", profile = {key = "p1"},
            chapter_ids = {"1", "2"}}}
        local a = assert(lib:commitPublication(store, meta("vol#2"), staged("enum2"), "sha-2", 10))
        local b = assert(lib:commitPublication(store, meta("vol#3"), staged("enum3"), "sha-3", 10))
        local c = require("lua-ljsqlite3/init").open(store.root .. "/account.sqlite3")
        c:exec("ALTER TABLE publications RENAME COLUMN seq TO hidden")
        local ok, e = lib:retireBeyond(store, job, 1)
        t.ok(not ok and e and #lib.retire_retry == 0)
        lib:_maintain(store)
        c:exec("ALTER TABLE publications RENAME COLUMN hidden TO seq"); c:close()
        local hold = lib:suspendBeyond(store, job)
        lib:_maintain(store)
        t.ok(exists(a.path) and exists(b.path), "enumeration waits for the run")
        local m = meta("vol#2")
        m.beyond = hold
        assert(lib:commitPublication(store, m, staged("enum2"), "sha-2", 10))
        lib:releaseBeyond(hold, false)
        lib:_maintain(store)
        t.ok(not exists(b.path) and not store:getPublication(b.pub_id), "retry retires the third slice")
        t.ok(exists(a.path) and store:getPublication(a.pub_id), "partial run restored the second slice")
        t.ok(not next(lib.beyond_retry))
    end)

    t.test("Library: a second slice restored with different content retains both revisions", function()
        local store, lib = account(), Library.new{}
        local m = meta("vol#2")
        local job = {book_key = m.book_key, spec = {kind = m.kind, family_key = "vol", profile = {key = "p1"}, chapter_ids = {"1", "2"}}}
        local a = assert(lib:commitPublication(store, m, staged("a"), "sha-a", 10))
        local c = require("lua-ljsqlite3/init").open(store.root .. "/account.sqlite3")
        local stmt = c:prepare("CREATE TRIGGER deny BEFORE DELETE ON publications BEGIN SELECT RAISE(ABORT, 'deny'); END")
        stmt:step(); stmt:close()
        assert(lib:commitPublication(store, meta("vol#1"), staged("one"), "sha-one", 10))
        assert(lib:retireBeyond(store, job, 1))
        t.eq(#lib.retire_retry, 1)
        local b = assert(lib:commitPublication(store, m, staged("b"), "sha-b", 10))
        assert(lib:retireBeyond(store, job, 2))
        c:exec("DROP TRIGGER deny"); c:close()
        lib:_maintain(store)
        t.eq(#lib.retire_retry, 0)
        t.ok(exists(a.path) and exists(b.path) and store:getPublication(a.pub_id) and store:getPublication(b.pub_id), "A and B stay")
    end)

    t.test("Library: a family hold keeps restored revisions until the run's slice count is applied", function()
        local store, lib = account(), Library.new{}
        local SQ3 = require("lua-ljsqlite3/init")
        local function on_db(sql)
            local c = SQ3.open(store.root .. "/account.sqlite3")
            local stmt = c:prepare(sql); stmt:step(); stmt:close(); c:close()
        end
        local job = {book_key = "web:hameln:1", spec = {kind = "volume", family_key = "vol", profile = {key = "p1"},
            chapter_ids = {"1", "2"}}}
        -- Slice 2 keeps two revisions (A and the older X); slice 1 is the earlier complete scope.
        now = 9301; local x = assert(lib:commitPublication(store, meta("vol#2"), staged("x", "XXXX"), "sha-x", 10))
        now = 9302; local a = assert(lib:commitPublication(store, meta("vol#2"), staged("a", "AAAA"), "sha-a", 10))
        now = 9303; assert(lib:commitPublication(store, meta("vol#1"), staged("one", "1111"), "sha-one", 10))
        on_db("CREATE TRIGGER deny BEFORE DELETE ON publications BEGIN SELECT RAISE(ABORT, 'deny'); END")
        assert(lib:retireBeyond(store, job, 1))
        t.eq(#lib.retire_retry, 2, "X and A wait")
        -- The fault clears before B is committed while the new run is still going.
        local hold = lib:suspendBeyond(store, job)
        on_db("DROP TRIGGER deny")
        now = 9304; local b = assert(lib:commitPublication(store, meta("vol#2"), staged("b", "BBBB"), "sha-b", 10))
        t.ok(exists(a.path) and store:getPublication(a.pub_id), "A survives B's commit under the old scope")
        t.ok(not store:getPublication(x.pub_id) and not exists(x.path), "the third, oldest revision is retired by the revision rule")
        assert(lib:retireBeyond(store, job, 2))
        lib:releaseBeyond(hold, true)
        lib:_maintain(store)
        local kept_a, kept_b = store:getPublication(a.pub_id), store:getPublication(b.pub_id)
        t.ok(kept_a and not kept_a.archived and exists(a.path), "A readable and unarchived")
        t.ok(kept_b and not kept_b.archived and exists(b.path), "B readable and unarchived")
        t.eq(#lib.retire_retry, 0, "the old beyond candidate was settled")
    end)

    t.test("Library: a family hold holds the old beyond candidate through the first new slice's commit", function()
        local store, lib = account(), Library.new{}
        local SQ3 = require("lua-ljsqlite3/init")
        local function on_db(sql)
            local c = SQ3.open(store.root .. "/account.sqlite3")
            local stmt = c:prepare(sql); stmt:step(); stmt:close(); c:close()
        end
        local job = {book_key = "web:hameln:1", spec = {kind = "volume", family_key = "vol", profile = {key = "p1"},
            chapter_ids = {"1", "2"}}}
        now = 9401; assert(lib:commitPublication(store, meta("vol#1"), staged("o1", "OLD1"), "sha-o1", 10))
        now = 9402; local a = assert(lib:commitPublication(store, meta("vol#2"), staged("a", "AAAA"), "sha-a", 10))
        on_db("CREATE TRIGGER deny BEFORE DELETE ON publications BEGIN SELECT RAISE(ABORT, 'deny'); END")
        assert(lib:retireBeyond(store, job, 1))
        t.eq(#lib.retire_retry, 1)
        -- Fault clears before the new run's slice 1 commits; the old scope would retire A right there.
        local hold = lib:suspendBeyond(store, job)
        on_db("DROP TRIGGER deny")
        now = 9403; local s1 = assert(lib:commitPublication(store, meta("vol#1"), staged("s1", "NEW1"), "sha-s1", 10))
        t.ok(exists(a.path) and store:getPublication(a.pub_id), "slice 1's commit does not retire A")
        now = 9404; local b = assert(lib:commitPublication(store, meta("vol#2"), staged("b", "BBBB"), "sha-b", 10))
        assert(lib:retireBeyond(store, job, 2))
        lib:releaseBeyond(hold, true)
        lib:_maintain(store)
        t.ok(exists(a.path) and exists(b.path) and exists(s1.path), "A, B and slice 1 stay on disk")
        t.eq(store:getPublication(a.pub_id).archived, false)
        t.eq(#lib.retire_retry, 0)
    end)

    t.test("Library: an unfinished run revokes beyond candidates for the slices it committed", function()
        local store, lib = account(), Library.new{}
        local SQ3 = require("lua-ljsqlite3/init")
        local function on_db(sql)
            local c = SQ3.open(store.root .. "/account.sqlite3")
            local stmt = c:prepare(sql); stmt:step(); stmt:close(); c:close()
        end
        local job = {book_key = "web:hameln:1", spec = {kind = "volume", family_key = "vol", profile = {key = "p1"},
            chapter_ids = {"1", "2", "3"}}}
        now = 9501; local a2 = assert(lib:commitPublication(store, meta("vol#2"), staged("a2", "A2"), "sha-a2", 10))
        now = 9502; local a3 = assert(lib:commitPublication(store, meta("vol#3"), staged("a3", "A3"), "sha-a3", 10))
        on_db("CREATE TRIGGER deny BEFORE DELETE ON publications BEGIN SELECT RAISE(ABORT, 'deny'); END")
        assert(lib:retireBeyond(store, job, 1))
        t.eq(#lib.retire_retry, 2)
        local hold = lib:suspendBeyond(store, job)
        on_db("DROP TRIGGER deny")
        -- The partial run commits slice 2 again with new content, then stops before slice 3.
        local m = meta("vol#2")
        m.beyond = hold
        on_db("CREATE TRIGGER abort_slice BEFORE INSERT ON publications BEGIN SELECT RAISE(ABORT, 'rollback'); END")
        local failed, err = lib:commitPublication(store, m, staged("b2", "B2"), "sha-b2", 10)
        t.ok(not failed and err and hold.max_slice == 0, "a rollback restores no slice")
        on_db("DROP TRIGGER abort_slice")
        lib:releaseBeyond(hold, false)
        t.eq(#lib.retire_retry, 2, "rollback keeps both old responsibilities")
        hold = lib:suspendBeyond(store, job)
        m.beyond = hold
        now = 9503; local b2 = assert(lib:commitPublication(store, m, staged("b2", "B2"), "sha-b2", 10))
        lib:releaseBeyond(hold, false)
        lib:_maintain(store)
        local kept_a2, kept_b2 = store:getPublication(a2.pub_id), store:getPublication(b2.pub_id)
        t.ok(kept_a2 and not kept_a2.archived and exists(a2.path), "the restored slice 2 revision stays")
        t.ok(kept_b2 and exists(b2.path))
        t.ok(not store:getPublication(a3.pub_id) and not exists(a3.path), "a slice the run never restored is still retired")
        t.eq(#lib.retire_retry, 0)
    end)

    t.test("Library: a held family leaves other families, profiles, kinds and accounts unaffected", function()
        local store, lib = account(), Library.new{}
        local store2 = account()
        local SQ3 = require("lua-ljsqlite3/init")
        local function deny(store_, sql)
            local c = SQ3.open(store_.root .. "/account.sqlite3")
            local stmt = c:prepare(sql); stmt:step(); stmt:close(); c:close()
        end
        local function scope(family, profile, kind)
            return {book_key = "web:hameln:1", kind = kind or "volume", profile_key = profile or "p1", family = family,
                count = 1, covered = {["1"] = true, ["2"] = true}}
        end
        local function range(family)
            local m = meta(family)
            m.kind = "range"
            return m
        end
        now = 9601; local held = assert(lib:commitPublication(store, meta("vol#2"), staged("h", "H"), "sha-h", 10))
        now = 9602; local family = assert(lib:commitPublication(store, meta("other#2"), staged("f", "F"), "sha-f", 10))
        now = 9603; local profile = assert(lib:commitPublication(store, meta("vol#2", "p2"), staged("p", "P"), "sha-p", 10))
        now = 9604; local kind = assert(lib:commitPublication(store, range("vol#2"), staged("k", "K"), "sha-k", 10))
        now = 9605; local account2 = assert(lib:commitPublication(store2, meta("vol#2"), staged("h2", "H2"), "sha-h2", 10))
        deny(store, "CREATE TRIGGER deny BEFORE DELETE ON publications BEGIN SELECT RAISE(ABORT, 'deny'); END")
        deny(store2, "CREATE TRIGGER deny2 BEFORE DELETE ON publications BEGIN SELECT RAISE(ABORT, 'deny2'); END")
        assert(not lib:_retire(store, held, "beyond", scope("vol")))
        assert(not lib:_retire(store, family, "beyond", scope("other")))
        assert(not lib:_retire(store, profile, "beyond", scope("vol", "p2")))
        assert(not lib:_retire(store, kind, "beyond", scope("vol", "p1", "range")))
        assert(not lib:_retire(store2, account2, "beyond", scope("vol")))
        t.eq(#lib.retire_retry, 5)
        local job = {book_key = "web:hameln:1", spec = {kind = "volume", family_key = "vol", profile = {key = "p1"},
            chapter_ids = {"1", "2"}}}
        local hold = lib:suspendBeyond(store, job)
        deny(store, "DROP TRIGGER deny")
        deny(store2, "DROP TRIGGER deny2")
        lib:_maintain(store)
        t.ok(store:getPublication(held.pub_id) and exists(held.path), "the held family's candidate waits")
        t.eq(#lib.retire_retry, 2, "the held candidate and the other account's wait")
        for _, pub in ipairs({family, profile, kind}) do
            t.ok(not store:getPublication(pub.pub_id) and not exists(pub.path), "other family, profile and kind retire")
        end
        lib:_maintain(store2)
        t.ok(not store2:getPublication(account2.pub_id) and not exists(account2.path), "another account's candidate retires")
        t.eq(#lib.retire_retry, 1)
        lib:releaseBeyond(hold, true)
        lib:_maintain(store)
        t.ok(not store:getPublication(held.pub_id) and not exists(held.path), "the held candidate retires once released")
        t.eq(#lib.retire_retry, 0)
    end)

    t.test("Library: a removal that failed is retried by a later instance of the same account's store", function()
        local root = tmp .. "/acc-same"
        mkdirs(root)
        local function open_store()
            return SqlStore.new{root = root, methods = AccountDB.STORE_METHODS, generation_methods = AccountDB.GENERATION_METHODS,
                open = function() return AccountDB.open(root .. "/account.sqlite3", {account_key = "acct", clock = function() return now end}) end}
        end
        local lib = Library.new{}
        local function retire_store()
            local store = open_store()
            now = 9101; local r1 = assert(lib:commitPublication(store, meta("same"), staged("s1"), "sha-s1", 100))
            now = 9102; assert(lib:commitPublication(store, meta("same"), staged("s2"), "sha-s2", 100))
            os.remove(r1.path); lfs.mkdir(r1.path); write(r1.path .. "/busy", "x")
            now = 9103; assert(lib:commitPublication(store, meta("same"), staged("s3"), "sha-s3", 100))
            t.ok(lfs.attributes(r1.path, "mode") == "directory", "left for later")
            os.remove(r1.path .. "/busy")
            store:retire()
            return r1
        end
        local r1 = retire_store()
        collectgarbage("collect")
        t.eq(lib.stores[root], nil, "retired stores can be collected")
        -- Signed out and in again: a new store instance of the same account.
        local again = open_store()
        now = 9104; assert(lib:commitPublication(again, meta("next"), staged("n1"), "sha-n1", 100))
        t.ok(lfs.attributes(r1.path, "mode") == nil, "removed through the new instance")
        again:retire()
    end)

    t.test("Library: a retired file that cannot be removed now is removed by the next maintenance", function()
        local store = account()
        local lib = Library.new{}
        now = 8001; local r1 = assert(lib:commitPublication(store, meta("left"), staged("l1"), "sha-l1", 100))
        now = 8002; assert(lib:commitPublication(store, meta("left"), staged("l2"), "sha-l2", 100))
        -- Something the removal cannot take now: a non-empty directory in the file's place.
        os.remove(r1.path)
        lfs.mkdir(r1.path)
        write(r1.path .. "/busy", "x")
        now = 8003; assert(lib:commitPublication(store, meta("left"), staged("l3"), "sha-l3", 100))
        t.ok(store:getPublication(r1.pub_id) == nil and lfs.attributes(r1.path, "mode") == "directory", "record gone, the path left")
        os.remove(r1.path .. "/busy")
        now = 8004; assert(lib:commitPublication(store, meta("other"), staged("o1"), "sha-o1", 100))
        t.ok(lfs.attributes(r1.path, "mode") == nil, "removed by the next maintenance")
    end)

    t.test("Library: a staged file on another filesystem is copied; a failed copy leaves no file or record", function()
        -- The staged file is on the test directory's filesystem, the account on tmpfs: rename fails
        -- (EXDEV) and the copy path runs.
        local shm = "/dev/shm/kovelia-xfs-" .. os.time() .. "-" .. seq
        if lfs.attributes("/dev/shm", "mode") ~= "directory" then return t.skip("no /dev/shm") end
        mkdirs(shm)
        local src_dev = lfs.attributes(tmp, "dev")
        local dst_dev = lfs.attributes(shm, "dev")
        t.ok(src_dev and dst_dev and src_dev ~= dst_dev,
            "source and destination live on distinct filesystems: " .. tostring(src_dev) .. " vs " .. tostring(dst_dev))
        local root = shm .. "/acc"
        mkdirs(root)
        local store = SqlStore.new{root = root, methods = AccountDB.STORE_METHODS, generation_methods = AccountDB.GENERATION_METHODS,
            open = function() return AccountDB.open(root .. "/account.sqlite3", {account_key = "acct"}) end}
        local lib = Library.new{}
        local function frag(id, sha)
            return {xhtml_path = staged("xfs" .. id, "<p>" .. id .. "</p>"), xhtml_sha256 = string.rep(sha, 64), chapter_id = id,
                profile_key = "p1", content_revision = "r" .. id, bytes = 9, title = id, complete = true, assets = {}}
        end
        local ok_rec = assert(lib:commitFragment(store, "web:hameln:1", frag("1", "1")), "copied across filesystems")
        t.ok(exists(ok_rec.path) and not exists(ok_rec.path .. ".part"))
        -- A destination the copy cannot write.
        os.execute("chmod 555 '" .. root .. "/content/fragments'")
        local bad_src = frag("2", "2")
        local rec, e = lib:commitFragment(store, "web:hameln:1", bad_src)
        os.execute("chmod 755 '" .. root .. "/content/fragments'")
        t.eq(rec, nil)
        t.eq(e and e.code, "DISK_FULL")
        t.ok(not exists(root .. "/content/fragments/" .. string.rep("2", 64) .. ".xhtml"), "no file")
        t.ok(not exists(root .. "/content/fragments/" .. string.rep("2", 64) .. ".xhtml.part"), "no partial copy")
        t.eq(lib:fragment(store, "web:hameln:1", "2", "p1"), nil, "no record")
        -- Final rename failure after bytes were written to .part: occupy destination as a directory.
        local dst3 = root .. "/content/fragments/" .. string.rep("3", 64) .. ".xhtml"
        lfs.mkdir(dst3)
        local rec3, e3 = lib:commitFragment(store, "web:hameln:1", frag("3", "3"))
        t.eq(rec3, nil)
        t.eq(e3 and e3.code, "DISK_FULL")
        t.ok(not exists(dst3 .. ".part"), "part file removed after final rename failure")
        t.eq(lib:fragment(store, "web:hameln:1", "3", "p1"), nil, "no record after rename failure")
        lfs.rmdir(dst3)
        t.ok(exists(ok_rec.path) and lib:fragment(store, "web:hameln:1", "1", "p1"), "the earlier fragment is intact")
        store:close()
        os.execute("rm -rf '" .. shm .. "'")
    end)

    t.test("Library: a replaced fragment's files stay while pinned and go with the last pin", function()
        local store = account()
        local lib = Library.new{}
        local function commit(text, sha, img_sha)
            return assert(lib:commitFragment(store, "web:hameln:1", {xhtml_path = staged("pin" .. sha, text),
                xhtml_sha256 = string.rep(sha, 64), chapter_id = "9", profile_key = "p1", content_revision = "r" .. sha, bytes = #text,
                title = "9", complete = img_sha ~= nil, assets = img_sha and {{name = "images/i.png", path = staged("pimg" .. img_sha, "PNG" .. img_sha),
                    sha256 = string.rep(img_sha, 64), media_type = "image/png", content_revision = "i", bytes = 4}} or {}}))
        end
        local old = commit("<p>旧</p>", "c", "d")
        for _, path in ipairs(Library.filesOf(old)) do lib.leftover[path] = {account = store.root} end
        lib:_maintain(store)
        t.ok(not next(lib.leftover), "references settle leftover files and assets")
        -- A pack manifest lists the old files.
        local pinned = lib:pinFiles(Library.filesOf(old))
        local new = commit("<p>新</p>", "e", "f")
        t.ok(new.path ~= old.path)
        t.ok(exists(old.path) and exists(old.assets[1].path), "pinned files of the replaced record stay")
        lib:unpinFiles(pinned)
        t.ok(not exists(old.path) and not exists(old.assets[1].path), "removed with the last pin")
        t.ok(exists(new.path) and exists(new.assets[1].path), "the current record's files stay")
        -- Two pins on one file: it stays until both are released.
        local again = commit("<p>再</p>", "a", nil)
        local p1, p2 = lib:pinFiles({again.path}), lib:pinFiles({again.path})
        commit("<p>再新</p>", "b", nil)
        lib:unpinFiles(p1)
        t.ok(exists(again.path), "one pin left")
        lib:unpinFiles(p2)
        t.ok(not exists(again.path), "gone with the second")
    end)

    t.test("Library: fragments of a running operation survive prefetch eviction; a failed query collects nothing", function()
        local store = account()
        local active = {}
        local lib = Library.new{prefetch_budget = 150, active = function() return active end}
        local function frag(id)
            return assert(lib:commitFragment(store, "web:hameln:1", {xhtml_path = staged("af" .. id, "<p>" .. id .. "</p>"),
                xhtml_sha256 = string.rep("a" .. id, 64):sub(1, 64), chapter_id = id, profile_key = "p1",
                content_revision = "r" .. id, bytes = 9, title = id, complete = true, assets = {}}))
        end
        -- Chapter 7 is fetched by a download that has not packed yet.
        local running = frag("7")
        active[Library.fragmentKey("web:hameln:1", "7", "p1")] = true
        local function chapter(id, at)
            now = at
            return assert(lib:commitPublication(store, {book_key = "web:hameln:1", kind = "chapter", family_key = id,
                profile_key = "p1", title = id, chapters = {{chapter_id = id, title = id}}, pinned = false},
                staged("ap" .. id, string.rep("x", 100)), "sha-ap" .. id, 100))
        end
        frag("8"); chapter("8", 6001)
        chapter("9", 6002)
        t.ok(exists(running.path) and lib:fragment(store, "web:hameln:1", "7", "p1"), "the running download's fragment stays")
        -- The operations' set cannot be told: nothing is collected.
        lib.active = function() return nil end
        t.eq(lib:collectFragments(store), nil)
        t.ok(exists(running.path))
        -- A store that fails every query collects nothing either.
        lib.active = function() return {} end
        store:retire()
        t.eq(lib:collectFragments(store), nil)
        t.ok(exists(running.path), "a failed query never reads as nothing used")
    end)

    t.test("Library: a downloaded volume is preferred to a single-chapter file for the same chapter", function()
        local store = account()
        local lib = Library.new{}
        now = 3001
        assert(lib:commitPublication(store, {book_key = "web:hameln:1", kind = "chapter", family_key = "2", profile_key = "p1", title = "2",
            chapters = {{chapter_id = "2", title = "二"}}, pinned = false}, staged("single"), "sha-single", 10))
        now = 3002
        local vol = assert(lib:commitPublication(store, meta("v1"), staged("vol"), "sha-vol", 10))
        local pub, index = lib:findChapter(store, "web:hameln:1", "2", "p1")
        t.eq(pub.pub_id, vol.pub_id); t.eq(index, 2)
        t.eq(lib:findChapter(store, "web:hameln:1", "2", "p2"), nil, "another profile has no file")
    end)
end
