-- Shared e-ink primitives: monochrome hierarchy by weight, size and whitespace.
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local T = require("kovelia.core.ui.tokens")
local TitlePage = require("kovelia.core.ui.title_page")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local VerticalSpan = require("ui/widget/verticalspan")
local Screen = Device.screen

local K = {
    BLACK=Blitbuffer.COLOR_BLACK, WHITE=Blitbuffer.COLOR_WHITE, MUTED=Blitbuffer.COLOR_DARK_GRAY,
    RULE=Blitbuffer.COLOR_LIGHT_GRAY, PAPER=Blitbuffer.COLOR_GRAY_E, SHADOW=Blitbuffer.COLOR_GRAY_9,
}
function K.px(n) return Screen:scaleBySize(n) end
function K.face(size, title) return Font:getFace(title and "tfont" or "cfont", math.max(T.FONT.min, size)) end

function K.bookTitle(book)
    return (book.title_zh ~= "" and book.title_zh) or (book.title_jp ~= "" and book.title_jp)
        or (book.title ~= "" and book.title) or "未命名作品"
end

function K.text(value, o)
    o = o or {}
    return TextWidget:new{text=value or "", face=K.face(o.size or 16, o.title), bold=o.bold,
        max_width=o.width, fgcolor=o.color or K.BLACK}
end
-- Wrapped text bounded to a number of lines; truncation ends with an ellipsis.
function K.box(value, o)
    local face = K.face(o.size or 16, o.title)
    return TextBoxWidget:new{text=value or "", face=face, bold=o.bold, width=o.width,
        alignment=o.align or "left", fgcolor=o.color or K.BLACK, bgcolor=o.bg,
        height=o.lines and math.ceil(face.size * 1.35) * o.lines or nil,
        height_adjust=not o.fixed, height_overflow_show_ellipsis=true}
end
function K.rule(width, o)
    o = o or {}
    return LineWidget:new{dimen=Geom:new{w=width, h=o.h or K.px(1)}, background=o.color or K.RULE}
end
function K.vspace(h) return VerticalSpan:new{width=math.max(0, h)} end
function K.hspace(w) return HorizontalSpan:new{width=math.max(0, w)} end

-- A tappable region; focus inverts it so keyboard/page-key devices stay usable. Cards that
-- show a cover image use an outline instead (UX_SPEC §1.2: focus never inverts a cover); the
-- outline's width is always reserved, so focusing does not change the layout.
local Tap = InputContainer:extend{}
function Tap:init()
    local border = self.focus_border and K.px(2) or 0
    -- A child that paints its own inversion needs no extra focus frame.
    self.frame = self.invert_child and not self.focus_border and self.child
        or FrameContainer:new{padding=0, margin=0, bordersize=border, color=K.WHITE, self.child}
    self[1] = self.frame
    local size = self.frame:getSize()
    self.dimen = Geom:new{w=size.w, h=size.h}
    self.ges_events = {TapItem={GestureRange:new{ges="tap", range=function() return self.dimen end}},
        HoldItem={GestureRange:new{ges="hold", range=function() return self.dimen end}}}
end
function Tap:onTapItem() if self.callback then self.callback() end; return true end
function Tap:onHoldItem() (self.hold_callback or self.callback or function() end)(); return true end
function Tap:onFocus()
    if self.focus_border then self.frame.color = K.BLACK else self.frame.invert = true end
    return true
end
function Tap:onUnfocus()
    if self.focus_border then self.frame.color = K.WHITE else self.frame.invert = false end
    return true
end
K.Tap = Tap
function K.tap(child, callback, hold, o)
    return Tap:new{child=child, callback=callback, hold_callback=hold, focus_border=o and o.focus_border,
        invert_child=o and o.invert_child}
end
K.FOCUS_BORDER = function() return K.px(2) end

-- Pill filter: the active state is inverted, readable without colour.
function K.chip(label, active, callback, size)
    local inner = K.text(label, {size=size or 15, bold=active, color=active and K.WHITE or K.BLACK})
    local frame = FrameContainer:new{padding_left=K.px(10), padding_right=K.px(10), padding_top=K.px(1),
        padding_bottom=K.px(1), margin=0, bordersize=K.px(1), color=active and K.BLACK or K.SHADOW,
        radius=K.px(12), background=active and K.BLACK or K.WHITE, inner}
    local size_px = frame:getSize()
    return K.tap(CenterContainer:new{dimen=Geom:new{w=math.max(K.px(T.HIT_MIN), size_px.w),
        h=math.max(K.px(T.HIT_MIN), size_px.h)}, frame}, callback)
