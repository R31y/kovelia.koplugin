-- Not read yet: what the story is about comes first. Being read: where to go on. Every block is measured
-- and the remaining height handed out in whole rows, never computed from logical sizes (44 on a
-- Paperwhite rounds up to 93 pixels).
local K = require("kovelia.core.ui.kit")
local Rows = require("kovelia.core.ui.rows")
local Messages = require("kovelia.core.ui.messages")
local Meta = require("kovelia.domain.novelia_meta")
local Language = require("kovelia.domain.language")
local Volume = require("kovelia.domain.volume")
local Browse = require("kovelia.domain.browse")
local Search = require("kovelia.ui.screens.search")
local Catalog = require("kovelia.ui.screens.toc")
local Downloads = require("kovelia.ui.screens.downloads")
local Center = require("ui/widget/container/centercontainer")
local Left = require("ui/widget/container/leftcontainer")
local Right = require("ui/widget/container/rightcontainer")
local Overlap = require("ui/widget/overlapgroup")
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
local function join(...)
    local out = {}
    for i = 1, select("#", ...) do
        local value = select(i, ...)
        if value and value ~= "" then out[#out + 1] = value end
    end
    return table.concat(out, " · ")
end
local function byline(d)
    local authors = {}
    for i, a in ipairs(d.authors or {}) do authors[i] = type(a) == "table" and a.name or a end
    local source = Meta.sources[d.provider_id]
    return join(table.concat(authors, "、"), source and source.label,
        d.artists and #d.artists > 0 and "插画 " .. table.concat(d.artists, "、"), d.publisher)
end
local function siteTags(d)
    local out, seen = {}, {}
    for _, list in ipairs({d.attentions or {}, d.keywords or {}}) do
        for _, tag in ipairs(list) do
            if tag ~= "" and tag ~= "オリジナル" and not seen[tag] then seen[tag] = true; out[#out + 1] = tag end
        end
    end
    return out
end
local function introText(d)
    local out = {}
    -- Some sources lost their line breaks; a gap after a full stop is where one was.
    local source = (d.intro_zh or d.intro_jp or d.intro or ""):gsub("　", " "):gsub("。 +", "。\n")
    for text in source:gmatch("[^\r\n]+") do
        text = text:match("^%s*(.-)%s*$")
        if text ~= "" then out[#out + 1] = "　　" .. text end
    end
    return table.concat(out, "\n")
end

-- The page is about the book, so its title is the heading.
function Detail:_header(width)
    local title = self.title
    self.title = " "
    local header = Rows._header(self, width)
    self.title = title
    return header
end

function Detail:_hero(w)
    local d = self.book.detail
    local cover = not self.book.toc
    local cover_w, cover_h, gap = px(104), px(148), px(14)
    local room = cover and w - cover_w - gap or w
    local meta = V:new{align = "left", K.box(Meta.workTitle(d), {width = room, size = 21, bold = true, lines = 2})}
    local function add(text, size, color)
        if not text or text == "" then return end
        meta[#meta + 1] = K.vspace(px(5))
        meta[#meta + 1] = K.text(text, {size = size, width = room, color = color})
    end
    if d.title_zh and d.title_jp ~= d.title_zh then add(d.title_jp, 13, K.MUTED) end
    self.byline, self.statistics = byline(d), self:_statistics()
    add(self.byline, 14); add(self.statistics, 14)
    if not cover then
        self.cover_slot, self.cover_widgets = nil, {}
        return meta
    end
    self.cover_slot = K.cover{book = self.cover_book, width = cover_w, height = cover_h}
    self.cover_widgets = {{id = self.book.ref.key, widget = self.cover_slot}}
    return slot(w, math.max(cover_h, meta:getSize().h), H:new{align = "center", self.cover_slot, K.hspace(gap), meta})
end

function Detail:queueCovers()
    local book = self.book
    if book and self.cover_slot and book.detail.cover and not self.cover_slot.has_real_cover then
        self.screens:scheduleCovers(self, {{id = book.ref.key, cover_url = book.detail.cover}})
    end
end
function Detail:onPageChanged() self:queueCovers() end

function Detail:_statistics()
    local d, now = self.book.detail, self.screens.app.clock()
    local updated = self.book.toc and self.book.toc.updated_at or d.latest_publish_at or d.sync_at
    local chars = d.total_characters
    if updated then
        local days = math.floor((now - updated) / 86400)
        updated = (days < 1 and "今天" or days < 30 and days .. " 天前" or os.date("%Y-%m-%d ", updated)) .. "更新"
    end
    return join(d.type, self.total .. " " .. self.unit,
        chars and (chars >= 10000 and "约 " .. math.floor(chars / 10000 + 0.5) .. " 万字" or chars .. " 字"), updated)
end

function Detail:_progress(w)
    local n = self.current
    local text = self.book.toc and string.format("读到第 %d / %d %s", n, self.total, self.unit)
        or "读到 " .. Volume.label(self.book.detail.volumes[n])
    local ratio, gap = self.ratio, px(10)
    local left, right = line(text, math.floor(w * 0.6), 13), line(math.floor(ratio * 100) .. "%", px(56), 14, true)
    return slot(w, px(32), H:new{align = "center", left, K.hspace(gap),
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
    local group, focus, gap = H:new{align = "center"}, {}, px(1)
    local count = book.toc and 4 or 3
    local width = math.floor((w - (count - 1) * gap) / count)
    self.buttons = {}
    local function add(key, title, sub, fn)
        local lines = V:new{align = "center", line(title, width - px(8), 15, true)}
        if sub then lines[2] = line(sub, width - px(8), 12) end
        local button = Frame:new{padding = 0, margin = 0, bordersize = 0, slot(width, px(52), lines, true)}
        if fn then
            button = K.tap(button, function() if not self.closed then fn() end end)
            focus[#focus + 1] = button
        end
        button.text, button.subtitle = title, sub
        self.buttons[key] = button
        if #group > 0 then group[#group + 1] = K.rule(gap, {h = px(30)}) end
        group[#group + 1] = button
    end
    local pending, folder = app.sync:pendingFavorite(ref), book.detail.favored
    if pending then folder = pending.folder_id end
    local subtitle = folder and app.catalog:folderName(ref.kind, folder)
    if pending then subtitle = (subtitle and subtitle .. " · " or "") .. "待发送" end
    local signed = app.session:isSignedIn() and not app.session:isExpired()
    add("favorite", folder and "★ 已收藏" or "收藏", subtitle, (not signed or app.sync:canWriteFavorites())
        and function() self:favorite() end or nil)
    add("download", "下载", self.download_count > 0 and "已下 " .. self.download_count .. " " .. self.unit, function()
        if book.toc then return Catalog.downloadMenu(screens, book, self.snapshot) end
        return volumePicker(screens, book, self.profiles, self.downloaded, self)
    end)
    if book.toc then add("toc", "目录", self.total .. " 话", function() screens:openToc(ref, book) end) end
    local comments = app.catalog:commentCount(ref)
    add("comments", "评论", comments and comments .. " 条", function()
        screens:openComments(ref, book, function() if not self.closed then self:refreshBody() end end)
    end)
    self.layout[#self.layout + 1] = focus
    return V:new{align = "left", group, K.rule(w)}
end

function Detail:showIntro()
    local text = introText(self.book.detail)
    self.screens:fullText("作品简介", text ~= "" and text or "暂无简介")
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
        screens:menu("缓存信息", {{text = string.format("文件 %d 个 · 共 %s", b and b.file_count or 0, Downloads.size(bytes))}, {text = "离线可读 " .. readable .. " " .. self.unit},
            {text = "删除本书已下载内容", callback = function()
                Downloads.remove(screens, ref.key, Meta.workTitle(book), function() self:downloadsChanged() end)
            end}})
    end
    local translated = coverage(book.detail.counts)
    screens:menu("更多", {{text = "作品简介", callback = function() self:showIntro() end},
        {text = "语言与译源", subtitle = translated ~= "" and "网站译文：" .. translated or nil, more = true, callback = language},
        {text = "更新已下载内容", callback = function() Downloads.update(screens, book) end},
        {text = "缓存信息", callback = cache}})
end

function Detail:read(i, resume)
    local book = self.book
    if self.conflict and resume then return self.screens:resolveConflict(book, self.conflict) end
    if self.total == 0 then return self.screens:error("NO_CHAPTER") end
    local id = book.toc and book.toc.chapters[i].id or book.detail.volumes[i].volume_id
    if resume and i == self.current and not self.from_site then return self.screens:resumeBook(book) end
    self.screens:readTarget(book, id, resume and self.original_only)
end

-- How much of the work the selected language covers, below the main button.
function Detail:_coverage()
    local settings = self.book.fixed_profile or self.screens.app:languageSettings()
    local text = settings.mode
    for _, m in ipairs(Meta.modes) do if m[1] == settings.mode then text = m[2] end end
    local counts, most = self.book.detail.counts, 0
    if settings.mode == "ja" or not self.book.toc or not counts then return text end
    for _, name in ipairs(settings.translators or {}) do most = math.max(most, counts[name] or 0) end
    if most > 0 and most < self.total then text = text .. " · 已译 " .. most .. " / " .. self.total .. " 话" end
    return text
end

function Detail:_primary(w)
    local start = self.current or 1
    if self.book.downloaded_ordinals and not self.snapshot.downloaded_set[self.book.toc.chapters[start].id] then
        start = self.book.downloaded_ordinals[1]
    end
    local enabled, sub = self.total > 0, self:_coverage()
    local label
    self.original_only = false
    if self.book.toc then
        local again = start == self.current
        local profile, err = self.screens.app.reading:profile(self.book)
        if not profile and err.code == "NO_SELECTED_TRANSLATION" and next(self.book.detail.counts or {})
            and not next(Language.availableFromCounts(self.book.detail.counts)) then
            self.original_only = true
            label, sub = again and "继续读日文原文 · 第 " .. start .. " 话" or "读日文原文", "还没有中文译文"
        else
            label = again and "继续读第 " .. start .. " 话" or "从第 " .. start .. " 话开始读"
            if again then sub = self.local_mode or self.resumes_original and "日文原文" or sub end
            if again and self.from_site then sub = sub .. " · 网站记录" end
        end
        if not enabled then label, sub = "还没有章节", nil end
    else
        -- The first volume that can be read, by its own name: the list starts with whatever was sorted first.
        if not self.current then
            start = nil
            for i = 1, self.total do if self.profiles[i] then start = i; break end end
        end
        if start then
            label = (start == self.current and "继续读 " or "开始读 ") .. Volume.label(self.book.detail.volumes[start])
            if self.local_mode then sub = self.local_mode
            elseif self.local_missing then enabled, sub = false, "本机没有可以读的文件"
            elseif not self.profiles[start] then enabled, sub = false, self.errors[start] and Messages.text(self.errors[start]) end
        else
            local err = self.errors[1]
            enabled, sub = false, nil
            label = err and err.code ~= "NO_VOLUME_TRANSLATION" and Messages.text(err) or "还没有中文译文"
        end
    end
    self.primary = K.primaryButton{width = w, height = px(60) - 2 * px(2), text = label, subtext = sub,
        show_parent = self, enabled = enabled, callback = function() if not self.closed then self:read(start, true) end end}
    return self.primary
end

-- As many whole tags as fit into `lines` lines; a tag searches for works like this one.
function Detail:_tags(w, lines)
    local tags, group, row, used = siteTags(self.book.detail), V:new{align = "left"}, nil, 0
    local gap = px(6)
    for _, tag in ipairs(tags) do
        local callback = Search.isTag(tag) and function()
            if not self.closed then self.screens:openTag(self.book.ref.kind, tags, tag) end
        end or nil
        local chip = K.chip(Browse.tag(tag), false, callback, 13)
        local size = chip:getSize().w
        if size > w then chip:free()
        else
            if not row or used + gap + size > w then
                if #group == lines then chip:free(); break end
                row, used = H:new{}, -gap
                group[#group + 1] = row
                self.tag_focus[#group] = {}
            end
            if #row > 0 then row[#row + 1] = K.hspace(gap) end
            row[#row + 1] = chip
            chip.tag = tag
            if callback then table.insert(self.tag_focus[#group], chip) end
            used = used + gap + size
        end
    end
    return #group > 0 and group or nil
end

-- At most `lines` lines within `height`; nil when not even two lines fit.
function Detail:_intro(w, height, lines)
    local text = introText(self.book.detail)
    if text == "" then return end
    local pad, more_h = px(8), px(24)
    local line_h = math.ceil(K.face(15).size * 1.35)
    lines = math.min(lines, math.floor((height - 2 * pad - more_h) / line_h))
    if lines < 2 then return end
    local box = K.box(text, {width = w, size = 15, lines = lines})
    local block = V:new{align = "left", K.vspace(pad), box}
    self.intro_cut = #box.vertical_string_list > box.lines_per_page
    if self.intro_cut then block[3] = slot(w, more_h, K.text("展开全文 ›", {size = 13, bold = true})) end
    block[#block + 1] = K.vspace(pad)
    if block:getSize().h < px(44) then block[#block + 1] = K.vspace(px(44) - block:getSize().h); block:resetLayout() end
    self.intro = K.tap(block, function() if not self.closed then self:showIntro() end end)
    return self.intro
end

function Detail:_volumeRow(i, w)
    local hit, volume = px(44), self.book.detail.volumes[i]
    local err, most = self.errors[i], 0
    for _, n in pairs(volume.counts or {}) do most = math.max(most, n) end
    local label = self.downloaded[i] and "✓ 已下载" or err and (err.code == "NO_VOLUME_TRANSLATION" and "暂无译文" or Messages.text(err))
        or volume.total and most > 0 and most < volume.total and "已译 " .. most .. " / " .. volume.total or ""
    if i == self.current then label = "读到这里" .. (label ~= "" and " · " or "") .. label end
    local value = K.text(label, {size = 12, color = K.MUTED, width = math.floor(w * 0.55)})
    local title = K.text(Volume.label(volume), {size = 15, width = w - value:getSize().w - px(10), bold = i == self.current,
        color = (self.profiles[i] or self.downloaded[i]) and K.BLACK or K.MUTED})
    local d = Geom:new{w = w, h = hit - px(1)}
    return K.tap(V:new{align = "left", Overlap:new{dimen = d, allow_mirroring = false, Left:new{dimen = d:copy(), title},
        Right:new{dimen = d:copy(), value}}, K.rule(w)}, function() self:read(i) end, function() self:volumeMenu(i) end)
end

-- Around the current chapter while reading, the newest ones before that, and whatever is on the device
-- when nothing else can be known.
function Detail:_chapters(count)
    local book, out = self.book, {}
    if book.downloaded_ordinals then
        for i = 1, math.min(count, #book.downloaded_ordinals) do out[i] = book.downloaded_ordinals[i] end
    elseif self.current then
        local first = math.max(1, math.min(self.current - (count == 1 and 0 or 1), self.total - count + 1))
        for i = first, math.min(self.total, first + count - 1) do out[#out + 1] = i end
    else for i = self.total, math.max(1, self.total - count + 1), -1 do out[#out + 1] = i end end
    return out
end

function Detail:pageCount() return self.volume_pages or 1 end
-- The pager takes room from the list it turns: measure once per layout whether all volumes fit without it.
function Detail:needsPager(width, height)
    if not self.book or self.book.toc then return false end
    local key = table.concat({width, height, tostring(self.current), self.total, K.px(1000)}, ":")
    if self._pager_book ~= self.book or self._pager_key ~= key then
        local layout, page = self.layout, self.page
        self.layout = {}
        self:renderBody(width, height):free()
        self.layout, self.page = layout, page
        self._pager_book, self._pager_key, self._pager_needed = self.book, key, self.volume_pages > 1
    end
    return self._pager_needed
end

function Detail:renderBody(width, height)
    local book, screens = self.book, self.screens
    if not book then return slot(width, height, K.text(self.empty_text), true) end
    local w, hit = width - 2 * px(18), px(44)
    self.intro, self.intro_cut, self.tag_focus = nil, nil, {}
    local group = V:new{align = "left", K.vspace(px(10)), self:_hero(w), K.vspace(px(8))}
    if self.current then group[#group + 1] = self:_progress(w) end
    if self.conflict then
        self.conflict_button = self:_button(screens:conflictText(book.ref, self.conflict) .. " · 选择进度 ›", w, hit,
            function() self:read(self.current, true) end, {size = 14, bold = true})
        group[#group + 1] = self.conflict_button
        self.layout[#self.layout + 1] = {self.conflict_button}
    else self.conflict_button = nil end
    group[#group + 1] = self:_primary(w)
    self.layout[#self.layout + 1] = {self.primary}
    group[#group + 1] = self:_actions(w)

    local listed = book.downloaded_ordinals and #book.downloaded_ordinals or self.total
    local rest = height - group:getSize().h - (book.toc and hit + px(1) or 0)
    -- Rows that must stay come first, then the story in the space left, then more rows.
    local rows = math.min(listed, self.current and 3 or book.toc and 2 or 4)
    local spare = rest - rows * hit
    local tags = spare >= hit and self:_tags(w, (self.current or not book.toc or spare < 5 * hit) and 1 or 2) or nil
    if tags then spare = spare - tags:getSize().h end
    local intro = self:_intro(w, spare, self.current and 3 or book.toc and 99 or 5)
    if intro then spare = spare - intro:getSize().h end
    rows = math.max(1, math.floor((rows * hit + spare) / hit))

    local story, list = {intro, tags or nil}, {}
    if not intro then story = {tags} end
    local story_focus = {}
    if intro then story_focus[1] = {intro} end
    for i = 1, tags and #tags or 0 do if #self.tag_focus[i] > 0 then story_focus[#story_focus + 1] = self.tag_focus[i] end end
    self.preview = {}
    local list_focus = {}
    if book.toc then
        self.all = self:_button("全部目录 ›", px(96), hit, function() screens:openToc(book.ref, book) end, {size = 14, bold = true})
        local d = Geom:new{w = w, h = hit}
        list[1] = V:new{align = "left", Overlap:new{dimen = d, allow_mirroring = false,
            Left:new{dimen = d:copy(), K.text(book.downloaded_ordinals and "已下载" or self.current and "目录" or "最近更新", {size = 15, bold = true})},
            Right:new{dimen = d:copy(), self.all}}, K.rule(w, {color = K.BLACK})}
        list_focus[1] = {self.all}
        for _, i in ipairs(self:_chapters(rows)) do
            local row = self:_tocChapter(Catalog.chapterRow(screens, book, self.snapshot, book.toc.chapters[i]), w)
            row.ordinal = i
            self.preview[#self.preview + 1] = row
        end
    else
        self.volume_pages = math.max(1, math.ceil(self.total / rows))
        self.page = math.min(self.page, self.volume_pages)
        for i = (self.page - 1) * rows + 1, math.min(self.page * rows, self.total) do
            local row = self:_volumeRow(i, w)
            row.ordinal = i
            self.preview[#self.preview + 1] = row
        end
    end
    for _, row in ipairs(self.preview) do list[#list + 1] = row; list_focus[#list_focus + 1] = {row} end
    -- Going on is what a started book is opened for; a new one is judged by its story.
    local blocks = self.current and book.toc and {list, story} or {story, list}
    local focus = self.current and book.toc and {list_focus, story_focus} or {story_focus, list_focus}
    for n = 1, 2 do
        for _, widget in ipairs(blocks[n]) do group[#group + 1] = widget end
        for _, row in ipairs(focus[n]) do self.layout[#self.layout + 1] = row end
    end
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
        self.from_site, self.ratio = self.snapshot.from_site, self.current and self.current / self.total
        for _ in pairs(self.snapshot.downloaded_set) do self.download_count = self.download_count + 1 end
        self.conflict = not app:isOffline() and app.sync:conflict(ref)
        self.resumes_original = self.screens:resumesOriginal(store:getProgress(ref.key))
    else
        self.current, self.total, self.unit = nil, #d.volumes, "卷"
        self.profiles, self.errors, self.downloaded = volumeStatus(app, book)
        local progress = store:getProgress(ref.key)
        local target = self.screens:resumeTarget(progress)
        for i, volume in ipairs(d.volumes) do
            if volume.volume_id == target then self.current, self.ratio = i, Volume.ratio(i, self.total, progress.position) end
            if self.downloaded[i] then self.download_count = self.download_count + 1 end
        end
    end
    -- Without a network the version read last is opened, whatever the settings say: name that one.
    self.local_mode, self.local_missing = nil, nil
    if self.current and not self.from_site and app:isOffline() then
        local progress = store:getProgress(ref.key)
        local target = self.screens:resumeTarget(progress)
        local pub, _, profile = app.reading:offlinePublication(store, book, target, progress.position)
        self.local_missing = not pub
        for _, m in ipairs(Meta.modes) do if pub and m[1] == profile.mode then self.local_mode = m[2] end end
    end
    self.cover_book = {ref = ref, title_zh = d.title_zh, title_jp = d.title_jp, type = d.type,
        total = book.toc and self.total, cover = d.cover}
    self:refreshBody()
    self:queueCovers()
end

-- What can be continued depends on the network; the shared state is up to date in the next turn.
function Detail:_networkChanged()
    require("ui/uimanager"):nextTick(function()
        if not self.closed and self.book and self.current then self:update(self.book) end
    end)
end
function Detail:onNetworkConnected()
    Rows.onNetworkConnected(self)
    self:_networkChanged()
end
function Detail:onNetworkDisconnected() self:_networkChanged() end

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
