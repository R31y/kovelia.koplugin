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
    if book.required_total then snapshot.error = {code = "TOC_REFRESH_FAILED"} end
    local progress = store:getProgress(book.ref.key)
    snapshot.current = progress and Toc.ordinalOf(book.toc, progress.chapter_id)
    return snapshot
end

function Catalog.chapterRow(screens, book, snapshot, chapter)
    return {kind = "toc_chapter", ordinal = chapter.ordinal, title = chapter.title, current = snapshot.current == chapter.ordinal,
        downloaded = snapshot.downloaded_set[chapter.id], translators = snapshot.translators_by_chapter[chapter.id],
        callback = function() screens:readTarget(book, chapter.id) end}
end

local function confirm(screens, book, snapshot, ids, volume, manual)
    local download = screens.app.download
    local plan, err = download:planSummary(book, ids, snapshot.profile, volume ~= nil)
    if not plan then return screens:error(err) end
    local text = string.format("已选 %d 话 · 跳过已下载 %d 话 · 实际下载 %d 话\n%s · 每册最多 %d 话",
        plan.selected, plan.skipped_downloaded, plan.to_download, plan.packaging_desc, download.limits.max_chapters)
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

local function manualSelection(screens, book, snapshot)
    local view, rows, selected, count = nil, {}, {}, 0
    local function footer()
        return {text = "确认下载 · 已选 " .. count .. " 话", enabled = count > 0, callback = function()
            local ids = {}
            for i, chapter in ipairs(book.toc.chapters) do if selected[i] then ids[#ids + 1] = chapter.id end end
            confirm(screens, book, snapshot, ids, nil, view)
        end}
    end
    for i, chapter in ipairs(book.toc.chapters) do
        local row = Catalog.chapterRow(screens, book, snapshot, chapter)
        row.check = false
        row.callback = function()
            selected[i] = not selected[i]
            row.check = selected[i]
            count = count + (row.check and 1 or -1)
            view:replaceRow(i, row)
            view:setFooter(footer())
        end
        rows[i] = row
    end
    view = Rows:new{title = "手动勾选 · " .. screens:downloadTitle(book), back = true, rows = rows, footer = footer()}
    screens:showWindow(view)
end

local function selectRange(screens, book, snapshot, kind, n)
    if snapshot.error then return screens:error(snapshot.error) end
    local app, volume = screens.app
    if kind == "volume" then
        local chapter = book.toc.chapters[snapshot.current or 1]
        for _, v in ipairs(book.toc.volumes) do if chapter and chapter.volume_key == v.key then volume = v end end
    end
    local ids, e = app.reading:chapterSelection(app:account(), book, snapshot.profile, kind, {n = n, volume_key = volume and volume.key})
    if not ids then return screens:error(e) end
    if #ids == 0 then return screens:notify("没有可选章节") end
    confirm(screens, book, snapshot, ids, volume)
end

function Catalog.downloadMenu(screens, book, snapshot)
    if snapshot.error then return screens:error(snapshot.error) end
    local function range(kind, n) return function() selectRange(screens, book, snapshot, kind, n) end end
    screens:menu("下载范围 · " .. screens:downloadTitle(book), {
        {text = "本卷", callback = range("volume")},
        {text = "从当前章起 20 话", callback = range("next_n", 20)},
        {text = "从当前章起 50 话", callback = range("next_n", 50)},
        {text = "全部未读", callback = range("unread")},
        {text = "手动勾选", callback = function() manualSelection(screens, book, snapshot) end},
    })
end

function Catalog:_chips(width)
    if not self.book then return end
    local s = self.snapshot
    local prefix = self.book.offline_fallback and "已下载" or "当前语言可读"
    local text = s.error and Messages.text(s.error) or string.format(prefix .. " %d / %d 话 · 连续可读到第 %d 话",
        s.readable, s.total, s.contiguous_to)
    local w, h, margin = K.px(132), K.px(48), K.px(18)
    self.fill = self:_button("补齐后续 50 话", w, h, function()
        selectRange(self.screens, self.book, s, "next_n", 50)
    end, {size = 14, bold = true})
    self.layout[#self.layout + 1] = {self.fill}
    local room = width - w - 2 * margin
    return VerticalGroup:new{align = "left", HorizontalGroup:new{align = "center", K.hspace(margin),
        LeftContainer:new{dimen = Geom:new{w = room, h = h}, K.text(text, {size = 14, width = room})}, self.fill},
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
    local function reload() screens:loadWork(view, ref, true, update, book) end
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
    if book and book.toc and book.toc.volumes and book.ref.key == ref.key then
        if not book.offline_fallback and not book.required_total then screens.app.history:markSeen(ref.key, #book.toc.chapters) end
        update(book)
        view.has_data = true
        view:setNotice(book.offline_fallback and {text = "离线 · 仅显示已下载内容"} or screens:offlineNotice())
    else screens:loadWork(view, ref, false, update, book) end
    return view
end

return Catalog
