-- Paginated row list: title, optional subtitle, optional trailing value.
-- Rows with section=true render as small headings and are not tappable.
local BD = require("ui/bidi")
local CenterContainer = require("ui/widget/container/centercontainer")
local Button = require("ui/widget/button")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local LeftContainer = require("ui/widget/container/leftcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local RightContainer = require("ui/widget/container/rightcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local K = require("kovelia.core.ui.kit")
local T = require("kovelia.core.ui.tokens")
local Shell = require("kovelia.core.ui.shell")

local Rows = Shell:extend{name="kovelia_rows"}
function Rows:init()
    self.rows = self.rows or {}
    Shell.init(self)
end
-- A full refresh re-measures (callers may have changed rows in place); page turns reuse the pages.
function Rows:refresh()
    self._page_key, self._pager_key = nil, nil
    return Shell.refresh(self)
end
function Rows:invalidateRows()
    self._page_key = nil
end
function Rows:pageCount() return math.max(1, #(self.pages or {})) end
local function row_tap(view, item, cell, options)
    if not item.callback then return cell end
    return K.tap(cell, function() if not view.closed then item.callback() end end,
        item.hold_callback and function() if not view.closed then item.hold_callback() end end, options)
end
local function row_cell(view, item, inner, content, height)
    local size = content:getSize()
    if size.w ~= inner or size.h ~= height then
        content = LeftContainer:new{dimen=Geom:new{w=inner, h=height}, content}
    end
    return row_tap(view, item, VerticalGroup:new{align="left", content, K.rule(inner)})
end

-- Counts are optional in list DTOs. Never turn missing data into three empty translation marks.
local function coverage(book)
    local counts = book.counts
    if not counts or not (counts.sakura and counts.gpt and counts.youdao) then return nil end
    local marks = HorizontalGroup:new{align="center"}
    local border = K.px(1)
    local side = K.px(12) - 2 * border
    local gap = K.px(3)
    for i, n in ipairs({counts.sakura, counts.gpt, counts.youdao}) do
        if i > 1 then marks[#marks+1] = K.hspace(gap) end
        local color = n == 0 and K.WHITE or book.total and book.total > 0 and n >= book.total and K.BLACK or K.SHADOW
        marks[#marks+1] = FrameContainer:new{padding=0, margin=0, bordersize=border, color=K.BLACK, background=color,
            CenterContainer:new{dimen=Geom:new{w=side, h=side}, K.vspace(0)}}
    end
    return marks
end

function Rows:_webBook(item, inner)
    local book = item.book or item
    local source = self.sources and self.sources[book.provider_id]
    local side, gap, border = K.px(44), K.px(12), K.px(1)
    local mark = K.text(tostring(item.rank_index or item.mark or source and source.mark or "·"),
        {size=T.FONT.section, bold=true, width=side - 2 * border})
    local box = FrameContainer:new{padding=0, margin=0, bordersize=border, color=K.BLACK,
        CenterContainer:new{dimen=Geom:new{w=side - 2 * border, h=side - 2 * border}, mark}}
    local width = inner - side - gap
    local marks = coverage(book)
    local title = K.text(K.bookTitle(book),
        {size=T.FONT.book_title, bold=true, width=width - (marks and marks:getSize().w + gap or 0)})
    local first = OverlapGroup:new{dimen=Geom:new{w=width, h=title:getSize().h}, allow_mirroring=false, title}
    if marks then first[2] = RightContainer:new{dimen=first.dimen:copy(), marks} end
    local parts = {book.type}
    if book.total and book.total > 0 then parts[#parts+1] = book.total .. " 话" end
    if book.new_k and book.new_k > 0 then parts[#parts+1] = "新 " .. book.new_k end
    for _, tags in ipairs({book.attentions or {}, book.keywords or {}}) do
        for _, tag in ipairs(tags) do parts[#parts+1] = tag end
    end
    local lines = VerticalGroup:new{align="left", first,
        K.text(book.title_jp, {size=T.FONT.body, color=K.MUTED, width=width}),
        K.text(table.concat(parts, " · "), {size=T.FONT.meta, color=K.MUTED, width=width})}
    local content = HorizontalGroup:new{align="center", box, K.hspace(gap), lines}
    local cell = row_cell(self, item, inner, content, math.max(K.px(72), lines:getSize().h + K.px(10)))
    cell.mark, cell.coverage, cell.lines = mark, marks, lines
    return cell
end

-- Keep real children for event propagation, disposal and the native widget audit.
local ChapterCell = WidgetContainer:extend{}
local chapter_tap = {invert_child=true}
function ChapterCell:paintTo(bb, x, y)
    local title, value, check = self[1], self[2], self[3]
    local w, h = self.dimen.w, self.dimen.h - self.rule
    local mirrored = BD.mirroredUILayout()
    if check then
        local size = self.check_size
        check:paintTo(bb, mirrored and x + w - size.w or x, y + math.floor((h - size.h) / 2))
    end
    local ts, vs = self.title_size, self.value_size
    title:paintTo(bb, x + (mirrored and w - self.inset - ts.w or self.inset), y + math.floor((h - ts.h) / 2))
    value:paintTo(bb, mirrored and x or x + w - vs.w, y + math.floor((h - vs.h) / 2))
    bb:paintRect(x, y + h, w, self.rule, K.RULE)
    if self.invert then bb:invertRect(x, y, w, self.dimen.h) end
end

local initials = {sakura="S", gpt="G", youdao="有", baidu="百"}
function Rows:_tocChapter(item, inner)
    local status = "未知"
    if item.translators then
        local names = {}
        for _, source in ipairs(item.translators) do names[#names+1] = initials[source] end
        status = #names == 0 and "无译文" or table.concat(names, " ")
    end
    if item.downloaded then status = "已下载 · " .. status end
    if item.current then status = "读到这里 · " .. status end
    local value = K.text(status, {size=T.FONT.meta, color=K.MUTED, width=math.floor(inner * 0.48)})
    local value_size = value:getSize()
    local check = item.check ~= nil and K.checkbox(item.check) or nil
    local check_size = check and check:getSize()
    local gap = K.px(10)
    local inset = check_size and check_size.w + gap or 0
    local title = K.text(tostring(item.ordinal) .. "  " .. (item.title or item.text or ""),
        {size=T.FONT.body, bold=item.current, width=inner - inset - value_size.w - gap})
    return row_tap(self, item, ChapterCell:new{
        dimen=Geom:new{w=inner, h=K.px(T.HIT_MIN)}, rule=K.px(1), inset=inset,
        title_size=title:getSize(), value_size=value_size, check_size=check_size, title, value, check}, chapter_tap)
end

function Rows:_row(item, inner, body_lines)
    if item.kind == "web_book" then return self:_webBook(item, inner) end
    if item.kind == "toc_chapter" then return self:_tocChapter(item, inner) end
    if item.section_toggle then return self:_sectionToggleRow(item, inner) end
    if item.section then
        return LeftContainer:new{dimen=Geom:new{w=inner, h=K.px(24)},
            K.text(item.text, {size=13, bold=true, color=K.MUTED, width=inner})}
    end
    if item.button then
        return Button:new{text=item.text,width=inner,height=K.px(46),bordersize=K.px(1),radius=0,
            margin=0,padding=0,text_font_size=16,text_font_bold=true,show_parent=self,callback=function()
            if not self.closed and item.callback then item.callback() end
        end}
    end
    if item.expand_callback then return self:_expandableRow(item,inner) end
    if item.remove_callback then return self:_removableRow(item,inner) end
    if item.body then return self:_bodyRow(item, inner, body_lines) end
    local value_w = item.value and math.min(K.px(170), math.floor(inner * 0.4)) or 0
    local box = item.check ~= nil and K.checkbox(item.check) or nil
    local box_w = box and box:getSize().w + K.px(14) or 0
    local text_w = inner - value_w - box_w - (item.callback and item.check == nil and K.px(22) or 0)
    local lines = VerticalGroup:new{align="left",
        K.text(item.text, {size=item.size or 17, bold=item.bold, width=text_w,
            color=item.callback == nil and not item.bold and K.MUTED or K.BLACK})}
    if item.subtitle and item.subtitle ~= "" then
        lines[#lines+1] = K.text(item.subtitle, {size=12, color=K.MUTED, width=text_w})
    end
    local h = math.max(K.px(item.subtitle and 54 or 46), lines:getSize().h + K.px(12))
    local trailing = (item.value or "") .. (item.callback and item.check == nil and "  ›" or "")
    if box then lines = HorizontalGroup:new{align="center", box, K.hspace(K.px(14)), lines} end
    local row = OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=inner, h=h}, lines},
        RightContainer:new{dimen=Geom:new{w=inner, h=h}, K.text(trailing, {size=14, color=K.MUTED, width=value_w + K.px(24)})}}
    local cell = VerticalGroup:new{align="left", row, K.rule(inner)}
    if not item.callback then return cell end
    return K.tap(cell, function() if not self.closed then item.callback() end end)
end
-- Search and delete have distinct hit regions, including keyboard focus.
function Rows:_removableRow(item,inner)
    local side,height=K.px(46),K.px(46)
    local keyword=K.tap(LeftContainer:new{dimen=Geom:new{w=inner-side,h=height},
        K.text(item.text,{size=17,width=inner-side-K.px(12)})},function()
        if not self.closed then item.callback() end
    end)
    keyword.action_key="history:"..item.text
    local remove=self:_button("×",side,height,item.remove_callback,{size=20})
    remove.action_key="delete-history:"..item.text
    local row=VerticalGroup:new{align="left",HorizontalGroup:new{align="center",keyword,remove},K.rule(inner)}
    row.focus_widgets={keyword,remove}
    return row
end
-- Collapsible volume heading in catalogs: 44 px target showing expand/collapse glyph and count.
function Rows:_sectionToggleRow(item, inner)
    local h = K.px(44)
    local value_w = item.value and math.min(K.px(140), math.floor(inner * 0.35)) or 0
    local glyph = item.collapsed and "▶ " or "▼ "
    local label = K.text(glyph .. (item.text or ""), {size=15, bold=true, width=inner - value_w - K.px(12)})
    local row = OverlapGroup:new{dimen=Geom:new{w=inner, h=h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=inner, h=h}, label}}
    if item.value and item.value ~= "" then
        row[#row+1] = RightContainer:new{dimen=Geom:new{w=inner, h=h},
            K.text(item.value, {size=13, color=K.MUTED, width=value_w})}
    end
    local cell = FrameContainer:new{padding=0, margin=0, bordersize=0, background=K.PAPER,
        VerticalGroup:new{align="left", row, K.rule(inner)}}
    if not item.callback then return cell end
    return K.tap(cell, function() if not self.closed then item.callback() end end)
end
-- Separate hit targets: checkbox selects chapters, title/triangle expands them.
function Rows:_expandableRow(item,inner)
    local side,h=K.px(46),K.px(56)
    local check=K.tap(CenterContainer:new{dimen=Geom:new{w=side,h=h},K.checkbox(item.check)},
        function() if not self.closed then item.callback() end end)
    local title=VerticalGroup:new{align="left",
        K.text(item.text,{size=17,bold=true,width=inner-2*side}),
        K.text(item.subtitle or "",{size=12,color=K.MUTED,width=inner-2*side})}
    local expand=K.tap(HorizontalGroup:new{align="center",
        LeftContainer:new{dimen=Geom:new{w=inner-2*side,h=h},title},
        CenterContainer:new{dimen=Geom:new{w=side,h=h},K.text(item.expanded and "▲" or "▼",{size=18})}},
        function() if not self.closed then item.expand_callback() end end)
    local cell=VerticalGroup:new{align="left",HorizontalGroup:new{align="center",check,expand},K.rule(inner)}
    cell.focus_widgets={check,expand}
    return cell
end
-- Long-text row (comments): title and trailing value share the first line.
function Rows:_bodyRow(item, inner, lines)
    local head_h = K.px(30)
    local head = OverlapGroup:new{dimen=Geom:new{w=inner, h=head_h}, allow_mirroring=false,
        LeftContainer:new{dimen=Geom:new{w=inner, h=head_h}, K.text(item.text, {size=16, bold=true, width=math.floor(inner * 0.5)})},
        RightContainer:new{dimen=Geom:new{w=inner, h=head_h}, K.text(item.value or "", {size=12, color=K.MUTED, width=math.floor(inner * 0.5)})}}
    local cell = VerticalGroup:new{align="left", K.vspace(K.px(6)), head,
        K.box(item.body, {width=inner, size=15, lines=lines or item.body_lines or 8}), K.vspace(K.px(8)), K.rule(inner)}
    if not item.callback then return cell end
    return K.tap(cell, function() if not self.closed then item.callback() end end)
end
-- `lines` caps a comment body so that the row fits the viewport (see _paginate).
function Rows:_build(item, inner, lines)
    local indent = item.indent and K.px(32) or 0
    local widget = self:_row(item, inner - indent, lines)
    if indent > 0 then widget = FrameContainer:new{padding=0, padding_left=indent, margin=0, bordersize=0, widget} end
    return widget
end

-- Row heights without building every row: single-line kinds have a height that does not depend
-- on their text, so one template per kind/width is measured once per process. Long-text rows
-- (comments) are measured once and the height is cached on the item for that width.
-- Keys include the effective scale (K.px(1000)) as well as the width: KOReader's scale depends
-- on both screen dimensions, so a resize can change row heights at an unchanged inner width.
local Screen = require("device").screen
local templates, templates_geometry = {}, nil
local body_heights = setmetatable({}, {__mode="k"})
-- Exact screen geometry plus the scale proxy: KOReader's DPI-adjusted rounding can change a
-- row height between two adjacent window sizes that share every rounded scale value.
local function geometry()
    return Screen:getWidth() .. "x" .. Screen:getHeight() .. "@" .. tostring(Screen:getDPI()) .. "/" .. K.px(1000)
end
local function template_key(item, inner)
    if item.body then return nil end
    local kind = item.kind or item.section_toggle and "st" or item.section and "s" or item.button and "b"
        or item.expand_callback and "e" or item.remove_callback and "r" or "n"
    return table.concat({kind, inner, geometry(), item.indent and 1 or 0, item.size or 17,
        (item.subtitle and item.subtitle ~= "") and 1 or 0}, ":")
end
function Rows:_height(item, inner, lines)
    -- A chapter's separator is inside its fixed hit area; no template or text measurement needed.
    if item.kind == "toc_chapter" then return K.px(T.HIT_MIN) end
    local key = template_key(item, inner)
    if key then
        -- Keep templates for the current geometry only (window resizes would otherwise
        -- accumulate entries for every size).
        local g = geometry()
        if templates_geometry ~= g then templates, templates_geometry = {}, g end
        local h = templates[key]
        if not h then
            local sample = {}
            for k, v in pairs(item) do sample[k] = v end
            sample.text = "测"
            if sample.subtitle and sample.subtitle ~= "" then sample.subtitle = "测" end
            local widget = self:_build(sample, inner)
            h = widget:getSize().h
            widget:free()
            templates[key] = h
        end
        return h
    end
    local scale = geometry()
    local cache = body_heights[item]
    if cache and cache.inner == inner and cache.scale == scale and cache.body == item.body
        and cache.lines == lines then return cache.h end
    local widget = self:_build(item, inner, lines)
    local h = widget:getSize().h
    widget:free()
    body_heights[item] = {inner=inner, scale=scale, body=item.body, lines=lines, h=h}
    return h
end

-- A row taller than the whole viewport would overlap the pager and steal its taps (KOReader
-- does not clip child gesture regions). Comment bodies are shortened until the row fits;
-- other kinds are a single line and always fit.
function Rows:_fit(item, inner, height)
    local h = self:_height(item, inner)
    if h <= height or not item.body then return h, nil end
    local lines = (item.body_lines or 8) - 1
    while lines > 1 do
        h = self:_height(item, inner, lines)
        if h <= height then return h, lines end
        lines = lines - 1
    end
    return self:_height(item, inner, 1), 1
end

-- Split rows into pages by height. Pages hold lightweight entries {item, index, h}; only the
-- current page's entries get a widget. Pagination is reused across page turns.
function Rows:_paginate(inner, height)
    -- Identity of the rows table is compared by reference (kept alive here), never by address.
    local key = #self.rows .. ":" .. inner .. ":" .. height .. ":" .. geometry() .. ":" .. (self._rows_rev or 0)
    if self._page_key == key and self._paged_rows == self.rows and self._paged_card == self.card and self.pages then
        return
    end
    self._page_key, self._paged_rows, self._paged_card = key, self.rows, self.card
    self._paged_geometry = geometry()
    self.pages = {}
    self._entry_of, self._page_of = {}, {}
    self._rendered_page = nil
    local current, used = {}, 0
    if self.card then
        local head = self.card(inner)
        current[1] = {head=true, h=head:getSize().h}
        used = current[1].h
        head:free()
    end
    for index, item in ipairs(self.rows) do
        local h, lines = self:_fit(item, inner, height)
        if #current > 0 and used + h > height then self.pages[#self.pages+1] = current; current, used = {}, 0 end
        local entry = {item=item, index=index, h=h, lines=lines, tappable=item.callback ~= nil and not item.section}
        current[#current+1] = entry
        self._entry_of[index], self._page_of[index] = entry, #self.pages + 1
        used = used + h
    end
    if #current > 0 then self.pages[#self.pages+1] = current end
end

-- Lightweight check before Shell:rebuild reserves pager space (reuses _paginate cache).
function Rows:needsPager(width, full_height)
    -- Do not replace the packed viewport with full-height pages and repack it on every turn.
    local key = table.concat({#self.rows, width, full_height, geometry(), self._rows_rev or 0}, ":")
    if self._pager_key ~= key or self._paged_rows ~= self.rows or self._paged_card ~= self.card then
        self:_paginate(width - 2 * K.px(18), full_height)
        self._pager_key, self._needs_pager = key, #self.pages > 1
    end
    return self._needs_pager
end

function Rows:renderBody(width, height)
    local margin = K.px(18)
    local inner = width - 2 * margin
    self._inner = inner
    self:_paginate(inner, height)
    if #self.pages == 0 then
        self._group = nil
        return CenterContainer:new{dimen=Geom:new{w=width, h=height},
            K.text(self.empty_text or "暂无内容", {size=17, color=K.MUTED})}
    end
    self.page = math.max(1, math.min(self.page, #self.pages))
    -- Widgets of the previously rendered page belong to the old body, which the Shell frees.
    local previous = self._rendered_page and self.pages[self._rendered_page]
    for _, entry in ipairs(previous or {}) do entry.widget = nil end
    self._rendered_page = self.page
    local group = VerticalGroup:new{align="left"}
    for _, entry in ipairs(self.pages[self.page]) do
        entry.widget = entry.head and self.card(inner) or self:_build(entry.item, inner, entry.lines)
        group[#group+1] = entry.widget
        if entry.tappable then self.layout[#self.layout+1] = entry.widget.focus_widgets or {entry.widget} end
    end
    self._group = group
    return FrameContainer:new{width=width, height=height, padding=0, padding_left=margin, margin=0, bordersize=0, group}
end

-- Replace one row in place. When its height is unchanged and it is on the current page, only
-- that row is rebuilt and repainted (e.g. a checkbox); otherwise the viewport is rebuilt.
function Rows:replaceRow(index, item)
    if self.closed then return end
    self.rows[index] = item
    local inner = self._inner
    local entry = self._entry_of and self._entry_of[index]
    -- Compare with the height the row was paginated with, under the geometry it was paginated
    -- for: a live DPI change must repaginate rather than repaint the old rectangle.
    local same = inner and entry and self._paged_geometry == geometry()
        and self:_height(item, inner, entry.lines) == entry.h
    if not same or not entry then
        self._rows_rev = (self._rows_rev or 0) + 1
        return self:refreshBody()
    end
    -- Heights match: pagination stays valid; an off-page row needs no repaint.
    entry.item, entry.tappable = item, item.callback ~= nil and not item.section
    if self._page_of[index] ~= self.page or not entry.widget or not self._group then return end
    local position
    for n, e in ipairs(self.pages[self.page]) do if e == entry then position = n; break end end
    if not position then return end
    local old = entry.widget
    local d = old.dimen
    local widget = self:_build(item, inner, entry.lines)
    entry.widget = widget
    self._group[position] = widget
    self._group:resetLayout()
    -- Swap the row's focus targets in the layout.
    local old_focus = old.focus_widgets or {old}
    local new_focus = widget.focus_widgets or {widget}
    for _, row in ipairs(self.layout) do
        for i, w in ipairs(row) do
            for j, o in ipairs(old_focus) do if w == o then row[i] = new_focus[j] or new_focus[1] end end
        end
    end
    old:free()
    self:refocusWidget()
    if d and d.x and d.y then
        UIManager:setDirty(self, "ui", Geom:new{x=d.x, y=d.y, w=d.w, h=d.h})
    else
        UIManager:setDirty(self, "ui", Geom:new{x=0, y=self._top_h, w=self.width, h=self._body_h})
    end
end
-- Jump to the page containing `index` and optionally move keyboard focus to that row.
function Rows:goToIndex(index, focus)
    if self.closed or not index then return false end
    if not self._page_of and self._inner and self._body_h then self:_paginate(self._inner, self._body_h) end
    local target_page = self._page_of and self._page_of[index]
    if not target_page then return false end
    if target_page ~= self.page then
        self.page = target_page
        self:refreshBody()
    end
    if focus then
        local entry = self._entry_of and self._entry_of[index]
        local widget = entry and entry.widget
        local first_focus = widget and (widget.focus_widgets and widget.focus_widgets[1] or widget)
        if first_focus then
            for y, row in ipairs(self.layout or {}) do
                for x, w in ipairs(row) do
                    if w == first_focus then
                        self.selected = {x = x, y = y}
                        self:refocusWidget()
                        return true
                    end
                end
            end
        end
    end
    return true
end
return Rows
