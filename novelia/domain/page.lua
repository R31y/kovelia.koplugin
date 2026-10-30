local hash = require("novelia.infra.sha256")
local Identity = require("novelia.domain.identity")
local Page = {}

function Page.from(dto, page_index, mapper)
    if type(dto) ~= "table" or type(dto.items) ~= "table"
        or type(dto.pageNumber) ~= "number" or dto.pageNumber < 0
        or dto.pageNumber ~= math.floor(dto.pageNumber) then
        return nil, {code="INVALID_RESPONSE", message="列表数据格式有误", retryable=false}
    end
    local items, seen, keys = {}, {}, {}
    for _, raw in ipairs(dto.items) do
        local ok, item = pcall(mapper, raw)
        if not ok or not item or not item.ref then
            return nil, {code="INVALID_RESPONSE", message="作品身份缺失，未显示不可靠条目", retryable=false}
        end
        if not seen[item.ref.key] then
            seen[item.ref.key] = true
            items[#items + 1] = item
            keys[#keys + 1] = Identity.pack(item.ref.key)
        end
    end
    return {items=items, page_index=page_index, page_count=dto.pageNumber,
        has_more=#items > 0 and page_index + 1 < dto.pageNumber,
        fingerprint=hash(table.concat(keys))}
end

function Page.accept(group, page)
    group.fingerprints = group.fingerprints or {}
    local previous = group.fingerprints[page.fingerprint]
    if #page.items > 0 and previous ~= nil and previous ~= page.page_index then
        group.stopped=true; group.next_page=nil
        return nil, {code="REPEATED_PAGE", message="网站重复返回上一页，已停止继续翻页", retryable=false}
    end
    group.fingerprints[page.fingerprint] = page.page_index
    group.pages[page.page_index] = page
    group.page_count = page.page_count
    group.next_page = page.has_more and page.page_index + 1 or nil
    return true
end

return Page
