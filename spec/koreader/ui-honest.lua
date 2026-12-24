-- What a button or a notice says must be what happens: volume order, works without a translation, the
-- language of the open file, notices that really reach the screen, and long downloads.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local Identity = require("kovelia.domain.identity")
    local Language = require("kovelia.domain.language")
    local screens, app = h.screens, h.app
    local original = Language.original("web").key
    assert(app:setUiPref("prefetch_count", 0))
    local function port() return h.plugin.port() end
    local function current() return require("apps/reader/readerui").instance end
    local function controller() return current().kovelia:controller() end
    local function notice(text, label)
        h.wait(function()
            for _, w in ipairs(h.manager._window_stack) do
                if tostring(w.widget.text):find(text, 1, true) then h.manager:close(w.widget); return true end
            end
        end, label)
    end
    local function at(chapter)
        return function() local p = port(); return p.ready and p:position() and p:position().chapter_id == chapter end
    end
    local function detail(ref)
        local view = screens:openDetail(ref)
        h.wait(function() return h.top() == view and not view.loading end, "detail")
        return view
    end
    local function checked()
        local modes, first = controller():languageItems()
        local out = {}
        for _, list in ipairs({modes, first}) do
            for _, item in ipairs(list) do if item.checked_func() then out[#out + 1] = item.text end end
        end
        return table.concat(out, ",")
    end

    h.ctl{op = "serial", key = "hameln/raw", count = 2, title = "没有译文", untranslated = true}
    local raw = Identity.book("web", "hameln", "raw")
    local view = detail(raw)
    assert(view.primary.text == "读日文原文" and view.primary.subtext == "还没有中文译文", view.primary.text)
    h.tap(view.primary)
    h.reader(); h.wait(at("1"), "original opened")
    assert(port().publication.profile_key == original and app:languageSettings().mode == "zh")
    assert(checked() == "日文原文", checked())
    controller():step(1)
    h.wait(at("2"), "next chapter stays in the original")
    assert(port().publication.profile_key == original)
    local filter = "notification_sources_to_show_mask"
    G_reader_settings:delSetting(filter)
    controller():step(1); notice("已经是最后一话", "last chapter notice under the default filter")
    G_reader_settings:saveSetting(filter, 0)
    controller():step(1); notice("已经是最后一话", "last chapter notice with every source filtered")
    G_reader_settings:delSetting(filter)
    print("PASS honest: untranslated work opens, continues and is marked as the original; notices reach the screen")

    -- The same through a page turn, and enough reading for a position.
    current().rolling:onGotoPage(current().document:getPageCount())
    current().rolling:onGotoViewRel(1); notice("已经是最后一话", "page turn past the last chapter")
    current():onClose()
    -- CoverBrowser's own message about a new cache database, once per profile.
    if tostring(h.top().text):find("数据库", 1, true) then h.manager:close(h.top()) end
    view = screens:openShelf("reading"); h.page("书架")
    assert(view.lead.subtitle:find("日文原文", 1, true), view.lead.subtitle)
    h.tap(view.lead_button)
    h.reader(); h.wait(at("2"), "resume in the original")
    assert(port().publication.profile_key == original)
    current():onClose()
    print("PASS honest: the shelf names and reopens the language last read")

    h.ctl{op = "serial", key = "hameln/broken", count = 2, title = "打不开"}
    view = detail(Identity.book("web", "hameln", "broken"))
    assert(view.primary.text == "从第 1 话开始读" and view.primary.subtext:find("^中文"), view.primary.text)
    h.tap(view.primary); h.reader(); h.wait(at("1"), "translated chapter")
    h.ctl{op = "status", prefix = "/api/novel/hameln/broken/chapter/2", status = 500, times = 9}
    local reader = current()
    local Notification, before = require("ui/widget/notification"), {}
    for _, w in ipairs(h.manager._window_stack) do before[w.widget] = true end
    controller():step(1)
    h.wait(function() return not controller():_busy() end, "failed chapter")
    local told
    for _, w in ipairs(h.manager._window_stack) do if not before[w.widget] and getmetatable(w.widget) == Notification and w.widget.text == "网站暂时无法使用" then told = w.widget end end
    assert(told, "a failed chapter says so"); h.manager:close(told)
    assert(current() == reader and port():position().chapter_id == "1")
    reader:onClose()

    local wenku = Identity.book("wenku", nil, "64a0000000000000000000a1")
    view = detail(wenku)
    assert(view.book.detail.volumes[1].volume_id == "第一卷.epub" and view.primary.text == "开始读 第 1 卷" and view.primary.subtext == "中文", view.primary.text)
    h.ctl{op = "slow_transfer", prefix = "/files-temp/wenku/"}
    h.tap(view.primary)
    h.wait(function() return tostring(h.top().text):find("正在下载 第 1 卷", 1, true) end, "download window")
    h.tap(h.top().movable or h.top()[1])
    h.wait(function() return h.top() == view end, "cancelled")
    h.ctl{op = "slow_transfer", prefix = "/nothing"}
    h.wait(function() return app.bus:inFlightCount() == 0 end, "transfer stopped")
    assert(not current() and #app:account():listPublications(wenku.key) == 0, "a cancelled download left a file")
    h.tap(view.primary)
    h.reader()
    assert(port().publication.family_key == "第一卷.epub" and port().publication.title:find("第 1 卷", 1, true), port().publication.title)
    -- Works read within the same second have no order.
    h.wait(function() return app.clock() > app:account():getProgress(raw.key).updated_at end, "next second")
    current().rolling:onGotoPage(2); current():onClose()
    view = screens:openShelf("reading"); h.page("书架")
    assert(view.lead.subtitle:find("第 1 卷 · 共 2 卷", 1, true), view.lead.subtitle)
    -- Half of the first of two volumes at most: opening a volume does not count it as read.
    local percent = app:account():getProgress(wenku.key).position.percent
    assert(percent > 0 and percent <= 1 and math.abs(view.lead.book.ratio - percent / 2) < 1e-9, tostring(view.lead.book.ratio))
    print("PASS honest: wenku opens the first volume by number, names it everywhere, and a slow download can be cancelled")

    -- A volume that the chosen language does not have cannot be continued, and the button says so.
    local zh = app:languageSettings()
    assert(app:setLanguageSettings{mode = "ja", translators = zh.translators})
    view = detail(wenku)
    assert(view.current == 1 and not view.primary.enabled and view.primary.subtext and view.primary.subtext ~= "日文原文", view.primary.subtext)
    view:close()
    -- Without a network the file read last opens, in its own language; without that file nothing can.
    h.plugin:onNetworkDisconnected()
    view = detail(wenku); local last = app:account():getProgress(wenku.key).position.pub_id
    assert(view.primary.enabled and view.primary.subtext == "中文", view.primary.subtext)
    h.tap(view.primary); h.reader(); assert(port().publication.pub_id == last); current():onClose()
    local pub = app:account():getPublication(last); assert(os.rename(pub.path, pub.path .. ".away"))
    -- A new reader or file browser asks the host for the state of the network.
    h.plugin:onNetworkDisconnected()
    view = detail(wenku); assert(not view.primary.enabled and view.primary.subtext == "本机没有可以读的文件", view.primary.subtext)
    -- The same page, once the network is back.
    assert(app:setLanguageSettings(zh)); h.plugin:onNetworkDisconnected(); view:onNetworkDisconnected()
    h.wait(function() return not view.primary.enabled end, "still nothing to read")
    h.plugin:onNetworkConnected(); view:onNetworkConnected()
    h.wait(function() return view.primary.enabled and view.primary.subtext == "中文" end, "the page follows the network")
    assert(app:setLanguageSettings{mode = "ja", translators = zh.translators}); view:close()
    assert(os.rename(pub.path .. ".away", pub.path)); h.plugin:onNetworkConnected()

    -- Read in the original although a translation exists: shelf, button and the file opened agree.
    h.ctl{op = "serial", key = "hameln/both", count = 2, title = "两种"}
    local both = Identity.book("web", "hameln", "both")
    view = detail(both); h.tap(view.primary); h.reader(); h.wait(at("1"), "original")
    current().rolling:onGotoPage(2)
    h.wait(function() return app.clock() > app:account():getProgress(wenku.key).updated_at end, "next second"); current():onClose()
    assert(app:setLanguageSettings(zh))
    view = screens:openShelf("reading"); h.page("书架")
    assert(view.lead.book.ref.key == both.key and view.lead.subtitle:find("日文原文", 1, true), view.lead.subtitle)
    view = detail(both); assert(view.primary.subtext == "日文原文", view.primary.subtext)
    h.tap(view.primary); h.reader(); h.wait(at("1"), "same version")
    assert(port().publication.profile_key == original, "the button promised the original"); current():onClose()

    -- A detail cached before volumes were ordered.
    local key = app.catalog.cacheKey("wenku_detail", {novel_id = wenku.novel_id})
    local cache = assert(app:account():getCache(key)); local volumes = cache.value.volumes
    cache.value.volumes = {volumes[2], volumes[1]}
    for _, v in ipairs(volumes) do v.label = nil end
    assert(app:account():putCache(key, cache.kind, wenku.key, cache.value, app.clock()))
    h.ctl{op = "clear_log"}
    view = detail(wenku)
    assert(#h.log() == 0 and view.book.detail.volumes[1].volume_id == "第一卷.epub" and view.current == 1 and view.primary.text == "继续读 第 1 卷")
    print("PASS honest: language, button and file agree; an older cache is ordered too")
end)
