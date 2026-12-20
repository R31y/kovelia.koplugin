-- Native discovery filters, cover delivery and ranking pages.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local K, Meta = require("kovelia.core.ui.kit"), require("kovelia.domain.novelia_meta")
    local view = h.page("发现")
    assert(view.tab == "web" and #view.filters == 5 and not view.dithered)
    local row = view.pages[1][1].widget
    assert(row.mark.text == "ハ" and #row.coverage == 3 and row.coverage[1].background == K.BLACK
        and row.coverage[2].background == K.SHADOW and row.coverage[3].background == K.SHADOW)
    assert(row.lines[3].text:find("连载 · 8 话 · k", 1, true))
    h.choose(view, "level", "R18")
    assert(h.top().text == Meta.filters.web.guest_note and view.filters[3].text == "一般向")
    h.manager:close(h.top())
    for _, option in ipairs({{"providers", "哈梅尔"}, {"type", "连载中"}, {"translate", "Sakura"}, {"sort", "点击"}}) do
        h.choose(view, option[1], option[2])
        view = h.page("发现")
        assert(view.filter_buttons[option[1]].child.bordersize == K.px(3))
    end
    h.call(function(cb) h.app.session:login("alice", "pw-a", cb) end)
    view = h.page("发现")
    h.choose(view, "level", "R18")
    view = h.page("发现")
    assert(view.filters[3].text == "R18" and view.filter_buttons.level.child.bordersize == K.px(3))
    print("PASS discovery: five filters, guest restriction, source mark and three translation counts")

    h.ctl{op = "clear_log"}
    h.tap(view.chip_buttons.wenku)
    view = h.page("发现")
    assert(view.cols == 3 and view.rows == 3 and #view.cells == 9 and not view.books[1].volumes_count)
    local dirty, previous = {}, h.manager.setDirty
    h.manager.setDirty = function(manager, widget, mode, region, dither)
        if widget == view then dirty[#dirty+1] = {region = region, dither = dither} end
        return previous(manager, widget, mode, region, dither)
    end
    h.wait(function() return h.app.covers.stats.fetched >= 9 and h.app.covers:inFlight() == 0 end, "nine covers")
    h.manager.setDirty = previous
    assert(#dirty == 9, "expected exactly one repaint per cover: " .. #dirty)
    for _, entry in ipairs(dirty) do
        local found = false
        for _, slot in ipairs(view.cover_widgets) do
            if slot.widget.dimen == entry.region and slot.widget.has_real_cover then found = true end
        end
        assert(entry.dither and found, "paint outside cover slot")
    end
    for _, request in ipairs(h.log()) do assert(not request.path:match("^/api/wenku/"), "decorative detail request") end
    h.call(function(cb) h.app.catalog:wenkuDetail(view.books[1].ref, cb) end)
    h.tap(view.action_buttons.refresh)
    view = h.page("发现")
    assert(view.books[1].meta:find("2 卷", 1, true) and not view.books[2].volumes_count)
    print("PASS discovery: 3x3 grid, nine real cover-only refreshes, cached volume counts only")

    h.tap(view.chip_buttons.rank)
    view = h.page("发现")
    assert(view.rows[1].rank_index == 1 and view.pages[1][1].widget.mark.text == "1")
    assert(not view.pages[1][1].widget.lines[3].text:find("0 话", 1, true))
    h.choose(view, "type", "异世界转生/转移")
    view = h.page("发现")
    assert(view.filters[3].text == "恋爱")
    h.choose(view, "type", "综合")
    view = h.page("发现")
    assert(not view.filter_buttons.genre)
    while view.page < view:pageCount() do h.tap(view.next_button) end
    h.tap(view.next_button)
    view = h.page("发现")
    assert(#view.rows == 20 and view.rows[11].rank_index == 11 and view.rows[11].book.novel_id == "n10" and not view.on_next)
    assert(view._page_of[11] == view.page, "page turn skipped newly appended rows")
    h.tap(view.action_buttons.refresh)
    view = h.page("发现")
    assert(#view.rows == 20 and view._page_of[11] == view.page, "refresh discarded appended pages")
    h.choose(view, "provider_id", "角川读写")
    view = h.page("发现")
    assert(not view.filter_buttons.type and view.filters[2].text == "综合" and not view.on_next)
    view:onNextPage()
    assert(view.page == 1 and #view.rows == 1)
    local count = 0
    for _, request in ipairs(h.log()) do if request.path == "/api/novel/rank/kakuyomu" then count = count + 1 end end
    assert(count == 1)
    print("PASS discovery: linked rank filters, continuous ranks, hidden zero totals and single-page source")
end)
