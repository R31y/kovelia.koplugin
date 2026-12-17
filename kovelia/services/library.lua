-- Files of the current account (ARCHITECTURE 4.2, 4.3): chapter fragments and illustrations stored by
-- content, publication files by identity. The parent is the only writer: staged worker files are moved
-- in (rename, copy across filesystems) inside the job callback, then registered in AccountDB. A family
-- keeps its newest two revisions; an older one that is open or annotated is archived instead of
-- deleted. Unpinned (prefetched or read-online) publications share a 128 MiB budget per account.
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

-- opts: account (function -> AccountDB store), is_protected (function(path) -> bool: annotations or
-- open in the reader), prefetch_budget
function Library.new(opts)
    return setmetatable({account = opts.account, lfs = filesystem(), is_protected = opts.is_protected or function() return false end,
        prefetch_budget = opts.prefetch_budget or Library.PREFETCH_BUDGET}, Library)
end

-- Default protection: a KOReader sidecar next to the file (book.sdr) holds annotations or position.
function Library.hasSidecar(path)
    local lfs = filesystem()
    return lfs.attributes((path:gsub("%.[^./]+$", "")) .. ".sdr", "mode") == "directory"
end

function Library:_root()
    local store = self.account()
    if not store then return nil, Errors.new("ACCOUNT_CHANGED", "账号已切换") end
    return store.root, store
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
        local chunk = i:read(262144)
        if not chunk then break end
        if not o:write(chunk) then ok = false; break end
    end
    i:close()
    if not o:close() or not ok then os.remove(tmp); return false end
    return os.rename(tmp, dst) and true or false
end

-- Moves a staged file to `dst`. An existing `dst` with the same name already holds the same content
-- (names are content hashes or identities), so the staged copy is dropped.
function Library:_place(src, dst)
    if self.lfs.attributes(dst, "mode") == "file" then os.remove(src); return true end
    if not self:_mkdir(dst:match("^(.*)/[^/]+$")) then return false end
    if os.rename(src, dst) then return true end
    if copy(src, dst) then os.remove(src); return true end
    return false
end

function Library:exists(path)
    return type(path) == "string" and self.lfs.attributes(path, "mode") == "file"
end

-- res: `chapter` task result (staged). Returns the fragment record in pack's chapter shape.
function Library:commitFragment(book_key, res)
    local root, store = self:_root()
    if not root then return nil, store end
    local xhtml = root .. "/content/fragments/" .. res.xhtml_sha256 .. ".xhtml"
    if not self:_place(res.xhtml_path, xhtml) then return nil, Errors.new("DISK_FULL", "无法保存章节内容") end
    local assets = {}
    for i, a in ipairs(res.assets or {}) do
        local dst = root .. "/content/assets/" .. a.sha256 .. "." .. a.name:match("%.(%w+)$")
        if not self:_place(a.path, dst) then return nil, Errors.new("DISK_FULL", "无法保存插图") end
        assets[i] = {name = a.name, path = dst, media_type = a.media_type, content_revision = a.content_revision, bytes = a.bytes}
    end
    local rec = {book_key = book_key, chapter_id = res.chapter_id, profile_key = res.profile_key,
        content_revision = res.content_revision, path = xhtml, bytes = res.bytes, title = res.title, assets = assets,
        complete = res.complete}
    local ok, e = store:putFragment(rec)
    if not ok then return nil, e end
    return rec
end

-- A stored fragment whose files are all present, or nil.
function Library:fragment(book_key, chapter_id, profile_key)
    local store = self.account()
    local f = store and store:getFragment(book_key, chapter_id, profile_key)
    if not f or not self:exists(f.path) then return nil end
    for _, a in ipairs(f.assets) do if not self:exists(a.path) then return nil end end
    return f
end

-- meta: book_key, kind (chapter | volume | custom | wenku), family_key, profile_key, title, chapters
-- {{chapter_id, title}}, pinned, format. staged: worker file; sha256: its digest.
function Library:commitPublication(meta, staged, sha256, bytes)
    local root, store = self:_root()
    if not root then return nil, store end
    local format = meta.format or "epub"
    local pub_id = Hash.sha256(table.concat({meta.book_key, meta.kind, meta.family_key, meta.profile_key, sha256}, "\0")):sub(1, 40)
    local path = root .. "/files/" .. pub_id .. "." .. format
    if not self:_place(staged, path) then return nil, Errors.new("DISK_FULL", "无法保存书籍文件") end
    local res, e = store:commitPublication({pub_id = pub_id, book_key = meta.book_key, kind = meta.kind,
        family_key = meta.family_key, profile_key = meta.profile_key, revision = sha256, path = path, format = format,
        bytes = bytes, title = meta.title, chapters = meta.chapters, pinned = meta.pinned}, Library.KEEP_REVISIONS)
    if not res then os.remove(path); return nil, e end
    for _, old in ipairs(res.stale) do self:_retire(store, old) end
    if not meta.pinned then self:evictPrefetch(path) end
    return store:getPublication(pub_id)
end

function Library:_retire(store, pub)
    if self.is_protected(pub.path) then return store:archivePublication(pub.pub_id) end
    os.remove(pub.path)
    return store:removePublication(pub.pub_id)
end

-- Least recently used unpinned publications go until the budget holds; `keep` (just added or open)
-- and protected files stay.
function Library:evictPrefetch(keep)
    local store = self.account()
    if not store then return end
    local list, total = store:prefetchPublications()
    for _, p in ipairs(list or {}) do
        if total <= self.prefetch_budget then break end
        if p.path ~= keep and not self.is_protected(p.path) then
            os.remove(p.path)
            store:removePublication(p.pub_id)
            total = total - p.bytes
        end
    end
end

-- Publication to open for a chapter under a profile: a pinned download first, then the newest
-- single-chapter file. Returns pub, spine index.
function Library:findChapter(book_key, chapter_id, profile_key)
    local store = self.account()
    if not store then return nil end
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

function Library:findWenku(book_key, volume_id, profile_key)
    local store = self.account()
    if not store then return nil end
    for _, p in ipairs(store:listPublications(book_key, profile_key) or {}) do
        if p.kind == "wenku" and p.family_key == volume_id and self:exists(p.path) then return p end
    end
end

return Library
