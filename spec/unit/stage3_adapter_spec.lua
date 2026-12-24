-- Stage 3: Novelia routes (docs/endpoints.md) and DTO models on the frozen fixtures.
local Routes = require("kovelia.adapters.novelia.routes")
local Models = require("kovelia.adapters.novelia.models")
local JsonFast = require("kovelia.core.infra.json_fast")
local Language = require("kovelia.domain.language")
local Toc = require("kovelia.domain.toc")
local DataSource = require("kovelia.ports.data_source")

local root = assert(arg[1])
local function fixture(name)
    local f = assert(io.open(root .. "/spec/fixtures/novelia/" .. name, "rb"))
    local s = f:read("*a"); f:close()
    return s
end

local function query(path)
    local out = {}
    for k, v in (path:match("%?(.*)$") or ""):gmatch("([^&=]+)=([^&]*)") do
        v = v:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
        if out[k] then
            if type(out[k]) ~= "table" then out[k] = {out[k]} end
            table.insert(out[k], v)
        else
            out[k] = v
        end
    end
    return out
end

local function b64url(s)
    local A = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    local out = {}
    for i = 1, #s, 3 do
        local a, b, c = s:byte(i, i + 2)
        local n = a * 65536 + (b or 0) * 256 + (c or 0)
        local chars = 2 + (b and 1 or 0) + (c and 1 or 0)
        for j = 1, chars do
            local idx = math.floor(n / 2 ^ (6 * (4 - j))) % 64
            out[#out + 1] = A:sub(idx + 1, idx + 1)
        end
    end
    return table.concat(out)
end

return function(t)
    local B = Routes.build

    t.test("Routes: web list defaults follow the site (sort by update, level 1, every provider, zero-based page)", function()
        local r = assert(B("web_list", {}))
        t.eq(r.method, "GET"); t.eq(r.path:match("^[^?]+"), "/api/novel")
        local q = query(r.path)
        t.eq(q.page, "0"); t.eq(q.pageSize, "20"); t.eq(q.sort, "0"); t.eq(q.level, "1"); t.eq(q.type, "0")
        t.eq(q.provider, "kakuyomu,syosetu,novelup,hameln,pixiv,alphapolis"); t.eq(q.query, nil)
        t.eq(query(assert(B("web_list", {query = "勇者", page = 2})).path).sort, "2")
        local empty = assert(B("web_list", {providers = {}}))
        t.ok(empty.empty_page); t.eq(empty.page_index, 0)
        local _, e = B("web_list", {page_size = 101}); t.eq(e.code, "INVALID_REQUEST")
        _, e = B("web_list", {page = -1}); t.eq(e.code, "INVALID_REQUEST")
    end)

    t.test("Routes: rank pages are one-based for syosetu only, kakuyomu has one page, other sources none", function()
        local r = assert(B("web_rank", {provider_id = "syosetu", type = "流派", genre = "恋爱：异世界", range = "每日", status = "全部", page = 0}))
        t.ok(r.anonymous); t.eq(r.path:match("^[^?]+"), "/api/novel/rank/syosetu")
        local q = query(r.path)
        t.eq(q.page, "1"); t.eq(q.type, "流派"); t.eq(q.genre, "恋爱：异世界"); t.eq(q.range, "每日")
        t.eq(query(assert(B("web_rank", {provider_id = "syosetu", range = "每日", status = "全部", page = 3})).path).page, "4")
        local k = assert(B("web_rank", {provider_id = "kakuyomu", range = "每日", status = "全部"}))
        t.eq(query(k.path).page, nil)
        t.ok(assert(B("web_rank", {provider_id = "kakuyomu", page = 1})).empty_page)
        t.ok(assert(B("web_rank", {provider_id = "hameln"})).empty_page)
    end)

    t.test("Routes: details, chapters, exist; syosetu ids lowercased; identifiers percent-encoded once", function()
        local r = assert(B("web_detail", {provider_id = "syosetu", novel_id = "N1234AB"}))
        t.eq(r.path, "/api/novel/syosetu/n1234ab"); t.eq(r.novel_id, "n1234ab")
        t.eq(assert(B("web_detail", {provider_id = "pixiv", novel_id = "a/b"})).path, "/api/novel/pixiv/a%2Fb")
        local c = assert(B("web_chapter", {provider_id = "hameln", novel_id = "1", chapter_id = "7"}))
        t.eq(c.path, "/api/novel/hameln/1/chapter/7"); t.ok(c.anonymous)
        local ex = assert(B("web_exist", {provider_id = "hameln", novel_id = "1"}))
        t.eq(ex.decode, "exist"); t.eq(ex.accept[1], 204)
        t.eq(assert(B("wenku_detail", {novel_id = "64a"})).path, "/api/wenku/64a")
        t.eq(assert(B("wenku_exist", {novel_id = "64a"})).path, "/api/wenku/64a/exist")
        local w = query(assert(B("wenku_list", {query = "x"})).path)
        t.eq(w.level, "0"); t.eq(w.pageSize, "24")
        local _, e = B("web_chapter", {provider_id = "hameln", novel_id = "1"}); t.eq(e.code, "INVALID_REQUEST")
    end)

    t.test("Routes: download filenames follow the site; wenku refuses ja, empty and baidu-only selections", function()
        local zh = assert(Language.effective({mode = "zh", translators = {"sakura", "gpt", "youdao", "baidu"}}, "web"))
        local r = assert(B("wenku_file", {novel_id = "64a", volume_id = "第一卷.epub", profile = zh}))
        t.eq(r.filename, "zh.Ysgy.第一卷.epub")
        local q = query(r.path)
        t.eq(q.mode, "zh"); t.eq(q.translationsMode, "priority"); t.eq(table.concat(q.translations, ","), "sakura,gpt,youdao")
        local web = assert(B("web_file", {provider_id = "hameln", novel_id = "1", title = "A/B:C", profile = zh}))
        t.eq(web.filename, "zh.Ysgyb.ABC.epub"); t.eq(query(web.path).type, "epub")
        local ja = assert(Language.effective({mode = "ja", translators = {"sakura"}}, "web"))
        t.eq(assert(B("web_file", {provider_id = "hameln", novel_id = "1", title = "T", profile = ja})).filename, "jp.T.epub")
        local _, e = B("wenku_file", {novel_id = "64a", volume_id = "v.epub", profile = ja}); t.eq(e.code, "INVALID_REQUEST")
        _, e = B("wenku_file", {novel_id = "64a", volume_id = "v.epub", profile = {protocol_mode = "zh", translators = {"baidu"}}})
        t.eq(e.code, "INVALID_REQUEST")
        _, e = B("wenku_file", {novel_id = "64a", volume_id = "v.pdf", profile = zh}); t.eq(e.code, "INVALID_REQUEST")
        t.ok(r.download)
    end)

    t.test("Routes: favorites need sort, PUT moves, DELETE ignores the folder; folder titles at most 20 characters", function()
        local l = assert(B("favored_web_list", {folder_id = "default"}))
        t.eq(l.path:match("^[^?]+"), "/api/user/favored-web/default"); t.eq(query(l.path).sort, "update")
        local _, e = B("favored_web_list", {folder_id = "default", sort = "visited"}); t.eq(e.code, "INVALID_REQUEST")
        t.eq(query(assert(B("favored_wenku_list", {folder_id = "all", sort = "create"})).path).sort, "create")
        local put = assert(B("favorite_put", {kind = "web", folder_id = "f2", provider_id = "hameln", novel_id = "9"}))
        t.eq(put.method, "PUT"); t.eq(put.path, "/api/user/favored-web/f2/hameln/9"); t.ok(put.write)
        local del = assert(B("favorite_delete", {kind = "wenku", novel_id = "64a"}))
        t.eq(del.method, "DELETE"); t.eq(del.path, "/api/user/favored-wenku/all/64a")
        local c = assert(B("folder_create", {kind = "web", title = string.rep("书", 20)}))
        t.eq(c.method, "POST"); t.eq(c.json_body.title, string.rep("书", 20))
        _, e = B("folder_create", {kind = "web", title = string.rep("书", 21)}); t.eq(e.message, "收藏夹标题至多为20个字符")
        _, e = B("folder_delete", {kind = "web", folder_id = "default"}); t.eq(e.message, "不可以删除默认收藏夹")
        t.eq(assert(B("folder_rename", {kind = "wenku", folder_id = "x", title = "新"})).method, "PUT")
    end)

    t.test("Routes: history body is the raw chapter id as text/plain; paused is its own resource", function()
        local r = assert(B("history_put", {provider_id = "hameln", novel_id = "9", chapter_id = "abc"}))
        t.eq(r.method, "PUT"); t.eq(r.body, "abc"); t.eq(r.headers["Content-Type"], "text/plain; charset=utf-8")
        t.eq(r.path, "/api/user/read-history/hameln/9")
        t.eq(assert(B("history_delete", {provider_id = "hameln", novel_id = "9"})).method, "DELETE")
        t.eq(assert(B("paused_get")).path, "/api/user/read-history/paused")
        t.eq(assert(B("paused_set", {paused = true})).method, "PUT")
        t.eq(assert(B("paused_set", {paused = false})).method, "DELETE")
        t.eq(query(assert(B("history_list", {page = 1})).path).pageSize, "30")
        t.eq(assert(B("history_clear")).method, "DELETE")
    end)

    t.test("Routes: auth and forum origins; forum pages are one-based", function()
        local l = assert(B("auth_login", {username = "u", password = "p"}))
        t.eq(l.origin, "auth"); t.eq(l.json_body.app, "n"); t.eq(l.decode, "text")
        local _, e = B("auth_login", {username = "u"}); t.eq(e.code, "CREDENTIALS_REQUIRED")
        local rf = assert(B("auth_refresh")); t.eq(rf.path, "/api/v1/auth/refresh?app=n"); t.eq(rf.body, "")
        local c = assert(B("comments", {kind = "web", provider_id = "hameln", novel_id = "9", page = 0, page_size = 5}))
        t.eq(c.origin, "forum"); t.eq(c.path:match("^[^?]+"), "/api/v1/external/comment/novel/web-hameln-9")
        t.eq(query(c.path).page, "1"); t.eq(query(c.path).page_size, "5")
        local reply = assert(B("comments", {kind = "wenku", novel_id = "64a", root_id = 12, page = 2}))
        t.eq(reply.path:match("^[^?]+"), "/api/v1/external/comment/novel/wenku-64a/12/reply"); t.eq(query(reply.path).page, "3")
        _, e = B("comments", {kind = "web", provider_id = "hameln", novel_id = "9", root_id = 0}); t.eq(e.code, "INVALID_REQUEST")
        _, e = B("nope", {}); t.eq(e.code, "INVALID_REQUEST")
    end)

    t.test("Models: list pages keep pageNumber as the page count and drop duplicate works", function()
        local web = assert(JsonFast.decode(fixture("web-list.json")))
        local page = Models.web_page(web, {page_index = 2})
        t.eq(page.page_index, 2); t.eq(page.page_count, web.pageNumber); t.ok(page.has_more)
        t.eq(#page.items, #web.items)
        local item = page.items[1]
        t.eq(item.kind, "web"); t.eq(item.provider_id, web.items[1].providerId); t.eq(item.favored, nil)
        t.ok(type(item.counts.sakura) == "number")
        web.items[#web.items + 1] = web.items[1]
        t.eq(#Models.web_page(web, {}).items, #page.items)
        local last = Models.web_page({items = {}, pageNumber = 0}, {page_index = 0})
        t.eq(last.has_more, false); t.eq(last.page_count, 0)
        local wk = Models.wenku_page(assert(JsonFast.decode(fixture("wenku-list.json"))), {})
        t.eq(wk.items[1].kind, "wenku")
        local ok, e = pcall(Models.web_page, {items = {{novelId = "1"}}, pageNumber = 1}, {})
        t.ok(not ok); t.eq(e.code, "INVALID_RESPONSE")
    end)

    t.test("Models: web detail keeps the toc for domain/toc and maps personal fields when present", function()
        local dto = assert(JsonFast.decode(fixture("web-detail.json")))
        local d = Models.web_detail(dto, {provider_id = "syosetu", novel_id = "n1"})
        t.eq(d.toc, dto.toc); t.eq(d.favored, nil); t.eq(d.last_read_chapter_id, nil)
        t.ok(#d.title_jp > 0); t.ok(d.counts.gpt ~= nil)
        local toc = Toc.normalize(d.toc, nil)
        t.ok(#toc.chapters > 600 and #toc.volumes > 1)
        dto.favored, dto.lastReadChapterId = "f1", "12"
        d = Models.web_detail(dto, {provider_id = "syosetu", novel_id = "n1"})
        t.eq(d.favored, "f1"); t.eq(d.last_read_chapter_id, "12")
        local wd = Models.wenku_detail(assert(JsonFast.decode(fixture("wenku-detail.json"))), {novel_id = "w1"})
        t.ok(#wd.volumes > 0 and wd.volumes[1].volume_id:match("%.epub$") ~= nil)
        local ch = Models.web_chapter(assert(JsonFast.decode(fixture("web-chapter.json"))))
        t.ok(#ch.paragraphs > 0 and ch.translations.sakura ~= nil)
    end)

    t.test("Models: folders, paused boolean, comments status texts, token claims", function()
        local f = Models.folders({favoredWeb = {{id = "default", title = "默认收藏夹"}}, favoredWenku = {}})
        t.eq(f.web[1].id, "default"); t.eq(#f.wenku, 0)
        t.eq(Models.paused(true).paused, true); t.eq(Models.paused(false).paused, false)
        t.ok(not pcall(Models.paused, {paused = true}))
        local c = Models.comments({total = 3, items = {
            {id = 1, content = "a", status = 0, authorUsername = "x", replyCount = 2},
            {id = 2, content = "b", status = 1}, {id = 3, content = "c", status = 0, authorBlocked = true}}},
            {page_index = 0, page_size = 2})
        t.eq(c.items[2].content, "该评论已隐藏"); t.eq(c.items[3].content, "[屏蔽]"); t.ok(c.has_more); t.eq(c.page_count, 2)
        c = Models.comments({total = 1, items = {{id = 1, content = "a", replyCount = 2, createdAt = "2026-12-23T17:16:46.873042Z",
            replies = {total = 2, items = {{id = 5, rootId = 1, content = "r", createdAt = "2024-02-29T00:00:00Z"},
                {id = 6, rootId = 1, content = "s", status = 2, createdAt = "1970-01-01T00:00:01Z"}}}}}}, {}).items[1]
        t.eq(c.created_at, 1798046206); t.eq(c.replies[1].created_at, 1709164800); t.eq(c.replies[2].created_at, 1)
        t.eq(c.replies[2].content, "该评论已删除"); t.ok(not pcall(Models.comments, {total = 1, items = {{id = 1, content = "a", replies = {items = {{}}}}}}, {}))
        for _, at in ipairs({"昨天", "2026-02-29T12:00:00Z", "2026-02-31T12:00:00Z", "2026-13-01T00:00:00Z", "2026-01-01T25:00:00Z",
            "2026-01-01T12:00:00..12Z", "2026-01-01T12:00:00.Z", "2026-01-01T12:00:00123Z", "2026-01-01T12:00:60Z", "2026-00-10T00:00:00Z", "2026-01-00T00:00:00Z", 5}) do
            t.eq(Models.comments({total = 1, items = {{id = 1, content = "a", createdAt = at}}}, {}).items[1].created_at, nil, tostring(at))
        end
        t.eq(Models.comments({total = 1, items = {{id = 1, content = "a", createdAt = "2000-02-29T00:00:00.5Z"}}}, {}).items[1].created_at, 951782400)
        local payload = assert(JsonFast.encode({uid = "abc123", exp = 4102444800, role = "member", iat = 1}))
        local token = b64url('{"alg":"HS256"}') .. "." .. b64url(payload) .. ".sig"
        local claims = assert(Models.claims(token, function(s) return (JsonFast.decode(s)) end))
        t.eq(claims.uid, "abc123"); t.eq(claims.exp, 4102444800)
        local tok = Models.token("  " .. token .. "\n", {decode_json = function(s) return (JsonFast.decode(s)) end})
        t.eq(tok.token, token)
        t.eq(Models.claims("not-a-token", function() end), nil)
    end)

    t.test("DataSource port: the Novelia source satisfies it; writes stay unavailable until verified", function()
        local Bus = require("kovelia.core.worker.bus")
        local Source = require("kovelia.adapters.novelia.data_source")
        local bus = Bus.new{plugin_root = root, staging_dir = (os.getenv("KOVELIA_TEST_TMP") or "/tmp") .. "/port-bus"}
        local default = DataSource.validate(Source.new{bus = bus})
        t.eq(default:sourceId(), "novelia")
        -- Both writes passed write-probe on a real account (docs/capabilities.json).
        t.ok(DataSource.canWrite(default, "progress_write")); t.ok(DataSource.canWrite(default, "favorite_write"))
        local plain = DataSource.validate(Source.new{bus = bus, capabilities = {favorite_write = "unverified"}})
        t.ok(DataSource.canWrite(plain, "progress_write")); t.eq(DataSource.canWrite(plain, "favorite_write"), false)
        t.ok(not pcall(DataSource.canWrite, default, "unknown_write"))
        bus:shutdown()
    end)
end
