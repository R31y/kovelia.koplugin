-- Identity of a packed web-novel publication: the profile and the exact content of every chapter, so
-- equal input gives the same revision in the worker (single-chapter open) and in the parent (packs).
local Hash = require("kovelia.core.infra.hash")

local Publication = {}

-- items: {{chapter_id, content_revision}, ...} in reading order.
function Publication.revision(profile_key, items)
    local parts = {profile_key}
    for _, f in ipairs(items) do parts[#parts + 1] = f.chapter_id .. "=" .. f.content_revision end
    return Hash.sha256(table.concat(parts, "\n")):sub(1, 32)
end

Publication.EPUB_LANG = {zh = "zh-CN", zh_ja = "zh-CN", ja = "ja", ja_zh = "ja"}

return Publication
