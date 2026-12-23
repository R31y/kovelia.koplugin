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
-- fetched again unless incomplete. Pack consecutive readable chapters, retaining old text on failed
-- volume refreshes. Only a complete run may retire surplus slices.
local Packaging = require("kovelia.core.domain.packaging")
local Hash = require("kovelia.core.infra.hash")
local Errors = require("kovelia.core.domain.errors")
local Meta = require("kovelia.domain.novelia_meta")
local Identity = require("kovelia.domain.identity")
local Library = require("kovelia.services.library")

local Download = {}
Download.__index = Download

Download.WENKU_RETRY = {5, 30}
-- Restarts after a cancellation that arrived while the device was already online again, before the
-- queue waits for resume().
Download.MAX_LATE_RESTARTS = 3

local FINISHED = {done = true, failed = true, partial = true}

-- opts: reading, library, bus (lifecycle state), mem_mib (device memory: packaging budget),
-- schedule (function(delay, fn)), unschedule (function(fn)), on_change (function(job, err)), clock
function Download.new(opts)
    return setmetatable({reading = opts.reading, library = opts.library, bus = opts.bus,
        schedule = opts.schedule or function(_, fn) fn() end, unschedule = opts.unschedule or function() end,
        limits = Packaging.limits(opts.mem_mib),
        on_change = opts.on_change or function() end, clock = opts.clock or os.time,
        epoch = 0, running = nil, paused = false, manual_paused = false, halted = false, late_restarts = 0}, Download)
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
    local meta = {title_zh = Meta.realTitle(d.title_zh), title_jp = Meta.realTitle(d.title_jp),
        authors = d.authors, counts = d.counts}
    if volume_id then
        for _, v in ipairs(d.volumes or {}) do
            if v.volume_id == volume_id then meta.volumes = {{volume_id = v.volume_id, label = v.label, counts = v.counts}} end
        end
    end
    return meta
end

local function job_book(job)
    local ref = Identity.fromKey(job.book_key)
    return ref and {ref = ref, detail = job.spec.meta or {}} or nil
end

-- A named volume grows in place. Anonymous requests still need the chapter list to derive a family.
function Download.jobId(book_key, spec)
    return Hash.sha256(table.concat({book_key, spec.kind, spec.volume_id or "",
        spec.kind == "volume" and spec.family_key and "" or encode_ids(spec.chapter_ids),
        spec.profile and spec.profile.key or "", spec.family_key or ""}, "\0")):sub(1, 24)
end

-- After an account change or a voided sign-in: callbacks of the run in progress are void.
function Download:reset()
    self.epoch = self.epoch + 1
    self:_release(self.running)
    self.paused, self.halted, self.late_restarts = false, false, 0
    self:_disarm()
end

-- The time a job waits for before its next attempt; kept in progress (persisted with the job).
local function retry_at(job) return job.progress and job.progress.retry_at or 0 end

