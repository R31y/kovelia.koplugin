-- Native paging, selection and queue management with real downloads and bookmark sidecars.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local app, screens = h.app, h.screens
    local store, queue = app:account(), app.download
    local Identity = require("kovelia.domain.identity")
    local web = Identity.book("web", "hameln", "100")
    local long = Identity.book("web", "syosetu", "n200")
    local wenku = Identity.book("wenku", nil, "64a0000000000000000000a1")
    local K = require("kovelia.core.ui.kit")
    local function finished(job, state)
        h.wait(function() return store:getJob(job.job_id).state == state end, job.job_id .. " " .. state)
    end
    local function released()
        assert(not next(app.library.pins) and not next(app.library.suspended) and not next(app.reading.pack_pins),
            "download references leaked")
    end
    -- One file of a work, by the family of its task.
    local function file(work, family, action)
        h.pick(work); h.pick("查看文件")
        local files = h.page("已下载的文件")
        for i, row in ipairs(files.rows) do
            if (row.pub.family_key:match("^(.*)#%d+$") or row.pub.family_key) == family then
                files:goToIndex(i); h.manager:forceRePaint()
                h.tap(files._entry_of[i].widget); h.pick(action)
                return files
            end
        end
        error("missing file " .. family)
    end
    local function pauseTransfer(ref, spec, prefix, single)
        local work = h.call(function(cb) app.catalog:freshDetail(ref, cb) end)
        h.ctl{op = "clear_log"}
        h.ctl{op = "slow_transfer", prefix = prefix}
        local task = assert(queue:enqueue(work, spec))
        local function transfer()
            for _, item in ipairs(h.log()) do if item.sent then return item end end
            return {}
        end
        h.wait(function() return transfer().sent end, "transfer started")
        if single then assert(queue:setJobPaused(task, true)) else queue:pause() end
        local socket = require("socket")
        local until_time = socket.gettime() + 0.5
        h.wait(function() return socket.gettime() >= until_time end, "cancel delivery")
        released()
        local stopped = transfer()
        assert(stopped.disconnected, "worker did not disconnect " .. spec.kind)
        h.plugin:onSuspend(); h.plugin:onResume()
        assert(not queue.running and store:getJob(task.job_id).state == "queued", "wake resumed manual pause")
        h.plugin:onNetworkDisconnected(); h.plugin:onNetworkConnected()
        until_time = socket.gettime() + 0.3
        h.wait(function() return socket.gettime() >= until_time end, "reconnect")
        local held = store:getJob(task.job_id)
        assert(not queue.running and held.state == "queued" and not held.error and not next(held.progress.failed))
        assert(transfer().sent == stopped.sent, "server kept sending")
        if single then
            assert(held.progress.done["1"])
            queue:pause(); assert(queue:setJobPaused(task, false)); assert(not queue.running)
        end
        queue:resume(); finished(task, "done"); released()
        local first, attempts = 0, 0
        for _, item in ipairs(h.log()) do
            if item.path:find("/chapter/1$") then first = first + 1 end
            if item.path:sub(1, #prefix) == prefix then attempts = attempts + 1 end
        end
        assert(attempts == 2 and (not single or first == 1))
        if not single then assert(store:listPublications(ref.key)[1].bytes > 32 * 1024 * 1024) end
        assert(queue:removeJob(task.job_id, {account = task.account, remove_files = true}))
        print("PASS pause " .. spec.kind .. ": disconnected at " .. stopped.sent .. " bytes, no restart until manual resume")
    end
    pauseTransfer(wenku, {kind = "wenku", volume_id = "第一卷.epub"}, "/files-temp/wenku/")
    pauseTransfer(web, {kind = "range", chapter_ids = {"1", "2"}}, "/api/novel/hameln/100/chapter/2", true)
    local function cancelInFlight(remove)
        local key = remove and "removed" or "continued"
        local ref = Identity.book("web", "hameln", key)
        h.ctl{op = "serial", key = "hameln/" .. key, count = 2, title = key}
        local work = h.call(function(cb) app.catalog:freshDetail(ref, cb) end)
        h.ctl{op = "clear_log"}
        h.ctl{op = "slow_transfer", prefix = "/api/novel/hameln/" .. key .. "/chapter/2"}
        local task = assert(queue:enqueue(work, {kind = "range", title = "两话", chapter_ids = {"1", "2"}}))
        h.wait(function() local req = h.log()[2]; return req and req.sent end, "second chapter in flight")
        local run, bus = queue.running, app.bus
        local transfer = assert(run.transfer)
        local dir = assert(bus:jobDir(bus:epoch(), transfer))
        local management = screens:openDownloads(); h.page("下载管理")
        -- A new submission may drain the old receipt synchronously in Bus:_probeRunning.
        local settle, receipt, replacement = bus._settleFrame
        bus._settleFrame = function(self, msg, ...)
            if msg.kind == "res" and msg.job_id == transfer then
                receipt, replacement = self._cancelled_acks[transfer], queue.running
            end
            return settle(self, msg, ...)
        end
        if remove then
            h.pick("两话"); h.pick("取消这个下载"); h.confirm(true)
            assert(not store:getJob(task.job_id) and not queue.running)
        else
            h.pick(key); h.pick("暂停"); released()
            assert(store:getJob(task.job_id).progress.done["1"])
            assert(bus._cancelled_acks[transfer], "cancel receipt must still be pending")
            h.pick(key); h.pick("继续")
            assert(queue.running and queue.running ~= run and queue.running.transfer ~= transfer)
        end
        h.wait(function() return not bus._cancelled_acks[transfer] and h.log()[2].disconnected end, "late cancel acknowledgement")
        bus._settleFrame = nil
        assert(receipt and (remove and not replacement or not remove and replacement and replacement ~= run), "late cancellation ownership")
        assert(not app.library.lfs.attributes(dir), "staging directory leaked")
        if remove then
            assert(not store:getJob(task.job_id) and #store:listPublications(ref.key) == 0 and #h.log() == 2)
        else
            finished(task, "done")
            local log = h.log()
            assert(#log == 3 and log[1].path:match("/1$") and log[2].path == log[3].path)
            assert(#store:listPublications(ref.key)[1].chapters == 2)
            assert(queue:removeJob(task.job_id, {account = task.account, remove_files = true}))
        end
        management:close(); released()
    end
    cancelInFlight(false); cancelInFlight(true)
    for _, resume_first in ipairs({true, false}) do
        h.plugin:onSuspend(); h.plugin:onNetworkDisconnected(); queue:pause()
        local task = assert(queue:enqueue(app.catalog:cachedDetail(web), {kind = "range", chapter_ids = {"5"}}))
        if resume_first then h.plugin:onResume() else h.plugin:onNetworkConnected() end
        queue:resume()
        assert(not queue.running and store:getJob(task.job_id).state == "queued" and app.bus:isPaused(), "partial wake started job")
        if resume_first then h.plugin:onNetworkConnected() else h.plugin:onResume() end
        finished(task, "done"); released()
        assert(queue:removeJob(task.job_id, {account = task.account, remove_files = true}))
    end
    print("PASS pause: resume before cancellation receipt, removal, crossed lifecycle events and released references")
    h.plugin:onSuspend()
    local auto = assert(queue:enqueue(h.app.catalog:cachedDetail(web), {kind = "range", chapter_ids = {"5"}}))
    assert(not queue.running); h.plugin:onResume(); finished(auto, "done")
    assert(queue:removeJob(auto.job_id, {account = auto.account, remove_files = true}))
    print("PASS pause: lifecycle-only suspension resumed automatically")
    assert(app.sync:recordReading(long, "a25", {}, "第二部", {intent = false}))
    local book = h.call(function(done) app.catalog:freshDetail(long, done) end)
    local lookups = 0
    debug.sethook(function()
        local f = debug.getinfo(2, "f").func
        if f == app.library.findChapter or f == app.library.exists then lookups = lookups + 1 end
    end, "c")
    local view = screens:openToc(long, book)
    debug.sethook()
    h.page("目录")
    assert(lookups == 0 and view.snapshot.readable == 0 and view.snapshot.total == 80 and store:getSeen(long.key) == 80)
    assert(not view.dithered)
    h.tap(view.toolbar_buttons.download); h.pick("从当前话起 50 话")
    assert(h.top().text:find("第二部") and h.top().text:find("…\n"))
    assert(h.top().text:find("将下载 50 话") and not h.top().text:find("个文件")); h.confirm(false)
    h.tap(view.toolbar_buttons.sort); assert(view.rows[2].ordinal == 80)
    h.tap(view.toolbar_buttons.locate); assert(view.page == view._page_of[view.positions[25]] and view.page > 1)
    h.tap(view.toolbar_buttons.volume); h.pick("第二章")
    assert(view.page == 1)
    h.tap(view._entry_of[1].widget); assert(view.rows[1].collapsed and #view.rows == 42)
    h.tap(view._entry_of[1].widget); assert(not view.rows[1].collapsed and #view.rows == 82)
    h.tap(view.toolbar_buttons.sort); assert(view.rows[2].ordinal == 1)
    view:close()
    print("PASS toc: bulk offline card, zero per-file probes, next 50, sort, jump and collapse")

    book = h.call(function(done) app.catalog:freshDetail(web, done) end)
    local job = assert(queue:enqueue(book, {kind = "range", chapter_ids = {"1", "3"}, title = "首批"}))
    finished(job, "done")
    view = screens:openToc(web, book); h.page("目录")
    assert(view.snapshot.readable == 2 and view.snapshot.downloaded == 2 and view.snapshot.contiguous_to == 1 and view.rows[2].downloaded)
    h.tap(view.toolbar_buttons.download); h.pick("自己选")
    local manual = h.page("自己选 · " .. screens:downloadTitle(book))
    assert(manual.title == "自己选 · 测试网络小说")
    local group = manual._group
    assert(not manual.footer_button.enabled and manual.footer_button.dimen.h >= K.px(52))
    h.tap(manual._entry_of[1].widget); assert(not manual.footer_button.enabled and manual.rows[1].check == nil, "already on the device")
    h.tap(manual._entry_of[2].widget)
    assert(manual._group == group and manual.footer_button.enabled and manual.footer_button.text:find("已选的 1 话"))
    -- A range is its first and its last chapter, in either order, without what is there already.
    h.tap(manual.toolbar_buttons.range); assert(manual.toolbar_buttons.range.text == "请点第一话")
    h.tap(manual._entry_of[5].widget); assert(manual.toolbar_buttons.range.text == "再点最后一话")
    h.tap(manual._entry_of[1].widget)
    assert(manual.toolbar_buttons.range.text == "选一段" and manual.footer_button.text:find("已选的 3 话") and manual.rows[4].check and not manual.rows[3].check)
    h.tap(manual.toolbar_buttons.clear); assert(not manual.footer_button.enabled and not manual.rows[4].check)
    -- Giving up after the first chapter leaves that one chosen, and the button knows.
    h.tap(manual.toolbar_buttons.range); h.tap(manual._entry_of[5].widget); h.tap(manual.toolbar_buttons.range)
    assert(manual.rows[5].check and manual.footer_button.enabled and manual.footer_button.text:find("已选的 1 话"))
    h.tap(manual.toolbar_buttons.clear)
    h.tap(manual._entry_of[2].widget)
    h.tap(manual.footer_button)
    local plan = h.top().text
    assert(plan:find("将下载 1 话") and not plan:find("不会重复"))
    h.confirm(true)
    assert(manual.closed)
    local second = store:listJobs()[2]
    assert(#second.spec.chapter_ids == 1 and second.spec.chapter_ids[1] == "2")
    finished(second, "done")
    h.wait(function() return h.top() == view end, "queued notice")
    h.tap(view.action_buttons.refresh); h.page("目录")
    assert(view.snapshot.contiguous_to == 3)
    view:close()
    print("PASS toc: profile coverage, local checkbox redraw, exact plan and queue submission")

    local listeners = #app.download_listeners
    h.manager:forceRePaint()
    h.tap(screens.root.nav_buttons[1]); h.tap(h.page("书架").chip_buttons.downloaded)
    h.tap(h.page("书架").filter_buttons.manage); view = h.page("下载管理")
    assert(#view.rows == 1 and view.rows[1].text == "测试网络小说" and view.rows[1].subtitle:find("^已下载 3 话 · ") and #app.download_listeners == listeners + 1)
    local files = file("测试网络小说", job.spec.family_key, "删除")
    assert(h.top().text:find("将删除 1 个文件")); h.confirm(true); files:close()
    assert(view.rows[1].subtitle:find("^已下载 1 话"), view.rows[1].subtitle)
    assert(not store:getJob(job.job_id) and #store:listPublications(web.key) == 1)
    h.tap(view.action_buttons.pause); assert(queue.manual_paused)
    local pending = assert(queue:enqueue(book, {kind = "range", title = "排队", chapter_ids = {"4"}}))
    local partial = assert(queue:enqueue(book, {kind = "range", title = "部分", chapter_ids = {"5", "untranslated"}}))
    local failed = assert(queue:enqueue(book, {kind = "range", title = "失败任务", chapter_ids = {"untranslated"}}))
    local delayed = assert(queue:enqueue(book, {kind = "range", title = "延迟", chapter_ids = {"3"}}))
    delayed.progress.retry_at = app.clock() + 60; assert(store:saveJob(delayed))
    local function label(title)
        for _, row in ipairs(view.rows) do if row.text == title then return row.subtitle end end
    end
    view.reload(); h.manager:forceRePaint()
    assert(label("排队") == "已暂停")
    h.pick("部分"); h.pick("暂停"); assert(store:getJob(partial.job_id).progress.paused)
    h.plugin:onNetworkDisconnected(); view.reload(); assert(label("排队") == "离线暂停")
    app.bus:onNetworkConnected()
    h.ctl{op = "delay", prefix = "/api/novel/hameln/100/chapter/4", seconds = 0.5}
    h.tap(view.action_buttons.pause)
    assert(not queue.manual_paused and label("排队"):find("下载中 · 0/1") and label("失败任务") == "等待")
    assert(label("延迟"):find("等待重试 · %d+ 秒后") and label("部分") == "已暂停")
    -- The delayed job must not wake up during the later serial download scenarios.
    assert(queue:removeJob(delayed.job_id, {account = delayed.account}))
    assert(not store:getJob(delayed.job_id))
    h.pick("部分"); h.pick("继续")
    finished(pending, "done"); finished(partial, "partial"); finished(failed, "failed")
    assert(label("部分") == "部分失败 · 1 话失败" and label("失败任务") == "失败")
    h.pick("部分"); h.pick("重试")
    assert(store:getJob(partial.job_id).state ~= "partial"); finished(partial, "partial")
    view:close(); assert(#app.download_listeners == listeners)
    print("PASS downloads: grouped titles, all eight states, global and job pause/resume, partial retry and scoped deletion")

    local volume = h.call(function(done) app.catalog:freshDetail(wenku, done) end)
    local first = h.call(function(done) app.reading:openWenku(volume, "第一卷.epub", {}, done) end)
    local nextvol = h.call(function(done) app.reading:openWenku(volume, "第二卷.txt", {}, done) end)
    assert(app.sync:recordReading(wenku, nil, {pub_id = first.pub_id, volume_id = first.family_key}, "测试文库"))
    screens:readTarget(volume, "第一卷.epub")
    local reader = h.reader(); reader.bookmark:toggleBookmark(2); reader:onClose()
    local DocSettings = require("docsettings")
    assert(DocSettings:findSidecarFile(first.path) and h.plugin.isProtected(first.path))
    view = screens:openDownloads(); h.wait(function() return h.top() == view end, "download management")
    h.pick("测试文库"); h.pick("删除本书已下载内容")
    local text = h.top().text
    assert(text:find("1 个文件会保留") and text:find("将删除 1 个文件") and text:find("阅读进度"))
    h.confirm(true)
    assert(store:getProgress(wenku.key) and store:getPublication(first.pub_id).archived and app.library:exists(first.path))
    assert(DocSettings:findSidecarFile(first.path) and not store:getPublication(nextvol.pub_id) and not app.library:exists(nextvol.path))
    print("PASS downloads: bookmark sidecar and progress survive; only unprotected revision deleted")

    assert(app:setUiPref("prefetch_count", 0))
    local function offlineRead(work, id)
        h.plugin:onNetworkDisconnected()
        assert(app:isOffline())
        screens:readTarget(work, id)
        local ui = h.reader()
        local port = h.plugin.port()
        assert(port.publication.pinned and port:position().chapter_id == id, "offline chapter " .. id)
        ui:onClose()
    end
    offlineRead(book, "2")
    h.plugin:onNetworkConnected()
    print("PASS downloads: the surviving range opens in flight mode after deleting its sibling")

    local function openFirst(ref, chapter)
        assert(app:clearStorage("page_cache"))
        h.plugin:onNetworkDisconnected()
        h.ctl{op = "clear_log"}
        local shelf = screens:openShelf("downloaded")
        h.wait(function() return h.top() == shelf and not shelf.loading end, "downloaded shelf")
        for i, item in ipairs(shelf.books) do
            if item.ref.key == ref.key then
                shelf:goToPage(math.ceil(i / shelf.page_size)); h.manager:forceRePaint()
                h.tap(shelf.cells[(i - 1) % shelf.page_size + 1])
                local detail = h.page("作品详情")
                assert(detail.book.offline_fallback)
                h.tap(detail.primary)
                local ui = h.reader()
                local port = h.plugin.port()
                assert(port.publication.pinned and not port.publication.archived and port:position().chapter_id == chapter)
                ui:onClose()
                assert(#h.log() == 0)
                h.plugin:onNetworkConnected()
                return
            end
        end
        error("missing downloaded book")
    end
    local function partialRange()
        local ref = Identity.book("web", "hameln", "ranges")
        h.ctl{op = "serial", key = "hameln/ranges", count = 2}
        local work = h.call(function(done) app.catalog:freshDetail(ref, done) end)
        local function failFirst()
            h.ctl{op = "status", prefix = "/api/novel/hameln/ranges/chapter/1", status = 500}
        end
        failFirst()
        local toc = screens:openToc(ref, work)
        h.wait(function() return h.top() == toc end, "range catalog")
        h.tap(toc.toolbar_buttons.download); h.pick("自己选")
        local selection = h.page("自己选 · 连载")
        h.tap(selection._entry_of[1].widget); h.tap(selection._entry_of[2].widget)
        h.tap(selection.footer_button); h.confirm(true)
        local a = assert(store:listJobs(ref.key)[1])
        finished(a, "partial")
        assert(store:getJob(a.job_id).progress.failed["1"] and #store:listPublications(ref.key)[1].chapters == 1)
        h.wait(function() return h.top() == toc end, "range queued"); toc:close()
        local detail = screens:openDetail(ref)
        h.wait(function() return h.top() == detail and detail.book end, "range detail")
        failFirst()
        h.tap(detail.action_buttons.more); h.pick("更新已下载内容")
        local jobs = store:listJobs(ref.key)
        assert(#jobs == 1 and jobs[1].job_id == a.job_id and jobs[1].spec.refresh and #jobs[1].spec.chapter_ids == 2,
            "partial refresh split the range job")
        finished(a, "partial")
        h.wait(function() return h.top() == detail end, "range refresh"); detail:close()
        local manager = screens:openDownloads(); h.wait(function() return h.top() == manager end, "range retry")
        h.pick(a.spec.title); h.pick("重试"); finished(a, "done")
        local owned = assert(app.library:findChapter(store, ref.key, "1", a.spec.profile.key))
        local b = assert(queue:enqueue(work, {kind = "range", title = "仅第二话", chapter_ids = {"2"}, family_key = a.spec.family_key}))
        finished(b, "done")
        assert(b.spec.family_key ~= a.spec.family_key and #store:listJobs(ref.key) == 2)
        h.plugin:onNetworkDisconnected()
        file("连载", b.spec.family_key, "阅读")
        local ui = h.reader()
        assert(h.plugin.port():position().chapter_id == "2" and h.plugin.port().publication.family_key == b.spec.family_key .. "#1")
        ui:onClose()
        manager = screens:openDownloads(); h.wait(function() return h.top() == manager end, "delete range")
        file("连载", b.spec.family_key, "删除"):close(); h.confirm(true); manager:close()
        assert(not store:getJob(b.job_id) and store:getJob(a.job_id) and app.library:exists(owned.path))
        assert(store:getPublication(owned.pub_id).pinned and not store:getPublication(owned.pub_id).archived)
        openFirst(ref, "1")
        print("PASS partial range: refresh and retry in place, subset ReaderReady and deletion preserve chapter 1 offline")
    end
    partialRange()

    local function incompleteVolume()
        local ref = Identity.book("web", "hameln", "images")
        local task, initial
        for n = 20, 22 do
            h.ctl{op = "serial", key = "hameln/images", count = n, first = n == 20 and "img10" or nil}
            local work = h.call(function(done) app.catalog:freshDetail(ref, done) end)
            local v = work.toc.volumes[1]
            if n > 20 then
                local estimate = assert(queue:planSummary(work, v.chapter_ids, task.spec.profile, true))
                assert(estimate.skipped_downloaded == n - 2 and estimate.to_download == 2, "incomplete chapter skipped")
                h.ctl{op = "status", prefix = "/api/novel/hameln/images/chapter/1", status = 500}
            end
            task = assert(queue:enqueue(work, {kind = "volume", family_key = v.key, chapter_ids = v.chapter_ids}))
            finished(task, n == 20 and "done" or "partial")
            local f = assert(store:getFragment(ref.key, "1", task.spec.profile.key))
            assert(f.complete == false and #f.assets > 0)
            local pub = assert(app.library:findChapter(store, ref.key, "1", task.spec.profile.key), "unique chapter 1 retired")
            assert(pub.pinned and not pub.archived and app.library:exists(pub.path))
            if n == 20 then initial = pub
            else
                assert(store:getJob(task.job_id).progress.failed["1"])
                openFirst(ref, "1")
            end
        end
        local pubs = store:listPublications(ref.key)
        assert(#pubs == 2 and #pubs[1].chapters == 22 and #pubs[2].chapters == 21, "old text not packed")
        assert(queue:retry(nil, task)); finished(task, "done")
        assert(store:getFragment(ref.key, "1", task.spec.profile.key).complete)
        pubs = store:listPublications(ref.key)
        assert(#pubs == 2 and #pubs[1].chapters == 22 and not store:getPublication(initial.pub_id))
        print("PASS incomplete volume: real missing image, two partial rebuilds, offline ReaderReady twice, successful retry")
    end
    incompleteVolume()

    local function serial(name, limit, retry, bookmark)
        local ref = Identity.book("web", "hameln", name)
        local key, first_job, marked, work = "hameln/" .. name
        queue.limits.max_chapters = limit
        for n = 20, 22 do
            h.ctl{op = "serial", key = key, count = n}
            work = h.call(function(done) app.catalog:freshDetail(ref, done) end)
            local toc = screens:openToc(ref, work)
            h.wait(function() return h.top() == toc end, "serial catalog")
            h.ctl{op = "clear_log"}
            local fail = retry and n == 21
            if fail then h.ctl{op = "status", prefix = "/api/novel/" .. key .. "/chapter/21", status = 500} end
            h.tap(toc.toolbar_buttons.download); h.pick("本卷")
            local estimate = h.top().text
            local parts = math.ceil(n / limit)
            assert(estimate:find("将下载 " .. (n == 20 and 20 or 1) .. " 话")
                and (n == 20 or estimate:find("另外 " .. n - 1 .. " 话已经下载", 1, true) ~= nil)
                and (parts == 1 or estimate:find("会分成 " .. parts .. " 个文件", 1, true) ~= nil), estimate)
            h.confirm(true)
            if h.top().text == "已加入下载队列" then h.manager:close(h.top()) end
            local current
            for _, row in ipairs(store:listJobs()) do
                if row.book_key == ref.key then assert(not current); current = row end
            end
            first_job = first_job or current.job_id
            assert(first_job == current.job_id)
            if fail then
                finished(current, "partial")
                assert(store:getJob(first_job).progress.failed["21"])
                assert(queue:retry(nil, current))
            end
            finished(current, "done")
            local fetched = 0
            for _, req in ipairs(h.log()) do
                local id = req.method == "GET" and req.path:match("^/api/novel/" .. key .. "/chapter/(%d+)$")
                if id then
                    assert(n == 20 or tonumber(id) == n, "re-fetched chapter " .. id)
                    fetched = fetched + 1
                end
            end
            assert(fetched == (n == 20 and 20 or fail and 2 or 1))
            if n == 22 then
                local summary = assert(app.reading:offlineSummary(store, work, current.spec.profile))
                for i = 1, n do assert(summary.downloaded_set[tostring(i)], "lost downloaded chapter " .. i) end
                assert(#current.spec.chapter_ids == n and store:getJob(first_job).progress.files == math.ceil(n / limit))
                h.tap(toc.toolbar_buttons.download); h.pick("本卷")
                assert(h.top().text:find("所选章节都已经下载") and not h.top().ok_callback)
                h.manager:close(h.top())
            end
            toc:close()
            if bookmark and n == 20 then
                screens:readTarget(work, "1")
                local ui = h.reader()
                marked = h.plugin.port().publication
                ui.bookmark:toggleBookmark(2); ui:onClose()
                assert(h.plugin.isProtected(marked.path))
            end
        end
        if marked then
            assert(store:getPublication(marked.pub_id).archived and app.library:exists(marked.path) and h.plugin.isProtected(marked.path))
        end
        for _, id in ipairs({"1", "20", "21", "22"}) do offlineRead(work, id) end
        h.plugin:onNetworkConnected()
        print("PASS serial " .. name .. ": 20 -> 21 -> 22, full pinned coverage, incremental GETs and real offline ReaderReady")
    end
    serial("plain", 128)
    serial("sliced", 8)
    serial("retry", 128, true)
    serial("marked", 128, false, true)
end)
