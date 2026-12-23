local Browse = require("kovelia.domain.browse")
local Identity = require("kovelia.domain.identity")
local Language = require("kovelia.domain.language")
local Meta = require("kovelia.domain.novelia_meta")
local Shelf = {}

local tabs = {{"reading", "在读"}, {"follow", "追更"}, {"favorites", "收藏"}, {"downloaded", "已下载"}}
local function selector(screens, key, title, choices, current, change)
    local label = title
    for _, option in ipairs(choices) do if option.value == current then label = option.text end end
    return {key = key, text = label, non_default = choices[1].value ~= current,
        callback = function() screens:choose(title, choices, current, change) end}
end

local Downloads = require("kovelia.ui.screens.downloads")

local function remove_favorite(screens, view, book)
    local sync = screens.app.sync
    screens:confirm("取消收藏《" .. Meta.workTitle(book) .. "》？", function()
        local id, err = sync:setFavorite(book.ref, nil)
        if not id then return screens:error(err) end
        sync:flush(function() if not view.closed then view.reload() end end)
    end, {ok_text = "取消收藏"})
end

local function downloads(app, done)
    local store = app:account()
    local summary, err = store:storageSummary()
    if not summary then return done(nil, err) end
    local pubs, e = store:allPublications()
    if not pubs then return done(nil, e) end
    local books, seen = {}, {}
    for _, pub in ipairs(pubs) do
        local key = pub.book_key
        if not seen[key] and (pub.archived or pub.pinned) then
            seen[key] = true
            local counts, ref = summary.by_book[key], Identity.fromKey(key)
            local storage = counts.archived_count > 0 and ("保留 " .. counts.archived_count .. " 个文件")
                or Downloads.size(counts.downloaded_bytes)
            books[#books+1] = {kind = ref.kind, ref = ref, provider_id = ref.provider_id, novel_id = ref.novel_id,
                title = pub.work_title, storage = storage, archived_count = counts.archived_count > 0 and counts.archived_count or nil,
                downloaded = true, pinned = counts.pinned_count > 0}
        end
    end
    local projected, pe = app.history:projectProgress(books)
    if not projected then return done(nil, pe) end
    for _, book in ipairs(books) do
        if not book.progress then
            local cached = app.catalog:cachedDetail(book.ref)
            local d = cached and cached.detail or {}
            book.title_zh, book.title_jp, book.cover, book.type = d.title_zh, d.title_jp, d.cover, d.type
            book.total = cached and cached.toc and #cached.toc.chapters
            book.volumes_count = cached and cached.volumes_count
        end
        if not book.title_zh and not book.title_jp then book.title_zh = book.title end
    end
    done(books)
end

local function mark_updates(app, books)
    local seen = app:account():listSeen() or {}
    for _, book in ipairs(books) do
        if not book.title_zh and not book.title_jp then book.title_zh = book.title end
        local previous = seen[book.ref.key]
        book.new_k = previous and book.total and book.total > previous and book.total-previous or nil
    end
end

