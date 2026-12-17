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
local Search = require("kovelia.services.search")
local Library = require("kovelia.services.library")
local Reading = require("kovelia.services.reading")
local Download = require("kovelia.services.download")
local Covers = require("kovelia.services.covers")
local Identity = require("kovelia.domain.identity")
local Language = require("kovelia.domain.language")

local Application = {}
Application.__index = Application

-- opts: data_dir, source (DataSource), bus (WorkerBus), scheduler {schedule, cancel}, clock,
-- is_offline (function -> bool), screen {w, h}, is_protected (function(path) -> bool; default: a sidecar),
-- mem_mib (device memory: packaging budget), cover_memory (bytes of the image memory LRU),
-- cover_slots, cover_key (URL -> key; tests only)
function Application.new(opts)
    assert(type(opts.data_dir) == "string" and #opts.data_dir > 0, "Application needs a data directory")
    DataSource.validate(opts.source)
    local self = setmetatable({data_dir = opts.data_dir:gsub("/+$", ""), source = opts.source, bus = opts.bus,
        clock = opts.clock or os.time}, Application)
    local secrets_dir = self.data_dir .. "/session"
    self.secrets = Store.new{root = secrets_dir}
    assert(self.secrets:mkdir(secrets_dir))
    PosixIpc.restrictToOwner(secrets_dir, true)
    self.global = SqlStore.new{root = self.data_dir, methods = GlobalDB.STORE_METHODS,
        open = function() return GlobalDB.open(self.data_dir .. "/global.sqlite3", {clock = self.clock}) end}
    self.session = Session.new{secrets = self.secrets, source = self.source, bus = self.bus, clock = self.clock}
    local function current() return self:account() end
    self.catalog = Catalog.new{source = self.source, session = self.session, account = current, clock = self.clock,
        on_web_detail = function(ref, detail) self.sync:observeDetail(ref, detail) end}
    self.sync = Sync.new{source = self.source, session = self.session, catalog = self.catalog, account = current,
        clock = self.clock, scheduler = opts.scheduler, is_offline = opts.is_offline}
    self.search = Search.new{catalog = self.catalog, account = current}
    self.library = Library.new{is_protected = opts.is_protected or Library.hasSidecar}
    self.reading = Reading.new{bus = self.bus, library = self.library, account = current, session = self.session,
        screen = opts.screen, settings = function() return self:languageSettings() end}
    local scheduler = opts.scheduler or {}
    self.download = Download.new{reading = self.reading, library = self.library, bus = self.bus, mem_mib = opts.mem_mib,
        clock = self.clock, schedule = scheduler.schedule, load_book = function(key, done) self:cachedBook(key, done) end}
    self.account_listeners = {}
    self.covers = Covers.new{store = function() return self.global end, bus = self.bus, schedule = scheduler.schedule,
        unschedule = scheduler.cancel, memory_budget = opts.cover_memory, max_in_flight = opts.cover_slots,
        key_of = opts.cover_key}
    -- Read once: the reader menu and every chapter open consult it without a query (P10).
    self._language = Language.settings(self.global:getPref("language"))
    self.session:onChange(function() self:_switchAccount() end)
    self:_switchAccount()
    return self
end

-- fn() after every account change (sign-in, sign-out, another account, a sign-in being verified).
function Application:onAccountChange(fn)
    self.account_listeners[#self.account_listeners + 1] = fn
end

-- A work's data from the current account's cache only (no network): resuming queued downloads.
function Application:cachedBook(book_key, done)
    local ref = Identity.fromKey(book_key)
    if not ref then return done(nil) end
    if ref.kind == "wenku" then
        return self.catalog:wenkuDetail({novel_id = ref.novel_id}, done, {max_age = math.huge, cache_only = true})
    end
    self.catalog:webDetail({provider_id = ref.provider_id, novel_id = ref.novel_id}, done, {max_age = math.huge, cache_only = true})
end

function Application:accountPath(key)
    return self.data_dir .. "/accounts/" .. key .. "/account.sqlite3"
end

function Application:_openAccount(key)
    local store = SqlStore.new{root = self.data_dir .. "/accounts/" .. key, methods = AccountDB.STORE_METHODS,
        generation_methods = AccountDB.GENERATION_METHODS,
        open = function() return AccountDB.open(self:accountPath(key), {account_key = key, clock = self.clock}) end}
    -- Nothing can be in flight after a restart; interrupted writes become uncertain.
    local ok, e = store:recoverInFlight()
    if not ok then return nil, e end
    return store
end

function Application:_switchAccount()
    local key = self.session:accountKey()
    if not (self.current and self.current_key == key) then
        if self.current then self.current:retire() end
        self.current, self.current_key, self.account_error = nil, key, nil
        local store, e = self:_openAccount(key)
        if store then self.current = store else self.account_error = e end
    end
    -- Work of the previous account (or of the account before a sign-in) stops here: its pending
    -- results are void, the reader stops writing positions for it.
    self.reading:reset()
    self.download:reset()
    for _, fn in ipairs(self.account_listeners) do fn() end
    if self.current and not self.session:isVerifying() then self.download:pump() end
    -- A new sign-in (also to the same account) releases intents that were waiting for it.
    if self.current and self.session:isSignedIn() then self.current:wakeAuthWaits() end
    self.sync:resetNetworkSession()
    self.sync:flush()
end

-- The AccountDB store of the current account, or nil (with the error) when it cannot be opened.
function Application:account()
    return self.current, self.account_error
end

function Application:languageSettings()
    return self._language
end

function Application:setLanguageSettings(settings)
    local ok, e = Language.validate(settings)
    if not ok then return nil, e end
    local value = {mode = settings.mode, translators = settings.translators}
    local saved, se = self.global:setPref("language", value)
    if not saved then return nil, se end
    self._language = Language.settings(value)
    return true
end

-- ReaderPort checkpoint: one local transaction; a website intent only when a web chapter was entered.
-- A publication of another account (the reader still shows it after a switch) writes nothing.
function Application:checkpoint(pub, position, kind, entered)
    local store = self.current
    if not store or self.session:isVerifying() or type(pub.path) ~= "string"
        or pub.path:sub(1, #store.root + 1) ~= store.root .. "/" then
        return nil
    end
    local ref = Identity.fromKey(pub.book_key)
    if not ref then return nil end
    local chapter = position.chapter_id or (ref.kind == "web" and pub.chapters[1] and pub.chapters[1].chapter_id) or nil
    local res, e = self.sync:recordReading(ref, chapter, position, pub.title, {intent = entered and kind == "chapter"})
    return res ~= nil, e
end

-- Lifecycle triggers (ARCHITECTURE 6.1): network up, resume, plugin opened.
function Application:onNetworkConnected()
    self.sync:resetNetworkSession()
    self.sync:flush()
    self.download:resume()
    self.covers:resume()
end

function Application:onResume()
    self.sync:flush()
    self.download:resume()
    self.covers:resume()
end

-- Suspend: the bus drops cover and prefetch jobs; the cover queue waits for resume().
function Application:onSuspend()
    self.covers:pause()
end
function Application:onOpened() self.sync:flush() end

function Application:close()
    self.sync:stop()
    if self.current then self.current:retire(); self.current = nil end
    self.global:close()
end

return Application
