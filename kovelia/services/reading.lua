-- Reading (ARCHITECTURE 4.2-4.6): the publication to open for a chapter or a wenku volume under an
-- effective profile. A web chapter comes from a downloaded volume when there is one; otherwise its
-- fragment is fetched and packed alone in the same worker job. Prefetch prepares the next chapter the
-- same way, unpinned, under the account's prefetch budget. A chapter without a translation in the
-- selected sources is reported, never switched silently.
-- Every operation is bound to the account it started in (its store and the session generation): a
-- result that arrives after a sign-in, sign-out or account switch is dropped, never written into the
-- account that is current then. While a sign-in is being verified no operation starts.
local Identity = require("kovelia.domain.identity")
local Volume = require("kovelia.domain.volume")
local Meta = require("kovelia.domain.novelia_meta")
local Toc = require("kovelia.domain.toc")
local Language = require("kovelia.domain.language")
local Publication = require("kovelia.domain.publication")
local Errors = require("kovelia.core.domain.errors")
local JsonFast = require("kovelia.core.infra.json_fast")

local Reading = {}
Reading.__index = Reading

local EPUB_LANG = Publication.EPUB_LANG

local function changed() return Errors.new("ACCOUNT_CHANGED", "账号已切换，操作已取消") end

-- opts: bus, library, account (function -> AccountDB store), session, settings (function -> language
-- settings), screen {w, h}
function Reading.new(opts)
    return setmetatable({catalog = opts.catalog, bus = opts.bus, library = opts.library, account = opts.account, session = opts.session,
        settings = opts.settings, prefetch_count = opts.prefetch_count, screen = opts.screen or {w = 1264, h = 1680}, inflight = {}, manifest_seq = 0, pack_pins = {}}, Reading)
end

-- The account an operation belongs to, or nil and why none can start now.
function Reading:context()
    if self.session and self.session:isTransitioning() then return nil, Errors.new("ACCOUNT_CHANGED", "正在登录，请稍候") end
    local store, e = self.account()
    if not store then return nil, e or changed() end
    -- bus_gen: the worker's credentials generation; a request is refused if it changed before sending.
    return {store = store, gen = self.session and self.session.generation,
        bus_gen = self.bus and self.bus.sessionGeneration and self.bus:sessionGeneration() or nil}
end

function Reading:valid(ctx)
    return ctx ~= nil and not ctx.cancelled and self.account() == ctx.store
        and (not self.session or (self.session.generation == ctx.gen and not self.session:isTransitioning()))
end

-- After an account change: in-flight merges belong to the old account; their results are dropped.
-- After an account change: operations in progress are void, and the files their packs held are
-- released (their callbacks may never come).
function Reading:reset()
    self.inflight = {}
    for pins in pairs(self.pack_pins) do self.library:unpinFiles(pins) end
    self.pack_pins = {}
end

-- book: {ref, detail, toc} as Catalog returns it. volume_id: the wenku volume (its own translation
-- counts decide). settings: candidate settings instead of the saved ones.
function Reading:profile(book, volume_id, settings)
    -- A work known only offline from a download: that download's profile, unless settings are given.
    if book.fixed_profile and not settings then
        if book.offline_fallback and book.ref.kind == "wenku" and book.downloads[volume_id] then
            return Language.fromKey("wenku", book.downloads[volume_id].profile_key)
        end
        return book.fixed_profile
    end
    local kind = book.ref.kind
    local available
    if kind == "web" then
        -- A work known only from its saved chapter order (offline, no detail cached) has no counts.
        available = book.detail.counts and Language.availableFromCounts(book.detail.counts) or nil
    elseif volume_id then
        for _, v in ipairs(book.detail.volumes or {}) do
            if v.volume_id == volume_id then
                local known = false
                for _, n in pairs(v.counts or {}) do if type(n) == "number" then known = true end end
                if known then available = Language.availableFromCounts(v.counts) end
            end
        end
    end
    return Language.effective(settings or self.settings(), kind, available)
end

-- Download jobs retain the per-volume translator counts even after page-cache eviction.
local function volume_counts(jobs)
    local counts = {}
    for _, job in ipairs(jobs) do
        local meta = job.spec.meta
        for _, v in ipairs(meta and meta.volumes or {}) do
            if v.counts then counts[v.volume_id] = v.counts end
        end
    end
    return counts
