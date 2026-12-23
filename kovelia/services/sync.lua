-- Website sync (ARCHITECTURE 6.1-6.3): reading progress and favorites written back through the
-- outbox of the current account.
--
-- Progress: before an intent is sent, the account-wide `paused` switch is read once per network
-- session (a paused account accepts writes and drops them), then the latest signed-in detail decides:
--   1. site == intent             -> confirmed, baseline = intent
--   2. site == baseline or empty  -> PUT; on 2xx baseline = intent
--   3. anything else              -> conflict, shown to the user, never overwritten
-- Favorites: only the final folder of a work is kept; PUT moves, DELETE removes. A request whose outcome
-- is unknown is read back before it is sent again.
-- Errors: 401 renews once (Session:call), then waits for sign-in; 429 and 5xx back off (Retry-After or
-- 1, 2, 4 ... minutes, at most 60); other 4xx fail for good. At most one one-shot timer exists, set to
-- the earliest retry_wait; none when nothing waits. Wi-Fi is never turned on.
local DataSource = require("kovelia.ports.data_source")
local Identity = require("kovelia.domain.identity")
local Meta = require("kovelia.domain.novelia_meta")
local JsonFast = require("kovelia.core.infra.json_fast")
local Catalog = require("kovelia.services.catalog")
local Errors = require("kovelia.core.domain.errors")

local Sync = {}
Sync.__index = Sync

Sync.MAX_BACKOFF = 3600
local AUTOMATIC = {automatic = true}

local TRANSIENT = {NETWORK_OFFLINE = true, TIMEOUT = true, SUSPENDED = true, CANCELLED = true,
    WORKER_RESTARTED = true, WORKER_FAILED = true, WORKER_NOT_RUNNING = true, IPC_BACKPRESSURE = true,
    STORAGE_BUSY = true, HTTP_PROTOCOL_ERROR = true, ACCOUNT_CHANGED = true}
local BACKOFF = {SERVER_ERROR = true, RATE_LIMITED = true, AUTH_REQUIRED = true, CHALLENGE_REQUIRED = true}
-- Answers that prove the site did not apply a write. Anything else after a write was sent leaves the
-- outcome unknown (the worker may have exited, the account may have changed mid-request).
local NOT_APPLIED = {RATE_LIMITED = true, AUTH_REQUIRED = true, FORBIDDEN = true, NOT_FOUND = true,
    HTTP_ERROR = true, CHALLENGE_REQUIRED = true, INVALID_REQUEST = true, INVALID_URL = true,
    INVALID_HEADER = true, SUSPENDED = true, IPC_BACKPRESSURE = true}

