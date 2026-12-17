-- Downloads the reader asked for (ARCHITECTURE 4.2, 4.6, 5.4, 7): a web-novel volume or a chosen range
-- of chapters, packed into as few EPUBs as the device budget allows (Packaging.slice; one chapter over
-- the budget becomes a book of its own), or a wenku volume. A job lives in AccountDB with everything it
-- needs fixed when it was queued: the effective profile, its family, and the work's titles, authors and
-- translation counts (a restart resumes it without the detail cache). Jobs run one at a time.
-- A run belongs to the account it started in: after an account change or a voided sign-in its pending
-- callbacks are void and nothing is written. Suspend and loss of network (also a cancellation that
-- arrives after the reconnect) leave the job queued; it continues on resume or reconnect. A failed
-- connection while online is a failure: a web chapter is recorded on the job, a wenku volume is tried
-- again after 5 and 30 s, then the job fails. Retrying runs the same job: stored chapters are not
-- fetched again. Chapters are packed in runs of consecutive successes, so a book never skips a chapter
-- that failed. When a run finishes, its books replace every earlier file of the job's family (earlier
-- revisions and books it no longer produces): retired like old revisions, so an opened or annotated
-- file is archived, never deleted.
local Packaging = require("kovelia.core.domain.packaging")
local Hash = require("kovelia.core.infra.hash")
local Errors = require("kovelia.core.domain.errors")
local Identity = require("kovelia.domain.identity")

local Download = {}
Download.__index = Download

Download.WENKU_RETRY = {5, 30}
-- Restarts after a cancellation that arrived while the device was already online again, before the
-- queue waits for resume().
Download.MAX_LATE_RESTARTS = 3

local FINISHED = {done = true, failed = true, partial = true}

-- opts: reading, library, bus (lifecycle state), mem_mib (device memory: packaging budget),
-- schedule (function(delay, fn)), on_change (function(job, err)), clock
function Download.new(opts)
    return setmetatable({reading = opts.reading, library = opts.library, bus = opts.bus,
        schedule = opts.schedule or function(_, fn) fn() end, limits = Packaging.limits(opts.mem_mib),
        on_change = opts.on_change or function() end, clock = opts.clock or os.time,
        epoch = 0, running = nil, paused = false, halted = false, late_restarts = 0}, Download)
end

-- Length-prefixed, so no two chapter lists encode alike whatever characters their IDs contain.
local function encode_ids(ids)
    local out = {}
    for i, id in ipairs(ids or {}) do out[i] = #id .. ":" .. id end
    return table.concat(out)
end

local function copy(t)
    local out = {}
    for k, v in pairs(t) do out[k] = v end
    return out
end

-- What a job needs of the work to fetch and pack it after a restart.
local function book_meta(book, volume_id)
    local d = book.detail or {}
    local meta = {title_zh = d.title_zh, title_jp = d.title_jp, authors = d.authors, counts = d.counts}
    if volume_id then
        for _, v in ipairs(d.volumes or {}) do
            if v.volume_id == volume_id then meta.volumes = {{volume_id = v.volume_id, counts = v.counts}} end
        end
    end
    return meta
end

local function job_book(job)
    local ref = Identity.fromKey(job.book_key)
    return ref and {ref = ref, detail = job.spec.meta or {}} or nil
end

-- The identity of a job: work, kind, volume, chapters, profile and family.
function Download.jobId(book_key, spec)
    return Hash.sha256(table.concat({book_key, spec.kind, spec.volume_id or "", encode_ids(spec.chapter_ids),
        spec.profile and spec.profile.key or "", spec.family_key or ""}, "\0")):sub(1, 24)
end

-- After an account change or a voided sign-in: callbacks of the run in progress are void.
function Download:reset()
    self.epoch = self.epoch + 1
    self.running, self.paused, self.halted, self.late_restarts = nil, false, false, 0
end

