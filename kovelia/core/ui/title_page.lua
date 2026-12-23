-- Title page (UX_SPEC 3): the detail image of a work without a cover. Laid out and rasterized once into a
-- BB8, stored as a BB8+ZSTD block next to the covers (variant "title"); afterwards every display only
-- decompresses it. The cache key is a fingerprint of every drawing input (titles, source, status,
-- chapter count, size, font file, renderer version), so a changed input draws a new page.
-- stats.layouts / stats.rasters count real drawing; a cache hit leaves both unchanged.
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local Hash = require("kovelia.core.infra.hash")
local ZstdBB = require("kovelia.core.infra.zstd_bb")

local TitlePage = {}
TitlePage.RENDERER = 7
TitlePage.RATIO = 1.42
TitlePage.MAX_LINES = 5

function TitlePage.resetStats()
    TitlePage.stats = {layouts = 0, rasters = 0, hits = 0, font_violations = 0}
end
TitlePage.resetStats()

local function font_floor(dpi)
    return math.max(12, math.floor(12 * dpi / 167 + 0.5))
end

-- KOReader scales the requested face. Observe the actual face of each painted widget,
-- not its logical size, discarded layout candidates or an omitted footer.
local function paint_text(widget, bb, x, y, min_px)
    local stats, px = TitlePage.stats, widget.face.size
    if not stats.min_font_px or px < stats.min_font_px then
        stats.min_font_px, stats.min_dpi_floor = px, min_px
    end
    if px < min_px or px < 12 then stats.font_violations = stats.font_violations + 1 end
    widget:paintTo(bb, x, y)
    widget:free()
end

local palette = {white = Blitbuffer.COLOR_WHITE, black = Blitbuffer.COLOR_BLACK, light = Blitbuffer.COLOR_GRAY_E,
    gray = Blitbuffer.COLOR_GRAY_D, dark = Blitbuffer.COLOR_DARK_GRAY}
local neutral = {name = "", bg = "light", band = "light", ink = "black", band_ink = "black", rule = true}
local sources, fallback = {}, neutral

function TitlePage.setSources(sources_map, default)
    sources, fallback = sources_map or {}, default or neutral
end

local function style_of(book, opts)
    local ref = book.ref or book
    return opts and opts.source_style or sources[ref.provider_id] or fallback
end

-- The serif face for titles, if the device has one; else KOReader's CJK sans in bold.
local serif
local function serif_font()
    if serif ~= nil then return serif or nil end
    serif = false
    local ok, FontList = pcall(require, "fontlist")
    if not ok then return nil end
    local best
    for _, path in ipairs(FontList:getFontList()) do
        local name = path:match("[^/]+$") or ""
        local rank = name:match("^NotoSerifCJK") and 1 or name:match("^SourceHanSerif") and 2 or nil
        if rank and name:match("Bold") then rank = rank - 0.5 end
        if rank and (not best or rank < best.rank) then best = {rank = rank, path = path} end
    end
    if best then
        local lfs = require("libs/libkoreader-lfs")
        local attr = lfs.attributes(best.path) or {}
        -- Super OTC collections order JP, KR, SC, TC, HK: the simplified Chinese face is index 2.
        serif = {path = best.path, index = best.path:match("%.ttc$") and 2 or nil,
            bold = best.path:match("Bold") ~= nil,
            digest = Hash.sha256(best.path .. "\0" .. tostring(attr.size) .. "\0" .. tostring(attr.modification)):sub(1, 16)}
    end
    return serif or nil
end

local function face(px, which)
    local scale = Device.screen:scaleBySize(1000) / 1000
    local size = math.max(1, px / scale)
    local s = which == "title" and serif_font()
    if s then
        local f = Font:getFace(s.path, size, s.index)
        if f then return f, s.bold end
    end
    return Font:getFace("cfont", size), false
end

local function clean(v)
    if type(v) ~= "string" then return nil end
    local s = v:gsub("[%c]+", " "):match("^%s*(.-)%s*$")
    return s ~= "" and s or nil
end

