-- Flat book cards keep their real text, cover and button children for input and disposal.
local BB = require("ffi/blitbuffer")
local Geom = require("ui/geometry")
local TextWidget = require("ui/widget/textwidget")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local K = require("kovelia.core.ui.kit")
local T = require("kovelia.core.ui.tokens")
local px = K.px
local Cell = WidgetContainer:extend{}

local function text(value, size, bold, color, width)
    return TextWidget:new{text=value, face=K.face(size), bold=bold, padding=0,
        fgcolor=color or K.BLACK, max_width=width}
end

function Cell:place(widget, x, y)
    widget.cell_x, widget.cell_y = math.floor(x), math.floor(y)
    self[#self+1] = widget
end

function Cell:paintTo(bb, x, y)
    local w, h = self.dimen.w, self.dimen.h
    if self.border then bb:paintBorder(x, y, w, h, self.border, self.ink, 0) end
    if self.rank_box then bb:paintRect(x, y, self.rank_box.w, self.rank_box.h, self.rank_box.color) end
    for _, widget in ipairs(self) do
        local xx, yy = x + widget.cell_x, y + widget.cell_y
        if widget == self.badge then
            bb:paintRect(xx - px(4), yy, widget:getWidth() + 2*px(4), widget:getSize().h, K.BLACK)
        end
        widget:paintTo(bb, xx, yy)
    end
    if self.cover then
        local c = self.cover.dimen
        if self.caption then bb:paintBorder(c.x, c.y, c.w, c.h, px(1), K.BLACK, 0)
        else bb:paintRect(c.x+c.w, c.y, px(1), c.h, self.ink) end
    end
    if self.invert then
        if self.cover then bb:paintBorder(x, y, w, h, px(3), K.BLACK, 0)
        else bb:invertRect(x, y, w, h) end
    end
end

local opening = "（【「『《〈〔〖［｛“‘([{"
local closing = "，。、！？：；）】」』…～》〉〕〗］｝”’％,.!?;:)]}%"
local function previous(s, i)
    i = i - 1
    while i > 1 and s:byte(i) >= 128 and s:byte(i) < 192 do i = i - 1 end
    return i
end
local function char(s, i)
    if i < 1 or i > #s then return "" end
    return s:match("^.[\128-\191]*", i)
end
local function latin(c)
    if c:match("^%w$") then return true end
    local b = c:byte()
    return b and b >= 195 and b <= 200 and c ~= "×" and c ~= "÷"
end
local function inWord(s, i)
    local c = char(s, i)
    return latin(c) or (c == "'" or c == "-" or c == ".")
        and latin(char(s, previous(s, i))) and latin(char(s, i+1))
end

-- Back up from the measured UTF-8 boundary. A word starting at the left edge that still
-- overflows has to split. Moving left never borrows space from the next column.
local function lineEnd(s, fitted)
    local cut = #fitted + 1
    while cut > 1 do
        local left = previous(s, cut)
        local a = char(s, left)
        local right = s:find("%S", cut)
        if a:match("%s") then cut = left
        elseif opening:find(a, 1, true) or right and closing:find(char(s, right), 1, true) then cut = left
        elseif inWord(s, left) and inWord(s, cut) then
            local start = left
            while start > 1 and inWord(s, previous(s, start)) do start = previous(s, start) end
            if start == 1 then break end
            cut = start
        else break end
    end
    return cut > 1 and cut-1 or #fitted
end

-- Ask the same shaping engine that paints the line for its exact UTF-8 boundary.
function Cell:titles(value, x, y, width, size, step, limit)
    value = value:gsub("　", " ")
    self.lines = {}
    for i = 1, limit do
        local line = text(value, size, true, K.BLACK, width)
        line.truncate_with_ellipsis = i == limit or not line.use_xtext
        if i < limit and line:isTruncated() then
            local prefix = line:getFittedText()
            local last = lineEnd(value, prefix)
            if last ~= #prefix or not line.use_xtext then
                line:free()
                line = text(value:sub(1, last), size, true, K.BLACK, width)
            end
            value = value:sub(last+1):gsub("^%s+", "")
        else value = "" end
        self.lines[i] = line
        self:place(line, x, math.max(self.border or 0, y + (i-1)*step + (step-line:getSize().h)/2))
        if value == "" then break end
    end
    return y + #self.lines*step
end

-- The line above the title: the rank in the corner, then points and the state at the right.
function Cell:head(card, x, edge, h, width)
    self.head_card, self.head_box = card, {x, edge, h, width}
    local gap, pad = px(9), px(4)
    local function middle(widget) return math.floor((h - widget:getSize().h) / 2) end
    if card.rank then
        local first = card.rank <= 3
        self.rank = text(tostring(card.rank), 14, true, first and K.WHITE or K.BLACK)
        local w = math.max(px(28), self.rank:getWidth() + 2*px(7))
        self.rank_box = {w=w, h=h, color=first and K.BLACK or BB.COLOR_GRAY_D}
        self:place(self.rank, (w-self.rank:getWidth())/2, middle(self.rank))
        width = width - math.max(0, w + gap - x)
    end
    if card.badge then self.badge = text(card.badge, 12, true, K.WHITE) end
    local room = width - (self.badge and self.badge:getWidth()+2*pad+gap or 0) - (card.right and gap or 0)
    self.left = text(card.left, 12, false, BB.COLOR_GRAY_5)
    if card.right then
        self.right = text(card.right, 12, false, BB.COLOR_GRAY_5)
        for _, value in ipairs(card.short_right or {}) do
            if self.left:getWidth() + self.right:getWidth() <= room then break end
            self.right:setText(value)
        end
    end
    if self.badge then
        edge = edge - self.badge:getWidth() - pad
        self:place(self.badge, edge, middle(self.badge))
        edge = edge - pad - gap
    end
    if self.right then
        edge = edge - self.right:getWidth()
        self:place(self.right, edge, middle(self.right))
        edge = edge - gap
        room = room - self.right:getWidth()
    end
    if self.left:getWidth() > room then
        local value = self.left.text
        self.left:free()
        self.left = text(value, 12, false, BB.COLOR_GRAY_5, math.max(1, room))
    end
    self:place(self.left, edge - self.left:getWidth(), middle(self.left))
end

-- Draw the head line anew when its text changed (points arrive after the list).
function Cell:updateHead(card)
    if not self.head_box or card.left == self.head_card.left then return false end
    for _, name in ipairs({"rank", "left", "right", "badge"}) do
        local widget = self[name]
        for i = #self, 1, -1 do if widget and self[i] == widget then table.remove(self, i) end end
        if widget then widget:free() end
        self[name] = nil
    end
    self:head(card, unpack(self.head_box))
    return true
end

-- Whole tags on one line that ends at y; returns its top.
function Cell:tagLine(tags, x, y, width)
    self.tags = {}
    local cursor, top = x, y
    for _, name in ipairs(tags) do
        local tag = text(name, 12, false, BB.COLOR_GRAY_5)
        if cursor + tag:getWidth() <= x + width then
            top = y - tag:getSize().h
            self:place(tag, cursor, top)
            self.tags[#self.tags+1] = tag
            cursor = cursor + tag:getWidth() + px(9)
            if #self.tags == 4 then break end
        else tag:free() end
    end
    return top
end

function Cell:bottom(card, x, edge, y, width)
    local gap = px(5)
    if card.badge then self.badge = text(card.badge, 12, true, K.WHITE) end
    local room = width - (self.badge and self.badge:getWidth()+2*px(4)+gap or 0) - (card.right and gap or 0)
    self.left = text(card.left, 12)
    if card.right then self.right = text(card.right, 12) end
    local function fits() return self.left:getWidth() + (self.right and self.right:getWidth() or 0) <= room end
    if card.short_left then
        for _, value in ipairs(card.short_left) do
            if fits() then break end
            self.left:setText(value)
        end
    end
    if card.short_right then
        for _, value in ipairs(card.short_right) do
            if fits() then break end
            self.right:setText(value)
        end
    end
    if self.right then
        edge = edge - self.right:getWidth()
        self:place(self.right, edge, y - self.right:getSize().h)
        edge = edge - gap
    end
    if self.badge then
        edge = edge - self.badge:getWidth() - px(4)
        self:place(self.badge, edge, y - self.badge:getSize().h)
        edge = edge - px(4) - gap
    end
    if not fits() then
        local value = self.left.text
        self.left:free()
        self.left = text(value, 12, false, K.BLACK, math.max(1, edge-x))
    end
    self:place(self.left, x, y - self.left:getSize().h)
    return y - self.left:getSize().h
end

function Cell:card(view, book, card, limit)
    local w, h = self.dimen.w, self.dimen.h
    local x, edge = px(11), w-px(11)
    self.border, self.ink = px(1), BB.COLOR_DARK_GRAY
    if card.cover then
        local ch = h-2*self.border
        local cw = math.floor(ch/1.42)
        self.cover = view:_cover(book, cw, ch)
        self:place(self.cover, self.border, self.border)
        x = x + cw
    end
    local width, bottom = edge-x, h-px(5)
    if card.progress then
        self.progress = K.progressBar(width, card.progress, {background=BB.COLOR_GRAY_D})
        self:place(self.progress, x, bottom-px(4))
        bottom = bottom-px(8)
    end
    local room, top
    if card.head then
        self:head(card, x, edge, px(22), width)
        room, top = self:tagLine(card.tags, x, bottom, width), px(25)
    else
        room = self:bottom(card, x, edge, bottom, width)
        top = math.min(px(5), math.max(px(1), room - limit*px(20)))
    end
    local step = math.min(px(20), math.floor((room-top)/limit))
    local size = step < px(19) and 15 or T.FONT.book_title
    self:titles(card.title, x, top, width, size, step, limit)
end

function Cell:wenku(view, book, card)
    local w, h = self.dimen.w, self.dimen.h
    local cw = math.min(w, math.floor((h-px(68))/1.42))
    local ch, x = math.floor(cw*1.42), math.floor((w-cw)/2)
    self.cover = view:_cover(book, cw, ch)
    self:place(self.cover, x, 0)
    local bottom = self:titles(card.title, x, ch+px(7), cw, 15, px(20), 2)
    self.caption = text(card.caption, 12, false, BB.COLOR_GRAY_5, cw)
    self:place(self.caption, x, bottom)
end

function Cell:resume(view, book, card, button)
    local w, h = self.dimen.w, self.dimen.h
    self.border, self.ink = px(1.5), K.BLACK
    local x, gap = px(14), px(13)
    if card.cover then
        local ch = h-2*self.border
        self.cover = view:_cover(book, math.floor(ch/1.42), ch)
        self:place(self.cover, self.border, self.border)
        x = x + self.cover.width
    end
    local b = button:getSize()
    self:place(button, w-b.w-gap, (h-b.h)/2)
    local width = w-b.w-2*gap-x
    local lead = view.lead
    local tip = lead.conflict and text(lead.conflict_text or "网站与本机进度不同，请选择", 12, true, K.BLACK, width)
    local subtitle = text(lead.subtitle or card.left, 13, false, K.BLACK, width)
    local bottom = subtitle:getSize().h + px(10) + (tip and tip:getSize().h or 0)
    local step = math.min(px(23), math.floor((h-bottom-2*self.border)/2))
    local y = self:titles(card.title, x, 0, width, step < px(22) and 16 or 18, step, 2)
    local dy = math.floor((h-y-bottom)/2)
    for _, line in ipairs(self.lines) do line.cell_y = line.cell_y + dy end
    y = y + dy + px(3)
    self:place(subtitle, x, y)
    y = y + subtitle:getSize().h
    if tip then self:place(tip, x, y); y = y + tip:getSize().h end
    self.progress = K.progressBar(width, card.progress, {background=BB.COLOR_GRAY_D})
    self:place(self.progress, x, y+px(3))
end

function Cell.build(view, book, width, height, button)
    local cell = Cell:new{dimen=Geom:new{w=width, h=height}}
    local card = view.card(book, view.tab)
    if button then cell:resume(view, book, card, button)
    elseif view.cover_grid then cell:wenku(view, book, card)
    else cell:card(view, book, card, view.title_lines) end
    return cell
end
return Cell
