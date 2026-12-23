-- Drive KOReader's TouchMenu and Dispatcher rather than calling screen callbacks directly.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local Dispatcher = require("dispatcher")
    local Db = require("kovelia.core.infra.db")
    local Identity = require("kovelia.domain.identity")
    local function idle(reader) h.wait(function() return h.top() == reader end, "uncovered ReaderUI") end
    local function memoryOnly(reader, labels)
        local plugin = reader.kovelia
        local calls = 0
        local observed = {[Db.stmt] = true, [Db.execRaw] = true, [Db.open] = true, [io.open] = true,
            [require("kovelia.core.infra.sql_store")._call] = true, [plugin.screens] = true}
        debug.sethook(function() if observed[debug.getinfo(2, "f").func] then calls = calls + 1 end end, "c")
        local entries, names = {}, {}
        plugin:addToMainMenu(entries)
        local items = entries.kovelia_reader.sub_item_table_func()
        for i, item in ipairs(items) do
            names[i] = item.text
            for _, sub in ipairs(item.sub_item_table or {}) do sub.checked_func() end
        end
        debug.sethook()
        assert(calls == 0 and table.concat(names, ",") == labels, table.concat(names, ","))
        return items
    end
    local function choose(reader, text)
        idle(reader)
        reader.menu:onShowMenu()
        local menu = reader.menu.menu_container[1]
        local function tap(label)
            for i, item in ipairs(menu.item_table) do
                if item.text == label then
                    menu:updateItems(math.ceil(i / menu.perpage)); h.manager:forceRePaint()
                    for _, w in ipairs(menu.item_group) do
                        if w.item == item then h.tap(w); return end
                    end
                end
            end
            error("missing host menu item " .. label)
        end
        for tab, list in ipairs(menu.tab_item_table) do
            for _, item in ipairs(list) do
                if item.text == "Kovelia：本书" then
                    menu:switchMenuTab(tab); tap(item.text); tap(text)
                    return
                end
            end
        end
        error("missing reader group")
    end
    local function dispatch(key)
        Dispatcher:execute({["kovelia_" .. key] = true})
        h.manager:forceRePaint()
    end
    h.tap(h.screens.root.cells[1])
    h.tap(h.page("作品详情").primary)
    local reader = h.reader()
    memoryOnly(reader, "返回详情,目录,上一话,下一话,切换语言,切换译源,作品评论")
    for _, pair in ipairs({{"返回详情", "作品详情"}, {"作品评论", "作品评论"}, {"目录", "目录"}}) do
        choose(reader, pair[1]); h.page(pair[2]):close()
    end
    idle(reader); dispatch("toc")
    local toc = h.page("目录")
    h.tap(toc._entry_of[toc.positions[2]].widget)
    h.wait(function() return h.plugin.port().ready and h.plugin.port():position().chapter_id == "2" end, "reader to catalog to reader")
    reader = h.reader(); idle(reader)
    dispatch("language"); h.page("语言与译源"); h.pick("日文原文")
    h.wait(function() return h.app:languageSettings().mode == "ja" and h.plugin.port().ready and reader ~= require("apps/reader/readerui").instance end,
        "Dispatcher switch")
    reader = h.reader()
    assert(h.plugin.port():position().chapter_id == "2")
    print("PASS reader menu: seven actions, 0 SQL/opens, TouchMenu taps, Dispatcher TOC and switch language")
    reader:onClose()
    assert(h.app:setLanguageSettings({mode = "zh", translators = {"sakura", "gpt", "youdao"}}))
    local function nativeHistory()
        local app, store = h.app, h.app:account()
        local ref = Identity.book("web", "hameln", "native")
        local title, chapter = "作品 — 副题", "一话 — 后篇"
        h.ctl{op = "serial", key = "hameln/native", count = 3, title = title, chapter_title = chapter}
        assert(app:setUiPref("prefetch_count", 0))
        local page = h.screens:openDetail(ref); h.page("作品详情")
        h.screens:readTarget(page.book, "2"); local opened = h.reader()
        local single = h.plugin.port().publication
        h.wait(function() return store:getProgress(ref.key) end, "initial checkpoint")
        assert(single.work_title == title and store:getProgress(ref.key).title == title)
        opened:onClose()
        -- The port deliberately retains context until a different work is opened.
        local other = h.screens:openDetail(Identity.book("web", "hameln", "100")); h.page("作品详情")
        h.tap(other.primary); h.reader():onClose()
        assert(app:clearStorage("page_cache")); assert(app:setUiPref("prefetch_count", 1))
        assert(not app.catalog:cachedDetail(ref) and #store:listJobs(ref.key) == 0)
        require("apps/reader/readerui"):showReader(single.path); opened = h.reader(); idle(opened)
        assert(not h.plugin.port().context)
        dispatch("prev_chapter")
        local function current(id)
            h.wait(function() return h.plugin.port().ready and h.plugin.port():position().chapter_id == id end, "chapter " .. id)
            local pub = h.plugin.port().publication
            assert(pub.work_title == title and pub.title == title .. " — " .. chapter, "native history lost work title")
        end
        current("1")
        h.wait(function() return store:getProgress(ref.key).chapter_id == "1" end, "previous checkpoint")
        assert(store:getProgress(ref.key).title == title)
        dispatch("next_chapter"); current("2")
        local function third() return app.library:findChapter(store, ref.key, "3", single.profile_key) end
        h.wait(third, "next chapter prefetch"); assert(third().work_title == title)
        local before = h.reader()
        before.kovelia.reader_controller:switchLanguage({first_translator = "gpt"}, true)
        h.wait(function() return h.plugin.port().ready and h.plugin.port().publication.profile_key ~= single.profile_key end, "translator")
        current("2"); h.reader():onClose()
        assert(store:getProgress(ref.key).title == title and #store:listJobs(ref.key) == 0)
        assert(app:setLanguageSettings({mode = "zh", translators = {"sakura", "gpt", "youdao"}}))
        print("PASS native history: no task or cached detail, previous, next, prefetch, translator and checkpoint titles")
    end
    nativeHistory()
    local detail = h.screens:openDetail(Identity.book("wenku", nil, "64a0000000000000000000a1"))
    h.wait(function() return h.top() == detail and not detail.loading end, "wenku detail")
    h.tap(detail.primary); reader = h.reader(); idle(reader)
    local items = memoryOnly(reader, "返回详情,切换语言,切换译源,作品评论")
    assert(#items[2].sub_item_table == 3 and #items[3].sub_item_table == 2)
    for _, item in ipairs(items[2].sub_item_table) do assert(item.text ~= "日文原文") end
    for _, item in ipairs(items[3].sub_item_table) do assert(item.text ~= "百度" and item.text ~= "GPT") end
    local function hostCover(show, close)
        local covers = h.app.covers
        assert(covers:clear(covers.COVER))
        local grid = h.screens:openDiscover("wenku"); h.page("发现")
        local books = {grid.books[1], grid.books[2], grid.books[3]}
        h.ctl{op = "clear_log"}
        for i = 1, 2 do h.ctl{op = "delay", prefix = "/img/i" .. i .. ".png", seconds = 0.35} end
        grid:updateBooks(books, nil, true, true)
        h.wait(function() return covers:inFlight() == 2 end, "host cover transfers")
        show(); h.manager:forceRePaint()
        assert(h.top() ~= grid and h.top().covers_fullscreen)
        h.wait(function() return covers:inFlight() == 0 and not covers._target end, "host obscured grid")
        assert(#h.log() == 2 and not covers._timer_cb)
        for i = 1, 2 do assert(covers:has(covers:coverKey(books[i].cover)) and not grid.cover_widgets[i].widget.has_real_cover) end
        local previous, updated = h.manager.setDirty, {}
        h.manager.setDirty = function(manager, widget, mode, region, dither)
            if widget == grid and mode then
                assert(dither and region and mode ~= "full", "unexpected full cover refresh")
                updated[region] = (updated[region] or 0) + 1
            end
            return previous(manager, widget, mode, region, dither)
        end
        close(); h.manager:forceRePaint()
        assert(covers._timer_cb or covers._target, "uncovered host view did not wake covers")
        h.wait(function() return grid.cover_widgets[3].widget.has_real_cover end, "remaining transfer")
        h.manager.setDirty = previous
        for _, slot in ipairs(grid.cover_widgets) do
            assert(slot.widget.has_real_cover and updated[slot.widget.dimen] == 1)
            updated[slot.widget.dimen] = nil
        end
        h.manager:setDirty(grid, "ui"); h.manager:forceRePaint()
        assert(not next(updated) and #h.log() == 3 and not covers._timer_cb and covers:inFlight() == 0)
        grid:close(); idle(reader)
    end
    hostCover(function() reader.collections:onShowColl() end, function() reader.collections.booklist_menu.close_callback() end)
    hostCover(function() reader.toc:onShowToc() end, function() reader.toc.toc_menu.close_callback() end)
    print("PASS host covers: real favorites and TOC, two cached slots and one queued request, one refresh each")
    dispatch("toc")
    assert(not h.screens:hasOpenWindows() and reader.document)
    idle(reader); dispatch("language"); local dialog = h.page("语言与译源")
    for _, item in ipairs(dialog.rows) do assert(item.text ~= "日文原文" and item.text ~= "百度" and item.text ~= "GPT") end
    print("PASS reader menu: wenku four actions, no chapter controls, unsupported languages and translators excluded")
end)
