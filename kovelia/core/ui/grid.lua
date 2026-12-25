-- Paginated text and cover cards. Rendering never performs a network request.
local CenterContainer = require("ui/widget/container/centercontainer")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local Button = require("ui/widget/button")
local K = require("kovelia.core.ui.kit")
local Scale = require("kovelia.core.ui.scale")
local T = require("kovelia.core.ui.tokens")
local Shell = require("kovelia.core.ui.shell")
local Cell = require("kovelia.core.ui.book_cell")

local function book_id(book)
    if not book then return nil end
    if book.ref then return book.ref.key end
    return book.key or ((book.provider_id or book.kind or "") .. "\0" .. book.novel_id)
end

local CARD_COLUMNS = 2
local Grid = Shell:extend{__kovelia_grid=true, name="kovelia_grid", page_size=10}
-- The lead consumes a full row of slots, but is never duplicated in the ordered list.
function Grid:_setBooks(books, lead)
    self.lead, self.offset = lead, lead and CARD_COLUMNS or 0
    if not lead then self.books = books; return end
    self.books = {}
    local id = book_id(lead.book)
    for _, book in ipairs(books) do
        if book_id(book) ~= id then self.books[#self.books+1] = book end
    end
end
function Grid:init()
    self:_setBooks(self.books or {}, self.lead)
    Shell.init(self)
end
function Grid:_range(page)
    return math.max(1, (page-1)*self.page_size+1-self.offset), math.min(#self.books, page*self.page_size-self.offset)
end
-- Page of a book id under the current page size, or nil.
function Grid:_pageOf(id)
    if not id then return nil end
    if self.lead and book_id(self.lead.book) == id then return 1 end
    for n, book in ipairs(self.books) do
        if book_id(book) == id then return math.ceil((n+self.offset) / self.page_size) end
    end
end
function Grid:_anchor()
    if self.page == 1 and self.lead then return book_id(self.lead.book) end
    local first = self:_range(self.page)
    return book_id(self.books[first])
end
-- After a repack (notice strip, rotation): bring the given book back on screen.
function Grid:_restoreAnchor(id)
    local page = self:_pageOf(id)
    if page and page > self:pageCount() then self._keep_partial = true end
    if page and page ~= self.page then self.page = page; self:refreshBody() end
end
-- The notice strip changes the grid height, and with it the rows per page.
function Grid:setNotice(notice)
    local first = self:_anchor()
    local page, size = self.page, self.page_size
    Shell.setNotice(self, notice)
    self:_restoreAnchor(first)
    if self.page ~= page or self.page_size ~= size then self:queueCovers() end
end
-- The background download strip also changes the grid height when it appears or disappears.
function Grid:setProgressStrip(strip)
    local first = self:_anchor()
    local page, size = self.page, self.page_size
    Shell.setProgressStrip(self, strip)
    self:_restoreAnchor(first)
    if self.page ~= page or self.page_size ~= size then self:queueCovers() end
end
-- While more website pages exist, only full screens are shown; the remainder waits
-- for the next page so no screen is ever half empty.
function Grid:pageCount()
    local count = #self.books + self.offset
    local full = math.max(1, math.ceil(count / self.page_size))
    if self.on_next and count >= self.page_size then
        -- A refresh anchored on the trailing partial screen keeps it until more books arrive.
        if self._keep_partial or self._show_partial then return full end
        return math.floor(count / self.page_size)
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
    local first, last = self:_range(self.page)
    for n = first, last do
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
            bordersize=K.px(2), padding=K.px(2), text_font_size=Scale.font(17), show_parent=self,
            callback=function() if not self.closed then self.empty_action.callback() end end}
        group[#group+1] = action; self.layout[#self.layout+1] = {action}
    end
    return CenterContainer:new{dimen=Geom:new{w=width, h=height}, group}
end
function Grid:_grid(height)
    local extra = self.density == "compact" and 1 or self.density == "comfortable" and -1 or 0
    local rows = 5 + extra
    self.cols, self.title_lines = CARD_COLUMNS, 3-extra
    if self.cover_grid then self.cols, rows = 4+extra, 2 end
    self.top_gap = K.px(self.cover_grid and 16 or 10)
    self.row_gap = K.px(self.cover_grid and 12 or 8)
    local available = height-self.top_gap-K.px(1)
    local minimum = K.px(self.cover_grid and 130 or 47+self.title_lines*17)
    while rows > 1 and available < rows*minimum+(rows-1)*self.row_gap do rows = rows-1 end
    self.page_size = self.cols*rows
    self.cell_height = math.floor((available-(rows-1)*self.row_gap)/rows)
    if not self.cover_grid and not self.edit_title and extra == 0 then self.cell_height = math.min(K.px(108), self.cell_height) end
end

function Grid:_cover(book, w, h)
    local slot = K.cover{book=book, covers=self.covers, width=w, height=h, list=true}
    self.cover_widgets[#self.cover_widgets+1] = {book=book, id=book_id(book), widget=slot}
    return slot
end

function Grid:_lead(width)
    local lead, book = self.lead, self.lead.book
    local function resume()
        if self.closed then return end
        if lead.conflict then return lead.on_conflict(book, lead.conflict) end
        return lead.callback(book)
    end
    local function menu() if not self.closed and self.on_hold then self.on_hold(book) end end
    local go = K.primaryButton{text="继续阅读", width=K.px(112), height=K.px(53), size=17, radius=0,
        show_parent=self, callback=resume, hold_callback=menu}
    local h = math.min(self.cell_height, K.px(lead.conflict and 108 or 98))
    local tap = K.tap(Cell.build(self, book, width, h, go), resume, menu, {invert_child=true})
    self.lead_widget, self.lead_button = tap, go
    self.layout[#self.layout+1] = {go}
    return tap
end
function Grid:renderBody(width, height)
    self.cells, self.cover_widgets = {}, {}
    self.lead_widget, self.lead_button = nil, nil
    self:_grid(height)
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
    local lead = self.lead and self.page == 1
    self.rows = self.page_size/self.cols - (lead and 1 or 0)
    if #visible == 0 and not lead then return self:_empty(width, height) end
    local margin, gap = K.px(19), K.px(self.cover_grid and 19 or 11)
    local inner = width-2*margin
    local cell_w = math.floor((inner-(self.cols-1)*gap)/self.cols)
    local grid = VerticalGroup:new{align="left"}
    if lead then grid[1] = self:_lead(inner) end
    for i, book in ipairs(visible) do
        if (i-1)%self.cols == 0 then
            if #grid > 0 then grid[#grid+1] = K.vspace(self.row_gap) end
            grid[#grid+1] = HorizontalGroup:new{align="top"}
            self.layout[#self.layout+1] = {}
        end
        local line, focus = grid[#grid], self.layout[#self.layout]
        local content = Cell.build(self, book, cell_w, self.cell_height)
        local cell = K.tap(content,
            function() if not self.closed and self.on_select then self.on_select(book) end end,
            function() if not self.closed then (self.on_hold or self.on_select or function() end)(book) end end,
            {invert_child=true})
        cell.book = book
        if #line > 0 then line[#line+1] = K.hspace(gap) end
        line[#line+1] = cell; focus[#focus+1] = cell; self.cells[i] = cell
    end
    return FrameContainer:new{padding=0, padding_left=margin, padding_top=self.top_gap, margin=0, bordersize=0, grid}
end
-- Replace the list. The first visible book stays on screen (refresh, rotation) unless a
-- requested next page is being appended; with reset_missing, a list without it starts at page 1.
function Grid:updateBooks(books, anchor, reset_missing, changed, lead)
    if self.closed then return false end
    local old_page, old_lead = self.page, self.lead
    local shown = self:visibleBooks()
    local first = anchor or book_id(shown[1])
    if self.page == 1 and old_lead and lead and not self.advance_pending then first = nil end
    local was_partial = #shown + (self.page == 1 and self.offset or 0) < self.page_size
    self:_setBooks(books or {}, lead)
    if self.defer_layout and not self._viewport then return true end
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
    local same = not changed and self._viewport and old_page == self.page and old_lead == self.lead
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
    local first = self:_anchor()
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
        if self.lead and page == 1 then add(self.lead.book, 1) end
        local first, last = self:_range(page)
        local _, next_last = self:_range(page+1)
        for i = first, next_last do add(books[i], i <= last and 1 or 2) end
        if self.schedule_points then
            local shown = {}
            for i = first, next_last do shown[#shown+1] = books[i] end
            self.schedule_points(self, shown, last-first+1)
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
-- Only the head lines change; one refresh covers all of them.
function Grid:refreshHeads(visible)
    if self.closed then return end
    local area
    for _, cell in ipairs(self.cells or {}) do
        if cell.child:updateHead(self.card(cell.book, self.tab)) and cell.dimen then
            area = area and area:combine(cell.dimen) or cell.dimen:copy()
        end
    end
    if area and visible then UIManager:setDirty(self, "ui", area) end
end
function Grid:onCloseWidget()
    if self._queued then UIManager:unschedule(self._queued); self._queued = nil end
    if self.covers then self.covers:drop(self) end
    return Shell.onCloseWidget(self)
end
function Grid:onPageChanged()
    self.page_generation = (self.page_generation or 0) + 1
    self:queueCovers()
    -- Fetch the next website page early, from the second-to-last screen.
    if not self._show_partial and self.on_next and self.page >= self:pageCount() - 1 then self.on_next(self, false) end
end
return Grid
