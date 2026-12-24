-- Native detail geometry, gestures, source capabilities and the handoff to real ReaderUI.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local app, screens = h.app, h.screens
    local K = require("kovelia.core.ui.kit")
    local Identity = require("kovelia.domain.identity")
    local web = Identity.book("web", "hameln", "100")
    local long = Identity.book("web", "syosetu", "n200")
    local wenku = Identity.book("wenku", nil, "64a0000000000000000000a1")
    local function geometry(view, height)
        local boxes = {}
        for _, row in ipairs(view.layout) do
            for _, button in ipairs(row) do
                local d = button.dimen
                assert(d.h >= K.px(button == view.primary and 52 or 44) and d.w >= K.px(44), "undersized " .. tostring(button.text))
                assert(d.x >= 0 and d.y >= 0 and d.x + d.w <= view.width and d.y + d.h <= height, "overflow " .. tostring(button.text))
                for _, b in ipairs(boxes) do
                    assert(d.x >= b.x + b.w or b.x >= d.x + d.w or d.y >= b.y + b.h or b.y >= d.y + d.h, "overlap")
                end
                boxes[#boxes + 1] = d
            end
        end
    end
    -- The list behind looks up the points of its cards; these scenarios count requests.
    local function quiet()
        local t = require("socket").gettime() + 0.3
        h.wait(function() return require("socket").gettime() > t and app.points:inFlight() == 0 end, "points of the list")
    end
    h.page("发现"); quiet()
    local function changedCount(count)
        local id = "changed" .. count
        local ref = Identity.book("web", "hameln", id)
        local function serial(n) h.ctl{op = "serial", key = "hameln/" .. id, count = n, title = id} end
        serial(10)
        h.call(function(cb) app.catalog:freshDetail(ref, cb) end)
        serial(12)
        local function list(opts) return h.call(function(cb) app.catalog:webList({query = id}, cb, opts) end).items[1] end
        local item = list()
        assert(item.total == 12 and app.catalog:needsRefresh(app.catalog:cachedDetail(ref)), "new list was ignored")
        assert(app.history:markSeen(ref.key, 12))
        serial(count)
        h.ctl{op = "clear_log"}
        local function open()
            screens:openDetail(ref, item)
            return h.page("作品详情")
        end
        h.ctl{op = "status", status = 500, prefix = "/api/novel/hameln/" .. id}
        local failed = open()
        assert(failed.total == 10 and failed.preview[1] and failed.notice.text == "目录未能更新，当前显示已缓存的 10 话",
            "refresh lost readable cache")
        h.tap(failed.buttons.download); h.pick("自己选")
        assert(#h.top().rows == 10, "fallback range")
        h.top():close(); failed:close()
        assert(#h.log() == 1 and app:account():getSeen(ref.key) == 12, "failed refresh changed baseline")
        h.ctl{op = "clear_log"}
        for _ = 1, 2 do
            local detail = open()
            assert(detail.total == count and not detail.snapshot.error and not detail.notice, "site deletion rejected")
            assert(app:account():getSeen(ref.key) == count, "site baseline")
            h.tap(detail.buttons.toc); local toc = h.page("目录")
            assert(#toc.book.toc.chapters == count); toc:close()
            if count > 0 then
                h.tap(detail.buttons.download); h.pick("本卷")
                assert(h.top().text:find("将下载 " .. count .. " 话"), "deleted chapters in range"); h.confirm(false)
            end
            detail:close()
            item = list({cache_only = true})
            assert(#h.log() == 1, "confirmed count refreshed again")
        end
        print("PASS catalog: 500 fallback with ten downloadable chapters, list 12 to site " .. count .. ", two opens one request")
    end
    changedCount(10); changedCount(0)
    local function overlappingRefresh()
        local ref = Identity.book("web", "hameln", "overlap")
        local store, path = app:account(), "/api/novel/hameln/overlap"
        h.ctl{op = "serial", key = "hameln/overlap", title = "交错", count = 10}
        h.call(function(cb) app.catalog:freshDetail(ref, cb) end)
        assert(app.sync:recordReading(ref, "10", {}, "交错", {intent = false}))
        h.ctl{op = "serial", key = "hameln/overlap", title = "交错", count = 12}
        h.call(function(cb) app.catalog:webList({query = "交错"}, cb) end)
        h.ctl{op = "clear_log"}
        h.ctl{op = "delay", prefix = path, seconds = 0.4, times = 2}
        local detail = screens:openDetail(ref)
        h.wait(function() return #h.log() == 1 end, "first detail in flight")
        h.tap(detail.action_buttons.refresh)
        h.wait(function() return #h.log() == 2 end, "second detail in flight")
        h.ctl{op = "status", prefix = path, status = 500}
        h.page("作品详情")
        assert(detail.total == 12 and detail.notice.text == "目录未能更新，当前显示已缓存的 12 话", "older detail resurrected")
        assert(#app.catalog:cachedDetail(ref).toc.chapters == 12 and store:getSeen(ref.key) == 12, "overlapping seen count")
        assert(require("kovelia.domain.toc").ordinalOf(store:getTocState(ref.key), "12") == 12, "overlapping volume state")
        h.tap(detail.buttons.download); h.pick("全部未读")
        assert(h.top().text:find("将下载 2 话"), "overlapping unread range"); h.confirm(false); detail:close()
        print("PASS catalog: overlapping 12 then 500 keeps detail, grouping and seen at 12, two unread")
        h.ctl{op = "clear_log"}
        h.ctl{op = "delay", prefix = "/api/novel", seconds = 0.4}
        h.ctl{op = "status", prefix = "/api/novel", status = 500}
        local value, failure
        app.catalog:webList({query = "交错"}, function(page, err) value, failure = page, err end)
        h.wait(function() return #h.log() == 1 end, "list in flight")
        assert(app:clearStorage("page_cache"))
        h.wait(function() return value or failure end, "failed list")
        assert(not value and failure.code == "SERVER_ERROR" and not app.catalog.totals[ref.key], "cleared list resurrected")
        assert(not store:getCache(app.catalog.cacheKey("web_list", {query = "交错"})))
        print("PASS catalog: clear during list refresh followed by 500 leaves no cache or observation")
    end
    overlappingRefresh()
    h.tap(screens.root.cells[1])
    local view = h.page("作品详情")
    geometry(view, view.height)
    assert(not view.dithered and not view.buttons.comments.subtitle)
    h.tap(view.buttons.favorite); assert(h.top().ok_text == "登录" and h.top().text:find("需要先登录", 1, true)); h.confirm(false)
    assert(view.primary.label_widget.fgcolor == K.WHITE and view.preview[1].ordinal == view.total and view.preview[2].ordinal == view.total - 1)
    assert(app:account():getSeen(web.key) == 8)
    for _, req in ipairs(h.log()) do assert(not req.path:find("comment")) end
    h.tap(view.buttons.comments)
    h.page("评论"):close()
    assert(view.buttons.comments.subtitle == "13 条")
    h.manager:forceRePaint()
    h.tap(view.action_buttons.more); h.pick("作品简介")
    assert(h.top().text == "　　简介")
    h.manager:close(h.top())
    view:close()
    h.tap(screens.root.nav_buttons[3])
    h.pick("未登录"); h.login()
    local store = app:account()
    assert(app.sync:recordReading(long, "a25", {}, "第二部", {intent = false}))
    h.ctl{op = "set_history", user = "alice", key = "syosetu/n200", chapter = "a26"}
    screens:openDetail(long)
    view = h.page("作品详情")
    assert(view.conflict_button and view.preview[2].ordinal == 25 and store:getSeen(long.key) == 80)
    geometry(view, view.height)
    -- Paint the actual body at three decreasing viewport budgets, retaining native pixel rounding.
    for _, n in ipairs({640, 520, 465}) do
        local height = K.px(n)
        view._body_h = height
        view._viewport.dimen.h = height
        view:refreshBody(); h.manager:forceRePaint()
        local shown = {}
        for _, row in ipairs(view.preview) do shown[row.ordinal] = true end
        assert(#view.preview >= 1 and shown[25], "current chapter at " .. n)
        geometry(view, view._top_h + height)
    end
    view:refresh(); h.manager:forceRePaint()
    h.tap(view.primary)
    assert(h.top().title:find("第 26 话", 1, true)); h.top():close()
    view:close()
    print(string.format("PASS detail: %dx%d real hot zones, three degradation levels, follow_seen and cache-only comment counts",
        h.screen:getWidth(), h.screen:getHeight()))

    -- Read on the site, never on this device: go on from there and leave the site's record alone.
    local elsewhere = Identity.book("web", "hameln", "elsewhere")
    h.ctl{op = "serial", key = "hameln/elsewhere", count = 9, title = "网站读过"}
    h.ctl{op = "set_history", user = "alice", key = "hameln/elsewhere", chapter = "6"}
    screens:openDetail(elsewhere)
    view = h.page("作品详情")
    local at = view.book.toc.chapters[view.current or 1]
    assert(at.id == "6" and view.primary.text == "继续读第 6 话", view.primary.text)
    assert(view.primary.subtext:find("网站记录", 1, true) and view.ratio == 6 / 9, view.primary.subtext)
    geometry(view, view.height)
    h.tap(view.buttons.toc); assert(h.page("目录").snapshot.current == 6); h.top():close()
    h.plugin:onNetworkDisconnected(); view:onNetworkDisconnected(); h.manager:forceRePaint()
    h.plugin:onNetworkConnected(); view:onNetworkConnected(); h.manager:forceRePaint()
    h.tap(view.primary)
    local there = h.reader()
    h.wait(function() local p = store:getProgress(elsewhere.key); return p and p.chapter_id == "6" end, "chapter recorded")
    h.wait(function() return not store:getIntent("progress", elsewhere.key) or store:getIntent("progress", elsewhere.key).state == "done" end, "sent")
    assert(h.site("alice").history["hameln/elsewhere"] == "6", "the site's record moved")
    there:onClose()
    print("PASS detail: a work read on the site continues there")

    assert(app.sync:recordReading(web, "2", {}, "测试网络小说", {intent = false}))
    h.ctl{op = "set_history", user = "alice", key = "hameln/100", chapter = "3"}
    app.source.caps.favorite_write = "unverified"
    view = screens:openDetail(web)
    h.wait(function() return h.top() == view and not view.loading end, "detail after reading")
    assert(not view.buttons.favorite.callback)
    app.source.caps.favorite_write = "verified"
    h.ctl{op = "clear_log"}
    h.tap(view.action_buttons.refresh); h.page("作品详情")
    assert(#h.log() > 0 and view.buttons.favorite.callback)
    h.tap(view.buttons.favorite)
    h.wait(function() return h.top().title == "收藏夹" end, "folders")
    h.pick("收藏夹B")
    h.wait(function() return view.buttons.favorite.subtitle == "收藏夹B" end, "favorite committed")
    h.tap(view.buttons.favorite); h.pick("默认收藏夹")
    h.wait(function() return view.buttons.favorite.subtitle == "默认收藏夹" end, "favorite moved")
    h.tap(view.buttons.favorite); h.pick("取消收藏")
    h.wait(function() return view.buttons.favorite.text == "收藏" and not view.buttons.favorite.subtitle end, "favorite removed")
    h.tap(view.action_buttons.more); h.pick("语言与译源"); h.pick("阅读语言"); h.pick("中文 + 日文对照")
    assert(app:languageSettings().mode == "zh_ja" and view.primary.subtext:find("中文 + 日文", 1, true))
    h.tap(view.action_buttons.more); h.pick("缓存信息")
    assert(h.top().rows[2].text == "离线可读 0 话"); h.top():close()
    local job = assert(app.download:enqueue(view.book, {kind = "range", chapter_ids = {"1"}}))
    h.wait(function() return store:getJob(job.job_id).state == "done" end, "downloaded")
    assert(view.buttons.download.subtitle == "已下 1 话")
    h.ctl{op = "clear_log"}
    h.tap(view.action_buttons.more); h.pick("更新已下载内容")
    h.wait(function() return store:getJob(job.job_id).state == "done" and h.top() == view end, "forced update")
    local fetched = false
    for _, req in ipairs(h.log()) do if req.path:find("chapter/1") then fetched = true end end
    assert(fetched)
    h.tap(view.conflict_button); h.pick("改用网站进度")
    h.reader():onClose()
    assert(not app.sync:conflict(web))
    view = screens:openDetail(web); h.wait(function() return h.top() == view and not view.loading end, "detail after reader")
    h.tap(view.preview[1])
    local reader = h.reader()
    assert(h.plugin.port():position().chapter_id == tostring(view.preview[1].ordinal))
    reader:onClose()
    print("PASS detail: favorite permissions and folder, forced update, language, conflict choice and native chapter handoff")

    h.ctl{op = "delay", prefix = "/img/i10", seconds = 0.4}
    view = screens:openDetail(wenku); h.wait(function() return not view.loading end, "wenku detail")
    local cover = view.cover_slot
    assert(not view.dithered and #view.preview == 2)
    h.wait(function() return cover.has_real_cover end, "wenku cover")
    assert(view.cover_slot == cover and cover.has_real_cover and not view.dithered and cover.dimen.h == K.px(148))
    geometry(view, view.height)
    h.tap(view.action_buttons.more); h.pick("语言与译源"); h.pick("优先译源")
    local sources = h.page("优先译源")
    for _, row in ipairs(sources.rows) do assert(row.text ~= "百度") end
    h.pick("GPT"); assert(sources.caption == "Sakura › 有道")
    h.pick("恢复默认（Sakura › GPT › 有道）"); assert(sources.caption == "Sakura › GPT › 有道")
    sources:close(); h.manager:forceRePaint()
    h.tap(view.preview[2], "hold"); h.confirm(true)
    h.wait(function() return view.downloaded[2] and h.top() == view end, "volume downloaded")
    local function volumeJob()
        local found
        for _, row in ipairs(store:listJobs()) do
            if row.book_key == wenku.key then
                assert(not found, "duplicate wenku job")
                found = row
            end
        end
        return assert(found)
    end
    local first = volumeJob()
    for _ = 1, 2 do
        h.ctl{op = "clear_log"}
        h.tap(view.action_buttons.more); h.pick("更新已下载内容")
        h.wait(function() return h.top() == view and volumeJob().state == "done" end, "wenku update")
        local updated = volumeJob()
        assert(updated.job_id == first.job_id and updated.spec.refresh and updated.spec.family_key == "第二卷.txt")
        local requests = 0
        for _, req in ipairs(h.log()) do if req.path:find("/files%-temp/wenku/") then requests = requests + 1 end end
        assert(requests == 1)
    end
    print("PASS detail: native wenku download and two forced updates keep one volume job")
    h.tap(view.preview[2], "hold"); h.confirm(true)
    assert(not view.downloaded[2])
    h.tap(view.preview[1]); h.reader()
    assert(h.plugin.port().publication.family_key == "第一卷.epub")
    print("PASS detail: asynchronous cover slot and native wenku volume")
    require("apps/reader/readerui").instance:onClose()

    assert(app.session:logout())
    assert(app:setUiPref("prefetch_count", 0))
    assert(app:setLanguageSettings{mode = "zh", translators = {"sakura"}})
    assert(app.sync:recordReading(web, "untranslated", {}, "测试网络小说", {intent = false}))
    local function missing()
        h.wait(function() return h.top().title == "本话没有所选译源的译文" or h.top().text end, "missing translation choices")
        local menu = h.page("本话没有所选译源的译文")
        assert(not menu.dithered)
        for _, entry in ipairs(menu._entry_of) do assert(entry.widget.dimen.h >= K.px(44)) end
    end
    view = screens:openDetail(web)
    h.wait(function() return h.top() == view and not view.loading end, "guest detail")
    h.tap(view.primary); missing(); h.pick("取消")
    assert(h.top() == view and not require("apps/reader/readerui").instance)
    view:close()
    view = screens:openShelf("reading"); h.page("书架")
    h.tap(view.lead_button); missing(); h.pick("读日文原文")
    reader = h.reader()
    local port = h.plugin.port()
    assert(port:position().chapter_id == "untranslated" and port.publication.profile_key == require("kovelia.domain.language").original("web").key)
    assert(#reader.document:findAllText("原文だけ", false, 0, 10, false) > 0)
    assert(app:languageSettings().mode == "zh" and table.concat(app:languageSettings().translators, ",") == "sakura")
    reader:onClose()
    print("PASS detail and shelf: cancel or open untranslated in Japanese once without changing preferences")

    local function partialRow()
        local toc = screens:openToc(web, assert(app.catalog:cachedDetail(web)))
        h.wait(function() return h.top() == toc and not toc.loading end, "partial chapter row")
        local index = toc.positions[7]
        assert(toc.book.toc.chapters[7].id == "partial")
        toc:goToIndex(index); h.manager:forceRePaint()
        return toc._entry_of[index].widget
    end
    h.tap(partialRow()); missing(); h.pick("改用 GPT")
    reader = h.reader()
    assert(port:position().chapter_id == "partial" and app:languageSettings().translators[1] == "gpt")
    assert(#reader.document:findAllText("第一段", false, 0, 10, false) > 0)
    reader:onClose()
    partialRow()
    local marks = table.concat(h.top().snapshot.translators_by_chapter.partial, ",")
    assert(marks:find("gpt") and not marks:find("youdao"), "partial translators: " .. marks)
    print("PASS TOC: retry the same chapter under GPT and record only renderable translators: " .. marks)
end)
