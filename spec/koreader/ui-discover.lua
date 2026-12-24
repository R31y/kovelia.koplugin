-- Native discovery filters, web and rank cards and wenku cover delivery.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local K, Meta = require("kovelia.core.ui.kit"), require("kovelia.domain.novelia_meta")
    local TitlePage = require("kovelia.core.ui.title_page")
    local view = h.page("发现")
    assert(view.tab == "web" and view.__kovelia_grid and #view.filters == 5 and not view.dithered)
    assert(view.cols == 2 and view.rows == 5 and #view.cells >= 1 and #view.cover_widgets == 0)
    local card = view.cells[1].child
    h.wait(function() return card.left.text == "9,636 pt" end, "points of the first card")
    assert(card.right.text == "8 话" and not card.progress)
    assert(view.filters[1].text == "全部来源" and not view.filters[1].non_default)
    assert(view.filters[2].text == "全部类型" and view.filters[4].text == "全部译文")
    h.choose(view, "level", "R18")
    assert(h.top().text == Meta.filters.web.guest_note and view.filters[3].text == "一般向")
    h.manager:close(h.top())
    for _, option in ipairs({{"providers", "Hameln"}, {"type", "连载中"}, {"translate", "Sakura"}, {"sort", "点击"}}) do
        h.choose(view, option[1], option[2])
        view = h.page("发现")
        assert(view.filter_buttons[option[1]].label.fgcolor == K.BLACK)
    end
    h.ctl{op = "serial", key = "hameln/empty", count = 0}
    h.tap(view.action_buttons.refresh); view = h.page("发现")
    assert(view.books[#view.books].total == 0)
    h.tap(view.cells[#view.books], "hold")
    for _, row in ipairs(h.top().rows) do assert(row.text ~= "下载", "trusted empty work offered download") end
    h.top():close()
    local empty = view.books[#view.books].ref
    h.call(function(cb) h.app.catalog:freshDetail(empty, cb) end)
    h.ctl{op = "serial", key = "hameln/empty", count = 1}
    h.tap(view.action_buttons.refresh); view = h.page("发现")
    h.ctl{op = "clear_log"}; h.tap(view.cells[#view.books], "hold"); assert(#h.log() == 0); h.pick("下载")
    h.wait(function() return h.top() ~= view end, "formerly empty work")
    assert(#h.log() == 1 and h.app.catalog:cachedDetail(empty).toc.chapters[1].id == "1")
    h.page("下载范围 · 连载"):close()
    h.call(function(cb) h.app.session:login("alice", "pw-a", cb) end)
    view = h.page("发现")
    h.choose(view, "level", "R18")
    view = h.page("发现")
    assert(view.filters[3].text == "R18" and view.filter_buttons.level.label.fgcolor == K.BLACK)
    print("PASS discovery: web cards, five filters, guest restriction and chapter counts")

    h.ctl{op = "clear_log"}
    h.tap(view.chip_buttons.wenku)
    view = h.page("发现")
    assert(view.cols == 4 and view.rows == 2 and #view.cells == 8 and not view.books[1].volumes_count)
    assert(not view.cells[1].child.progress and view.cells[1].child.caption, "wenku grid should hide progress bar")
    local dirty, previous = {}, h.manager.setDirty
    h.manager.setDirty = function(manager, widget, mode, region, dither)
        if widget == view then dirty[#dirty+1] = {region = region, dither = dither} end
        return previous(manager, widget, mode, region, dither)
    end
    h.wait(function() return h.app.covers.stats.fetched >= 9 and h.app.covers:inFlight() == 0 end, "nine covers")
    h.manager.setDirty = previous
    assert(#dirty == 8, "expected exactly one repaint per cover: " .. #dirty)
    for _, entry in ipairs(dirty) do
        local found = false
        for _, slot in ipairs(view.cover_widgets) do
            if slot.widget.dimen == entry.region and slot.widget.has_real_cover then found = true end
        end
        assert(entry.dither and found, "paint outside cover slot")
    end
    for _, request in ipairs(h.log()) do assert(not request.path:match("^/api/wenku/"), "decorative detail request") end
    h.call(function(cb) h.app.catalog:wenkuDetail(view.books[1].ref, cb) end)
    h.tap(view.cells[1], "hold"); h.pick("下载")
    h.page("选择卷 · 测试文库"):close(); h.manager:forceRePaint()
    h.tap(view.action_buttons.refresh)
    view = h.page("发现")
    assert(view.cells[1].child.caption.text:find("2 卷", 1, true) == 1 and not view.books[2].volumes_count)
    print("PASS discovery: 4x2 wenku grid without progress bar, eight real cover-only refreshes, cached volume counts only")

    local covers = h.app.covers
    assert(covers:clear(covers.COVER))
    h.ctl{op = "clear_log"}
    local x, y = view.books[1], view.books[2]
    x.cover = h.app.catalog:cachedDetail(x.ref).detail.cover
    h.ctl{op = "delay", prefix = "/img/i10.png", seconds = 0.8}
    h.ctl{op = "delay", prefix = "/img/i2.png", seconds = 1}
    view:updateBooks({x, y}, nil, true, true)
    h.wait(function() return covers:inFlight() == 2 end, "X and Y started")
    h.tap(view.cells[1])
    local covered_detail = h.page("作品详情")
    assert(covers._target.id == covered_detail)
    h.wait(function() return covered_detail.cover_slot.has_real_cover and covers:inFlight() == 0 end, "covered grid")
    assert(not view.cover_widgets[2].widget.has_real_cover and covers:has(covers:coverKey(y.cover)))
    local updates = {}
    h.manager.setDirty = function(manager, widget, mode, region, dither)
        if widget == view and mode then
            assert(dither and region and mode ~= "full", "full grid repaint")
            updates[region] = (updates[region] or 0) + 1
        end
        return previous(manager, widget, mode, region, dither)
    end
    covered_detail:close()
    h.manager.setDirty = previous
    for _, slot in ipairs(view.cover_widgets) do
        assert(slot.widget.has_real_cover, "cached cover missing on return")
        assert(updates[slot.widget.dimen] == 1)
        updates[slot.widget.dimen] = nil
    end
    assert(not next(updates) and covers:inFlight() == 0 and #h.log() == 2)
    print("PASS discovery: X/Y restored immediately, two requests, slot-only updates")
    h.manager:forceRePaint()
    h.tap(view.chip_buttons.rank)
    view = h.page("发现")
    assert(view.__kovelia_grid and not view.dithered)
    assert(view.books[1].rank_index == 1 and view.cells[1].child.rank.text == "1" and view.filter_buttons.provider_id.label.text:find("成为小说家吧", 1, true)
        and view.cells[1].child.left.text == "10,000 pt", "points, not the source")
    assert(not (TitlePage.footer(view.books[1]) or ""):find("0 话", 1, true))
    for i, tap in ipairs(view.cells) do
        local c, kind = tap.child, i % 3
        assert((c.right and c.right.text) == (kind == 1 and "18 话" or kind == 2 and "短篇" or nil), "state of rank " .. i)
        assert((c.badge and c.badge.text) == (kind == 0 and "完结" or nil), "finished rank " .. i)
        assert(c.rank.text == tostring(i) and c.rank_box.color == (i <= 3 and K.BLACK or require("ffi/blitbuffer").COLOR_GRAY_D))
    end
    local function rankDownload(path, id)
        local record = view.books[1]
        assert(record.total == nil, "ranking placeholder treated as a chapter count")
        local before = #h.log()
        h.tap(view.cells[1], "hold"); assert(#h.log() == before)
        h.pick("下载")
        h.wait(function() return h.top() ~= view end, "rank detail")
        assert(#h.log() == before + 1 and h.log()[before + 1].path == path)
        h.page("下载范围 · " .. record.title_zh)
        h.pick("本卷"); h.confirm(true)
        local jobs = h.app:account():listJobs(record.ref.key)
        assert(#jobs == 1 and jobs[1].book_key == record.ref.key and jobs[1].spec.chapter_ids[1] == id)
        h.wait(function() return h.top() == view and h.app:account():getJob(jobs[1].job_id).state == "done" end, "rank job")
    end
    h.ctl{op = "serial", key = "syosetu/n0", count = 1, title = "第二部"}
    rankDownload("/api/novel/syosetu/n0", "1")
    h.choose(view, "type", "异世界转生/转移")
    view = h.page("发现")
    assert(view.filters[3].text == "恋爱")
    h.choose(view, "type", "综合")
    view = h.page("发现")
    assert(not view.filter_buttons.genre)
    while view.page < view:pageCount() do h.tap(view.next_button) end
    h.tap(view.next_button)
    view = h.page("发现")
    assert(#view.books == 20 and view.books[11].rank_index == 11 and view.books[11].novel_id == "n10" and not view.on_next)
    assert(view.cells[1].child.rank.text == "11" and view.cells[10].child.rank.text == "20")
    assert(view.page == 2, "explicit next page should advance to page 2 with newly appended books")
    -- Text cards never rasterize a title page.
    local layouts_before, rasters_before = TitlePage.stats.layouts, TitlePage.stats.rasters
    h.tap(view.prev_button)
    assert(view.page == 1 and TitlePage.stats.layouts == layouts_before and TitlePage.stats.rasters == rasters_before)
    h.tap(view.next_button)
    h.tap(view.action_buttons.refresh)
    view = h.page("发现")
    assert(#view.books == 20 and view.page == 2, "refresh discarded appended pages")
    h.choose(view, "provider_id", "Kakuyomu")
    view = h.page("发现")
    assert(not view.filter_buttons.type and view.filters[2].text == "综合" and not view.on_next)
    rankDownload("/api/novel/kakuyomu/300", "k1")
    view:onNextPage()
    assert(view.page == 1 and #view.books == 1 and view.cells[1].child.left.text == "" and view.cells[1].child.rank and not view.cells[1].child.right)
    local count = 0
    for _, request in ipairs(h.log()) do if request.path == "/api/novel/rank/kakuyomu" then count = count + 1 end end
    assert(count == 1)
    print("PASS discovery: rank cards, linked filters, continuous ranks, cached turns and single-page source")

    h.ctl{op = "paged_catalog"}
    for _, kind in ipairs({"web", "wenku"}) do
        local size = kind == "web" and 20 or 24
        assert(h.app:setUiPref("grid_density", "compact"))
        h.screens:openDiscover(kind)
        view = h.page("发现")
        local capacity = kind == "web" and 12 or 10
        local full = math.floor(size / capacity)
        local start = full * capacity + 1
        assert(view.page_size == capacity and #view.books == size and view:pageCount() == full)
        for i = start, size do h.call(function(cb) h.app.catalog:freshDetail(view.books[i].ref, cb) end) end
        h.plugin:onNetworkDisconnected()
        while view.page < full do h.tap(view.next_button) end
        assert(view.page == full)
        h.tap(view.next_button)
        assert(view.page == full+1 and #view.cells == size-start+1 and view.notice.callback, "unreachable partial " .. kind .. " tail")
        local first = view.books[start].ref.key
        for i = start, size do
            h.tap(view.cells[i-start+1])
            local detail = h.page("作品详情")
            assert(detail.book.ref.key == view.books[i].ref.key)
            detail:close(); h.manager:forceRePaint()
        end
        h.plugin:onNetworkConnected()
        h.tap(view.next_button)
        view = h.page("发现")
        assert(view.page == full+1 and #view.cells == capacity and view.cells[1].book.ref.key == first and not view._show_partial)
        assert(#view.books == size * 2 - 1 and not view.on_next)
        local keys = {}
        for _, item in ipairs(view.books) do assert(not keys[item.ref.key]); keys[item.ref.key] = true end
        print("PASS discovery: offline " .. kind .. " tail, clickable books " .. start .. "-" .. size .. ", anchored retry without duplicates")
    end
end)
