local Identity = require("kovelia.domain.identity")
local Meta = require("kovelia.domain.novelia_meta")
local Shelf = {}

local tabs = {{"reading", "在读"}, {"follow", "追更"}, {"favorites", "收藏"}, {"downloaded", "已下载"}}
local function selector(screens, key, title, choices, current, change, right)
    local label = title
    for _, option in ipairs(choices) do if option.value == current then label = option.text end end
    return {key = key, text = label, right = right, non_default = choices[1].value ~= current,
        callback = function() screens:choose(title, choices, current, change) end}
end

local function size(n)
    if n < 1024 then return n .. " B" end
    if n < 1024 * 1024 then return string.format("%.1f KiB", n / 1024) end
    return string.format("%.1f MiB", n / 1048576)
end

local function remove_download(screens, view, book)
    local app, key = screens.app, book.ref.key
    local store = app:account()
    local preview, err = app.library:removalPreview(store, key)
    if not preview then return screens:error(err) end
    local bytes = 0
    for _, pub in ipairs(preview.delete) do bytes = bytes + pub.bytes end
    local text = string.format("移出《%s》的下载？\n删除 %d 个修订（%s）。\n受保护修订 %d 个（打开中或有标注、书签等），将归档保留。\n本机阅读进度和标注将保留。",
        Meta.workTitle(book), #preview.delete, size(bytes), preview.protected_count)
    screens:confirm(text, function()
        local result, e = app.library:removeBookDownloads(store, key)
        if not result then screens:error(e) end
        view.reload()
    end, {ok_text = "移出"})
end

local function remove_favorite(screens, view, book)
    local sync = screens.app.sync
    screens:confirm("取消收藏《" .. Meta.workTitle(book) .. "》？", function()
        local id, err = sync:setFavorite(book.ref, nil)
        if not id then return screens:error(err) end
        sync:flush(function() if not view.closed then view.reload() end end)
    end, {ok_text = "取消收藏"})
end

-- Older checkpoints may contain the publication caption instead of the work title.
local function fallback(text)
    return text and (text:match("^(.*) — .*$") or text)
end

local function downloads(app, done)
    local store = app:account()
    local summary, err = store:storageSummary()
    if not summary then return done(nil, err) end
    local pubs, e = store:allPublications()
    if not pubs then return done(nil, e) end
    local books, seen, missing = {}, {}, {}
    for _, pub in ipairs(pubs) do
        if (pub.archived or pub.pinned) and not app.library:exists(pub.path) then missing[pub.book_key] = true end
    end
    for _, pub in ipairs(pubs) do
        local key = pub.book_key
        if not seen[key] and (pub.archived or pub.pinned) then
            seen[key] = true
            local counts, ref = summary.by_book[key], Identity.fromKey(key)
            local cached, progress = app.catalog:cachedDetail(ref), store:getProgress(key)
            local d = cached and cached.detail or {}
            local parts = {}
            if missing[key] then parts[#parts+1] = "文件不可用" end
            if counts.archived_count > 0 then parts[#parts+1] = "受保护归档 " .. counts.archived_count end
            if counts.pinned_count > 0 then parts[#parts+1] = "已下载 " .. size(counts.downloaded_bytes) end
            if not progress then parts[#parts+1] = "未读" end
            local title = d.title_zh
            if not title and not d.title_jp then title = fallback(progress and progress.title or pub.title) end
            books[#books+1] = {kind = ref.kind, ref = ref, provider_id = ref.provider_id, novel_id = ref.novel_id,
                title_zh = title,
                title_jp = d.title_jp, cover = d.cover, type = d.type, total = cached and cached.toc and #cached.toc.chapters,
                meta = table.concat(parts, " · "), pinned = counts.pinned_count > 0, progress = progress}
        end
    end
    done(books)
end

local function progress_line(screens, book, seen)
    local app, ref = screens.app, book.ref
    local target = screens:resumeTarget(book.progress)
    local parts, subtitle = {}, nil
    local status = app.history:bookStatus(app:account(), ref.key)
    if status then
        if status.file_missing then parts[#parts+1] = "文件不可用"
        elseif status.has_protected_archive then parts[#parts+1] = "受保护归档"
        elseif status.downloaded then parts[#parts+1] = "已下载" end
    end
    if book.site_only then parts[#parts+1] = "网站记录"
    elseif book.kind == "wenku" then
        local cached = app.catalog:cachedDetail(ref)
        local volumes = cached and cached.detail.volumes or {}
        for i, volume in ipairs(volumes) do
            if volume.volume_id == target then
                book.volume_index, book.volumes_count = i, #volumes
                book.ratio = i / #volumes
            end
        end
        subtitle = book.volume_index and string.format("文库 · 第 %d / %d 卷", book.volume_index, #volumes)
            or ("文库 · " .. (target or "卷次未知"))
        parts[#parts+1] = subtitle
    else
        local n, total = book.ordinal, book.total
        subtitle = string.format("第 %s / %s 话", n or "—", total or "—")
        parts[#parts+1] = "读到 " .. (n or target or "—")
        if seen[ref.key] and total and total > seen[ref.key] then
            book.new_k = total - seen[ref.key]
            parts[#parts+1] = "新 " .. book.new_k
        end
        if n and total and total > 0 then
            book.ratio = n / total
            parts[#parts+1] = math.floor(book.ratio * 100) .. "%"
        end
    end
    if not book.title_zh and not book.title_jp then book.title_zh = fallback(book.title) end
    book.meta = table.concat(parts, " · ")
    if not target then return end
    return subtitle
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
        local seen = app:account():listSeen() or {}
        local language = app:languageSettings().mode
        for _, pair in ipairs(Meta.modes) do if pair[1] == language then language = pair[2] end end
        view.lead = nil
        for _, book in ipairs(books) do
            local subtitle = progress_line(screens, book, seen)
            if not view.lead and subtitle then
                local conflict = book.kind == "web" and not app:isOffline() and app.sync:conflict(book.ref)
                local function resume() screens:resumeBook(book) end
                view.lead = {book = book, subtitle = subtitle .. " · " .. language, callback = resume,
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
    end, {prepare = prepare, empty = "还没有阅读记录", local_only = mode == "local"})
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
        local choices = {{text = "合并", value = "merged"}, {text = "本机", value = "local"}, {text = "网站", value = "site"}}
        filters = {signed and selector(screens, "mode", "阅读记录", choices, mode, change("mode"), true)
            or {key = "mode", text = "本机", action = true, right = true}}
    elseif tab == "favorites" and signed then
        filters = {
            selector(screens, "kind", "收藏类型", {{text = "网络", value = "web"}, {text = "文库", value = "wenku"}}, kind, change("kind")),
            {key = "folder", text = folder == "all" and "全部" or app.catalog:folderName(kind, folder) or "收藏夹",
                right = true, non_default = folder ~= "all", callback = function()
                    app.catalog:folders(function(folders, e)
                        if view.closed then return end
                        if not folders then return screens:error(e) end
                        local choices = {{text = "全部", value = "all"}}
                        for _, f in ipairs(folders[kind]) do choices[#choices+1] = {text = f.title, value = f.id} end
                        screens:choose("收藏夹", choices, folder, change(kind))
                    end, {max_age = app.catalog.MAX_AGE.folders, cache_only = app:isOffline()})
                end},
            selector(screens, "sort", "排序", {{text = "更新时间", value = "update"}, {text = "收藏时间", value = "create"}},
                sort, change("sort"), true),
        }
    elseif tab == "downloaded" then
        filters = {{key = "manage", text = "管理", action = true, right = true, callback = function() screens:openDownloads() end}}
    end
    local function hold(book)
        local remove
        if tab == "favorites" and signed and app.sync:canWriteFavorites() then
            remove = function() remove_favorite(screens, view, book) end
        elseif tab == "downloaded" and book.pinned then remove = function() remove_download(screens, view, book) end end
        screens:bookMenu(book, remove)
    end
    local login = tab == "favorites" and not signed
    view = screens:bookView(tab == "follow" and "rows" or "grid", {title = "书架", tab = tab, nav = screens:nav("shelf"),
        actions = screens:rootActions(function() if view.reload then view.reload() else screens:openShelf(tab) end end),
        chip_rows = {chips}, filters = filters, on_hold = hold, notice = screens:offlineNotice(),
        search_kind = tab == "favorites" and kind or "web", empty_title = login and "登录 Novelia 后查看收藏" or "正在加载…",
        empty_action = login and {text = "登录", callback = function() screens:loginDialog() end} or nil,
        empty_text = login and "" or "正在加载…"})
    screens:showRoot(view)
    if login then return view end
    if tab == "reading" then return reading(screens, view, mode) end
    if tab == "follow" then
        return screens:bookList(view, function(_, done, opts) app.history:followUpdates(opts, done) end,
            {local_only = not signed, empty = "暂无新章节"})
    end
    if tab == "favorites" then
        return screens:bookList(view, function(page, done, opts)
            app.catalog:favorites({kind = kind, folder_id = folder, sort = sort, page = page}, done, opts)
        end, {empty = "暂无收藏", include = function(book)
            local pending = app.sync:pendingFavorite(book.ref)
            return not pending or pending.folder_id and (folder == "all" or pending.folder_id == folder)
        end})
    end
    return screens:bookList(view, function(_, done) downloads(app, done) end, {local_only = true, empty = "暂无已下载作品"})
end

return Shelf
