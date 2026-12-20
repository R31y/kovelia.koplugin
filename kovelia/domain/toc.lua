-- Normalizes a Novelia web-novel table of contents into readable chapters plus stable volume groups
-- (ARCHITECTURE 4.3). Entries without chapterId are volume headings. Volume keys survive catalog
-- updates: headed groups inherit a previous key by chapter-set overlap, and heading-less catalogs
-- use persisted anchor chapters so inserting chapters never shifts an existing boundary.
local Hash = require("kovelia.core.infra.hash")

local Toc = {}
Toc.VIRTUAL_SIZE = 100
Toc.STATE_VERSION = 1
Toc.PROLOGUE = "序"

local function text(value)
    return type(value) == "string" and value:match("%S") and value or nil
end

local function valid_id(id)
    return type(id) == "string" and #id > 0 and #id <= 4096 and not id:find("[%z\r\n]")
end

-- Readable chapters in catalog order and the raw grouping implied by headings.
local function scan(raw)
    local chapters, groups, seen = {}, {}, {}
    local pending, current, headed = nil, nil, false
    for _, item in ipairs(type(raw) == "table" and raw or {}) do
        if type(item) == "table" then
            local id = item.chapterId
            if id == nil then
                -- Consecutive headings collapse to the last one; a trailing heading without chapters is dropped.
                pending, headed = text(item.titleZh) or text(item.titleJp) or "", true
            elseif valid_id(id) and not seen[id] then
                seen[id] = true
                if pending ~= nil or not current then
                    current = {title = pending or Toc.PROLOGUE, ids = {}}
                    groups[#groups + 1] = current
                    pending = nil
                end
                local chapter = {id = id, title = text(item.titleZh) or text(item.titleJp) or id,
                    title_jp = text(item.titleJp), created_at = tonumber(item.createAt), ordinal = #chapters + 1}
                chapters[#chapters + 1] = chapter
                current.ids[#current.ids + 1] = id
            end
        end
    end
    return chapters, groups, headed
end

local function number_duplicates(groups)
    local count = {}
    for _, g in ipairs(groups) do
        count[g.title] = (count[g.title] or 0) + 1
        if count[g.title] > 1 then g.title = g.title .. "（" .. count[g.title] .. "）" end
    end
end

-- Greedy best-overlap matching; every previous key is inherited by at most one new group.
local function inherit_keys(groups, previous)
    previous = previous or {}
    local member = {}
    for p, volume in ipairs(previous or {}) do
        for _, id in ipairs(volume.chapter_ids or {}) do member[id] = p end
    end
    local pairs_list = {}
    for g, group in ipairs(groups) do
        local overlap = {}
        for _, id in ipairs(group.ids) do
            local p = member[id]
            if p then overlap[p] = (overlap[p] or 0) + 1 end
        end
        for p, n in pairs(overlap) do pairs_list[#pairs_list + 1] = {g = g, p = p, n = n} end
    end
    table.sort(pairs_list, function(a, b)
        if a.n ~= b.n then return a.n > b.n end
        if a.g ~= b.g then return a.g < b.g end
        return a.p < b.p
    end)
    local used = {}
    for _, pair in ipairs(pairs_list) do
        local group, key = groups[pair.g], previous[pair.p].key
        if not group.key and not used[key] then
            group.key, used[key] = key, true
        end
    end
    return used
end

-- `used` holds every key ever recorded for this work, so a fresh key never resurrects a retired one.
local function fresh_key(prefix, seed, used)
    local key = prefix .. Hash.sha256(seed):sub(1, 16)
    local candidate, n = key, 1
    while used[candidate] do
        n = n + 1
        candidate = key .. ":" .. n
    end
    used[candidate] = true
    return candidate
end

local function chunk(ids, size)
    local groups = {}
    for i = 1, #ids, size do
        local group = {ids = {}}
        for j = i, math.min(#ids, i + size - 1) do group.ids[#group.ids + 1] = ids[j] end
        groups[#groups + 1] = group
    end
    return groups
end

-- Rebuild anchored groups from persisted anchors; returns nil when no anchor survives.
local function regroup_by_anchor(ids, previous)
    local position = {}
    for i, id in ipairs(ids) do position[id] = i end
    local anchors, last = {}, 0
    for _, volume in ipairs(previous) do
        local anchor = position[volume.anchor] and volume.anchor
        if not anchor then
            for _, id in ipairs(volume.chapter_ids or {}) do
                if position[id] then anchor = id; break end
            end
        end
        -- A deleted volume, or an anchor the author moved before its predecessor, merges into the previous volume.
        if anchor and position[anchor] > last then
            anchors[#anchors + 1] = {key = volume.key, anchor = anchor, ids = {}}
            last = position[anchor]
        end
    end
    if #anchors == 0 then return nil end
    local a = 1
    for i, id in ipairs(ids) do
        while anchors[a + 1] and position[anchors[a + 1].anchor] <= i do a = a + 1 end
        local target = anchors[a]
        target.ids[#target.ids + 1] = id
    end
    return anchors
end

-- Only chapters after the tail's own anchor are split off, so every anchor stays inside its
-- volume and new anchors always follow existing ones (chapters prepended before the first anchor
-- may leave that volume above 100 chapters rather than move its anchor).
local function split_tail(groups, used)
    local tail = groups[#groups]
    if not tail or #tail.ids <= Toc.VIRTUAL_SIZE then return end
    local anchor_at = 1
    for i, id in ipairs(tail.ids) do if id == tail.anchor then anchor_at = i; break end end
    local keep = math.max(Toc.VIRTUAL_SIZE, anchor_at)
    if #tail.ids <= keep then return end
    local rest = {}
    for i = keep + 1, #tail.ids do rest[#rest + 1] = tail.ids[i] end
    for i = #tail.ids, keep + 1, -1 do tail.ids[i] = nil end
    for _, group in ipairs(chunk(rest, Toc.VIRTUAL_SIZE)) do
        group.anchor = group.ids[1]
        group.key = fresh_key("a:", group.anchor, used)
        groups[#groups + 1] = group
    end
end

-- raw: Novelia detail `toc` array. state: value returned by a previous call (or nil).
-- Returns {chapters, volumes, state, updated_at}; state must be persisted with the work.
function Toc.normalize(raw, state)
    local chapters, groups, headed = scan(raw)
    local previous = type(state) == "table" and state.version == Toc.STATE_VERSION and state.volumes or {}
    local ids = {}
    for i, c in ipairs(chapters) do ids[i] = c.id end
    local used = {}
    for _, volume in ipairs(previous) do used[volume.key] = true end
    for _, key in ipairs(type(state) == "table" and state.version == Toc.STATE_VERSION and state.retired or {}) do used[key] = true end
    if headed then
        number_duplicates(groups)
        inherit_keys(groups, previous)
        for _, group in ipairs(groups) do
            group.key = group.key or fresh_key("v:", group.title .. "\0" .. group.ids[1], used)
        end
    else
        local anchored = state and state.mode == "anchored" and regroup_by_anchor(ids, previous)
        if anchored then
            groups = anchored
        else
            groups = chunk(ids, Toc.VIRTUAL_SIZE)
            inherit_keys(groups, previous)
            for _, group in ipairs(groups) do
                group.anchor = group.ids[1]
                group.key = group.key or fresh_key("a:", group.anchor, used)
            end
        end
        split_tail(groups, used)
    end

    local by_id = {}
    for _, c in ipairs(chapters) do by_id[c.id] = c end
    local volumes, persisted, updated_at, live = {}, {}, nil, {}
    for _, group in ipairs(groups) do
        local first, last = by_id[group.ids[1]].ordinal, by_id[group.ids[#group.ids]].ordinal
        for _, id in ipairs(group.ids) do by_id[id].volume_key = group.key end
        volumes[#volumes + 1] = {key = group.key, title = group.title or ("第 " .. first .. "～" .. last .. " 话"),
            chapter_ids = group.ids, first_ordinal = first, last_ordinal = last, virtual = not headed}
        persisted[#persisted + 1] = {key = group.key, anchor = group.anchor, chapter_ids = group.ids}
        live[group.key] = true
    end
    local retired = {}
    for key in pairs(used) do if not live[key] then retired[#retired + 1] = key end end
    table.sort(retired)
    for _, c in ipairs(chapters) do
        if c.created_at and (not updated_at or c.created_at > updated_at) then updated_at = c.created_at end
    end
    return {
        chapters = chapters,
        volumes = volumes,
        updated_at = updated_at,
        state = {version = Toc.STATE_VERSION, mode = headed and "headed" or "anchored", volumes = persisted,
            retired = retired},
    }
end

-- Both the normalized catalog and its compact persisted state have ordered volume lists.
function Toc.ordinalOf(toc, chapter_id)
    local ordinal = 0
    for _, volume in ipairs(toc.volumes or {}) do
        for _, id in ipairs(volume.chapter_ids) do
            ordinal = ordinal + 1
            if id == chapter_id then return ordinal end
        end
    end
end

function Toc.volumeChapters(toc, volume_key)
    for _, volume in ipairs(toc.volumes or {}) do
        if volume.key == volume_key then return volume.chapter_ids end
    end
    return {}
end

return Toc
