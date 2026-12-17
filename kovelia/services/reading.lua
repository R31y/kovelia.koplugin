-- Reading (ARCHITECTURE 4.2-4.5): the publication to open for a chapter or a wenku volume under the
-- reader's effective profile. A web chapter comes from a downloaded volume when there is one;
-- otherwise its fragment is fetched (worker `chapter`), stored, and packed alone (worker `pack`).
-- Prefetch prepares the next chapter the same way, unpinned, under the account's prefetch budget.
-- A chapter without a translation in the selected sources is reported, never switched silently.
local Identity = require("kovelia.domain.identity")
local Language = require("kovelia.domain.language")
local Publication = require("kovelia.domain.publication")

local Reading = {}
Reading.__index = Reading

local EPUB_LANG = Publication.EPUB_LANG

-- opts: bus, library, settings (function -> language settings), screen {w, h}
function Reading.new(opts)
    return setmetatable({bus = opts.bus, library = opts.library, settings = opts.settings,
        screen = opts.screen or {w = 1264, h = 1680}, inflight = {}}, Reading)
end

-- book: {ref, detail, toc} as Catalog returns it.
function Reading:profile(book)
    local kind = book.ref.kind
    local available = kind == "web" and Language.availableFromCounts(book.detail.counts or {}) or nil
    return Language.effective(self.settings(), kind, available)
end

local function title_of(book)
    local d = book.detail
    return d.title_zh or d.title_jp or "未命名作品"
end

