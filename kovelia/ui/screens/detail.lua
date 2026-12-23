-- A fixed action area and a variable, whole-row preview. Rounding is done per widget, never
-- on the sum of logical dimensions (notably, 44 on a Paperwhite rounds up to 93 pixels).
local K = require("kovelia.core.ui.kit")
local Rows = require("kovelia.core.ui.rows")
local Messages = require("kovelia.core.ui.messages")
local Meta = require("kovelia.domain.novelia_meta")
local Language = require("kovelia.domain.language")
local Volume = require("kovelia.domain.volume")
local Catalog = require("kovelia.ui.screens.toc")
local Downloads = require("kovelia.ui.screens.downloads")
local Center = require("ui/widget/container/centercontainer")
local Left = require("ui/widget/container/leftcontainer")
local Frame = require("ui/widget/container/framecontainer")
local H = require("ui/widget/horizontalgroup")
local V = require("ui/widget/verticalgroup")
local Geom = require("ui/geometry")
local px = K.px
local Detail = Rows:extend{}

local function slot(width, height, child, center)
    return (center and Center or Left):new{dimen = Geom:new{w = width, h = height}, child}
end
local function line(text, width, size, bold)
    return K.text(text, {size = size, width = width, bold = bold, color = bold and K.BLACK or K.MUTED})
