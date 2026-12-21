-- Cover grid page. Rendering never performs a network request.
local CenterContainer = require("ui/widget/container/centercontainer")
local TopContainer = require("ui/widget/container/topcontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local Button = require("ui/widget/button")
local K = require("kovelia.core.ui.kit")
local T = require("kovelia.core.ui.tokens")
local Shell = require("kovelia.core.ui.shell")
local Screen = require("device").screen

local TitlePage = require("kovelia.core.ui.title_page")

local function book_id(book)
    if not book then return nil end
    if book.ref then return book.ref.key end
    return book.key or ((book.provider_id or book.kind or "") .. "\0" .. book.novel_id)
end

local title = K.bookTitle
local function ratio(book)
    return book.ratio or (book.ordinal and book.total and book.total > 0 and book.ordinal / book.total) or 0
end
local function meta_line(book)
    if book.meta then return book.meta end
    if book.site_only then return "网站记录" end
    if book.volume_index and book.volumes_count then
        return string.format("文库 · 第 %d / %d 卷", book.volume_index, book.volumes_count)
    end
    local parts = {}
    if book.ordinal then parts[#parts+1] = "读到 " .. book.ordinal end
    if book.new_k and book.new_k > 0 then parts[#parts+1] = "新 " .. book.new_k end
    if book.ratio or book.ordinal and book.total and book.total > 0 then
        parts[#parts+1] = math.floor(ratio(book) * 100) .. "%"
    end
    return #parts > 0 and table.concat(parts, " · ") or book.subtitle or book.title_jp or ""
end

local Grid = Shell:extend{__kovelia_grid=true, name="kovelia_grid", page_size=12}
function Grid:init()
    self.books = self.books or {}
    Shell.init(self)
end
-- Page of a book id under the current page size, or nil.
function Grid:_pageOf(id)
    if not id then return nil end
    for n, book in ipairs(self.books) do
        if book_id(book) == id then return math.ceil(n / self.page_size) end
    end
end
-- After a repack (notice strip, rotation): bring the given book back on screen.
function Grid:_restoreAnchor(id)
    local page = self:_pageOf(id)
    if page and page > self:pageCount() then self._keep_partial = true end
    if page and page ~= self.page then self.page = page; self:refreshBody() end
end
-- The notice strip changes the grid height, and with it the rows per page.
function Grid:setNotice(notice)
    local first = book_id(self:visibleBooks()[1])
    local page, size = self.page, self.page_size
    Shell.setNotice(self, notice)
    self:_restoreAnchor(first)
    if self.page ~= page or self.page_size ~= size then self:queueCovers() end
end
-- The background download strip also changes the grid height when it appears or disappears.
function Grid:setProgressStrip(strip)
    local first = book_id(self:visibleBooks()[1])
    local page, size = self.page, self.page_size
    Shell.setProgressStrip(self, strip)
    self:_restoreAnchor(first)
    if self.page ~= page or self.page_size ~= size then self:queueCovers() end
end
-- While more website pages exist, only full screens are shown; the remainder waits
-- for the next page so no screen is ever half empty.
function Grid:pageCount()
    local full = math.max(1, math.ceil(#self.books / self.page_size))
    if self.on_next and #self.books >= self.page_size then
        -- A refresh anchored on the trailing partial screen keeps it until more books arrive.
        if self._keep_partial or self._show_partial then return full end
        return math.floor(#self.books / self.page_size)
    end
    return full
end
-- A failed prefetch makes the tail reachable, but only an explicit turn may move the reader.
function Grid:releaseTail()
    local advance = self.advance_pending
    self._show_partial, self.advance_pending = true, nil
    if advance and self.page < self:pageCount() then
        self.page = self.page + 1
        self:refreshBody()
        self:queueCovers()
    else self:refreshPager() end
end
function Grid:onPrevPage()
    self.advance_pending = nil
    return Shell.onPrevPage(self)
end
function Grid:onNextPage()
    if not self.closed and self.page >= self:pageCount() and self.on_next then
        self.advance_pending = true
        self.on_next(self, true)
        return true
    end
    return Shell.onNextPage(self)
end
function Grid:visibleBooks()
    local result = {}
    for n = (self.page - 1) * self.page_size + 1, math.min(self.page * self.page_size, #self.books) do
        result[#result+1] = self.books[n]
    end
    return result
end
function Grid:_empty(width, height)
    local group = VerticalGroup:new{align="center",
        K.text(self.empty_title or "这里还没有书", {size=22, bold=true, width=width - K.px(56)}),
        K.vspace(K.px(14)),
        K.box(self.empty_text or "试试搜索小说，或切换到其他书架。",
            {width=math.min(width - K.px(64), K.px(400)), size=16, color=K.MUTED, align="center"}),
        K.vspace(K.px(26)),
    }
    if self.empty_action then
        local action = Button:new{text=self.empty_action.text, width=K.px(210), height=K.px(T.HIT_PRIMARY), radius=K.px(23),
            bordersize=K.px(2), text_font_size=17, show_parent=self,
            callback=function() if not self.closed then self.empty_action.callback() end end}
        group[#group+1] = action; self.layout[#self.layout+1] = {action}
    end
    return CenterContainer:new{dimen=Geom:new{w=width, h=height}, group}
end
-- Keep the page size stable when the first page has a resume card. A list may explicitly
-- request three rows for the catalog, subject to the same minimum cell height.
function Grid:_grid(height)
    local w, h, dpi = Screen:getWidth(), Screen:getHeight(), Screen:getDPI()
    if not dpi or dpi <= 0 then dpi = 160 end
    local cols = T.gridColumns(w, h, dpi, self.density)
    local target = self.grid_rows or (math.min(w, h) / dpi >= 5.5 and 3 or 2)
    if self.density == "compact" then target = target + 1 end
    local available = height - (self.lead and K.px(96) or 0) - K.px(8)
    local rows = math.max(1, math.min(target, math.floor(available / K.px(135))))
    self.cols, self.rows, self.page_size = cols, rows, cols * rows
    return cols, rows
end

function Grid:_cover(book, w, h, compact)
    local slot = K.cover{book=book, covers=self.covers, width=w, height=h, source_style=book.source_style, compact=compact}
    self.cover_widgets[#self.cover_widgets+1] = {book=book, id=book_id(book), widget=slot}
    return slot
end

function Grid:_lead(width)
    local lead = self.lead
    local book = lead.book or lead
    local margin, gap = K.px(T.MARGIN), K.px(12)
    local cover_w, button_w = K.px(54), K.px(96)
    local text_w = width - 2 * margin - 2 * gap - cover_w - button_w
    local function resume()
        if self.closed then return end
        if lead.conflict then return lead.on_conflict(book, lead.conflict) end
        return lead.callback(book)
    end
    local subtitle = lead.subtitle or string.format("第 %s / %s 话 · %s", book.ordinal or "—", book.total or "—", lead.language or "")
    local texts = VerticalGroup:new{align="left",
        K.text(title(book), {size=T.FONT.book_title, bold=true, width=text_w}),
        K.text(subtitle, {size=T.FONT.meta, color=K.MUTED, width=text_w})}
    if lead.conflict then
        texts[#texts+1] = K.text(lead.conflict_text or "网站与本机进度不同，请选择", {size=T.FONT.meta, bold=true, width=text_w})
    end
    texts[#texts+1] = K.vspace(K.px(4))
    texts[#texts+1] = K.progressBar(text_w, ratio(book))
    local go = K.primaryButton{text="继续", width=button_w, show_parent=self, callback=resume}
    local content = HorizontalGroup:new{align="center", self:_cover(book, cover_w, math.floor(cover_w * TitlePage.RATIO), true),
        K.hspace(gap), texts, K.hspace(gap), go}
    local tap = K.tap(content, resume)
    self.lead_widget, self.lead_button = tap, go
    self.layout[#self.layout+1] = {go}
    return FrameContainer:new{padding=0, padding_left=margin, padding_top=K.px(8), padding_bottom=K.px(8),
        margin=0, bordersize=0, tap}
end
function Grid:renderBody(width, height)
    self.cells = {}
    self.cover_widgets = {}
    self.lead_widget, self.lead_button = nil, nil
    local cols, rows = self:_grid(height)
    -- Reopened lists (local shelf refresh) start on the page of the book that was shown first.
    if self.anchor then
        local page = self:_pageOf(self.anchor)
        if page then
            self.page = page
            -- The anchor on a trailing short screen stays reachable until more books arrive.
            if page > self:pageCount() then self._keep_partial = true end
        end
        self.anchor = nil
    end
    self.page = math.max(1, math.min(self.page, self:pageCount()))
    local visible = self:visibleBooks()
    local lead = self.lead and self.page == 1 and self:_lead(width) or nil
    if #visible == 0 and not lead then return self:_empty(width, height) end
    local grid_h = height - (lead and lead:getSize().h or 0)
    local margin = K.px(14)
    local border = K.FOCUS_BORDER()
    local cell_w = math.floor((width - 2 * margin) / cols)
    local cell_h = math.floor((grid_h - K.px(8)) / rows)
    local inner_w = cell_w - 2 * border
    local inner_h = cell_h - 2 * border
    local text_w = cell_w - K.px(8) - 2 * border
    local title_sample, meta_sample = K.text("书", {size=T.FONT.book_title}), K.text("章", {size=T.FONT.meta})
    local progress_h = self.hide_progress and 0 or K.px(4)
    local caption_h = title_sample:getSize().h + meta_sample:getSize().h + progress_h + 2 * K.px(5)
    title_sample:free(); meta_sample:free()
    local cover_w = math.max(1, math.min(text_w, math.floor((inner_h - caption_h) / TitlePage.RATIO)))
    local cover_h = math.floor(cover_w * TitlePage.RATIO)
    local grid = VerticalGroup:new{align="left"}
    if lead then grid[#grid+1] = lead end
    for row = 1, rows do
        local line, focus = HorizontalGroup:new{align="top"}, {}
        for col = 1, cols do
            local book = visible[(row - 1) * cols + col]
            if book then
                local cover = self:_cover(book, cover_w, cover_h)
                local content = VerticalGroup:new{align="center", K.vspace(K.px(5)), cover, K.vspace(K.px(5)),
                    K.text(title(book), {width=text_w, size=T.FONT.book_title, bold=true}),
                    K.text(meta_line(book), {width=text_w, size=T.FONT.meta, color=K.MUTED})}
                if not self.hide_progress then content[#content+1] = K.progressBar(text_w, ratio(book)) end
                -- Top-align and center horizontally inside each cell so covers on the same row
                -- share a horizontal baseline without clipping captions past cell_h.
                local cell = K.tap(TopContainer:new{dimen=Geom:new{w=inner_w, h=inner_h}, align="top", content},
                    function() if not self.closed and self.on_select then self.on_select(book) end end,
                    function() if not self.closed then (self.on_hold or self.on_select or function() end)(book) end end,
                    {focus_border=true})
                cell.book = book
                line[#line+1] = cell; focus[#focus+1] = cell; self.cells[#self.cells+1] = cell
            else line[#line+1] = K.hspace(cell_w) end
        end
        if #focus > 0 then
            local wrapped = FrameContainer:new{padding=0, padding_left=margin, margin=0, bordersize=0, line}
            grid[#grid+1] = wrapped; self.layout[#self.layout+1] = focus
        end
    end
    -- Top-left aligned; a short last page leaves the bottom-right empty.
    return FrameContainer:new{padding=0, padding_top=K.px(4), margin=0, bordersize=0, grid}
end
-- What the current page shows: a list update that leaves it unchanged (a prefetched website page
-- appended after it) repaints only the pager.
function Grid:_pageSignature()
    local parts = {self.page, self.lead and self.page == 1 and self.lead.title or ""}
    for _, book in ipairs(self:visibleBooks()) do
        parts[#parts+1] = table.concat({tostring(book_id(book)), title(book), meta_line(book),
            ratio(book), book.cover or "", book.total or "", book.type or ""}, "\1")
    end
    return table.concat(parts, "\2")
end
-- Replace the list. The first visible book stays on screen (refresh, rotation) unless a
-- requested next page is being appended; with reset_missing, a list without it starts at page 1.
function Grid:updateBooks(books, anchor, reset_missing, changed)
    if self.closed then return false end
    local before = self._viewport and self:_pageSignature()
    local shown = self:visibleBooks()
    local first = anchor or book_id(shown[1])
    self.books = books or {}
    if self.defer_layout and not self._viewport then return true end
    -- Whether the screen being left was short (a refresh-anchored trailing screen): measured on
    -- the screen itself, so a repack since then cannot make a stale answer.
    local was_partial = #shown > 0 and #shown < self.page_size
    self._keep_partial, self._show_partial = nil, nil
    if self.advance_pending and not was_partial then
        self.advance_pending = nil
        -- A partial screen first fills with the newly arrived books.
        if self.page < self:pageCount() then self.page = self.page + 1 end
    elseif first then
        self.advance_pending = nil
        local page = self:_pageOf(first)
        if page then
            self.page = page
            if page > self:pageCount() then self._keep_partial = true end
        elseif reset_missing then self.page = 1 end
    end
    self.page = math.max(1, math.min(self.page, self:pageCount()))
    -- Mounted cards keep closures over their book tables: the pager-only path needs the very same
    -- records on screen (an append), not merely equal-looking ones (a refresh).
    local same = not changed and before ~= nil and before == self:_pageSignature()
    if same then
        local now = self:visibleBooks()
        same = #now == #shown
        for i = 1, #now do if now[i] ~= shown[i] then same = false; break end end
    end
    if same then self:refreshPager() else self:refreshBody() end
    self:queueCovers()
    return true
end
-- Rotation or a DPI change repacks the grid: keep the first visible book on screen.
function Grid:onSetDimensions()
    local first = book_id(self:visibleBooks()[1])
    self:refresh()
    self:_restoreAnchor(first)
    self:queueCovers()
    return true
end
function Grid:queueCovers()
    if not self.covers or self.closed then return end
    if self._queued then UIManager:unschedule(self._queued) end
    local page, books = self.page, self.books
    self._queued = function()
        self._queued = nil
        if self.closed or page ~= self.page or books ~= self.books then return end
        local images, tiers = {}, {}
        local function add(book, tier)
            local id = book_id(book)
            if book.cover and not tiers[id] then
                images[#images+1] = {id=id, cover_url=book.cover}
                tiers[id] = tier
            end
        end
        if self.lead and page == 1 then add(self.lead.book or self.lead, 1) end
        for i = (page - 1) * self.page_size + 1, math.min((page + 1) * self.page_size, #books) do
            add(books[i], i <= page * self.page_size and 1 or 2)
        end
        -- A previous page's prefetch can finish between mounting the slots and this delayed call.
        self:refreshCovers(tiers)
        if self.schedule_covers then return self.schedule_covers(self, images, tiers) end
        self.covers:schedule{id=self, books=images, priorities=tiers, depth=self.depth,
            alive=function() return not self.closed and page == self.page and books == self.books end,
            on_update=function(ids) self:refreshCovers(ids) end}
    end
    UIManager:scheduleIn(0.1, self._queued)
end
function Grid:onCloseWidget()
    if self._queued then UIManager:unschedule(self._queued); self._queued = nil end
    if self.covers then self.covers:drop(self) end
    return Shell.onCloseWidget(self)
end
function Grid:onPageChanged()
    self:queueCovers()
    -- Fetch the next website page early, from the second-to-last screen.
    if not self._show_partial and self.on_next and self.page >= self:pageCount() - 1 then self.on_next(self, false) end
end
return Grid
