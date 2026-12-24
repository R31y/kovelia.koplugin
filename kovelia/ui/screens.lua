-- Window ownership, account-scoped navigation and asynchronous page delivery.
local UIManager = require("ui/uimanager")
local K = require("kovelia.core.ui.kit")
local Grid = require("kovelia.core.ui.grid")
local Sheet = require("kovelia.core.ui.sheet")
local ReaderPort = require("kovelia.core.koreader.reader_port")
local Browse = require("kovelia.domain.browse")
local Messages = require("kovelia.core.ui.messages")
local Identity = require("kovelia.domain.identity")
local Language = require("kovelia.domain.language")
local Volume = require("kovelia.domain.volume")
local Meta = require("kovelia.domain.novelia_meta")
local Toc = require("kovelia.domain.toc")

local Screens = {}
Screens.__index = Screens

function Screens.new(app, opts)
    local self = setmetatable({app = app, host = opts and opts.host, reader_at = opts and opts.reader_at, windows = setmetatable({}, {__mode = "k"}),
        states = {}, generation = 0}, Screens)
    K.setCoverLoader(app.covers)
    require("kovelia.core.ui.title_page").setSources(Meta.sources, Meta.wenku)
    app:onAccountChange(function()
        local root = self.root
        self:dismissOverlays()
        if root and not app:account() then return self:error(app.account_error) end
        if root and root.nav then
            if root.nav.active == "shelf" then self:openShelf(root.tab)
            elseif root.nav.active == "discover" then self:openDiscover(root.tab)
            else self:openSettings() end
        end
    end)
    app:onDownloadChange(function(job)
        if not self:hasOpenWindows() then return end
        if self.root and self.root.tab == "downloaded" and self.root.reload and (not job or job.state == "done" or job.state == "partial") then self.root.reload() end
        local strip = self:progressStrip(job)
        for view in pairs(self.windows) do
            if view.setProgressStrip and not view.closed and not view.no_progress_strip then view:setProgressStrip(strip) end
        end
    end)
    return self
end

function Screens:rootState(key)
    local account = self.app.session:accountKey()
    self.states[account] = self.states[account] or {}
    local states = self.states[account]
    states[key] = states[key] or {}
    return states[key]
end

function Screens:progressStrip(job)
    if self.app.download:isPaused() or job and job.progress.paused then return end
    if not job or (job.state ~= "running" and job.state ~= "queued") then
        local run = self.app.download.running
        job = run and run.job
    end
    if not job or (job.state ~= "running" and job.state ~= "queued") then return end
    local n = 0
    for _ in pairs(job.progress.done) do n = n + 1 end
    return {text = string.format("%s · %s · %d / %d", job.state == "running" and "下载中" or "等待下载",
        Meta.workTitle(job.spec.meta or {}), n, job.progress.total), callback = function() self:openDownloads() end}
end

function Screens:showWindow(view)
    self.download_request = nil
    self.windows[view] = true
    if view.__kovelia_grid then
        -- Child controls can consume input before it reaches the grid's own handlers.
        local handle = view.handleEvent
        view.handleEvent = function(grid, event)
            local name = event.handler
            if name == "onGesture" and event.args[1].ges ~= "hold_release"
                or name == "onKeyPress" or name == "onKeyRepeat" or name == "onShowingReader" then
                self.download_request = nil
            end
            return handle(grid, event)
        end
    end
    if view._menuZones then
        view.open_window = function(widget) return self:showWindow(widget) end
        view.show_menu = function(ges, swipe)
            local ui = self.host and self.host.ui
            local menu = ui and ui.menu
            if not menu or not menu.onShowMenu then return false end
            if swipe and (menu.activation_menu == "tap" or ges.direction ~= "south")
                or not swipe and menu.activation_menu == "swipe" then return false end
            self.download_request = nil
            menu:onShowMenu(menu._getTabIndexFromLocation and menu:_getTabIndexFromLocation(ges))
            return true
        end
        view:_menuZones()
        if not view.no_progress_strip then view:setProgressStrip(self:progressStrip()) end
        local close = view.on_close
        view.on_close = function()
            self.windows[view] = nil
            if self.root == view then self.root, self.host = nil, nil end
            if close then close() end
            self.app.covers:wake()
            self.app.points:drop(view)
        end
    end
    UIManager:show(view)
    return view