end
local function coverage(counts)
    local parts = {}
    for _, name in ipairs(Language.TRANSLATORS) do
        local n = counts and counts[name]
        if n then parts[#parts + 1] = Meta.translators[name] .. " " .. n end
    end
    return table.concat(parts, " · ")
end
local function info(d)
    local authors, tags = {}, {}
    for i, a in ipairs(d.authors or {}) do authors[i] = type(a) == "table" and a.name or a end
    for _, list in ipairs({d.attentions or {}, d.keywords or {}}) do
        for _, tag in ipairs(list) do tags[#tags + 1] = tag end
    end
    local source = Meta.sources[d.provider_id]
    local by = #authors > 0 and "作者 " .. table.concat(authors, "、") or ""
    if source then by = by .. " · " .. source.label end
    if d.artists and #d.artists > 0 then by = by .. " · 插画 " .. table.concat(d.artists, "、") end
    if d.publisher then by = by .. " · " .. d.publisher end
    return by, table.concat(tags, "  ")
end

function Detail:_header(width)
    return slot(width, px(72) - px(1), Rows._header(self, width))
end

function Detail:_hero(w, height, original)
    local d = self.book.detail
    local cover_h = math.min(px(148), height)
    local cover_w = cover_h == px(148) and px(104) or math.floor(cover_h * 104 / 148 + 0.5)
    local room = w - cover_w - px(14)
    local by, tags = info(d)
    local meta = V:new{align = "left", K.box(Meta.workTitle(d), {width = room, size = 18, bold = true, lines = 2})}
    local function add(text)
        if not text or text == "" then return end
        local label = line(text, room, 13)
        if meta:getSize().h + px(7) + label:getSize().h > height then label:free(); return end
        meta[#meta + 1] = K.vspace(px(7))
        meta[#meta + 1] = label
        meta:resetLayout()
    end
    if original and d.title_zh then add(d.title_jp) end
    add(by); add(tags)
    self.cover_slot = K.cover{book = self.cover_book, width = cover_w, height = cover_h}
    self.cover_widgets = {{id = self.book.ref.key, widget = self.cover_slot}}
    return slot(w, height, H:new{align = "center", self.cover_slot, K.hspace(px(14)), meta})
end

function Detail:queueCovers()
    local book = self.book
    if book and book.detail.cover and not self.cover_slot.has_real_cover then
        self.screens:scheduleCovers(self, {{id = book.ref.key, cover_url = book.detail.cover}})
    end
end
function Detail:onPageChanged() self:queueCovers() end

function Detail:_statistics(w, h, compact)
    local d, parts = self.book.detail, {}
    if d.type then parts[#parts + 1] = d.type end
    parts[#parts + 1] = self.total .. " " .. self.unit
    if d.total_characters then parts[#parts + 1] = d.total_characters .. " 字" end
    local updated = d.sync_at or d.latest_publish_at
    if updated then parts[#parts + 1] = os.date("%Y-%m-%d", updated) .. " 更新" end
    local text, tr = table.concat(parts, " · "), coverage(d.counts)
    local lines = V:new{align = "left"}
    if compact and tr ~= "" then text = text .. " · " .. tr end
    lines[1] = line(text, w, compact and 12 or 15, true)
    if not compact and tr ~= "" then lines[2] = line("译文  " .. tr, w, 13) end
    return slot(w, h, lines)
end

function Detail:_progress(w)
    local n = self.current
    local ratio = n and n / self.total or 0
    local text = "未读"
    if n and self.book.toc then text = string.format("本机读到 第 %d / %d %s", n, self.total, self.unit)
    elseif n then text = "本机读到 " .. Volume.label(self.book.detail.volumes[n]) end
    local left, right = line(text, math.floor(w * 0.6), 13), line(n and math.floor(ratio * 100) .. "%" or "", px(56), 14, true)
    local gap = px(10)
    return slot(w, px(36), H:new{align = "center", left, K.hspace(gap),
        K.progressBar(w - left:getSize().w - right:getSize().w - 2 * gap, ratio), K.hspace(gap), right})
end

function Detail:favorite()
    local screens, ref = self.screens, self.book.ref
    local app = screens.app
    if not app.session:isSignedIn() or app.session:isExpired() then
        return screens:confirm("收藏保存在 Novelia 账号中，需要先登录。", function()
            screens:loginDialog(function() if not self.closed then self.reload() end end)
        end, {ok_text = "登录"})
    end
    if not app.sync:canWriteFavorites() then return end
    app.catalog:folders(function(folders, e)
        if self.closed then return end
        if not folders then return screens:error(e) end
        local choices = {}
        local function set(id)
            local intent, err = app.sync:setFavorite(ref, id)
            if not intent then return screens:error(err) end
            self:refreshBody()
            app.sync:flush(function()
                if self.closed then return end
                if not app:account():getIntent("favorite", ref.key) then self.book.detail.favored = id end
                self:refreshBody()
            end)
        end
        for _, f in ipairs(folders[ref.kind]) do
            choices[#choices + 1] = {text = f.title, callback = function() set(f.id) end}
        end
        choices[#choices + 1] = {text = "取消收藏", callback = function() set(nil) end}
        screens:menu("收藏夹", choices)
    end, {max_age = app.catalog.MAX_AGE.folders, cache_only = app:isOffline()})
end

-- A synthetic catalog describes the files available at the time it was built.
function Detail:downloadsChanged()
    if self.closed or not self.book then return end
    if not self.book.offline_fallback then return self:update(self.book) end
    local app, root = self.screens.app, self.screens.root
    local book, e = app.reading:offlineBook(app:account(), self.book.ref)
    if root and root.tab == "downloaded" and root.reload then root.reload() end
    if book then return self:update(book) end
    self.book, self.primary, self.current, self.volume_pages = nil, nil, nil, nil
    self.total, self.download_count, self.preview, self.downloaded = 0, 0, {}, {}
    self.snapshot = {readable = 0, contiguous_to = 0, downloaded_set = {}}
    self.empty_text = e.code == "NOT_CACHED" and "暂无可用的下载内容" or Messages.text(e)
    self:refreshBody()
end

local function volumeStatus(app, book)
    local pinned, profiles, errors, downloaded = {}, {}, {}, {}
    for _, pub in ipairs(app:account():listPublications(book.ref.key) or {}) do
        if pub.pinned then pinned[pub.family_key .. pub.profile_key] = true end
    end
    for i, volume in ipairs(book.detail.volumes) do
        local id = volume.volume_id
        local profile, err = app.reading:profile(book, id)
        profiles[i], errors[i] = profile, err
        downloaded[i] = profile and pinned[id .. profile.key]
    end
    return profiles, errors, downloaded
end

local function confirmVolume(screens, book, id, profile)
    local label = Volume.labelOf(book.detail, id)
    local spec = {kind = "wenku", volume_id = id, family_key = id, title = label, profile = profile}
    screens:confirm(screens:downloadTitle(book) .. "\n下载「" .. label .. "」？", function()
        local job, e = screens.app.download:enqueue(book, spec)
        if not job then return screens:error(e) end
        screens:notify("已加入下载队列")
    end, {ok_text = "下载"})
end

function Detail:volumeMenu(i)
    local screens, book = self.screens, self.book
    local id, profile = book.detail.volumes[i].volume_id, self.profiles[i]
    if not profile then return screens:error(self.errors[i]) end
    if self.downloaded[i] then
        return Downloads.remove(screens, book.ref.key, Volume.labelOf(book.detail, id), function() self:downloadsChanged() end, {volume_id = id, profile_key = profile.key})
    end
    confirmVolume(screens, book, id, profile)
end

local function volumePicker(screens, book, profiles, downloaded, detail)
    local choices = {}
    for i, v in ipairs(book.detail.volumes) do
        if detail or profiles[i] and not downloaded[i] then
            choices[#choices + 1] = {text = Volume.label(v), value = downloaded[i] and "已下载", callback = function()
                if detail then return detail:volumeMenu(i) end
                confirmVolume(screens, book, v.volume_id, profiles[i])
            end}
        end
    end
    if #choices > 0 then return screens:menu("选择卷 · " .. screens:downloadTitle(book), choices) end
end

function Detail.openDownload(screens, book)
    if book.toc then
        local snapshot = Catalog.snapshot(screens.app, book)
        if snapshot.error then return end
        for _, chapter in ipairs(book.toc.chapters) do
            if not snapshot.downloaded_set[chapter.id] then
                return Catalog.downloadMenu(screens, book, snapshot)
            end
        end
    else
        local profiles, _, downloaded = volumeStatus(screens.app, book)
        return volumePicker(screens, book, profiles, downloaded)
    end
end

function Detail:_actions(w)
    local book, screens = self.book, self.screens
    local app, ref = screens.app, book.ref
    local group, focus, gap = H:new{align = "center"}, {}, px(6)
    local count = book.toc and 4 or 3
    local width = math.floor((w - (count - 1) * gap) / count)
    self.buttons = {}
    local function add(key, title, sub, fn)
        local lines = V:new{align = "center", line(title, width - px(8), 15, true)}
        if sub then lines[2] = line(sub, width - px(8), 12) end
        local border = px(1)
        local button = Frame:new{padding = 0, margin = 0, bordersize = border, radius = px(4), color = K.BLACK,
            slot(width - 2 * border, px(52) - 2 * border, lines, true)}
        if fn then
            button = K.tap(button, function() if not self.closed then fn() end end)
            focus[#focus + 1] = button
        end
        button.text, button.subtitle = title, sub
        self.buttons[key] = button
        if #group > 0 then group[#group + 1] = K.hspace(gap) end
        group[#group + 1] = button
    end
    if book.toc then add("toc", "目录", self.total .. " 话", function() screens:openToc(ref, book) end) end
    add("download", "下载", "已下 " .. self.download_count .. " " .. self.unit, function()
        if book.toc then return Catalog.downloadMenu(screens, book, self.snapshot) end
        return volumePicker(screens, book, self.profiles, self.downloaded, self)
    end)
    local pending, folder = app.sync:pendingFavorite(ref), book.detail.favored
    if pending then folder = pending.folder_id end
    local subtitle = folder and app.catalog:folderName(ref.kind, folder)
    if pending then subtitle = (subtitle and subtitle .. " · " or "") .. "待发送" end
    local signed = app.session:isSignedIn() and not app.session:isExpired()
    add("favorite", folder and "★ 已收藏" or "收藏", subtitle, (not signed or app.sync:canWriteFavorites())
        and function() self:favorite() end or nil)
    local comments = app.catalog:commentCount(ref)
    add("comments", "评论", comments and comments .. " 条", function()
        screens:openComments(ref, book, function() if not self.closed then self:refreshBody() end end)
    end)
    self.layout[#self.layout + 1] = focus
    return group
end

function Detail:more()
    local screens, book = self.screens, self.book
    if not book then return end
    local app, ref = screens.app, book.ref
    local function language()
        local settings = require("kovelia.ui.screens.settings")
        local function reload() self:update(book) end
        screens:menu("语言与译源", {{text = "阅读语言", callback = function() settings.language(screens, ref.kind, reload) end},
            {text = "优先译源", callback = function() settings.translators(screens, ref.kind, reload) end}})
    end
    local function cache()
        local usage, e = app:account():storageSummary()
        if not usage then return screens:error(e) end
        local b = usage.by_book[ref.key]
        local bytes = b and b.downloaded_bytes + b.archived_bytes + b.prefetch_bytes or 0
        local readable = self.snapshot and self.snapshot.readable or self.download_count
        screens:menu("缓存信息", {{text = string.format("出版物 %d · 归档 %d · 共 %s", b and b.file_count or 0,
            b and b.archived_count or 0, Downloads.size(bytes))}, {text = "离线可读 " .. readable .. " " .. self.unit},
            {text = "删除本书已下载内容", callback = function()
                Downloads.remove(screens, ref.key, Meta.workTitle(book), function() self:downloadsChanged() end)
            end}})
    end
    screens:menu("更多", {{text = "语言与译源", callback = language},
        {text = "更新已下载内容", callback = function() Downloads.update(screens, book) end},
        {text = "缓存信息", callback = cache}})
end

function Detail:read(i, resume)
    local book = self.book
    if self.conflict and resume then return self.screens:resolveConflict(book, self.conflict) end
    if self.total == 0 then return self.screens:error("NO_CHAPTER") end
    local id = book.toc and book.toc.chapters[i].id or book.detail.volumes[i].volume_id
    if resume and i == self.current then return self.screens:resumeBook(book) end
    self.screens:readTarget(book, id, resume and self.original_only)
end

function Detail:_primary(w)
    local mode = (self.book.fixed_profile or self.screens.app:languageSettings()).mode
    for _, m in ipairs(Meta.modes) do if mode == m[1] then mode = m[2] end end
    local start = self.current or 1
    if self.book.downloaded_ordinals and not self.snapshot.downloaded_set[self.book.toc.chapters[start].id] then
        start = self.book.downloaded_ordinals[1]
    end
    local enabled, label = self.total > 0
    self.original_only = false
    if self.book.toc then
        label = start == self.current and ("继续阅读 · 第 " .. self.current .. " " .. self.unit) or "开始阅读"
        local profile, err = self.screens.app.reading:profile(self.book)
        if profile then label = label .. " · " .. mode
        elseif err.code == "NO_SELECTED_TRANSLATION" and next(self.book.detail.counts or {})
            and not next(Language.availableFromCounts(self.book.detail.counts)) then
            self.original_only = true
            label = (start == self.current and "继续读日文原文 · 第 " .. self.current .. " " .. self.unit or "读日文原文") .. "（还没有中文译文）"
        end
    else
        -- The first volume that can be read, by its own name: the list starts with whatever was sorted first.
        if not self.current then
            start = nil
            for i = 1, self.total do if self.profiles[i] then start = i; break end end
        end
        if start then
            label = (start == self.current and "继续阅读 · " or "开始阅读 · ") .. Volume.label(self.book.detail.volumes[start]) .. " · " .. mode
        else
            local err = self.errors[1]
            enabled, label = false, err and err.code ~= "NO_VOLUME_TRANSLATION" and Messages.text(err) or "还没有中文译文"
        end
    end
    self.primary = K.primaryButton{width = w, height = px(56) - 2 * px(2), text = label,
        show_parent = self, enabled = enabled, callback = function() if not self.closed then self:read(start, true) end end}
    return self.primary
end

function Detail:_bottom(w)
    local book, screens = self.book, self.screens
    local d, side = book.detail, px(116)
    local text = d.intro_zh or d.intro_jp or d.intro or ""
    if text == "" then text = "暂无简介" end
    local room = book.toc and w - side or w
    self.intro = K.tap(slot(room, px(44), line("简介  " .. text:gsub("%s+", " "), room - px(6), 13)),
        function() screens:fullText("作品简介", text) end)
    local row = {self.intro}
    if book.toc then
        self.all = self:_button("全部 " .. self.total .. " 话 ›", side, px(44), function() screens:openToc(book.ref, book) end,
            {size = 14, bold = true})
        row[2] = self.all
    end
    self.layout[#self.layout + 1] = row
    return H:new{align = "center", unpack(row)}
end

function Detail:pageCount() return self.volume_pages or 1 end
function Detail:needsPager(_, height)
    return self.book and not self.book.toc and self.total * px(44) > height - px(168) - px(56) - px(36) - px(56) - px(52) - px(44)
end

function Detail:renderBody(width, height)
    local book, screens = self.book, self.screens
    if not book then return slot(width, height, K.text(self.empty_text), true) end
    local w, hit = width - 2 * px(18), px(44)
    local primary = self:_primary(w)
    local room = height - primary:getSize().h - px(52) - px(36) - hit - (self.conflict and hit or 0)
    local hero, stats = px(168), px(56)
    local original = room >= hero + stats + hit
    if not original then hero = px(148) end
    local compact = room < hero + stats + hit
    if compact then stats = px(28); hero = math.min(hero, room - stats - hit) end
    local capacity = math.max(1, math.floor((room - hero - stats) / hit))
    self.show_original, self.compact_stats = original, compact
    local group = V:new{align = "left", self:_hero(w, hero, original), self:_statistics(w, stats, compact), self:_progress(w)}
    if self.conflict then
        self.conflict_button = self:_button(screens:conflictText(book.ref, self.conflict) .. " · 选择进度 ›", w, hit,
            function() self:read(self.current, true) end, {size = 14, bold = true})
        group[#group + 1] = self.conflict_button
        self.layout[#self.layout + 1] = {self.conflict_button}
    end
    group[#group + 1] = primary
    self.layout[#self.layout + 1] = {primary}
    local gap = math.min(px(6), math.max(0, room - hero - stats - capacity * hit))
    group[#group + 1] = K.vspace(gap)
    group[#group + 1] = self:_actions(w)
    self.preview = {}
    local first = math.max(1, math.min((self.current or 1) - (capacity == 1 and 0 or 1), self.total - capacity + 1))
    if not book.toc then
        self.volume_pages = math.max(1, math.ceil(self.total / capacity))
        self.page = math.min(self.page, self.volume_pages)
        first = (self.page - 1) * capacity + 1
    end
    local ordinals = book.downloaded_ordinals
    if ordinals then first = 1 end
    for index = first, math.min(first + capacity - 1, ordinals and #ordinals or self.total) do
        local i = ordinals and ordinals[index] or index
        local row
        if book.toc then
            row = self:_tocChapter(Catalog.chapterRow(screens, book, self.snapshot, book.toc.chapters[i]), w)
        else
            local volume = book.detail.volumes[i]
            local err, most = self.errors[i], 0
            for _, n in pairs(volume.counts or {}) do most = math.max(most, n) end
            local label = self.downloaded[i] and "已下载" or err and (err.code == "NO_VOLUME_TRANSLATION" and "暂无译文" or Messages.text(err))
                or volume.total and most > 0 and most < volume.total and "已译 " .. most .. " / " .. volume.total or ""
            local side = math.floor(w * (err and err.code ~= "NO_VOLUME_TRANSLATION" and 0.55 or 0.25))
            local title = K.text(Volume.label(volume), {size = 15, width = w - side - px(8), bold = i == self.current,
                color = (self.profiles[i] or self.downloaded[i]) and K.BLACK or K.MUTED})
            row = K.tap(H:new{align = "center", slot(w - side, hit, title), slot(side, hit, line(label, side, 12))},
                function() self:read(i) end, function() self:volumeMenu(i) end)
        end
        row.ordinal = i
        self.preview[#self.preview + 1] = row
        self.layout[#self.layout + 1] = {row}
        group[#group + 1] = row
    end
    group[#group + 1] = K.vspace(height - hit - group:getSize().h)
    group[#group + 1] = self:_bottom(w)
    group:resetLayout()
    return Frame:new{width = width, height = height, padding = 0, padding_left = px(18), margin = 0, bordersize = 0, group}
end

function Detail:update(book)
    if self.closed then return end
    local app, ref, d = self.screens.app, book.ref, book.detail
    local store = app:account()
    self.book, self.download_count = book, 0
    if book.toc then
        self.snapshot = Catalog.snapshot(app, book)
        self.current, self.total, self.unit = self.snapshot.current, #book.toc.chapters, "话"
        for _ in pairs(self.snapshot.downloaded_set) do self.download_count = self.download_count + 1 end
        self.conflict = not app:isOffline() and app.sync:conflict(ref)
    else
        self.current, self.total, self.unit = nil, #d.volumes, "卷"
        self.profiles, self.errors, self.downloaded = volumeStatus(app, book)
        local target = self.screens:resumeTarget(store:getProgress(ref.key))
        for i, volume in ipairs(d.volumes) do
            if volume.volume_id == target then self.current = i end
            if self.downloaded[i] then self.download_count = self.download_count + 1 end
        end
    end
    self.cover_book = {ref = ref, title_zh = d.title_zh, title_jp = d.title_jp, type = d.type,
        total = book.toc and self.total, cover = d.cover}
    self:refreshBody()
    self:queueCovers()
end

function Detail.open(screens, ref)
    local view
    local function render(book) view:update(book) end
    local function reload() screens:loadWork(view, ref, true, render) end
    view = Detail:new{title = "作品详情", back = true, screens = screens, reload = reload, no_pager = ref.kind == "web",
        empty_text = "正在加载…", actions = {{key = "refresh", text = "刷新", icon = "refresh", callback = reload},
            {key = "more", text = "…", callback = function() view:more() end}}}
    local unsubscribe = screens.app:onDownloadChange(function(job)
        if view.book and job and job.book_key == ref.key and (job.state == "done" or job.state == "partial") then view:downloadsChanged() end
    end)
    view.on_close = function() unsubscribe(); screens.app.covers:drop(view) end
    screens:showWindow(view)
    screens:loadWork(view, ref, false, render)
    return view
end

return Detail
