local UIManager = require("ui/uimanager")
local Rows = require("kovelia.core.ui.rows")
local Volume = require("kovelia.domain.volume")
local Meta = require("kovelia.domain.novelia_meta")
local Identity = require("kovelia.domain.identity")
local Language = require("kovelia.domain.language")
local Downloads = Rows:extend{}

-- A covered page defers both queue work and the countdown until its first visible paint.
function Downloads:visible()
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if widget == self then return true end
        if widget.covers_fullscreen then break end
    end
    self.deferred = true
    return false
end

function Downloads:paintTo(bb, x, y)
    Rows.paintTo(self, bb, x, y)
    if self.deferred then
        self.deferred = nil
        UIManager:nextTick(self.changed)
    end
end

function Downloads:onNetworkConnected()
    Rows.onNetworkConnected(self)
    UIManager:nextTick(self.changed)
end
function Downloads:onNetworkDisconnected() UIManager:nextTick(self.changed) end

function Downloads.size(n)
    if n < 1024 then return n .. " B" end
    if n < 1048576 then return string.format("%.0f KB", n / 1024) end
    return string.format("%.1f MB", n / 1048576)
end

local states = {queued = "等待", running = "下载中", retry_wait = "等待重试", paused = "已暂停",
    offline_paused = "离线暂停", partial = "部分失败", failed = "失败", done = "已完成"}
local function count(set)
    local n = 0
    for _ in pairs(set or {}) do n = n + 1 end
    return n
end
local function status(job, now)
    local state, p = job.display_state, job.progress
    local text = states[state]
    if state == "running" then return text .. " · " .. count(p.done) .. "/" .. p.total end
    if state == "retry_wait" then return text .. " · " .. math.max(0, job.retry_at - now) .. " 秒后" end
    if state == "partial" then return text .. " · " .. count(p.failed) .. " 话失败" end
    return text
end

