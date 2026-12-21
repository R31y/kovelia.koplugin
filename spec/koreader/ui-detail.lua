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
    h.tap(screens.root.cells[1])
    local view = h.page("作品详情")
    geometry(view, view.height)
    assert(not view.dithered and not view.buttons.favorite.callback and not view.buttons.comments.subtitle)
    assert(view.primary.label_widget.fgcolor == K.WHITE and view.preview[1].ordinal == 1)
    assert(app:account():getSeen(web.key) == 8)
    for _, req in ipairs(h.log()) do assert(not req.path:find("comment")) end
    h.tap(view.buttons.comments)
    h.page("作品评论"):close()
    assert(view.buttons.comments.subtitle == "13 条")
    h.manager:forceRePaint()
    h.tap(view.intro)
    assert(h.top().text == "简介")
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
    for i, n in ipairs({514, 490, 465}) do
        local height = K.px(n)
        view._body_h = height
        view._viewport.dimen.h = height
        view:refreshBody(); h.manager:forceRePaint()
        assert(#view.preview == 1 and view.preview[1].ordinal == 25, "one current chapter at " .. n)
        assert(view.show_original == (i == 1) and view.compact_stats == (i == 3), "degradation " .. n)
        geometry(view, view._top_h + height)
    end
    view:refresh(); h.manager:forceRePaint()
    h.tap(view.primary)
    assert(h.top().title:find("第 26 话", 1, true)); h.top():close()
    view:close()
    print(string.format("PASS detail: %dx%d real hot zones, three degradation levels, follow_seen and cache-only comment counts",
        h.screen:getWidth(), h.screen:getHeight()))

    assert(app.sync:recordReading(web, "2", {}, "测试网络小说", {intent = false}))
    h.ctl{op = "set_history", user = "alice", key = "hameln/100", chapter = "3"}
    app.source.caps.favorite_write = "unverified"
    screens:openDetail(web)
    view = h.page("作品详情")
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
    assert(app:languageSettings().mode == "zh_ja" and view.primary.text:find("中文 + 日文", 1, true))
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
end)
