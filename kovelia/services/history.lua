-- Shelf projections. Keep local checkpoints distinct from site timestamps and never infer reading
-- from a host sidecar. The catalog owns all network requests and account-scoped page caching.
local Errors = require("kovelia.core.domain.errors")
local Identity = require("kovelia.domain.identity")
local Meta = require("kovelia.domain.novelia_meta")
local Toc = require("kovelia.domain.toc")

local History = {}
History.__index = History

function History.new(app) return setmetatable({app = app}, History) end

function History:markSeen(book_key, total)
    local store, e = self.app:account()
    if not store then return nil, e end
    if type(total) ~= "number" or total < 0 or total % 1 ~= 0 then return nil, Errors.new("INVALID_REQUEST", "话数无效") end
    return store:putSeen(book_key, total, self.app.clock(), self.app:isOffline())
end

function History:markCatalogSeen(book)
    if book.toc and not book.toc_stale and not book.offline_fallback then
        return self:markSeen(book.ref.key, #book.toc.chapters)
    end
end

function History:bookStatus(store, book_key)
    local progress, e = store:getProgress(book_key)
    if e then return nil, e end
    local pubs, pe = store:listPublications(book_key, nil, {include_archived = true})
    if not pubs then return nil, pe end
    local status = {progress = progress, unread = not progress, has_progress = progress ~= nil,
        archived_count = 0, downloaded = false, file_missing = false}
    for _, pub in ipairs(pubs) do
        if pub.archived then status.archived_count = status.archived_count + 1
        elseif pub.pinned then status.downloaded = true end
        if not self.app.library:exists(pub.path) then status.file_missing = true end
    end
    status.has_protected_archive = status.archived_count > 0
    return status
end

local function ref_of(item) return Identity.book(item.kind, item.provider_id, item.novel_id) end

local function newest(field)
    return function(a, b)
        local left, right = a[field] or 0, b[field] or 0
        if left == right then return a.ref.key < b.ref.key end
        return left > right
    end
end

function History:resumeTarget(progress)
    if not progress then return end
    if progress.kind == "web" then return progress.chapter_id end
    local position = progress.position or {}
    if position.volume_id then return position.volume_id end
    -- Earlier checkpoints only recorded the publication id.
    local pub = position.pub_id and self.app:account():getPublication(position.pub_id)
    if pub and pub.book_key == progress.book_key and pub.kind == "wenku" then return pub.family_key end
end

local function local_item(history, store, p, site)
    local ref = ref_of(p)
    local cached = history.app.catalog:cachedDetail(ref)
    local d = cached and cached.detail or {}
    local toc = cached and cached.toc or p.kind == "web" and store:getTocState(ref.key)
    local item = site or {kind = p.kind, provider_id = p.provider_id, novel_id = p.novel_id}
    item.ref, item.progress, item.chapter_id = ref, p, p.chapter_id
    item.title_zh, item.title_jp = item.title_zh or d.title_zh, item.title_jp or d.title_jp
    item.title = (item.title_zh or item.title_jp) and Meta.workTitle(item) or p.title
    item.cover, item.type = item.cover or d.cover, item.type or d.type
    item.target = history:resumeTarget(p)
    if item.target and history.app:isOffline() then
        local profile = history.app.reading:resumeProfile(store, cached or {ref = ref, detail = item}, item.target)
        item.resume_profile_key = profile and profile.key
    end
    item.last_read_at = math.max(p.updated_at, item.last_read_at or 0)
    item.updated_at = item.updated_at or toc and toc.updated_at or d.sync_at
    if toc then
        item.ordinal = Toc.ordinalOf(toc, p.chapter_id)
        local toc_total = 0
        for _, v in ipairs(toc.volumes) do toc_total = toc_total + #v.chapter_ids end
        -- A list can already include new chapters missing from the persisted catalog.
        item.total = math.max(toc_total, type(item.total) == "number" and item.total or 0)
        if item.ordinal then item.ratio = item.ordinal / item.total end
    elseif p.kind == "wenku" then
        for i, volume in ipairs(d.volumes or {}) do
            if volume.volume_id == item.target then
                item.volume_index, item.volumes_count, item.ratio = i, #d.volumes, i / #d.volumes
                break
            end
        end
    end
    return item
end

-- Favorite and downloaded cards use the same checkpoint projection as local and merged history.
function History:projectProgress(books)
    local store, keys = self.app:account(), {}
    for i, item in ipairs(books) do
        item.ref = item.ref or ref_of(item)
        keys[i] = item.ref.key
    end
    local progress, e = store:progressOfBooks(keys)
    if not progress then return nil, e end
    for _, item in ipairs(books) do
        local p = progress[item.ref.key]
        if p then local_item(self, store, p, item) end
    end
    return books
end

-- done(items, error, meta); opts.page selects the site page, opts.limit bounds local history.
function History:readingList(mode, opts, done)
    opts = opts or {}
    local app = self.app
    local store, e = app:account()
    if not store then return done(nil, e) end
    if not app.session:isSignedIn() then mode = "local" end
    local function merge(page, err, meta)
        if store ~= app:account() then return done(nil, Errors.new("ACCOUNT_CHANGED", "账号已切换")) end
        if err and (mode == "site" or err.code == "ACCOUNT_CHANGED") then return done(nil, err) end
        local items, pe = self:projectProgress(page and page.items or {})
        if not items then return done(nil, pe) end
        local seen = {}
        for _, item in ipairs(items) do
            if not item.progress then item.site_only, item.title = true, Meta.workTitle(item) end
            seen[item.ref.key] = true
        end
        if mode ~= "site" then
            local recent, re = store:listRecentProgress(opts.limit or -1)
            if not recent then return done(nil, re) end
            for _, p in ipairs(recent) do
                if not seen[p.book_key] then items[#items + 1] = local_item(self, store, p) end
            end
        end
        if app:isOffline() then
            local targets = {}
            for _, item in ipairs(items) do
                if item.target then
                    targets[item.ref.key] = {id = item.target, position = item.progress.position, profile_key = item.resume_profile_key}
                end
            end
            local covered, ce = store:resumeCoverage(targets)
            if not covered then return done(nil, ce) end
            for _, item in ipairs(items) do
                item.resume_profile_key = covered[item.ref.key]
                item.resume_covered = item.resume_profile_key ~= nil
            end
        end
        table.sort(items, newest("last_read_at"))
        meta = meta or {}
        meta.has_more, meta.error = page and page.has_more or false, err or meta.error
        done(items, nil, meta)
    end
    if mode == "local" then return merge() end
    app.catalog:history({page = opts.page or 0}, merge, opts)
end

-- Site history and all web folders contribute. Walk their pages sequentially; never issue a
-- per-work detail request for a missing field. No prior visit means no known increase yet.
function History:followUpdates(opts, done)
    opts = opts or {}
    local app = self.app
    local store, e = app:account()
    if not store then return done(nil, e) end
    local candidates, snapshot = {}, {}
    -- The projection is only as fresh as the oldest folder or page it used.
    local function observe(meta, err)
        if app:account() ~= store or err and err.code == "ACCOUNT_CHANGED" then
            done(nil, Errors.new("ACCOUNT_CHANGED", "账号已切换"))
            return false
        end
        meta = meta or {}
        if meta.fetched_at then snapshot.fetched_at = math.min(snapshot.fetched_at or math.huge, meta.fetched_at) end
        if err or meta.stale then snapshot.stale, snapshot.partial, snapshot.error = true, true, err or meta.error or snapshot.error end
        return true
    end
    local function add(item)
        if item.kind ~= "web" then return end
        item.ref = item.ref or ref_of(item)
        local old = candidates[item.ref.key]
        if type(item.total) ~= "number" or item.total < 0 or item.total % 1 ~= 0 then item.total = nil end
        if not item.progress then item.updated_at = item.updated_at or item.last_read_at end
        if old then
            local total = math.max(old.total or -1, item.total or -1)
            if (old.updated_at or 0) > (item.updated_at or 0) then item = old
            else item.progress, item.ordinal, item.chapter_id = old.progress, old.ordinal, old.chapter_id end
            if total >= 0 then item.total = total end
        end
        item.title = item.title or Meta.workTitle(item)
        candidates[item.ref.key] = item
    end
    local function finish()
        local seen, se = store:listSeen()
        if not seen then return done(nil, se) end
        local out = {}
        for key, item in pairs(candidates) do
            if seen[key] and item.total and item.total > seen[key] then
                item.new_k = item.total - seen[key]
                out[#out + 1] = item
            end
        end
        table.sort(out, newest("updated_at"))
        done(out, nil, snapshot)
    end
    local function pages(request, next_source, limit)
        local function fetch(page)
            request(page, function(result, err, meta)
                if not observe(meta, err) then return end
                if result then
                    for _, item in ipairs(result.items) do add(item) end
                    if result.has_more and (not limit or page + 1 < limit) then return fetch(page + 1) end
                end
                next_source()
            end)
        end
        fetch(0)
    end
    local function favorites()
        app.catalog:folders(function(folders, err, meta)
            if not observe(meta, err) then return end
            local function folder(i)
                local f = folders and folders.web[i]
                if not f then return finish() end
                pages(function(page, cb)
                    app.catalog:favorites({kind = "web", folder_id = f.id, sort = "update", page = page}, cb, opts)
                end, function() folder(i + 1) end)
            end
            folder(1)
        end, opts)
    end
    self:readingList("local", opts, function(items, err)
        if not items then return done(nil, err) end
        for _, item in ipairs(items) do add(item) end
        if not app.session:isSignedIn() then return finish() end
        pages(function(page, cb) app.catalog:history({page = page}, cb, opts) end, favorites, 50)
    end)
end

return History
