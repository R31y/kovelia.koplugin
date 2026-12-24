-- Deleting a file deletes that file: not its neighbours, not a newer or older version, not a task.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local Identity = require("kovelia.domain.identity")
    local ReaderUI = require("apps/reader/readerui")
    local Downloads = require("kovelia.ui.screens.downloads")
    local screens, app = h.screens, h.app
    local store, queue = app:account(), app.download
    assert(app:setUiPref("prefetch_count", 0))
    local function work(name, count)
        h.ctl{op = "serial", key = "hameln/" .. name, count = count, title = name}
        return h.call(function(cb) app.catalog:freshDetail(Identity.book("web", "hameln", name), cb) end)
    end
    local function state(job) local j = store:getJob(job.job_id); return j and j.state end
    local function finished(job) h.wait(function() return state(job) == "done" end, "download") end
    local function volume(book)
        local v = book.toc.volumes[1]
        return assert(queue:enqueue(book, {kind = "volume", title = v.title, family_key = v.key, chapter_ids = v.chapter_ids}))
    end
    local function pubs(book) return store:listPublications(book.ref.key) end
    local function files(name)
        local manager = screens:openDownloads(); h.page("下载管理")
        h.pick(name); h.pick("查看文件")
        return h.page("已下载的文件"), manager
    end
    local function choose(view, pub, action)
        for i, row in ipairs(view.rows) do
            if row.pub.pub_id == pub.pub_id then
                view:goToIndex(i); h.manager:forceRePaint(); h.tap(view._entry_of[i].widget)
                return h.pick(action)
            end
        end
        error("file not listed: " .. pub.title)
    end
    local function kept(pub) return store:getPublication(pub.pub_id) and app.library:exists(pub.path) end
    local function gone(pub) return not store:getPublication(pub.pub_id) and not app.library:exists(pub.path) end

    -- Two parts of one task, with an update of both waiting.
    queue.limits.max_chapters = 2
    local parts = work("分册", 4)
    local task = volume(parts); finished(task)
    local all = pubs(parts); assert(#all == 2 and #all[1].chapters == 2)
    queue:pause(); Downloads.update(screens, parts)
    if h.top().text == "已加入更新队列" then h.manager:close(h.top()) end
    assert(state(task) == "queued")
    local view = files("分册")
    choose(view, all[1], "删除")
    assert(h.top().text:find("将删除 1 个文件", 1, true), h.top().text); h.confirm(true)
    assert(gone(all[1]) and kept(all[2]) and state(task) == "queued", "only the chosen part; the update stays")
    assert(#view.rows == 1 and view.rows[1].pub.pub_id == all[2].pub_id)
    -- The list follows the task while it is open.
    queue:resume(); finished(task)
    h.wait(function() return #view.rows == 2 end, "new file listed")
    assert(kept(all[1]) and kept(all[2]), "an unchanged update writes the same files")
    print("PASS files: one part of two, a waiting update survives and its files appear")

    -- Reading from the list returns to it, over the manager.
    choose(view, view.rows[1].pub, "阅读"); h.reader(); ReaderUI.instance:onHome()
    h.wait(function() return not ReaderUI.instance and h.top().title == "已下载的文件" end, "file list restored")
    h.plugin = require("apps/filemanager/filemanager").instance.kovelia
    assert(#h.top().rows == 2 and h.top().caption == "分册"); h.top():close()
    local manager = h.top(); assert(manager.title == "下载管理")
    -- Both parts gone: the finished task has nothing left to describe.
    h.pick("分册"); h.pick("删除本书已下载内容"); h.confirm(true)
    assert(#pubs(parts) == 0 and not state(task) and #manager.rows == 0, "record without files")
    manager:close()

    -- Two versions of the same file.
    queue.limits.max_chapters = 128
    local grown = work("更新", 4)
    task = volume(grown); finished(task)
    grown = work("更新", 5); task = volume(grown); finished(task)
    all = pubs(grown); assert(#all == 2 and #all[1].chapters == 5 and #all[2].chapters == 4)
    view, manager = files("更新")
    choose(view, all[1], "删除"); h.confirm(true)
    assert(gone(all[1]) and kept(all[2]) and state(task) == "done", "the older version stays readable")
    view:close()

    -- What arrives while the question is open was not asked about.
    h.pick("更新"); h.pick("删除本书已下载内容")
    local question = h.top(); assert(question.text:find("将删除 1 个文件", 1, true))
    local late = assert(queue:enqueue(grown, {kind = "range", title = "后来的", chapter_ids = {"5"}})); finished(late)
    h.confirm(true)
    assert(gone(all[2]) and #pubs(grown) == 1 and kept(pubs(grown)[1]) and pubs(grown)[1].chapters[1].chapter_id == "5" and state(late) == "done", "a file finished meanwhile was deleted")
    print("PASS files: versions are separate and a confirmation covers only what it named")

    -- Giving up a task keeps what is on the device.
    local old = pubs(grown)[1]
    queue:pause(); Downloads.update(screens, grown)
    if h.top().text == "已加入更新队列" then h.manager:close(h.top()) end
    manager.reload(); h.manager:forceRePaint()
    h.pick("后来的"); h.pick("取消这个下载")
    assert(h.top().text:find("已经下载好的文件会保留", 1, true)); h.confirm(true)
    assert(not state(late) and kept(old), "cancelling an update deleted the previous file")
    queue:resume(); manager:close()
    print("PASS files: cancelling a task keeps finished files")

    -- "Will stay" holds even when the reason for it is gone at the time of the answer, and new protection counts.
    local promise = work("承诺", 2); finished(volume(promise))
    local pub, protected, original = pubs(promise)[1], true, app.library.is_protected
    app.library.is_protected = function(path) if path == pub.path then return protected end return original(path) end
    view = files("承诺"); choose(view, pub, "删除")
    assert(h.top().text:find("将删除 0 个文件", 1, true) and h.top().text:find("1 个文件会保留", 1, true), h.top().text)
    protected = false; h.confirm(true); assert(kept(pub) and not store:getPublication(pub.pub_id).archived, "a promised file was deleted")
    choose(view, pub, "删除"); assert(h.top().text:find("将删除 1 个文件", 1, true)); protected = true; h.confirm(true)
    assert(kept(pub) and store:getPublication(pub.pub_id).archived, "protection that came later was ignored")
    view:close(); h.top():close()
    -- Protection that changes in the middle of the deletion cannot turn "keep" into "delete" either.
    promise = work("承诺二", 2); finished(volume(promise)); pub = pubs(promise)[1]
    local answers = {true, true, false, false}
    app.library.is_protected = function(path)
        if path == pub.path then return table.remove(answers, 1) or false end
        return original(path)
    end
    view = files("承诺二"); choose(view, pub, "删除"); h.confirm(true); assert(kept(pub), "deleted after a second look")
    app.library.is_protected = original; view:close(); h.top():close()
    print("PASS files: a promise to keep a file holds until the end")

    -- Given up while the worker packs: nothing stays behind that no file uses.
    local packed = work("打包", 3)
    local pack, cancelled, sources = app.reading.pack, false, {}
    app.reading.pack = function(self, ...)
        local result = pack(self, ...)
        cancelled = true
        for _, f in ipairs(store:allFragments()) do if f.book_key == packed.ref.key then sources[#sources + 1] = f.path end end
        assert(#sources == 3)
        h.manager:nextTick(function()
            local job = store:listJobs(packed.ref.key)[1]
            Downloads.cancel(screens, job, "打包", function() end); h.manager:forceRePaint(); h.confirm(true)
            if next(self.pack_pins) then for _, path in ipairs(sources) do assert(app.library:exists(path), "taken from the worker") end end
        end)
        return result
    end
    volume(packed)
    h.wait(function() return cancelled and #store:listJobs(packed.ref.key) == 0 and app.bus:inFlightCount() == 0 and not next(app.reading.pack_pins) end, "cancelled pack")
    app.reading.pack = pack
    for _, f in ipairs(store:allFragments()) do assert(f.book_key ~= packed.ref.key, "fragment left behind") end
    -- Equal chapters of other works share their files.
    local shared = {}
    for _, f in ipairs(store:allFragments()) do shared[f.path] = true end
    for _, path in ipairs(sources) do assert((app.library:exists(path) and true or false) == (shared[path] or false), "file left behind or taken from another work") end
    assert(#pubs(packed) == 0)
    print("PASS files: cancelling during packing leaves nothing behind")

    -- The number in the catalog is the number of marks in it, not what reading left in the cache.
    local mixed = work("混合", 4)
    finished(assert(queue:enqueue(mixed, {kind = "range", title = "一话", chapter_ids = {"1"}})))
    h.call(function(cb) app.reading:openChapter(mixed, "2", {}, cb) end)
    view = screens:openToc(mixed.ref, mixed); h.page("目录")
    local marks = 0
    for _, row in ipairs(view.rows) do if row.downloaded then marks = marks + 1 end end
    assert(marks == 1 and view.snapshot.downloaded == 1 and view.snapshot.readable == 2)
    local function drawn(widget, text)
        if type(widget.text) == "string" and widget.text:find(text, 1, true) then return true end
        for _, child in ipairs(widget) do if type(child) == "table" and drawn(child, text) then return true end end
    end
    assert(drawn(view, "已下载 1 / 4 话 · 断网可连续读到第 2 话"), "catalog summary")
    print("PASS files: downloaded and readable are counted apart")
end)
