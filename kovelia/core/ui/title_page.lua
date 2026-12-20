-- Title page (UX_SPEC 3): the grid image of a work without a cover. Laid out and rasterized once into a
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
TitlePage.RENDERER = 5
TitlePage.RATIO = 1.42
TitlePage.MAX_LINES = 5
TitlePage.stats = {layouts = 0, rasters = 0, hits = 0}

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
        local main = clean(zh:match("^(.-)～") or zh:match("^(.-)~") or zh)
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

-- Compact thumbnail title page (explicitly requested by the 54-unit resume card, or very narrow slots).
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
    local min_px = math.max(12, math.floor(12 * dpi / 167 + 0.5))
    local parts = {style.name, style.bg, style.band, style.band_ink, style.ink, tostring(style.rule),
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

-- Draws the page into a new BB8 of w x h.
function TitlePage.draw(book, w, h, opts)
    local spec = style_of(book, opts)
    local style = {name = spec.name, bg = palette[spec.bg], ink = palette[spec.ink], band = palette[spec.band],
        band_ink = palette[spec.band_ink], rule = spec.rule}
    local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BB8)
    TitlePage.stats.rasters = TitlePage.stats.rasters + 1
    bb:fill(style.bg)
    local dpi = Device.screen:getDPI() or 167
    local min_px = math.max(12, math.floor(12 * dpi / 167 + 0.5))
    -- Compact thumbnail variant for narrow slots (the 54-unit resume card).
    if is_compact(w, min_px, opts) then
        local border = 1
        bb:paintBorder(0, 0, w, h, border, style.ink, 0)
        local pad = math.max(4, math.floor(w * 0.08))
        local title_px = math.max(10, math.floor(w * 0.16))
        local tf, real_bold = face(title_px, "title")
        local avail = math.max(title_px, h - 2 * pad)
        local title = balanced(TitlePage.displayTitle(book), tf, not real_bold, math.max(1, w - 2 * pad),
            math.max(title_px, math.min(avail, math.floor(4 * title_px * 1.3))), style.ink, style.bg, 4)
        local ts = title:getSize()
        title:paintTo(bb, math.floor((w - ts.w) / 2), math.max(pad, math.floor((h - ts.h) / 2)))
        title:free()
        return bb
    end
    local pad = math.max(4, math.floor(w * 0.08))
    local band_px = math.max(10, math.min(math.floor(w * 0.115), math.max(min_px, math.floor(w * 0.075))))
    local band_h = math.floor(band_px * 1.9)
    bb:paintRect(0, 0, w, band_h, style.band)
    local bf = face(band_px, "band")
    local band = TextWidget:new{text = style.name, face = bf, fgcolor = style.band_ink, max_width = w - 2 * pad}
    local bs = band:getSize()
    band:paintTo(bb, math.floor((w - bs.w) / 2), math.floor((band_h - bs.h) / 2))
    band:free()
    if style.rule then bb:paintRect(pad, band_h - 2, w - 2 * pad, 2, style.band_ink) end
    local footer_text = TitlePage.footer(book)
    local foot_px = math.max(10, math.min(math.floor(w * 0.105), math.max(min_px, math.floor(w * 0.07))))
    local foot = footer_text and TextWidget:new{text = footer_text, face = face(foot_px, "footer"), fgcolor = style.ink,
        max_width = w - 2 * pad}
    local foot_h = foot and foot:getSize().h or 0
    local rule_w, rule_h, gap = math.max(8, math.floor(w * 0.16)), math.max(1, math.floor(w / 100)), math.floor(w * 0.05)
    local title_px = math.max(min_px, math.floor(w * 0.12))
    local tf, real_bold = face(title_px, "title")
    local avail = h - band_h - 2 * pad - foot_h - rule_h - 2 * gap
    local title = balanced(TitlePage.displayTitle(book), tf, not real_bold, w - 2 * pad,
        math.max(title_px, math.min(avail, math.floor(TitlePage.MAX_LINES * title_px * 1.3))), style.ink, style.bg)
    local ts = title:getSize()
    local top = band_h + pad + math.max(0, math.floor((avail - ts.h) * 0.4))
    title:paintTo(bb, math.floor((w - ts.w) / 2), top)
    title:free()
    local y = h - pad - foot_h - gap - rule_h
    bb:paintRect(math.floor((w - rule_w) / 2), y, rule_w, rule_h, style.ink)
    if foot then
        local fs = foot:getSize()
        foot:paintTo(bb, math.floor((w - fs.w) / 2), h - pad - fs.h)
        foot:free()
    end
    return bb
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
