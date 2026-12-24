-- Native shelf gestures with real account stores, downloads, sidecars and ReaderUI.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local app, screens = h.app, h.screens
    local ReaderUI = require("apps/reader/readerui")
    local K = require("kovelia.core.ui.kit")
    local function ready()
        h.wait(function() return ReaderUI.instance and h.plugin.port().ready end, "ReaderReady")
        assert(not screens:hasOpenWindows())
        return ReaderUI.instance
    end
    local function reopen()
        ReaderUI.instance:onClose()
        h.plugin:onKoveliaOpen()
        h.wait(function() return h.top() == screens.root end, "reader notifications dismissed")
        return h.page("书架")
    end
    local view = h.page("发现")
    assert(view.tab == "web" and not view.notice)
    h.tap(view.nav_buttons[1])
    view = h.page("书架")
    assert(not view.lead and view.filters[1].text == "本机" and view.tab == "reading")
    h.tap(view.chip_buttons.favorites)
    view = h.page("书架")
    assert(view.empty_title == "登录 Novelia 后查看收藏")
    local nid = "64a0000000000000000000a1"
    h.ctl{op = "set_favorite", user = "alice", kind = "web", key = "hameln/100", folder = "default"}
    h.ctl{op = "set_favorite", user = "alice", kind = "web", key = "syosetu/n200", folder = "fb"}
    h.ctl{op = "set_favorite", user = "alice", kind = "wenku", key = nid, folder = "default"}
    h.ctl{op = "set_history", user = "alice", key = "kakuyomu/300", chapter = "k1"}
    local login_button
    for _, row in ipairs(view.layout) do if row[1].text == "登录" then login_button = row[1] end end
    h.tap(login_button)
    local login = h.input()
    assert(login.input_fields[2].text_type == "password")
    login.input_fields[1]:setText("alice")
    login.input_fields[2]:setText("pw-a")
    login.button_table:getButtonById("submit").callback()
    h.wait(function() return app.session:isSignedIn() and view.closed end, "sign-in")
    view = h.page("书架")
    assert(view.tab == "favorites" and #view.books == 2)
    h.choose(view, "folder", "收藏夹B")
    view = h.page("书架")
    assert(#view.books == 1 and view.books[1].provider_id == "syosetu")
    h.choose(view, "sort", "收藏时间")
    view = h.page("书架")
    assert(view.filters[3].text == "收藏时间")
    h.choose(view, "kind", "文库")
    view = h.page("书架")
    assert(view.books[1].novel_id == nid and view.filters[2].text == "全部收藏夹")
    print("PASS shelf: empty landing, guest login, separate web and wenku folders and sorts")

    local store = app:account()
    local book = h.call(function(cb) app.catalog:webDetail({provider_id = "hameln", novel_id = "100"}, cb) end)
    local key = book.ref.key
    assert(app.sync:recordReading(book.ref, "2", {}, "测试网络小说", {intent = false}))
    assert(app.history:markSeen(key, 5))
    assert(app.history:markSeen(require("kovelia.domain.identity").book("web", "syosetu", "n200").key, 1))
    h.tap(view.chip_buttons.follow)
    view = h.page("书架")
    assert(#view.cells == 2 and view.cells[1].book.new_k == 1 and view.cells[2].book.new_k == 3)
    assert(view.cells[1].child.left.text == "未读" and view.cells[1].child.badge.text == "新 1" and view.cells[2].child.left.text == "读到第 2 话")
    assert(view.cells[2].child.badge.text == "新 3" and not view.cells[2].child.progress and not view.filters)
    assert(view.cells[1].book.updated_at > view.cells[2].book.updated_at)
    h.tap(view.chip_buttons.reading)
    view = h.page("书架")
    assert(#view.books == 1 and view.filters[1].text == "本机和网站" and view.cells[1].child.left.text == "网站记录")
    assert(view.lead.book.new_k == 3 and view.lead.book.ratio == 0.25 and view.lead_button.text == "继续阅读")
    assert(view.rows == 4 and not view.cells[1].child.progress and view.lead_widget.child.progress)
    assert(view.lead_button.dimen.h >= K.px(52) and view.lead_button.label_widget.fgcolor == K.WHITE)
    h.choose(view, "mode", "网站")
    view = h.page("书架")
    assert(#view.books == 1 and view.books[1].site_only and not view.lead)
    h.choose(view, "mode", "本机")
    view = h.page("书架")
    assert(#view.books == 0 and #view.cells == 0 and view.lead.book.ordinal == 2)
    h.tap(view.lead_widget, "hold"); h.pick("下载")
    h.page("下载范围 · 测试网络小说"):close(); h.manager:forceRePaint()
    h.tap(view.lead_button)
    ready()
    assert(h.plugin.port():position().chapter_id == "2")
    view = reopen()
    assert(store:setConflict(key, "3", "2"))
    h.tap(view.action_buttons.refresh)
    view = h.page("书架")
    assert(view.lead.conflict and view.lead.conflict_text:find("第 3 话", 1, true))
    h.tap(view.lead_button)
    assert(h.top().title:find("本机在第 2 话", 1, true) and not ReaderUI.instance)
    h.pick("改用网站进度")
    ready()
    assert(h.plugin.port():position().chapter_id == "3" and not app.sync:conflict(book.ref))
    view = reopen()
    print("PASS shelf: follow deltas and order, three history modes, ReaderReady and conflict choice")

    for i = 1, 31 do
        local id = tostring(500 + i)
        h.ctl{op = "serial", key = "hameln/" .. id, count = 12}
        h.ctl{op = "set_history", user = "alice", key = "hameln/" .. id, chapter = "1"}
        if i == 1 or i == 31 then assert(app.history:markSeen(require("kovelia.domain.identity").book("web", "hameln", id).key, 10)) end
    end
    h.ctl{op = "clear_log"}
    h.tap(view.chip_buttons.follow)
    view = h.page("书架")
    local requests = 0
    for _, req in ipairs(h.log()) do
        if req.path == "/api/user/read-history" then requests = requests + 1 end
        assert(not req.path:match("^/api/novel/"), "unexpected detail request")
    end
    assert(requests == 2 and view.cells[1].book.novel_id == "531" and view.cells[2].book.novel_id == "501")
    assert(view.cells[1].book.new_k == 2 and view.cells[2].book.new_k == 2)
    h.tap(view.chip_buttons.reading)
    view = h.page("书架")
    print("PASS follow: two history pages include unfavorited works without detail requests")

    local function stale(ref)
        assert(app:clearStorage("page_cache"))
        h.ctl{op = "serial", key = "hameln/501", count = 10}
        local old = h.call(function(cb) app.catalog:freshDetail(ref, cb) end)
        h.ctl{op = "serial", key = "hameln/501", count = 12}
        h.call(function(cb) app.catalog:favorites({kind = "web", folder_id = "all"}, cb) end)
        return old
    end
    local function newerTotals()
        local ref = require("kovelia.domain.identity").book("web", "hameln", "501")
        assert(app:clearStorage("page_cache"))
        h.ctl{op = "serial", key = "hameln/501", count = 10}
        h.call(function(cb) app.catalog:freshDetail(ref, cb) end)
        local previous = store:getProgress(key).updated_at
        h.wait(function() return os.time() > previous end, "distinct serial checkpoint")
        assert(app.sync:recordReading(ref, "10", {}, "连载", {intent = false}))
        h.ctl{op = "serial", key = "hameln/501", count = 12}
        h.ctl{op = "set_favorite", user = "alice", kind = "web", key = "hameln/501", folder = "default"}
        assert(store:invalidateCache{kinds = {"favorites", "history"}})
        h.ctl{op = "clear_log"}
        local no_io = h.measureShelf()
        for _, mode in ipairs({"网站", "本机和网站"}) do
            h.choose(view, "mode", mode); view = h.page("书架")
            assert(h.shelfRatio(view, ref) == 10/12, "old catalog replaced newer history total")
            local item = view.lead.book
            assert(item.ref.key == ref.key and item.total == 12 and item.new_k == 2 and math.floor(item.ratio*100) == 83)
        end
        for _, req in ipairs(h.log()) do assert(not req.path:match("^/api/novel/"), "unexpected detail request") end
        no_io()
        local function pick(cell, failure)
            h.ctl{op = "clear_log"}
            h.tap(cell, "hold")
            assert(#h.log() == 0)
            h.pick("下载")
            h.wait(function() return h.top() ~= view end, "fresh range")
            assert(#h.log() == 1 and h.log()[1].path == "/api/novel/hameln/501", "short catalog used for download")
            local range = h.page("下载范围 · 连载")
            if failure then
                assert(range.notice.text == "目录未能更新，当前显示已缓存的 10 话", "missing cached range notice")
                h.pick("自己选"); assert(#h.top().rows == 10); h.top():close()
            end
        end
        h.ctl{op = "status", status = 500, prefix = "/api/novel/hameln/501"}
        pick(view.lead_widget, true)
        h.plugin:onNetworkDisconnected()
        h.tap(view.lead_widget, "hold")
        for _, row in ipairs(h.top().rows) do assert(row.text ~= "下载") end
        h.pick("详情")
        local local_detail = h.page("作品详情")
        assert(local_detail.total == 10 and not local_detail.snapshot.error, "offline short catalog")
        h.tap(local_detail.buttons.download); h.pick("本卷")
        assert(h.top().text:find("将下载 10 话")); h.confirm(false)
        h.tap(local_detail.action_buttons.more); h.pick("更新已下载内容")
        assert(h.top().text == "暂无可更新的已下载内容"); h.manager:close(h.top())
        h.tap(local_detail.buttons.toc); local local_toc = h.page("目录")
        h.tap(local_toc.toolbar_buttons.download); h.pick("自己选"); assert(#h.top().rows == 10); h.top():close()
        h.tap(local_toc.toolbar_buttons.download); h.pick("从当前话起 1 话"); assert(h.top().text:find("将下载 1 话")); h.confirm(false)
        assert(#h.log() == 1, "offline download controls sent requests")
        local_toc:close(); local_detail:close(); h.plugin:onNetworkConnected()
        pick(view.lead_widget)
        h.pick("自己选"); local manual = h.page("自己选 · 连载")
        assert(#manual.rows == 12 and manual.rows[12].title == "话12")
        manual:close()
        h.tap(view.lead_widget, "hold"); h.pick("下载"); h.pick("全部未读")
        assert(#h.log() == 1 and h.top().text:find("将下载 2 话")); h.confirm(false)
        local old = stale(ref)
        local pinned = assert(app.download:enqueue(old, {kind = "range", chapter_ids = old.toc.volumes[1].chapter_ids}))
        h.wait(function() return store:getJob(pinned.job_id).state == "done" end, "first ten pinned")
        h.tap(view.chip_buttons.follow); view = h.page("书架")
        local function cell()
            for _, c in ipairs(view.cells) do if c.book.ref.key == ref.key then return c end end
            error("missing serial")
        end
        pick(cell()); h.pick("全部未读"); assert(h.top().text:find("将下载 2 话")); h.confirm(true)
        local added
        for _, j in ipairs(store:listJobs(ref.key)) do if j.job_id ~= pinned.job_id then added = j end end
        assert(added and table.concat(added.spec.chapter_ids, ",") == "11,12", "unread selection")
        h.wait(function() return h.top() == view and store:getJob(added.job_id).state == "done" end, "new chapters pinned")
        assert(app.download:removeJob(added.job_id, {account = added.account, remove_files = true}))
        stale(ref); h.tap(cell(), "hold"); h.pick("目录")
        local toc = h.page("目录"); assert(toc.snapshot.total == 12, "short catalog in TOC")
        h.tap(toc.toolbar_buttons.download); h.pick("全部未读"); assert(h.top().text:find("将下载 2 话")); h.confirm(false); toc:close()
        stale(ref); h.tap(cell()); local detail = h.page("作品详情")
        assert(detail.total == 12, "short catalog in detail")
        h.tap(detail.buttons.download); h.pick("全部未读"); assert(h.top().text:find("将下载 2 话")); h.confirm(false)
        detail:close(); assert(app.download:removeJob(pinned.job_id, {account = pinned.account, remove_files = true}))
        h.tap(view.chip_buttons.reading); view = h.page("书架")
        h.choose(view, "mode", "本机"); view = h.page("书架")
        print("PASS newer total: failed refresh, manual 12, cached reuse, follow unread 11/12, TOC fill and detail")
        local updated = store:getProgress(ref.key).updated_at
        h.wait(function() return os.time() > updated end, "distinct wenku checkpoint")
        print("PASS newer total: site and merged history retain 10/12, 83%, new 2 with zero detail requests and file probes")
    end
    newerTotals()

    local wenku = h.call(function(cb) app.catalog:wenkuDetail({novel_id = nid}, cb) end)
    local job = assert(app.download:enqueue(wenku, {kind = "wenku", volume_id = "第一卷.epub"}))
    assert(view.progress_strip and view.progress_strip.text:find("下载中", 1, true))
    h.wait(function() return store:getJob(job.job_id).state == "done" and not view.progress_strip end, "download strip")
    local first = assert(app.library:findWenku(store, wenku.ref.key, "第一卷.epub", job.spec.profile.key))
    local second = h.call(function(cb) app.reading:openWenku(wenku, "第二卷.txt", {foreground = true}, cb) end)
    assert(app.sync:recordReading(wenku.ref, nil, {pub_id = first.pub_id}, first.title))
    h.tap(view.action_buttons.refresh)
    view = h.page("书架")
    assert(view.lead.book.kind == "wenku" and view.lead.subtitle:find("第 1 卷 · 共 2 卷", 1, true))
    h.tap(view.lead_button)
    local reader = ready()
    assert(reader.document.file == first.path and h.plugin.port():position().volume_id == "第一卷.epub")
    reader.bookmark:toggleBookmark(2)
    view = reopen()
    assert(require("docsettings"):findSidecarFile(first.path) and h.plugin.isProtected(first.path))
    h.tap(view.chip_buttons.downloaded)
    view = h.page("书架")
    assert(#view.books == 1 and K.bookTitle(view.books[1]) == "测试文库" and view.cells[1].child.right.text == view.books[1].storage and view.cells[1].child.progress)
    h.tap(view.cells[1], "hold")
    h.pick("移出")
    local confirmation = h.top()
    assert(confirmation.text:find("将删除 1 个文件", 1, true) and confirmation.text:find("1 个文件会保留", 1, true)
        and confirmation.text:find("阅读进度", 1, true))
    confirmation.ok_callback()
    h.manager:close(confirmation)
    view = h.page("书架")
    assert(store:getPublication(first.pub_id).archived and app.library:exists(first.path))
    assert(not store:getPublication(second.pub_id) and not app.library:exists(second.path))
    assert(store:getProgress(wenku.ref.key) and view.cells[1].child.right.text == "保留 1 个文件")
    print("PASS shelf: aggregated volumes, real bookmark sidecar protected, ordinary revision removed, progress retained")

    local range = assert(app.download:enqueue(book, {kind = "range", chapter_ids = {"1", "2", "3"}}))
    h.wait(function() return store:getJob(range.job_id).state == "done" end, "pinned web range")
    book = h.call(function(cb) app.catalog:freshDetail(book.ref, cb) end)
    local check = h.measureShelf()
    view = screens:openShelf("reading"); h.page("书架")
    local web_ratio, volume_ratio = h.shelfRatio(view, book.ref), h.shelfRatio(view, wenku.ref)
    -- Recorded without a place in the volume: nothing of it counts as read yet.
    local percent = store:getProgress(wenku.ref.key).position.percent or 0
    assert(web_ratio > 0 and volume_ratio == percent / 2, tostring(volume_ratio))
    view = screens:openShelf("downloaded"); h.page("书架")
    assert(h.shelfRatio(view, book.ref) == web_ratio and h.shelfRatio(view, wenku.ref) == volume_ratio, "download progress")
    view = screens:openShelf("favorites"); h.page("书架")
    assert(h.shelfRatio(view, wenku.ref) == volume_ratio, "wenku favorite progress")
    h.choose(view, "kind", "网络小说")
    view = h.page("书架")
    h.ctl{op = "clear_log"}
    h.choose(view, "folder", "全部")
    view = h.page("书架")
    for _, req in ipairs(h.log()) do assert(not req.path:match("^/api/novel/"), "unexpected favorite detail request") end
    assert(h.shelfRatio(view, require("kovelia.domain.identity").book("web", "hameln", "501")) == 10/12, "favorite total")
    assert(h.shelfRatio(view, book.ref) == web_ratio and h.shelfRatio(view, require("kovelia.domain.identity").book("web", "syosetu", "n200")) == 0,
        "web favorite progress")
    check()
    for _, c in ipairs(view.cells) do
        if c.book.novel_id == "501" then
            stale(c.book.ref)
            h.tap(c, "hold"); h.pick("下载")
            h.wait(function() return h.top() ~= view end, "favorite range"); h.pick("全部未读")
            assert(h.top().text:find("将下载 2 话")); h.confirm(false)
        end
    end
    h.choose(view, "folder", "收藏夹B")
    view = h.page("书架")
    h.choose(view, "kind", "文库")
    view = h.page("书架")
    print("PASS shelf: matching web and wenku progress on three grids, unread zero, no file probes")

    h.tap(view.chip_buttons.favorites)
    view = h.page("书架")
    assert(view.books[1].novel_id == nid)
    h.choose(view, "kind", "网络小说")
    view = h.page("书架")
    h.tap(view.cells[1], "hold")
    h.pick("移出")
    confirmation = h.top()
    assert(confirmation.text:find("取消收藏", 1, true))
    confirmation.ok_callback()
    h.manager:close(confirmation)
    h.wait(function() return not view.loading and #view.books == 0 end, "favorite removal refreshed the folder")
    h.choose(view, "kind", "文库")
    view = h.page("书架")
    h.ctl{op = "delay", prefix = "/api/user/favored-wenku/", seconds = 0.3}
    h.tap(view.action_buttons.refresh)
    h.tap(view.action_buttons.search)
    local search = assert(h.find(function(w) return w.title == "搜索" and w.back end))
    h.call(function(cb) app.session:login("bob", "pw-b", cb) end)
    assert(search.closed and view.closed and not h.find(function(w) return w == login or w._input_widget end))
    view = h.page("书架")
    assert(#view.books == 0 and view.filters[1].text == "网络小说" and view.filters[2].text == "全部收藏夹")
    local function backfill(swap)
        local identity = require("kovelia.domain.identity")
        local a, b = identity.book("web", "hameln", "100"), identity.book("web", "syosetu", "n200")
        assert(app.sync:recordReading(b, "a1", {}, "B", {intent = false}))
        local at = os.time() + 1
        for i = 501, 509 do h.ctl{op = "set_history", user = "bob", key = "hameln/" .. i, chapter = "1", at = at} end
        h.wait(function() return os.time() > at end, "newer lead")
        assert(app.sync:recordReading(a, "1", {}, "A", {intent = false}))
        if swap then
            assert(app:account():invalidateCache{kinds = {"history"}})
            for i = 501, 509 do h.ctl{op = "set_history", user = "bob", key = "hameln/" .. i, chapter = "1", at = at + 10} end
            h.ctl{op = "set_history", user = "bob", key = "syosetu/n200", chapter = "a1", at = at + 20}
        end
        h.ctl{op = "delay", prefix = "/api/user/read-history", seconds = 0.3}
        local shelf = screens:openShelf("reading")
        assert(shelf.loading and shelf.lead.book.ref.key == a.key and shelf.books[1].ref.key == b.key)
        h.page("书架")
        assert(shelf.page == 1 and shelf.lead_widget and #shelf.books == 10, "lead lost on history backfill")
        assert(shelf.lead.book.ref.key == (swap and b.key or a.key), "wrong lead after backfill")
        if swap then assert(shelf.books[10].ref.key == a.key) end
        local visited = {[shelf.lead.book.ref.key] = true}
        for page = 1, 2 do
            if page == 2 then h.tap(shelf.next_button) end
            assert(shelf.page == page)
            for _, c in ipairs(shelf.cells) do assert(not visited[c.book.ref.key]); visited[c.book.ref.key] = true end
        end
        assert(visited[a.key] and visited[b.key]); for i = 501, 509 do assert(visited[identity.book("web", "hameln", tostring(i)).key]) end
        view = screens:openShelf("favorites"); h.page("书架")
        print("PASS merged history: asynchronous insertion keeps resume on page one and visits all eleven works once")
    end
    backfill(false)
    backfill(true)
    app.session:logout()
    assert(view.closed)
    view = h.page("书架")
    assert(view.empty_title == "登录 Novelia 后查看收藏" and #view.books == 0)
    h.ctl{op = "clear_log"}
    h.tap(view.chip_buttons.follow)
    view = h.page("书架")
    assert(#h.log() == 0 and #view.cells == 0, "guest follow requested site history")
    h.plugin:onNetworkDisconnected()
    h.tap(view.nav_buttons[2])
    view = h.page("发现")
    assert(#view.books == 3 and #view.cells == 3 and view.notice.text:find("离线 · 显示缓存内容 · 更新于", 1, true))
    h.tap(view.action_buttons.close)
    assert(not screens.root and not screens:hasOpenWindows() and h.top() == h.host)
    print(string.format("PASS shelf: %dx%d account switch during refresh, logout, offline cache and host-safe exit",
        h.screen:getWidth(), h.screen:getHeight()))

    h.plugin:onNetworkConnected()
    assert(app:setUiPref("prefetch_count", 0))
    store = app:account()
    book = h.call(function(cb) app.catalog:freshDetail(book.ref, cb) end)
    wenku = h.call(function(cb) app.catalog:freshDetail(wenku.ref, cb) end)
    local function exactResume(work, target, original, other, original_first)
        local web = work.ref.kind == "web"
        local function publish(settings)
            local profile = assert(app.reading:profile(work, target, settings))
            local method = web and app.reading.openChapter or app.reading.openWenku
            return h.call(function(cb) method(app.reading, work, target, {profile = profile, refresh = true}, cb) end)
        end
        if not original_first then publish(other) end
        local expected = publish(original)
        assert(app:setLanguageSettings(original))
        screens:readTarget(work, target)
        local ui = ready()
        assert(ui.document.file == expected.path)
        local page = original_first and 2 or 3
        ui.rolling:onGotoPage(page)
        local xp = assert(h.plugin.port():position().xpointer)
        assert(ui.document:getCurrentPage() == page)
        ui:onClose()
        local saved = assert(store:getProgress(work.ref.key)).position
        assert(saved.pub_id == expected.pub_id and saved.xpointer == xp)
        if original_first then publish(other) end
        assert(app:setLanguageSettings(other))
        h.plugin:onNetworkDisconnected()
        local no_io = h.measureShelf()
        local shelf = screens:openShelf("reading")
        h.wait(function() return h.top() == shelf and not shelf.loading end, "offline shelf")
        no_io()
        assert(shelf.lead.book.ref.key == work.ref.key and app:isOffline())
        local language = original.mode == "zh_ja" and "中文 + 日文对照" or "中文"
        assert(shelf.lead.subtitle:sub(-#language) == language, "wrong offline language: " .. shelf.lead.subtitle)
        assert(shelf.lead.book.resume_profile_key == expected.profile_key)
        h.tap(shelf.lead_button)
        ui = ready()
        local port = h.plugin.port()
        local position = port:position()
        assert(position.pub_id == expected.pub_id and ui.document.file == expected.path, "wrong offline publication: " .. work.ref.kind)
        assert(port.publication.profile_key == expected.profile_key and port.context.fixed_profile.key == expected.profile_key)
        assert(port.context.fixed_profile.mode == original.mode and port.context.fixed_profile.translators[1] == original.translators[1])
        assert((web and position.chapter_id or position.volume_id) == target)
        assert(ui.document:getCurrentPage() == page and position.xpointer == xp, "lost native position")
        ui:onClose()
        h.plugin:onNetworkConnected()
        print("PASS offline " .. work.ref.kind .. ": exact publication, subtitle, profile, page and XPointer; original first=" .. tostring(original_first))
    end
    local bilingual = {mode = "zh_ja", translators = {"sakura"}}
    local chinese = {mode = "zh", translators = {"sakura"}}
    local youdao = {mode = "zh", translators = {"youdao"}}
    exactResume(book, "1", bilingual, chinese, true)
    exactResume(book, "2", bilingual, chinese, false)
    local last = store:getProgress(book.ref.key).updated_at
    h.wait(function() return os.time() > last end, "distinct shelf order")
    exactResume(wenku, "第一卷.epub", youdao, bilingual, true)
    exactResume(wenku, "第一卷.epub", youdao, bilingual, false)

    local checkpoint = assert(store:getProgress(wenku.ref.key))
    local missing = assert(store:getPublication(checkpoint.position.pub_id))
    assert(app:setLanguageSettings(youdao))
    for _, pub in ipairs(store:listPublications(wenku.ref.key, missing.profile_key)) do
        if pub.family_key == missing.family_key then assert(os.remove(pub.path)) end
    end
    h.plugin:onNetworkDisconnected()
    local check_io = h.measureShelf()
    local offline = screens:openShelf("reading")
    h.wait(function() return h.top() == offline and not offline.loading end, "missing-file shelf")
    check_io()
    assert(offline.lead.book.ref.key == wenku.ref.key and offline.lead.book.resume_covered)
    h.tap(offline.lead_button)
    assert(not ReaderUI.instance and h.top().text:find("文件不存在", 1, true), tostring(h.top().text))
    print("PASS offline shelf: zero opens and stats, missing file reported only on activation")

    screens:exit()
    h.plugin:onNetworkConnected()
    local Identity = require("kovelia.domain.identity")
    assert(app:setLanguageSettings(chinese))
    h.ctl{op = "serial", key = "hameln/711", count = 4}
    h.ctl{op = "paged_catalog"}
    local function unread(ref, spec)
        local work = h.call(function(cb) app.catalog:freshDetail(ref, cb) end)
        local task = assert(app.download:enqueue(work, spec))
        h.wait(function() return store:getJob(task.job_id).state == "done" end, "unread download")
        assert(not store:getProgress(ref.key))
        return assert(store:listPublications(ref.key)[1])
    end
    local web_ref = Identity.book("web", "hameln", "711")
    local epub_ref = Identity.book("wenku", nil, string.format("%024x", 1001))
    local txt_ref = Identity.book("wenku", nil, string.format("%024x", 1002))
    local web_pub = unread(web_ref, {kind = "volume", title = "未读卷", chapter_ids = {"3", "4"}})
    local epub_pub = unread(epub_ref, {kind = "wenku", title = "未读 EPUB", volume_id = "第一卷.epub"})
    local txt_pub = unread(txt_ref, {kind = "wenku", title = "未读 TXT", volume_id = "第二卷.txt"})
    assert(app:clearStorage("page_cache"))
    -- Refill one detail, then apply the same book-scoped invalidation as a sync receipt.
    h.call(function(cb) app.catalog:freshDetail(web_ref, cb) end)
    assert(store:invalidateCache{book_key = web_ref.key})
    assert(not app.catalog:cachedDetail(web_ref) and not app.catalog:cachedDetail(epub_ref) and not app.catalog:cachedDetail(txt_ref))
    assert(app:setLanguageSettings(bilingual))
    h.plugin:onNetworkDisconnected()
    h.ctl{op = "clear_log"}
    local function card(ref, hold)
        local shelf = screens:openShelf("downloaded")
        h.wait(function() return h.top() == shelf and not shelf.loading end, "downloaded shelf")
        for i, item in ipairs(shelf.books) do
            if item.ref.key == ref.key then
                shelf:goToPage(math.ceil(i / shelf.page_size)); h.manager:forceRePaint()
                h.tap(shelf.cells[(i - 1) % shelf.page_size + 1], hold and "hold" or "tap")
                if hold then return end
                local detail = h.page("作品详情")
                assert(detail.book and detail.book.offline_fallback, "unread download has no offline detail")
                assert(detail.notice.text == "离线 · 仅显示已下载内容" and detail.download_count > 0)
                return detail
            end
        end
        error("missing download")
    end
    local function opened(pub, chapter)
        local ui = ready()
        local port = h.plugin.port()
        assert(ui.document.file == pub.path and port.publication.pub_id == pub.pub_id)
        assert(port.context.fixed_profile.key == pub.profile_key)
        assert((chapter and port:position().chapter_id or port:position().volume_id) == (chapter or pub.family_key))
        ui:onClose()
        h.plugin:onNetworkDisconnected()
        assert(#h.log() == 0, "network access while opening " .. pub.path)
    end
    local detail = card(web_ref)
    assert(detail.total == 4 and #detail.preview == 2 and detail.preview[1].ordinal == 3)
    h.tap(detail.primary); opened(web_pub, "3")
    detail = card(epub_ref)
    assert(detail.book.detail.volumes[1].format == "epub")
    h.tap(detail.primary); opened(epub_pub)
    detail = card(txt_ref)
    assert(detail.book.detail.volumes[1].format == "txt")
    h.tap(detail.preview[1]); opened(txt_pub)
    detail = card(web_ref)
    h.tap(detail.preview[2]); opened(web_pub, "4")
    card(web_ref, true); h.pick("目录")
    local toc = h.page("目录")
    assert(toc.book.offline_fallback and not toc.rows[toc.positions[1]].downloaded and toc.rows[toc.positions[3]].downloaded)
    h.tap(toc._entry_of[toc.positions[3]].widget); opened(web_pub, "3")
    -- A menu remains usable even when there is no checkpoint.
    assert(store:repository().db:run("DELETE FROM progress WHERE book_key = ?;", txt_ref.key))
    card(txt_ref, true); h.pick("阅读"); opened(txt_pub)
    local function manage(ref, pub, chapter)
        local shelf = screens:openShelf("downloaded")
        h.wait(function() return h.top() == shelf end, "manage shelf")
        h.tap(shelf.filter_buttons.manage)
        local view_ = h.page("下载管理")
        for i, row in ipairs(view_.rows) do
            if row.key == ref.key then view_:goToIndex(i); h.manager:forceRePaint(); h.tap(view_._entry_of[i].widget); break end
        end
        h.pick("查看文件"); local files = h.page("已下载的文件")
        assert(#files.rows == 1 and files.rows[1].pub.pub_id == pub.pub_id)
        h.tap(files._entry_of[1].widget); h.pick("阅读"); opened(pub, chapter)
    end
    manage(web_ref, web_pub, "3")
    manage(epub_ref, epub_pub)
    manage(txt_ref, txt_pub)
    print("PASS offline: unread web volume, EPUB and TXT via detail, preview, TOC, hold and downloads; ReaderReady, zero requests")

    local function deleteOffline()
        h.plugin:onNetworkConnected()
        local ref = Identity.book("wenku", nil, string.format("%024x", 1004))
        unread(ref, {kind = "wenku", volume_id = "第一卷.epub"})
        local remaining = unread(ref, {kind = "wenku", volume_id = "第二卷.txt"})
        assert(app:clearStorage("page_cache"))
        h.plugin:onNetworkDisconnected(); h.ctl{op = "clear_log"}
        local local_view = card(ref)
        assert(local_view.total == 2 and local_view.download_count == 2)
        h.tap(local_view.preview[1], "hold"); h.confirm(true)
        assert(h.top() == local_view and local_view.total == 1 and local_view.download_count == 1 and #local_view.preview == 1,
            "deleted volume still shown")
        assert(local_view.book.detail.volumes[1].volume_id == "第二卷.txt" and not local_view.book.downloads["第一卷.epub"])
        h.tap(local_view.primary); opened(remaining)
        local_view = card(ref)
        h.tap(local_view.preview[1], "hold"); h.confirm(true)
        assert(not local_view.primary and local_view.download_count == 0 and #local_view.preview == 0)
        assert(local_view.empty_text == "暂无可用的下载内容")
        local_view:close()
        local_view = card(web_ref)
        assert(local_view.snapshot.readable == 2)
        h.tap(local_view.action_buttons.more); h.pick("缓存信息"); h.pick("删除本书已下载内容"); h.confirm(true)
        assert(not local_view.primary and local_view.download_count == 0 and #local_view.preview == 0)
        assert(local_view.snapshot.readable == 0 and not next(local_view.snapshot.downloaded_set) and #h.log() == 0)
        screens:exit()
        print("PASS offline deletion: rebuilt remaining volume, TXT ReaderReady, last volume and whole web book cleared")
    end
    deleteOffline()

    local function missingRevision()
        h.plugin:onNetworkConnected()
        local ref = Identity.book("wenku", nil, string.format("%024x", 1003))
        local target = "第一卷.epub"
        local defaults = require("kovelia.domain.language").DEFAULT
        assert(app:setLanguageSettings(defaults))
        local expected = unread(ref, {kind = "wenku", volume_id = target})
        local work = assert(app.catalog:cachedDetail(ref))
        assert(work.detail.volumes[1].counts.gpt == 0)
        for i = 1, 12 do
            local extra = Identity.book("web", "hameln", "extra" .. i)
            assert(app.sync:recordReading(extra, "1", {}, "未下载", {intent = false}))
        end
        local before = os.time()
        h.wait(function() return os.time() > before end, "newest checkpoint")
        assert(app:setLanguageSettings(chinese))
        screens:readTarget(work, target)
        local ui = ready()
        ui.rolling:onGotoPage(2); ui:onClose()
        local pos = store:getProgress(ref.key).position
        local old = assert(store:getPublication(pos.pub_id))
        assert(old.profile_key ~= expected.profile_key and pos.xpointer)
        local function remove(pub)
            local result = assert(app.library:removeBookDownloads(store, ref.key, {volume_id = target, profile_key = pub.profile_key}))
            assert(result.deleted == 1 and not store:getPublication(pub.pub_id))
        end
        remove(old)
        assert(app:setLanguageSettings(defaults))
        assert(app:clearStorage("page_cache"))
        h.plugin:onNetworkDisconnected(); h.ctl{op = "clear_log"}
        local no_io = h.measureShelf()
        local shelf = screens:openShelf("reading")
        h.wait(function() return h.top() == shelf and not shelf.loading end, "wenku fallback shelf")
        assert(shelf.lead and shelf.lead.book.ref.key == ref.key, "default wenku profile missing after cache eviction")
        shelf:goToPage(2); h.manager:forceRePaint(); assert(shelf.page == 2)
        shelf:goToPage(1); h.manager:forceRePaint(); no_io()
        h.tap(shelf.lead_button); opened(expected)
        h.plugin:onNetworkConnected()
        local profile = assert(app.reading:profile(work, target, youdao))
        h.call(function(cb) app.reading:openWenku(work, target, {profile = profile}, cb) end)
        remove(expected)
        h.plugin:onNetworkDisconnected(); h.ctl{op = "clear_log"}
        shelf = screens:openShelf("reading"); h.wait(function() return h.top() == shelf end, "unmatched language")
        assert(not shelf.lead or shelf.lead.book.ref.key ~= ref.key)
        screens:resumeBook({ref = ref})
        assert(not ReaderUI.instance and h.top().text:find("当前语言未下载", 1, true) and #h.log() == 0)
        print("PASS wenku fallback: GPT=0 from jobs, zero opens/stats across pages, default ReaderReady and wrong profile refused")
    end
    missingRevision()

    local function workTitles()
        screens:exit(); h.plugin:onNetworkConnected()
        local ref = Identity.book("web", "hameln", "titles")
        local title, chapter = "作品 — 副题", "一话 — 后篇"
        h.ctl{op = "serial", key = "hameln/titles", count = 2, title = title, chapter_title = chapter}
        local work = h.call(function(cb) app.catalog:freshDetail(ref, cb) end)
        local single = h.call(function(cb) app.reading:openChapter(work, "1", {}, cb) end)
        assert(single.title == title .. " — " .. chapter, single.title)
        local task = assert(app.download:enqueue(work, {kind = "range", title = chapter, chapter_ids = {"1"}}))
        h.wait(function() return store:getJob(task.job_id).state == "done" end, "work title download")
        work.detail.title_zh, work.detail.title_jp = "未命名作品", "　"
        local again = assert(app.download:enqueue(work, {kind = "range", title = chapter, chapter_ids = {"1"}}))
        assert(again.job_id == task.job_id and again.spec.meta.title_zh == title, "job title overwritten")
        h.wait(function() return store:getJob(task.job_id).state == "done" end, "work title repack")
        for _, pub in ipairs(store:listPublications(ref.key)) do assert(pub.work_title == title and pub.title == single.title) end
        h.plugin:onNetworkDisconnected()
        assert(app:clearStorage("page_cache")); assert(not app.catalog:cachedDetail(ref))
        local function checkShelf(tab)
            local shelf = screens:openShelf(tab)
            h.wait(function() return h.top() == shelf and not shelf.loading end, "title on shelf")
            if shelf.lead and shelf.lead.book.ref.key == ref.key then return assert(K.bookTitle(shelf.lead.book) == title) end
            for _, item in ipairs(shelf.books) do
                if item.ref.key == ref.key then return assert(K.bookTitle(item) == title, "wrong work title: " .. K.bookTitle(item)) end
            end
            error("work missing from " .. tab)
        end
        checkShelf("downloaded")
        assert(app:checkpoint(store:getPublication(single.pub_id), {pub_id = single.pub_id, chapter_id = "1"}, "close"))
        assert(store:getProgress(ref.key).title == title)
        checkShelf("reading")
        local downloads_view = screens:openDownloads()
        h.pick(title); h.pick("查看文件")
        local files, publication = h.page("已下载的文件"), nil
        for _, row in ipairs(files.rows) do if row.text == single.title then publication = true end end
        assert(files.caption == title and publication); files:close(); downloads_view:close()
        assert(store:setConflict(ref.key, "2", "1"))
        local settings = screens:openSettings()
        for _, row in ipairs(settings.rows) do if row.text:match("^待发送 ") then h.pick(row.text); break end end
        for _, row in ipairs(h.page("同步状态").rows) do
            if row.text == title then return print("PASS titles: work and chapter separators survive cache eviction on all three screens") end
        end
        error("wrong sync title")
    end
    workTitles()
end)