local function author_of(book)
    local names = {}
    for _, a in ipairs(book.detail.authors or {}) do names[#names + 1] = type(a) == "table" and a.name or a end
    return table.concat(names, "、")
end

local function source_url(ref)
    if ref.kind == "web" then
        return "https://n.novelia.cc/novel/" .. Identity.segment(ref.provider_id) .. "/" .. Identity.segment(ref.novel_id)
    end
    return "https://n.novelia.cc/wenku/" .. Identity.segment(ref.novel_id)
end

-- foreground: the reader is waiting for the result (not prefetch, not a queued download).
function Reading:_submit(op, payload, done, foreground)
    return self.bus:submit(op, payload, foreground and {foreground = true} or nil, done)
end

-- done(fragment, err, packed): the stored fragment or a fresh one from the worker. opts.pack asks the
-- worker to pack the fresh chapter alone in the same job; packed is that staged EPUB.
function Reading:fragment(book, chapter_id, profile, opts, done)
    local ref = book.ref
    local f = self.library:fragment(ref.key, chapter_id, profile.key)
    if f and (f.complete or opts.accept_incomplete) then return done(f) end
    self:_submit("chapter", {provider_id = ref.provider_id, novel_id = ref.novel_id, chapter_id = chapter_id,
        profile = profile, allow_original = opts.allow_original, max_w = self.screen.w, max_h = self.screen.h,
        pack = opts.pack and {title = title_of(book), author = author_of(book), book_id = ref.storage_key,
            source_url = source_url(ref)} or nil},
        function(res, err)
            if not res then return done(nil, err) end
            local rec, ce = self.library:commitFragment(ref.key, res)
            if not rec then return done(nil, ce) end
            done(rec, nil, res.pack)
        end, opts.foreground)
end

-- fragments: stored fragment records in reading order. meta: kind, family_key, pinned, title.
function Reading:pack(book, profile, fragments, meta, done)
    local chapters, assets, seen = {}, {}, {}
    for i, f in ipairs(fragments) do
        chapters[i] = {chapter_key = f.chapter_id, title = f.title, path = f.path, content_revision = f.content_revision}
        for _, a in ipairs(f.assets) do
            if not seen[a.name] then seen[a.name] = true; assets[#assets + 1] = a end
        end
    end
    self:_submit("pack", {title = meta.title, author = author_of(book), book_id = book.ref.storage_key,
        revision = Publication.revision(profile.key, fragments), language = EPUB_LANG[profile.mode],
        source_url = source_url(book.ref), chapters = chapters, assets = assets}, function(res, err)
        if not res then return done(nil, err) end
        local list = {}
        for i, f in ipairs(fragments) do list[i] = {chapter_id = f.chapter_id, title = f.title} end
        local pub, ce = self.library:commitPublication({book_key = book.ref.key, kind = meta.kind, family_key = meta.family_key,
            profile_key = profile.key, title = meta.title, chapters = list, pinned = meta.pinned, format = "epub"},
            res.path, res.sha256, res.bytes)
        if not pub then return done(nil, ce) end
        done(pub)
    end, meta.foreground)
end

-- done(pub, err, spine_index). opts: allow_original, prefetch, profile (override).
function Reading:openChapter(book, chapter_id, opts, done)
    opts = opts or {}
    local profile, pe = opts.profile, nil
    if not profile then profile, pe = self:profile(book) end
    if not profile then return done(nil, pe) end
    local pub, index = self.library:findChapter(book.ref.key, chapter_id, profile.key)
    -- Its access time is renewed by the reading checkpoint, not by a write here (P10).
    if pub then return done(pub, nil, index) end
    local key = book.ref.key .. "\0" .. chapter_id .. "\0" .. profile.key
    if self.inflight[key] then
        table.insert(self.inflight[key], done)
        return
    end
    self.inflight[key] = {done}
    local function finish(p, e)
        local waiters = self.inflight[key]
        self.inflight[key] = nil
        for _, w in ipairs(waiters or {}) do w(p, e, p and p.chapter_index[chapter_id]) end
    end
    local foreground = not opts.prefetch
    local meta = {kind = "chapter", family_key = chapter_id, pinned = false, foreground = foreground}
    self:fragment(book, chapter_id, profile, {allow_original = opts.allow_original, accept_incomplete = true,
        foreground = foreground, pack = true}, function(f, fe, packed)
        if not f then return finish(nil, fe) end
        meta.title = title_of(book) .. " — " .. (f.title or chapter_id)
        if not packed then return self:pack(book, profile, {f}, meta, finish) end
        local committed, ce = self.library:commitPublication({book_key = book.ref.key, kind = meta.kind, family_key = chapter_id,
            profile_key = profile.key, title = meta.title, chapters = {{chapter_id = f.chapter_id, title = f.title}},
            pinned = false, format = "epub"}, packed.path, packed.sha256, packed.bytes)
        finish(committed, ce)
    end)
end

-- The chapter after `chapter_id` in catalog order, or nil.
function Reading.neighbor(book, chapter_id, step)
    local chapters = book.toc and book.toc.chapters or {}
    for i, c in ipairs(chapters) do
        if c.id == chapter_id then
            local n = chapters[i + (step or 1)]
            return n and n.id or nil
        end
    end
end

function Reading:prefetchNext(book, chapter_id, done)
    local next_id = Reading.neighbor(book, chapter_id, 1)
    if not next_id then return done and done(nil) end
    self:openChapter(book, next_id, {prefetch = true}, function(pub, err)
        if done then done(pub, err) end
    end)
end

-- done(pub, err). A wenku volume for the effective wenku profile, downloaded and verified once.
function Reading:openWenku(book, volume_id, opts, done)
    opts = opts or {}
    local profile, pe = opts.profile, nil
    if not profile then profile, pe = self:profile(book) end
    if not profile then return done(nil, pe) end
    local pub = self.library:findWenku(book.ref.key, volume_id, profile.key)
    if pub then return done(pub) end
    self:_submit("wenku_volume", {novel_id = book.ref.novel_id, volume_id = volume_id, profile = profile}, function(res, err)
        if not res then return done(nil, err) end
        local committed, ce = self.library:commitPublication({book_key = book.ref.key, kind = "wenku", family_key = volume_id,
            profile_key = profile.key, title = title_of(book) .. " — " .. volume_id, chapters = {}, pinned = true,
            format = res.format}, res.path, res.sha256, res.bytes)
        if not committed then return done(nil, ce) end
        done(committed)
    end)
end

-- After a language or translator change: other profiles' prefetched files go first.
function Reading:profileChanged(book)
    local profile = self:profile(book)
    local store = self.library.account()
    if profile and store then store:demotePrefetch(profile.key) end
    return profile
end

Reading.EPUB_LANG = EPUB_LANG
return Reading