end

function Screens:showRoot(view)
    local old = self.root
    self.root = view
    self:showWindow(view)
    if old and old ~= view then old:close() end
    return view
end

function Screens:hasOpenWindows()
    for _, entry in ipairs(UIManager._window_stack) do if self.windows[entry.widget] then return true end end
    return false
end

function Screens:dismissOverlays()
    self.generation = self.generation + 1
    self.open_request, self.download_request, self.root = nil, nil, nil
    local open = {}
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if self.windows[widget] then open[#open+1] = widget end
    end
    for _, widget in ipairs(open) do
        if widget._menuZones then widget:close() else UIManager:close(widget) end
        self.windows[widget] = nil
    end
end

function Screens:exit()
    self:dismissOverlays()
    self.host, self.login_request = nil, nil
end

-- Before a book opens: which pages to show again once it is closed. Pages opened over a reader have no
-- root below them; closing that reader still leads back to where reading started.
function Screens:remember()
    local pages = {}
    for _, entry in ipairs(UIManager._window_stack) do
        local view = entry.widget
        if self.windows[view] and view.reopen then
            pages[#pages + 1] = {root = view == self.root, reopen = view.reopen, list = view.list_state and view.list_state()}
        end
    end
    if not pages[1] or not pages[1].root then return end
    local manager = package.loaded["apps/filemanager/filemanager"]
    local chooser = manager and manager.instance and manager.instance.file_chooser
    self.back = {pages = pages, account = self.app.session:accountKey(), dir = chooser and chooser.path or self.back and self.back.dir}
end

function Screens:returnFromReader()
    local back = self.back
    self.back = nil
    if not self.app:account() then return self:open() end
    if not back or back.account ~= self.app.session:accountKey() then
        self:dismissOverlays()
        return self:openShelf("reading")
    end
    self:dismissOverlays()
    for _, page in ipairs(back.pages) do
        self.restoring = page.list
        page.reopen(self)
        self.restoring = nil
    end
end

function Screens:nav(active)
    return {active = active, items = {
        {key = "shelf", text = "书架", callback = function() self:openShelf() end},
        {key = "discover", text = "发现", callback = function() self:openDiscover() end},
        {key = "settings", text = "我的", callback = function() self:openSettings() end},
    }}
end

function Screens:rootActions(on_refresh)
    return {
        {key = "search", text = "搜索", icon = "appbar.search", callback = function() self:openSearch(self.root.search_kind) end},
        {key = "refresh", text = "刷新", icon = "refresh", callback = on_refresh},
        {key = "close", text = "×", icon = "close", callback = function() self:exit() end},
    }
end

function Screens:offlineNotice(stale, fetched_at)
    if self.app:isOffline() or stale then return {text = Messages.offline(fetched_at, self.app.clock())} end
end

-- Position in the window stack; 0 when a full-screen window covers the view.
local function depth_of(view)
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if widget == view then return i end
        if widget.covers_fullscreen then return 0 end
    end
    return 0
end

function Screens:schedulePoints(view, books, shown)
    local page, list, account, refs = view.page, view.books, self.app:account(), {}
    for i, book in ipairs(books) do refs[i] = book.ref end
    if self.app:isOffline() then return end
    self.app.points:show{id = view, refs = refs, shown = shown,
        alive = function() return not view.closed and page == view.page and list == view.books and account == self.app:account() end,
        on_update = function() view:refreshHeads(depth_of(view) > 0) end}
end

function Screens:scheduleCovers(view, books, priorities)
    local page, list, account = view.page, view.books, self.app:account()
    local function alive() return not view.closed and page == view.page and list == view.books and account == self.app:account() end
    local covers = self.app.covers
    view.after_paint = #books > 0 and function() covers:onPaint(view) end or nil
    covers:schedule{id = view, books = books, priorities = priorities, alive = alive,
        depth = function() return depth_of(view) end,
        on_update = function(changed) if alive() then view:refreshCovers(changed) end end}
end

function Screens:info(text) return self:showWindow(require("ui/widget/infomessage"):new{text = text}) end
function Screens:error(err) return self:info(Messages.text(err)) end
function Screens:notify(text)
    return self:showWindow(require("ui/widget/notification"):new{text = text, toast = true, timeout = 3})
end

-- items: Rows items; `more` marks one that leads to further choices. buttons: {text, callback, primary}
-- side by side above them.
function Screens:menu(title, items, caption, buttons)
    local view
    for _, item in ipairs(items) do
        local callback = item.callback
        item.plain = not item.more
        if callback then item.callback = function() view:close(); callback() end end
    end
    view = Sheet:new{title = title, rows = items, caption = caption, buttons = buttons}
    return self:showWindow(view)
end

function Screens:choose(title, choices, current, on_pick)
    local items, chosen = {}, nil
    for i, choice in ipairs(choices) do
        local on = choice.value == current
        if on then chosen = i end
        items[i] = {text = choice.text, bold = on, value = on and "✓" or nil,
            callback = function() if not on then on_pick(choice.value) end end}
    end
    local view = self:menu(title, items)
    if chosen then view:goToIndex(chosen) end
    return view
end

function Screens:confirm(text, on_yes, opts)
    local account, generation = self.app:account(), self.generation
    return self:showWindow(require("ui/widget/confirmbox"):new{text = text, ok_text = opts and opts.ok_text or "确定",
        cancel_text = opts and opts.cancel_text or "取消", ok_callback = function()
            if generation == self.generation and account == self.app:account() then on_yes() end
        end})
end

function Screens:input(title, value, hint, on_submit, opts)
    opts = opts or {}
    local dialog, generation = nil, self.generation
    local class = opts.fields and require("ui/widget/multiinputdialog") or require("ui/widget/inputdialog")
    dialog = class:new{title = title, input = value or "", input_hint = hint, fields = opts.fields,
        text_type = opts.password and "password" or "text", allow_newline = false,
        buttons = {{
            {text = "取消", id = "close", callback = function() UIManager:close(dialog) end},
            {text = opts.submit or "确定", id = "submit", is_enter_default = true, callback = function()
                if generation ~= self.generation then return end
                local text = opts.fields and dialog:getFields() or dialog:getInputText()
                UIManager:close(dialog)
                on_submit(text)
            end},
        }}}
    self:showWindow(dialog)
    dialog:onShowKeyboard()
    return dialog
end

function Screens:loginDialog(on_done)
    local session = self.app.session
    if session:isTransitioning() then return self:notify(Messages.text("VERIFYING")) end
    return self:input("登录 Novelia", nil, nil, function(fields)
        local username, password = fields[1]:match("^%s*(.-)%s*$"), fields[2]
        if username == "" or password == "" then return self:error("CREDENTIALS_REQUIRED") end
        if session:isTransitioning() then return self:notify(Messages.text("VERIFYING")) end
        local generation, request = self.generation, {}
        self.login_request = request
        self:notify("正在登录…")
        session:login(username, password, function(ok, err)
            if request ~= self.login_request then return end
            self.login_request = nil
            if not ok then
                if generation == self.generation then self:error(err) end
            elseif on_done then on_done() end
        end)
    end, {submit = "登录", fields = {{text = "", hint = "用户名"}, {text = "", hint = "密码", text_type = "password"}}})
end

local function cachedTocNotice(book)
    return {text = string.format("目录未能更新，当前显示已缓存的 %d 话", #book.toc.chapters)}
end

-- Catalog cache probes are synchronous. A later request (including a page append) owns the viewport;
-- the earlier request can still populate the account cache but must not rewind the page.
function Screens:load(view, request, render, opts)
    opts = opts or {}
    local account, generation = self.app:account(), self.generation
    local id = (view.request_id or 0) + 1
    view.request_id, view.loading = id, true
    local function live()
        return not view.closed and id == view.request_id and generation == self.generation and account == self.app:account()
    end
    local function deliver(value, err, meta, probe)
        if not live() then return end
        meta = meta or {}
        if not probe then view.loading = false end
        if probe and not value then return end
        local failure = err or meta.error
        if probe and failure and failure.code == "NOT_CACHED" then failure = nil end
        local notice = self:offlineNotice(meta.stale and not probe, meta.fetched_at)
        if value and value.toc and meta.stale and not self.app:isOffline() then notice = cachedTocNotice(value) end
        if value and value.offline_fallback then notice = {text = "离线 · 仅显示已下载内容"} end
        if failure and not notice then notice = {text = Messages.text(failure)} end
        if not value then
            if opts.append and view.__kovelia_grid then view:releaseTail() else view.advance_pending = nil end
            notice = notice or {text = Messages.text(err)}
            notice.action, notice.callback = "重试", opts.retry
            if not view.has_data then
                view.empty_title, view.empty_text, view.empty_action = "加载失败", Messages.text(err), nil
                view:refreshBody()
            end
        elseif value.toc or meta.partial or not (failure and view.has_data) then
            render(value, meta)
            view.has_data = not view.books or #view.books > 0 or view.lead ~= nil
        else view.advance_pending = nil end
        view:setNotice(notice)
    end
    if not account then return deliver(nil, self.app.account_error) end
    if not opts.local_only and not opts.refresh and not self.app:isOffline() then
        local fresh = false
        request(function(v, e, m)
            fresh = v and not e and opts.max_age and m and not m.error and m.fetched_at
                and self.app.catalog.clock() - m.fetched_at <= opts.max_age
            deliver(v, e, m, not fresh)
        end, {cache_only = true, probe = true})
        if fresh then return end
    end
    if live() then request(deliver, {cache_only = self.app:isOffline()}) end
end

function Screens:loadWork(view, ref, refresh, render, context)
    local app, catalog = self.app, self.app.catalog
    self:load(view, function(done, opts)
        opts.max_age = refresh and 0 or catalog.MAX_AGE.detail
        local function loaded(book, err, meta)
            if not book and err and (err.code == "NETWORK_OFFLINE" or opts.cache_only and err.code == "NOT_CACHED") then
                local local_book, e = app.reading:offlineBook(app:account(), ref)
                if local_book then return done(local_book, nil, {cached = true}) end
                if e and e.code ~= "NOT_CACHED" then return done(nil, e) end
            end
            done(book, err, meta)
        end
        if context and context.detail and context.ref.key == ref.key and context.toc and context.toc.volumes
            and (opts.cache_only or not catalog:needsRefresh(context)) then
            return done(context, nil, {cached = true})
        end
        catalog:freshDetail(ref, loaded, opts)
    end, function(book, meta)
        if book.toc then app.history:markSeen(ref.key, #book.toc.chapters, not meta.cached) end
        render(book)
    end, {refresh = refresh, local_only = true, retry = view.reload})
end

function Screens:fullText(title, text)
    return self:showWindow(require("ui/widget/textviewer"):new{title = title, text = text})
end

function Screens:bookView(options)
    options.on_select = function(book) self:openDetail(book.ref) end
    options.on_hold = options.on_hold or function(book) self:bookMenu(book) end
    if not options.card and not options.cover_grid and options.tab ~= "rank" then
        options.card = function(book)
            book.points = self.app.points:get(book.ref)
            return Browse.catalog(book)
        end
        options.schedule_points = function(...) self:schedulePoints(...) end
    end
    options.card = options.card or Browse.catalog
    options.covers, options.density = self.app.covers, self.app:uiPref("grid_density")
    options.schedule_covers = function(...) self:scheduleCovers(...) end
    return Grid:new(options)
end

-- Website pages and device pages have different capacities. Append to the mounted list, keeping
-- its records and advancing only for an explicit page turn, never for a Grid prefetch.
function Screens:bookList(view, request, options)
    options = options or {}
    local pages, last, restored, fetch = {}, -1, self.restoring, nil
    self.restoring = nil
    local anchor = restored and restored.anchor
    local function next_page(_, explicit)
        if not view.loading then fetch(last + 1, explicit ~= false) end
    end
    local function place(page, result, meta)
        -- A cache hit and its refresh replace the same website page, never append it twice.
        local chunk = {more = not options.single_page and (result.has_more or meta.has_more)}
        for _, book in ipairs(result.items or result) do
            book.ref = book.ref or Identity.book(book.kind, book.provider_id, book.novel_id)
            if not options.include or options.include(book) then chunk[#chunk+1] = book end
        end
        pages[page] = chunk
        if not chunk.more then
            for i = page + 1, last do pages[i] = nil end
            last = page
        else last = math.max(last, page) end
        local books, old_size = {}, 0
        local seen = {}
        for i = 0, last do
            if i == page then old_size = #books end
            for _, book in ipairs(pages[i]) do
                if not seen[book.ref.key] then
                    books[#books+1] = book
                    seen[book.ref.key] = true
                end
            end
        end
        local lead = options.prepare and options.prepare(books, old_size + 1)
        view.on_next = pages[last].more and next_page or nil
        local none = view.no_match
        view.empty_title = options.empty or "暂无内容"
        view.empty_text, view.empty_action = none and none.text or "", none and none.action
        if page == 0 then view.advance_pending = nil end
        view:updateBooks(books, anchor, true, page == 0, lead)
        anchor = nil
    end
    fetch = function(page, advance, refresh)
        if view.closed then return end
        local function render(result, meta)
            place(page, result, meta)
            advance = false
        end
        self:load(view, function(done, opts) request(page, done, opts) end, render,
            {append = page > last, local_only = options.local_only, max_age = options.max_age, refresh = refresh,
                retry = function() view.advance_pending = advance; fetch(page, advance, true) end})
    end
    view.reload = function() fetch(0, false, true) end
    -- Website lists come back as they were. Device lists are read again: reading changed them.
    view.list_state = function()
        return {anchor = view:_anchor(), pages = options.keep and last >= 0 and pages or nil, last = last}
    end
    if restored and restored.pages then
        pages, last = restored.pages, restored.last
        place(last, pages[last], {has_more = pages[last].more})
        view.has_data = #view.books > 0
    else fetch(0) end
    return view
end

function Screens:downloadTitle(book)
    local chars = require("util").splitToChars(Meta.workTitle(book))
    if #chars > 24 then return table.concat(chars, "", 1, 23) .. "…" end
    return table.concat(chars)
end

function Screens:cardDownload(book)
    local app, ref = self.app, book.ref
    if app:isOffline() or ref.kind == "web" and book.total == 0 or ref.kind == "wenku" and book.volumes_count == 0 then return end
    local owner = UIManager._window_stack[#UIManager._window_stack].widget
    return function()
        local request, account, generation = {}, app:account(), app.session.generation
        local list, page, turn = owner.request_id, owner.page, owner.page_generation
        self.download_request = request
        local function live()
            local top = UIManager._window_stack[#UIManager._window_stack]
            return self.download_request == request and account == app:account() and generation == app.session.generation
                and not app.session:isTransitioning() and not app:isOffline() and top and top.widget == owner
                and not owner.closed and list == owner.request_id and page == owner.page and turn == owner.page_generation
        end
        if not live() then return end
        local function loaded(detail, err, meta)
            if not live() then return end
            if not detail then return self:error(err) end
            local picker = require("kovelia.ui.screens.detail").openDownload(self, detail)
            local notice = detail.toc and meta and meta.stale and cachedTocNotice(detail)
            if not picker then return self:notify(notice and notice.text or "没有可下载的内容") end
            if notice then picker:setNotice(notice) end
        end
        local cached = app.catalog:cachedDetail(ref)
        if cached and not app.catalog:needsRefresh(cached) then return loaded(cached) end
        app.catalog:freshDetail(ref, loaded)
    end
end

function Screens:bookMenu(book, remove)
    local ref, items = book.ref, {}
    local progress = self.app:account():getProgress(ref.key)
    if self:resumeTarget(progress) then
        items[#items+1] = {text = "继续阅读", callback = function() self:resumeBook(book) end}
    end
    if book.downloaded then
        items[#items+1] = {text = "阅读", callback = function() self:readDownloaded(ref) end}
    end
    items[#items+1] = {text = "详情", callback = function() self:openDetail(ref) end}
    if ref.kind == "web" then items[#items+1] = {text = "目录", callback = function() self:openToc(ref, book) end} end
    local download = self:cardDownload(book)
    if download then items[#items+1] = {text = "下载", callback = download} end
    if remove then items[#items+1] = {text = "移出", callback = remove} end
    local card = book.progress and Browse.shelf(book, "reading") or Browse.catalog(book)
    return self:menu(Meta.workTitle(book), items, book.progress and card.left or card.right or card.badge or card.caption)
end

-- Shelf rendering needs only the logical target. Check the file on activation.
function Screens:resumeTarget(progress)
    return self.app.history:resumeTarget(progress)
end

-- A chapter last read in the original is continued there, whatever the settings say.
function Screens:resumesOriginal(progress)
    local id = progress and progress.kind == "web" and progress.position and progress.position.pub_id
    local pub = id and self.app:account():getPublication(id)
    return pub ~= nil and pub ~= false and pub.profile_key == Language.original("web").key
end

function Screens:conflictText(ref, conflict)
    local toc = self.app:account():getTocState(ref.key)
    local function chapter(id)
        local n = toc and Toc.ordinalOf(toc, id)
        return n and ("第 " .. n .. " 话") or tostring(id)
    end
    return "网站记录在" .. chapter(conflict.site_chapter) .. "，本机在" .. chapter(conflict.local_chapter)
end

function Screens:resolveConflict(book, conflict, on_opened, on_change)
    local ref, sync = book.ref, self.app.sync
    self.open_request = nil
    local current = sync:conflict(ref)
    if not current or current.site_chapter ~= conflict.site_chapter then
        if on_change then on_change() end
        if not current then return self:info("没有需要处理的进度差异") end
    end
    return self:menu(self:conflictText(ref, current), {
        {text = "用本机进度继续", callback = function()
            local ok, err = sync:resolveUseLocal(ref, current.site_chapter)
            if on_change then on_change() end
            if not ok then
                local latest = err.code == "NO_CONFLICT" and sync:conflict(ref)
                if latest and latest.site_chapter ~= current.site_chapter then
                    return self:resolveConflict(book, latest, on_opened, on_change)
                end
                return self:error(err)
            end
            local target = self:resumeTarget(self.app:account():getProgress(ref.key))
            if not target then return self:error("NOT_CACHED") end
            self:_resume(book, target, on_opened, false, nil, on_change)
        end},
        {text = "改用网站进度", callback = function()
            self:_resume(book, current.site_chapter, on_opened, false, current, on_change)
        end},
    })
end

function Screens:readDownloaded(ref, scope)
    local book, e = self.app.reading:offlineBook(self.app:account(), ref, scope)
    if not book then return self:error(e) end
    return self:readTarget(book, book.first_downloaded)
end

-- Explicit chapter/volume taps use the displayed catalog, not the shelf's offline resume target.
-- original: a web work without any translation, read in Japanese without changing the settings.
function Screens:readTarget(book, target, original)
    return self:_resume(book, target, nil, true, nil, nil, original)
end

local function missingTranslation(screens, detail, settings, code, retry)
    local choices = {{text = "读日文原文", callback = function() retry() end}}
    for _, name in ipairs(Language.alternatives(detail.counts, settings)) do
        choices[#choices + 1] = {text = "改用 " .. Meta.translators[name], callback = function() retry(name) end}
    end
    choices[#choices + 1] = {text = "取消", callback = function() end}
    screens:menu(Messages.text(code), choices)
end

function Screens:_resume(book, target, on_opened, explicit, resolving_conflict, on_change, original)
    local app, ref = self.app, book.ref
    local account, generation, view = app:account(), self.generation, nil
    local session_generation = app.session.generation
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if self.windows[widget] and widget._menuZones then view = widget; break end
    end
    local request = {}
    -- Over an open reader its own place counts: the last checkpoint may be older.
    local reader = explicit and self.reader_at and self.reader_at()
    local before = explicit and ref.kind == "web" and (reader and reader.book_key == ref.key and reader or account:getProgress(ref.key))
    local navigation = ReaderPort.navigate()
    self.open_request, self.download_request = request, nil
    local function live()
        return self.open_request == request and navigation == ReaderPort.navigation() and generation == self.generation and account == app:account()
            and session_generation == app.session.generation and not app.session:isTransitioning() and (not view or not view.closed)
    end
    local function open(detail, err, meta)
        if not live() then return end
        if not detail then return self:error(err) end
        local fresh_site = meta and not meta.cached and detail.detail.last_read_chapter_id
        if resolving_conflict and Identity.validId(fresh_site) and fresh_site ~= resolving_conflict.site_chapter then
            local updated, e = app.sync:observeProgress(ref, fresh_site, resolving_conflict.site_chapter)
            if e then return self:error(e) end
            if on_change then on_change() end
            if updated then return self:resolveConflict(detail, updated, on_opened, on_change) end
            self:notify("网站进度已与本机一致")
            resolving_conflict, target = nil, fresh_site
        end
        local conflict = not explicit and not resolving_conflict and ref.kind == "web" and not app:isOffline() and app.sync:conflict(ref)
        if conflict then return self:resolveConflict(book, conflict, on_opened, on_change) end
        local opts = {foreground = true, downloaded = detail.offline_fallback, profile = original and Language.original("web") or nil}
        local progress = not explicit and not resolving_conflict and account:getProgress(ref.key)
        if progress and progress.chapter_id == target and self:resumesOriginal(progress) then opts.profile = Language.original("web") end
        local candidate, ready
        -- Only a wait long enough to notice gets a window; tapping it away gives the open up.
        local wait, shown
        local function waited()
            UIManager:unschedule(wait)
            if shown then shown.dismiss_callback = nil; UIManager:close(shown); shown = nil end
        end
        wait = function()
            if not live() then return end
            local name = ref.kind == "wenku" and Volume.labelOf(detail.detail, target)
            shown = require("ui/widget/infomessage"):new{text = (name and "正在下载 " .. name or "正在打开") .. "…\n点一下取消", dismiss_callback = function()
                shown = nil
                if self.open_request == request then self.open_request = nil end
                if opts.job then app.bus:cancel(opts.job) end
            end}
            self.windows[shown] = true
            UIManager:show(shown)
        end
        opts.on_job = function(job) opts.job = job end
        -- Retry inside this request so the original target, account and pending conflict still apply.
        local function retry(name)
            if not live() then return end
            if name then
                local settings, se = app:resolveLanguageChange({first_translator = name})
                if not settings then return self:error(se) end
                local profile, pe = app.reading:profile(detail, nil, settings)
                if not profile then return self:error(pe) end
                candidate, opts.profile = settings, profile
            else
                candidate, opts.profile = nil, Language.original("web")
            end
            UIManager:scheduleIn(0.4, wait)
            app.reading:openChapter(detail, target, opts, ready)
        end
        ready = function(pub, e)
            waited()
            if not live() then return end
            if not pub then
                if e and ref.kind == "web" and (e.code == "NO_CHAPTER_TRANSLATION" or e.code == "NO_SELECTED_TRANSLATION") then
                    return missingTranslation(self, detail.detail, candidate or app:languageSettings(), e.code, retry)
                end
                return self:error(e)
            end
            -- The host restores the exact position on the same revision. A chapter jump there
            -- would rewind it to the start; a different revision only inherits the chapter id.
            progress = not explicit and account:getProgress(ref.key)
            local position = progress and progress.position
            local restored = position and position.pub_id == pub.pub_id and progress.chapter_id == target
                and (not position.revision or position.revision == pub.revision) and position.xpointer
            if resolving_conflict and (pub.book_key ~= ref.key or not pub.chapter_index[target] or not app.library:exists(pub.path)) then
                return self:error("NOT_CACHED")
            end
            if candidate then
                local saved, se = app:setLanguageSettings(candidate, nil, opts.profile)
                if not saved then return self:error(se) end
            end
            if resolving_conflict then
                local site, se = app.sync:resolveUseSite(ref, target)
                if not site then return self:error(se) end
                if on_change then on_change() end
            end
            -- A jump moves the place to continue from; the reading panel offers the way back.
            local left = before and before.chapter_id and before.chapter_id ~= target and before.chapter_id
            self:remember()
            self:exit()
            ReaderPort.open(pub, {user = true, arrived = left and function() app:leftAt(ref.key, left) end or nil,
                context = (detail.toc or ref.kind == "wenku") and detail or nil,
                chapter_id = ref.kind == "web" and not restored and target or nil})
            if on_opened then on_opened(pub) end
        end
        if not explicit and app:isOffline() then
            local pub, e, profile = app.reading:offlinePublication(account, detail, target, progress and progress.position)
            if not pub and e.code == "NOT_CACHED" then return self:info(Messages.text(e) .. " · 当前语言未下载或文件不存在") end
            detail.fixed_profile = profile
            return ready(pub, e)
        end
        UIManager:scheduleIn(0.4, wait)
        if ref.kind == "web" then app.reading:openChapter(detail, target, opts, ready)
        else app.reading:openWenku(detail, target, opts, ready) end
    end
    if explicit then return open(book) end
    local cached = app.catalog:cachedDetail(ref)
    if cached then return open(cached) end
    if app:isOffline() then return open({ref = ref, detail = book.detail or book}) end
    if resolving_conflict then return app.catalog:webDetail(ref, open, {resolving_conflict = true}) end
    app.catalog:freshDetail(ref, open)
end

function Screens:resumeBook(book, on_opened)
    local ref = book.ref
    local conflict = ref.kind == "web" and not self.app:isOffline() and self.app.sync:conflict(ref)
    if conflict then return self:resolveConflict(book, conflict, on_opened) end
    local target = self:resumeTarget(self.app:account():getProgress(ref.key))
    if not target then return self:error("NO_CHAPTER") end
    return self:_resume(book, target, on_opened)
end

function Screens:open()
    self:dismissOverlays()
    local store, err = self.app:account()
    if not store then return self:error(err) end
    local recent, e = store:listRecentProgress(1)
    if not recent then return self:error(e) end
    if #recent == 0 then return self:openDiscover("web") end
    return self:openShelf("reading")
end

local function page(view, reopen)
    if view then view.reopen = reopen end
    return view
end
function Screens:openShelf(tab)
    local view = require("kovelia.ui.screens.shelf").open(self, tab)
    -- The book just read moves to the top of this tab.
    if view and view.tab == "reading" then view.list_state = nil end
    return page(view, function(screens) return screens:openShelf(view.tab) end)
end
function Screens:openDiscover(tab)
    local view = require("kovelia.ui.screens.discover").open(self, tab)
    return page(view, function(screens) return screens:openDiscover(view.tab) end)
end
function Screens:openSearch(kind) return require("kovelia.ui.screens.search").open(self, kind) end

-- tags: the site's words of one work; tag: the one to start with.
function Screens:openTag(kind, tags, tag)
    local Search, list = require("kovelia.ui.screens.search"), {tag}
    for _, other in ipairs(tags) do if other ~= tag and Search.isTag(other) then list[#list+1] = other end end
    return Search.open(self, kind, nil, {list = list, on = {[tag] = true}})
end
function Screens:openDetail(ref)
    return page(require("kovelia.ui.screens.detail").open(self, ref), function(screens) return screens:openDetail(ref) end)
end
function Screens:openToc(ref, book)
    return page(require("kovelia.ui.screens.toc").open(self, ref, book), function(screens) return screens:openToc(ref) end)
end
function Screens:openDownloads()
    return page(require("kovelia.ui.screens.downloads").open(self), Screens.openDownloads)
end
function Screens:openDownloadedFiles(key)
    return page(require("kovelia.ui.screens.downloads").openFiles(self, key), function(screens) return screens:openDownloadedFiles(key) end)
end
function Screens:openSettings()
    return page(require("kovelia.ui.screens.settings").open(self), Screens.openSettings)
end
function Screens:openComments(...) return require("kovelia.ui.screens.comments").open(self, ...) end

return Screens