end

-- Shelf projection and activation must compute the same fallback, never the snapshot's fixed profile.
function Reading:resumeProfile(store, book, target)
    if book.ref.kind == "wenku" and not book.detail.volumes then
        local jobs, e = store:listJobs(book.ref.key)
        if not jobs then return nil, e end
        local volume = {volume_id = target, counts = volume_counts(jobs)[target]}
        book = {ref = book.ref, detail = {volumes = {volume}}}
    end
    return self:profile(book, target, self.settings())
end

-- Reconstruct a display-only catalog. Never write this partial snapshot back as a site detail
-- or use its size as a follow baseline. The persistent grouping retains order but not titles.
function Reading:offlineBook(store, ref, scope)
    local pubs, err = store:listPublications(ref.key, nil, {include_archived = true})
    if not pubs then return nil, err end
    local downloads, ids, titles, profiles = {}, {}, {}, {}
    local selected
    if scope and scope.chapter_ids then
        selected = {}
        for _, id in ipairs(scope.chapter_ids) do selected[id] = true end
    end
    local function add(id, pub, title)
        if downloads[id] or selected and not selected[id] then return end
        downloads[id], ids[#ids + 1], titles[id] = pub, id, title
    end
    -- Newest first within each class; a protected archive cannot displace a live download.
    for _, archived in ipairs({false, true}) do
        for _, pub in ipairs(pubs) do
            if pub.archived == archived and (pub.pinned or archived) and self.library.matchesDownload(pub, scope)
                and pub.path:sub(1, #store.root + 1) == store.root .. "/" and self.library:exists(pub.path) then
                local key = pub.profile_key
                profiles[key] = profiles[key] or Language.fromKey(ref.kind, key)
                if profiles[key] then
                    if ref.kind == "wenku" then add(pub.family_key, pub, pub.title)
                    else
                        for _, c in ipairs(pub.chapters) do add(c.chapter_id, pub, c.title) end
                    end
                end
            end
        end
    end
    if #ids == 0 then return nil, Errors.new("NOT_CACHED", "没有可用的下载文件") end
    local book = {ref = ref, offline_fallback = true, downloads = downloads}
    local jobs, je = store:listJobs(ref.key)
    if not jobs then return nil, je end
    local headings, meta = {}, {}
    for _, job in ipairs(jobs) do
        local spec = job.spec
        if spec.profile and profiles[spec.profile.key] then
            meta = spec.meta or meta
            if spec.kind == "volume" then headings[spec.family_key] = spec.title end
        end
    end
    local detail = {provider_id = ref.provider_id, title_zh = meta.title_zh, title_jp = meta.title_jp,
        authors = meta.authors, counts = meta.counts}
    book.detail = detail
    if ref.kind == "web" then
        local state, se = store:getTocState(ref.key)
        if se then return nil, se end
        local raw = {}
        for i, v in ipairs(state and state.volumes or {}) do
            raw[#raw + 1] = {titleZh = headings[v.key] or ("第 " .. i .. " 卷")}
            for _, id in ipairs(v.chapter_ids) do raw[#raw + 1] = {chapterId = id, titleZh = titles[id]} end
        end
        -- Normalize deduplicates ids, so locally retained chapters missing from the latest
        -- grouping remain reachable even after the author removed them.
        for _, id in ipairs(ids) do raw[#raw + 1] = {chapterId = id, titleZh = titles[id]} end
        book.toc = Toc.normalize(raw, state)
        book.downloaded_ordinals = {}
        for i, c in ipairs(book.toc.chapters) do
            if downloads[c.id] then book.downloaded_ordinals[#book.downloaded_ordinals + 1] = i end
        end
        local first = book.toc.chapters[book.downloaded_ordinals[1]]
        if not first then return nil, Errors.new("NOT_CACHED", "没有可用的下载章节") end
        book.first_downloaded = first.id
    else
        local counts = volume_counts(jobs)
        detail.volumes = {}
        for i, id in ipairs(ids) do
            local pub = downloads[id]
            detail.volumes[i] = {volume_id = id, title = pub.title, counts = counts[id],
                profile_key = pub.profile_key, format = pub.format}
        end
        Volume.arrange(detail.volumes, detail.title_jp)
        for _, volume in ipairs(detail.volumes) do
            -- The label given among all volumes of the work beats one derived from the downloaded few.
            local prefix = Meta.editionTitle(downloads[volume.volume_id].work_title, "")
            local label = prefix ~= "" and volume.title and volume.title:sub(1, #prefix) == prefix and volume.title:sub(#prefix + 1)
            if label and label ~= "" and label ~= volume.volume_id then volume.label = label end
        end
        book.first_downloaded = detail.volumes[1].volume_id
    end
    local first = downloads[book.first_downloaded]
    book.fixed_profile = profiles[first.profile_key]
    if not Meta.workName(detail) then
        detail.title_zh = Meta.realTitle(first.work_title)
        if not detail.title_zh then
            local progress = store:getProgress(ref.key)
            detail.title_zh = progress and Meta.realTitle(progress.title)
        end
    end
    return book
end

-- A tap on a local entry names a specific revision, including protected archives. Recheck it
-- against the current account; a removed file must never trigger a network download.
local function open_download(self, store, book, target, done)
    local entry = book.downloads[target]
    local pub, err
    if entry then pub, err = store:getPublication(entry.pub_id) end
    if not pub or pub.book_key ~= book.ref.key or pub.path ~= entry.path or pub.revision ~= entry.revision
        or not self.library:exists(pub.path) then
        return done(nil, err or Errors.new("NOT_CACHED", "没有可用的下载文件"))
    end
    book.fixed_profile = Language.fromKey(book.ref.kind, pub.profile_key)
    return done(pub, nil, pub.chapter_index[target])
end

-- Only a checkpoint may override the current settings. Never repeat the lookup by profile after
-- finding its exact publication: another pinned revision would lose the host's saved position.
function Reading:offlinePublication(store, book, target, position)
    local ref, library = book.ref, self.library
    if position and position.pub_id then
        local pub, e = store:getPublication(position.pub_id)
        if e then return nil, e end
        if pub and pub.book_key == ref.key and pub.path:sub(1, #store.root + 1) == store.root .. "/"
            and (not position.revision or pub.revision == position.revision)
            and (ref.kind == "web" and pub.chapter_index[target] or ref.kind == "wenku" and pub.kind == "wenku" and pub.family_key == target)
            and library:exists(pub.path) then
            local profile = Language.fromKey(ref.kind, pub.profile_key)
            if profile then return pub, nil, profile end
        end
    end
    local profile = self:resumeProfile(store, book, target)
    if profile then
        local find = ref.kind == "web" and library.findChapter or library.findWenku
        local pub = find(library, store, ref.key, target, profile.key)
        if pub then return pub, nil, profile end
    end
    return nil, Errors.new("NOT_CACHED", "当前语言未下载")
end

-- The Japanese original as its own profile: reading it once never fills the Chinese profile's files.
function Reading.originalProfile(kind)
    return Language.original(kind or "web")
end

local title_of = Meta.workName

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

-- foreground: the reader is waiting for the result (not prefetch, not a queued download). The request
-- leaves only under the credentials generation the operation started with.
function Reading:_submit(ctx, op, payload, done, foreground)
    if ctx.run_step then
        local callback = done
        done = function(...) ctx.run_step(callback, ...) end
    end
    return self.bus:submit(op, payload, {foreground = foreground == true, expected_gen = ctx.bus_gen}, done)
end

-- done(fragment, err, packed): the stored fragment or a fresh one from the worker. opts.pack asks the
-- worker to pack the fresh chapter alone in the same job; packed is that staged EPUB. opts.on_job(id)
-- learns the worker job.
function Reading:fragment(ctx, book, chapter_id, profile, opts, done)
    local ref = book.ref
    local f = not opts.refresh and self.library:fragment(ctx.store, ref.key, chapter_id, profile.key)
    if f and (f.complete or opts.accept_incomplete) then return done(f) end
    local job = self:_submit(ctx, "chapter", {provider_id = ref.provider_id, novel_id = ref.novel_id, chapter_id = chapter_id,
        profile = profile, max_w = self.screen.w, max_h = self.screen.h,
        pack = opts.pack and {title = title_of(book), author = author_of(book), book_id = ref.storage_key,
            source_url = source_url(ref)} or nil},
        function(res, err)
            if not self:valid(ctx) then return done(nil, changed()) end
            if not res then return done(nil, err) end
            local rec, ce = self.library:commitFragment(ctx.store, ref.key, res)
            if not rec then return done(nil, ce) end
            done(rec, nil, res.pack)
        end, opts.foreground)
    if opts.on_job and job then opts.on_job(job) end
end

-- The pack request goes to the worker as a file: a long volume's manifest (paths, titles, revisions,
-- illustrations) does not fit in one 64 KiB IPC frame. Paths are written relative to the account's
-- content directory (16384 illustrations of a 256-chapter Scribe volume stay near 3 MiB).
Reading.MANIFEST_MAX_BYTES = 16 * 1024 * 1024

-- The caller's chapter and asset tables keep their absolute paths: the file is written from copies.
function Reading:_manifest(ctx, manifest)
    local base = ctx.store.root .. "/content"
    local out = {}
    for k, v in pairs(manifest) do out[k] = v end
    for _, key in ipairs({"chapters", "assets"}) do
        local list = {}
        for i, item in ipairs(manifest[key]) do
            if item.path:sub(1, #base + 1) ~= base .. "/" then return nil, Errors.new("INVALID_REQUEST", "合包文件不在账号目录") end
            local copy = {}
            for k, v in pairs(item) do copy[k] = v end
            copy.path = item.path:sub(#base + 2)
            list[i] = copy
        end
        out[key] = list
    end
    out.base = base
    manifest = out
    local encoded, e = JsonFast.encode(manifest, {max_bytes = Reading.MANIFEST_MAX_BYTES})
    if not encoded then return nil, e end
    self.manifest_seq = self.manifest_seq + 1
    local dir = ctx.store.root .. "/tmp"
    self.library:_mkdir(dir)
    local path = string.format("%s/pack-%d-%d.json", dir, os.time(), self.manifest_seq)
    local f = io.open(path, "wb")
    if not f then return nil, Errors.new("DISK_FULL", "无法写入合包清单") end
    local ok = f:write(encoded)
    if not f:close() or not ok then os.remove(path); return nil, Errors.new("DISK_FULL", "无法写入合包清单") end
    return path
end

-- fragments: stored fragment records in reading order. meta: kind, family_key, pinned, title, foreground.
function Reading:pack(ctx, book, profile, fragments, meta, done)
    local chapters, assets, seen = {}, {}, {}
    for i, f in ipairs(fragments) do
        chapters[i] = {chapter_key = f.chapter_id, title = f.title, path = f.path, content_revision = f.content_revision}
        for _, a in ipairs(f.assets) do
            if not seen[a.name] then
                seen[a.name] = true
                assets[#assets + 1] = {name = a.name, path = a.path, media_type = a.media_type, content_revision = a.content_revision}
            end
        end
    end
    local manifest, me = self:_manifest(ctx, {title = meta.title, author = author_of(book), book_id = book.ref.storage_key,
        revision = Publication.revision(profile.key, fragments), language = EPUB_LANG[profile.mode],
        source_url = source_url(book.ref), chapters = chapters, assets = assets})
    if not manifest then return done(nil, me) end
    -- The listed files (absolute paths) stay until the worker has read them: a fragment replaced
    -- meanwhile must not take them away.
    local pinned = {}
    for _, c in ipairs(chapters) do pinned[#pinned + 1] = c.path end
    for _, a in ipairs(assets) do pinned[#pinned + 1] = a.path end
    self.library:pinFiles(pinned)
    self.pack_pins[pinned] = true
    local job = self:_submit(ctx, "pack", {manifest = manifest}, function(res, err)
        if self.pack_pins[pinned] then
            self.pack_pins[pinned] = nil
            self.library:unpinFiles(pinned)
        end
        os.remove(manifest)
        if not self:valid(ctx) then
            -- Given up while the worker was reading them: nothing else may need these fragments.
            if ctx.cancelled and self.account() == ctx.store then self.library:collectFragments(ctx.store) end
            return done(nil, changed())
        end
        if not res then return done(nil, err) end
        local list = {}
        for i, f in ipairs(fragments) do list[i] = {chapter_id = f.chapter_id, title = f.title} end
        local pub, ce = self.library:commitPublication(ctx.store, {book_key = book.ref.key, work_title = title_of(book), kind = meta.kind,
            family_key = meta.family_key, profile_key = profile.key, title = meta.title, chapters = list, pinned = meta.pinned,
            format = "epub", beyond = meta.beyond}, res.path, res.sha256, res.bytes)
        if not pub then return done(nil, ce) end
        done(pub)
    end, meta.foreground)
    if not job then os.remove(manifest) end
    if meta.on_job and job then meta.on_job(job) end
end

-- done(pub, err, spine_index). opts: prefetch, profile (override; Reading.originalProfile for the
-- Japanese original).
function Reading:openChapter(book, chapter_id, opts, done)
    opts = opts or {}
    local ctx, ce = self:context()
    if not ctx then return done(nil, ce) end
    if opts.downloaded then return open_download(self, ctx.store, book, chapter_id, done) end
    local profile, pe = opts.profile, nil
    if not profile then profile, pe = self:profile(book) end
    if not profile then return done(nil, pe) end
    local pub, index = self.library:findChapter(ctx.store, book.ref.key, chapter_id, profile.key)
    -- Its access time is renewed by the reading checkpoint, not by a write here (P10).
    if pub then return done(pub, nil, index) end
    local foreground = not opts.prefetch
    local key = book.ref.key .. "\0" .. chapter_id .. "\0" .. profile.key
    local entry = self.inflight[key]
    if entry then
        entry.waiters[#entry.waiters + 1] = done
        -- The reader now waits for what started as a prefetch: collect it at the foreground pace.
        if foreground and not entry.foreground then
            entry.foreground = true
            if entry.job then self.bus:promote(entry.job) end
        end
        return
    end
    entry = {waiters = {done}, foreground = foreground}
    self.inflight[key] = entry
    local function finish(p, e)
        if self.inflight[key] == entry then
            self.inflight[key] = nil
            if not p and self:valid(ctx) then self.library:evictPrefetch(ctx.store) end
        end
        for _, w in ipairs(entry.waiters) do
            local ok, we = pcall(w, p, e, p and p.chapter_index[chapter_id])
            if not ok then io.stderr:write("kovelia: reading waiter failed: ", tostring(we), "\n") end
        end
    end
    local function on_job(job) entry.job = job end
    self:fragment(ctx, book, chapter_id, profile, {accept_incomplete = true, foreground = foreground, pack = true,
        on_job = on_job}, function(f, fe, packed)
        if not f then return finish(nil, fe) end
        local meta = {kind = "chapter", family_key = chapter_id, pinned = false, foreground = entry.foreground,
            title = Meta.editionTitle(title_of(book), f.title or chapter_id), on_job = on_job}
        if not packed then return self:pack(ctx, book, profile, {f}, meta, finish) end
        local committed, me = self.library:commitPublication(ctx.store, {book_key = book.ref.key, work_title = title_of(book), kind = meta.kind,
            family_key = chapter_id, profile_key = profile.key, title = meta.title,
            chapters = {{chapter_id = f.chapter_id, title = f.title}}, pinned = false, format = "epub"},
            packed.path, packed.sha256, packed.bytes)
        finish(committed, me)
    end)
end

-- The chapter `step` places away from `chapter_id` in catalog order, or nil.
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
    local count = self.prefetch_count and self.prefetch_count() or 1
    if count == 0 then return done and done(nil) end
    local ctx, e = self:context()
    if not ctx then return done and done(nil, e) end
    local profile, pe = self:profile(book)
    if not profile then return done and done(nil, pe) end
    local function step(pub, err)
        if not self:valid(ctx) then return done and done(nil, changed()) end
        local next_id = count > 0 and Reading.neighbor(book, chapter_id, 1)
        if not next_id or err then return done and done(pub, err) end
        count, chapter_id = count - 1, next_id
        self:openChapter(book, next_id, {prefetch = true, profile = profile}, step)
    end
    step()
end

-- A complete fragment can be packed offline; only pinned publications count as manual downloads.
-- Project the entire catalog from three bulk queries, without opening any chapter files.
function Reading:offlineSummary(store, book, profile)
    local key = book.ref.key
    local fragments, e = store:fragmentStats(key, profile.key)
    if not fragments then return nil, e end
    local pubs, pe = store:listPublications(key, profile.key)
    if not pubs then return nil, pe end
    local translators, te = store:fragmentTranslators(key)
    if not translators then return nil, te end
    local available, downloaded = {}, {}
    for _, pub in ipairs(pubs) do
        for _, c in ipairs(pub.chapters) do
            available[c.chapter_id] = true
            if pub.pinned then downloaded[c.chapter_id] = true end
        end
    end
    local readable, contiguous = 0, 0
    for i, c in ipairs(book.toc.chapters) do
        if available[c.id] or fragments[c.id] then
            readable = readable + 1
            if contiguous == i - 1 then contiguous = i end
        end
    end
    return {readable = readable, total = #book.toc.chapters, contiguous_to = contiguous,
        downloaded_set = downloaded, translators_by_chapter = translators}
end

-- next_n includes the current chapter; unread starts after the last checkpoint.
function Reading:chapterSelection(store, book, profile, kind, opts)
    opts = opts or {}
    local summary, e = self:offlineSummary(store, book, profile)
    if not summary then return nil, e end
    local toc, ids = book.toc, {}
    if kind == "volume" then
        ids = Toc.volumeChapters(toc, opts.volume_key)
    elseif kind == "next_n" or kind == "unread" then
        local progress, pe = store:getProgress(book.ref.key)
        if pe then return nil, pe end
        local ordinal = Toc.ordinalOf(toc, opts.chapter_id or progress and progress.chapter_id)
        local first = kind == "unread" and ((ordinal or 0) + 1) or (ordinal or 1)
        local last = kind == "unread" and #toc.chapters or first + (opts.n or 20) - 1
        for i = first, math.min(last, #toc.chapters) do ids[#ids + 1] = toc.chapters[i].id end
    else
        return nil, Errors.new("INVALID_REQUEST", "下载范围无效")
    end
    return ids, summary.downloaded_set
end

-- done(pub, err). A wenku volume for the effective profile of that volume, downloaded and verified once.
-- opts: profile (override), ctx (an operation's account binding).
function Reading:openWenku(book, volume_id, opts, done)
    opts = opts or {}
    local ctx, ce = opts.ctx, nil
    if not ctx then ctx, ce = self:context() end
    if not ctx then return done(nil, ce) end
    if opts.downloaded then return open_download(self, ctx.store, book, volume_id, done) end
    local profile, pe = opts.profile, nil
    if not profile then profile, pe = self:profile(book, volume_id) end
    if not profile then return done(nil, pe) end
    local pub = not opts.refresh and self.library:findWenku(ctx.store, book.ref.key, volume_id, profile.key)
    if pub then return done(pub) end
    local job = self:_submit(ctx, "wenku_volume", {novel_id = book.ref.novel_id, volume_id = volume_id, profile = profile}, function(res, err)
        if not self:valid(ctx) then return done(nil, changed()) end
        if not res then return done(nil, err) end
        local committed, me = self.library:commitPublication(ctx.store, {book_key = book.ref.key, work_title = title_of(book), kind = "wenku",
            family_key = volume_id, profile_key = profile.key, title = Meta.editionTitle(title_of(book), Volume.labelOf(book.detail, volume_id)), chapters = {},
            pinned = true, format = res.format}, res.path, res.sha256, res.bytes)
        if not committed then return done(nil, me) end
        done(committed)
    end, opts.foreground)
    if opts.on_job and job then opts.on_job(job) end
end

-- After a language or translator change: other profiles' prefetched files go first.
function Reading:profileChanged(profile)
    local store = self.account()
    if profile and store then store:demotePrefetch(profile.key) end
end

Reading.EPUB_LANG = EPUB_LANG
return Reading
