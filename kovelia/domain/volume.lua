-- Wenku volumes arrive as uploaded file names in no particular order. This orders them by the volume
-- number found in the name and gives each a short label; the volume id itself never changes.
local Volume = {}

local KANJI = {["一"] = 1, ["二"] = 2, ["三"] = 3, ["四"] = 4, ["五"] = 5, ["六"] = 6, ["七"] = 7, ["八"] = 8, ["九"] = 9}
local PARTS = {["上"] = 1, ["中"] = 2, ["下"] = 3}
local COUNTER = {["巻"] = true, ["卷"] = true}
local CHAR = "[%z\1-\127\194-\244][\128-\191]*"

local function trim(text) return text:match("^%s*(.-)%s*$") end

local function codepoint(c)
    local a, b, d = c:byte(1, 3)
    if #c == 2 then return (a - 192) * 64 + b - 128 end
    if #c == 3 then return (a - 224) * 4096 + (b - 128) * 64 + d - 128 end
    return a
end

local function encode(code)
    return string.char(0xE0 + math.floor(code / 4096), 0x80 + math.floor(code / 64) % 64, 0x80 + code % 64)
end

-- Full-width letters, digits and spaces to ASCII; kana with a separate (semi-)voiced mark composed.
local function fold(text)
    text = text:gsub("(\227[\129-\131][\128-\191])\227\130([\153\154])", function(kana, mark)
        local code = codepoint(kana)
        return encode(code == 0x30A6 and 0x30F4 or code == 0x3046 and 0x3094 or code + (mark == "\153" and 1 or 2))
    end)
    return (text:gsub("[\227\239][\128-\191][\128-\191]", function(c)
        local code = codepoint(c)
        if code == 0x3000 then return " " end
        if code >= 0xFF01 and code <= 0xFF5E then return string.char(code - 0xFEE0) end
    end))
end

local function separator(c)
    local code = codepoint(c)
    if #c == 1 then return not c:match("%w") end
    return #c == 2 and code < 0xC0 or #c == 3 and (code >= 0x2000 and code <= 0x206F or code >= 0x2190 and code <= 0x27BF
        or code >= 0x3001 and code <= 0x303F and code ~= 0x3005 or code == 0x30FB or code >= 0xFF5F and code <= 0xFF65)
end

-- File-name decoration: extension, uploader's hash, bracketed author, edition and label notes.
local function clean(id)
    local text = fold(id):gsub("%.[Ee][Pp][Uu][Bb]%s*$", ""):gsub("%.[Tt][Xx][Tt]%s*$", ""):gsub("_", " ")
    text = text:gsub("%s*%[%x%x%x%x%x%x%x%x%]%s*$", ""):gsub("^%s*%b[]%s*", "")
    text = text:gsub("【.-】", " "):gsub("〈.-〉", " "):gsub("(%b())%s*%-%s*[^%-]+$", "%1")
    text = text:gsub("%b()", function(note)
        local inner = trim(note:sub(2, -2))
        return (inner:match("^%d+$") or PARTS[inner]) and " " .. inner .. " " or " "
    end)
    text = trim(text:gsub("%s+", " "))
    return text ~= "" and text or id
end