-- Only the files the question names are deleted, also when a running task adds others meanwhile.
-- Protection is checked again at the actual retirement. Tasks are not touched, except finished ones that
-- have no file left: they would only be a record of nothing.
function Downloads.remove(screens, key, title, reload, scope)
    local app, store = screens.app, screens.app:account()
    local preview, err = app.library:removalPreview(store, key, scope)
    if not preview then return screens:error(err) end
    local bytes, ids = 0, {}
    for _, pub in ipairs(preview.delete) do bytes, ids[pub.pub_id] = bytes + pub.bytes, "delete" end
    for _, pub in ipairs(preview.archive) do ids[pub.pub_id] = "keep" end
    local text = string.format("删除《%s》的下载？\n将删除 %d 个文件（%s）。", title, #preview.delete, Downloads.size(bytes))
    if preview.protected_count > 0 then
        text = text .. "\n有书签、标注或正在读的 " .. preview.protected_count .. " 个文件会保留。"
    end
    text = text .. "\n阅读进度不受影响。"
    local function commit()
        local result, e = app.library:removeBookDownloads(store, key, {pub_ids = ids})
        if not result then screens:error(e) end
        for _, job in ipairs(store:listJobs(key) or {}) do
            if job.state == "done" then
                local left = app.library:removalPreview(store, key, app.download.scopeOf(job))
                if left and #left.delete + #left.archive == 0 then app.download:removeJob(job.job_id, {account = job.account}) end
            end
        end
        reload()
    end
    screens:confirm(text, commit, {ok_text = "删除"})
end

function Downloads.cancel(screens, job, title, reload)
    local app = screens.app
    screens:confirm("取消《" .. title .. "》的这个下载？\n已经下载好的文件会保留。", function()
        local ok, e = app.download:removeJob(job.job_id, {account = job.account})
        if not ok then screens:error(e)
        elseif not app.library:collectFragments(app:account()) then
            io.stderr:write("kovelia: unused chapter fragments stay until the next maintenance\n")
        end
        reload()
    end, {ok_text = "取消下载", cancel_text = "返回"})
end

-- Pinned files select the families. A partial range must refresh its original selection,
-- not create a second job for the subset that happened to succeed.
function Downloads.update(screens, book)
    local app = screens.app
    local pubs, e = app:account():listPublications(book.ref.key)
    if not pubs then return screens:error(e) end
    local specs, families = {}, {}
    for _, pub in ipairs(pubs) do
        if pub.pinned then
            local volume = pub.kind == "wenku" and pub.family_key or nil
            local family = volume or pub.family_key:match("^(.*)#%d+$") or pub.family_key
            local id = Identity.pack(pub.profile_key, pub.kind, family)
            local spec = families[id]
            if not spec then
                local profile = Language.fromKey(book.ref.kind, pub.profile_key)
                if not profile then return screens:error("INVALID_LANGUAGE") end
                spec = {profile = profile, kind = pub.kind, family_key = family, volume_id = volume,
                    title = volume and Volume.labelOf(book.detail, volume) or "更新已下载内容", refresh = true, chapter_ids = not volume and {} or nil}
                specs[#specs + 1], families[id] = spec, spec
                spec.members = {}
            end
            for _, c in ipairs(pub.chapters) do spec.members[c.chapter_id] = true end
        end
    end
    local jobs, je = app:account():listJobs(book.ref.key)
    if not jobs then return screens:error(je) end
    for _, job in ipairs(jobs) do
        local original = job.spec
        if original.kind == "range" then
            local spec = families[Identity.pack(original.profile.key, original.kind, original.family_key)]
            if spec then spec.original = original end
        end
    end
    local n = 0
    for _, spec in ipairs(specs) do
        if spec.original then
            spec.chapter_ids, spec.title = spec.original.chapter_ids, spec.original.title
        else
            if spec.kind == "range" then spec.family_key = nil end
            -- The title is part of the file: an update keeps the name of the volume.
            for _, v in ipairs(spec.kind == "volume" and book.toc and book.toc.volumes or {}) do
                if v.key == spec.family_key then spec.title = v.title end
            end
            for _, chapter in ipairs(book.toc and book.toc.chapters or {}) do
                if spec.members[chapter.id] then spec.chapter_ids[#spec.chapter_ids + 1] = chapter.id end
            end
        end
        spec.members, spec.original = nil, nil
        if spec.volume_id or #spec.chapter_ids > 0 then
            local job, err = app.download:enqueue(book, spec)
            if not job then return screens:error(err) end
            n = n + 1
        end
    end
    screens:notify(n > 0 and "已加入更新队列" or "暂无可更新的已下载内容")
end

local function groupData(app)
    local store = app:account()
    local jobs, e = app.download:viewJobs()
    if not jobs then return nil, e end
    local usage, se = store:storageSummary()
    if not usage then return nil, se end
    local pubs, pe = store:allPublications()
    if not pubs then return nil, pe end
    local groups, index = {}, {}
    local function group(key, meta, work_title)
        if not index[key] then
            local ref = Identity.fromKey(key)
            local detail = app.catalog:cachedDetail(ref)
            local title = (detail or meta) and Meta.workTitle(detail or meta) or work_title
            local g = {key = key, title = title or ref.novel_id,
                jobs = {}, pubs = {}, usage = usage.by_book[key]}
            groups[#groups + 1], index[key] = g, g
        end
        return index[key]
    end
    for _, job in ipairs(jobs) do
        local list = group(job.book_key, job.spec.meta).jobs
        list[#list + 1] = job
    end
    for _, pub in ipairs(pubs) do
        if pub.pinned or pub.archived then
            local list = group(pub.book_key, nil, pub.work_title).pubs
            list[#list + 1] = pub
        end
    end
    return groups, usage
end

local function active(job) return job.display_state ~= "done" end
local function summary(g)
    local chapters, files, total, kept = {}, 0, 0, 0
    for _, pub in ipairs(g.pubs) do
        if pub.archived then kept = kept + 1
        else
            files = files + 1
            for _, c in ipairs(pub.chapters) do
                if not chapters[c.chapter_id] then chapters[c.chapter_id], total = true, total + 1 end
            end
        end
    end
    local parts = {}
    if files > 0 then parts[1] = "已下载 " .. (total > 0 and total .. " 话" or files .. " 卷") end
    if kept > 0 then parts[#parts + 1] = "保留 " .. kept .. " 个有标注的文件" end
    local b = g.usage
    if b and #g.pubs > 0 then parts[#parts + 1] = Downloads.size(b.downloaded_bytes + b.archived_bytes) end
    return #parts > 0 and table.concat(parts, " · ") or "还没有下载好的内容"
end

local FINISHED = {done = true, partial = true, failed = true}
function Downloads.openFiles(screens, key)
    local app, view = screens.app, nil
    local function reload()
        if view.closed then return end
        local groups, e = groupData(app)
        if not groups then return screens:error(e) end
        local group
        for _, g in ipairs(groups) do if g.key == key then group = g end end
        local rows = {}
        for _, pub in ipairs(group and group.pubs or {}) do
            local label = pub.archived and "有标注，保留" or "已下载"
            if not app.library:exists(pub.path) then label = "文件不可用" end
            rows[#rows + 1] = {text = Meta.publicationTitle(pub), pub = pub, subtitle = label .. " · " .. Downloads.size(pub.bytes),
                callback = function()
                    local function read() screens:readDownloaded(Identity.fromKey(key), {pub_id = pub.pub_id}) end
                    if pub.archived then return read() end
                    screens:menu(Meta.publicationTitle(pub), {{text = "阅读", callback = read}, {text = "删除", callback = function()
                        Downloads.remove(screens, key, Meta.publicationTitle(pub), reload, {pub_id = pub.pub_id})
                    end}})
                end}
        end
        view.rows = rows
        view:setCaption(group and group.title or nil)
        view:refreshBody()
    end
    view = Rows:new{title = "已下载的文件", back = true, no_progress_strip = true, empty_text = "没有文件", reload = reload}
    local unsubscribe = app:onDownloadChange(function(job) if job and job.book_key == key and FINISHED[job.state] then reload() end end)
    view.on_close = function()
        unsubscribe()
        for below in pairs(screens.windows) do if below.manages_downloads and not below.closed then below.changed() end end
    end
    screens:showWindow(view)
    reload()
    return view
end

function Downloads.open(screens)
    local app, queue, view = screens.app, screens.app.download
    local function actions(group, job)
        local choices, pause, resume, retry = {}, {}, {}, {}
        for _, j in ipairs(job and {job} or group.jobs) do
            local list
            if j.state == "partial" or j.state == "failed" then list = retry
            elseif j.state ~= "done" then list = j.progress.paused and resume or pause end
            if list then list[#list + 1] = j end
        end
        local function add(text, list, fn)
            if #list == 0 then return end
            choices[#choices + 1] = {text = text, callback = function()
                for _, j in ipairs(list) do
                    local ok, e = fn(j)
                    if not ok then screens:error(e); break end
                end
                view.reload()
            end}
        end
        add("暂停", pause, function(j) return queue:setJobPaused(j, true) end)
        add("继续", resume, function(j) return queue:setJobPaused(j, false) end)
        add("重试", retry, function(j) return queue:retry(nil, j) end)
        if not job then
            choices[#choices + 1] = {text = "作品详情", callback = function() screens:openDetail(Identity.fromKey(group.key)) end}
            if #group.pubs > 0 then
                choices[#choices + 1] = {text = "查看文件", value = #group.pubs .. " 个", more = true, callback = function() screens:openDownloadedFiles(group.key) end}
            end
        end
        choices[#choices + 1] = {text = job and "取消这个下载" or "删除本书已下载内容", callback = function()
            if job then return Downloads.cancel(screens, job, job.spec.title or group.title, view.reload) end
            Downloads.remove(screens, group.key, group.title, view.reload)
        end}
        screens:menu(job and job.spec.title or group.title, choices, not job and summary(group) or status(job, app.clock()))
    end
    local function reload()
        if view.closed then return end
        local groups, usage = groupData(app)
        if not groups then return screens:error(usage) end
        local rows, waiting = {}, false
        local function add(g)
            rows[#rows + 1] = {key = g.key, text = g.title, bold = true, subtitle = summary(g), callback = function() actions(g) end}
            for _, job in ipairs(g.jobs) do
                if active(job) then
                    waiting = waiting or job.display_state == "retry_wait"
                    rows[#rows + 1] = {text = job.spec.title or job.spec.volume_id and Volume.labelOf(nil, job.spec.volume_id) or "下载任务", job = job,
                        indent = true, subtitle = status(job, app.clock()), callback = function() actions(g, job) end}
                end
            end
        end
        local rest = {}
        for _, g in ipairs(groups) do
            local busy = false
            for _, job in ipairs(g.jobs) do busy = busy or active(job) end
            if busy then add(g) elseif #g.pubs > 0 then rest[#rest + 1] = g end
        end
        for _, g in ipairs(rest) do add(g) end
        view.rows = rows
        view:setCaption(#rows > 0 and "共 " .. Downloads.size(usage.downloaded_bytes + usage.archived_bytes) or nil)
        view:setActionText("pause", (queue.manual_paused or queue.halted) and "继续全部" or "暂停全部")
        view:refreshBody()
        UIManager:unschedule(view.tick)
        if waiting then UIManager:scheduleIn(1, view.tick) end
    end
    local function toggle()
        if queue.manual_paused or queue.halted then queue:resume() else queue:pause() end
        reload()
    end
    view = Downloads:new{manages_downloads = true, title = "下载管理", back = true, no_progress_strip = true, empty_text = "暂无下载", reload = reload,
        actions = {{key = "pause", text = "暂停全部", alt_text = "继续全部", callback = toggle}}}
    view.changed = function() if not view.closed and view:visible() then reload() end end
    view.tick = function()
        if view.closed or not view:visible() then return end
        local now = app.clock()
        for i, row in ipairs(view.rows) do
            if row.job and row.job.display_state == "retry_wait" then
                if row.job.retry_at <= now then return reload() end
                row.subtitle = status(row.job, now)
                view:replaceRow(i, row)
            end
        end
        UIManager:scheduleIn(1, view.tick)
    end
    local unsubscribe = app:onDownloadChange(view.changed)
    view.on_close = function()
        unsubscribe()
        UIManager:unschedule(view.changed)
        UIManager:unschedule(view.tick)
    end
    screens:showWindow(view)
    reload()
    return view
end

return Downloads
