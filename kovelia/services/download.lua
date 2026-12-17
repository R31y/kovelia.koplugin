-- Downloads the reader asked for (ARCHITECTURE 4.2, 4.6, 5.4, 7): a web-novel volume or a chosen range
-- of chapters, packed into as few EPUBs as the device budget allows (Packaging.slice; one chapter over
-- the budget becomes a book of its own), or a wenku volume. Jobs live in AccountDB with the effective
-- profile fixed when they were queued, and run one at a time.
-- A run belongs to the account it started in: after an account change every pending callback is
-- void and nothing is written anywhere. Suspend and a lost connection leave the job queued; it
-- continues on resume or reconnect. A chapter that fails while the device is online is recorded on the
-- job; retrying runs the job again, where stored chapters are not fetched again and the whole range is
-- packed as a new revision of the same family.
local Packaging = require("kovelia.core.domain.packaging")
local Hash = require("kovelia.core.infra.hash")
local Errors = require("kovelia.core.domain.errors")

local Download = {}
Download.__index = Download

local LIFECYCLE = {SUSPENDED = true, NETWORK_OFFLINE = true, CANCELLED = true}
local FINISHED = {done = true, failed = true, partial = true}

-- opts: reading, library, bus (lifecycle state), mem_mib (device memory: packaging budget),
-- load_book (function(book_key, done(book)) from the account's cache: resuming after a restart),
-- schedule (function(delay, fn)), on_change (function(job, err)), clock
function Download.new(opts)
    return setmetatable({reading = opts.reading, library = opts.library, bus = opts.bus, load_book = opts.load_book,
        schedule = opts.schedule or function(_, fn) fn() end, limits = Packaging.limits(opts.mem_mib),
        on_change = opts.on_change or function() end, clock = opts.clock or os.time,
        epoch = 0, running = nil, books = {}, loading = {}, paused = false}, Download)
end

-- Length-prefixed, so no two chapter lists encode alike whatever characters their IDs contain.
local function encode_ids(ids)
    local out = {}
    for i, id in ipairs(ids or {}) do out[i] = #id .. ":" .. id end
    return table.concat(out)
end

function Download.jobId(book_key, spec)
    return Hash.sha256(table.concat({book_key, spec.kind, spec.volume_id or "", encode_ids(spec.chapter_ids),
        spec.profile and spec.profile.key or "", spec.family_key or ""}, "\0")):sub(1, 24)
end

-- After an account change: callbacks of the run in progress are void.
function Download:reset()
    self.epoch = self.epoch + 1
    self.running, self.books, self.loading, self.paused = nil, {}, {}, false
end

-- spec: {kind = "volume" | "range", title, chapter_ids, family_key} or {kind = "wenku", volume_id, title}.
-- The effective profile is fixed now. Returns the job or nil, err.
function Download:enqueue(book, spec)
    local ctx, ce = self.reading:context()
    if not ctx then return nil, ce end
    if not spec.profile then
        local profile, pe = self.reading:profile(book, spec.volume_id)
        if not profile then return nil, pe end
        spec.profile = profile
    end
    local id = Download.jobId(book.ref.key, spec)
    spec.family_key = spec.family_key or ("dl-" .. id:sub(1, 12))
    local existing = ctx.store:getJob(id)
    self.books[id] = book
    if existing and not FINISHED[existing.state] then
        self:pump()
        return existing
    end
    local job = {job_id = id, book_key = book.ref.key, spec = spec, state = "queued", created_at = self.clock(),
        progress = {done = existing and existing.progress.done or {}, failed = {}, files = 0,
            total = spec.kind == "wenku" and 1 or #spec.chapter_ids}}
    local ok, e = ctx.store:saveJob(job)
    if not ok then return nil, e end
    self:pump()
    return job
end

-- Runs a finished job with failed chapters again (same job, same family).
function Download:retry(book, job)
    if job.state ~= "partial" and job.state ~= "failed" then return nil end
    return self:enqueue(book, job.spec)
end

function Download:_save(ctx, job, err)
    local ok, e = ctx.store:saveJob(job)
    self.on_change(job, err or e)
    return ok, e
end

function Download:pump()
    if self.running or self.paused then return end
    local ctx = self.reading:context()
    if not ctx then return end
    for _, job in ipairs(ctx.store:listJobs() or {}) do
        if job.state == "queued" or job.state == "running" then
            local book = self.books[job.job_id]
            if book then
                return self:_start(ctx, job, book)
            elseif self.load_book and not self.loading[job.job_id] then
                -- Queued before a restart: the work's data comes from the account's cache.
                self.loading[job.job_id] = true
                local epoch = self.epoch
                self.load_book(job.book_key, function(loaded)
                    if epoch ~= self.epoch then return end
                    self.loading[job.job_id] = nil
                    if loaded then self.books[job.job_id] = loaded; self:pump() end
                end)
            end
        end
    end
end

function Download:_start(ctx, job, book)
    local run = {ctx = ctx, epoch = self.epoch, job = job}
    self.running = run
    job.state = "running"
    if not self:_save(ctx, job) then self.running = nil; return end
    self:_run(run, book)
end

-- True while the callback still belongs to the current run of the current account.
function Download:_current(run)
    return self.running == run and run.epoch == self.epoch and self.reading:valid(run.ctx)
end

-- A lifecycle stop is a pause only while the device is actually suspended or offline; otherwise the
-- receipt is late (resume already happened) and the job continues on the next tick.
function Download:_lifecycle(run)
    local job = run.job
    self.running = nil
    job.state = "queued"
    self:_save(run.ctx, job)
    if self.bus and (self.bus:isPaused() or self.bus:isNetworkDown()) then
        self.paused = true
    else
        local epoch = self.epoch
        self.schedule(0, function() if epoch == self.epoch then self:pump() end end)
    end
end

function Download:_finish(run, state, err)
    local job = run.job
    self.running = nil
    job.state, job.error = state, err
    self.books[job.job_id] = nil
    self:_save(run.ctx, job, err)
    local epoch = self.epoch
    self.schedule(0, function() if epoch == self.epoch then self:pump() end end)
end

-- Ends the run on an error: account changes stop everything, lifecycle stops pause, others fail.
function Download:_stop(run, err)
    local code = err and err.code
    if code == "ACCOUNT_CHANGED" then self.running = nil; return end
    if LIFECYCLE[code] then return self:_lifecycle(run) end
    self:_finish(run, "failed", err)
end

function Download:_run(run, book)
    local job, spec, ctx = run.job, run.job.spec, run.ctx
    local profile = spec.profile
    if spec.kind == "wenku" then
        return self.reading:openWenku(book, spec.volume_id, {profile = profile, ctx = ctx}, function(pub, err)
            if not self:_current(run) then return end
            if not pub then return self:_stop(run, err) end
            job.progress.files = 1
            job.progress.done[spec.volume_id] = true
            self:_finish(run, "done")
        end)
    end
    local ids, fragments, i = spec.chapter_ids, {}, 0
    local function pack_all()
        local items = {}
        for _, f in ipairs(fragments) do
            local assets = {}
            for k, a in ipairs(f.assets) do assets[k] = {name = a.name, bytes = a.bytes} end
            items[#items + 1] = {entry = f, xhtml_bytes = f.bytes, assets = assets}
        end
        if #items == 0 then return self:_finish(run, "failed", Errors.new("NO_CHAPTER", "没有下载成功的章节")) end
        local slices = Packaging.slice(items, self.limits)
        -- Packing is idempotent (equal content commits the same file), so a resumed job packs again.
        job.progress.files = 0
        local n = 0
        local function next_slice()
            n = n + 1
            local slice = slices[n]
            if not slice then
                return self:_finish(run, next(job.progress.failed) and "partial" or "done")
            end
            local list = {}
            for k, item in ipairs(slice) do list[k] = item.entry end
            local title = spec.title or ""
            if #slices > 1 then title = title .. string.format("（%d/%d）", n, #slices) end
            self.reading:pack(ctx, book, profile, list, {kind = spec.kind, family_key = spec.family_key .. "#" .. n,
                pinned = true, title = self.reading.title(book) .. " — " .. title}, function(pub, err)
                if not self:_current(run) then return end
                if not pub then return self:_stop(run, err) end
                job.progress.files = job.progress.files + 1
                if not self:_save(ctx, job) then self.running = nil; return end
                next_slice()
            end)
        end
        next_slice()
    end
    local function next_chapter()
        i = i + 1
        local id = ids[i]
        if not id then return pack_all() end
        self.reading:fragment(ctx, book, id, profile, {accept_incomplete = false}, function(f, err)
            if not self:_current(run) then return end
            if not f then
                local code = err and err.code
                if code == "ACCOUNT_CHANGED" then self.running = nil; return end
                -- Suspended or offline now: pause. Online (a failed connection, a late cancel): this
                -- chapter failed and the job goes on.
                if LIFECYCLE[code] and self.bus and (self.bus:isPaused() or self.bus:isNetworkDown()) then
                    return self:_lifecycle(run)
                end
                job.progress.failed[id] = code or "FAILED"
            else
                job.progress.failed[id] = nil
                job.progress.done[id] = true
                fragments[#fragments + 1] = f
            end
            if not self:_save(ctx, job) then self.running = nil; return end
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

return Download
