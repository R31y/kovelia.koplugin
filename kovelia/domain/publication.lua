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

-- One family, newest first. Only retained pinned revisions can replace downloaded chapters.
function Publication.staleRevisions(revisions, keep)
    local stale, covered = {}, {}
    for i, pub in ipairs(revisions) do
        local retain = i <= keep
        if pub.pinned then
            for _, c in ipairs(pub.chapters) do
                if not covered[c.chapter_id] then retain = true end
                covered[c.chapter_id] = true
            end
        end
        if not retain then stale[#stale + 1] = pub end
    end
    return stale
end

Publication.EPUB_LANG = {zh = "zh-CN", zh_ja = "zh-CN", ja = "ja", ja_zh = "ja"}

return Publication
