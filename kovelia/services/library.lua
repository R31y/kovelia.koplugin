-- Files of one account (ARCHITECTURE 4.2, 4.3, 4.6): chapter fragments and illustrations stored by
-- content, publication files by identity. Every method takes the account's store explicitly: the
-- caller binds an operation to the account it started in, so a result arriving after a switch can
-- never be written into another account's partition.
-- The parent is the only writer: staged worker files are moved in (rename, copy across filesystems)
-- inside the job callback, then registered in AccountDB. A family keeps its newest two revisions; an
-- older one that is open or has user annotations is archived instead of deleted. Unpinned (prefetched
-- or read-online) publications share a 128 MiB budget, counted with the fragments and illustrations
-- only they use; fragments and illustrations nothing refers to any more are removed with them. A
-- fragment that a running operation still needs (a queued or running download, a chapter being
-- packed) is never collected, and a failed query stops the collection.
local Publication = require("kovelia.domain.publication")
local Hash = require("kovelia.core.infra.hash")
local Errors = require("kovelia.core.domain.errors")

local Library = {}
Library.__index = Library

Library.KEEP_REVISIONS = 2
Library.PREFETCH_BUDGET = 128 * 1024 * 1024

local function filesystem()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok then lfs = require("lfs") end
    return lfs
end

-- opts: is_protected (function(path) -> bool: open in the reader or has user annotations),
-- prefetch_budget, active (function(store) -> set of Library.fragmentKey of fragments in use by running
-- operations, or nil when it cannot tell)
function Library.new(opts)
    opts = opts or {}
    local sidecar = rawget(_G, "G_reader_settings") and require("kovelia.core.koreader.sidecar")
    return setmetatable({lfs = filesystem(), purge_sidecar = opts.purge_sidecar or (sidecar and sidecar.purge),
        is_protected = opts.is_protected or (sidecar and sidecar.isProtected) or Library.hasSidecar,
        prefetch_budget = opts.prefetch_budget or Library.PREFETCH_BUDGET, active = opts.active, pins = {},
        orphans = {}, leftover = {}, retire_retry = {}, suspended = {},
        budget_pending = {}, beyond_retry = {}, stores = setmetatable({}, {__mode = "v"})}, Library)
end

local function fkey(book_key, chapter_id, profile_key) return book_key .. "\0" .. chapter_id .. "\0" .. profile_key end
Library.fragmentKey = fkey

-- KOReader metadata next to the file (book.sdr). The plugin passes a check that also covers the
-- open document and KOReader's other sidecar locations (DocSettings).
function Library.hasSidecar(path)
    local lfs = filesystem()
    return lfs.attributes((path:gsub("%.[^./]+$", "")) .. ".sdr", "mode") == "directory"
end

function Library:_mkdir(path)
    if self.lfs.attributes(path, "mode") == "directory" then return true end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" then self:_mkdir(parent) end
    self.lfs.mkdir(path)
    return self.lfs.attributes(path, "mode") == "directory"
end

local function copy(src, dst)
    local i = io.open(src, "rb")
    if not i then return false end
    local tmp = dst .. ".part"
    local o = io.open(tmp, "wb")
    if not o then i:close(); return false end
    local ok = true
    while true do
        local chunk, re = i:read(262144)
        if not chunk then ok = ok and re == nil; break end
        if not o:write(chunk) then ok = false; break end
    end
    i:close()
    if not o:close() or not ok or not os.rename(tmp, dst) then os.remove(tmp); return false end
    return true
end

-- Moves a staged file to `dst`. Returns true, created: an existing `dst` already holds the same
-- content (names are content hashes or identities), so the staged copy is dropped and created is
-- false; a rollback may only remove what this call created.
function Library:_place(src, dst)
    if self.lfs.attributes(dst, "mode") == "file" then os.remove(src); return true, false end
    if not self:_mkdir(dst:match("^(.*)/[^/]+$")) then return false end
    if os.rename(src, dst) then return true, true end
    if copy(src, dst) then os.remove(src); return true, true end
    return false
