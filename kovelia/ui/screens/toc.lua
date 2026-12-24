-- The catalog and the detail preview share the same per-profile snapshot and chapter rows.
local Rows = require("kovelia.core.ui.rows")
local K = require("kovelia.core.ui.kit")
local Toc = require("kovelia.domain.toc")
local Messages = require("kovelia.core.ui.messages")
local VerticalGroup = require("ui/widget/verticalgroup")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local LeftContainer = require("ui/widget/container/leftcontainer")
local Geom = require("ui/geometry")
local Catalog = Rows:extend{}

function Catalog.snapshot(app, book)
    local store = app:account()
    local profile, err = app.reading:profile(book)
    local snapshot
    if book.offline_fallback then
        snapshot = {downloaded_set = {}, translators_by_chapter = store:fragmentTranslators(book.ref.key) or {},
            total = #book.toc.chapters, readable = #book.downloaded_ordinals, contiguous_to = 0}
        for _, ordinal in ipairs(book.downloaded_ordinals) do
            snapshot.downloaded_set[book.toc.chapters[ordinal].id] = true
            if ordinal == snapshot.contiguous_to + 1 then snapshot.contiguous_to = ordinal end
        end
    elseif profile then snapshot, err = app.reading:offlineSummary(store, book, profile) end
    snapshot = snapshot or {downloaded_set = {}, translators_by_chapter = {}}
    snapshot.profile, snapshot.error = profile, err
    local progress = store:getProgress(book.ref.key)
    -- Downloaded is what the rows mark; chapters kept only by reading count for reading without a network.
    snapshot.downloaded = 0
    for _, chapter in ipairs(book.toc.chapters) do if snapshot.downloaded_set[chapter.id] then snapshot.downloaded = snapshot.downloaded + 1 end end
    -- Never read on this device: continue where the site says. Starting over at the first chapter would
    -- send that chapter to the site and rewind its record.
    local site = not progress and book.detail.last_read_chapter_id
    snapshot.current = Toc.ordinalOf(book.toc, site or progress and progress.chapter_id)
    snapshot.from_site = site and snapshot.current ~= nil
    return snapshot
end

function Catalog.chapterRow(screens, book, snapshot, chapter)
    return {kind = "toc_chapter", ordinal = chapter.ordinal, title = chapter.title, date = chapter.created_at, current = snapshot.current == chapter.ordinal,
        downloaded = snapshot.downloaded_set[chapter.id], translators = snapshot.translators_by_chapter[chapter.id],
        callback = function() screens:readTarget(book, chapter.id) end}
end

local function confirm(screens, book, snapshot, ids, volume, manual)
    local download = screens.app.download
    local plan, err = download:planSummary(book, ids, snapshot.profile, volume ~= nil)
    if not plan then return screens:error(err) end
    local text = plan.to_download == 0 and "所选章节都已经下载。" or "将下载 " .. plan.to_download .. " 话"
    if plan.skipped_downloaded > 0 and plan.to_download > 0 then text = text .. "\n另外 " .. plan.skipped_downloaded .. " 话已经下载，不会重复。" end
    if plan.file_count > 1 then text = text .. "\n章节较多，会分成 " .. plan.file_count .. " 个文件。" end
    text = screens:downloadTitle(book) .. "\n" .. text
    if plan.to_download == 0 then return screens:info(text) end
    screens:confirm(text, function()
        local selected = {}
        for _, slice in ipairs(plan.slices) do
            for _, item in ipairs(slice) do selected[#selected + 1] = item.entry end
        end
        local job, e = download:enqueue(book, {kind = volume and "volume" or "range", profile = snapshot.profile,
            title = volume and volume.title or ("自选 " .. #selected .. " 话"), family_key = volume and volume.key,
            chapter_ids = volume and ids or selected})
        if not job then return screens:error(e) end
        if manual then manual:close() end
        screens:notify("已加入下载队列")
    end, {ok_text = "加入下载队列"})
end

-- Tap single chapters, or "选一段" and then the first and the last one. What is on the device already is
-- shown but cannot be chosen again.
local function manualSelection(screens, book, snapshot)
    local view, rows, selected, count, from = nil, {}, {}, 0, nil
    local footer
    local function set(i, on)
        if snapshot.downloaded_set[book.toc.chapters[i].id] or (selected[i] or false) == on then return end
        selected[i], count = on, count + (on and 1 or -1)
        rows[i].check = on
        view:replaceRow(i, rows[i])
    end
    local function ranging(value)
        from = value
        view:setToolbarText("range", from == nil and "选一段" or from and "再点最后一话" or "请点第一话")
    end
    footer = function()
        return {text = count > 0 and "下载已选的 " .. count .. " 话" or "还没有选择", enabled = count > 0, callback = function()
            local ids = {}
            for i, chapter in ipairs(book.toc.chapters) do if selected[i] then ids[#ids + 1] = chapter.id end end
            confirm(screens, book, snapshot, ids, nil, view)
        end}
    end
    local function tapped(i)
        if from == nil then set(i, not selected[i])
        elseif from == false then
            set(i, true)
            ranging(i)
        else
            for n = math.min(from, i), math.max(from, i) do set(n, true) end
            ranging(nil)
        end
        view:setFooter(footer())
    end
    for i, chapter in ipairs(book.toc.chapters) do
        local row = Catalog.chapterRow(screens, book, snapshot, chapter)
        if snapshot.downloaded_set[chapter.id] then row.callback = function() if from ~= nil then tapped(i) end end
        else
            row.check = false
            row.callback = function() tapped(i) end
        end
        rows[i] = row
    end
    view = Rows:new{title = "自己选 · " .. screens:downloadTitle(book), back = true, rows = rows, footer = footer(), toolbar = {
        {key = "range", text = "选一段", callback = function()
            -- nil: not choosing a range, false: waiting for its first chapter.
            if from == nil then ranging(false) else ranging(nil) end
        end},
        {key = "clear", text = "清空", callback = function()
            for i in pairs(selected) do if selected[i] then set(i, false) end end
            ranging(nil)
            view:setFooter(footer())
        end}}}
    screens:showWindow(view)
    if snapshot.current then view:goToIndex(snapshot.current) end
end

local function currentVolume(book, snapshot)
    local chapter = book.toc.chapters[snapshot.current or 1]
    for _, v in ipairs(book.toc.volumes) do if chapter and chapter.volume_key == v.key then return v end end
end

local function selectRange(screens, book, snapshot, kind, n)
    if snapshot.error then return screens:error(snapshot.error) end
    local app, volume = screens.app, kind == "volume" and currentVolume(book, snapshot) or nil
    local ids, e = app.reading:chapterSelection(app:account(), book, snapshot.profile, kind, {n = n, volume_key = volume and volume.key})
    if not ids then return screens:error(e) end
    if #ids == 0 then return screens:notify("没有可选章节") end
    confirm(screens, book, snapshot, ids, volume)
end

function Catalog.downloadMenu(screens, book, snapshot)
    if snapshot.error then return screens:error(snapshot.error) end
    local total, current, volume = #book.toc.chapters, snapshot.current, currentVolume(book, snapshot)
    local items = {}
    local function add(text, first, last, kind, n)
        if first > last then return end
        items[#items + 1] = {text = text, value = first == last and "第 " .. first .. " 话" or "第 " .. first .. "～" .. last .. " 话",
            callback = function() selectRange(screens, book, snapshot, kind, n) end}
    end
    local start = current or 1
    for _, n in ipairs({20, 50}) do
        if n == 20 or total - start + 1 > 20 then
            add((current and "从当前话起 " or "前 ") .. math.min(n, total - start + 1) .. " 话", start, math.min(total, start + n - 1), "next_n", n)
        end
    end
    if volume then add("本卷", volume.first_ordinal, volume.last_ordinal, "volume") end
    add("全部未读", (current or 0) + 1, total, "unread")
    items[#items + 1] = {text = "自己选", more = true, callback = function() manualSelection(screens, book, snapshot) end}
    return screens:menu("下载范围 · " .. screens:downloadTitle(book), items)
end

function Catalog:_chips(width)
    if not self.book then return end
    local s = self.snapshot
    local text = s.error and Messages.text(s.error) or string.format("已下载 %d / %d 话", s.downloaded, s.total)
    if not s.error and s.contiguous_to > 0 then text = text .. " · 断网可连续读到第 " .. s.contiguous_to .. " 话" end
    local h, margin = K.px(34), K.px(18)
    local room = width - 2 * margin
    return VerticalGroup:new{align = "left", HorizontalGroup:new{align = "center", K.hspace(margin),
        LeftContainer:new{dimen = Geom:new{w = room, h = h}, K.text(text, {size = 14, width = room})}},
        self:_toolbar(width)}
end

function Catalog:populate(rebuild)
    local rows, headings, positions = {}, {}, {}
    local volumes = self.book.toc.volumes
    for i = 1, #volumes do
        local v = volumes[self.reverse and #volumes + 1 - i or i]
        headings[v.key] = #rows + 1
        rows[#rows + 1] = {section_toggle = true, text = v.title, collapsed = self.collapsed[v.key],
            value = #v.chapter_ids .. " 话", callback = function()
                self.collapsed[v.key] = not self.collapsed[v.key]
                self:populate()
                self:goToIndex(self.headings[v.key])
            end}
        if not self.collapsed[v.key] then
            for j = 1, #v.chapter_ids do
                local ordinal = self.reverse and v.last_ordinal - j + 1 or v.first_ordinal + j - 1
                positions[ordinal] = #rows + 1
                rows[#rows + 1] = Catalog.chapterRow(self.screens, self.book, self.snapshot, self.book.toc.chapters[ordinal])
            end
        end
    end
    self.rows, self.headings, self.positions = rows, headings, positions
    if rebuild then self:refresh() else self:refreshBody() end
end

function Catalog.open(screens, ref, book)
    local view
    local function update(value)
        view.book, view.snapshot = value, Catalog.snapshot(screens.app, value)
        view.empty_text = "暂无章节"
        view:populate(true)
    end
    local function reload() screens:loadWork(view, ref, true, update) end
    local function locate()
        local ordinal = view.snapshot.current or 1
        local chapter = view.book.toc.chapters[ordinal]
        if not chapter then return end
        if view.collapsed[chapter.volume_key] then view.collapsed[chapter.volume_key] = nil; view:populate() end
        view:goToIndex(view.positions[ordinal], true)
    end
    local function jump()
        local choices = {}
        for _, volume in ipairs(view.book.toc.volumes) do
            choices[#choices + 1] = {text = volume.title, callback = function() view:goToIndex(view.headings[volume.key], true) end}
        end
        screens:menu("分卷", choices)
    end
    view = Catalog:new{title = "目录", back = true, screens = screens, collapsed = {}, reload = reload, empty_text = "正在加载…",
        actions = {{key = "refresh", text = "刷新", icon = "refresh", callback = reload}}, toolbar = {
            {key = "sort", text = "正序", callback = function()
                view.reverse, view.page = not view.reverse, 1
                view:setToolbarText("sort", view.reverse and "倒序" or "正序")
                view:populate()
            end}, {key = "locate", text = "定位当前", callback = locate}, {key = "volume", text = "分卷", callback = jump},
            {key = "download", text = "下载", callback = function() Catalog.downloadMenu(screens, view.book, view.snapshot) end},
        }}
    view.on_close = screens.app:onDownloadChange(function(job)
        if view.book and job and job.book_key == ref.key and (job.state == "done" or job.state == "partial") then
            update(view.book)
        end
    end)
    screens:showWindow(view)
    screens:loadWork(view, ref, false, update, book)
    return view
end

return Catalog