-- opts: source (DataSource), session, catalog, account (function -> AccountDB store), clock,
-- scheduler {schedule(seconds, fn) -> handle, cancel(handle)}, is_offline (function -> bool),
-- on_decision (function(store_root, book_key): a conflict resolution decided the work's website progress)
function Sync.new(opts)
    return setmetatable({source = opts.source, session = opts.session, catalog = opts.catalog,
        account = opts.account, clock = opts.clock or os.time, scheduler = opts.scheduler,
        is_offline = opts.is_offline, on_decision = opts.on_decision or function() end,
        paused = nil, running = false, again = false, timer = nil}, Sync)
end

function Sync:canWriteProgress()
    return self.session:isSignedIn() and DataSource.canWrite(self.source, "progress_write")
end

function Sync:canWriteFavorites()
    return self.session:isSignedIn() and DataSource.canWrite(self.source, "favorite_write")
end

-- A new network session or account: `paused` is read again before the next progress write.
function Sync:resetNetworkSession()
    self.paused = nil
    self.folders = nil
end

local function backoff(attempts)
    return math.min(Sync.MAX_BACKOFF, 60 * 2 ^ math.max(0, (attempts or 1) - 1))
end

-- Outcome of a failed request for an intent that was in flight (markInFlight counted the attempt).
-- wrote: the failed request was the write itself. Only the error code is kept: server texts may echo input.
function Sync:_failure(intent, err, wrote)
    err = err or Errors.new("NETWORK_OFFLINE", "网络请求失败", true)
    local brief = {code = err.code, status = err.status}
    local unknown = wrote and (err.uncertain or not NOT_APPLIED[err.code])
    if unknown and not BACKOFF[err.code] then return {state = "uncertain", readback = true, error = brief, stop = TRANSIENT[err.code]} end
    if TRANSIENT[err.code] then
        -- Only a read failed: the intent keeps its previous standing.
        return {state = intent.state == "uncertain" and "uncertain" or "pending", error = brief, stop = true}
    end
    if BACKOFF[err.code] then
        local delay = err.retry_after_s or backoff((intent.attempts or 0) + 1)
        return {state = "retry_wait", retry_at = self.clock() + math.min(delay, Sync.MAX_BACKOFF), error = brief,
            readback = unknown}
    end
    return {state = "failed", error = brief}
end

-- A local checkpoint. ref: Identity.book; returns {intent_id}. A website intent goes with it only when
-- opts.intent ~= false (the reader entered the chapter); wenku reading, prefetch and downloads never
-- write back. When opts.intent_only is true, only the website progress intent is enqueued without
-- modifying the already-persisted local reading position.
function Sync:recordReading(ref, chapter_id, position, title, opts)
    local store = self.account()
    if not store then return nil, Errors.new("ACCOUNT_CHANGED", "账号已切换") end
    local intent
    if ref.kind == "web" and chapter_id and self:canWriteProgress() and not (opts and opts.intent == false) then
        intent = {provider_id = ref.provider_id, novel_id = ref.novel_id, chapter_id = chapter_id}
    end
    if opts and opts.intent_only then
        if not intent then return {intent_id = nil} end
        local id, e = store:enqueueIntent("progress", ref.key, intent)
        if not id then return nil, e end
        self:flush()
        return {intent_id = id}
    end
    local res, e = store:recordProgress({book_key = ref.key, kind = ref.kind, provider_id = ref.provider_id,
        novel_id = ref.novel_id, title = title, chapter_id = chapter_id, position = position}, intent)
    if not res then return nil, e end
    if intent then self:flush() end
    return res
end

-- folder_id nil removes the work from favorites. Only the final folder is kept per work.
function Sync:setFavorite(ref, folder_id)
    if not self:canWriteFavorites() then
        return nil, Errors.new("CAPABILITY_UNVERIFIED", "收藏写入尚未验证，暂不可用")
    end
    local store = self.account()
    if not store then return nil, Errors.new("ACCOUNT_CHANGED", "账号已切换") end
    local id, e = store:enqueueIntent("favorite", ref.key, {kind = ref.kind, provider_id = ref.provider_id,
        novel_id = ref.novel_id, folder_id = folder_id})
    if not id then return nil, e end
    self:flush()
    return id
end

-- The folder a work is shown in: a waiting intent's target wins over the site's answer.
function Sync:pendingFavorite(ref)
    local store = self.account()
    local intent = store and store:getIntent("favorite", ref.key)
    if not intent or intent.state == "failed" then return nil end
    return {folder_id = intent.payload.folder_id, state = intent.state}
end

-- Conflict check on every fresh signed-in web detail while no progress intent waits for the work.
-- A work never read here only adopts the site's chapter as its baseline.
function Sync:observeDetail(ref, detail)
    local store = self.account()
    if not store or not self.session:isSignedIn() then return end
    local pending = store:getIntent("progress", ref.key)
    if pending and pending.state ~= "failed" then return end
    local site = detail.last_read_chapter_id
    local state = store:getSyncState(ref.key)
    local baseline = state and state.baseline_chapter
    -- A site record that was cleared, or is back at the baseline, no longer disagrees with this device.
    if not site or site == baseline then
        if state and state.conflict then store:clearConflict(ref.key) end
        return
    end
    local progress = store:getProgress(ref.key)
    local local_chapter = progress and progress.chapter_id
    if not local_chapter or site == local_chapter then
        store:setBaseline(ref.key, site)
        return
    end
    store:setConflict(ref.key, site, local_chapter)
end

-- A fresh authenticated read during a choice can supersede the displayed site chapter.
-- Preserve the baseline and outbox on disagreement; only acknowledge an already matching intent.
function Sync:observeProgress(ref, site, expected)
    local store = self.account()
    if not store or not self.session:isSignedIn() then return nil, Errors.new("ACCOUNT_CHANGED") end
    local state, e = store:getSyncState(ref.key)
    if not state or not state.conflict or state.conflict.site_chapter ~= expected then
        return nil, e or Errors.new("NO_CONFLICT", "网站进度已变化")
    end
    local progress, pe = store:getProgress(ref.key)
    if pe then return nil, pe end
    local chapter = progress and progress.chapter_id or state.conflict.local_chapter
    if site ~= chapter then
        local ok, ce = store:setConflict(ref.key, site, chapter)
        if not ok then return nil, ce end
        return {site_chapter = site, local_chapter = chapter}
    end
    local pending, ie = store:getIntent("progress", ref.key)
    if ie then return nil, ie end
    local ok, se
    if pending and pending.payload.chapter_id == site then
        ok, se = store:settleIntent("progress", ref.key, pending.intent_id, {state = "done"},
            {baseline = {book_key = ref.key, chapter = site}})
    else
        ok, se = store:setBaseline(ref.key, site)
    end
    if not ok then return nil, se end
    return false
end

-- "Use this device": the site value the user saw becomes the baseline, so rule 2 sends the intent;
-- if the site moved again meanwhile, the conflict comes back.
function Sync:resolveUseLocal(ref, expected_chapter)
    local store = self.account()
    local state = store and store:getSyncState(ref.key)
    local progress = store and store:getProgress(ref.key)
    if not (state and state.conflict and progress and progress.chapter_id) then
        return nil, Errors.new("NO_CONFLICT", "没有需要处理的进度差异")
    end
    local site = state.conflict.site_chapter
    if expected_chapter and site ~= expected_chapter then return nil, Errors.new("NO_CONFLICT", "网站进度已变化") end
    if not self:canWriteProgress() then return nil, Errors.new("CAPABILITY_UNVERIFIED", "进度写入尚未验证，暂不可用") end
    local ok, e = store:setBaseline(ref.key, site)
    if not ok then return nil, e end
    local id, ie = store:enqueueIntent("progress", ref.key, {provider_id = ref.provider_id, novel_id = ref.novel_id,
        chapter_id = progress.chapter_id})
    if not id then return nil, ie end
    self.on_decision(store.root, ref.key)
    self:flush()
    return id
end

-- The site may have moved while the caller was obtaining the publication.
function Sync:resolveUseSite(ref, expected_chapter)
    local store = self.account()
    local state = store and store:getSyncState(ref.key)
    if not (state and state.conflict) then return nil, Errors.new("NO_CONFLICT", "没有需要处理的进度差异") end
    local site = state.conflict.site_chapter
    if expected_chapter and site ~= expected_chapter then return nil, Errors.new("NO_CONFLICT", "网站进度已变化") end
    local ok, e = store:setBaseline(ref.key, site, true)
    if not ok then return nil, e end
    self.on_decision(store.root, ref.key)
    return site
end

function Sync:conflict(ref)
    local store = self.account()
    local state = store and store:getSyncState(ref.key)
    return state and state.conflict or nil
end

-- Replays every due intent of the current account, one at a time. A second call while running
-- schedules one more pass.
function Sync:_canSend()
    return self.session:isSignedIn() and not self.session:isExpired() and not self.session:isTransitioning()
        and not (self.is_offline and self.is_offline())
end

function Sync:flush(done)
    if self.running then
        self.again = true
        if done then self.after = self.after or {}; self.after[#self.after + 1] = done end
        return
    end
    if not self:_canSend() then
        -- Recovery comes from an event (network up, resume, sign-in), not from a timer.
        self:stop()
        if done then done() end
        return
    end
    local store = self.account()
    if not store then if done then done() end return end
    self.running, self.again = true, false
    local account, generation = store:accountKey(), self.session.generation
    local intents = store:dueIntents(self.clock()) or {}
    local i = 0
    local function finish()
        self.running = false
        self:_armTimer()
        local after = self.after
        self.after = nil
        if done then done() end
        for _, fn in ipairs(after or {}) do fn() end
        if self.again then self.again = false; self:flush() end
    end
    local function step()
        local current = self.account()
        if not current or current:accountKey() ~= account or self.session.generation ~= generation
            or not self:_canSend() then
            return finish()
        end
        i = i + 1
        local intent = intents[i]
        if not intent then return finish() end
        local run = intent.kind == "progress" and self._replayProgress or self._replayFavorite
        run(self, current, intent, function(stop)
            if stop then return finish() end
            step()
        end)
    end
    step()
end

-- A newer intent replaced this one while its pre-reads ran: the old write is not sent.
local function superseded(store, intent)
    local current = store:getIntent(intent.kind, intent.target)
    return not current or current.intent_id ~= intent.intent_id
end

-- Settles intent with `outcome`; next(stop) continues the pass unless the outcome says to stop.
local function settle(store, intent, outcome, side, next)
    store:settleIntent(intent.kind, intent.target, intent.intent_id, outcome, side)
    next(outcome.stop == true)
end

function Sync:_readPaused(done)
    if self.paused ~= nil then return done(self.paused) end
    self.session:call(function(cb) return self.source.progress:paused({}, cb, AUTOMATIC) end, function(v, e)
        if v == nil then return done(nil, e) end
        self.paused = v.paused == true
        done(self.paused)
    end)
end

function Sync:_replayProgress(store, intent, next)
    if not self:canWriteProgress() then return next(false) end
    self:_readPaused(function(paused, pe)
        if paused == nil then
            -- Unknown `paused`: nothing is sent and the intent keeps its state until the next trigger; a
            -- waiting intent moves its retry time on, so the timer does not fire again at once.
            if intent.state == "retry_wait" then
                return settle(store, intent, {state = "retry_wait", stop = true,
                    retry_at = self.clock() + backoff((intent.attempts or 0) + 1), error = {code = pe and pe.code or "PAUSED_UNKNOWN"}}, nil, next)
            end
            return next(true)
        end
        if paused then
            return settle(store, intent, {state = "paused_skip"}, nil, next)
        end
        if not store:markInFlight(intent.kind, intent.target, intent.intent_id) then return next(false) end
        local p = intent.payload
        local ref_key = intent.target
        self.catalog:freshDetail({kind = "web", provider_id = p.provider_id, novel_id = p.novel_id, key = ref_key},
            function(book, err, meta)
                if not book or (meta and meta.cached) then
                    return settle(store, intent, self:_failure(intent, err or (meta and meta.error), false), nil, next)
                end
                local site = book.detail.last_read_chapter_id
                local state = store:getSyncState(ref_key)
                local baseline = state and state.baseline_chapter
                if site == p.chapter_id then
                    return settle(store, intent, {state = "done"}, {baseline = {book_key = ref_key, chapter = site}}, next)
                end
                if site ~= nil and site ~= baseline then
                    return settle(store, intent, {state = "conflict"},
                        {conflict = {book_key = ref_key, site_chapter = site, local_chapter = p.chapter_id}}, next)
                end
                if superseded(store, intent) then return settle(store, intent, {state = "pending"}, nil, next) end
                self.session:call(function(cb) return self.source.progress:write(p, cb, AUTOMATIC) end, function(ok, we)
                    if not ok then return settle(store, intent, self:_failure(intent, we, true), nil, next) end
                    -- The site now holds this chapter even if a newer intent replaced it meanwhile.
                    settle(store, intent, {state = "done"}, {always = {baseline = {book_key = ref_key, chapter = p.chapter_id},
                        invalidate = {keys = {Catalog.historyFirstPageKey()}, book_key = ref_key}}}, next)
                end)
            end, AUTOMATIC)
    end)
end

function Sync:_readFolders(done)
    if self.folders then return done(self.folders) end
    self.session:call(function(cb) return self.source.favorites:folders({}, cb, AUTOMATIC) end, function(v, e)
        if not v then return done(nil, e) end
        self.folders = v
        done(v)
    end)
end

function Sync:_replayFavorite(store, intent, next)
    if not self:canWriteFavorites() then return next(false) end
    local p = intent.payload
    local function send()
        if superseded(store, intent) then return settle(store, intent, {state = "pending"}, nil, next) end
        self.session:call(function(cb) return self.source.favorites:set(p, cb, AUTOMATIC) end, function(ok, we)
            if not ok then return settle(store, intent, self:_failure(intent, we, true), nil, next) end
            settle(store, intent, {state = "done"}, {always = {invalidate = {kinds = {"favorites"}, book_key = intent.target}}}, next)
        end)
    end
    local function check_folder()
        if p.folder_id == nil then return send() end
        -- Folder ids are the site's, read fresh once per network session; never assumed.
        self:_readFolders(function(folders, fe)
            if not folders then return settle(store, intent, self:_failure(intent, fe, false), nil, next) end
            for _, f in ipairs(folders[p.kind] or {}) do
                if f.id == p.folder_id then return send() end
            end
            settle(store, intent, {state = "failed", error = {code = "FOLDER_MISSING"}}, nil, next)
        end)
    end
    if not store:markInFlight(intent.kind, intent.target, intent.intent_id) then return next(false) end
    if intent.state ~= "uncertain" and not intent.readback then return check_folder() end
    self.catalog:freshDetail({kind = p.kind, provider_id = p.provider_id, novel_id = p.novel_id, key = intent.target},
        function(book, err, meta)
            if not book or (meta and meta.cached) then
                return settle(store, intent, self:_failure(intent, err or (meta and meta.error), false), nil, next)
            end
            if book.detail.favored == p.folder_id then
                return settle(store, intent, {state = "done"}, {invalidate = {kinds = {"favorites"}}}, next)
            end
            check_folder()
        end, AUTOMATIC)
end

-- One one-shot timer at the earliest retry_wait; none when nothing waits.
function Sync:_armTimer()
    if self.timer then self.scheduler.cancel(self.timer); self.timer = nil end
    local store = self.account()
    local at = store and store:nextRetryAt()
    if not at or not self:_canSend() then return end
    -- A retry time already past after a pass means that pass could not make progress: wait a minute.
    local delay = at - self.clock()
    if delay <= 0 then delay = 60 end
    self.timer = self.scheduler.schedule(delay, function()
        self.timer = nil
        self:flush()
    end)
end

function Sync:stop()
    if self.timer then self.scheduler.cancel(self.timer); self.timer = nil end
end

function Sync:outboxView()
    local store, e = self.account()
    if not store then return nil, e end
    local rows, re = store:listOutbox()
    if not rows then return nil, re end
    local conflicts, ce = store:listConflicts()
    if not conflicts then return nil, ce end
    local view = {pending = {}, conflicts = {}, failed = {}}
    local by_key, keys = {}, {}
    for _, row in ipairs(rows) do
        if row.state == "conflict" then by_key[row.target] = row end
    end
    -- Observing a signed-in detail can flag a conflict even without an outgoing write.
    for _, c in ipairs(conflicts) do
        local row = by_key[c.book_key]
        if not row then
            row = {kind = "progress", target = c.book_key, state = "conflict"}
            rows[#rows + 1] = row
        end
        row.conflict = c.conflict
    end
    for i, row in ipairs(rows) do keys[i] = row.target end
    local progress, pe = store:progressOfBooks(keys)
    if not progress then return nil, pe end
    local missing = {}
    for _, row in ipairs(rows) do
        local ref = Identity.fromKey(row.target)
        local cached = ref and self.catalog:cachedDetail(ref)
        local p = progress[row.target]
        row.title = cached and Meta.workName(cached) or p and Meta.realTitle(p.title)
        if not row.title then missing[#missing + 1] = row.target end
    end
    local names, ne = store:storedWorkTitles(missing)
    if not names then return nil, ne end
    for _, row in ipairs(rows) do
        row.title = row.title or names[row.target] or "未命名作品"
        row.error = row.last_error and JsonFast.decode(row.last_error) or nil
        local group = row.state == "conflict" and view.conflicts or row.state == "failed" and view.failed or view.pending
        group[#group + 1] = row
    end
    return view
end

local function editable(self, kind, target)
    if self.session:isTransitioning() then return nil, Errors.new("VERIFYING", "正在登录") end
    local store, e = self.account()
    if not store then return nil, e end
    local row, re = store:getIntent(kind, target)
    if not row then return nil, re or Errors.new("NOT_FOUND", "找不到同步记录") end
    if row.account_key ~= self.session:accountKey() then return nil, Errors.new("ACCOUNT_CHANGED", "账号已切换") end
    return store, row
end

function Sync:retryIntent(kind, target)
    local store, row = editable(self, kind, target)
    if not store then return nil, row end
    if row.sent_intent or not (row.state == "failed" or row.state == "pending" or row.state == "retry_wait") then
        return nil, Errors.new("INVALID_REQUEST", "此记录不能直接重试")
    end
    -- Keep the original id and any readback requirement after an ambiguous write.
    local ok, e = store:settleIntent(kind, target, row.intent_id, {state = "pending"})
    if not ok then return nil, e end
    self:flush()
    return true
end

function Sync:dropIntent(kind, target, intent_id)
    local store, row = editable(self, kind, target)
    if not store then return nil, row end
    if intent_id ~= row.intent_id then return nil, Errors.new("NOT_FOUND", "同步记录已更新") end
    local ok, e = store:dropIntent(kind, target, intent_id)
    if not ok then return nil, e end
    if kind == "progress" then self.on_decision(store.root, target) end
    self:_armTimer()
    return true
end

return Sync