end

function Library:exists(path)
    return type(path) == "string" and self.lfs.attributes(path, "mode") == "file"
end

-- res: `chapter` task result (staged). Returns the fragment record in pack's chapter shape.
function Library:commitFragment(store, book_key, res)
    local root = store.root
    local created = {}
    local function fail(e)
        for _, path in ipairs(created) do os.remove(path) end
        return nil, e
    end
    local xhtml = root .. "/content/fragments/" .. res.xhtml_sha256 .. ".xhtml"
    local ok, new = self:_place(res.xhtml_path, xhtml)
    if not ok then return fail(Errors.new("DISK_FULL", "无法保存章节内容")) end
    if new then created[#created + 1] = xhtml end
    local assets = {}
    for i, a in ipairs(res.assets or {}) do
        local dst = root .. "/content/assets/" .. a.sha256 .. "." .. a.name:match("%.(%w+)$")
        ok, new = self:_place(a.path, dst)
        if not ok then return fail(Errors.new("DISK_FULL", "无法保存插图")) end
        if new then created[#created + 1] = dst end
        assets[i] = {name = a.name, path = dst, media_type = a.media_type, content_revision = a.content_revision, bytes = a.bytes}
    end
    local rec = {book_key = book_key, chapter_id = res.chapter_id, profile_key = res.profile_key,
        content_revision = res.content_revision, path = xhtml, bytes = res.bytes, title = res.title, assets = assets,
        complete = res.complete, translators = res.translators}
    local old = store:getFragment(book_key, res.chapter_id, res.profile_key)
    local saved, e = store:putFragment(rec)
    if not saved then return fail(e) end
    -- The replaced record's files go once no other fragment refers to them.
    if old then
        local maybe = {[old.path] = true}
        for _, a in ipairs(old.assets) do maybe[a.path] = true end
        maybe[xhtml] = nil
        for _, a in ipairs(assets) do maybe[a.path] = nil end
        if next(maybe) then self:_removeUnreferenced(store, maybe) end
    end
    return rec
end

-- Stable key for an account store: its root directory (derived from the account, never nil, and the
-- same for every instance a re-login opens), so it survives store retirement across account switches.
local function acct_key(store)
    return store and store.root or "default"
end

-- A file to remove. One that cannot be removed now stays listed under the account key and is tried
-- again by maintenance.
function Library:_unlink(store, path, pub)
    local removed, _, errno = os.remove(path)
    if removed or errno == 2 then
        self.leftover[path] = nil
        if self.purge_sidecar and path:find(store.root .. "/files/", 1, true) == 1 then self.purge_sidecar(path) end
        return true
    end
    self.leftover[path] = {account = acct_key(store), pub = pub}
    return false
end

-- Removes the files of `paths` (a set) that no stored fragment refers to. When fragments cannot be
-- read, every candidate stays queued in leftover under the account key for later maintenance.
function Library:_removeUnreferenced(store, paths)
    local akey = acct_key(store)
    self.stores[akey] = store
    local fragments = store:allFragments()
    if not fragments then
        for path in pairs(paths) do
            if self.pins[path] then self.orphans[path] = akey else self.leftover[path] = {account = akey} end
        end
        return false
    end
    for _, f in ipairs(fragments) do
        paths[f.path], self.leftover[f.path] = nil, nil
        for _, a in ipairs(f.assets) do paths[a.path], self.leftover[a.path] = nil, nil end
    end
    for path in pairs(paths) do
        -- A pinned file goes when its last pin is released (unpinFiles checks it again then).
        if self.pins[path] then self.orphans[path] = akey else self:_unlink(store, path) end
    end
    return true
end

-- Drops any queued retirement targeting `pub_id` in `store`'s account (e.g. when the publication is
-- freshly re-committed and is now current again).
function Library:_cancelRetire(store, pub_id)
    local akey = acct_key(store)
    local kept = {}
    for _, item in ipairs(self.retire_retry) do
        if not (item.account == akey and item.pub.pub_id == pub_id) then kept[#kept + 1] = item end
    end
    self.retire_retry = kept
end

local function slice_number(pub, scope)
    if pub.book_key ~= scope.book_key or pub.profile_key ~= scope.profile_key or pub.kind ~= scope.kind then return end
    local family, n = pub.family_key:match("^(.*)#(%d+)$")
    if family == scope.family then return tonumber(n) end
end

local function beyond(pub, scope)
    local n = slice_number(pub, scope)
    if not n or n <= scope.count then return false end
    for _, c in ipairs(pub.chapters) do if not scope.covered[c.chapter_id] then return false end end
    return true
end

local function beyondKey(account, scope)
    return table.concat({account, scope.book_key, scope.kind, scope.profile_key, scope.family}, "\0")
end

-- While a download run commits slices of one family, pending `beyond` retirements of exactly that
-- family wait: the scope they were judged under comes from an earlier complete run and may no longer
-- hold once the run's slice count is known. Other families, profiles, kinds and accounts keep going.
function Library:suspendBeyond(store, job)
    local spec = job.spec
    local scope = {book_key = job.book_key, kind = spec.kind, profile_key = spec.profile.key, family = spec.family_key}
    local account = acct_key(store)
    local key = beyondKey(account, scope)
    self.suspended[key] = (self.suspended[key] or 0) + 1
    self.stores[account] = store
    return {store = store, scope = scope, key = key, max_slice = 0}
end

-- complete: the run already replaced the family's scope with retireBeyond. Otherwise the slices this
-- run committed appeared again and their old `beyond` responsibility falls back to the revision rule.
function Library:releaseBeyond(hold, complete)
    local left = (self.suspended[hold.key] or 1) - 1
    self.suspended[hold.key] = left > 0 and left or nil
    local max_slice = hold.max_slice
    if complete or max_slice == 0 then return end
    local pending = self.beyond_retry[hold.key]
    if pending then pending.count = math.max(pending.count, max_slice) end
    local account = acct_key(hold.store)
    local kept = {}
    for _, item in ipairs(self.retire_retry) do
        local stale_slice = item.kind == "beyond" and item.account == account and slice_number(item.pub, hold.scope)
        if not (stale_slice and stale_slice <= max_slice) then kept[#kept + 1] = item end
    end
    self.retire_retry = kept
end

-- A completed run supersedes earlier coverage decisions, including pending removals.
function Library:retireBeyond(store, job, count)
    local spec = job.spec
    local scope = {book_key = job.book_key, profile_key = spec.profile.key, kind = spec.kind,
        family = spec.family_key, count = count, covered = {}}
    for _, id in ipairs(spec.chapter_ids) do scope.covered[id] = true end
    for _, item in ipairs(self.retire_retry) do
        if item.account == acct_key(store) and item.kind == "beyond" and slice_number(item.pub, scope) then
            item.scope = scope
        end
    end
    return self:_enumerateBeyond(store, scope)
end

function Library:_enumerateBeyond(store, scope)
    local key = beyondKey(acct_key(store), scope)
    local pubs, e = store:listPublications(scope.book_key, scope.profile_key)
    if not pubs then
        self.beyond_retry[key] = scope
        return nil, e
    end
    self.beyond_retry[key] = nil
    for _, pub in ipairs(pubs) do
        if beyond(pub, scope) then
            self:_retire(store, pub, "beyond", scope)
        end
    end
    return true
end

-- nil means the candidate could not be verified and must be retained for retry.
function Library:_stillStale(store, item)
    local cur, e = store:getPublication(item.pub.pub_id)
    if e then return nil, e end
    if not cur or cur.archived then return false end
    if item.kind == "beyond" then return beyond(cur, item.scope) end
    local pubs, err = store:listPublications(cur.book_key, cur.profile_key)
    if not pubs then return nil, err end
    local family = {}
    for _, p in ipairs(pubs) do
        if p.kind == cur.kind and p.family_key == cur.family_key then family[#family + 1] = p end
    end
    for _, p in ipairs(Publication.staleRevisions(family, Library.KEEP_REVISIONS)) do
        if p.pub_id == cur.pub_id then return true end
    end
    return false
end

-- Retirements, unpinned orphans and removals that failed before: tried again under the account's
-- stable key (survives account switch and re-login).
function Library:_maintain(store)
    local akey = acct_key(store)
    self.stores[akey] = store
    local retry = self.retire_retry
    self.retire_retry = {}
    for _, item in ipairs(retry) do
        if item.account == akey then
            if item.kind == "beyond" and self.suspended[beyondKey(akey, item.scope)] then
                self.retire_retry[#self.retire_retry + 1] = item
            else
                local stale = self:_stillStale(store, item)
                if stale == nil then
                    self.retire_retry[#self.retire_retry + 1] = item
                elseif stale then
                    self:_retire(store, item.pub, item.kind, item.scope)
                end
            end
        else
            self.retire_retry[#self.retire_retry + 1] = item
        end
    end
    for key, scope in pairs(self.beyond_retry) do
        if key == beyondKey(akey, scope) and not self.suspended[key] then self:_enumerateBeyond(store, scope) end
    end
    local files = {}
    for path, item in pairs(self.leftover) do if item.account == akey then files[path] = true end end
    for path, ak in pairs(self.orphans) do
        if ak == akey and not self.pins[path] then
            files[path] = true
            self.orphans[path] = nil
        end
    end
    if next(files) then
        -- Content files go only while no fragment refers to them; publication files are no record's.
        local pubs = store:allPublications()
        if not pubs then
            for path in pairs(files) do self.leftover[path] = self.leftover[path] or {account = akey} end
            return
        end
        for _, pub in ipairs(pubs) do
            files[pub.path] = nil
            self.leftover[pub.path] = nil
        end
        for path in pairs(files) do
            local item = self.leftover[path]
            if item and item.pub then
                files[path] = nil
                if item.restore or self.is_protected(path) then
                    -- A failed write must not turn back into a deletion after the reader closes.
                    item.restore = true
                    local mode, _, errno = self.lfs.attributes(path, "mode")
                    if errno == 2 or (mode == "file" and store:restoreArchivedPublication(item.pub)) then
                        self.leftover[path] = nil
                    end
                elseif not self.pins[path] then
                    self:_unlink(store, path, item.pub)
                end
            end
        end
        if next(files) then self:_removeUnreferenced(store, files) end
    end
end

-- A stored fragment whose files are all present, or nil.
function Library:fragment(store, book_key, chapter_id, profile_key)
    local f = store:getFragment(book_key, chapter_id, profile_key)
    if not f or not self:exists(f.path) then return nil end
    for _, a in ipairs(f.assets) do if not self:exists(a.path) then return nil end end
    return f
end

-- meta: book_key, kind (chapter | volume | range | wenku), family_key, profile_key, title, chapters
-- {{chapter_id, title}}, pinned, format. staged: worker file; sha256: its digest.
function Library:commitPublication(store, meta, staged, sha256, bytes)
    local format = meta.format or "epub"
    local pub_id = Hash.sha256(table.concat({meta.book_key, meta.kind, meta.family_key, meta.profile_key, sha256}, "\0")):sub(1, 40)
    local path = store.root .. "/files/" .. pub_id .. "." .. format
    local placed, created = self:_place(staged, path)
    if not placed then
        -- The caller releases its active chapter or download pins before running the budget pass.
        self.budget_pending[acct_key(store)] = true
        return nil, Errors.new("DISK_FULL", "无法保存书籍文件")
    end
    local res, e = store:commitPublication({pub_id = pub_id, book_key = meta.book_key, kind = meta.kind,
        family_key = meta.family_key, profile_key = meta.profile_key, revision = sha256, path = path, format = format,
        bytes = bytes, title = meta.title, work_title = meta.work_title, chapters = meta.chapters, pinned = meta.pinned}, Library.KEEP_REVISIONS)
    if not res then
        if created then os.remove(path) end
        self.budget_pending[acct_key(store)] = true
        return nil, e
    end
    -- The transaction is durable even if maintenance or the final read-back fails.
    local hold = meta.beyond
    if hold and hold.store == store then
        hold.max_slice = math.max(hold.max_slice, slice_number(meta, hold.scope) or 0)
    end
    -- A re-committed publication is now current again: cancel any stale queued retirement for it.
    self:_cancelRetire(store, pub_id)
    self.leftover[path] = nil
    for _, old in ipairs(res.stale) do self:_retire(store, old, "revision") end
    self:_maintain(store)
    if not meta.pinned or self.budget_pending[acct_key(store)] then self:evictPrefetch(store, path) end
    return store:getPublication(pub_id)
end

-- The record goes first: a failed removal leaves file and record as they were (never a record without
-- its file). A retirement the database refused stays listed with its staleness condition so
-- maintenance re-checks it before retrying.
function Library:_retire(store, pub, kind, scope)
    self:_cancelRetire(store, pub.pub_id)
    local ok, e
    local protected = self.is_protected(pub.path)
    if protected then
        ok, e = store:archivePublication(pub.pub_id)
    else
        ok, e = store:removePublication(pub.pub_id)
        if ok then self:_unlink(store, pub.path, pub) end
    end
    if not ok then
        self.retire_retry[#self.retire_retry + 1] = {account = acct_key(store), pub = pub,
            kind = kind or "revision", scope = scope}
    end
    return ok, e, protected
end

-- Opening, removal preview and retirement agree on scope. A web family spans its numbered slices.
function Library.matchesDownload(pub, scope)
    if not scope then return true end
    if scope.pub_id then return pub.pub_id == scope.pub_id end
    if scope.pub_ids then return scope.pub_ids[pub.pub_id] ~= nil end
    if scope.profile_key and scope.profile_key ~= pub.profile_key then return false end
    if scope.volume_id then return pub.kind == "wenku" and pub.family_key == scope.volume_id end
    return scope.family_key and pub.kind == scope.kind and pub.family_key:match("^(.*)#%d+$") == scope.family_key
end

function Library:removalPreview(store, book_key, scope)
    local pubs, e = store:listPublications(book_key)
    if not pubs then return nil, e end
    local view = {delete = {}, archive = {}, keep_sidecar = {}, total_bytes = 0, protected_count = 0}
    for _, pub in ipairs(pubs) do
        if pub.pinned and Library.matchesDownload(pub, scope) then
            view.total_bytes = view.total_bytes + pub.bytes
            if self.is_protected(pub.path) then
                view.archive[#view.archive + 1] = pub
                view.keep_sidecar[#view.keep_sidecar + 1] = pub.path
                view.protected_count = view.protected_count + 1
            else
                view.delete[#view.delete + 1] = pub
            end
        end
    end
    return view
end

function Library:removeBookDownloads(store, book_key, scope)
    local pubs, e = store:listPublications(book_key)
    if not pubs then return nil, e end
    local result = {deleted = 0, archived = 0}
    for _, pub in ipairs(pubs) do
        -- pub_ids: "delete" or "keep" as the user was told. A file promised to stay never gets to the
        -- retirement below: it is archived, or left as it is when nothing protects it any more (an archived
        -- file could not be deleted later).
        if pub.pinned and scope and scope.pub_ids and scope.pub_ids[pub.pub_id] == "keep" then
            if self.is_protected(pub.path) then
                local ok, ae = store:archivePublication(pub.pub_id)
                if not ok then return nil, ae end
                result.archived = result.archived + 1
            end
        elseif pub.pinned and Library.matchesDownload(pub, scope) then
            -- Recheck protection at retirement, not at preview time. Never remove a checkpoint.
            local ok, re, protected = self:_retire(store, pub)
            if not ok then return nil, re end
            local field = protected and "archived" or "deleted"
            result[field] = result[field] + 1
        end
    end
    if not self:collectFragments(store) then return nil, Errors.new("STORAGE_WRITE", "无法回收章节片段") end
    return result
end

function Library:clearPrefetch(store)
    local pubs, e = store:prefetchPublications()
    if not pubs then return nil, e end
    local deleted = 0
    for _, pub in ipairs(pubs) do
        if not pub.archived and not self.is_protected(pub.path) then
            local ok, re = store:removePublication(pub.pub_id)
            if not ok then return nil, re end
            self:_unlink(store, pub.path, pub)
            deleted = deleted + 1
        end
    end
    if not self:collectFragments(store) then return nil, Errors.new("STORAGE_WRITE", "无法回收章节片段") end
    return deleted
end

-- The prefetch budget's view of the account, from one read of publications and fragments: the total of
-- unpinned publications and of the fragment files only they use (each file once), and what removing
-- a publication frees (remove(pub) updates the total). nil when a query fails.
function Library:_prefetchSnapshot(store)
    local pubs = store:allPublications()
    local fragments = pubs and store:allFragments()
    if not fragments then return nil end
    local held, loose_refs, total = {}, {}, 0
    for _, p in ipairs(pubs) do
        local kept = p.pinned or p.archived
        if not kept then total = total + (p.bytes or 0) end
        for _, c in ipairs(p.chapters) do
            local k = fkey(p.book_key, c.chapter_id, p.profile_key)
            if kept then held[k] = true else loose_refs[k] = (loose_refs[k] or 0) + 1 end
        end
    end
    -- A fragment no publication contains (its publication failed to commit, or was removed) is an
    -- orphan: counted, and collected before anything is evicted.
    local by_key, shared, file_refs, file_bytes, orphans = {}, {}, {}, {}, false
    for _, f in ipairs(fragments) do
        local k = fkey(f.book_key, f.chapter_id, f.profile_key)
        by_key[k] = f
        local files = {{f.path, f.bytes}}
        for _, a in ipairs(f.assets) do files[#files + 1] = {a.path, a.bytes} end
        if not loose_refs[k] and not held[k] then orphans = true end
        for _, e in ipairs(files) do
            if held[k] then
                shared[e[1]] = true
            else
                file_refs[e[1]] = (file_refs[e[1]] or 0) + 1
                file_bytes[e[1]] = e[2] or 0
            end
        end
    end
    for path, bytes in pairs(file_bytes) do if not shared[path] then total = total + bytes end end
    local snap = {total = total, orphans = orphans}
    function snap.remove(pub)
        snap.total = snap.total - (pub.bytes or 0)
        for _, c in ipairs(pub.chapters) do
            local k = fkey(pub.book_key, c.chapter_id, pub.profile_key)
            loose_refs[k] = (loose_refs[k] or 1) - 1
            local f = loose_refs[k] == 0 and not held[k] and by_key[k]
            if f then
                local files = {f.path}
                for _, a in ipairs(f.assets) do files[#files + 1] = a.path end
                for _, path in ipairs(files) do
                    if file_refs[path] then
                        file_refs[path] = file_refs[path] - 1
                        if file_refs[path] == 0 and not shared[path] then snap.total = snap.total - file_bytes[path] end
                    end
                end
            end
        end
    end
    return snap
end

function Library:prefetchUsage(store)
    local snap = self:_prefetchSnapshot(store)
    return snap and snap.total
end

-- Least recently read unpinned publications go until the budget holds; `keep` (just added) and
-- protected files stay. One snapshot, updated per removal; fragments are collected once afterwards.
function Library:evictPrefetch(store, keep)
    self:_maintain(store)
    local snap = self:_prefetchSnapshot(store)
    if not snap then return end
    if snap.total > self.prefetch_budget and snap.orphans then
        if not self:collectFragments(store) then return end
        snap = self:_prefetchSnapshot(store)
        if not snap then return end
    end
    self.budget_pending[acct_key(store)] = nil
    if snap.total <= self.prefetch_budget then return end
    local removed = false
    -- Archived publications are outside the budget (snapshot), so they are not candidates either.
    for _, p in ipairs(store:prefetchPublications() or {}) do
        if snap.total <= self.prefetch_budget then break end
        if not p.archived and p.path ~= keep and not self.is_protected(p.path) and store:removePublication(p.pub_id) then
            self:_unlink(store, p.path, p)
            snap.remove(p)
            removed = true
        end
    end
    if removed then self:collectFragments(store) end
end

-- Files in use by an operation (a pack manifest written, fragments a download holds): never removed
-- while pinned. Counted per path; every pin is released with unpinFiles.
function Library:pinFiles(paths)
    for _, path in ipairs(paths) do self.pins[path] = (self.pins[path] or 0) + 1 end
    return paths
end

function Library:unpinFiles(paths, store)
    for _, path in ipairs(paths or {}) do
        local n = (self.pins[path] or 0) - 1
        self.pins[path] = n > 0 and n or nil
        if n <= 0 and self.orphans[path] then
            local akey = self.orphans[path]
            local s = (store and acct_key(store) == akey) and store or self.stores[akey]
            if s and self:_removeUnreferenced(s, {[path] = true}) then
                if not self.pins[path] and self.orphans[path] == akey then self.orphans[path] = nil end
            else
                -- Store unavailable or query failed: _maintain(store) will collect this unpinned orphan.
                self.leftover[path] = {account = akey}
                self.orphans[path] = nil
            end
        end
    end
end

function Library.filesOf(fragment)
    local out = {fragment.path}
    for _, a in ipairs(fragment.assets or {}) do out[#out + 1] = a.path end
    return out
end

-- Removes fragments that no publication of the account contains and no running operation needs, then
-- content files that no remaining fragment refers to (the same text or illustration may serve several
-- fragments). Any failed query stops it: an empty answer must never read as "nothing is used".
function Library:collectFragments(store)
    local pubs = store:allPublications()
    if not pubs then return nil end
    local used = {}
    if self.active then
        local active = self.active(store)
        if not active then return nil end
        for k in pairs(active) do used[k] = true end
    end
    for _, p in ipairs(pubs) do
        for _, c in ipairs(p.chapters) do used[fkey(p.book_key, c.chapter_id, p.profile_key)] = true end
    end
    local fragments = store:allFragments()
    if not fragments then return nil end
    local keep_files, drop = {}, {}
    for _, f in ipairs(fragments) do
        local pinned = self.pins[f.path]
        for _, a in ipairs(f.assets) do pinned = pinned or self.pins[a.path] end
        if pinned or used[fkey(f.book_key, f.chapter_id, f.profile_key)] then
            keep_files[f.path] = true
            for _, a in ipairs(f.assets) do keep_files[a.path] = true end
        else
            drop[#drop + 1] = f
        end
    end
    -- Records first; files only after every deletion, and only those no remaining record refers to
    -- (a record whose deletion failed keeps its shared files).
    local candidates, deleted = {}, 0
    for _, f in ipairs(drop) do
        if store:deleteFragment(f.book_key, f.chapter_id, f.profile_key) then
            deleted = deleted + 1
            for _, path in ipairs(Library.filesOf(f)) do
                if not keep_files[path] then candidates[path] = true end
            end
        end
    end
    if next(candidates) then self:_removeUnreferenced(store, candidates) end
    return deleted
end

-- Publication to open for a chapter under a profile: a pinned download first, then the newest
-- single-chapter file. Returns pub, spine index.
function Library:findChapter(store, book_key, chapter_id, profile_key)
    local best, best_rank
    for _, p in ipairs(store:listPublications(book_key, profile_key) or {}) do
        local idx = p.chapter_index[chapter_id]
        if idx and self:exists(p.path) then
            local rank = p.pinned and 1 or (p.kind == "chapter" and 2 or 3)
            if not best_rank or rank < best_rank then best, best_rank = p, rank end
        end
    end
    if best then return best, best.chapter_index[chapter_id] end
end

function Library:findWenku(store, book_key, volume_id, profile_key)
    for _, p in ipairs(store:listPublications(book_key, profile_key) or {}) do
        if p.kind == "wenku" and p.family_key == volume_id and self:exists(p.path) then return p end
    end
end

return Library