-- spec: {kind = "volume" | "range", title, chapter_ids, family_key} or {kind = "wenku", volume_id, title}.
-- The caller's table is not changed. Returns the job or nil, err.
function Download:enqueue(book, spec)
    local ctx, ce = self.reading:context()
    if not ctx then return nil, ce end
    spec = copy(spec)
    if not spec.profile then
        local profile, pe = self.reading:profile(book, spec.volume_id)
        if not profile then return nil, pe end
        spec.profile = profile
    end
    if spec.kind ~= "wenku" and type(spec.chapter_ids) ~= "table" then
        return nil, Errors.new("INVALID_REQUEST", "没有要下载的章节")
    end
    -- The family is fixed before the identity: the same request always names the same job.
    spec.family_key = spec.family_key or ("dl-" .. Download.jobId(book.ref.key, spec):sub(1, 12))
    spec.meta = book_meta(book, spec.volume_id)
    local id = Download.jobId(book.ref.key, spec)
    local existing = ctx.store:getJob(id)
    if existing and not FINISHED[existing.state] then
        self:pump()
        return existing
    end
    local job = {job_id = id, book_key = book.ref.key, spec = spec, state = "queued", created_at = self.clock(),
        progress = {done = existing and existing.progress.done or {}, failed = {}, files = 0, attempts = 0,
            total = spec.kind == "wenku" and 1 or #spec.chapter_ids}}
    local ok, e = ctx.store:saveJob(job)
    if not ok then return nil, e end
    self:pump()
    return job
end

-- Runs a finished job with failed chapters again: the same job, the same family.
function Download:retry(_, job)
    if job.state ~= "partial" and job.state ~= "failed" then return nil end
    local ctx, ce = self.reading:context()
    if not ctx then return nil, ce end
    local again = ctx.store:getJob(job.job_id) or job
    again.state, again.error = "queued", nil
    again.progress.failed, again.progress.attempts = {}, 0
    local ok, e = ctx.store:saveJob(again)
    if not ok then return nil, e end
    self:pump()
    return again
end

-- Persists a state change. A failure stops the automatic queue (the database and the run would
-- disagree); it is reported and the queue waits for resume().
function Download:_save(ctx, job, err)
    local ok, e = ctx.store:saveJob(job)
    if not ok then
        self.running, self.halted = nil, true
        self.on_change(job, e)
        return false
    end
    self.on_change(job, err)
    return true
end

function Download:_later(delay)
    local epoch = self.epoch
    self.schedule(delay, function() if epoch == self.epoch then self:pump() end end)
end

function Download:pump()
    if self.running or self.paused or self.halted then return end
    local ctx = self.reading:context()
    if not ctx then return end
    local now, wait = self.clock(), nil
    for _, job in ipairs(ctx.store:listJobs() or {}) do
        if job.state == "queued" or job.state == "running" then
            if (job.retry_at or 0) <= now then
                local book = job_book(job)
                if book then return self:_start(ctx, job, book) end
            else
                wait = math.min(wait or math.huge, job.retry_at - now)
            end
        end
    end
    -- Only jobs waiting to be tried again: look again when the first one is due.
    if wait then self:_later(wait) end
end

function Download:_start(ctx, job, book)
    local run = {ctx = ctx, epoch = self.epoch, job = job}
    self.running = run
    job.state, job.retry_at = "running", nil
    if not self:_save(ctx, job) then return end
    self:_run(run, book)
end

-- True while the callback still belongs to the current run of the current account.
function Download:_current(run)
    return self.running == run and run.epoch == self.epoch and self.reading:valid(run.ctx)
end

local function offline_now(self) return self.bus and (self.bus:isPaused() or self.bus:isNetworkDown()) end

-- A cancellation by suspend, network loss or shutdown, never a failed connection.
local function lifecycle(err)
    return err and (err.lifecycle == true or err.code == "SUSPENDED")
end

-- The job goes back to the queue. Suspended or offline: wait for resume(). Online already (the
-- cancellation arrived after the reconnect): continue shortly, a bounded number of times.
function Download:_requeue(run)
    local job = run.job
    self.running = nil
    job.state = "queued"
    if not self:_save(run.ctx, job) then return end
    if offline_now(self) then
        self.paused = true
    elseif self.late_restarts < Download.MAX_LATE_RESTARTS then
        self.late_restarts = self.late_restarts + 1
        self:_later(1)
    else
        self.paused = true
    end
end

function Download:_finish(run, state, err)
    local job = run.job
    self.running = nil
    self.late_restarts = 0
    job.state, job.error = state, err
    if not self:_save(run.ctx, job, err) then return end
    self:_later(0)
end

-- Ends the run on an error of a step that is not per chapter.
function Download:_stop(run, err)
    local code = err and err.code
    if code == "ACCOUNT_CHANGED" then self.running = nil; return end
    if lifecycle(err) then return self:_requeue(run) end
    -- Refused because the bus is shutting down: the job stays queued for the next session.
    if code == "CANCELLED" then self.running = nil; return end
    self:_finish(run, "failed", err)
end

-- A wenku download that failed while online: tried again after 5 and 30 s, then failed.
function Download:_wenkuFailed(run, err)
    if lifecycle(err) or (err and (err.code == "ACCOUNT_CHANGED" or err.code == "CANCELLED")) then
        return self:_stop(run, err)
    end
    local job = run.job
    local n = (job.progress.attempts or 0) + 1
    job.progress.attempts = n
    local delay = err and err.retryable ~= false and Download.WENKU_RETRY[n]
    if not delay then return self:_finish(run, "failed", err) end
    self.running = nil
    job.state, job.retry_at = "queued", self.clock() + delay
    if not self:_save(run.ctx, job, err) then return end
    self:_later(delay)
end

-- Consecutive successes in chapter order: a failed chapter ends a run, so no book skips it.
local function runs_of(ids, fragments_by_id)
    local out, current = {}, nil
    for _, id in ipairs(ids) do
        local f = fragments_by_id[id]
        if f then
            current = current or {}
            current[#current + 1] = f
        elseif current then
            out[#out + 1], current = current, nil
        end
    end
    if current then out[#out + 1] = current end
    return out
end

function Download:_run(run, book)
    local job, spec, ctx = run.job, run.job.spec, run.ctx
    local profile = spec.profile
    if spec.kind == "wenku" then
        return self.reading:openWenku(book, spec.volume_id, {profile = profile, ctx = ctx}, function(pub, err)
            if not self:_current(run) then return end
            if not pub then return self:_wenkuFailed(run, err) end
            job.progress.files = 1
            job.progress.done[spec.volume_id] = true
            self:_finish(run, "done")
        end)
    end
    local ids, fetched, i = spec.chapter_ids, {}, 0
    local function pack_all()
        local slices = {}
        for _, group in ipairs(runs_of(ids, fetched)) do
            local items = {}
            for _, f in ipairs(group) do
                local assets = {}
                for k, a in ipairs(f.assets) do assets[k] = {name = a.name, bytes = a.bytes} end
                items[#items + 1] = {entry = f, xhtml_bytes = f.bytes, assets = assets}
            end
            for _, slice in ipairs(Packaging.slice(items, self.limits)) do slices[#slices + 1] = slice end
        end
        if #slices == 0 then return self:_finish(run, "failed", Errors.new("NO_CHAPTER", "没有下载成功的章节")) end
        -- Packing is idempotent (equal content commits the same file), so a resumed job packs again.
        job.progress.files = 0
        local n, made = 0, {}
        local function next_slice()
            n = n + 1
            local slice = slices[n]
            if not slice then
                self:_retireOthers(ctx, job, made)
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
                made[pub.pub_id] = true
                job.progress.files = job.progress.files + 1
                if not self:_save(ctx, job) then return end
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
                if code == "ACCOUNT_CHANGED" or code == "CANCELLED" and not lifecycle(err) then
                    return self:_stop(run, err)
                end
                -- Cancelled by suspend or network loss (also when the receipt comes after the reconnect):
                -- the chapter is fetched again when the job continues.
                if lifecycle(err) then return self:_requeue(run) end
                job.progress.failed[id] = code or "FAILED"
            else
                job.progress.failed[id] = nil
                job.progress.done[id] = true
                fetched[id] = f
            end
            if not self:_save(ctx, job) then return end
            next_chapter()
        end)
    end
    next_chapter()
end

-- Every file of this job's family that the finished run did not produce.
function Download:_retireOthers(ctx, job, made)
    local prefix = job.spec.family_key .. "#"
    for _, pub in ipairs(ctx.store:listPublications(job.book_key, job.spec.profile.key) or {}) do
        if pub.family_key:sub(1, #prefix) == prefix and not made[pub.pub_id] then self.library:_retire(ctx.store, pub) end
    end
end

-- Lifecycle: a paused or halted queue resumes on wake-up or reconnect.
function Download:resume()
    self.paused, self.halted, self.late_restarts = false, false, 0
    self:pump()
end

return Download
