-- Downloads the reader asked for (ARCHITECTURE 4.2, 7): a web-novel volume or a chosen range of
-- chapters, packed into as few EPUBs as the device budget allows (Packaging.slice; one chapter over
-- the budget becomes a book of its own), or a wenku volume. Jobs are kept in AccountDB and run one at
-- a time. Chapters that fail are listed on the job for a retry while the rest are still packed.
-- Suspend and loss of network leave a job queued (only prefetch and covers are dropped there); it
-- continues on resume or reconnect.
local Packaging = require("kovelia.core.domain.packaging")
local Hash = require("kovelia.core.infra.hash")

local Download = {}
Download.__index = Download

local PAUSE = {SUSPENDED = true, NETWORK_OFFLINE = true, CANCELLED = true}

-- opts: reading (Reading), library (Library), mem_mib (device memory, picks the budget),
-- on_change (function(job) — progress for the UI), clock
function Download.new(opts)
    return setmetatable({reading = opts.reading, library = opts.library, limits = Packaging.limits(opts.mem_mib),
        on_change = opts.on_change or function() end, clock = opts.clock or os.time, running = nil, books = {}}, Download)
end

function Download:_store() return self.library.account() end

local function job_id(book_key, spec)
    local parts = {book_key, spec.kind, spec.volume_id or "", table.concat(spec.chapter_ids or {}, ",")}
    return Hash.sha256(table.concat(parts, "\0")):sub(1, 24)
end

-- spec: {kind = "volume" | "range", title, chapter_ids} or {kind = "wenku", volume_id, title}.
-- book is kept in memory for the run (catalog data); a job resumed after a restart reloads it.
function Download:enqueue(book, spec)
    local store = self:_store()
    if not store then return nil end
    local id = job_id(book.ref.key, spec)
    local existing = store:getJob(id)
    if existing and existing.state ~= "done" and existing.state ~= "failed" then return existing end
    local job = {job_id = id, book_key = book.ref.key, spec = spec, state = "queued", created_at = self.clock(),
        progress = {done = {}, failed = {}, files = 0, total = spec.kind == "wenku" and 1 or #spec.chapter_ids}}
    local ok, e = store:saveJob(job)
    if not ok then return nil, e end
    self.books[id] = book
    self:pump()
    return job
end

function Download:_save(job)
    local store = self:_store()
    if store then store:saveJob(job) end
    self.on_change(job)
end

function Download:pump()
    if self.running or self.paused then return end
    local store = self:_store()
    if not store then return end
    for _, job in ipairs(store:listJobs() or {}) do
        if job.state == "queued" or job.state == "running" then
            local book = self.books[job.job_id]
            if book then
                self.running = job
                job.state = "running"
                self:_save(job)
                return self:_run(job, book)
            end
        end
    end
end

function Download:_finish(job, state, err)
    self.running = nil
    if state == "paused" then
        job.state = "queued"
        self.paused = true
    else
        job.state, job.error = state, err
        self.books[job.job_id] = nil
    end
    self:_save(job)
    if state ~= "paused" then self:pump() end
end

function Download:_run(job, book)
    local spec = job.spec
    if spec.kind == "wenku" then
        return self.reading:openWenku(book, spec.volume_id, {}, function(pub, err)
            if pub then job.progress.files = 1; job.progress.done[spec.volume_id] = true; return self:_finish(job, "done") end
            self:_finish(job, err and PAUSE[err.code] and "paused" or "failed", err)
        end)
    end
    local profile, pe = self.reading:profile(book)
    if not profile then return self:_finish(job, "failed", pe) end
    local ids, fragments, i = spec.chapter_ids, {}, 0
    local function pack_all()
        local items = {}
        for _, f in ipairs(fragments) do
            local assets = {}
            for k, a in ipairs(f.assets) do assets[k] = {name = a.name, bytes = a.bytes} end
            items[#items + 1] = {entry = f, xhtml_bytes = f.bytes, assets = assets}
        end
        local slices = Packaging.slice(items, self.limits)
        local n = 0
        local function next_slice()
            n = n + 1
            local slice = slices[n]
            if not slice then
                local failed = next(job.progress.failed) ~= nil
                return self:_finish(job, failed and "partial" or "done")
            end
            local list = {}
            for k, item in ipairs(slice) do list[k] = item.entry end
            local title = spec.title or ""
            if #slices > 1 then title = title .. string.format("（%d/%d）", n, #slices) end
            self.reading:pack(book, profile, list, {kind = spec.kind, family_key = (spec.family_key or job.job_id) .. "#" .. n,
                pinned = true, title = (book.detail.title_zh or book.detail.title_jp or "") .. " — " .. title}, function(pub, err)
                if not pub then return self:_finish(job, err and PAUSE[err.code] and "paused" or "failed", err) end
                job.progress.files = job.progress.files + 1
                self:_save(job)
                next_slice()
            end)
        end
        if #slices == 0 then return self:_finish(job, "failed", {code = "NO_CHAPTER", message = "没有下载成功的章节"}) end
        next_slice()
    end
    local function next_chapter()
        i = i + 1
        local id = ids[i]
        if not id then return pack_all() end
        self.reading:fragment(book, id, profile, {accept_incomplete = false}, function(f, err)
            if not f then
                if err and PAUSE[err.code] then return self:_finish(job, "paused", err) end
                job.progress.failed[id] = err and err.code or "FAILED"
            else
                job.progress.failed[id] = nil
                job.progress.done[id] = true
                fragments[#fragments + 1] = f
            end
            self:_save(job)
            next_chapter()
        end)
    end
    next_chapter()
end

-- Lifecycle: a paused queue resumes on wake-up or reconnect.
function Download:resume()
    self.paused = false
    self:pump()
end

-- Failed chapters of a partial job are queued again as a new range.
function Download:retry(book, job)
    local ids = {}
    for _, id in ipairs(job.spec.chapter_ids or {}) do if job.progress.failed[id] then ids[#ids + 1] = id end end
    if #ids == 0 then return nil end
    return self:enqueue(book, {kind = "range", title = job.spec.title, chapter_ids = ids, family_key = job.job_id .. ":retry"})
end

return Download