-- Comparable tokens: digit runs and single characters. Separators vanish but keep numbers apart.
local function tokens(text)
    local out, i = {}, 1
    while i <= #text do
        local first, last = text:find("^%d+%.?%d*", i)
        -- 第2巻 is the same token as 2 or 第二巻, 上巻 the same as 上.
        local marked, digits = text:match("^第%s*()(%d+%.?%d*)%s*", i)
        local after = marked and select(2, text:find("^第%s*%d+%.?%d*%s*", i)) + 1
        local part = PARTS[text:sub(i, i + 2)] and COUNTER[text:sub(i + 3, i + 5)]
        if after and COUNTER[text:sub(after, after + 2)] then
            first, last = i, after + 2
            out[#out + 1] = {text = digits, number = tonumber(digits), first = first, last = last}
        elseif part then
            last = i + 5
            out[#out + 1] = {text = text:sub(i, i + 2), counted = true, first = i, last = last}
        elseif first then
            if text:sub(last, last) == "." then last = last - 1 end
            out[#out + 1] = {text = text:sub(first, last), number = tonumber(text:sub(first, last)), first = first, last = last}
        else
            -- 第十一卷
            local value, at = 0, i + 3
            first = i
            while text:sub(i, i + 2) == "第" do
                local c = text:sub(at, at + 2)
                if c == "十" then value = (value == 0 and 1 or value) * 10
                elseif KANJI[c] then value = value + KANJI[c]
                else last = COUNTER[c] and at + 2 or nil; break end
                at = at + 3
            end
            if last and value > 0 then
                out[#out + 1] = {text = tostring(value), number = value, first = first, last = last}
            else
                first, last = text:find("^" .. CHAR, i)
                if not first then return out end
                local c = text:sub(first, last)
                if not separator(c) then out[#out + 1] = {text = c:lower(), first = first, last = last} end
            end
        end
        i = last + 1
    end
    return out
end

local function common(a, b)
    local n = 0
    while a[n + 1] and b[n + 1] and a[n + 1].text == b[n + 1].text do n = n + 1 end
    return n
end

local function base(list, last)
    local out = {}
    for i = 1, last do out[i] = list[i].text end
    return table.concat(out)
end

-- Whether list from i on is what the work title says from j on (a subtitle), or nothing.
local function titleTail(list, i, title, j)
    while list[i] do
        if not title[j] or list[i].text ~= title[j].text then return false end
        i, j = i + 1, j + 1
    end
    return true
end

local function katakana(text)
    for c in text:gmatch(CHAR) do
        local code = codepoint(c)
        if #c ~= 3 or code < 0x30A0 or code > 0x30FF then return false end
    end
    return text ~= ""
end

-- A bonus by itself (購入特典SS), not a volume that comes with one (特典SS付き).
local function bonus(text, work)
    if text:find("^『") then return true end
    for _, word in ipairs({"特典", "ショートストーリー"}) do
        local _, last = text:find(word, 1, true)
        -- A work can have the word in its own title.
        if last and not work:find(word, 1, true) then
            local rest = text:sub(last + 1)
            for _, with in ipairs({"付", "つき", "入り", "収録", "同梱", "版"}) do if rest:find(with, 1, true) then return false end end
            return true
        end
    end
    return false
end

local function analyze(volumes, work_title)
    local work = clean(work_title or "")
    local title, parsed = tokens(work), {}
    for i, volume in ipairs(volumes) do
        local text = clean(volume.volume_id)
        local list = tokens(text)
        local quoted = text:match("^『(.-)』")
        if quoted then list = tokens(quoted) end
        local shared = common(list, title)
        parsed[i] = {volume = volume, site = i, text = text, list = list, shared = shared,
            -- Shop bonus stories name the volume they came with.
            extra = bonus(text, work),
            matched = #title > 0 and shared >= math.min(4, #title)}
    end
    for i, p in ipairs(parsed) do
        -- A number every differently titled volume starts with belongs to the name of the series.
        local from = p.matched and p.shared + 1 or 1
        if not p.matched then
            local fixed
            for j, other in ipairs(parsed) do
                if j ~= i and not other.matched then fixed = math.min(fixed or #p.list, common(p.list, other.list)) end
            end
            from = fixed and fixed + 1 or #p.list + 1
            -- A single one tells nothing about its numbers, unless it only spells the title in katakana.
            if not fixed then
                for n, token in ipairs(p.list) do
                    if token.number then from = katakana(base(p.list, n - 1)) and n or from; break end
                end
            end
        end
        for n = from, #p.list do
            local token = p.list[n]
            if token.number and token.number < 1000 or n == #p.list and (n > 1 or token.counted) and PARTS[token.text] then
                p.number, p.at, p.base = token.number or PARTS[token.text], n, base(p.list, n - 1)
                p.part = not token.number and token.text
                break
            end
        end
    end
    return parsed, title
end

local function format(number) return "第 " .. ("%g"):format(number) .. " 卷" end

function Volume.label(volume)
    return volume.label or clean(volume.volume_id)
end

-- The label of one volume of a work's detail, or its cleaned file name when the detail does not list it.
function Volume.labelOf(detail, volume_id)
    for _, volume in ipairs(detail and detail.volumes or {}) do
        if volume.volume_id == volume_id then return Volume.label(volume) end
    end
    return clean(volume_id)
end

-- Sorts `volumes` in place and sets `label` on each: the numbered main series, other numbered series
-- in site order, then whatever has no recognizable number.
function Volume.arrange(volumes, work_title)
    local parsed, title = analyze(volumes, work_title)
    local groups, order = {}, {}
    for _, p in ipairs(parsed) do
        if p.number and not p.extra then
            local group = groups[p.base]
            if not group then
                group = {base = p.base, size = 0, numbers = {}, first = p.site, matched = p.matched, length = p.at - 1}
                groups[p.base], order[#order + 1] = group, group
            end
            group.size, group.numbers[p.number] = group.size + 1, true
            p.group = group
        end
    end
    -- The first volume of a series often carries no number. One with a subtitle of its own is only placed
    -- first; it is not called volume 1.
    for _, p in ipairs(parsed) do
        if not p.number and not p.extra then
            local best
            for _, group in ipairs(order) do
                if not group.numbers[1] and (not best or group.length > best.length) and base(p.list, math.min(group.length, #p.list)) == group.base
                    and (p.matched and titleTail(p.list, group.length + 1, title, p.shared + 1)
                        or titleTail(p.list, group.length + 1, title, group.length + 1)) then best = group end
            end
            if best then p.group, p.number, p.at, best.numbers[1] = best, 1, best.length, true end
        end
    end
    local main
    for _, group in ipairs(order) do
        if not main or group.matched and not main.matched
            or group.matched == main.matched and (group.matched and group.length < main.length or not group.matched and group.size > main.size) then
            main = group
        end
    end
    for _, p in ipairs(parsed) do
        if main and main.matched and not main.numbers[1] and not p.number and not p.extra and base(p.list, math.min(main.length, #p.list)) == main.base then
            p.group, p.number, p.unnumbered = main, 0, true
        end
    end
    -- Some files spell the same title in katakana. Numbers that fill the gaps are the same series.
    for _, group in ipairs(order) do
        if main and group ~= main and main.matched and not group.matched and katakana(group.base) then
            local free = true
            for number in pairs(group.numbers) do if main.numbers[number] then free = false end end
            if free then
                group.merged = main
                for number in pairs(group.numbers) do main.numbers[number] = true end
            end
        end
    end
    local seen = {}
    for _, p in ipairs(parsed) do
        local group = p.group and (p.group.merged or p.group)
        p.rank = p.extra and math.huge or not group and #parsed + 1 or group == main and 0 or group.first
        if p.extra then
            p.label = (p.number and format(p.number) .. " " or "") .. "特典"
        elseif p.unnumbered then
            local rest = p.list[p.shared + 1]
            p.label = rest and trim(p.text:sub(rest.first)) or p.text
        elseif group == main and group then
            p.label = p.part and p.part .. "卷" or format(p.number)
        elseif group and p.matched and p.list[p.shared + 1] and p.at > p.shared then
            p.label = trim(p.text:sub(p.list[p.shared + 1].first, p.list[p.at].last))
        elseif not group and #p.list > 0 and #p.list == #title and p.shared == #title then p.label = "全一卷"
        else p.label = p.text end
        seen[p.label] = (seen[p.label] or 0) + 1
    end
    table.sort(parsed, function(a, b)
        if a.rank ~= b.rank then return a.rank < b.rank end
        local m, n = a.number or math.huge, b.number or math.huge
        if m ~= n then return m < n end
        return a.site < b.site
    end)
    for i, p in ipairs(parsed) do
        -- Two editions of one volume keep their full names.
        p.volume.label = seen[p.label] == 1 and p.label or (p.volume.volume_id:gsub("%.%w+$", ""))
        volumes[i] = p.volume
    end
    return volumes
end

-- How much of a work is read: the volumes before the i-th of n and the read part of that one.
function Volume.ratio(i, n, position)
    return (i - 1 + (position and tonumber(position.percent) or 0)) / n
end

return Volume
