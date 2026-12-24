-- Service composition (ARCHITECTURE 1): GlobalDB, the AccountDB of the current account, the
-- session, catalog, search and sync. The DataSource and the worker bus come from main.lua, the only UI-side
-- place that may name an adapter. Switching accounts retires the previous AccountDB handle, so a
-- screen still holding it gets ACCOUNT_CHANGED instead of the other account's data.
local SqlStore = require("kovelia.core.infra.sql_store")
local Store = require("kovelia.core.infra.store")
local PosixIpc = require("kovelia.core.worker.posix_ipc")
local DataSource = require("kovelia.ports.data_source")
local GlobalDB = require("kovelia.services.storage.global_db")
local AccountDB = require("kovelia.services.storage.account_db")
local Session = require("kovelia.services.session")
local Catalog = require("kovelia.services.catalog")
local Sync = require("kovelia.services.sync")
local History = require("kovelia.services.history")
local Meta = require("kovelia.domain.novelia_meta")
local Search = require("kovelia.services.search")
local Library = require("kovelia.services.library")
local Reading = require("kovelia.services.reading")
local Download = require("kovelia.services.download")
local Covers = require("kovelia.services.covers")
local Points = require("kovelia.services.points")
local Identity = require("kovelia.domain.identity")
local Errors = require("kovelia.core.domain.errors")
local Language = require("kovelia.domain.language")

local Application = {}
Application.__index = Application