local function reading(screens, view, mode)
    local app = screens.app
    local function prepare(books, first)
        if first > 1 and mode == "merged" then
            table.sort(books, function(a, b)
                local left, right = a.last_read_at or 0, b.last_read_at or 0
                if left == right then return a.ref.key < b.ref.key end
                return left > right
            end)
        end
        mark_updates(app, books)
        for _, book in ipairs(books) do
            if book.target and (not app:isOffline() or book.resume_covered) then
                local subtitle = Browse.shelf(book, "reading").left
                local profile = book.resume_profile_key and Language.fromKey(book.kind, book.resume_profile_key)
                local language = (profile or app:languageSettings()).mode
                -- A chapter last read in the original reopens in it; the settings do not describe that.
                local pub_id = not profile and book.kind == "web" and book.progress.position and book.progress.position.pub_id
                local last = pub_id and app:account():getPublication(pub_id)
                if last and last.profile_key == Language.original("web").key then language = "ja" end
                for _, pair in ipairs(Meta.modes) do if pair[1] == language then language = pair[2] end end
                local conflict = book.kind == "web" and not app:isOffline() and app.sync:conflict(book.ref)
                local function resume() screens:resumeBook(book) end
                return {book = book, subtitle = subtitle .. "    " .. language, callback = resume,
                    conflict = conflict, on_conflict = resume, conflict_text = conflict and screens:conflictText(book.ref, conflict)}
            end
        end
    end
    return screens:bookList(view, function(page, done, opts)
        opts.page = page
        -- Local history is already included in full on page zero.
        if page > 0 and mode == "merged" then
            app.history:readingList("site", opts, function(items, err, meta)
                if not items then return done(nil, err) end
                local extra = {}
                for _, book in ipairs(items) do if book.site_only then extra[#extra+1] = book end end
                done(extra, nil, meta)
            end)
        else app.history:readingList(mode, opts, done) end
    end, {prepare = prepare, empty = "还没有阅读记录", max_age = app.catalog.MAX_AGE.history, local_only = mode == "local"})
end

function Shelf.open(screens, tab)
    local app, state = screens.app, screens:rootState("shelf")
    local signed = app.session:isSignedIn()
    tab = tab or state.tab or "reading"
    state.tab = tab
    local view, chips, filters
    chips = {}
    for _, item in ipairs(tabs) do
        chips[#chips+1] = {key = item[1], text = item[2], active = item[1] == tab, callback = function() screens:openShelf(item[1]) end}
    end
    local function change(key)
        return function(value) state[key] = value; screens:openShelf(tab) end
    end
    local kind, mode = state.kind or "web", signed and (state.mode or "merged") or "local"
    local folder, sort = state[kind] or "all", state.sort or "update"
    if tab == "reading" then
        local choices = {{text = "本机和网站", value = "merged"}, {text = "本机", value = "local"}, {text = "网站", value = "site"}}
        filters = {signed and selector(screens, "mode", "阅读记录", choices, mode, change("mode"))
            or {key = "mode", text = "本机", action = true}}
    elseif tab == "favorites" and signed then
        filters = {
            selector(screens, "kind", "收藏类型", {{text = "网络小说", value = "web"}, {text = "文库", value = "wenku"}}, kind, change("kind")),
            {key = "folder", text = folder == "all" and "全部收藏夹" or app.catalog:folderName(kind, folder) or "收藏夹",
                max_width = 260, non_default = folder ~= "all", callback = function()
                    app.catalog:folders(function(folders, e)
                        if view.closed then return end
                        if not folders then return screens:error(e) end
                        local choices = {{text = "全部", value = "all"}}
                        for _, f in ipairs(folders[kind]) do choices[#choices+1] = {text = f.title, value = f.id} end
                        screens:choose("收藏夹", choices, folder, change(kind))
                    end, {max_age = app.catalog.MAX_AGE.folders, cache_only = app:isOffline()})
                end},
            selector(screens, "sort", "排序", {{text = "更新时间", value = "update"}, {text = "收藏时间", value = "create"}},
                sort, change("sort")),
        }
    elseif tab == "downloaded" then
        filters = {{key = "manage", text = "管理", action = true, right = true, callback = function() screens:openDownloads() end}}
    end
    local function hold(book)
        local remove
        if tab == "favorites" and signed and app.sync:canWriteFavorites() then
            remove = function() remove_favorite(screens, view, book) end
        elseif tab == "downloaded" and book.pinned then
            remove = function() Downloads.remove(screens, book.ref.key, Meta.workTitle(book), view.reload) end
        end
        screens:bookMenu(book, remove)
    end
    local login = tab == "favorites" and not signed
    view = screens:bookView{title = "书架", card = Browse.shelf, tab = tab, nav = screens:nav("shelf"),
        defer_layout = tab == "reading", actions = screens:rootActions(function() if view.reload then view.reload() else screens:openShelf(tab) end end),
        segments = chips, filters = filters, on_hold = hold, notice = screens:offlineNotice(),
        search_kind = tab == "favorites" and kind or "web", empty_title = login and "登录 Novelia 后查看收藏" or "正在加载…",
        empty_action = login and {text = "登录", callback = function() screens:loginDialog() end} or nil,
        empty_text = ""}
    if tab == "downloaded" then
        local jobs, waiting = app.download:viewJobs() or {}, 0
        for _, job in ipairs(jobs) do if job.state ~= "done" then waiting = waiting + 1 end end
        view.no_match = waiting > 0 and {text = "有 " .. waiting .. " 个下载还没有完成。",
            action = {text = "查看下载", callback = function() screens:openDownloads() end}}
            or {text = "在作品详情里点「下载」，断网时也能读。"}
    end
    if tab == "reading" then
        -- A synchronous local or cached answer can populate the very first layout.
        reading(screens, view, mode)
        if not view._viewport then view:rebuild() end
    end
    screens:showRoot(view)
    if login or tab == "reading" then return view end
    if tab == "follow" then
        return screens:bookList(view, function(_, done, opts) app.history:followUpdates(opts, done) end,
            {local_only = not signed, empty = "暂无新章节"})
    end
    if tab == "favorites" then
        return screens:bookList(view, function(page, done, opts)
            app.catalog:favorites({kind = kind, folder_id = folder, sort = sort, page = page}, function(result, err, meta)
                if not result then return done(nil, err) end
                local items, e = app.history:projectProgress(result.items)
                if not items then return done(nil, e) end
                done(result, nil, meta)
            end, opts)
        end, {empty = "暂无收藏", prepare = function(books, first)
            if kind == "web" then return mark_updates(app, books) end
            for i = first, #books do
                local book = books[i]
                local cached = app.catalog:cachedDetail(book.ref)
                book.volumes_count = cached and cached.volumes_count
            end
        end, include = function(book)
            local pending = app.sync:pendingFavorite(book.ref)
            return not pending or pending.folder_id and (folder == "all" or pending.folder_id == folder)
        end})
    end
    return screens:bookList(view, function(_, done) downloads(app, done) end, {local_only = true, empty = "暂无已下载作品"})
end

return Shelf
