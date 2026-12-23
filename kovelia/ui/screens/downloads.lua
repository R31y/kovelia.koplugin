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
    if n < 1048576 then return string.format("%.1f KiB", n / 1024) end
    return string.format("%.1f MiB", n / 1048576)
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

-- Preview and commit have identical scope. Protection is checked again at the actual retirement.
function Downloads.remove(screens, key, title, reload, scope, job)
    local app, store = screens.app, screens.app:account()
    local preview, err = app.library:removalPreview(store, key, scope)
    if not preview then return screens:error(err) end
    local bytes, revisions = 0, {}
    for i, pub in ipairs(preview.delete) do
        bytes = bytes + pub.bytes
        revisions[i] = pub.revision:sub(1, 10) .. " · " .. Downloads.size(pub.bytes)
    end
    local text = string.format("删除《%s》%s？\n删除 %d 个修订（%s）。\n受保护修订 %d 个（正在阅读或有标注、书签），将归档保留。\n本机阅读进度与受保护的 .sdr 标注将保留。",
        title, job and "的任务及其下载" or "的下载", #revisions, Downloads.size(bytes), preview.protected_count)
    local function commit()
        local result, e
        if job then
            result, e = app.download:removeJob(job.job_id, {account = job.account, remove_files = true})
        else result, e = app.library:removeBookDownloads(store, key, scope) end
        if not result then screens:error(e) end
        reload()
    end
    if #revisions > 5 then
        local rows, view = {}
        for i, label in ipairs(revisions) do rows[i] = {text = label} end
        view = Rows:new{title = "将删除的修订", back = true, rows = rows, footer = {text = "核对删除信息", callback = function()
            screens:confirm(text, function() view:close(); commit() end, {ok_text = "删除"})
        end}}
        return screens:showWindow(view)
    end
    screens:confirm(text .. "\n" .. table.concat(revisions, "\n"), commit, {ok_text = "删除"})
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
        if job and job.state == "done" then
            choices[#choices + 1] = {text = "阅读", callback = function()
                screens:readDownloaded(Identity.fromKey(group.key), queue.scopeOf(job))
            end}
        end
        choices[#choices + 1] = {text = job and "删除任务及下载" or "删除本书已下载内容", callback = function()
            Downloads.remove(screens, group.key, group.title, view.reload, job and queue.scopeOf(job), job)
        end}
        screens:menu(group.title, choices)
    end
    local function reload()
        if view.closed then return end
        local groups, usage = groupData(app)
        if not groups then return screens:error(usage) end
        local rows, waiting = {}, false
        for _, g in ipairs(groups) do
            local b = g.usage
            local total = b and b.downloaded_bytes + b.archived_bytes or 0
            local archive = b and b.archived_count > 0 and (" · 受保护归档 " .. b.archived_count) or ""
            rows[#rows + 1] = {text = g.title, bold = true, subtitle = Downloads.size(total) .. archive,
                callback = function() actions(g) end}
            for _, job in ipairs(g.jobs) do
                waiting = waiting or job.display_state == "retry_wait"
                rows[#rows + 1] = {text = job.spec.title or job.spec.volume_id and Volume.labelOf(nil, job.spec.volume_id) or "下载任务", job = job,
                    subtitle = status(job, app.clock()), callback = function() actions(g, job) end}
            end
            for _, pub in ipairs(g.pubs) do
                local label = pub.archived and "受保护归档" or "已下载"
                if not app.library:exists(pub.path) then label = label .. " · 文件不可用" end
                rows[#rows + 1] = {text = Meta.publicationTitle(pub), size = 14, subtitle = label .. " · " .. Downloads.size(pub.bytes),
                    callback = function()
                        local function read() screens:readDownloaded(Identity.fromKey(g.key), {pub_id = pub.pub_id}) end
                        if pub.archived then return read() end
                        local scope = {kind = pub.kind, profile_key = pub.profile_key, volume_id = pub.kind == "wenku" and pub.family_key or nil,
                            family_key = pub.family_key:match("^(.*)#%d+$")}
                        screens:menu(Meta.publicationTitle(pub), {{text = "阅读", callback = read},
                            {text = "删除", callback = function() Downloads.remove(screens, g.key, Meta.publicationTitle(pub), reload, scope) end}})
                    end}
            end
        end
        view.rows = rows
        view:setCaption("已下载 " .. Downloads.size(usage.downloaded_bytes) .. " · 归档 " .. Downloads.size(usage.archived_bytes))
        view:setActionText("pause", (queue.manual_paused or queue.halted) and "继续全部" or "暂停全部")
        view:refreshBody()
        UIManager:unschedule(view.tick)
        if waiting then UIManager:scheduleIn(1, view.tick) end
    end
    local function toggle()
        if queue.manual_paused or queue.halted then queue:resume() else queue:pause() end
        reload()
    end
    view = Downloads:new{title = "下载管理", back = true, no_progress_strip = true, empty_text = "暂无下载", reload = reload,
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
