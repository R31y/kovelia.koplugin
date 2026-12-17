-- Worker task `pack` (ARCHITECTURE 3.3): an EPUB from chapter fragments the parent already holds
-- (staged or stored). Every file is re-checked against its content revision while it is copied; the
-- worker yields after each ZIP entry. No credentials, no network.
local Hash = require("kovelia.core.infra.hash")
local Epub = require("kovelia.core.infra.epub_writer")
local Errors = require("kovelia.core.domain.errors")
local JsonFast = require("kovelia.core.infra.json_fast")

local Pack = {}

local function sha256_file(path)
    local digest, f = Hash.newSha256(), io.open(path, "rb")
    if not f then return nil end
    while true do
        local chunk = f:read(262144)
        if not chunk then break end
        digest:update(chunk)
    end
    f:close()
    return digest:finish()
end

-- payload: title, author, book_id, revision, language, source_url,
-- chapters {{chapter_key, title, path, content_revision}}, assets {{name, path, media_type, content_revision}};
-- or {manifest = path} of a JSON file with those fields (the parent's way: a long volume's request does
-- not fit in one IPC frame), whose paths are relative to its `base` directory.
Pack.MANIFEST_MAX_BYTES = 16 * 1024 * 1024

function Pack.run(ctx, payload)
    if type(payload.manifest) == "string" then
        local f = io.open(payload.manifest, "rb")
        local size = f and f:seek("end")
        if f then f:seek("set") end
        if not size or size > Pack.MANIFEST_MAX_BYTES then
            if f then f:close() end
            return nil, Errors.new("INVALID_REQUEST", "合包清单无法读取或过大")
        end
        local text = f:read("*a")
        f:close()
        local decoded = JsonFast.decode(text or "", {max_bytes = Pack.MANIFEST_MAX_BYTES})
        if type(decoded) ~= "table" or type(decoded.base) ~= "string" then
            return nil, Errors.new("INVALID_REQUEST", "合包清单无法读取")
        end
        for _, list in ipairs({decoded.chapters or {}, decoded.assets or {}}) do
            for _, item in ipairs(list) do
                if type(item.path) ~= "string" or item.path:find("..", 1, true) then
                    return nil, Errors.new("INVALID_REQUEST", "合包清单路径无效")
                end
                item.path = decoded.base .. "/" .. item.path
            end
        end
        payload = decoded
    end
    if type(payload.chapters) ~= "table" or #payload.chapters == 0 then
        return nil, Errors.new("INVALID_REQUEST", "没有可打包的章节")
    end
    local path, pe = ctx.stagePath("book.epub")
    if not path then return nil, pe end
    local built, be = Epub.build{path = path, title = payload.title, author = payload.author, book_id = payload.book_id,
        revision = payload.revision, language = payload.language, source_url = payload.source_url,
        chapters = payload.chapters, assets = payload.assets,
        on_entry = function() return ctx.yield() end}
    if not built then return nil, be end
    local f = io.open(path, "rb")
    local size = f and f:seek("end")
    if f then f:close() end
    local anchors = {}
    for _, e in ipairs(built.entries) do anchors[#anchors + 1] = {chapter_key = e.chapter_key, href = e.href, spine_index = e.spine_index} end
    return {path = path, bytes = size, sha256 = sha256_file(path), anchors = anchors}
end

return Pack
