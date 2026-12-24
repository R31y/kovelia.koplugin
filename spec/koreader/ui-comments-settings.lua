-- Forum cursors, native login, persisted preferences, storage and real account outbox transitions.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local app, screens = h.app, h.screens
    local Identity = require("kovelia.domain.identity")
    local web = Identity.book("web", "hameln", "100")
    local other = Identity.book("web", "syosetu", "n200")
    h.ctl{op = "clear_log"}
    local view = screens:openComments(web)
    h.page("评论")
    local function cell(i) return view._entry_of[i].widget end
    assert(view.caption == "13 条" and #view.rows == 10 and view.on_next and not view.dithered)
    assert(view.rows[1].value == "2026-01-01" and view.rows[2].body == "该评论已隐藏" and view.rows[5].body == "［表情］")
    -- Short comments are complete and not tappable; heights follow the text.
    assert(view.rows[1].callback and not view.rows[2].callback and not view.rows[4].callback)
    assert(view.rows[7].reply_count == 0 and not view.rows[7].callback, "replies nobody can show were promised")
    assert(view._entry_of[1].h > view._entry_of[4].h and view._entry_of[4].h > view._entry_of[2].h)
    assert(#view.rows[4].replies == 1 and view.rows[4].replies[1].body == "回复1")
    assert(view.rows[6].callback, "a shortened reply can be opened")
    h.tap(cell(1))
    local text = h.top().text
    assert(text:find("末尾") and text:find("𠀀") and not text:find("😀") and text:find("12 条回复") and text:find("回复者12 · 2026-01-02\n回复12", 1, true))
    h.manager:close(h.top())
    local requests = 0
    for _, req in ipairs(h.log()) do
        assert(not req.path:find("/reply", 1, true), "replies were requested again")
        if req.path:find("/comment/", 1, true) then requests = requests + 1 end
    end
    assert(requests == 1)
    local guard = 0
    while #view.rows == 10 do
        guard = guard + 1; assert(guard < 12)
        h.tap(view.next_button); h.page("评论")
    end
    assert(#view.rows == 13 and view._page_of[11] == view.page and view.rows[11].body == "评论11" and not view.on_next)
    while view.page > 1 do h.tap(view.prev_button) end
    h.tap(view.action_buttons.refresh); h.page("评论"); assert(#view.rows == 10 and view.page == 1)
    view:close()
    print("PASS comments: height by content, replies inline and complete without a request, continued list, refresh")

    h.tap(screens.root.nav_buttons[3]); view = h.page("我的")
    assert(view.nav.active == "settings" and not view.footer_button and not view.dithered)
    local groups = {}
    for _, row in ipairs(view.rows) do if row.section then groups[#groups + 1] = row.text end end
    assert(table.concat(groups, ",") == "账号,阅读,下载与存储,同步状态,外观与诊断")
    h.pick("未登录"); h.login(); view = h.page("我的")
    local Language = require("kovelia.domain.language")
    local initial = Language.effective(app:languageSettings(), "web")
    local work = h.call(function(cb) app.catalog:freshDetail(web, cb) end)
    local old = h.call(function(cb) app.reading:openChapter(work, "1", {prefetch = true}, cb) end)
    assert(app:account():getPublication(old.pub_id).accessed_at > 0)
    h.pick("优先译源")
    local sources = h.page("优先译源")
    assert(not sources.dithered and sources:pageCount() == 1 and sources.caption == "Sakura › GPT › 有道")
    for _, entry in ipairs(sources._entry_of) do assert(entry.widget.dimen.h >= require("kovelia.core.ui.kit").px(44)) end
    local function order(expected, label)
        assert(h.top() == sources and view.rows[5].subtitle == label and sources.caption == label, "translator subtitle: " .. label)
        assert(table.concat(app.global:getPref("language").translators, ",") == expected)
        local effective = assert(Language.effective(app:languageSettings(), "web"))
        assert(table.concat(effective.translators, ",") == expected)
        return effective.key
    end
    h.pick("百度"); order("sakura,gpt,youdao,baidu", "Sakura › GPT › 有道 › 百度")
    assert(sources.rows[4].check and app:account():getPublication(old.pub_id).accessed_at == 0)
    h.pick("百度"); assert(order("sakura,gpt,youdao", "Sakura › GPT › 有道") == initial.key and not sources.rows[4].check)
    h.pick("有道"); h.pick("GPT"); h.pick("Sakura")
    assert(h.top().text == "请至少选择一个译源"); h.manager:close(h.top())
    order("sakura", "Sakura")
    h.pick("恢复默认（Sakura › GPT › 有道）")
    assert(order("sakura,gpt,youdao", "Sakura › GPT › 有道") == initial.key)
    h.pick("设为首位"); h.pick("GPT"); order("gpt,sakura,youdao", "GPT › Sakura › 有道")
    sources:close()
    print("PASS translator settings: toggle Baidu, guard last selection, reset defaults, promote GPT and demote prefetch")
    h.pick("阅读语言"); h.pick("中文 + 日文对照")
    h.pick("阅读时提前下载后几话"); h.pick("2")
    h.pick("网格密度"); h.pick("紧凑")
    local saved = app.global:getPref("language")
    assert(saved.mode == "zh_ja" and saved.translators[1] == "gpt")
    assert(app.global:getPref("prefetch_count") == 2 and app.global:getPref("grid_density") == "compact")
    h.pick("诊断信息")
    local diag = h.page("诊断信息")
    assert(diag.rows[2].subtitle == app.data_dir and diag.rows[4].value == "已验证" and diag.rows[7].text == "Bus")
    diag:close()
    print("PASS settings: five groups, login and persisted language, translator order, prefetch, density and diagnostics")

    local store = app:account()
    local function outboxTitles()
        local ref = Identity.book("wenku", nil, "64a0000000000000000000a1")
        local volume = h.call(function(done) app.catalog:freshDetail(ref, done) end)
        local pub = h.call(function(done) app.reading:openWenku(volume, "第一卷.epub", {foreground = true}, done) end)
        assert(not store:getProgress(ref.key) and #store:listJobs(ref.key) == 0)
        h.plugin:onNetworkDisconnected()
        assert(app.sync:setFavorite(ref, nil)); assert(app:clearStorage("page_cache"))
        assert(app.sync:outboxView().pending[1].title == "测试文库", "publication fallback missing")
        assert(store:archivePublication(pub.pub_id))
        assert(store:saveJob{job_id = "title", book_key = other.key, state = "done", spec = {meta = {title_jp = "原題"}}})
        local unknown = Identity.book("web", "kakuyomu", "300")
        assert(app.sync:setFavorite(other, nil)); assert(app.sync:setFavorite(unknown, nil))
        local pending, titles = app.sync:outboxView().pending, {}
        for _, row in ipairs(pending) do titles[row.target] = row.title end
        assert(titles[ref.key] == "测试文库" and titles[other.key] == "原題" and titles[unknown.key] == "未命名作品")
        h.tap(view.action_buttons.refresh); h.pick("待发送 3 · 冲突 0 · 失败 0")
        local list = h.page("同步状态")
        for _, row in ipairs(list.rows) do assert(row.section or row.text == "测试文库" or row.text == "原題" or row.text == "未命名作品") end
        list:close()
        for _, row in ipairs(pending) do assert(store:dropIntent(row.kind, row.target, row.intent_id)) end
        assert(store:deleteJob("title")); h.plugin:onNetworkConnected()
        print("PASS sync titles: publication, archive, task and unnamed fallback without internal keys")
    end
    outboxTitles()
    local book = h.call(function(done) app.catalog:freshDetail(web, done) end)
    local prefetched = h.call(function(done) app.reading:openChapter(book, "1", {prefetch = true}, done) end)
    local covered = screens:openDetail(Identity.book("wenku", nil, "64a0000000000000000000a1")); h.page("作品详情")
    h.wait(function() return covered.cover_slot.has_real_cover end, "cover"); covered:close()
    local job = assert(app.download:enqueue(book, {kind = "range", chapter_ids = {"2"}}))
    h.wait(function() return store:getJob(job.job_id).state == "done" end, "pinned file")
    h.tap(view.action_buttons.refresh)
    local usage = app:storageUsage()
    assert(usage.cover_bytes > 0 and usage.page_cache_bytes > 0 and usage.prefetch_bytes > 0 and usage.downloaded_bytes > 0)
    for _, item in ipairs({{"封面缓存", "cover_bytes"}, {"页面缓存", "page_cache_bytes"}, {"提前下载的章节", "prefetch_bytes"},
        {"已下载", "downloaded_bytes"}}) do
        h.pick(item[1])
        if item[1] == "已下载" then assert(h.top().text:find("文件会保留") and h.top().text:find("阅读进度")) end
        h.confirm(true)
        assert(app:storageUsage()[item[2]] == 0 and h.top() == view, item[1] .. " bytes=" .. app:storageUsage()[item[2]] .. " top=" .. tostring(h.top().text))
    end
    assert(not app.library:exists(prefetched.path))
    print("PASS settings: cover/title, page, prefetch and download storage reclaimed in place")

    h.call(function(cb) app.catalog:freshDetail(web, cb) end)
    h.plugin:onNetworkDisconnected()
    assert(app.sync:recordReading(web, "1", {}, "测试网络小说", {intent = false}))
    local id = assert(store:enqueueIntent("favorite", web.key, {folder_id = "gone"}))
    assert(store:settleIntent("favorite", web.key, id, {state = "failed", error = {code = "FOLDER_MISSING"}}))
    assert(store:enqueueIntent("favorite", other.key, {folder_id = "default"}))
    assert(store:setConflict(web.key, "2", "1"))
    h.tap(view.action_buttons.refresh)
    h.pick("待发送 1 · 冲突 1 · 失败 1")
    local outbox = h.page("同步状态")
    h.tap(outbox.action_buttons.sync)
    h.tap(outbox._entry_of[6].widget); h.pick("重试")
    assert(store:getIntent("favorite", web.key).state == "pending")
    h.tap(outbox._entry_of[2].widget); h.pick("丢弃"); h.confirm(true)
    assert(#store:listOutbox() == 1)
    h.tap(outbox._entry_of[2].widget); h.pick("丢弃"); h.confirm(true)
    assert(#store:listOutbox() == 0)
    assert(app:setUiPref("prefetch_count", 0))
    local function seed(site)
        h.ctl{op = "clear_log"}
        h.ctl{op = "set_history", user = "alice", key = "hameln/100", chapter = site}
        assert(store:setBaseline(web.key, "0"))
        local intent = assert(store:enqueueIntent("progress", web.key, {provider_id = "hameln", novel_id = "100", chapter_id = "1"}))
        assert(store:settleIntent("progress", web.key, intent, {state = "conflict"},
            {conflict = {book_key = web.key, site_chapter = site, local_chapter = "1"}}))
        return intent
    end
    local function snapshot()
        local db = store:repository().db
        local state = assert(db:queryOne("SELECT * FROM sync_state WHERE book_key = ?", {web.key}))
        local row = db:queryOne("SELECT * FROM sync_outbox WHERE kind = 'progress' AND target = ?", {web.key})
        assert(row, "missing progress intent")
        return {state, row}
    end
    local function chooseSite(expected)
        h.tap(outbox._entry_of[2].widget); h.pick("选择进度")
        if expected then assert(h.top().title == expected, "reopened a stale conflict") end
        h.pick("改用网站进度")
    end
    local function failure(reason, site)
        local intent = seed(site)
        local before = snapshot()
        local path = "/api/novel/hameln/100/chapter/" .. site
        local delayed = reason == "cancel" or reason == "switch"
        if delayed then h.ctl{op = "delay", prefix = path, seconds = 0.8}
        elseif type(reason) == "number" then h.ctl{op = "status", prefix = path, status = reason} end
        if reason == "offline" then
            assert(app:isOffline()); h.tap(outbox.action_buttons.sync); chooseSite()
        else
            screens:resumeBook(book); h.manager:forceRePaint(); h.pick("改用网站进度")
        end
        if delayed then
            h.wait(function()
                for _, req in ipairs(h.log()) do if req.path == path and not req.ts then return true end end
            end, "website chapter in flight")
            if reason == "switch" then
                h.call(function(cb) app.session:login("bob", "pw-b", cb) end)
                assert(not app.sync:conflict(web))
                h.call(function(cb) app.session:login("alice", "pw-a", cb) end)
                store = app:account()
            else
                screens:readTarget(book, "untranslated")
                h.wait(function() return not next(app.reading.inflight) end, "both requests settled")
            end
        end
        if reason == "untranslated" or reason == "cancel" then
            local title = "本话没有所选译源的译文"
            h.wait(function() return h.top().title == title end, "missing translation")
            if reason == "untranslated" then
                local first = app:languageSettings().translators[1]
                h.pick("改用 Sakura")
                h.wait(function() return h.top().title == title end, "retry also untranslated")
                assert(app:languageSettings().translators[1] == first)
            end
            h.pick("取消")
        elseif reason ~= "switch" then
            h.wait(function() return h.top().text ~= nil end, "failed open: " .. reason)
            h.manager:close(h.top())
        end
        assert(not require("apps/reader/readerui").instance)
        local after = snapshot()
        for i, row in ipairs(before) do
            for k, v in pairs(row) do assert(after[i][k] == v, "changed conflict or intent: " .. reason) end
            for k, v in pairs(after[i]) do assert(row[k] == v, "added fields: " .. reason) end
        end
        if reason == "offline" then h.plugin:onNetworkConnected() end
        screens:resumeBook(book)
        assert(h.top().title:find("本机在第 1 话")); h.top():close()
        -- Even an explicit tap on the old chapter must not roll the site back after a failed choice.
        screens:readTarget(book, "1")
        local ui = h.reader()
        h.wait(function()
            local row = store:getIntent("progress", web.key)
            return row and row.intent_id > intent and row.state == "conflict" and not app.sync.running
        end, "old chapter dwell checked against site")
        for _, req in ipairs(h.log()) do assert(req.method ~= "PUT" or not req.path:find("read%-history")) end
        ui:onClose()
        view = screens:openSettings(); h.wait(function() return h.top() == view end, "settings after checkpoint")
        print("PASS site choice: " .. reason .. " preserved baseline, conflict and intent; no rollback PUT")
    end
    failure("offline", "2")
    failure(404, "3")
    failure(500, "4")
    failure("untranslated", "untranslated")
    failure("cancel", "5")
    failure("switch", "3")
    local revised = "网站记录在第 3 话，本机在第 1 话"
    do
        local intent = seed("2")
        local stale = assert(app.sync:conflict(web))
        local changes = 0
        local function changed() changes = changes + 1 end
        screens:resolveConflict(book, stale, nil, changed)
        assert(store:setConflict(web.key, "3", "1"))
        local decision, err = app.sync:resolveUseLocal(web, "2")
        assert(not decision and err.code == "NO_CONFLICT", "accepted a stale local decision")
        h.pick("用本机进度继续")
        assert(h.top().title == revised and changes == 1)
        h.top():close()
        screens:resolveConflict(book, stale, nil, changed)
        assert(h.top().title == revised and changes == 2)
        h.top():close()
        assert(store:getSyncState(web.key).baseline_chapter == "0" and app.sync:conflict(web).site_chapter == "3")
        assert(store:getIntent("progress", web.key).intent_id == intent)
        print("PASS local choice: stale expectation rejected, baseline and intent intact, refreshed prompt and caller")
    end
    local function movedSite(site, retry)
        assert(app.sync:recordReading(web, "1", {}, "测试网络小说", {intent = false}))
        local intent = seed("2")
        if retry then assert(app:clearStorage("prefetch")) end
        assert(app:clearStorage("page_cache"))
        h.ctl{op = "set_history", user = "alice", key = "hameln/100", chapter = site}
        h.tap(view.action_buttons.refresh); h.pick("待发送 0 · 冲突 1 · 失败 0")
        outbox = h.page("同步状态")
        chooseSite()
        if site ~= "1" then
            local ReaderUI = require("apps/reader/readerui")
            h.wait(function() return ReaderUI.instance or (h.top().title or ""):find("网站记录在第 3 话") end, "revised choice")
            assert(not ReaderUI.instance, "opened the obsolete site target")
            assert(h.top().title == revised and app.sync:conflict(web).site_chapter == site)
            if retry then
                h.ctl{op = "status", prefix = "/api/novel/hameln/100/chapter/3", status = 500, times = 1}
                h.pick("改用网站进度")
                h.wait(function() return h.top().text ~= nil end, "first chapter 3 fetch failed")
                assert(h.top().text == "网站暂时不可用，请稍后重试")
                h.manager:close(h.top())
            else
                h.tap(h.top().layout[1][1]) -- Header back button.
            end
            assert(h.page("同步状态") == outbox and outbox.rows[2].subtitle == revised, "stale outbox after revised choice")
            assert(store:getSyncState(web.key).baseline_chapter == "0" and store:getIntent("progress", web.key).intent_id == intent)
            chooseSite(revised)
        end
        local reader = h.reader()
        assert(h.plugin.port():position().chapter_id == site and not app.sync:conflict(web))
        assert(store:getSyncState(web.key).baseline_chapter == site and #store:listOutbox() == 0)
        assert(outbox.caption == "待发送 0 · 冲突 0 · 失败 0")
        local details, third = 0, 0
        for _, req in ipairs(h.log()) do
            assert(req.path ~= "/api/novel/hameln/100/chapter/2")
            if req.path == "/api/novel/hameln/100/chapter/3" then third = third + 1 end
            if req.path == "/api/novel/hameln/100" then details = details + 1 end
        end
        if site == "3" then assert(third == (retry and 2 or 1), "unexpected chapter 3 request count") end
        assert(details == 1, "cached confirmation fetched another detail")
        reader:onClose()
        view = screens:openSettings(); h.wait(function() return h.top() == view end, "settings after revised site choice")
        print("PASS fresh site: 2 -> " .. site .. (retry and " (500 retry)" or site == "3" and " (back)" or "")
            .. ", no chapter 2 request, one detail, verified ReaderReady and baseline")
    end
    movedSite("3")
    movedSite("3", true)
    movedSite("1")
    local function success(site, offline)
        assert(app.sync:recordReading(web, "1", {}, "测试网络小说", {intent = false}))
        if offline then
            h.call(function(cb) app.reading:openChapter(book, site, {}, cb) end)
            h.plugin:onNetworkDisconnected()
        end
        seed(site)
        h.tap(view.action_buttons.refresh); h.pick("待发送 0 · 冲突 1 · 失败 0")
        outbox = h.page("同步状态")
        chooseSite()
        local reader = h.reader()
        assert(h.plugin.port():position().chapter_id == site and not app.sync:conflict(web))
        assert(store:getSyncState(web.key).baseline_chapter == site and not store:getIntent("progress", web.key))
        reader:onClose()
        if offline then h.plugin:onNetworkConnected() end
        view = screens:openSettings(); h.wait(function() return h.top() == view end, "reader notices")
    end
    success("2")
    success("4", true)
    h.pick("已登录 · alice"); h.confirm(true)
    assert(not app.session:isSignedIn() and h.page("我的").rows[2].text == "未登录")
    print("PASS settings: outbox pending/conflict/failed, sync, retry, drop, site selection and confirmed logout")

    h.pick("未登录"); h.login()
    local alice = app.session:accountKey()
    h.call(function(cb) app.catalog:freshDetail(web, cb) end)
    local pending = assert(app:account():enqueueIntent("favorite", web.key, {folder_id = "default"}))
    h.ctl{op = "revoke_refresh", user = "alice"}
    app.session:refresh(function() end)
    h.wait(function() return app.session:isExpired() end, "refused renewal")
    assert(app.secrets:get("session").expired)
    h.plugin:onNetworkDisconnected()
    h.ctl{op = "clear_log"}
    view = screens:openSettings(); h.page("我的")
    assert(view.rows[2].value == "管理")
    h.pick("会话已过期 · alice"); h.page("管理账号"); h.pick("重新登录")
    h.input().button_table:getButtonById("close").callback()
    h.pick("会话已过期 · alice"); h.pick("退出当前账号"); h.confirm(false)
    assert(app.session:isExpired())
    h.pick("会话已过期 · alice"); h.pick("退出当前账号"); h.confirm(true)
    assert(view.closed and h.page("我的") == screens.root and screens.root.rows[2].text == "未登录")
    assert(app.session:accountKey() == "guest" and app:account():accountKey() == "guest")
    assert(not app.catalog:cachedDetail(web) and #app:account():listOutbox() == 0 and #h.log() == 0)
    local path = app.secrets:path("session")
    assert(not app.secrets.fs.attributes(path) and not app.secrets.fs.attributes(path .. ".bak"))
    local db = assert(require("kovelia.services.storage.account_db").open(app:accountPath(alice), {account_key = alice}))
    local cache = db:getCache(app.catalog.cacheKey("web_detail", {provider_id = web.provider_id, novel_id = web.novel_id}))
    local sealed = assert(db:getIntent("favorite", web.key))
    assert(cache.book_key == web.key and sealed.intent_id == pending and sealed.state == "pending" and sealed.payload.folder_id == "default")
    db:close()
    print("PASS expired account: offline logout without credentials, guest root, session removed, cache and intent sealed")
end)
