local Db = require("kovelia.core.infra.db")
local Epub = require("kovelia.core.infra.epub_writer")
local Config = require("kovelia.core.config")
local lfs = require("lfs")

local tmp = (os.getenv("KOVELIA_TEST_TMP") or ".work/unit-native") .. "/" .. os.time() .. "-" .. math.floor(os.clock() * 1e6)
local function mkdirs(path)
    local acc = path:sub(1, 1) == "/" and "" or "."
    for part in path:gmatch("[^/]+") do acc = acc .. "/" .. part; lfs.mkdir(acc) end
end
local function slurp(path)
    local f = assert(io.open(path, "rb")); local data = f:read("*a"); f:close(); return data
end

return function(t)
    mkdirs(tmp)

    t.test("Config names are Kovelia-specific and the DB application ids are the KVLG/KVLA fourcc", function()
        t.eq(Config.db_global_app_id, 0x4B564C47); t.eq(Config.db_account_app_id, 0x4B564C41)
        t.eq(Config.plugin_dir, "kovelia.koplugin"); t.eq(Config.ffi_prefix, "kvl_")
        for _, v in pairs(Config) do
            if type(v) == "string" then t.ok(not v:lower():find("esj"), "ESJ name leaked: " .. v) end
        end
    end)

    t.test("Db: identity and version gates, nested savepoints roll back only their own work", function()
        if not Db.available() then t.skip("lua-ljsqlite3 unavailable", true) end
        local path = tmp .. "/account.sqlite3"
        local db = assert(Db.open(path, {application_id = Config.db_account_app_id, expected_version = 1}))
        t.ok(db:isInitiallyEmpty())
        assert(db:transaction(function(d)
            d:execRaw("CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT);")
            d:setSchemaMeta(Config.db_account_app_id, 1)
            return true
        end))
        t.eq(db:applicationId(), Config.db_account_app_id); t.eq(db:userVersion(), 1)
        t.ok(db.journal_mode == "wal" or db.journal_mode == "truncate")
        local ok, e = db:transaction(function(d)
            assert(d:run("INSERT INTO kv VALUES (?, ?);", "kept", "1"))
            local inner_ok, inner_e = d:transaction(function(d2)
                assert(d2:run("INSERT INTO kv VALUES (?, ?);", "dropped", "2"))
                return nil, {code = "ABORT_INNER"}
            end)
            t.eq(inner_ok, nil); t.eq(inner_e.code, "ABORT_INNER")
            return true
        end)
        t.ok(ok, e and e.message)
        local function count(key)
            return db:queryOne("SELECT COUNT(*) FROM kv WHERE k = ?;", {key}, function(row) return tonumber(row[1]) end)
        end
        t.eq(count("kept"), 1); t.eq(count("dropped"), 0)
        db:close()
        local foreign, fe = Db.open(path, {application_id = Config.db_global_app_id, expected_version = 1})
        t.eq(foreign, nil); t.eq(fe.code, "DB_CORRUPT"); t.ok(fe.message:find("Kovelia", 1, true))
        local newer, ne = Db.open(path, {application_id = Config.db_account_app_id, expected_version = 2})
        t.eq(newer, nil); t.eq(ne.code, "SCHEMA_UNSUPPORTED")
    end)

    t.test("EPUB writer takes language and source from the caller and uses Kovelia identifiers", function()
        local base = {title = "合成作品", book_id = "web-syosetu-n1", revision = "r1", source_url = "https://n.novelia.cc/novel/syosetu/n1",
            chapters = {{chapter_key = "1", title = "第一話", xhtml = "<p>本文</p>"}, {chapter_key = "2", title = "第二話", xhtml = "<p>続き</p>"}}}
        local missing = {}
        for k, v in pairs(base) do missing[k] = v end
        missing.path = tmp .. "/missing.epub"
        local none, e = Epub.build(missing)
        t.eq(none, nil); t.eq(e.code, "INVALID_PUBLICATION")
        local ja = {language = "ja", path = tmp .. "/ja.epub"}
        for k, v in pairs(base) do ja[k] = v end
        local built = assert(Epub.build(ja))
        t.eq(built.chapter_to_spine["2"], 2)
        -- Entries are stored, so the metadata is readable straight from the archive bytes.
        local bytes = slurp(ja.path)
        t.ok(bytes:sub(1, 2) == "PK" and bytes:find("mimetypeapplication/epub+zip", 1, true))
        t.ok(bytes:find("<dc:language>ja</dc:language>", 1, true))
        t.ok(bytes:find('xml:lang="ja" lang="ja"', 1, true))
        t.ok(bytes:find("urn:kovelia:web-syosetu-n1:r1", 1, true))
        t.ok(bytes:find('id="kvl-chapter-2"', 1, true) and bytes:find('#kvl-chapter-1"', 1, true))
        t.ok(bytes:find("<dc:source>https://n.novelia.cc/novel/syosetu/n1</dc:source>", 1, true))
        t.ok(not bytes:lower():find("esj", 1, true))
        local exists, ee = Epub.build(ja)
        t.eq(exists, nil); t.eq(ee.code, "PUBLICATION_EXISTS")
    end)
end
