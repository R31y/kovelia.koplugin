local Identity = require("novelia.domain.identity")
local M = {}
local function text(value, fallback)
    return type(value) == "string" and value ~= "" and value or fallback or ""
end
local function authors(raw)
    local result = {}
    for _, item in ipairs(type(raw) == "table" and raw or {}) do
        local name = type(item) == "table" and item.name or item
        if type(name) == "string" then result[#result+1] = name end
    end
    return table.concat(result, "、")
end
local function strings(raw)
    local result={}
    for _,item in ipairs(type(raw)=="table" and raw or {}) do
        local value=type(item)=="table" and item.name or item
        if type(value)=="string" and value~="" then result[#result+1]=value end
    end
    return result
end

function M.web(dto, ref)
    assert(type(dto) == "table", "Invalid web novel")
    ref = ref or Identity.book("web", dto.novelId, dto.providerId)
    local book = {ref=ref,title=text(dto.titleZh,text(dto.titleJp,"未命名作品")),original_title=text(dto.titleJp),
        author=authors(dto.authors),summary=text(dto.introductionZh,text(dto.introductionJp)),
        canonical_url="https://n.novelia.cc/novel/"..Identity.segment(ref.provider_id).."/"..Identity.segment(ref.novel_id),
        label=ref.provider_id,type=text(dto.type),total=tonumber(dto.total),updated_at=tonumber(dto.updateAt),
        authors=strings(dto.authors),summary_zh=text(dto.introductionZh),summary_jp=text(dto.introductionJp),
        attentions=strings(dto.attentions),tags=strings(dto.keywords),points=tonumber(dto.points),
        total_characters=tonumber(dto.totalCharacters),visited=tonumber(dto.visited),
        last_read_at=tonumber(dto.lastReadAt)}
    if Identity.validId(dto.lastReadChapterId) then book.website_chapter_id=dto.lastReadChapterId end
    if type(dto.toc) == "table" then
        book.entries = {}
        for _, entry in ipairs(dto.toc) do
            local readable = Identity.validId(entry.chapterId)
            book.entries[#book.entries+1] = {kind=readable and "chapter" or "heading",
                id=readable and entry.chapterId or nil,title=text(entry.titleZh,text(entry.titleJp,"目录标题"))}
            local created=readable and tonumber(entry.createAt)
            if created and (not book.updated_at or created>book.updated_at) then book.updated_at=created end
        end
    end
    return book
end

function M.wenku(dto, ref)
    assert(type(dto) == "table", "Invalid wenku novel")
    ref = ref or Identity.book("wenku", dto.id)
    local book = {ref=ref,title=text(dto.titleZh,text(dto.title,"未命名作品")),original_title=text(dto.title),
        author=authors(dto.authors),summary=text(dto.introduction),cover_url=text(dto.cover)~="" and dto.cover or nil,
        canonical_url="https://n.novelia.cc/wenku/"..Identity.segment(ref.novel_id),label=text(dto.level,"文库小说"),
        authors=strings(dto.authors),summary_zh=text(dto.introduction),tags=strings(dto.keywords),attentions={},
        visited=tonumber(dto.visited),updated_at=tonumber(dto.latestPublishAt)}
    if type(dto.volumeJp) == "table" then
        book.entries, book.publication_metadata = {}, dto.volumes
        for _, volume in ipairs(dto.volumeJp) do
            assert(Identity.validId(volume.volumeId), "Invalid volume ID")
            book.entries[#book.entries+1] = {kind="volume",id=volume.volumeId,title=volume.volumeId,
                total=tonumber(volume.total),sakura=tonumber(volume.sakura),gpt=tonumber(volume.gpt),youdao=tonumber(volume.youdao)}
        end
    end
    -- volumeZh has an administrator-only UI upstream and is deliberately not mapped.
    return book
end

function M.folders(dto)
    if type(dto) ~= "table" or type(dto.favoredWeb) ~= "table" or type(dto.favoredWenku) ~= "table" then
        return nil, {code="INVALID_RESPONSE",message="收藏夹响应格式有误"}
    end
    local out = {web={},wenku={}}
    for kind, key in pairs({web="favoredWeb",wenku="favoredWenku"}) do
        for _, folder in ipairs(dto[key]) do
            if not Identity.validId(folder.id) then return nil,{code="INVALID_RESPONSE",message="收藏夹缺少身份"} end
            out[kind][#out[kind]+1] = {id=folder.id,title=text(folder.title,"未命名收藏夹")}
        end
    end
    return out
end
return M
