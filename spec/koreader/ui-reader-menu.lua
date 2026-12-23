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
    local function expireDetail(ref)
        local store, catalog = h.app:account(), h.app.catalog
        local key = catalog.cacheKey(ref.kind .. "_detail", {provider_id = ref.provider_id, novel_id = ref.novel_id})
        local cache = assert(store:getCache(key))
        assert(store:putCache(key, cache.kind, ref.key, cache.value, catalog.clock() - 1801))
    end
    local function returnDetail(opened, path)
        h.ctl{op = "clear_log"}
        choose(opened, "返回详情")
        local page, requests = h.page("作品详情"), h.log()
        if path then
            assert(#requests == 1 and requests[1].path == path, "expired detail did not request " .. path .. " exactly once")
        else
            assert(#requests == 0, "unexpected reader detail request")
        end
        return page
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
    local function offlineCatalog()
        local app, store = h.app, h.app:account()
        local ref = Identity.book("web", "hameln", "offline")
        assert(app:setUiPref("prefetch_count", 0))
        h.ctl{op = "serial", key = "hameln/offline", title = "离线续读", count = 10}
        local short = h.call(function(cb) app.catalog:freshDetail(ref, cb) end)
        local job = assert(app.download:enqueue(short, {kind = "range", chapter_ids = {"10"}}))
        h.wait(function() return store:getJob(job.job_id).state == "done" end, "offline publication")
        local pub = assert(store:listPublications(ref.key)[1])
        assert(app.history:markSeen(ref.key, 7))
        h.ctl{op = "serial", key = "hameln/offline", title = "离线续读", count = 12}
        h.call(function(cb) app.catalog:webList({query = "离线续读"}, cb) end)
        h.plugin:onNetworkDisconnected(); h.ctl{op = "clear_log"}
        app.catalog:resetTotals()
        local function check(path)
            local opened = h.reader(); idle(opened)
            -- ReaderUI initialization reconciles the emulator network state with the bus.
            h.plugin:onNetworkDisconnected()
            assert(h.plugin.port():position().chapter_id == "10" and opened.document.file == pub.path, path)
            if path == "history" then
                assert(not h.plugin.port().context)
                choose(opened, "返回详情"); local detail = h.page("作品详情")
                assert(detail.total == 10 and store:getSeen(ref.key) == 10, "cold cached detail baseline")
                h.tap(detail.buttons.download); h.pick("手动勾选"); assert(#h.top().rows == 10); h.top():close()
                h.tap(detail.buttons.toc); assert(h.page("目录").positions[10]); h.top():close(); detail:close()
            end
            choose(opened, "目录"); local page = h.page("目录")
            assert(page.positions[10] and not page.positions[11] and not page.snapshot.error, "offline TOC via " .. path)
            h.tap(page.toolbar_buttons.download); h.pick("本卷")
            assert(h.top().text:find("已选 10 话")); h.confirm(false)
            if path == "lead" then
                h.tap(page.toolbar_buttons.download); h.pick("手动勾选")
                local manual = h.page("手动勾选 · 离线续读")
                h.tap(manual._entry_of[1].widget); h.tap(manual.footer_button); h.confirm(true)
                local queued
                for _, row in ipairs(store:listJobs(ref.key)) do if row.job_id ~= job.job_id then queued = row end end
                assert(queued and queued.state == "queued" and table.concat(queued.spec.chapter_ids, ",") == "1", "offline enqueue")
                assert(app.download:removeJob(queued.job_id))
                h.wait(function() return h.top() == page end, "offline queued notice")
            end
            assert(store:getSeen(ref.key) == 10 and #h.log() == 0, "offline changes via " .. path)
            page:close()
            return opened
        end
        require("apps/reader/readerui"):showReader(pub.path)
        local opened = check("history")
        opened.rolling:onGotoPage(2); opened:onClose()
        local position = assert(store:getProgress(ref.key).position.xpointer)
        h.call(function(cb) app.catalog:webList({query = "离线续读"}, cb, {cache_only = true}) end)
        local detail = h.screens:openDetail(ref); h.page("作品详情")
        h.tap(detail.primary); opened = check("detail")
        assert(h.plugin.port():position().xpointer == position, "detail position")
        opened:onClose()
        local shelf = h.screens:openShelf("reading"); h.page("书架")
        assert(shelf.lead.book.ref.key == ref.key)
        h.tap(shelf.lead_button); opened = check("lead")
        assert(h.plugin.port():position().xpointer == position, "lead position")
        h.plugin:onNetworkConnected(); dispatch("toc")
        local page = h.page("目录")
        assert(not page.snapshot.error and page.positions[12] and store:getSeen(ref.key) == 12, "reconnect did not refresh")
        h.tap(page.toolbar_buttons.download); h.pick("全部未读"); h.confirm(true)
        local added
        for _, row in ipairs(store:listJobs(ref.key)) do if row.job_id ~= job.job_id then added = row end end
        assert(added and table.concat(added.spec.chapter_ids, ",") == "11,12", "wrong reconnected range")
        h.wait(function() return h.top() == page and store:getJob(added.job_id).state == "done" end, "reconnected download")
        page:close(); h.plugin:onNetworkDisconnected(); h.ctl{op = "clear_log"}
        dispatch("toc"); page = h.page("目录")
        assert(page.positions[11] and page.positions[12] and store:getSeen(ref.key) == 12, "older reader context replaced cache")
        page:close(); expireDetail(ref)
        choose(opened, "返回详情"); detail = h.page("作品详情")
        assert(detail.total == 12 and not detail.book.offline_fallback and #h.log() == 0, "expired offline detail after refresh")
        assert(h.plugin.port():position().xpointer == position, "offline position after refresh")
        detail:close(); h.plugin:onNetworkConnected()
        print("PASS offline TOC: history, detail, lead, offline enqueue and position, reconnect queues 11,12, offline again keeps 12")

        local path = "/api/novel/hameln/offline"
        h.ctl{op = "serial", key = "hameln/offline", title = "离线续读", count = 13}
        assert(not app.catalog:needsRefresh(app.catalog:cachedDetail(ref)))
        detail = returnDetail(opened, path)
        assert(detail.total == 13 and not detail.notice, "expired reader detail was not refreshed")
        detail:close()
        detail = returnDetail(opened)
        assert(detail.total == 13 and not detail.notice, "fresh reader detail")
        detail:close(); expireDetail(ref)
        h.ctl{op = "status", prefix = path, status = 500}
        detail = returnDetail(opened, path)
        assert(detail.total == 13 and detail.notice.text == "目录未能更新，当前显示已缓存的 13 话", "reader detail 500 fallback")
        detail:close(); h.plugin:onNetworkDisconnected()
        assert(app:clearStorage("page_cache") and not app.catalog:cachedDetail(ref))
        detail = returnDetail(opened)
        assert(detail.book.offline_fallback and detail.book.downloads["10"] and detail.notice.text == "离线 · 仅显示已下载内容",
            "reader detail did not use downloads")
        detail:close(); opened:onClose(); h.plugin:onNetworkConnected()
        print("PASS reader detail: expired 12 to 13, fresh cache, 500 notice, offline reconstruction from downloads")
    end
    offlineCatalog()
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
    local wenku = detail.book.ref
    expireDetail(wenku)
    detail = returnDetail(reader, "/api/wenku/" .. wenku.novel_id)
    assert(detail.book.ref.key == wenku.key and #detail.preview == 2, "online wenku detail")
    detail:close(); expireDetail(wenku); h.plugin:onNetworkDisconnected()
    detail = returnDetail(reader)
    assert(detail.book.ref.key == wenku.key and #detail.preview == 2 and not detail.book.offline_fallback, "offline wenku detail")
    detail:close(); h.plugin:onNetworkConnected()
    print("PASS reader detail: expired wenku refresh online and two cached volumes offline")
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
