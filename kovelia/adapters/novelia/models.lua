-- Novelia DTO -> Kovelia records. Runs in the worker right after decoding, so the parent receives
-- only these trimmed records. Upstream omits null fields (explicitNulls = false): a missing key is nil.
-- The web detail keeps the decoded `toc` entries as they are ({titleJp, titleZh, chapterId, createAt});
-- domain/toc.lua consumes that shape, and passing it through avoids a second copy of 600+ entries.
local Identity = require("kovelia.domain.identity")
local Volume = require("kovelia.domain.volume")
local Errors = require("kovelia.core.domain.errors")

local Models = {}

local function text(value)
    return type(value) == "string" and value ~= "" and value or nil
end

local function num(value)
    return type(value) == "number" and value or nil
end

local function strings(raw)
    local out = {}
    if type(raw) ~= "table" then return out end
    for _, item in ipairs(raw) do
        local v = type(item) == "table" and item.name or item
        if type(v) == "string" and v ~= "" then out[#out + 1] = v end
    end
    return out
end

local function counts(dto)
    return {jp = num(dto.jp), baidu = num(dto.baidu), youdao = num(dto.youdao), gpt = num(dto.gpt),
        sakura = num(dto.sakura)}
end

local function bad(message)
    error(Errors.new("INVALID_RESPONSE", message), 0)
end

function Models.web_item(dto)
    if type(dto) ~= "table" or not Identity.validId(dto.providerId) or not Identity.validId(dto.novelId) then
        bad("作品身份缺失")
    end
    return {kind = "web", provider_id = dto.providerId, novel_id = dto.novelId,
        title_jp = text(dto.titleJp) or "", title_zh = text(dto.titleZh), type = text(dto.type),
        attentions = strings(dto.attentions), keywords = strings(dto.keywords), extra = text(dto.extra),
        favored = text(dto.favored), last_read_at = num(dto.lastReadAt), total = num(dto.total),
        counts = counts(dto), updated_at = num(dto.updateAt)}
end

function Models.wenku_item(dto)
    if type(dto) ~= "table" or not Identity.validId(dto.id) then bad("文库作品身份缺失") end
    return {kind = "wenku", novel_id = dto.id, title_jp = text(dto.title) or "", title_zh = text(dto.titleZh),
        cover = text(dto.cover), favored = text(dto.favored)}
end

-- pageNumber is the total page count (0 for an empty result), not the current page.
local function page(dto, ctx, item)
    if type(dto) ~= "table" or type(dto.items) ~= "table" or type(dto.pageNumber) ~= "number"
        or dto.pageNumber < 0 or dto.pageNumber ~= math.floor(dto.pageNumber) then
        bad("列表数据格式有误")
    end
    local index = ctx.page_index or 0
    local items, seen = {}, {}
    for _, raw in ipairs(dto.items) do
        local it = item(raw)
        local key = it.kind .. "\0" .. (it.provider_id or "") .. "\0" .. it.novel_id
        if not seen[key] then
            seen[key] = true
            items[#items + 1] = it
        end
    end
    -- syosetu rank pages are one-based upstream; the route already shifted the index.
    return {items = items, page_index = index, page_count = dto.pageNumber,
        has_more = #items > 0 and index + 1 < dto.pageNumber}
end

function Models.web_page(dto, ctx) return page(dto, ctx, Models.web_item) end
function Models.wenku_page(dto, ctx) return page(dto, ctx, Models.wenku_item) end

function Models.empty_page(ctx)
    return {items = {}, page_index = ctx.page_index or 0, page_count = 0, has_more = false}
end

local function authors(raw)
    local out = {}
    if type(raw) ~= "table" then return out end
    for _, a in ipairs(raw) do
        if type(a) == "string" and a ~= "" then
            out[#out + 1] = {name = a}
        elseif type(a) == "table" and text(a.name) then
            out[#out + 1] = {name = a.name, link = text(a.link)}
        end
    end
    return out
end

function Models.web_points(dto)
    if type(dto) ~= "table" then bad("网络小说数据格式有误") end
    return {points = num(dto.points)}
end

function Models.web_detail(dto, ctx)
    if type(dto) ~= "table" or type(dto.toc) ~= "table" then bad("网络小说目录格式有误") end
    local last = dto.lastReadChapterId
    return {kind = "web", provider_id = ctx.provider_id, novel_id = ctx.novel_id, wenku_id = text(dto.wenkuId),
        title_jp = text(dto.titleJp) or "", title_zh = text(dto.titleZh), authors = authors(dto.authors),
        type = text(dto.type), attentions = strings(dto.attentions), keywords = strings(dto.keywords),
        points = num(dto.points), total_characters = num(dto.totalCharacters),
        intro_jp = text(dto.introductionJp) or "", intro_zh = text(dto.introductionZh),
        toc = dto.toc, visited = num(dto.visited), sync_at = num(dto.syncAt),
        favored = text(dto.favored), last_read_chapter_id = Identity.validId(last) and last or nil,
        counts = counts(dto)}
end

function Models.wenku_detail(dto, ctx)
    if type(dto) ~= "table" or type(dto.volumeJp) ~= "table" then bad("文库卷目录格式有误") end
    local volumes = {}
    for _, v in ipairs(dto.volumeJp) do
        if type(v) ~= "table" or not Identity.validId(v.volumeId) then bad("文库卷缺少标识") end
        volumes[#volumes + 1] = {volume_id = v.volumeId, total = num(v.total), counts = {baidu = num(v.baidu),
            youdao = num(v.youdao), gpt = num(v.gpt), sakura = num(v.sakura)}}
    end
    return {kind = "wenku", novel_id = ctx.novel_id, title_jp = text(dto.title) or "", title_zh = text(dto.titleZh),
        cover = text(dto.cover), authors = strings(dto.authors), artists = strings(dto.artists),
        keywords = strings(dto.keywords), publisher = text(dto.publisher), imprint = text(dto.imprint),
        latest_publish_at = num(dto.latestPublishAt), level = text(dto.level), intro = text(dto.introduction) or "",
        web_ids = strings(dto.webIds), volumes = Volume.arrange(volumes, text(dto.title)), visited = num(dto.visited), favored = text(dto.favored)}
end

local TRANSLATIONS = {baidu = "baiduParagraphs", youdao = "youdaoParagraphs", gpt = "gptParagraphs",
    sakura = "sakuraParagraphs"}

function Models.web_chapter(dto)
    if type(dto) ~= "table" or type(dto.paragraphs) ~= "table" then bad("章节内容格式有误") end
    local out = {title_jp = text(dto.titleJp) or "", title_zh = text(dto.titleZh), prev_id = text(dto.prevId),
        next_id = text(dto.nextId), paragraphs = dto.paragraphs, translations = {}}
    for name, key in pairs(TRANSLATIONS) do
        if type(dto[key]) == "table" then out.translations[name] = dto[key] end
    end
    return out
end

function Models.folders(dto)
    if type(dto) ~= "table" or type(dto.favoredWeb) ~= "table" or type(dto.favoredWenku) ~= "table" then
        bad("收藏夹响应格式有误")
    end
    local out = {web = {}, wenku = {}}
    for kind, key in pairs({web = "favoredWeb", wenku = "favoredWenku"}) do
        for _, f in ipairs(dto[key]) do
            if type(f) ~= "table" or not Identity.validId(f.id) then bad("收藏夹缺少标识") end
            out[kind][#out[kind] + 1] = {id = f.id, title = text(f.title) or "未命名收藏夹"}
        end
    end
    return out
end

-- GET read-history/paused answers a bare JSON boolean.
function Models.paused(value)
    if type(value) ~= "boolean" then bad("网站历史暂停状态无效") end
    return {paused = value}
end

-- "2026-12-23T17:16:46.873042Z" to epoch seconds, independent of the device's time zone.
local MONTH = {31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}
local function epoch(value)
    if type(value) ~= "string" then return nil end
    local y, m, d, h, min, s, fraction = value:match("^(%d%d%d%d)-(%d%d)-(%d%d)T(%d%d):(%d%d):(%d%d)(.-)Z$")
    if not y or fraction ~= "" and not fraction:find("^%.%d+$") then return nil end
    y, m, d, h, min, s = tonumber(y), tonumber(m), tonumber(d), tonumber(h), tonumber(min), tonumber(s)
    local leap = y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0)
    if not MONTH[m] or d < 1 or d > MONTH[m] + (m == 2 and leap and 1 or 0) or h > 23 or min > 59 or s > 59 then return nil end
    -- Days from civil, with the year starting in March.
    if m <= 2 then y, m = y - 1, m + 12 end
    local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400) + math.floor((153 * (m - 3) + 2) / 5) + d - 719469
    return days * 86400 + h * 3600 + min * 60 + s
end

-- Comment status: 0 published, 1 hidden, 2 deleted. The list carries all replies of each comment.
local function comment(c)
    if type(c) ~= "table" or type(c.id) ~= "number" or type(c.content) ~= "string" then bad("评论内容格式有误") end
    local content = c.content
    if c.status == 1 then content = "该评论已隐藏"
    elseif c.status == 2 then content = "该评论已删除"
    elseif c.authorBlocked == true then content = "[屏蔽]" end
    return {id = c.id, root_id = num(c.rootId), content = content, author = text(c.authorUsername) or "",
        created_at = epoch(c.createdAt), reply_count = num(c.replyCount) or 0}
end

function Models.comments(dto, ctx)
    if type(dto) ~= "table" or type(dto.items) ~= "table" or type(dto.total) ~= "number" or dto.total < 0 then
        bad("评论列表格式有误")
    end
    local items = {}
    for _, c in ipairs(dto.items) do
        local item = comment(c)
        if type(c.replies) == "table" and type(c.replies.items) == "table" then
            item.replies = {}
            for i, reply in ipairs(c.replies.items) do item.replies[i] = comment(reply) end
        end
        items[#items + 1] = item
    end
    local index, size = ctx.page_index or 0, ctx.page_size or 10
    return {items = items, total = dto.total, page_index = index, page_count = math.ceil(dto.total / size),
        has_more = (index + 1) * size < dto.total}
end

-- JWT payload of the plain-text token: uid and exp are required. The signature is the server's
-- business; the token is used only after an authenticated read succeeds with it.
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
local B64_INDEX = {}
for i = 1, #B64 do B64_INDEX[B64:byte(i)] = i - 1 end

local function b64url_decode(s)
    local out, bits, nbits = {}, 0, 0
    for i = 1, #s do
        local v = B64_INDEX[s:byte(i)]
        if not v then return nil end
        bits = bits * 64 + v
        nbits = nbits + 6
        if nbits >= 8 then
            nbits = nbits - 8
            local byte = math.floor(bits / 2 ^ nbits)
            out[#out + 1] = string.char(byte)
            bits = bits - byte * 2 ^ nbits
        end
    end
    return table.concat(out)
end

function Models.claims(token, decode_json)
    if type(token) ~= "string" or #token > 32768 then return nil end
    local payload = token:match("^[%w_%-]+%.([%w_%-]+)%.[%w_%-]+$")
    local raw = payload and b64url_decode(payload)
    local claims = raw and decode_json(raw)
    if type(claims) ~= "table" or type(claims.exp) ~= "number" then return nil end
    local uid = claims.uid
    if type(uid) == "number" then uid = string.format("%d", uid) end
    if not Identity.validId(uid) then return nil end
    return {uid = uid, exp = claims.exp, role = text(claims.role)}
end

function Models.token(body, ctx)
    local token = type(body) == "string" and body:match("^%s*(.-)%s*$") or ""
    local claims = Models.claims(token, ctx.decode_json)
    if not claims then bad("认证服务返回无效会话") end
    return {token = token, uid = claims.uid, expires_at = claims.exp, role = claims.role}
end

return Models
