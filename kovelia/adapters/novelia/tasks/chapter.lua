-- Worker task `chapter` (ARCHITECTURE 3.3): one web-novel chapter for an effective profile, fetched
-- anonymously, rendered to an XHTML body fragment and staged with its illustrations. Illustrations
-- download one at a time with a yield between them; one larger than the device screen is scaled to
-- it as a grayscale PNG. A failed illustration leaves a placeholder and marks the chapter incomplete.
local Hash = require("kovelia.core.infra.hash")
local Epub = require("kovelia.core.infra.epub_writer")
local ImageProbe = require("kovelia.core.infra.image_probe")
local CoverCodec = require("kovelia.core.infra.cover_codec")
local Errors = require("kovelia.core.domain.errors")
local Api = require("kovelia.adapters.novelia.tasks.api")
local Render = require("kovelia.adapters.novelia.chapter_render")
local Trust = require("kovelia.adapters.novelia.trust")
local Pack = require("kovelia.adapters.novelia.tasks.pack")
local Publication = require("kovelia.domain.publication")

local Chapter = {}

Chapter.MAX_IMAGES = 64
Chapter.MAX_IMAGE_BYTES = 16 * 1024 * 1024
Chapter.MAX_TOTAL_IMAGE_BYTES = 64 * 1024 * 1024
Chapter.MAX_XHTML_BYTES = 4 * 1024 * 1024

local EXT = {["image/png"] = "png", ["image/jpeg"] = "jpg", ["image/gif"] = "gif", ["image/webp"] = "webp"}

-- One illustration: returns an asset record or nil (left out; the chapter shows a placeholder).
-- limit: bytes this download may take (the per-image cap or what is left of the chapter's budget).
local function illustration(ctx, http, url, index, payload, limit)
    local asset = http:fetchAsset(url, {max_bytes = limit, allow_webp = true, timeout = 30})
    if not asset then return nil end
    local w, h = ImageProbe.check(asset.body, asset.mime)
    if not w then return nil end
    local max_w, max_h = tonumber(payload.max_w) or 1264, tonumber(payload.max_h) or 1680
    local path, mime, ext
    -- WebP is not an EPUB core media type: it is always re-encoded.
    if w > max_w or h > max_h or asset.mime == "image/webp" then
        path, mime, ext = ctx.stagePath(string.format("img-%03d.png", index)), "image/png", "png"
        if not path then return nil end
        local scaled = CoverCodec.illustration(asset.body, asset.mime, max_w, max_h, path)
        if not scaled then return nil end
        w, h = scaled.w, scaled.h
    else
        mime, ext = asset.mime, EXT[asset.mime]
        path = ctx.stage(string.format("img-%03d.%s", index, ext), asset.body)
        if not path then return nil end
    end
    asset = nil -- luacheck: ignore 311 (release the source bytes before hashing the staged file)
    local revision = Epub.fileDigest(path)
    local digest = Hash.newSha256()
    local f = io.open(path, "rb")
    while true do
        local chunk = f:read(262144)
        if not chunk then break end
        digest:update(chunk)
    end
    f:close()
    local sha = digest:finish()
    return {name = "images/" .. sha:sub(1, 32) .. "." .. ext, path = path, media_type = mime, sha256 = sha,
        content_revision = revision, bytes = Epub.digestSize(revision), width = w, height = h}
end

-- payload: provider_id, novel_id, chapter_id, profile {mode, translators, key},
-- max_w, max_h (device screen), pack (optional {title, author, book_id, source_url}: also build the
-- single-chapter EPUB in this job, so opening an uncached chapter is one worker round trip).
function Chapter.run(ctx, payload)
    local profile = payload.profile
    if type(profile) ~= "table" or type(profile.mode) ~= "string" or type(profile.key) ~= "string" then
        return nil, Errors.new("INVALID_REQUEST", "缺少有效的语言设置")
    end
    local chapter, ce = Api.run(ctx, {endpoint = "web_chapter", params = {provider_id = payload.provider_id,
        novel_id = payload.novel_id, chapter_id = payload.chapter_id}}, Trust.API)
    if not chapter then return nil, ce end
    local selection, se = Render.select(chapter, profile)
    if not selection then return nil, se end
    local http = ctx.http{origins = {}, user_agent = Trust.USER_AGENT,
        asset_test_origin = ctx.testMode() and ctx.options.test_origin or nil}
    local images, assets, total, n = {}, {}, 0, 0
    for _, p in ipairs(selection.paragraphs) do
        local url = p.image_url
        -- The budget counts what the chapter keeps: an image already kept costs nothing again, and one
        -- that would exceed what is left becomes a placeholder.
        local left = Chapter.MAX_TOTAL_IMAGE_BYTES - total
        if url and images[url] == nil and n < Chapter.MAX_IMAGES and left > 0 then
            n = n + 1
            local ok, ye = ctx.yield()
            if not ok then return nil, ye end
            local a = illustration(ctx, http, url, n, payload, math.min(Chapter.MAX_IMAGE_BYTES, left))
            images[url] = a and a.name or false
            if a then
                local dup = false
                for _, b in ipairs(assets) do if b.name == a.name then dup = true end end
                if dup then
                    os.remove(a.path)
                elseif a.bytes > left then
                    os.remove(a.path)
                    images[url] = false
                else
                    total = total + a.bytes
                    assets[#assets + 1] = a
                end
            end
        end
    end
    local names = {}
    for url, name in pairs(images) do if name then names[url] = name end end
    local xhtml, missing_images = Render.xhtml(selection, profile.mode, names)
    if #xhtml > Chapter.MAX_XHTML_BYTES then return nil, Errors.new("CHAPTER_TOO_LARGE", "章节正文超过 4 MiB") end
    local path, pe = ctx.stage("chapter.xhtml", xhtml)
    if not path then return nil, pe end
    local title = Render.title(chapter, profile.mode)
    local revision = Epub.digest(xhtml)
    local packed
    if type(payload.pack) == "table" then
        local m = payload.pack
        local pack_assets = {}
        for i, a in ipairs(assets) do
            pack_assets[i] = {name = a.name, path = a.path, media_type = a.media_type, content_revision = a.content_revision}
        end
        local pe2
        packed, pe2 = Pack.run(ctx, {title = (m.title or "") .. " — " .. (title or payload.chapter_id), author = m.author,
            book_id = m.book_id, source_url = m.source_url, language = Publication.EPUB_LANG[profile.mode],
            revision = Publication.revision(profile.key, {{chapter_id = payload.chapter_id, content_revision = revision}}),
            chapters = {{chapter_key = payload.chapter_id, title = title, path = path, content_revision = revision}},
            assets = pack_assets})
        if not packed then return nil, pe2 end
    end
    local translators = {}
    for _, name in ipairs({"sakura", "gpt", "youdao", "baidu"}) do
        local paragraphs = chapter.translations[name]
        if paragraphs and next(paragraphs) then translators[#translators + 1] = name end
    end
    return {translators = translators, pack = packed, provider_id = payload.provider_id, novel_id = payload.novel_id, chapter_id = payload.chapter_id,
        profile_key = profile.key, title = title, xhtml_path = path,
        content_revision = revision, xhtml_sha256 = Hash.sha256(xhtml), bytes = #xhtml, assets = assets,
        missing_paragraphs = selection.missing, missing_images = missing_images, original_only = selection.original_only,
        complete = missing_images == 0, prev_id = chapter.prev_id, next_id = chapter.next_id}
end

return Chapter
