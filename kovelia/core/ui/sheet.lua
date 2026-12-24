-- A short list over the page it belongs to: actions of one book, the choices of one filter. Rows supplies
-- the items and their pages; this only sizes the frame to them and anchors it to the bottom edge, so the
-- page stays readable above. A tap beside it closes it.
local BottomContainer = require("ui/widget/container/bottomcontainer")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local LeftContainer = require("ui/widget/container/leftcontainer")
local TopContainer = require("ui/widget/container/topcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local K = require("kovelia.core.ui.kit")
local T = require("kovelia.core.ui.tokens")
local Rows = require("kovelia.core.ui.rows")
local Screen = Device.screen

local Sheet = Rows:extend{name = "kovelia_sheet", covers_fullscreen = false, no_progress_strip = true}
local HEIGHT = 0.72

-- The strip above the sheet belongs to "close", not to the host menu.
function Sheet:_menuZones() end

function Sheet:_title(width)
    local hit = K.px(T.HIT)
    local close = self:_button("×", hit, hit, function() self:close() end, {icon = "close"})
    self.close_button = close
    local room = width - hit
    self.title_widget = K.box(self.title, {width = room, size = 17, bold = true, lines = 2})
    local titles = VerticalGroup:new{align = "left", self.title_widget}
    if self.caption and self.caption ~= "" then
        titles[2] = K.vspace(K.px(2))
        titles[3] = K.text(self.caption, {size = 13, color = K.MUTED, width = room})
    end
    self.layout[1] = {close}
    return HorizontalGroup:new{align = "center",
        LeftContainer:new{dimen = Geom:new{w = room, h = math.max(hit, titles:getSize().h + K.px(12))}, titles}, close}
end

function Sheet:_buttons(inner)
    local line, focus, gap = HorizontalGroup:new{align = "center"}, {}, K.px(8)
    local count = #self.buttons
    local width, height = math.floor((inner - (count - 1) * gap) / count), K.px(T.HIT_PRIMARY) + 2 * K.px(2)
    self.button_widgets = {}
    for i, item in ipairs(self.buttons) do
        local enabled = item.callback ~= nil
        local function run() self:close(); item.callback() end
        local button = item.primary and K.primaryButton{text = item.text, width = width, height = height - 2 * K.px(2), size = 16,
            enabled = enabled, show_parent = self, callback = run}
            or self:_button(item.text, width, height, run, {size = 16, bold = true, border = K.px(1), radius = K.px(6), enabled = enabled})
        if i > 1 then line[#line + 1] = K.hspace(gap) end
        line[#line + 1] = button
        self.button_widgets[i] = button
        if enabled then focus[#focus + 1] = button end
    end
    if #focus > 0 then self.layout[#self.layout + 1] = focus end
    return line
end

function Sheet:rebuild()
    self.render_generation = (self.render_generation or 0) + 1
    local previous = self[1]
    self.width, self.height = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{x = 0, y = 0, w = self.width, h = self.height}
    self.layout = {}
    local margin, inner = K.px(T.MARGIN), self.width - 2 * K.px(T.MARGIN)
    local border = K.px(2)
    local group = VerticalGroup:new{align = "left", K.rule(self.width, {h = border, color = K.BLACK}),
        FrameContainer:new{padding = 0, padding_left = margin, margin = 0, bordersize = 0, self:_title(inner)},
        K.rule(self.width)}
    if self.buttons then
        group[#group + 1] = FrameContainer:new{padding = 0, padding_left = margin, padding_top = K.px(10), padding_bottom = K.px(6),
            margin = 0, bordersize = 0, self:_buttons(inner)}
    end
    self.notice_widget = nil
    if self.notice then
        self.notice_widget = K.box(self.notice.text, {width = inner, size = 13, lines = 2})
        group[#group + 1] = FrameContainer:new{padding = 0, padding_left = margin, padding_top = K.px(8), padding_bottom = K.px(8),
            margin = 0, bordersize = 0, self.notice_widget}
        group[#group + 1] = K.rule(self.width)
    end
    local head_h, pager_h, foot_h = group:getSize().h, K.px(T.HIT), K.px(T.SPACE.s)
    local room = math.floor(self.height * HEIGHT) - head_h - foot_h
    self:_paginate(inner, room)
    if #self.pages > 1 then self:_paginate(inner, room - pager_h) end
    local body_h = 0
    for _, page in ipairs(self.pages) do
        local h = 0
        for _, entry in ipairs(page) do h = h + entry.h end
        body_h = math.max(body_h, h)
    end
    self._top_h, self._body_h = self.height - head_h, body_h
    group[#group + 1] = TopContainer:new{dimen = Geom:new{w = self.width, h = body_h}, self:renderBody(self.width, body_h)}
    if #self.pages > 1 then
        group[#group + 1] = self:_pager(self.width)
        self.layout[#self.layout + 1] = self:_pagerFocus()
    else self.prev_button, self.next_button, self.pager_label, self.pager_jump = nil, nil, nil, nil end
    group[#group + 1] = K.vspace(foot_h)
    group:resetLayout()
    local size = group:getSize()
    self.area = Geom:new{x = 0, y = self.height - size.h, w = self.width, h = size.h}
    self[1] = BottomContainer:new{dimen = self.dimen:copy(),
        FrameContainer:new{padding = 0, margin = 0, bordersize = 0, background = K.WHITE, group}}
    self.ges_events = {TapBeside = {GestureRange:new{ges = "tap", range = self.dimen}},
        ShellSwipe = {GestureRange:new{ges = "swipe", range = self.dimen}}}
    self.key_events.Close = {{Device.input.group.Back}}
    self.key_events.NextPage = {{Device.input.group.PgFwd}}
    self.key_events.PrevPage = {{Device.input.group.PgBack}}
    if previous then previous:free() end
    self:_normalizeFocus()
    self:refocusWidget()
end

function Sheet:onTapBeside(_, ges)
    if ges.pos.y < self.area.y then self:close() end
    return true
end
function Sheet:onShellSwipe(_, ges)
    if ges.direction == "south" then self:close(); return true end
    Rows.onShellSwipe(self, _, ges)
    return true
end

function Sheet:setNotice(notice)
    self.notice = notice
    self:refresh()
end
function Sheet:refresh()
    if self.closed then return end
    self._page_key = nil
    self:refreshBody()
end
function Sheet:refreshBody()
    if self.closed then return end
    local before = self.area
    self:rebuild()
    -- Both are as wide as the screen and end at its bottom, unless the screen itself changed.
    local area = before.w ~= self.area.w and self.dimen or before.h > self.area.h and before or self.area
    UIManager:setDirty(area == self.area and self or "all", "ui", area)
end
function Sheet:onShow() UIManager:setDirty(self, "ui", self.area) end
function Sheet:onCloseWidget()
    if self._freed then return end
    self._freed, self.closed = true, true
    self:free()
    UIManager:setDirty(nil, "ui", self.area)
end
return Sheet