-- opts: data_dir (canonical plugin directory), source (DataSource), bus (WorkerBus), scheduler {schedule, cancel}, clock,
-- is_offline (function -> bool), screen {w, h}, is_protected (function(path) -> bool; default: user metadata),
-- mem_mib (device memory: packaging budget), cover_memory (bytes of the image memory LRU),
-- cover_slots, cover_key (URL -> key; tests only), language_mirror ({get, set}: the language settings
-- kept in memory by KOReader's own settings, so a cold start does not query GlobalDB for them),
-- start_delay (seconds before queued work resumes after start-up; default 2)
Application.START_DELAY = 2

function Application.new(opts)
    assert(type(opts.data_dir) == "string" and #opts.data_dir > 0, "Application needs a data directory")
    DataSource.validate(opts.source)
    local self = setmetatable({data_dir = opts.data_dir, source = opts.source, bus = opts.bus, is_offline = opts.is_offline,
        clock = opts.clock or os.time, started_at = os.time(), mirror = opts.language_mirror, recovered = {}}, Application)
    local secrets_dir = self.data_dir .. "/session"
    self.secrets = Store.new{root = secrets_dir}
    assert(self.secrets:mkdir(secrets_dir))
    PosixIpc.restrictToOwner(secrets_dir, true)
    self.global = SqlStore.new{root = self.data_dir, methods = GlobalDB.STORE_METHODS,
        open = function() return GlobalDB.open(self.data_dir .. "/global.sqlite3", {clock = self.clock}) end}
    self.session = Session.new{secrets = self.secrets, source = self.source, bus = self.bus, clock = self.clock}
    local function current() return self:account() end
    -- Sync is the only reader of the outbox: the restart recovery of in-flight intents runs before its
    -- first use, not while a book opens (P10).
    local function recovered() return self:_recoveredAccount() end
    self.catalog = Catalog.new{source = self.source, session = self.session, account = current, clock = self.clock,
        on_web_detail = function(ref, detail) self.sync:observeDetail(ref, detail) end}
    self.decision_listeners = {}
    self.sync = Sync.new{source = self.source, session = self.session, catalog = self.catalog, account = recovered,
        clock = self.clock, scheduler = opts.scheduler, is_offline = function() return self:isOffline() end,
        on_decision = function(root, book_key)
            for _, fn in ipairs(self.decision_listeners) do fn(root, book_key) end
        end}
    self.history = History.new(self)
    self.search = Search.new{catalog = self.catalog, account = current}
    -- Fragments running operations still need: chapters being opened or packed alone, and every
    -- chapter of a queued or running download under its fixed profile.
    self.library = Library.new{is_protected = opts.is_protected, purge_sidecar = opts.purge_sidecar, active = function(store)
        local set = {}
        for k in pairs(self.reading.inflight) do set[k] = true end
        local jobs = store:listJobs()
        if not jobs then return nil end
        for _, job in ipairs(jobs) do
            local spec = job.spec or {}
            if (job.state == "queued" or job.state == "running") and spec.profile and spec.chapter_ids then
                for _, id in ipairs(spec.chapter_ids) do set[Library.fragmentKey(job.book_key, id, spec.profile.key)] = true end
            end
        end
        return set
    end}
    self.reading = Reading.new{catalog = self.catalog, bus = self.bus, library = self.library, account = current, session = self.session,
        screen = opts.screen, settings = function() return self:languageSettings() end,
        prefetch_count = function() return self:uiPref("prefetch_count") end}
    local scheduler = opts.scheduler or {}
    self.download_listeners = {}
    self.download = Download.new{reading = self.reading, library = self.library, bus = self.bus, mem_mib = opts.mem_mib,
        clock = self.clock, schedule = scheduler.schedule, unschedule = scheduler.cancel,
        on_change = function(job, err) for _, fn in ipairs(self.download_listeners) do pcall(fn, job, err) end end}
    self.account_listeners, self.revert_listeners = {}, {}
    self.covers = Covers.new{store = function() return self.global end, bus = self.bus, schedule = scheduler.schedule,
        unschedule = scheduler.cancel, memory_budget = opts.cover_memory, max_in_flight = opts.cover_slots,
        key_of = opts.cover_key}
    self.points = Points.new{store = function() return (self:account()) end, bus = self.bus, schedule = scheduler.schedule,
        unschedule = scheduler.cancel, clock = self.clock, max_in_flight = opts.cover_slots}
    -- Read once: the reader menu and every chapter open consult it without a query (P10). The mirror
    -- in KOReader's settings answers a cold start (or defaults if there is no mirror); GlobalDB is the
    -- authority and is read after the start-up delay (_checkLanguage) or when the user changes a
    -- setting, never during cold open.
    local mirrored = self.mirror and self.mirror.get()
    self._language = Language.settings(Language.validate(mirrored) and mirrored or nil)
    self.scheduler = opts.scheduler or {}
    self.start_delay = opts.start_delay or Application.START_DELAY
    self.session:onChange(function(_, _, reason)
        if reason == "reverted" then return self:_resumeWork() end
        self:_switchAccount()
    end)
    self:_switchAccount(true)
    return self
end

-- The current store once its outbox was recovered after the restart (once per store).
function Application:_recoveredAccount()
    local store, e = self.current, self.account_error
    if not store then return nil, e end
    if not self.recovered[store] then
        -- Nothing can be in flight after a restart; interrupted writes become uncertain.
        local ok, re = store:recoverInFlight()
        if not ok then return nil, re end
        self.recovered[store] = true
    end
    return store
end

-- fn() after every account change (sign-in, sign-out, another account, a sign-in being verified).
function Application:onAccountChange(fn)
    self.account_listeners[#self.account_listeners + 1] = fn
end

function Application:accountPath(key)
    return self.data_dir .. "/accounts/" .. key .. "/account.sqlite3"
end

function Application:_openAccount(key)
    local store = SqlStore.new{root = self.data_dir .. "/accounts/" .. key, methods = AccountDB.STORE_METHODS,
        generation_methods = AccountDB.GENERATION_METHODS,
        open = function() return AccountDB.open(self:accountPath(key), {account_key = key, clock = self.clock}) end}
    -- Pack manifests of a process that ended before its pack returned (named by their write time;
    -- this process's own are never older than its start).
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then lfs = require("lfs") end
    local tmp = self.data_dir .. "/accounts/" .. key .. "/tmp"
    if lfs.attributes(tmp, "mode") == "directory" then
        for name in lfs.dir(tmp) do
            local t = tonumber(name:match("^pack%-(%d+)%-%d+%.json$"))
            if t and t < self.started_at then os.remove(tmp .. "/" .. name) end
        end
    end
    return store
end

-- A failed sign-in: the account stays, but operations started before the attempt were voided by it.
function Application:_resumeWork()
    self.reading:reset()
    self.download:reset()
    if self.current and not self.session:isTransitioning() then self.download:pump() end
    self.sync:flush()
    for _, fn in ipairs(self.revert_listeners) do fn() end
end

-- fn(job, err) after every change of a download job's state (err: why it failed, or why its state could
-- not be saved; then the queue is halted until resume).
function Application:onDownloadChange(fn)
    local listeners = self.download_listeners
    listeners[#listeners + 1] = fn
    return function()
        for i, listener in ipairs(listeners) do
            if listener == fn then table.remove(listeners, i); return end
        end
    end
end

-- fn() after a sign-in ended with the same account current (it failed, or signed in to the account
-- already current): work it postponed may resume.
function Application:onLoginSettled(fn)
    self.revert_listeners[#self.revert_listeners + 1] = fn
end

-- fn(store_root, book_key) after a conflict resolution committed or dropped a work's website intent.
function Application:onDecision(fn)
    self.decision_listeners[#self.decision_listeners + 1] = fn
end

-- initial: called from new(). Resuming queued downloads and sync then waits start_delay, so opening a
-- book from KOReader's history costs no query beyond its own lookup.
function Application:_switchAccount(initial)
    local key = self.session:accountKey()
    local previous = self.current
    -- Work of the previous account (or of the account before a sign-in) stops here: its pending
    -- results are void, the reader stops writing positions for it. Released while its store still
    -- answers, so files held by that work and replaced meanwhile are removed now.
    self.reading:reset()
    self.download:reset()
    -- What the previous session learned of the site (the paused-history switch) is void before any
    -- listener runs: a deferred checkpoint written by one is synced under the new session.
    self.sync:resetNetworkSession()
    if not (self.current and self.current_key == key) then
        if self.current then
            self.recovered[self.current] = nil
            self.current:retire()
        end
        self.current, self.current_key, self.account_error = nil, key, nil
        local store, e = self:_openAccount(key)
        if store then self.current = store else self.account_error = e end
    end
    -- The open document belongs to another account only when the store changed (not on a re-sign-in).
    if self.current ~= previous then
        self.catalog:resetTotals()
        for _, fn in ipairs(self.account_listeners) do fn() end
    elseif previous then
        for _, fn in ipairs(self.revert_listeners) do fn() end
    end
    if initial and self.scheduler.schedule then
        local store = self.current
        self.scheduler.schedule(self.start_delay, function()
            if self.current == store and store then self:_afterSwitch() end
        end)
        return
    end
    self:_afterSwitch()
end

-- GlobalDB holds the saved choice; a mirror left behind (the settings file not yet flushed when
-- KOReader stopped) is corrected from it once.
-- A missing or invalid record stands for the defaults (as on a start without a mirror); a failed read
-- is no answer and is tried again later.
local function same_language(a, b)
    return a.mode == b.mode and table.concat(a.translators, ",") == table.concat(b.translators, ",")
end

-- Returns true once GlobalDB has been read and reconciled, or nil + error when the read failed.
function Application:_checkLanguage()
    if self._language_checked then return true end
    local stored, ge = self.global:getPref("language")
    if ge then return nil, ge end
    self._language_checked = true
    local value = Language.settings(Language.validate(stored) and stored or nil)
    if not same_language(value, self._language) then
        self._language = value
        if self.mirror then self.mirror.set(value) end
    end
    return true
end

function Application:_afterSwitch()
    self:_checkLanguage()
    if self.current and not self.session:isTransitioning() then self.download:pump() end
    -- A new sign-in (also to the same account) releases intents that were waiting for it.
    local store = self:_recoveredAccount()
    if store and self.session:isSignedIn() then store:wakeAuthWaits() end
    self.sync:resetNetworkSession()
    self.sync:flush()
end

-- The AccountDB store of the current account, or nil (with the error) when it cannot be opened.
function Application:account()
    return self.current, self.account_error
end

function Application:isOffline()
    return self.is_offline and self.is_offline() or self.bus:isNetworkDown()
end

function Application:capabilities()
    local copy = {}
    for k, v in pairs(self.source:capabilities()) do copy[k] = type(v) == "table" and {unpack(v)} or v end
    return copy
end

function Application:canWrite(cap)
    return self.session:isSignedIn() and not self.session:isExpired() and not self.session:isTransitioning()
        and DataSource.canWrite(self.source, cap)
end

local function valid_filters(value)
    if type(value) ~= "table" then return false end
    for kind, filters in pairs(value) do
        local allowed = Meta.filters[kind]
        if not allowed or type(filters) ~= "table" then return false end
        for k, v in pairs(filters) do
            if k == "providers" and kind == "web" then
                if type(v) ~= "table" then return false end
                for i, id in pairs(v) do
                    if type(i) ~= "number" or i < 1 or i > #v or i % 1 ~= 0 or not Meta.sources[id] then return false end
                end
            elseif allowed.defaults[k] == nil or not allowed[k][v] then return false end
        end
    end
    return true
end

local validators = {
    prefetch_count = function(n) return n == 0 or n == 1 or n == 2 end,
    grid_density = function(d) return d == "compact" or d == "standard" or d == "comfortable" end,
    search_filters = valid_filters,
}

function Application:uiPref(key)
    if not validators[key] then return nil, Errors.new("INVALID_REQUEST", "未知界面设置") end
    local value, e = self.global:getPref(key)
    if e then return nil, e end
    if validators[key](value) then return value end
    if key == "prefetch_count" then return 1 end
    if key == "grid_density" then return "standard" end
    return {}
end

function Application:setUiPref(key, value)
    if not validators[key] or not validators[key](value) then return nil, Errors.new("INVALID_REQUEST", "界面设置无效") end
    return self.global:setPref(key, value)
end

function Application:storageUsage()
    local store, e = self:account()
    if not store then return nil, e end
    local usage, se = store:storageSummary()
    if not usage then return nil, se end
    local covers, ce = self.global:coverStats()
    if not covers then return nil, ce end
    local cache, pe = store:cacheStats()
    if not cache then return nil, pe end
    usage.grid_bytes, usage.title_bytes = covers.grid and covers.grid.bytes or 0, covers.title and covers.title.bytes or 0
    usage.cover_bytes, usage.page_cache_bytes = usage.grid_bytes + usage.title_bytes, cache.bytes
    return usage
end

function Application:clearStorage(kind)
    if kind == "covers" then return self.covers:clear() end
    if self.session:isTransitioning() then return nil, Errors.new("VERIFYING", "正在登录") end
    local store, e = self:account()
    if not store then return nil, e end
    if kind == "page_cache" then
        local ok, err = store:clearCache()
        if ok then self.catalog:resetTotals(); self.points:reset() end
        return ok, err
    end
    if kind == "prefetch" then return self.library:clearPrefetch(store) end
    if kind ~= "downloads" then return nil, Errors.new("INVALID_REQUEST", "未知清理项目") end
    local usage, se = store:storageSummary()
    if not usage then return nil, se end
    local totals = {deleted = 0, archived = 0}
    for key, book in pairs(usage.by_book) do
        if book.pinned_count > 0 then
            local result, re = self.library:removeBookDownloads(store, key)
            if not result then return nil, re end
            totals.deleted, totals.archived = totals.deleted + result.deleted, totals.archived + result.archived
        end
    end
    return totals
end

-- A detached snapshot: no session secrets or references to mutable service state.
function Application:diagnostics()
    local bus, session = self.bus, self.session
    local src = debug.getinfo(1, "S").source
    local root = src:match("^@(.+)/kovelia/services/application%.lua$") or "."
    local stats = self.covers.stats
    return {version = dofile(root .. "/_meta.lua").version, data_dir = self.data_dir, account = self.current_key,
        signed_in = session:isSignedIn(), expired = session:isExpired(), transitioning = session:isTransitioning(),
        username = session:username(), capabilities = self:capabilities(), offline = self:isOffline(), paused = bus:isPaused(),
        covers = {decodes = stats.decodes, disk_reads = stats.disk_reads, fetched = stats.fetched, in_flight = self.covers:inFlight()},
        bus = {running = bus:isRunning(), in_flight = bus:inFlightCount(), epoch = bus:epoch(), timer = bus:hasActiveTimer()}}
end

function Application:languageSettings()
    return self._language
end

-- Merges a partial user change (patch: {mode?}, {translators?}, or {first_translator?}) with
-- GlobalDB's authoritative choice before computing a profile or saving. Fails if GlobalDB cannot be
-- read, so unverified mirror fields are never written over stored preferences.
function Application:resolveLanguageChange(patch)
    local ok, e = self:_checkLanguage()
    if not ok then return nil, e end
    local base = self._language
    local mode = patch.mode or base.mode
    local translators = patch.translators
    if not translators and patch.first_translator then
        translators = {patch.first_translator}
        for _, t in ipairs(base.translators) do
            if t ~= patch.first_translator then translators[#translators + 1] = t end
        end
    end
    local candidate = {mode = mode, translators = translators or {unpack(base.translators)}}
    local valid, ve = Language.validate(candidate)
    if not valid then return nil, ve end
    return Language.settings(candidate)
end

-- Saves the full settings, or when `patch` is given merges only the changed fields against GlobalDB.
-- A partial save before _checkLanguage requires reading GlobalDB first; a read failure refuses the
-- save instead of overwriting unverified fields.
-- A reader switch supplies its work-specific profile. Global changes have no work counts to filter by.
function Application:setLanguageSettings(settings, patch, profile)
    local value
    if patch then
        local resolved, re = self:resolveLanguageChange(patch)
        if not resolved then return nil, re end
        value = resolved
    else
        local ok, e = Language.validate(settings)
        if not ok then return nil, e end
        if not self._language_checked then
            local shown = self._language
            local checked, ce = self:_checkLanguage()
            if not checked then return nil, ce end
            local stored = self._language
            value = {
                mode = settings.mode == shown.mode and stored.mode or settings.mode,
                translators = table.concat(settings.translators, ",") == table.concat(shown.translators, ",")
                    and {unpack(stored.translators)} or {unpack(settings.translators)},
            }
        else
            value = Language.settings(settings)
        end
    end
    local saved, se = self.global:setPref("language", value)
    if not saved then return nil, se end
    local changed = not same_language(value, self._language)
    self._language = Language.settings(value)
    if self.mirror then self.mirror.set(self._language) end
    if changed or profile then self.reading:profileChanged(profile or Language.effective(self._language, "web")) end
    return true
end

-- ReaderPort checkpoint: one local transaction; a website intent only when a web chapter was entered.
-- A publication of another account (the reader still shows it after a switch) writes nothing.
-- During a sign-in nothing is written; the caller keeps the checkpoint (VERIFYING) for afterwards.
-- kind == "chapter_intent" enqueues only the website progress intent without touching local progress.
function Application:checkpoint(pub, position, kind, entered)
    local store = self.current
    if not store or type(pub.path) ~= "string" or pub.path:sub(1, #store.root + 1) ~= store.root .. "/" then
        return nil
    end
    if self.session:isTransitioning() then return nil, Errors.new("VERIFYING", "正在登录，稍后记录阅读位置") end
    local ref = Identity.fromKey(pub.book_key)
    if not ref then return nil end
    local chapter = position.chapter_id or (ref.kind == "web" and pub.chapters[1] and pub.chapters[1].chapter_id) or nil
    if kind == "chapter_intent" then
        local res, e = self.sync:recordReading(ref, chapter, position, pub.work_title, {intent = true, intent_only = true})
        return res ~= nil, e
    end
    local res, e = self.sync:recordReading(ref, chapter, position, pub.work_title, {intent = entered and kind == "chapter"})
    return res ~= nil, e, res and res.intent_id
end

-- Lifecycle triggers (ARCHITECTURE 6.1): network up, resume, plugin opened.
function Application:onNetworkConnected()
    self.sync:resetNetworkSession()
    self.sync:flush()
    self.download:wake()
    self.covers:resume()
    self.points:resume()
end

function Application:onResume()
    self.sync:flush()
    self.download:wake()
    self.covers:resume()
    self.points:resume()
end

-- Suspend: the bus drops cover and prefetch jobs; the cover and download queues wait for resume().
function Application:onSuspend()
    self.covers:pause()
    self.points:pause()
    self.download:suspend()
end
function Application:onOpened() self.sync:flush() end

-- The chapter a jump in this run left, per account and work. Without `chapter_id`: ask.
function Application:leftAt(book_key, chapter_id)
    local key = self.session:accountKey() .. "\0" .. book_key
    self.left = self.left or {}
    if chapter_id then self.left[key] = chapter_id end
    return self.left[key]
end

function Application:close()
    self.sync:stop()
    if self.current then self.current:retire(); self.current = nil end
    self.global:close()
end

return Application