end
-- Square checkbox: an inverted box with a check mark when selected.
function K.checkbox(checked, size)
    local side = K.px(size or 22)
    return FrameContainer:new{width=side, height=side, padding=0, margin=0, bordersize=K.px(2),
        color=K.BLACK, background=checked and K.BLACK or K.WHITE,
        CenterContainer:new{dimen=Geom:new{w=side - 2 * K.px(2), h=side - 2 * K.px(2)},
            K.text(checked=="partial" and "−" or checked and "\u{2713}" or "", {size=size and size - 6 or 16, bold=true, color=K.WHITE})}}
end
-- The one solid action per screen: black background, white bold label (KOReader's Button keeps
-- a black label on any background, so the colours are re-applied after every init/enable/disable).
local Button
local function style_primary(button)
    local frame = button.frame or button[1]
    if frame then frame.background = button.enabled and K.BLACK or K.PAPER; frame.color = button.enabled and K.BLACK or K.RULE end
    if button.label_widget then button.label_widget.fgcolor = button.enabled and K.WHITE or K.MUTED end
end
function K.primaryButton(o)
    Button = Button or require("ui/widget/button")
    local button = Button:new{text=o.text, width=o.width, height=math.max(o.height or 0, K.px(T.HIT_PRIMARY)), radius=o.radius or K.px(6),
        bordersize=K.px(2), margin=0, padding=0, background=K.BLACK, text_font_size=o.size or 18,
        text_font_bold=true, enabled=o.enabled ~= false, show_parent=o.show_parent, callback=o.callback}
    button.init = function(self) Button.init(self); style_primary(self) end
    button.enable = function(self) Button.enable(self); style_primary(self) end
    button.disable = function(self) Button.disable(self); style_primary(self) end
    style_primary(button)
    return button
end
K.stylePrimary = style_primary

function K.badge(label)
    return FrameContainer:new{padding_left=K.px(5), padding_right=K.px(5), padding_top=0, padding_bottom=0,
        margin=0, bordersize=0, background=K.BLACK, K.text(label, {size=T.FONT.min, bold=true, color=K.WHITE})}
end

function K.progressBar(width, ratio, opts)
    opts = opts or {}
    local h = K.px(4)
    local fill = math.floor(width * math.max(0, math.min(1, ratio or 0)))
    local bar = HorizontalGroup:new{}
    if fill > 0 then bar[#bar+1] = K.rule(fill, {h=h, color=opts.color or K.BLACK}) end
    if fill < width then bar[#bar+1] = K.rule(width - fill, {h=h, color=opts.background or K.RULE}) end
    return bar
end

local cover_loader
function K.setCoverLoader(loader) cover_loader = loader end

-- A fixed slot owns a fresh BB8, never a reference into the compressed LRU. Treat rasterized text
-- as an icon for the host's software dither and night-mode paths. There is no title-page overlay.
function K.cover(o)
    local book, covers = o.book, o.covers or cover_loader
    local key = covers and covers:coverKey(book.cover)
    local image = key and covers:image(key)
    -- A window-wide dither hint is viral in UIManager. Dither only the privately decoded
    -- cached cover. Asynchronous arrivals instead request hardware dither on their slot.
    if image and Screen.hw_dithering then image:ditherblitFrom(image) end
    local function widget(bb, real)
        return ImageWidget:new{image=bb, image_disposable=true, width=o.width, height=o.height,
            scale_factor=0, is_icon=not real, alpha=false}
    end
    local bb = image or TitlePage.image(covers, book, o.width, o.height, o)
    local slot = FrameContainer:new{width=o.width, height=o.height, padding=0, margin=0, bordersize=0,
        has_real_cover=image ~= nil, widget(bb, image ~= nil)}
    function slot:refreshCover()
        if self.has_real_cover or not key then return false end
        local arrived = covers:image(key)
        if not arrived then return false end
        self[1]:free()
        self[1], self.has_real_cover = widget(arrived, true), true
        return true
    end
    return slot
end
return K
