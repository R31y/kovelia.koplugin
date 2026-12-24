-- Capture the actual paint coordinates: TextWidget and several containers don't retain x/y.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local app, screen = h.app, h.screen
    local K = require("kovelia.core.ui.kit")
    local TitlePage = require("kovelia.core.ui.title_page")
    local BB = require("ffi/blitbuffer")
    local Button = require("ui/widget/button")
    local Text, Box = require("ui/widget/textwidget"), require("ui/widget/textboxwidget")
    local Identity = require("kovelia.domain.identity")
    local lfs = require("libs/libkoreader-lfs")
    local json = require("rapidjson")
    local dir, output = os.getenv("KOVELIA_SHOT_DIR"), os.getenv("KOVELIA_RESULT_FILE")
    local width, height = screen:getWidth(), screen:getHeight()
    local result = {resolution = string.format("%dx%d@%d", width, height, screen:getDPI()), pages = {},
        clicks = {}, violations = json.array(), font_violations = 0}
    local floor_px = math.max(12, math.floor(12 * screen:getDPI() / 167 + 0.5))
    local function begin_page()
        assert(app.covers:clear(app.covers.TITLE))
        TitlePage.resetStats()
    end
    local function is(widget, class)
        while widget do
            if widget == class then return true end
            widget = getmetatable(widget)
        end
    end
    local function inspect(name, view, extra)
        local page = {widgets = 0, controls = 0, rows = 0, texts = 0, primaries = 0, violations = json.array()}
        local function check(ok, message)
            if ok then return end
            table.insert(page.violations, message)
            table.insert(result.violations, name .. ": " .. message)
            print("FAIL " .. name .. ": " .. message)
        end
        local rect, original, rows, nav = {}, {}, {}, {}
        for _, entry in ipairs(view.pages and view.pages[view.page] or {}) do
            if entry.widget and not entry.item.section then rows[entry.widget] = true end
        end
        for _, widget in ipairs(view.preview or {}) do rows[widget] = true end
        for _, widget in ipairs(view.nav_buttons or {}) do nav[widget] = true end
        local function visit(widget, path)
            if original[widget] then return end
            original[widget] = {rawget(widget, "paintTo")}
            local paint = widget.paintTo
            widget.paintTo = function(self, bb, x, y, ...)
                local d = self:getSize()
                if d and d.w and d.h and d.w > 0 and d.h > 0 then
                    rect[self] = {x = x, y = y, w = d.w, h = d.h, path = path}
                end
                return paint(self, bb, x, y, ...)
            end
            for i, child in ipairs(widget) do visit(child, path .. "." .. i) end
        end
        visit(view, "root")
        h.manager:setDirty(view, "ui"); h.manager:forceRePaint()
        for widget, old in pairs(original) do widget.paintTo = old[1] end
        for w, d in pairs(rect) do
            page.widgets = page.widgets + 1
            local label = string.format("%s (%d,%d %dx%d)", d.path, d.x, d.y, d.w, d.h)
            check(d.x >= -1 and d.y >= -1 and d.x + d.w <= width + 1 and d.y + d.h <= height + 1, "overflow " .. label)
            if is(w, Text) or is(w, Box) then
                page.texts = page.texts + 1
                local size = assert(w.face.orig_size)
                page.min_font = math.min(page.min_font or size, size)
                check(size >= 12, "font " .. size .. " " .. label)
            end
            if rows[w] then
                page.rows = page.rows + 1
                check(d.h >= K.px(44), "row " .. label)
            end
            if (is(w, K.Tap) or is(w, Button)) and w.enabled ~= false and (w.callback or w.hold_callback) then
                page.controls = page.controls + 1
                local primary = is(w, Button) and w.frame.background == K.BLACK and w.label_widget.fgcolor == K.WHITE
                if primary then page.primaries = page.primaries + 1 end
                check(d.w >= K.px(44) and d.h >= K.px((primary or nav[w]) and 52 or 44), "hit " .. label)
            end
        end
        local bottom = 0
        for _, band in ipairs(view[1][1]) do
            local d = rect[band]
            if d then
                check(d.y >= bottom, "overlap " .. d.path)
                bottom = d.y + d.h
            end
        end
        local body = assert(rect[view._viewport])
        for w in pairs(rows) do
            local d = assert(rect[w], "unpainted row")
            check(d.y >= body.y - 1 and d.y + d.h <= body.y + body.h + 1, "row outside viewport " .. d.path)
        end
        if view.pager_jump then
            page.pager = assert(rect[view._pager_slot]).h
            check(page.pager >= K.px(48) and rect[view.pager_jump].h >= K.px(48), "pager")
        end
        if view.primary then
            local d = assert(rect[view.primary])
            for w in pairs(rows) do check(rect[w].y >= d.y + d.h, "preview overlaps primary") end
        end
        check(page.primaries == ((view.primary or view.lead_button) and 1 or 0), "primary count " .. page.primaries)
        assert(page.controls > 0 and page.texts > 0 and body.h > 0)
        local stats = TitlePage.stats
        page.title_page_rasters, page.font_violations = stats.rasters, stats.font_violations
        result.font_violations = result.font_violations + stats.font_violations
        if stats.rasters > 0 then
            local px = assert(stats.min_font_px, name .. ": no rasterized title page text")
            page.title_page_min_font_px, page.title_page_min_dpi_floor = px, stats.min_dpi_floor
            check(stats.font_violations == 0 and stats.min_dpi_floor == floor_px and px >= floor_px
                and px >= 12 and px * 167 / screen:getDPI() >= 12, "title page font " .. tostring(px) .. " < " .. floor_px)
            result.title_page_min_font_px = math.min(result.title_page_min_font_px or px, px)
            result.title_page_min_dpi_floor = stats.min_dpi_floor
        end
        if name == "detail-web" then check(stats.rasters == 0, "web detail draws a title page") end
        if view.__kovelia_grid then
            check(stats.rasters == 0, "list rasterized a title page")
            for _, row in ipairs(view.layout) do
                local edge = 0
                for _, tap_widget in ipairs(row) do
                    local d = rect[tap_widget]
                    if d then
                        check(d.x >= edge, "control overlap " .. d.path)
                        edge = d.x+d.w
                    end
                end
            end
            for _, selector in pairs(view.filter_buttons or {}) do
                check(not selector.label:isTruncated(), "truncated filter " .. selector.filter_key)
            end
            local function bounds(tap_widget)
                local box = assert(rect[tap_widget])
                check(box.y >= body.y and box.y+box.h <= body.y+body.h, "card outside viewport")
                for _, child in ipairs(tap_widget.child) do
                    -- An empty text (a ranking names its source above the list) paints nothing.
                    if child.text ~= "" then
                        local d = assert(rect[child])
                        check(d.x >= box.x and d.y >= box.y and d.x+d.w <= box.x+box.w and d.y+d.h <= box.y+box.h,
                            "card overflow " .. d.path .. " " .. (child.text or ""))
                    end
                end
            end
            for _, cell in ipairs(view.cells) do bounds(cell) end
            if view.lead_widget then bounds(view.lead_widget) end
        end
        if extra then return page end
        if dir then
            local gray = BB.new(width, height, BB.TYPE_BB8)
            gray:blitFrom(screen.bb, 0, 0, 0, 0, width, height)
            page.screenshot = dir .. "/" .. name .. ".png"
            -- BB8:writePNG discards the encoder status in KOReader v2026.07.1.
            -- Remove any stale file first so a silent failure cannot pass.
            if lfs.attributes(page.screenshot) then assert(os.remove(page.screenshot)) end
            local ok, status = pcall(gray.writePNG, gray, page.screenshot)
            gray:free()
            assert(ok and status ~= false, "writePNG failed: " .. page.screenshot)
            local bytes = lfs.attributes(page.screenshot, "size")
            assert(bytes and bytes > 0, "empty screenshot: " .. page.screenshot)
        end
        result.pages[name] = page
        print(name, page.controls, page.rows, page.widgets, page.primaries)
    end
    local function tap(target, title, tab)
        begin_page()
        h.tap(target)
        local view = h.page(title)
        assert(not tab or view.tab == tab)
        table.insert(result.clicks, title .. (tab and ":" .. tab or ""))
        return view
    end
    local function covers(view, count)
        h.wait(function()
            local n = 0
            for _, slot in ipairs(view.cover_widgets) do if slot.widget.has_real_cover then n = n + 1 end end
            return n == count
        end, "JPEG covers")
    end
    h.ctl{op = "fixture_catalog", directory = assert(os.getenv("KOVELIA_FIXTURES")), limit = 18}
    tap(h.page("发现").nav_buttons[3], "我的")
    h.pick("未登录"); h.login()
    local store = app:account()
    local view = tap(h.page("我的").nav_buttons[2], "发现", "web")
    assert(view.__kovelia_grid and not view.dithered and #view.filters == 5 and #view.cells == 10 and view.rows == 5 and view.cols == 2)
    h.wait(function() return view.cells[1].child.left.text ~= "" and h.app.points:inFlight() == 0 end, "points")
    inspect("discover-web", view)
    local books = view.books
    for i = 1, 9 do assert(app.history:markSeen(books[i].ref.key, math.max(0, books[i].total - i))) end
    local web = Identity.book("web", "syosetu", "n8439ed")
    local wenku = Identity.book("wenku", nil, "68febd02f0166e617146677a")
    local function detail(ref) return h.call(function(done) app.catalog:freshDetail(ref, done) end) end
    local volume = detail(wenku)
    local id = volume.detail.volumes[1].volume_id
    view = tap(view.chip_buttons.wenku, "发现", "wenku")
    assert(view.cols == 4 and view.rows == 2 and view.books[1].volumes_count)
    covers(view, 8); inspect("discover-wenku", view)
    local detail_view = tap(view.cells[1], "作品详情")
    assert(#detail_view.preview > 0 and detail_view.cover_slot.has_real_cover)
    assert(detail_view.byline:find("插画", 1, true) and detail_view.statistics:find("^%d+ 卷 · .+更新$"), detail_view.byline .. detail_view.statistics)
    inspect("detail-wenku", detail_view); detail_view:close(); h.manager:forceRePaint()
    assert(app:setUiPref("grid_density", "standard"))
    view = tap(view.chip_buttons.rank, "发现", "rank")
    assert(view.__kovelia_grid and not view.dithered and view.books[1].rank_index == 1)
    inspect("discover-rank", view)
    begin_page()
    h.tap(view.action_buttons.search); h.submit("转生")
    local search = h.page("转生")
    assert(search.__kovelia_grid and not search.dithered and search.filter_buttons.scope and #search.cells == 10 and #search.filters == 6)
    h.wait(function() return view.cells[1].child.left.text ~= "" and h.app.points:inFlight() == 0 end, "points")
    inspect("search-results", search)
    search:close(); h.manager:forceRePaint()
    begin_page()
    h.tap(view.action_buttons.search)
    local history = h.page("搜索")
    assert(history._entry_of[1].widget.focus_widgets[2].text == "×")
    result.search_history = inspect("search-history", history, true)
    history:close(); h.manager:forceRePaint()
    local function download(book, spec)
        local job = assert(app.download:enqueue(book, spec))
        h.wait(function() return store:getJob(job.job_id).state == "done" end, "publication")
    end
    download(volume, {kind = "wenku", volume_id = id})
    local other = detail(Identity.book("web", "hameln", "100"))
    download(other, {kind = "range", title = "首批章节", chapter_ids = {"1", "2"}})
    h.ctl{op = "set_favorite", user = "alice", kind = "web", key = "hameln/100", folder = "default"}
    h.ctl{op = "set_favorite", user = "alice", kind = "wenku", key = wenku.novel_id, folder = "default"}
    assert(app.sync:recordReading(other.ref, "2", {}, K.bookTitle(other.detail), {intent = false}))
    local Toc = require("kovelia.domain.toc")
    for i = 3, 8 do
        local toc = {}
        for n = 1, books[i].total do toc[n] = {chapterId=tostring(n)} end
        assert(store:putTocState(books[i].ref.key, Toc.normalize(toc).state))
        assert(app.sync:recordReading(books[i].ref, tostring(books[i].total-i), {}, K.bookTitle(books[i]), {intent = false}))
    end
    assert(app.sync:recordReading(wenku, nil, {volume_id = id, percent = 0.4}, volume.detail.title_zh))
    local novel = detail(web)
    local tick = os.time()
    h.wait(function() return os.time() > tick end, "distinct checkpoint timestamp")
    assert(app.sync:recordReading(web, novel.toc.chapters[25].id, {}, novel.detail.title_zh, {intent = false}))
    local check = h.measureShelf()
    view = tap(view.nav_buttons[1], "书架", "reading")
    local web_ratio, volume_ratio = h.shelfRatio(view, other.ref), h.shelfRatio(view, wenku)
    assert(web_ratio > 0 and volume_ratio > 0)
    assert(view.lead_button and view.lead.book.ref.key == web.key and #view.cells == 8); covers(view, 1); inspect("shelf-reading", view)
    view = tap(view.chip_buttons.follow, "书架", "follow")
    assert(view.cells[1].book.new_k > 0 and not view.cells[1].child.progress); inspect("shelf-follow", view)
    view = tap(view.chip_buttons.favorites, "书架", "favorites")
    assert(view.filter_buttons.folder and #view.books > 0)
    local unread = view.cells[1].child
    assert(unread.left.text == "未读" and unread.right.text == books[1].total .. " 话" and not unread.progress and not unread.badge)
    inspect("shelf-fav", view)
    assert(h.shelfRatio(view, other.ref) == web_ratio and h.shelfRatio(view, books[1].ref) == 0)
    h.choose(view, "kind", "文库"); view = h.page("书架")
    assert(h.shelfRatio(view, wenku) == volume_ratio)
    view = tap(view.chip_buttons.downloaded, "书架", "downloaded")
    assert(h.shelfRatio(view, other.ref) == web_ratio and h.shelfRatio(view, wenku) == volume_ratio)
    check()
    assert(#view.books == 2); covers(view, 1); inspect("shelf-downloads", view)
    local downloads = tap(view.filter_buttons.manage, "下载管理")
    assert(#downloads.rows == 2); inspect("downloads", downloads); downloads:close(); h.manager:forceRePaint()
    view = tap(view.nav_buttons[2], "发现", "rank")
    view = tap(view.chip_buttons.web, "发现", "web")
    assert(store:setConflict(web.key, novel.toc.chapters[30].id, novel.toc.chapters[25].id))
    assert(view.books[2].ref.key == web.key)
    local detail_page = tap(view.cells[2], "作品详情")
    assert(detail_page.conflict_button and #detail_page.preview > 0 and detail_page.buttons.favorite)
    inspect("detail-web", detail_page)
    local toc = tap(detail_page.buttons.toc, "目录")
    h.tap(toc._entry_of[1].widget); assert(toc.rows[1].collapsed)
    inspect("toc", toc); toc:close(); h.manager:forceRePaint()
    local comments = tap(detail_page.buttons.comments, "评论")
    assert(#comments.rows == 10 and comments.pager_jump); inspect("comments", comments)
    tap(comments.next_button, "评论"); assert(comments.page == 2)
    comments:close(); detail_page:close(); h.manager:forceRePaint()
    view = tap(view.nav_buttons[3], "我的")
    inspect("settings", view)
    if view:pageCount() ~= 1 then table.insert(result.violations, "settings: not all groups visible") end
    if output then
        local f = assert(io.open(output, "w")); f:write(json.encode(result)); f:close()
    end
    assert(#result.violations == 0, json.encode(result.violations))
    print("PASS ui-audit " .. result.resolution .. ": 14 screens, zero violations")
end)
