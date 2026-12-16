local Toc = require("kovelia.domain.toc")

local function heading(title) return {titleZh = title, titleJp = title .. "(jp)"} end
local function chapter(id, at) return {titleZh = "第" .. id .. "话", titleJp = "第" .. id .. "話", chapterId = id, createAt = at} end
local function keys(result)
    local out = {}
    for _, v in ipairs(result.volumes) do out[#out + 1] = v.key end
    return out
end
local function members(result, i) return table.concat(result.volumes[i].chapter_ids, ",") end
local function range(from, to, prefix)
    local out = {}
    for i = from, to do out[#out + 1] = chapter((prefix or "c") .. i) end
    return out
end

return function(t)
    t.test("Headings: prologue, consecutive and trailing headings, duplicate titles, invalid ids", function()
        local raw = {chapter("p1", 10), heading("第一卷"), heading("第一卷 正文"), chapter("a"), chapter("b", 30),
            heading("番外"), chapter("x"), heading("番外"), chapter("y"), chapter("a"), {chapterId = "bad\nid"},
            heading("空卷")}
        local r = Toc.normalize(raw)
        t.eq(#r.chapters, 5); t.eq(#r.volumes, 4)
        t.eq(r.volumes[1].title, "序"); t.eq(members(r, 1), "p1")
        t.eq(r.volumes[2].title, "第一卷 正文"); t.eq(members(r, 2), "a,b")
        t.eq(r.volumes[3].title, "番外"); t.eq(r.volumes[4].title, "番外（2）")
        t.eq(r.chapters[3].volume_key, r.volumes[2].key)
        t.eq(r.chapters[2].title, "第a话"); t.eq(r.chapters[2].title_jp, "第a話"); t.eq(r.chapters[5].ordinal, 5)
        t.eq(r.updated_at, 30); t.eq(r.state.mode, "headed"); t.eq(r.volumes[1].virtual, false)
    end)

    t.test("Headed keys survive a new earlier volume, chapters inserted at the head, and renames", function()
        local first = Toc.normalize({heading("一"), chapter("a"), chapter("b"), heading("二"), chapter("c"), chapter("d")})
        local old = keys(first)
        local second = Toc.normalize({heading("零"), chapter("z"), heading("一（修订）"), chapter("new"), chapter("a"),
            chapter("b"), heading("二"), chapter("c"), chapter("d"), heading("三"), chapter("e")}, first.state)
        local k = keys(second)
        t.eq(#k, 4)
        t.eq(k[2], old[1]); t.eq(k[3], old[2])
        t.ok(k[1] ~= old[1] and k[1] ~= old[2] and k[4] ~= k[1])
        -- A split hands the original key to the half sharing more chapters (the earlier one on a tie).
        local split = Toc.normalize({heading("一上"), chapter("a"), heading("一下"), chapter("b"), heading("二"),
            chapter("c"), chapter("d")}, first.state)
        local s = keys(split)
        t.eq(s[1], old[1]); t.ok(s[2] ~= old[1] and s[2] ~= old[2]); t.eq(s[3], old[2])
    end)

    t.test("Heading-less catalogs: 100-chapter virtual volumes with persisted anchors", function()
        local first = Toc.normalize(range(1, 250))
        t.eq(#first.volumes, 3); t.eq(first.state.mode, "anchored")
        t.eq(first.volumes[1].title, "第 1～100 话"); t.eq(first.volumes[3].title, "第 201～250 话")
        t.eq(first.volumes[1].virtual, true)
        local old = keys(first)
        -- Insert 5 chapters at the very front and 3 in the middle: boundaries stay on their anchors.
        local raw = range(1, 5, "n")
        for i = 1, 250 do
            raw[#raw + 1] = chapter("c" .. i)
            if i == 150 then for _, c in ipairs(range(1, 3, "m")) do raw[#raw + 1] = c end end
        end
        local second = Toc.normalize(raw, first.state)
        t.eq(table.concat(keys(second), ","), table.concat(old, ","))
        t.eq(#second.volumes[1].chapter_ids, 105); t.eq(second.volumes[1].chapter_ids[1], "n1")
        t.eq(second.volumes[2].chapter_ids[1], "c101"); t.eq(#second.volumes[2].chapter_ids, 103)
        t.eq(second.volumes[3].chapter_ids[1], "c201")
        t.eq(second.volumes[2].title, "第 106～208 话")
    end)

    t.test("Anchors: deleted anchor moves to the next chapter, a deleted volume merges back, the tail splits", function()
        local first = Toc.normalize(range(1, 300))
        local old = keys(first)
        local raw = {}
        for i = 1, 300 do
            if i ~= 101 and not (i >= 201 and i <= 300) then raw[#raw + 1] = chapter("c" .. i) end
        end
        local second = Toc.normalize(raw, first.state)
        t.eq(#second.volumes, 2)
        t.eq(second.volumes[2].key, old[2]); t.eq(second.volumes[2].chapter_ids[1], "c102")
        t.eq(second.state.volumes[2].anchor, "c102")
        -- Appending past the tail never grows a volume beyond 100: new anchors split the tail.
        local grown = {}
        for i = 1, 300 do if i ~= 101 and not (i >= 201 and i <= 300) then grown[#grown + 1] = chapter("c" .. i) end end
        for i = 1, 150 do grown[#grown + 1] = chapter("t" .. i) end
        local third = Toc.normalize(grown, second.state)
        t.eq(third.volumes[1].key, old[1]); t.eq(third.volumes[2].key, old[2])
        t.eq(#third.volumes[2].chapter_ids, 100); t.eq(#third.volumes, 4)
        t.eq(third.volumes[3].chapter_ids[1], "t2"); t.eq(#third.volumes[4].chapter_ids, 49)
        t.ok(third.volumes[3].key ~= old[3], "a reused anchor position must not resurrect a deleted volume key")
        local again = Toc.normalize(grown, third.state)
        t.eq(table.concat(keys(again), ","), table.concat(keys(third), ","))
    end)

    t.test("Switching between headed and heading-less catalogs keeps keys by overlap", function()
        local anchored = Toc.normalize(range(1, 120))
        local headed = Toc.normalize((function()
            local raw = {heading("第一卷")}
            for i = 1, 100 do raw[#raw + 1] = chapter("c" .. i) end
            raw[#raw + 1] = heading("第二卷")
            for i = 101, 120 do raw[#raw + 1] = chapter("c" .. i) end
            return raw
        end)(), anchored.state)
        t.eq(table.concat(keys(headed), ","), table.concat(keys(anchored), ","))
        t.eq(#Toc.normalize({}).volumes, 0)
        t.eq(#Toc.normalize(nil, {version = 99}).chapters, 0)
    end)
    t.test("A volume with no shared chapters never resurrects a retired key", function()
        local first = Toc.normalize({heading("同名"), chapter("a"), chapter("b")})
        local k1 = first.volumes[1].key
        local second = Toc.normalize({heading("同名"), chapter("b")}, first.state)
        t.eq(second.volumes[1].key, k1)
        local third = Toc.normalize({heading("同名"), chapter("a")}, second.state)
        t.ok(third.volumes[1].key ~= k1, "zero overlap must get a fresh key")
        -- Retire k1 completely (no live volume holds it), then rebuild the exact seed that produced it.
        local other = Toc.normalize({heading("别卷"), chapter("z")}, second.state)
        t.ok(other.volumes[1].key ~= k1)
        local retired = false
        for _, key in ipairs(other.state.retired) do if key == k1 then retired = true end end
        t.ok(retired, "k1 must be recorded as retired")
        local fourth = Toc.normalize({heading("同名"), chapter("a")}, other.state)
        t.ok(fourth.volumes[1].key ~= k1, "a retired key is never generated again")
    end)

    t.test("Prepending to a one-chapter catalog keeps one anchor per volume", function()
        local first = Toc.normalize({chapter("c")})
        local key = first.volumes[1].key
        local raw = range(1, 100, "n")
        raw[#raw + 1] = chapter("c")
        local second = Toc.normalize(raw, first.state)
        t.eq(#second.volumes, 1); t.eq(second.volumes[1].key, key); t.eq(#second.volumes[1].chapter_ids, 101)
        table.insert(raw, 1, chapter("m1"))
        local third = Toc.normalize(raw, second.state)
        t.eq(#third.volumes, 1); t.eq(third.volumes[1].key, key)
        for _, c in ipairs(range(1, 5, "t")) do raw[#raw + 1] = c end
        local fourth = Toc.normalize(raw, third.state)
        t.eq(#fourth.volumes, 2); t.eq(fourth.volumes[1].key, key)
        t.eq(fourth.state.volumes[1].anchor, "c"); t.eq(fourth.state.volumes[2].anchor, "t1")
        local anchors = {}
        for _, v in ipairs(fourth.state.volumes) do
            t.ok(not anchors[v.anchor], "duplicate anchor"); anchors[v.anchor] = true
            local inside = false
            for _, id in ipairs(v.chapter_ids) do if id == v.anchor then inside = true end end
            t.ok(inside, "anchor outside its volume")
        end
    end)

    t.test("Deleting a middle virtual volume merges nothing else and keeps the other keys", function()
        local first = Toc.normalize(range(1, 300))
        local old = keys(first)
        local raw = {}
        for i = 1, 300 do if i <= 100 or i > 200 then raw[#raw + 1] = chapter("c" .. i) end end
        local second = Toc.normalize(raw, first.state)
        t.eq(table.concat(keys(second), ","), old[1] .. "," .. old[3])
        t.eq(members(second, 2):sub(1, 9), "c201,c202")
    end)

    t.test("Switching from headed back to heading-less keeps keys by overlap", function()
        local raw = {heading("一")}
        for i = 1, 100 do raw[#raw + 1] = chapter("c" .. i) end
        raw[#raw + 1] = heading("二")
        for i = 101, 130 do raw[#raw + 1] = chapter("c" .. i) end
        local headed = Toc.normalize(raw)
        local plain = Toc.normalize(range(1, 130), headed.state)
        t.eq(plain.state.mode, "anchored")
        t.eq(table.concat(keys(plain), ","), table.concat(keys(headed), ","))
        local again = Toc.normalize(range(1, 130), plain.state)
        t.eq(table.concat(keys(again), ","), table.concat(keys(headed), ","))
    end)
end
