-- Native keyboard, history hit regions, persistence and error recovery.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local app, root = h.app, h.screens.root
    local K = require("kovelia.core.ui.kit")
    local Messages = require("kovelia.core.ui.messages")
    for i = 1, 20 do assert(app:account():addSearchHistory("web", "历史" .. i, 20)) end
    assert(app:account():addSearchHistory("wenku", "测试", 20))
    h.tap(root.action_buttons.search)
    -- With a history the page starts with it; the keyboard would cover half of it.
    local view = h.page("搜索")
    assert(not h.find(function(w) return w._input_widget end) and view.title_widget.text == "输入书名")
    h.tap(view.title_button)
    assert(h.input():isKeyboardVisible()); h.input().button_table:getButtonById("close").callback()
    assert(#view.rows == 20 and view:pageCount() >= 2 and view.back and not view.nav)
    h.tap(view.next_button)
    assert(view.page == 2)
    local entry = view.pages[2][1]
    local remove = entry.widget.focus_widgets[2]
    assert(remove.dimen.w >= K.px(44) and remove.dimen.h >= K.px(44))
    h.tap(remove)
    assert(#view.rows == 19 and h.top() == view)
    for _, text in ipairs(app.search:history("web")) do assert(text ~= entry.item.text) end
    h.tap(view.footer_button)
    assert(#view.rows == 0 and #app.search:history("web") == 0 and #app.search:history("wenku") == 1)
    assert(not view.footer_button or not view.footer, "nothing to clear")
    view:close(); h.tap(root.action_buttons.search)
    assert(h.input():isKeyboardVisible(), "without a history the keyboard opens at once")
    h.input().button_table:getButtonById("close").callback(); view = h.page("搜索")
    print("PASS search: history first or immediate keyboard, paged history, independent delete and scoped clear")

    h.tap(view.title_button)
    h.submit("测试")
    view = h.page("测试")
    assert(view.__kovelia_grid and not view.dithered and #view.cells == 1 and view.filters[6].text == "相关")
    h.wait(function() return view.cells[1].child.left.text == "9,636 pt" end, "points")
    assert(view.cells[1].child.right.text == "8 话")
    assert(not view.nav and view.back and not view.chip_rows and #view.filters == 6 and view.filters[1].emphasis)
    assert(view.filters[3].text == "全部类型" and view.filters[5].text == "全部译文")
    h.ctl{op = "clear_log"}
    h.tap(view.cells[1], "hold")
    assert(#h.log() == 0)
    h.ctl{op = "delay", prefix = "/api/novel/hameln/100", seconds = 0.4}
    h.pick("下载", "hold")
    assert(h.screens.download_request, "hold_release cancelled download")
    h.wait(function() return h.top().title == "下载范围 · 测试网络小说" end, "web download ranges")
    assert(#h.log() == 1 and h.log()[1].path == "/api/novel/hameln/100")
    h.pick("本卷"); assert(h.top().text:find("将下载")); h.confirm(false)
    h.tap(view.cells[1], "hold"); h.pick("下载")
    assert(h.page("下载范围 · 测试网络小说") and #h.log() == 1); h.top():close()
    print("PASS search: hold and release fetch only on demand and reuse the cached range picker")
    h.choose(view, "sort", "点击")
    view = h.page("测试")
    h.choose(view, "scope", "文库")
    view = h.page("测试")
    assert(view.__kovelia_grid and #view.cells == 8 and view.cells[1].child.caption and not view.cells[1].child.progress)
    h.tap(view.cells[1], "hold"); h.pick("下载")
    h.wait(function() return h.top().title == "选择卷 · 测试文库" end, "wenku download volumes")
    h.pick("第 1 卷"); assert(h.top().ok_text == "下载" and h.top().text:find("测试文库")); h.confirm(false)
    h.plugin:onNetworkDisconnected()
    h.tap(view.cells[1], "hold")
    for _, row in ipairs(h.top().rows) do assert(row.text ~= "下载") end
    h.top():close(); h.plugin:onNetworkConnected()
    print("PASS search: long press shows volume confirmation online and hides download offline")
    h.choose(view, "level", "轻小说")
    view = h.page("测试")
    assert(view.filters[2].text == "轻小说")
    local prefs = app:uiPref("search_filters")
    assert(prefs.web.sort == 1 and prefs.wenku.level == 1)
    view:close()
    assert(h.top() == root)
    h.ctl{op = "delay", prefix = "/api/novel", seconds = 0.3}
    h.tap(root.action_buttons.search)
    h.submit("测试")
    view = h.top()
    assert(view.loading and #view.books == 1, "cached page must paint before the network refresh")
    local header = view.title_widget
    view = h.page("测试")
    assert(view.title_widget == header, "background refresh replaced the header")
    assert(view.filters[6].text == "点击" and view.filters[4].text == "一般向")
    h.choose(view, "scope", "文库")
    view = h.page("测试")
    assert(view.filters[2].text == "轻小说")
    h.choose(view, "level", "R18女性向")
    assert(h.top().text == require("kovelia.domain.novelia_meta").filters.wenku.guest_note)
    h.manager:close(h.top())
    h.choose(view, "scope", "网络小说")
    view = h.page("测试")
    print("PASS search: per-scope filters persisted across reopen, web cards and wenku grid")

    h.ctl{op = "delay", prefix = "/api/novel", seconds = 0.3}
    h.tap(view.title_button)
    h.submit("被替代的关键词")
    h.tap(view.title_button)
    h.submit("测试")
    view = h.page("测试")
    assert(#view.books == 1 and view.books[1].title_zh == "测试网络小说")
    local previous = view.books[1]
    h.ctl{op = "status", prefix = "/api/novel", status = 500}
    h.tap(view.title_button)
    h.submit("失败")
    view = h.page("失败")
    assert(view.books[1] == previous and view.notice.text == Messages.text("SERVER_ERROR"))
    h.tap(view.title_button)
    h.submit("没有此书")
    view = h.page("没有此书")
    assert(#view.books == 0 and view.empty_title == "无匹配结果" and not view.notice)
    view:close()
    h.ctl{op = "status", prefix = "/api/novel", status = 500}
    h.tap(root.action_buttons.search)
    h.submit("网络小说")
    view = h.page("网络小说")
    assert(#view.books == 0 and view.notice.callback and view.empty_text == Messages.text("SERVER_ERROR"))
    view.notice.callback()
    h.page("网络小说")
    assert(#view.books == 1 and not view.notice)
    h.plugin:onNetworkDisconnected()
    h.tap(view.title_button)
    h.submit("未缓存")
    view = h.page("未缓存")
    assert(#view.books == 1 and view.notice.text:find("离线", 1, true))
    h.plugin:onNetworkConnected()
    local function search(term)
        h.tap(view.title_button); h.submit(term)
        local page = h.page(term)
        -- The scenarios below count requests: let the cards get their points first.
        local t = require("socket").gettime() + 0.3
        h.wait(function() return require("socket").gettime() > t and app.points:inFlight() == 0 end, "points of the list")
        return page
    end
    local function menuRefresh(initial, latest)
        local id = "menu" .. latest
        local ref = require("kovelia.domain.identity").book("web", "hameln", id)
        local function serial(n) h.ctl{op = "serial", key = "hameln/" .. id, title = id, count = n} end
        serial(initial); search(id)
        serial(10); h.call(function(cb) app.catalog:freshDetail(ref, cb) end)
        serial(latest); h.ctl{op = "clear_log"}
        h.ctl{op = "delay", prefix = "/api/novel", seconds = 0.4}
        h.tap(view.title_button); h.submit(id)
        assert(view.loading and view.books[1].total == initial, "missing cached list")
        h.tap(view.cells[1], "hold")
        h.wait(function() return not view.loading end, "list under menu")
        assert(view.books[1].total == latest and #h.log() == 1, "menu fetched detail")
        h.pick("下载")
        h.wait(function() return h.top() ~= view end, "updated menu picker")
        assert(#h.log() == 2 and h.log()[2].path == "/api/novel/hameln/" .. id, "menu reused earlier catalog")
        h.pick("自己选")
        assert(#h.top().rows == latest and h.top().rows[latest].title == "话" .. latest, "manual range omitted latest chapter")
        h.top():close()
        print("PASS search: list " .. initial .. ", detail 10, menu sees " .. latest .. " after one refresh")
    end
    menuRefresh(12, 13); menuRefresh(10, 12)
    local function overlappingDownloads()
        local path = "/api/novel/hameln/twice"
        h.ctl{op = "serial", key = "hameln/twice", title = "连续下载", count = 10}
        search("连续下载")
        local ref = view.books[1].ref
        h.call(function(cb) app.catalog:freshDetail(ref, cb) end)
        h.ctl{op = "serial", key = "hameln/twice", title = "连续下载", count = 12}
        search("连续下载"); h.ctl{op = "clear_log"}
        h.ctl{op = "delay", prefix = path, seconds = 0.4, times = 2}
        for i = 1, 2 do
            h.tap(view.cells[1], "hold"); h.pick("下载")
            h.wait(function() return #h.log() == i end, "download in flight")
        end
        h.ctl{op = "status", prefix = path, status = 500}
        h.wait(function() return h.top() ~= view end, "second download response")
        assert(h.top().notice.text == "目录未能更新，当前显示已缓存的 12 话", "older download catalog resurrected")
        h.pick("自己选"); assert(#h.top().rows == 12); h.top():close()
        assert(h.top() == view, "duplicate download picker")
        print("PASS search: overlapping downloads keep the first successful 12 after the second fails")
    end
    overlappingDownloads()
    for i = 1, 11 do h.ctl{op = "serial", key = "hameln/pick" .. i, title = "并发" .. i, count = 2} end
    h.ctl{op = "serial", key = "hameln/pick9", title = "并发9", count = 1}
    local ninth = require("kovelia.domain.identity").book("web", "hameln", "pick9")
    h.call(function(cb) app.catalog:freshDetail(ninth, cb) end)
    h.ctl{op = "serial", key = "hameln/pick9", title = "并发9", count = 2}
    view = search("并发")
    local function choose(i)
        h.tap(view.cells[i], "hold"); h.pick("下载")
    end
    local function delay(i)
        h.ctl{op = "delay", prefix = "/api/novel/hameln/pick" .. i, seconds = 0.35}
        choose(i)
    end
    local function arrived(i)
        local ref = view.books[i].ref
        return function() return app.catalog:cachedDetail(ref) end
    end
    h.ctl{op = "clear_log"}; choose(9)
    h.wait(function() return h.top() ~= view end, "updated search range")
    assert(#h.log() == 1 and app.catalog:cachedDetail(view.books[9].ref).toc.chapters[2].id == "2")
    h.page("下载范围 · 并发9"):close()
    delay(1); choose(2)
    h.wait(function() return h.top() ~= view end, "latest selection")
    assert(h.top().title == "下载范围 · 并发2", "late detail took ownership")
    h.pick("本卷"); assert(h.top().text:find("并发2")); h.confirm(true)
    local jobs = app:account():listJobs()
    assert(#jobs == 1 and jobs[1].book_key == view.books[2].ref.key, "wrong work queued")
    h.wait(function() return h.top() == view and app:account():getJob(jobs[1].job_id).state == "done" end, "download")
    assert(app:clearStorage("page_cache"))
    h.call(function(done) app.catalog:freshDetail(view.books[8].ref, done) end)
    delay(1); choose(8)
    h.page("下载范围 · 并发8"):close()
    h.wait(arrived(1), "superseded detail")
    assert(h.top() == view, "cache hit failed to supersede pending download")
    local function covered(action)
        local a, b = view.books[1].ref, view.books[8].ref
        assert(app:account():invalidateCache{book_key = a.key})
        delay(1)
        local got_a = arrived(1)
        assert(not got_a() and app.catalog:cachedDetail(b), "ownership fixtures")
        if action == "swipe" then
            h.manager:sendEvent(require("ui/event"):new("Gesture", {ges = "swipe", direction = "north",
                time = require("ui/time").now(), pos = require("ui/geometry"):new{x = 250, y = 350, w = 0, h = 0}}))
        elseif action == "key" then
            h.manager:sendEvent(require("ui/event"):new("KeyPress", require("device/key"):new("K", {})))
        elseif action == "menu" then
            h.tap(view.cells[8], "hold"); h.page("并发8"):close()
        elseif action == "reader" then
            local pub = assert(app:account():listPublications(b.key)[1])
            local ReaderUI = require("apps/reader/readerui")
            ReaderUI:showReader(pub.path)
            h.wait(function() return ReaderUI.instance and h.plugin.port().ready end, "B over search")
            assert(h.plugin.port().publication.book_key == b.key)
            ReaderUI.instance:onClose()
        else
            h.tap(view.cells[8]); local detail = h.page("作品详情")
            if action == "toc" then
                h.tap(detail.buttons.toc); local toc = h.page("目录")
                h.tap(toc.toolbar_buttons.download); h.pick("全部未读"); assert(h.top().text:find("并发8")); h.confirm(false); toc:close()
            else
                h.tap(detail.buttons.download); h.page("下载范围 · 并发8")
                if action == "confirm" then h.pick("本卷"); h.confirm(true) else h.top():close() end
            end
            detail:close()
        end
        h.wait(got_a, "late detail after " .. action)
        if action == "confirm" then
            h.wait(function()
                local job = app:account():listJobs(b.key)[1]
                return job and job.state == "done" and h.top() == view
            end, "B download")
            assert(#app:account():listJobs() == 2 and #app:account():listJobs(b.key) == 1, "wrong B job")
        end
        if action == "reader" then h.wait(function() return h.top() == view end, "reader notifications dismissed") end
        assert(h.top() == view and #app:account():listJobs(a.key) == 0, "download resurfaced after " .. action)
    end
    for _, action in ipairs({"swipe", "key", "detail", "toc", "menu", "confirm", "reader"}) do covered(action) end
    print("PASS download ownership: swipe, key, cached detail, TOC, cancelled menu, B-only enqueue and reader return")
    delay(3); h.tap(view.next_button); h.tap(view.prev_button)
    h.wait(arrived(3), "page turn")
    assert(view.page == 1 and h.top() == view, "returned to stale download")
    delay(4); h.choose(view, "sort", "更新"); h.page("并发")
    assert(h.top() == view, "filter reused stale download")
    delay(5); search("并发1")
    assert(h.top() == view, "query reused stale download")
    search("并发"); delay(6); local done = arrived(6); view:close()
    h.wait(done, "closed view"); assert(h.top() == root)
    h.tap(root.action_buttons.search); h.submit("并发"); view = h.page("并发")
    assert(app:account():invalidateCache{book_key = view.books[1].ref.key})
    delay(1); done = arrived(1)
    h.tap(view.cells[8]); h.tap(h.page("作品详情").primary)
    local reader = h.reader()
    assert(h.plugin.port().publication.book_key == view.books[8].ref.key and view.closed)
    reader:onClose(); h.wait(done, "late detail after B reading")
    h.plugin:onKoveliaOpen()
    h.wait(function() return h.top() == h.screens.root and not h.top().loading end, "return from B reading")
    assert(#app:account():listJobs(view.books[1].ref.key) == 0)
    for _, user in ipairs({"alice", "bob", "logout"}) do
        h.tap(h.screens.root.action_buttons.search); h.submit("并发"); view = h.page("并发")
        delay(7)
        if user == "logout" then app.session:logout()
        else h.call(function(cb) app.session:login(user, user == "alice" and "pw-a" or "pw-b", cb) end) end
        h.wait(function() return view.closed and h.top() == h.screens.root and not h.top().loading end, "account changed")
    end
    print("PASS download ownership: latest job, cache hit, return, filter, query, close, account switch and logout")
    print("PASS search: 500 and offline retain results; empty results, first failure and retry are distinct")
end)