-- A range family is also its deletion boundary. Even an explicitly supplied name may not
-- alias another job, including a caller-supplied name that collides with a derived one.
local function range_family(store, book_key, spec)
    local jobs, e = store:listJobs(book_key)
    if not jobs then return nil, e end
    local occupied = {}
    for _, job in ipairs(jobs) do
        local other = job.spec
        if other.kind == "range" and other.profile.key == spec.profile.key then
            occupied[other.family_key] = job.job_id
        end
    end
    local function available()
        local owner = occupied[spec.family_key]
        return not owner or owner == Download.jobId(book_key, spec)
    end
    if spec.family_key and available() then return spec.family_key end
    spec.family_key = nil
    local base = "dl-" .. Download.jobId(book_key, spec):sub(1, 12)
    spec.family_key = base
    local n = 1
    while not available() do
        n = n + 1
        spec.family_key = base .. "-" .. n
    end
    return spec.family_key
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
    if spec.kind == "wenku" then
        if not Identity.validId(spec.volume_id) then return nil, Errors.new("INVALID_REQUEST", "没有要下载的卷") end
        spec.family_key = spec.volume_id
    elseif type(spec.chapter_ids) ~= "table" then
        return nil, Errors.new("INVALID_REQUEST", "没有要下载的章节")
    elseif spec.kind == "range" then
        local family, e = range_family(ctx.store, book.ref.key, spec)
        if not family then return nil, e end
        spec.family_key = family
    end
    -- The family is fixed before the identity: the same request always names the same job.
    spec.family_key = spec.family_key or ("dl-" .. Download.jobId(book.ref.key, spec):sub(1, 12))
    spec.title = Meta.realTitle(spec.title)
    spec.meta = book_meta(book, spec.volume_id)
    local id = Download.jobId(book.ref.key, spec)
    local existing = ctx.store:getJob(id)
    if existing and existing.spec.meta and not Meta.workName(spec.meta) then
        spec.meta.title_zh = Meta.realTitle(existing.spec.meta.title_zh)
        spec.meta.title_jp = Meta.realTitle(existing.spec.meta.title_jp)
    end
    local changed = existing and spec.kind == "volume" and encode_ids(existing.spec.chapter_ids) ~= encode_ids(spec.chapter_ids)
    if existing and not changed and not FINISHED[existing.state] then
        self:pump()
        return existing
    end
    local job = {job_id = id, account = ctx.store:accountKey(), book_key = book.ref.key, spec = spec, state = "queued",
        created_at = self.clock(),
        progress = {done = not spec.refresh and not changed and existing and existing.progress.done or {}, failed = {}, files = 0, attempts = 0,
            total = spec.kind == "wenku" and 1 or #spec.chapter_ids}}
    local ok, e = ctx.store:saveJob(job)
    if not ok then
        -- Not yet queued: report to callers and listeners, without halting already-queued runs.
        self.on_change(job, e)
        return nil, e
    end
    -- Only invalidate the superseded run after its replacement is durable.
    if self.running and self.running.job.job_id == id then self:_release(self.running) end
    self:pump()
    return job
end

-- Runs a finished job with failed chapters again: the same job, the same family. Only a job of the
-- current account, as stored there: a handle of another account is refused, also when the current
-- account has a job of the same id.
function Download:retry(_, job)
    local ctx, ce = self.reading:context()
    if not ctx then return nil, ce end
    local again, ge = ctx.store:getJob(job.job_id)
    if ge then return nil, ge end
    if not again or job.account == nil or job.account ~= again.account or again.book_key ~= job.book_key then
        return nil, Errors.new("NOT_FOUND", "找不到该下载任务")
    end
    if again.state ~= "partial" and again.state ~= "failed" then
        return nil, Errors.new("INVALID_REQUEST", "只能重试未完成的下载")
    end
    again.state, again.error = "queued", nil
    again.progress.failed, again.progress.attempts = {}, 0
    local ok, e = ctx.store:saveJob(again)
    if not ok then
        self.on_change(again, e)
        return nil, e
    end
    self:pump()
    return again
end

-- Persists a state change. A failure stops the automatic queue (the database and the run would
-- disagree); it is reported and the queue waits for resume().
function Download:_save(run, err)
    local ok, e = run.ctx.store:saveJob(run.job)
    if not ok then
        self:_release(run)
        self.halted = true
        self.on_change(run.job, e)
        return false
    end
    local active = self.running == run
    self.on_change(run.job, err)
    if active then return self:_current(run) end
    return run.epoch == self.epoch and not self.running
end

function Download:_release(run)
    if not run or self.running ~= run then return end
    self.running = nil
    run.ctx.cancelled = true
    if run.transfer then self.bus:cancel(run.transfer) end
    if run.beyond then
        self.library:releaseBeyond(run.beyond, run.beyond_done == true)
        run.beyond = nil
    end
    for _, paths in ipairs(run.pins) do self.library:unpinFiles(paths) end
    run.pins = {}
end

-- One timer for the queue: an earlier deadline replaces a later one.
function Download:_later(delay)
    local due = self.clock() + delay
    if self._timer then
        if (self._timer_due or math.huge) <= due then return end
        self:_disarm()
    end
    local epoch = self.epoch
    local fn
    fn = function()
        if self._timer ~= fn then return end
        self._timer, self._timer_due = nil, nil
        if epoch == self.epoch then self:pump() end
    end
    self._timer, self._timer_due = fn, due
    self.schedule(delay, fn)
end

function Download:_disarm()
    if self._timer then self.unschedule(self._timer) end
    self._timer, self._timer_due = nil, nil
end

function Download:isPaused()
    return self.manual_paused or self.paused or self.halted or self.bus and self.bus:isPaused()
end

function Download:pump()
    if self.running or self:isPaused() then return end
    local ctx = self.reading:context()
    if not ctx then return end
    local now, wait = self.clock(), nil
    for _, job in ipairs(ctx.store:listJobs() or {}) do
        if not job.progress.paused and (job.state == "queued" or job.state == "running") then
            if retry_at(job) <= now then
                local book = job_book(job)
                if book then return self:_start(ctx, job, book) end
            else
                wait = math.min(wait or math.huge, retry_at(job) - now)
            end
        end
    end
    -- Only jobs waiting to be tried again: look again when the first one is due.
    if wait then self:_later(wait) end
end

function Download:_start(ctx, job, book)
    local run = {ctx = ctx, epoch = self.epoch, job = job, pins = {}}
    self.running = run
    -- Each worker reply starts a new Lua stack, outside the initial protected call.
    ctx.run_step = function(step, ...)
        local ok, err = pcall(step, ...)
        if not ok then
            io.stderr:write("kovelia: download step failed: ", tostring(err), "\n")
            if self.running == run then self:_finish(run, "failed", Errors.new("DOWNLOAD_FAILED", "下载任务异常")) end
        end
    end
    ctx.run_step(function()
        job.state, job.progress.retry_at = "running", nil
        if not self:_save(run) then return end
        self:_run(run, book)
    end)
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
    self:_release(run)
    job.state = "queued"
    if not self:_save(run) then return end
    if offline_now(self) then
        self.paused = true
    elseif self.late_restarts < Download.MAX_LATE_RESTARTS then
        self.late_restarts = self.late_restarts + 1
        self:_later(1)
    else
        self.halted = true
    end
end

function Download:_finish(run, state, err)
    local job = run.job
    self:_release(run)
    self.late_restarts = 0
    job.state, job.error = state, err
    if not self:_save(run, err) then return end
    local maintain = state == "failed" and self.library.evictPrefetch or run.beyond_done and self.library._maintain
    if maintain then
        local ok, e = pcall(maintain, self.library, run.ctx.store)
        if not ok then io.stderr:write("kovelia: download maintenance failed: ", tostring(e), "\n") end
    end
    self:_later(0)
end

-- Ends the run on an error of a step that is not per chapter.
function Download:_stop(run, err)
    local code = err and err.code
    if code == "ACCOUNT_CHANGED" then self:_release(run); return end
    if lifecycle(err) then return self:_requeue(run) end
    -- Refused because the bus is shutting down: the job stays queued for the next session.
    if code == "CANCELLED" then self:_release(run); return end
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
    self:_release(run)
    job.state, job.progress.retry_at = "queued", self.clock() + delay
    if not self:_save(run, err) then return end
    -- Other jobs due now run meanwhile; otherwise the timer waits for the first one due.
    self:pump()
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
    local function track(id)
        if self:_current(run) then run.transfer = id else self.bus:cancel(id) end
    end
    if spec.kind == "wenku" then
        local opts = {profile = profile, ctx = ctx, refresh = spec.refresh, on_job = track}
        return self.reading:openWenku(book, spec.volume_id, opts, function(pub, err)
            run.transfer = nil
            if not self:_current(run) then return end
            if not pub then return self:_wenkuFailed(run, err) end
            job.progress.files = 1
            job.progress.done[spec.volume_id] = true
            self:_finish(run, "done")
        end)
    end
    local ids, fetched, i = spec.chapter_ids, {}, 0
    run.beyond = self.library:suspendBeyond(ctx.store, job)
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
        local n = 0
        local function next_slice()
            n = n + 1
            local slice = slices[n]
            if not slice then
                if not next(job.progress.failed) then
                    local ok, e = self.library:retireBeyond(ctx.store, job, #slices)
                    if not ok then io.stderr:write("kovelia: slice enumeration deferred: ", tostring(e and e.message), "\n") end
                    run.beyond_done = true
                    return self:_finish(run, "done")
                end
                return self:_finish(run, "partial")
            end
            local list = {}
            for k, item in ipairs(slice) do list[k] = item.entry end
            local title = spec.title or ""
            if #slices > 1 then title = title .. string.format("（%d/%d）", n, #slices) end
            self.reading:pack(ctx, book, profile, list, {kind = spec.kind, family_key = spec.family_key .. "#" .. n,
                pinned = true, beyond = run.beyond, title = Meta.editionTitle(Meta.workName(book), title)}, function(pub, err)
                if not self:_current(run) then return end
                if not pub then return self:_stop(run, err) end
                job.progress.files = job.progress.files + 1
                if not self:_save(run) then return end
                next_slice()
            end)
        end
        next_slice()
    end
    local function next_chapter()
        i = i + 1
        local id = ids[i]
        if not id then return pack_all() end
        local opts = {accept_incomplete = false, refresh = spec.refresh and not job.progress.done[id], on_job = track}
        self.reading:fragment(ctx, book, id, profile, opts, function(f, err)
            run.transfer = nil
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
                job.progress.done[id] = nil
                -- A failed refresh may still have readable text from an earlier download.
                if spec.kind == "volume" then f = self.library:fragment(ctx.store, job.book_key, id, profile.key) end
            else
                job.progress.failed[id] = nil
                job.progress.done[id] = true
            end
            if f then
                fetched[id] = f
                run.pins[#run.pins + 1] = self.library:pinFiles(Library.filesOf(f))
            end
            if not self:_save(run) then return end
            next_chapter()
        end)
    end
    next_chapter()
end

function Download:viewJobs()
    local ctx, e = self.reading:context()
    if not ctx then return nil, e end
    local jobs, je = ctx.store:listJobs()
    if not jobs then return nil, je end
    for _, job in ipairs(jobs) do
        job.retry_at = job.progress.retry_at
        job.display_state = job.state
        if not FINISHED[job.state] then
            if self.bus and self.bus:isNetworkDown() then job.display_state = "offline_paused"
            elseif job.progress.paused or self:isPaused() then job.display_state = "paused"
            elseif retry_at(job) > self.clock() then job.display_state = "retry_wait" end
        end
    end
    return jobs
end

function Download.scopeOf(job)
    local spec = job.spec
    return {kind = spec.kind, volume_id = spec.volume_id, family_key = spec.family_key, profile_key = spec.profile.key,
        chapter_ids = spec.kind == "range" and spec.chapter_ids or nil}
end

-- Supply opts.account from the displayed row: job ids are deterministic across accounts.
function Download:removeJob(job_id, opts)
    opts = opts or {}
    local ctx, e = self.reading:context()
    if not ctx then return nil, e end
    local job, je = ctx.store:getJob(job_id)
    if not job then return nil, je or Errors.new("NOT_FOUND", "找不到该下载任务") end
    if job.account ~= ctx.store:accountKey() or opts.account and opts.account ~= job.account then
        return nil, Errors.new("ACCOUNT_CHANGED", "账号已切换")
    end
    local ok, de = ctx.store:deleteJob(job_id)
    if not ok then return nil, de end
    if self.running and self.running.job.job_id == job_id then self:_release(self.running) end
    self:_disarm()
    local result, err = true, nil
    if opts.remove_files then result, err = self.library:removeBookDownloads(ctx.store, job.book_key, Download.scopeOf(job)) end
    self:pump()
    return result, err
end

-- A pre-download estimate. Unknown sizes may split a planned volume further when packing.
function Download:planSummary(book, chapter_ids, profile, whole_volume)
    local ctx, e = self.reading:context()
    if not ctx then return nil, e end
    local pubs, pe = ctx.store:listPublications(book.ref.key, profile.key)
    if not pubs then return nil, pe end
    local stats, se = ctx.store:fragmentStats(book.ref.key, profile.key)
    if not stats then return nil, se end
    local downloaded, items, coverage = {}, {}, {}
    for _, pub in ipairs(pubs) do
        if pub.pinned then for _, c in ipairs(pub.chapters) do downloaded[c.chapter_id] = true end end
    end
    for _, id in ipairs(chapter_ids) do
        local f = stats[id] or {}
        local item = {entry = id, xhtml_bytes = f.bytes, assets = f.assets}
        if whole_volume then coverage[#coverage + 1] = item end
        if not downloaded[id] or not stats[id] then items[#items + 1] = item end
    end
    local slices = Packaging.slice(items, self.limits)
    local count = whole_volume and #Packaging.slice(coverage, self.limits) or #slices
    return {selected = #chapter_ids, skipped_downloaded = #chapter_ids - #items, to_download = #items,
        slices = slices, packaging_desc = #items == 0 and "已全部下载" or string.format("预计合并为 %d 册 EPUB", count)}
end

function Download:setJobPaused(job, paused)
    local ctx, e = self.reading:context()
    if not ctx then return nil, e end
    local current, err = ctx.store:getJob(job.job_id)
    if not current then return nil, err or Errors.new("NOT_FOUND") end
    if current.account ~= job.account then return nil, Errors.new("ACCOUNT_CHANGED") end
    if FINISHED[current.state] then return nil, Errors.new("INVALID_REQUEST") end
    current.state, current.progress.paused = "queued", paused or nil
    local ok, se = ctx.store:saveJob(current)
    if not ok then return nil, se end
    if self.running and self.running.job.job_id == current.job_id then self:_release(self.running) end
    self.on_change(current)
    self:pump()
    return true
end

function Download:pause()
    self.manual_paused = true
    self:_stopQueue()
end

function Download:suspend()
    self.paused = true
    self:_stopQueue()
end

function Download:_stopQueue()
    self:_disarm()
    local run = self.running
    if run then
        self:_release(run)
        run.job.state = "queued"
        self:_save(run)
    end
end

function Download:resume()
    self.manual_paused, self.halted, self.late_restarts = false, false, 0
    self:pump()
end

function Download:wake()
    self.paused, self.halted, self.late_restarts = false, false, 0
    self:pump()
end

return Download