-- Chinese title without the subtitle after 「～」; the Japanese title when there is no Chinese one;
-- the full title when cutting the subtitle leaves nothing.
function TitlePage.displayTitle(book)
    local zh = clean(book.title_zh)
    if zh then
        local normalized = zh:gsub("〜", "～"):gsub("~", "～")
        local main = clean(normalized:match("^(.-)～") or zh)
        return main or zh
    end
    return clean(book.title_jp) or "未命名作品"
end

function TitlePage.footer(book)
    local state = clean(book.type) or clean(book.status)
    local total = tonumber(book.total)
    local parts = {}
    if state then parts[#parts + 1] = state end
    if total and total > 0 then parts[#parts + 1] = string.format("%d 话", total) end
    return #parts > 0 and table.concat(parts, " · ") or nil
end

-- Very narrow slots can only accommodate a title.
local function is_compact(w, min_px, opts)
    if opts and opts.compact then return true end
    return w < math.floor(min_px * 6)
end

-- Cache key: every input that changes a pixel.
function TitlePage.key(book, w, h, opts)
    local s = serif_font()
    local style = style_of(book, opts)
    local ref = book.ref or book
    local dpi = Device.screen:getDPI() or 167
    local min_px = font_floor(dpi)
    local parts = {style.name, style.label or "", style.bg, style.band, style.band_ink, style.ink, tostring(style.rule),
        "r" .. TitlePage.RENDERER, is_compact(w, min_px, opts) and "c" or "f", tostring(w), tostring(h), tostring(dpi),
        ref.kind or "", ref.provider_id or "", TitlePage.displayTitle(book), TitlePage.footer(book) or "",
        s and s.digest or "cfont", tostring(Device.screen:scaleBySize(1000))}
    return "tp:" .. Hash.sha256(table.concat(parts, "\0")):sub(1, 32)
end

-- Narrowest width that keeps the line count: lines of even length instead of one short last line.
local function balanced(text, f, bold, width, max_h, ink, bg, max_lines)
    local limit = max_lines or TitlePage.MAX_LINES
    local function box(wd)
        TitlePage.stats.layouts = TitlePage.stats.layouts + 1
        return TextBoxWidget:new{text = text, face = f, width = wd, height = max_h, height_adjust = true,
            height_overflow_show_ellipsis = true, alignment = "center", bold = bold, fgcolor = ink, bgcolor = bg,
            line_height = 0.25}
    end
    local full = box(width)
    local lines = #(full.vertical_string_list or {})
    if lines <= 1 or lines >= limit then return full end
    local lo, hi, best = math.floor(width / 2), width, nil
    while hi - lo > 4 do
        local mid = math.floor((lo + hi) / 2)
        local candidate = box(mid)
        if #(candidate.vertical_string_list or {}) == lines then
            if best then best:free() end
            best, hi = candidate, mid
        else
            candidate:free()
            lo = mid
        end
    end
    if best then full:free(); return best end
    return full
end

-- Never let TextWidget abbreviate the source or the chapter count mid-word.
local function fitting_label(text, short, font, ink, width)
    for _, value in ipairs({text, short}) do
        local widget = TextWidget:new{text=value, face=font, fgcolor=ink}
        if widget:getWidth() <= width then return widget end
        widget:free()
    end
end

-- Draws the page into a new BB8 of w x h.
function TitlePage.draw(book, w, h, opts)
    local spec = style_of(book, opts)
    local style = {name = spec.name, bg = palette[spec.bg], ink = palette[spec.ink], band = palette[spec.band],
        band_ink = palette[spec.band_ink], rule = spec.rule}
    local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BB8)
    TitlePage.stats.rasters = TitlePage.stats.rasters + 1
    bb:fill(style.bg)
    local dpi = Device.screen:getDPI() or 167
    local min_px = font_floor(dpi)
    local pad = math.max(4, math.floor(w * 0.08))
    local function framed()
        bb:paintBorder(0, 0, w, h, Device.screen:scaleBySize(1), Blitbuffer.COLOR_BLACK, 0)
        return bb
    end
    if is_compact(w, min_px, opts) then
        local title_px = math.max(min_px, math.floor(w * 0.16))
        local tf, real_bold = face(title_px, "title")
        local line_h = math.floor(tf.size * 1.25 + 0.5)
        local lines = math.min(4, math.floor((h - 2 * pad) / line_h))
        if lines < 1 then return framed() end
        local title = balanced(TitlePage.displayTitle(book), tf, not real_bold, math.max(1, w - 2 * pad),
            lines * line_h, style.ink, style.bg, lines)
        local ts = title:getSize()
        paint_text(title, bb, math.floor((w - ts.w) / 2), math.floor((h - ts.h) / 2), min_px)
        return framed()
    end
    local band_px = math.max(min_px, math.floor(w * 0.075))
    local band_h = math.floor(band_px * 1.9)
    local footer_text = TitlePage.footer(book)
    local foot_px = math.max(min_px, math.floor(w * 0.07))
    local total = tonumber(book.total)
    local short = total and total > 0 and string.format("%d 话", total) or nil
    local foot = fitting_label(footer_text, short, face(foot_px, "footer"), style.ink, w - 2 * pad)
    local foot_h = foot and foot:getSize().h or 0
    local rule_w, rule_h, gap = math.max(8, math.floor(w * 0.16)), math.max(1, math.floor(w / 100)), math.floor(w * 0.05)
    local title_px = math.max(min_px, math.floor(w * 0.12))
    local needed = math.floor(title_px * 1.5)
    local avail = h - band_h - 2 * pad - foot_h - rule_h - 2 * gap
    if avail < needed then
        if foot then foot:free(); foot = nil end
        rule_h = 0
        avail = h - band_h - 2 * pad
        if avail < needed then
            band_h = 0
            avail = h - 2 * pad
        end
    end
    if band_h > 0 then
        bb:paintRect(0, 0, w, band_h, style.band)
        local band = fitting_label(style.name, spec.label, face(band_px, "band"), style.band_ink, w - 2 * pad)
        if band then
            local bs = band:getSize()
            paint_text(band, bb, math.floor((w - bs.w) / 2), math.floor((band_h - bs.h) / 2), min_px)
        end
        if style.rule then bb:paintRect(pad, band_h - 2, w - 2 * pad, 2, style.band_ink) end
    end
    local tf, real_bold = face(title_px, "title")
    local title = balanced(TitlePage.displayTitle(book), tf, not real_bold, w - 2 * pad,
        math.max(title_px, math.min(avail, math.floor(TitlePage.MAX_LINES * title_px * 1.3))), style.ink, style.bg)
    local ts = title:getSize()
    local top = band_h + pad + math.max(0, math.floor((avail - ts.h) * 0.4))
    paint_text(title, bb, math.floor((w - ts.w) / 2), top, min_px)
    if rule_h > 0 then
        local y = h - pad - foot_h - gap - rule_h
        bb:paintRect(math.floor((w - rule_w) / 2), y, rule_w, rule_h, style.ink)
    end
    if foot then
        local fs = foot:getSize()
        paint_text(foot, bb, math.floor((w - fs.w) / 2), h - pad - fs.h, min_px)
    end
    return framed()
end

-- A fresh BB8 (owned by the caller) of the title page of `book` at width w (height by the grid ratio
-- unless given), from the cache when it has one. covers: the Covers service (shared memory LRU and
-- GlobalDB store).
function TitlePage.image(covers, book, w, h, opts)
    w = math.floor(w)
    h = math.floor(h or w * TitlePage.RATIO)
    if not covers then return TitlePage.draw(book, w, h, opts) end
    local key = TitlePage.key(book, w, h, opts)
    local cached = covers:image(key, covers.TITLE)
    if cached then
        TitlePage.stats.hits = TitlePage.stats.hits + 1
        return cached
    end
    local bb = TitlePage.draw(book, w, h, opts)
    local packed = ZstdBB.compressToString(bb)
    if packed then covers:put(key, covers.TITLE, packed) end
    return bb
end

return TitlePage
