-- Files of one account (ARCHITECTURE 4.2, 4.3, 4.6): chapter fragments and illustrations stored by
-- content, publication files by identity. Every method takes the account's store explicitly: the
-- caller binds an operation to the account it started in, so a result arriving after a switch can
-- never be written into another account's partition.
-- The parent is the only writer: staged worker files are moved in (rename, copy across filesystems)
-- inside the job callback, then registered in AccountDB. A family keeps its newest two revisions; an
-- older one that is open or has KOReader metadata is archived instead of deleted. Unpinned (prefetched
-- or read-online) publications share a 128 MiB budget, counted with the fragments and illustrations
-- only they use; fragments and illustrations nothing refers to any more are removed with them. A
-- fragment that a running operation still needs (a queued or running download, a chapter being
-- packed) is never collected, and a failed query stops the collection.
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

-- opts: is_protected (function(path) -> bool: open in the reader or has KOReader metadata),
-- prefetch_budget, active (function(store) -> set of Library.fragmentKey of fragments in use by running
-- operations, or nil when it cannot tell)
function Library.new(opts)
    opts = opts or {}
    return setmetatable({lfs = filesystem(), is_protected = opts.is_protected or Library.hasSidecar,
        prefetch_budget = opts.prefetch_budget or Library.PREFETCH_BUDGET, active = opts.active, pins = {},
        orphans = {}, leftover = {}, retire_retry = {}}, Library)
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
        complete = res.complete}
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

-- A file to remove. One that cannot be removed now stays listed and is tried again by maintenance.
function Library:_unlink(store, path)
    if os.remove(path) or self.lfs.attributes(path, "mode") == nil then
        self.leftover[path] = nil
        return true
    end
    self.leftover[path] = store
    return false
end

-- Removes the files of `paths` (a set) that no stored fragment refers to. false when the fragments
-- cannot be read (nothing is removed then).
function Library:_removeUnreferenced(store, paths)
    local fragments = store:allFragments()
    if not fragments then return false end
    for _, f in ipairs(fragments) do
        paths[f.path] = nil
        for _, a in ipairs(f.assets) do paths[a.path] = nil end
    end
    for path in pairs(paths) do
        -- A pinned file goes when its last pin is released (unpinFiles checks it again then).
        if self.pins[path] then self.orphans[path] = store else self:_unlink(store, path) end
    end
    return true
end

-- Retirements and removals that failed before: tried again (a store of another account is left to
-- its own maintenance).
function Library:_maintain(store)
    local retry = self.retire_retry
    self.retire_retry = {}
    for _, item in ipairs(retry) do
        if item.store == store then self:_retire(store, item.pub) else self.retire_retry[#self.retire_retry + 1] = item end
    end
    local files = {}
    for path, s in pairs(self.leftover) do if s == store then files[path] = true end end
    if next(files) then
        -- Content files go only while no fragment refers to them; publication files are no record's.
        local pubs = store:allPublications()
        if not pubs then return end
        for _, pub in ipairs(pubs) do files[pub.path] = nil end
        self:_removeUnreferenced(store, files)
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
    if not placed then return nil, Errors.new("DISK_FULL", "无法保存书籍文件") end
    local res, e = store:commitPublication({pub_id = pub_id, book_key = meta.book_key, kind = meta.kind,
        family_key = meta.family_key, profile_key = meta.profile_key, revision = sha256, path = path, format = format,
        bytes = bytes, title = meta.title, chapters = meta.chapters, pinned = meta.pinned}, Library.KEEP_REVISIONS)
    if not res then
        if created then os.remove(path) end
        -- Fragments committed for it are orphans now: they count toward the budget like any.
        self:evictPrefetch(store)
        return nil, e
    end
    for _, old in ipairs(res.stale) do self:_retire(store, old) end
    self:_maintain(store)
    if not meta.pinned then self:evictPrefetch(store, path) end
    return store:getPublication(pub_id)
end

-- The record goes first: a failed removal leaves file and record as they were (never a record without
-- its file).
-- A retirement the database refused stays listed for maintenance; so does a file that cannot be
-- removed.
function Library:_retire(store, pub)
    local ok, e
    if self.is_protected(pub.path) then
        ok, e = store:archivePublication(pub.pub_id)
    else
        ok, e = store:removePublication(pub.pub_id)
        if ok then self:_unlink(store, pub.path) end
    end
    if not ok then self.retire_retry[#self.retire_retry + 1] = {store = store, pub = pub} end
    return ok, e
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
    if not snap or snap.total <= self.prefetch_budget then return end
    if snap.orphans then
        self:collectFragments(store)
        snap = self:_prefetchSnapshot(store)
        if not snap or snap.total <= self.prefetch_budget then return end
    end
    local removed = false
    -- Archived publications are outside the budget (snapshot), so they are not candidates either.
    for _, p in ipairs(store:prefetchPublications() or {}) do
        if snap.total <= self.prefetch_budget then break end
        if not p.archived and p.path ~= keep and not self.is_protected(p.path) and store:removePublication(p.pub_id) then
            self:_unlink(store, p.path)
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

function Library:unpinFiles(paths)
    for _, path in ipairs(paths or {}) do
        local n = (self.pins[path] or 0) - 1
        self.pins[path] = n > 0 and n or nil
        local store = n <= 0 and self.orphans[path]
        -- Listed until the check could be made.
        if store and self:_removeUnreferenced(store, {[path] = true}) and not self.pins[path] then
            if self.orphans[path] == store then self.orphans[path] = nil end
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
