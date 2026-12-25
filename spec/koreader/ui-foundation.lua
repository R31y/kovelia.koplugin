-- Stage 5.1 UI foundation: persistent chrome, O(visible) list pages, in-place selection,
-- dithering only for pages with real cover images, and the solid primary button.
-- Synthetic fixtures, real native KOReader widgets, no network.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root = assert(os.getenv("KOVELIA_SOURCE_DIR"))
local evidence = assert(os.getenv("KOVELIA_EVIDENCE_DIR"))
package.path = root .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
G_reader_settings:saveSetting("language", "zh_CN")
require("gettext").changeLang("zh_CN")
local Device = require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")
local UIManager = require("ui/uimanager")
local TextWidget = require("ui/widget/textwidget")
local T = require("kovelia.core.ui.tokens")
local K = require("kovelia.core.ui.kit")
local Rows = require("kovelia.core.ui.rows")
local Grid = require("kovelia.core.ui.grid")
local Meta = require("kovelia.domain.novelia_meta")
local TitlePage = require("kovelia.core.ui.title_page")
TitlePage.setSources(Meta.sources, Meta.wenku)

local W, H = Device.screen:getWidth(), Device.screen:getHeight()
local counts = {text = 0}
local dirty = {}
local orig_text = TextWidget.new
TextWidget.new = function(...) counts.text = counts.text + 1; return orig_text(...) end
local orig_dirty = UIManager.setDirty
UIManager.setDirty = function(mgr, widget, refresh, region, dither)
    local dithered = dither == true or (dither == nil and type(widget) == "table" and widget.dithered == true)
    dirty[#dirty + 1] = {widget = widget, region = region, dither = dithered}
    return orig_dirty(mgr, widget, refresh, region, dither)
end
local function reset() counts.text = 0; dirty = {} end
local function paint() UIManager:forceRePaint() end
local function is_full(region)
    if type(region) == "function" then return false end
    return not region or region.w * region.h >= W * H * 0.9
end
-- Every repaint is a region below the header (the chrome is not repainted), never dithered.
local function no_full_or_dither(what, top_h)
    assert(#dirty > 0, what .. ": nothing repainted")
    for _, d in ipairs(dirty) do
        assert(not d.dither, what .. ": text-only change requested dithering")
        assert(type(d.region) == "table" and d.region.y, what .. ": whole-window repaint")
        if top_h then assert(d.region.y >= top_h, what .. ": repaint includes the header") end
        assert(not (d.region.y == 0 and is_full(d.region)), what .. ": full-screen repaint")
    end
end

-- The chapter tap owns a single cell. Its focus inversion includes the separator.
do
    local BB = require("ffi/blitbuffer")
    local width, height = W - 2 * K.px(18), K.px(44)
    local item = {kind="toc_chapter", ordinal=7, title="标题", current=true, downloaded=true,
        date=os.time{year=2026, month=3, day=4}, check=false, callback=function() end}
    reset()
    assert(Rows:_height(item, width) == height and counts.text == 0)
    local tap = Rows:_tocChapter(item, width)
    local cell = tap[1]
    assert(tap:getSize().w == width and tap:getSize().h == height)
    assert(#cell == 3 and cell[1].text == "7  标题" and cell[2].text == "读到这里 · ✓ 2026-03-04")
    for _, title in ipairs({"第7話 始", "７．始", "007 始", "【7】始"}) do
        local row = Rows:_tocChapter({ordinal=7, title=title}, width)
        assert(row[1].text == title and row[2].text == "", "repeated ordinal: " .. row[1].text); row:free()
    end
    local other = Rows:_tocChapter({ordinal=7, title="70年代", translators={}}, width)
    assert(other[1].text == "7  70年代" and other[2].text == "无译文"); other:free()
    assert(cell[3].background == K.WHITE)
    local bb = BB.new(width, height, BB.TYPE_BB8)
    local function paint_row()
        bb:fill(K.WHITE)
        tap:paintTo(bb, 0, 0)
        return BB.tostring(bb)
    end
    local normal = paint_row()
    assert(bb:getPixel(0, height - 1) == K.RULE)
    bb:invertRect(0, 0, width, height)
    local inverted = BB.tostring(bb)
    tap:onFocus(); assert(paint_row() == inverted)
    tap:onUnfocus(); assert(paint_row() == normal)
    bb:free(); tap:free()
    print("PASS chapter children, fixed hit area and full-row focus inversion")
end

-- 1. A 668-row list builds only the current page; a page turn keeps the chrome.
local rows = {}
for i = 1, 668 do
    rows[i] = {kind = "toc_chapter", ordinal = i, title = "原生控件目录性能", current = i == 1,
        downloaded = i <= 50, translators = i == 1 and {"sakura", "gpt", "youdao"} or nil, callback = function() end}
end
reset()
local view = Rows:new{title = "目录", caption = "668 章", back = true, rows = rows}
UIManager:show(view); paint()
local per_page = #view.pages[1]
assert(per_page > 3 and #view.pages >= 668 / per_page, "pagination")
assert(counts.text <= per_page * 2 + 40, "mount built more than one page of rows: " .. counts.text)
assert(view.pages[1][1].widget:getSize().h >= K.px(T.HIT_MIN))
assert(view._pager_h == K.px(48) and view.pager_jump:getSize().h == K.px(48))
assert(view.dithered == false, "a text page must not dither")
local generation, title = view.render_generation, view.title_widget
reset()
view:onNextPage(); paint()
assert(view.page == 2)
assert(view.render_generation == generation and view.title_widget == title, "a page turn rebuilt the chrome")
assert(counts.text <= per_page * 2 + 2, "a page turn built more than one page: " .. counts.text .. " for " .. per_page)
no_full_or_dither("page turn", view._top_h)
for p, page in ipairs(view.pages) do
    for _, entry in ipairs(page) do
        assert((p == view.page) == (entry.widget ~= nil), "row widgets exist outside the current page")
    end
end
assert(view.pager_label.text == "2 / " .. #view.pages, "pager label updated in place")
print(string.format("METRIC %dx%d rows_per_page=%d page_turn_text_widgets=%d", W, H, per_page, counts.text))
view:close(); paint()
print("PASS 668-row list: mount and page turns build one page, chrome kept, body-only repaint without dither")

-- 2. A checkbox tap rebuilds only its row and updates the chrome in place.
local items, chosen, pick, selected = {}, nil, nil, 0
local function footer_spec()
    return {text=selected == 0 and "请选择" or "下载 " .. selected .. " 章", enabled=selected > 0,
        callback=function()
            chosen = {}
            for _, item in ipairs(items) do if item.check then chosen[#chosen+1] = item end end
        end}
end
local function selection_changed()
    pick:setCaption("已选 " .. selected .. " / 500")
    pick:setFooter(footer_spec())
end
for i = 1, 500 do
    local item = {text="第 " .. i .. " 话", check=false}
    item.callback = function()
        item.check = not item.check
        selected = selected + (item.check and 1 or -1)
        pick:replaceRow(i, item)
        selection_changed()
    end
    items[i] = item
end
local function all_action(check)
    local label = check and "全选" or "取消全选"
    return {key="select_all", text=label, alt_text="取消全选", callback=function()
        for _, item in ipairs(items) do item.check = check end
        selected = check and #items or 0
        pick.actions = {all_action(not check)}
        pick:setActionText("select_all", pick.actions[1].text)
        pick:refreshBody()
        selection_changed()
    end}
end
pick = Rows:new{title="选择章节", rows=items, caption="已选 0 / 500", actions={all_action(true)}, footer=footer_spec()}
UIManager:show(pick)
paint()
assert(pick.footer_button.enabled == false and pick.footer_button.label_widget.fgcolor == K.MUTED,
    "an empty selection disables the primary button")
generation = pick.render_generation
local body_generation = pick.body_generation
local caption_widget, footer = pick.caption_widget, pick.footer_button
reset()
pick.rows[1].callback(); paint()
assert(pick.render_generation == generation and pick.body_generation == body_generation, "toggle rebuilt the page")
assert(pick.rows[1].check == true and pick.pages[1][1].widget ~= nil, "row 1 checked in place")
assert(counts.text <= 4, "toggle created " .. counts.text .. " text widgets")
print(string.format("METRIC %dx%d checkbox_toggle_text_widgets=%d repaints=%d", W, H, counts.text, #dirty))
no_full_or_dither("checkbox toggle")
assert(pick.caption_widget == caption_widget and pick.caption_widget.text == "已选 1 / 500", "caption in place")
assert(pick.footer_button == footer and footer.text == "下载 1 章" and footer.enabled, "footer in place")
assert(footer.label_widget.fgcolor == K.WHITE and footer.frame.background == K.BLACK, "primary button is white on black")
pick.rows[1].callback(); paint()
assert(footer.enabled == false and footer.text == "请选择", "deselecting disables the footer")
-- Select all repaints only the viewport and chrome.
generation = pick.render_generation
reset()
pick.action_buttons.select_all.callback(); paint()
assert(pick.render_generation == generation, "select all rebuilt the chrome")
assert(pick.action_buttons.select_all.text == "取消全选" and footer.text == "下载 500 章")
for _, entry in ipairs(pick.pages[pick.page]) do assert(entry.item.check == true) end
no_full_or_dither("select all", nil)
footer.callback(); paint()
assert(#chosen == 500, "confirm returns the selection")
print("PASS picker: checkbox and select-all update in place; primary button white on black, dimmed when empty")

assert(footer:getSize().h >= K.px(52))
pick.action_buttons.select_all.callback(); paint()
assert(not footer.enabled and pick.action_buttons.select_all.text == "全选", "mounted button dispatched stale action")
pick:close(); paint()
print("PASS header action buttons dispatch the current callback")

local Browse = require("kovelia.domain.browse")
local function within(cell)
    for _, widget in ipairs(cell) do
        local d = widget:getSize()
        assert(widget.cell_x >= 0 and widget.cell_x + d.w <= cell.dimen.w, "card width: " .. (widget.text or ""))
        assert(widget.cell_y >= 0 and widget.cell_y + d.h <= cell.dimen.h, "card height: " .. widget.cell_y .. " " .. d.h .. " " .. cell.dimen.h)
    end
    local right = cell.right or cell.badge
    if right then assert(cell.left.cell_x + cell.left:getWidth() <= right.cell_x, "bottom line overlap") end
end

do
    local Cell = require("kovelia.core.ui.book_cell")
    local function wrapped(value, fit)
        local probe_text = K.text(fit, {size=15, bold=true})
        local width = probe_text:getWidth()
        probe_text:free()
        local cell = Cell:new{}
        cell:titles(value, 0, 0, width, 15, K.px(20), 3)
        local parts = {}
        for i, line in ipairs(cell.lines) do
            assert(line:getWidth() <= width, "wrapped line overflow")
            parts[i] = line:getFittedText()
        end
        cell:free()
        return table.concat(parts, "|")
    end
    assert(wrapped("BITTER×SWEET BLOOD", "BITTER×SWEET BL") == "BITTER×SWEET|BLOOD", "word split")
    for _, word in ipairs({"A-12", "B.C", "it's", "Café"}) do
        assert(wrapped("测试书名 " .. word, "测试书名 B.") == "测试书名|" .. word, word)
    end
    for _, mark in ipairs(require("util").splitToChars("，。、！？：；）】」』…～")) do
        assert(wrapped("甲乙丙" .. mark .. "丁", "甲乙丙") == "甲乙|丙" .. mark .. "丁", "closing " .. mark)
    end
    for _, mark in ipairs(require("util").splitToChars("（【「『")) do
        assert(wrapped("甲乙" .. mark .. "丙丁", "甲乙" .. mark) == "甲乙|" .. mark .. "丙丁", "opening " .. mark)
    end
    for _, space in ipairs({" ", "　", "  ", " 　"}) do
        local lines = wrapped("甲乙丙" .. space .. "，丁", "甲乙丙")
        assert(not lines:find("|，", 1, true) and lines:gsub("[%s|]", "") == "甲乙丙，丁", "spaced punctuation: " .. lines)
    end
    assert(wrapped("ABCDEFGHI", "ABCD"):gsub("|", "") == "ABCDEFGHI", "oversized word")
    print("PASS title wrapping: words, internal punctuation, CJK line boundaries and overlong words")
end

do
    local books, long = {}, string.rep("超长书名与副标题", 20)
    for i = 1, 20 do
        books[i] = {key=tostring(i), provider_id="syosetu", title_zh=long, type="已完结", total=54321, points=1049888,
            counts={sakura=12345, gpt=0, youdao=0}, keywords={"転生", long, "未知", "オリジナル"}}
    end
    books[2].keywords = nil
    for _, density in ipairs({"standard", "compact", "comfortable"}) do
        local extra = density == "compact" and 1 or density == "comfortable" and -1 or 0
        local grid = Grid:new{books=books, density=density, card=Browse.catalog, segments={{key="web", text="网络小说", active=true}},
            nav={items={{text="发现"}}}, filters={{text="全部来源"}}}
        UIManager:show(grid); paint()
        assert(grid.cols == 2 and grid.rows == 5+extra and #grid.cells == grid.page_size)
        local cell = grid.cells[1].child
        assert(#cell.lines == 3-extra and select(2, cell.lines[#cell.lines]:getFittedText()) == true, "title ellipsis")
        assert(#cell.tags == 2 and cell.tags[1].text == "转生" and cell.tags[2].text == "未知" and #grid.cells[2].child.tags == 0)
        assert(cell.badge.text == "完结" and cell.left.text == "1,049,888 pt" and not cell.left:isTruncated() and not cell.right)
        assert(cell.lines[1].cell_y >= cell.left.cell_y + cell.left:getSize().h, "title under the head line")
        assert(cell.tags[1].cell_y >= cell.lines[#cell.lines].cell_y + K.px(14), "tags under the title")
        within(cell)
        if extra == 0 then
            local BB = require("ffi/blitbuffer")
            local tap = grid.cells[1]
            local bb = BB.new(tap.dimen.w, tap.dimen.h, BB.TYPE_BB8)
            bb:fill(K.WHITE); tap:paintTo(bb, 0, 0)
            local normal = BB.tostring(bb)
            bb:invertRect(0, 0, tap.dimen.w, tap.dimen.h)
            local focused = BB.tostring(bb)
            tap:onFocus(); bb:fill(K.WHITE); tap:paintTo(bb, 0, 0); assert(BB.tostring(bb) == focused)
            tap:onUnfocus(); bb:fill(K.WHITE); tap:paintTo(bb, 0, 0); assert(BB.tostring(bb) == normal)
            bb:free()
            assert(grid:pageCount() == 2 and #grid.cells == 10)
            grid:onNextPage(); paint()
            assert(grid.cells[1].book == books[11] and grid.cells[10].book == books[20])
            grid:setNotice({text="离线 · 显示缓存内容"}); paint()
            assert(grid.cells[1].book == books[11] and grid.notice_widget.text == "离线 · 显示缓存内容")
            within(grid.cells[1].child)
        end
        grid:close(); paint()
        local covers = Grid:new{card=Browse.catalog, cover_grid=true, density=density, books={{key="w", kind="wenku", title_zh=long}}}
        assert(covers.cols == 4+extra and covers.rows == 2 and #covers.cells[1].child.lines == 2)
        within(covers.cells[1].child); covers:free()
    end
    local filters = {}
    for i, value in ipairs({"网络小说", "成为小说家吧", "全部类型", "全部分级", "全部译文", "最近更新"}) do
        filters[i] = {key=i, text=value, non_default=true}
    end
    local search = Grid:new{card=Browse.catalog, filters=filters, back=true, edit_title=function() end}
    UIManager:show(search); paint()
    local edge = 0
    for _, button in ipairs(search.filter_buttons) do
        local d = button.dimen
        assert(d.x >= edge and d.w >= K.px(44) and d.h >= K.px(44) and not button.label:isTruncated())
        edge = d.x + d.w
    end
    assert(edge <= W-K.px(T.MARGIN), "search filter overflow")
    search:close(); paint()
    print("PASS text/cover densities, whole tags, ellipsis, two screens and offline anchor")
end

-- Give the bottom line exactly enough room for each successive abbreviation.
do
    local Cell = require("kovelia.core.ui.book_cell")
    local function fit(card, left, right)
        local a, b = K.text(left, {size=12}), K.text(right, {size=12})
        local w = a:getWidth() + b:getWidth() + K.px(5)
        a:free(); b:free()
        local cell = Cell:new{}
        if card.head then cell:head(card, 0, w + K.px(4), K.px(20), w + K.px(4)) else cell:bottom(card, 0, w, K.px(90), w) end
        assert(cell.left.text == left and cell.right.text == right, cell.left.text .. " | " .. cell.right.text)
        assert(not cell.left:isTruncated() and not cell.right:isTruncated())
        cell:free()
    end
    local book = {provider_id="syosetu", points=54222, total=54321, counts={gpt=12345, sakura=0, youdao=0}}
    for _, label in ipairs({"已译 12345 / 54321 话", "已译 12345/54321 话", "已译 12345/54321", "已译 12345 话"}) do
        fit(Browse.catalog(book), "54,222 pt", label)
    end
    book.counts.gpt = 0
    fit(Browse.catalog(book), "54,222 pt", "未译")
    book.ordinal, book.storage, book.archived_count = 12345, "受保护归档 1", 1
    for _, label in ipairs({"第 12345 / 54321 话", "第 12345/54321 话", "12345/54321 话", "12345/54321"}) do
        fit(Browse.shelf(book, "downloaded"), label, "受保护归档 1")
    end
    fit(Browse.shelf(book, "downloaded"), "12345/54321", "保留 1")
    local volume = {key="volume", kind="wenku", volume_index=12345, volumes_count=54321, storage="受保护归档 1", archived_count=1}
    local grid = Grid:new{card=Browse.shelf, tab="downloaded", books={book, volume}}
    for _, tap in ipairs(grid.cells) do
        within(tap.child)
        assert(tap.child.progress and not tap.child.left:isTruncated() and not tap.child.right:isTruncated())
    end
    grid:free()
    print("PASS measured abbreviations and five-digit web/volume counts")
end

-- Inspect the actual labels at paint time, including fallback names and counts.
do
    local w, h = K.px(104), K.px(148)
    assert(TitlePage.displayTitle{title_zh="书〜副题～附注"} == "书")
    for _, provider in ipairs({"syosetu", "kakuyomu", "hameln", "alphapolis"}) do
        local labels, original = {}, TextWidget.paintTo
        TextWidget.paintTo = function(widget, ...)
            assert(not widget:isTruncated() and not widget.text:find("…"), "truncated detail label: " .. widget.text)
            labels[widget.text] = true
            return original(widget, ...)
        end
        local bb = TitlePage.draw({provider_id=provider, title_zh="长书名", type="连载中", total=668}, w, h)
        if provider == "syosetu" then
            local floor = math.max(12, math.floor(12 * Device.screen:getDPI() / 167 + 0.5))
            local narrow = math.floor(floor * 7.5)
            local detail_labels = labels
            labels = {}
            TitlePage.draw({provider_id=provider, title_zh="书", type="连载中", total=12345},
                narrow, math.floor(narrow*1.42)):free()
            assert(labels["成为小说家吧"] and labels["12345 话"], "narrow detail labels must use short forms")
            labels = detail_labels
        end
        TextWidget.paintTo = original
        local source = Meta.sources[provider]
        assert(labels[source.name] or labels[source.label], "missing detail source")
        assert(labels["连载中 · 668 话"] or labels["668 话"], "missing detail footer")
        for i = 0, K.px(1) - 1 do
            for x = 0, w - 1 do
                assert(bb:getPixel(x, i) == K.BLACK and bb:getPixel(x, h-1-i) == K.BLACK, "detail horizontal border")
            end
            for y = 0, h - 1 do
                assert(bb:getPixel(i, y) == K.BLACK and bb:getPixel(w-1-i, y) == K.BLACK, "detail vertical border")
            end
        end
        bb:free()
    end
    print("PASS detail borders and complete band/footer labels")
end

-- A real compressed image from KOReader's resources, delivered into two independent slots.
do
    local GlobalDB = require("kovelia.services.storage.global_db")
    local db = assert(GlobalDB.open(evidence .. "/ui.sqlite3"))
    local covers = require("kovelia.services.covers").new{store=function() return db end}
    local url = "https://example.org/cover.png"
    local f = assert(io.open("resources/koreader.png", "rb"))
    local packed = assert(require("kovelia.core.infra.cover_codec").encode(f:read("*a"), "image/png")); f:close()
    local sample = {provider_id="syosetu", title_zh="书～副题"}
    local base_key = TitlePage.key(sample, 100, 142)
    assert(TitlePage.displayTitle(sample) == "书" and Meta.workTitle(sample) == "书～副题")
    local style = {source_style=Meta.sources.kakuyomu}
    assert(TitlePage.key(sample, 100, 142, style) ~= base_key)
    TitlePage.setSources(nil)
    assert(TitlePage.key(sample, 100, 142) ~= base_key)
    TitlePage.image(covers, sample, 100, 142):free()
    TitlePage.image(covers, sample, 100, 142, style):free()
    TitlePage.setSources(Meta.sources, Meta.wenku)
    assert(TitlePage.key(sample, 100, 142) == base_key)
    -- Compact thumbnail title page (narrow width like the resume card) renders a framed title without band/footer.
    TitlePage.resetStats()
    assert(not TitlePage.stats.min_font_px and not TitlePage.stats.min_dpi_floor)
    local compact_bb = TitlePage.draw(sample, 54, math.floor(54 * TitlePage.RATIO))
    assert(compact_bb:getWidth() == 54 and compact_bb:getHeight() == math.floor(54 * TitlePage.RATIO))
    compact_bb:free()
    local floor_px = math.max(12, math.floor(12 * Device.screen:getDPI() / 167 + 0.5))
    assert(TitlePage.stats.min_font_px == floor_px and TitlePage.stats.min_dpi_floor == floor_px)
    local book = {title_zh="书名页测试", provider_id="syosetu", total=100}
    for _, height in ipairs({148, 60, 40}) do
        TitlePage.draw(book, 104, height, style):free()
    end
    assert(TitlePage.stats.rasters == 4 and TitlePage.stats.font_violations == 0)
    local books = {}
    for i = 1, 30 do books[i] = {key=tostring(i), title_zh="书 " .. i, ordinal=3, total=10} end
    books[1].cover, books[1].kind, books[2].cover, books[2].kind = url, "wenku", url, "wenku"
    local conflict = false
    local lead = {book=books[2], conflict=true, on_conflict=function() conflict=true end}
    local grid = Grid:new{title="书架", books=books, covers=covers, card=Browse.shelf, lead=lead,
        nav={active="shelf", items={{key="shelf", text="书架"}, {key="discover", text="发现"}, {key="mine", text="我的"}}}}
    UIManager:show(grid); paint()
    assert(grid.cols == 2 and grid.rows == 4 and #grid.cells == 8 and grid:pageCount() == 4, "lead slot offset")
    assert(grid.cells[1].book == books[1] and grid.cells[2].book == books[3])
    for _, density in ipairs({"compact", "comfortable"}) do
        local rows_per_page = density == "compact" and 6 or 4
        local shelf = Grid:new{card=Browse.shelf, books=books, lead=lead, density=density, filters={{text="本机"}},
            nav={items={{text="书架"}}}, segments={{key="reading", text="在读", active=true}}}
        assert(shelf.rows == rows_per_page-1 and #shelf.cells == (rows_per_page-1)*2)
        within(shelf.lead_widget.child)
        shelf:goToPage(2)
        assert(shelf.rows == rows_per_page and #shelf.cells == rows_per_page*2)
        shelf:free()
    end
    assert(#grid.nav_buttons == 3 and grid.nav_buttons[1]:getSize().h >= K.px(52))
    assert(grid.lead_button.frame.background == K.BLACK and grid.lead_button.label_widget.fgcolor == K.WHITE)
    grid.lead_button.callback(); assert(conflict)
    local slot = grid.cover_widgets[2].widget
    assert(not grid.dithered and not slot.has_real_cover and slot.width == math.floor(slot.height / 1.42))
    assert(K.progressBar(100, 0.4):getSize().h == K.px(4))
    assert(covers:put(covers:coverKey(url), covers.COVER, packed))
    reset(); grid:refreshCovers({["1"]=true}); paint()
    assert(#dirty == 1 and dirty[1].region == slot.dimen and dirty[1].dither and slot.has_real_cover)
    grid:refreshCovers({["2"]=true}); paint()
    assert(slot[1].image_disposable and slot[1].image ~= grid.cover_widgets[1].widget[1].image)
    local seen = {[books[2]]=true}
    for page = 1, 4 do
        if page > 1 then reset(); grid:onNextPage(); paint(); no_full_or_dither("shelf cards", grid._top_h) end
        assert(grid.page == page and #grid.cells == (page == 1 and 8 or page == 4 and 1 or 10), "lead pagination")
        for _, cell in ipairs(grid.cells) do assert(not seen[cell.book], "duplicate across pages"); seen[cell.book] = true end
    end
    for _, item in ipairs(books) do assert(seen[item], "missing book after lead") end
    grid:goToPage(2); paint()
    local anchor = grid.cells[1].book
    assert(anchor == books[10])
    grid:setNotice({text="离线"}); paint(); assert(grid.cells[1].book == anchor)
    grid:updateBooks(books, nil, true, true, {book=books[3]}); paint()
    assert(grid.cells[1].book == anchor and grid.books[2] == books[2])
    grid:updateBooks(books, nil, true, true); paint()
    assert(grid.rows == 5 and grid.cells[10].book == anchor and grid:pageCount() == 3)
    grid:goToPage(2); paint(); anchor = grid.cells[1].book
    grid:updateBooks(books, nil, true, true, lead); paint()
    assert(grid.page == 2 and grid.cells[2].book == anchor)
    grid:goToPage(4); grid.on_next = function() end
    grid:updateBooks(books, nil, true, true, lead); paint()
    assert(grid.page == 4 and grid.cells[1].book == books[30] and grid._keep_partial, "trailing partial anchor")
    grid.on_next = nil
    grid:updateBooks({books[2]}, nil, true, true, lead); paint()
    assert(grid.lead_widget and #grid.cells == 0 and grid:pageCount() == 1)
    grid:updateBooks({books[2], books[11]}, nil, true, true, lead)
    grid:updateBooks({unpack(books, 1, 11)}, nil, true, true, lead); paint()
    assert(grid.page == 1 and grid.lead_widget and grid:pageCount() == 2, "lead lost on history backfill")
    grid:goToPage(2); grid:updateBooks(books, nil, true, true, lead); paint()
    assert(grid.page == 2 and grid.cells[1].book == books[10], "backfill ignored explicit turn")
    grid:goToPage(1); grid.filters = {{text="本机"}}
    grid:setNotice({text="离线"}); grid:setProgressStrip({text="下载中"}); grid:onSetDimensions(); paint()
    assert(grid.page_size < 10 and grid.lead_widget, "combined strips did not repack the lead page")
    grid:setNotice(nil); grid:setProgressStrip(nil); paint()
    assert(grid.page_size == 10 and grid.lead_widget and grid.cells[1].book == books[1])
    grid:close(); paint(); db:close()
    print("PASS lead deduplication, conflict, cover-only refresh, page offset and trailing partial anchor")
end

-- 5. Focus stays on an existing target when the next page is shorter.
-- Size the fixture from the measured page capacity so the last page holds exactly one row.
local probe = Rows:new{title = "焦点", back = true, rows = {{text = "行", callback = function() end}}}
local per = math.floor(probe._body_h / probe.pages[1][1].h)
probe:free()
local frows = {}
for i = 1, per * 2 + 1 do frows[i] = {text = "行 " .. i, callback = function() end} end
local fview = Rows:new{title = "焦点", back = true, rows = frows}
UIManager:show(fview); paint()
per = #fview.pages[1]
local last_rows = #fview.pages[#fview.pages]
fview.selected = {x = 1, y = #fview.layout - 1}
for _ = 2, #fview.pages do fview:onNextPage(); paint() end
assert(last_rows < per, "fixture needs a shorter last page")
local sel = fview.selected
assert(fview.layout[sel.y] and fview.layout[sel.y][sel.x], "focus points at a missing target after a page turn")
assert(pcall(fview.onFocusMove, fview, {0, 1}) and pcall(fview.onFocusMove, fview, {0, -1}), "focus move failed")
fview:close(); paint()
print("PASS focus is normalized after a page turn to a shorter page")

-- 6. Cached row heights follow the screen scale: every row's measured height matches its widget.
local hrows = {}
for i = 1, 40 do hrows[i] = {text = "历史 " .. i, callback = function() end, remove_callback = function() end} end
local hview = Rows:new{title = "搜索历史", back = true, rows = hrows}
UIManager:show(hview); paint()
-- Lays the pages out as on a screen of another density.
local Scale = require("kovelia.core.ui.scale")
local native_px, native_dpi = Scale.px, Scale.dpi
local function simulateDensity(dpi)
    Scale.px, Scale.dpi = native_px, native_dpi
    if not dpi then return end
    local factor = (math.min(Device.screen:getWidth(), Device.screen:getHeight()) / 600 + dpi / 160) / 2
    Scale.px = function(n) return math.ceil(n * factor) end
    Scale.dpi = function() return dpi end
end
local before = hview.pages[1][1].h
simulateDensity(220)
hview:refresh(); paint()
assert(hview.pages[1][1].h ~= before)
local used = 0
for _, entry in ipairs(hview.pages[hview.page]) do
    assert(entry.h == entry.widget:getSize().h, "stale cached row height after a scale change")
    used = used + entry.h
end
assert(used <= hview._body_h, "rows overflow into the pager")
simulateDensity(nil)
hview:rebuild()
hview:close(); paint()
print("PASS row height caches follow the effective screen scale")

-- 7. A comment taller than the viewport is shortened so it never overlaps the pager: a real tap
-- on 下一页 turns the page instead of opening the reply dialog.
local Event = require("ui/event")
local long = string.rep("这是一条非常长的评论正文，用来撑满整块内容区域并越过翻页按钮。", 80)
local replies = 0
local cview = Rows:new{title = "评论", back = true, rows = {
    {text = "甲", value = "1 小时前", body = long, body_lines = 60, callback = function() replies = replies + 1 end},
    {text = "乙", value = "2 小时前", body = "短评论", callback = function() replies = replies + 1 end}}}
UIManager:show(cview); paint()
assert(#cview.pages == 2, "the long comment must fill page 1 alone")
local first = cview.pages[1][1]
assert(first.lines and first.lines < 60, "the long comment was not shortened")
assert(first.widget:getSize().h == first.h and first.h <= cview._body_h, "comment row overflows the viewport")
local nb = cview.next_button.dimen
local tap_y = nb.y + math.floor(nb.h / 3)
UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = require("ui/geometry"):new{x = nb.x + math.floor(nb.w / 2), y = tap_y, w = 0, h = 0},
    time = require("ui/time").now()}))
paint()
assert(replies == 0, "a tap on 下一页 opened the comment reply")
assert(cview.page == 2, "a tap on 下一页 did not turn the page")
cview:close(); paint()
print("PASS long comments are shortened to the viewport; the pager keeps its taps")

-- 8. The viewport only takes gestures inside its rectangle: a discovery block taller than the
-- viewport (wide, short windows) must not take taps on 上一页 / 下一页.
local Shell = require("kovelia.core.ui.shell")
local Geom = require("ui/geometry")
local picked = 0
local TallCard = Shell:extend{}
function TallCard:pageCount() return 2 end
function TallCard:renderBody(width, height)
    return K.tap(require("ui/widget/verticalgroup"):new{align="left", K.text("封面卡片"),
        K.vspace(height + K.px(80)), K.rule(width)}, function() picked = picked + 1 end)
end
local tfeed = TallCard:new{title = "发现"}
UIManager:show(tfeed); tfeed:refreshBody(); paint()
assert(tfeed:pageCount() == 2, "fixture needs two pages")
local function tap_at(widget)
    local d = widget.dimen
    UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = Geom:new{x = d.x + math.floor(d.w / 2),
        y = d.y + math.floor(d.h / 3), w = 0, h = 0}, time = require("ui/time").now()}))
    paint()
end
tap_at(tfeed.next_button)
assert(picked == 0 and tfeed.page == 2, "a tap on 下一页 went to the oversized card")
tap_at(tfeed.prev_button)
assert(picked == 0 and tfeed.page == 1, "a tap on 上一页 went to the oversized card")
-- Taps inside the viewport still reach the card.
local vp = tfeed._viewport._painted
UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = Geom:new{x = vp.x + 10, y = vp.y + 10, w = 0, h = 0},
    time = require("ui/time").now()}))
paint()
assert(picked == 1, "a tap inside the viewport did not reach the card")
-- The first pager pixel row belongs to the pager (Geom:contains includes the bottom edge).
UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = Geom:new{x = tfeed.next_button.dimen.x + 10,
    y = vp.y + vp.h, w = 0, h = 0}, time = require("ui/time").now()}))
paint()
assert(picked == 1 and tfeed.page == 2, "a tap on the viewport's bottom edge went to the card")
-- Before the replaced body is painted its widgets sit at (0,0): no gesture may reach them.
tfeed:refreshBody()
UIManager:sendEvent(Event:new("Gesture", {ges = "tap", pos = Geom:new{x = vp.x + 10, y = vp.y + 10, w = 0, h = 0},
    time = require("ui/time").now()}))
assert(picked == 1, "an unpainted body took a gesture")
paint()
tfeed:close(); paint()
print("PASS gestures outside the viewport go to the pager, not to oversized content")

-- KOReader's DPI setting resizes its menus, not these pages.
do
    local display, display_dpi = Device.screen, Device.display_dpi
    Device.display_dpi = display:getDPI()
    local function sizes()
        local out = {}
        for n = 1, 60 do out[#out + 1] = K.px(n) end
        for n = 12, 30 do out[#out + 1] = K.face(n).size end
        out[#out + 1] = K.text("国", {size = 16}):getSize().h
        local button = K.primaryButton and K.primaryButton{text = "继续阅读", width = K.px(200)}
        if button then out[#out + 1] = (button.label_widget or button[1].label_widget).face.size end
        out[#out + 1] = Scale.dpi(display)
        return table.concat(out, " ")
    end
    local native = sizes()
    for _, dpi in ipairs({120, 240, 400}) do
        display:setDPI(dpi)
        assert(sizes() == native, "the DPI setting changed the plugin's pages: " .. dpi)
    end
    Device.display_dpi = nil
    display:setDPI(240)
    assert(Scale.dpi(display) == 160, "an unknown density took the DPI setting")
    display:setDPI(nil)
    Device.display_dpi = display_dpi
    print("PASS sizes do not follow the DPI setting")
end

TextWidget.new = orig_text
UIManager.setDirty = orig_dirty
print("PASS ui-foundation")
