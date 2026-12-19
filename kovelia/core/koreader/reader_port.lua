-- KOReader side of reading (ARCHITECTURE 4.5, 5.2, 7): which open document is a publication, where
-- it is, and when the position is written.
--   * findPublication: one store query per file and publication generation, positive and negative
--     answers cached, so page turns and menus never touch the database.
--   * Position: {pub_id, revision, chapter_id, xpointer, spine_index}. Within one file KOReader's own
--     sidecar restores the exact place; another file (revision, profile) is entered at the start of
--     the requested chapter, never by a copied XPointer.
--   * Writes: Checkpoint decides stall checkpoints; chapter entry (after `chapter_dwell` seconds in
--     a new chapter), suspend and close are event checkpoints. Each is one on_checkpoint call (one
--     transaction in the service), which also decides whether a website intent goes with it.
local Checkpoint = require("kovelia.core.domain.checkpoint")

local ReaderPort = {}
ReaderPort.__index = ReaderPort

ReaderPort.CHAPTER_DWELL = 2
ReaderPort.CAPTURE_DELAY = 0.15
ReaderPort.CACHE_SIZE = 64

local function ui_manager() return require("ui/uimanager") end

local pending_open = {}
local pending_seq = 0
local lifecycle = {}
-- Requests belong to the account they were made in and only the latest one may open: Kovelia opens
-- its files itself (KOReader's showReader steps, without the metadata-archive restore) and the
-- deferred opening is its own closure holding the request, checked when the document is about to
-- open. KOReader's own openings (history, file browser, SDL drop, Android intent) never pass through
-- it.
local account_epoch = 0
local latest_open = 0
local handed = {}
local opening_token = nil
local system_suspended = false

local function wanted(t)
    return not system_suspended and t.id == latest_open and t.epoch == account_epoch
end

-- The file browser at KOReader's home folder (never an account's private directory).
local function safe_browser()
    local settings = rawget(_G, "G_reader_settings")
    local home = settings and settings:readSetting("home_dir") or require("device").home_dir
        or require("datastorage"):getDataDir()
    local FileManager = require("apps/filemanager/filemanager")
    if FileManager.instance then FileManager.instance.file_chooser:changeToPath(home) else FileManager:showFiles(home) end
end

local function drop(t)
    local p = pending_open[t.path]
    if p and p.id == t.id then pending_open[t.path] = nil end
    if handed[t.path] == t then handed[t.path] = nil end
end

local function end_handover(t)
    if t.listener then ui_manager():close(t.listener); t.listener = nil end
end

local function refuse(t)
    end_handover(t)
    drop(t)
    if not require("apps/reader/readerui").instance then safe_browser() end
end

-- A Kovelia open always hands ReaderUI:new an own, non-nil after_open_callback: a nil field would be
-- inherited from the shared ReaderUI prototype when another book opened during ReaderUI's init leaves
-- its callback there. A real callback runs at most once.
local function own_callback(fn)
    local ran = false
    return function(...)
        if ran then return end
        ran = true
        if fn then return fn(...) end
    end
end

-- Installed once at plugin load. owns(path): a Kovelia file. After plugin load, Kovelia files never
-- read or write KOReader's metadata archive (keyed by partial MD5): positions are Kovelia's
-- checkpoints and sidecars. Foreign books keep KOReader's exact behaviour, including saving their
-- own archive when closed during ShowingReader for a Kovelia file, and keeping their own prototype
-- md5_checksum across concurrent native openings.
function ReaderPort.install(owns)
    local DocSettings = require("docsettings")
    if rawget(DocSettings, "__kovelia_arc") then return end
    rawset(DocSettings, "__kovelia_arc", true)
    local save = DocSettings.saveSettingsArcFile
    DocSettings.saveSettingsArcFile = function(doc_settings, ...)
        local path = type(doc_settings) == "table" and doc_settings.data and doc_settings.data.doc_path
        if path and owns(path) then return end
        return save(doc_settings, ...)
    end
    -- The host captures self in its deferred coroutine. Keep each native opening's callback
    -- on that receiver, not on the prototype shared with other books opening in the same tick.
    local ReaderUI = require("apps/reader/readerui")
    local show = ReaderUI.showReader
    local restoring
    local get = DocSettings.getSettingsArcFile
    DocSettings.getSettingsArcFile = function(md5_checksum, does_exist, ...)
        if does_exist and restoring then return nil end
        return get(md5_checksum, does_exist, ...)
    end
    ReaderUI.showReader = function(ui, file, provider, seamless, is_provider_forced, after_open_callback)
        local outer = restoring
        restoring = type(file) == "string" and owns(file)
        local util = require("util")
        local partial = util.partialMD5
        if restoring then
            ui = setmetatable({}, {__index = ui})
            after_open_callback = own_callback(after_open_callback)
            util.partialMD5 = function(path, ...)
                if path ~= file then return partial(path, ...) end
                local ok, md5 = pcall(partial, path, ...)
                if ok then return md5 end
            end
        end
        local ok, e = pcall(show, ui, file, provider, seamless, is_provider_forced, after_open_callback)
        util.partialMD5 = partial
        restoring = outer
        if not ok then error(e, 0) end
    end
    local do_show = ReaderUI.doShowReader
    ReaderUI.doShowReader = function(ui, file, ...)
        if not (type(file) == "string" and owns(file)) then return do_show(ui, file, ...) end
        -- Isolate prototype fields left by a concurrent native opening of another document (e.g. a
        -- foreign book W whose md5_checksum / arc_settings_data sits on ReaderUI until W opens).
        local saved = {}
        for i, k in ipairs({"md5_checksum", "arc_settings_data", "after_open_callback"}) do
            saved[i] = rawget(ReaderUI, k)
            rawset(ReaderUI, k, nil)
        end
        local ok, e = pcall(do_show, ui, file, ...)
        for i, k in ipairs({"md5_checksum", "arc_settings_data", "after_open_callback"}) do
            if rawget(ReaderUI, k) == nil then rawset(ReaderUI, k, saved[i]) end
        end
        if not ok then error(e, 0) end
    end
end

-- The document opens now, for request t (still the latest, of the current account, not suspended).
-- The new ReaderUI must not take over state another opening left on the prototype (KOReader's
-- showReader stores the next instance's MD5, restored archive data and callback there); that state
-- stays for its own opening.
local PROTOTYPE_STATE = {"md5_checksum", "arc_settings_data", "after_open_callback"}
local function open_now(t)
    if handed[t.path] == t then handed[t.path] = nil end
    if not wanted(t) then return refuse(t) end
    local ReaderUI = require("apps/reader/readerui")
    local saved = {}
    for i, k in ipairs(PROTOTYPE_STATE) do saved[i] = rawget(ReaderUI, k); rawset(ReaderUI, k, nil) end
    local prev_opening = opening_token
    opening_token = t
    local co = coroutine.create(function()
        local receiver = setmetatable({after_open_callback = own_callback(nil)}, {__index = ReaderUI})
        ReaderUI.doShowReader(receiver, t.path, t.provider, t.seamless)
    end)
    local ok, err = coroutine.resume(co)
    end_handover(t)
    opening_token = prev_opening
    for i, k in ipairs(PROTOTYPE_STATE) do if rawget(ReaderUI, k) == nil then rawset(ReaderUI, k, saved[i]) end end
    if not ok then
        io.stderr:write("[!] kovelia: opening crashed: ", debug.traceback(co, tostring(err), 1), "\n")
        require("device"):setIgnoreInput(false)
        require("device/input"):inhibitInputUntil(0.2)
        return refuse(t)
    end
    -- KOReader returns normally when the document cannot be opened (it shows the file browser).
    local inst = ReaderUI.instance
    if coroutine.status(co) == "dead" and not (inst and inst.document and inst.document.file == t.path) then drop(t) end
end

-- KOReader's showReader steps for request t (switchDocument's tear-down first when a reader is
-- open), then the deferred opening.
local function hand_over(t, current)
    local ReaderUI = require("apps/reader/readerui")
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(t.path, "mode") ~= "file" then return refuse(t) end
    local DocumentRegistry = require("document/documentregistry")
    local provider = DocumentRegistry:hasProvider(t.path) and DocumentRegistry:getProvider(t.path) or nil
    if not provider then return refuse(t) end
    t.provider, t.seamless = ReaderUI:extendProvider(t.path, provider), current ~= nil
    local Event = require("ui/event")
    -- ShowingReader removes both plugin hosts before the next tick. The temporary window has no host
    -- of its own, so it forwards the device lifecycle to whatever the composition root injected.
    local suspend = lifecycle.suspend or ReaderPort.onSystemSuspend
    local resume = lifecycle.resume or ReaderPort.onSystemResume
    t.listener = require("ui/widget/widget"):new{invisible = true, onSuspend = suspend, onResume = resume}
    ui_manager():show(t.listener)
    if current then
        current.tearing_down, current.dithered = true, nil
        current:handleEvent(Event:new("CloseReaderMenu"))
        current:handleEvent(Event:new("CloseConfigMenu"))
        if current.highlight then current.highlight:onClose() end
        current:onClose(false)
    end
    if not wanted(t) then return refuse(t) end
    handed[t.path] = t
    local UIManager = ui_manager()
    UIManager:broadcastEvent(Event:new("ShowingReader"))
    if not wanted(t) then return refuse(t) end
    UIManager:show(require("ui/widget/infomessage"):new{text = require("gettext")("Opening file…"), timeout = 0.0, invisible = t.seamless})
    UIManager:forceRePaint()
    UIManager:nextTick(function() open_now(t) end)
end

-- A user navigation (a jump inside the open file, a new operation), suspend: pending/handed requests
-- are void and no longer protected.
function ReaderPort.voidOpens()
    latest_open = -1
    pending_open, handed = {}, {}
end

function ReaderPort.onSystemSuspend()
    system_suspended = true
    ReaderPort.voidOpens()
end

function ReaderPort.onSystemResume()
    system_suspended = false
end

-- Injected by the composition root: the process-wide lifecycle that also pauses/wakes the shared
-- Application and WorkerBus when a hand-over window is the only receiver of the broadcast.
function ReaderPort.setLifecycle(hooks)
    lifecycle = hooks or {}
end

-- fn() -> the current account's store: ReaderPort.open refuses a publication of another account.
local current_store
function ReaderPort.setAccount(fn) current_store = fn end


local function monotonic()
    local ok, Telemetry = pcall(require, "kovelia.core.infra.telemetry")
    return ok and Telemetry.monotonicNow() or os.time()
end

-- opts: store (function -> store with findPublicationByPath and publicationGen), on_checkpoint
-- (function(pub, position, kind, entered) -> ok, err), schedule, unschedule, clock, checkpoint (options)
function ReaderPort.new(opts)
    return setmetatable({store = opts.store, on_checkpoint = opts.on_checkpoint,
        schedule = opts.schedule or function(delay, fn) ui_manager():scheduleIn(delay, fn) end,
        unschedule = opts.unschedule or function(fn) ui_manager():unschedule(fn) end,
        clock = opts.clock or monotonic, checkpoint_opts = opts.checkpoint, chapter_dwell = opts.chapter_dwell or ReaderPort.CHAPTER_DWELL,
        generation = 0, _cache = {}, _cache_n = 0, _cache_gen = nil, stats = {lookups = 0, checkpoints = 0}}, ReaderPort)
end

-- Cached per store and publication generation: every account's store counts its own generations, so
-- the store itself is part of the key.
function ReaderPort:findPublication(file)
    if type(file) ~= "string" then return nil end
    local store = self.store()
    if not store then return nil end
    local gen = store:publicationGen()
    if self._cache_gen ~= gen or self._cache_store ~= store then
        self._cache, self._cache_n, self._cache_gen, self._cache_store = {}, 0, gen, store
    end
    local hit = self._cache[file]
    if hit then return hit.pub end
    -- A file opened by Kovelia's own open_now carries its record: no query (P10). Native openings
    -- never consume a pending Kovelia open for the same path.
    local pending = opening_token and opening_token.path == file and pending_open[file]
    local pub, e
    if pending and pending.id == opening_token.id and pending.pub and file:sub(1, #store.root + 1) == store.root .. "/" then
        pub = pending.pub
    else
        self.stats.lookups = self.stats.lookups + 1
        pub, e = store:findPublicationByPath(file)
        if e then return nil, e end
    end
    if self._cache_n >= ReaderPort.CACHE_SIZE then self._cache, self._cache_n = {}, 0 end
    self._cache[file] = {pub = pub or false}
    self._cache_n = self._cache_n + 1
    return pub
end

-- Opens `pub` in the reader. target: chapter_id (enter at its start), at_end (with chapter_id: at the
-- end of that chapter, entering backwards), at_start (the beginning of the file, whatever KOReader
-- restored), user (the open itself is a reading event: a chapter checkpoint follows), context (the
-- caller's book data, kept in memory with the attached publication so menus need no query).
-- Returns the request id.
function ReaderPort.open(pub, target)
    target = target or {}
    local store = current_store and current_store()
    if current_store and (not store or type(pub.path) ~= "string" or pub.path:sub(1, #store.root + 1) ~= store.root .. "/") then
        return nil
    end
    pending_seq = pending_seq + 1
    local id = pending_seq
    latest_open = id
    local t = {id = id, epoch = account_epoch, path = pub.path}
    -- One target per file: a newer request replaces an older one's (the older never opens).
    pending_open[pub.path] = {id = id, epoch = account_epoch, chapter_id = target.chapter_id, at_end = target.at_end,
        at_start = target.at_start, user = target.user, context = target.context, pub = pub}
    local ReaderUI = require("apps/reader/readerui")
    local current = ReaderUI.instance
    local function still_wanted() return wanted(t) and ReaderUI.instance == current end
    if current and current.document then
        if current.document.file == pub.path then
            -- Already open: the attach that consumes the pending target is the jump itself.
            ui_manager():nextTick(function()
                if not still_wanted() or current.document == nil or current.document.file ~= pub.path then return drop(t) end
                current:handleEvent(require("ui/event"):new("KoveliaPendingTarget"))
            end)
            return id
        end
        -- Deferred so a page-turn event chain is never torn down underneath itself.
        ui_manager():nextTick(function()
            if not still_wanted() then return drop(t) end
            local ok, e = pcall(hand_over, t, current)
            if not ok then io.stderr:write("kovelia: switching documents failed: ", tostring(e), "\n"); refuse(t) end
        end)
    else
        local ok, e = pcall(hand_over, t, nil)
        if not ok then io.stderr:write("kovelia: opening failed: ", tostring(e), "\n"); refuse(t) end
    end
    return id
end

function ReaderPort.isPending(path) return pending_open[path] ~= nil end

function ReaderPort._pendingFor(path) return pending_open[path] end
function ReaderPort.clearPending() pending_open = {} end

-- Another account became current: every request made so far is void, deferred switches included.
function ReaderPort.onAccountChanged()
    account_epoch = account_epoch + 1
    pending_open, handed = {}, {}
end

-- Handed to KOReader and not opened yet.
function ReaderPort.isRequested(path) return handed[path] ~= nil end

function ReaderPort:_cancel()
    for _, name in ipairs({"capture_timer", "stall_timer", "chapter_timer"}) do
        if self[name] then self.unschedule(self[name]); self[name] = nil end
    end
    self.chapter_req = nil
end

-- KOReader's table of contents matches the publication when it has one entry per chapter with the
-- same titles; checked once per document.
function ReaderPort:_toc(ui)
    if not (ui and ui.toc) then return nil end
    if self._toc_checked then return self._toc_valid and ui.toc.toc or nil end
    if not ui.toc.toc and type(ui.toc.fillToc) == "function" then ui.toc:fillToc() end
    local toc, chapters = ui.toc.toc, self.publication.chapters
    local valid = type(toc) == "table" and #toc == #chapters
    for i = 1, valid and #chapters or 0 do
        if toc[i].title ~= chapters[i].title then valid = false; break end
    end
    self._toc_checked, self._toc_valid = true, valid
    return valid and toc or nil
end

function ReaderPort:_xpointer(ui)
    if ui and ui.rolling and type(ui.rolling.getLastProgress) == "function" then return ui.rolling:getLastProgress() end
end

function ReaderPort:_chapterIndex(ui, xp)
    local chapters = self.publication.chapters
    if #chapters <= 1 then return #chapters == 1 and 1 or nil end
    local toc = self:_toc(ui)
    if not toc or type(ui.toc.getTocIndexByPage) ~= "function" then return nil end
    return ui.toc:getTocIndexByPage(xp)
end

function ReaderPort:position(ui)
    ui = ui or self.ui
    if not self.publication then return nil end
    local xp = self:_xpointer(ui)
    local index = xp and self:_chapterIndex(ui, xp)
    local chapter = index and self.publication.chapters[index]
    return {pub_id = self.publication.pub_id, revision = self.publication.revision, kind = self.publication.kind,
        chapter_id = chapter and chapter.chapter_id or nil, spine_index = index, xpointer = xp}
end

function ReaderPort:attach(ui, pub)
    self:_cancel()
    self.generation = self.generation + 1
    self.ui, self.publication = ui, pub
    self._toc_checked, self._toc_valid = false, nil
    self.suspended, self.ready = false, false
    self.current_index, self.last_xpointer, self._chapter_pending = nil, nil, nil
    self.attached_store = self.store()
    self.checkpoint = Checkpoint.new(self.checkpoint_opts)
    -- Only claim a pending target if this attach belongs to Kovelia's own active open_now(t); a
    -- concurrent native KOReader opening of the same path leaves Kovelia's pending target untouched.
    local pending
    if opening_token and opening_token.path == pub.path then
        local p = pending_open[pub.path]
        if p and p.id == opening_token.id then
            pending = p
            pending_open[pub.path] = nil
        end
    end
    self._claimed_pending = pending
    if pending and pending.context then self.context = pending.context
    elseif not (self.context and self.context_book == pub.book_key) then self.context = nil end
    self.context_book = pub.book_key
    local gen = self.generation
    local function baseline()
        self:_applyPending(ui, self._claimed_pending)
        self._claimed_pending = nil
        self.last_xpointer = self:_xpointer(ui)
        self.current_index = self.last_xpointer and self:_chapterIndex(ui, self.last_xpointer)
        self.ready = true
    end
    self.capture_timer = function()
        self.capture_timer = nil
        if gen ~= self.generation or not ui.document or self.ready then return end
        baseline()
    end
    -- Right after the ReaderReady dispatch (ReaderRolling has restored KOReader's own position by then)
    -- and before the first repaint: the requested chapter is applied, so the first screen is the target,
    -- and the position is the baseline at once (a page turn on the first screen counts). The delayed
    -- capture is only for a reader without post-ReaderReady callbacks.
    if type(ui.postReaderReadyCallback) == "table" then
        ui:registerPostReaderReadyCallback(function()
            if gen ~= self.generation or not ui.document or self.ready then return end
            baseline()
            if self.capture_timer then self.unschedule(self.capture_timer); self.capture_timer = nil end
        end)
    end
    self.schedule(ReaderPort.CAPTURE_DELAY, self.capture_timer)
    return true
end

-- A pending open for this file: jump to the chapter start (or the end of the book when entering
-- backwards). A requested open counts as entering the chapter.
function ReaderPort:_applyPending(ui, pending)
    if not pending or not wanted(pending) then return end
    local gen, pub, doc = self.generation, self.publication, ui and ui.document
    local cap = self.capture_timer
    if pending.at_end and ui.rolling then
        self:_gotoChapterEnd(pending.chapter_id, ui, false)
    elseif pending.chapter_id then
        self:gotoChapter(pending.chapter_id, ui, false)
    elseif pending.at_start and ui.rolling then
        ui.rolling:onGotoPercent(0)
    end
    -- onGotoXPointer/onGotoPage/onGotoPercent dispatch PageUpdate/PosUpdate synchronously: a handler may
    -- revoke this request or replace the reader before the jump returns.
    if not wanted(pending) or self.generation ~= gen or self.publication ~= pub or self.ui ~= ui
        or not ui.document or ui.document ~= doc then
        if self.chapter_timer and self.chapter_req == pending then
            self.unschedule(self.chapter_timer)
            self.chapter_timer, self.chapter_req = nil, nil
        end
        if self.capture_timer and self.capture_timer ~= cap then
            self.unschedule(self.capture_timer)
            self.capture_timer = nil
        end
        return
    end
    local xp = self:_xpointer(ui)
    local index = xp and self:_chapterIndex(ui, xp)
    if index and index ~= self.current_index then self.current_index = index end
    if pending.user and index then self:_armChapter(ui, index, pending) end
end

function ReaderPort:onPendingTarget()
    if not (self.publication and self.ui) then return end
    local pending = pending_open[self.publication.path]
    if not (pending and pending.id == latest_open and pending.epoch == account_epoch and not system_suspended) then return end
    pending_open[self.publication.path] = nil
    if pending.context then self.context = pending.context end
    self:_applyPending(self.ui, pending)
end

-- Jump within the open publication; false when the chapter is not in it. `arm == false` leaves
-- updating the current chapter and arming the chapter timer to the caller.
function ReaderPort:gotoChapter(chapter_id, ui, arm)
    ui = ui or self.ui
    local pub = self.publication
    local index = pub and pub.chapter_index and pub.chapter_index[chapter_id]
    if not index or not (ui and ui.rolling) then return false end
    if #pub.chapters == 1 then ui.rolling:onGotoPercent(0); return true end
    local toc = self:_toc(ui)
    local item = toc and toc[index]
    if not (item and item.xpointer) then return false end
    ui.rolling:onGotoXPointer(item.xpointer)
    -- The next jump counts from here at once (a second tap must not use the chapter before this one);
    -- entering the chapter is a reading event like any other chapter change.
    if arm ~= false and self.ready and index ~= self.current_index then
        self.current_index = index
        self:_armChapter(ui, index)
    end
    return true
end

-- The last page of a chapter (the end of the file for its last or only chapter).
function ReaderPort:_gotoChapterEnd(chapter_id, ui, arm)
    local pub = self.publication
    local index = chapter_id and pub.chapter_index and pub.chapter_index[chapter_id]
    local toc = index and index < #pub.chapters and self:_toc(ui)
    local next_item = toc and toc[index + 1]
    local doc = ui.document
    if next_item and next_item.xpointer and doc and type(doc.getPageFromXPointer) == "function"
        and type(ui.rolling.onGotoPage) == "function" then
        local page = doc:getPageFromXPointer(next_item.xpointer)
        if page and page > 1 then ui.rolling:onGotoPage(page - 1) else ui.rolling:onGotoPercent(100) end
    else
        ui.rolling:onGotoPercent(100)
    end
    if arm ~= false and self.ready then
        local xp = self:_xpointer(ui)
        local at = xp and self:_chapterIndex(ui, xp)
        if at and at ~= self.current_index then
            self.current_index = at
            self:_armChapter(ui, at)
        end
    end
end

-- Chapter id `step` chapters away inside the open publication, or nil at its edge.
function ReaderPort:neighbor(step)
    local pub, index = self.publication, self.current_index
    if not (pub and index) then return nil end
    local c = pub.chapters[index + step]
    return c and c.chapter_id or nil
end

function ReaderPort:_deferredList()
    return self._deferred_map or {}
end

function ReaderPort:hasDeferred(book_key)
    local m = self._deferred_map
    if not m then return false end
    if book_key then return m[book_key] ~= nil end
    return next(m) ~= nil
end

function ReaderPort:_write(kind, entered)
    if not self.publication or not self.on_checkpoint then return false end
    -- Never on behalf of another account than the one the document was opened in.
    if self.store() ~= self.attached_store then return false end
    local position = self:position()
    if not position then return false end
    local bk = self.publication.book_key
    local map = self._deferred_map
    -- Flush any pending chapter entry for THIS book first; if a newer local position was already
    -- persisted (intent_only), only enqueue the website intent so local progress never regresses.
    local d0 = map and map[bk]
    if d0 and d0.chapter and d0.store == self.attached_store then
        local ckind = d0.chapter.intent_only and "chapter_intent" or "chapter"
        if self.on_checkpoint(d0.pub, d0.chapter.position, ckind, true) then
            d0.chapter = nil
            if not d0.latest then map[bk] = nil end
        end
    end
    local t0 = monotonic()
    local ok, e, intent_id = self.on_checkpoint(self.publication, position, kind, entered == true)
    self.stats.checkpoints = self.stats.checkpoints + 1
    self.stats.last_ms = (monotonic() - t0) * 1000
    if ok then
        self.checkpoint:written(self.clock(), kind)
        -- This book's newer position supersedes only this book's deferred position; an unwritten
        -- chapter intent stays due as intent_only so retrying it later will not roll back progress.
        local d = map and map[bk]
        if d and d.store == self.attached_store then
            d.latest = nil
            if d.chapter and not intent_id then d.chapter.intent_only = true else map[bk] = nil end
        end
    elseif e and e.code == "VERIFYING" then
        -- A sign-in is in progress. Kept per book (publication, account) so another book's
        -- checkpoint never overwrites this book's pending duty. A switch to another account drops all.
        self._deferred_map = self._deferred_map or {}
        local d = self._deferred_map[bk]
        if not d or d.store ~= self.attached_store then
            d = {pub = self.publication, store = self.attached_store}
            self._deferred_map[bk] = d
        else
            d.pub = self.publication
        end
        local snapshot = {kind = kind, position = position, move_seq = self.move_seq or 0}
        if kind == "chapter" and entered == true then d.chapter = snapshot end
        d.latest = snapshot
    end
    return ok, e
end

-- An explicit decision about this work's website progress (a new intent was committed or the waiting
-- one dropped): the book's deferred chapter intent no longer applies. Its deferred local position
-- `latest` stays: local progress and website intent are separate duties.
function ReaderPort:supersede(store, book_key)
    local map = self._deferred_map
    local d = map and map[book_key]
    if not d or not d.store then return end
    local root = type(store) == "table" and store.root or store
    if d.store.root ~= root then return end
    d.chapter = nil
    if not d.latest then map[book_key] = nil end
end

-- The sign-in ended and this account is still current (it failed, or signed in to the same account):
-- every book's deferred checkpoints are settled independently. If the latest local position writes
-- while the chapter intent fails (e.g. outbox failure), the retained chapter entry is marked
-- intent_only so retrying it later enqueues the website intent without regressing local progress.
function ReaderPort:loginSettled()
    local map = self._deferred_map
    if not map or not self.on_checkpoint then return end
    local cur_store = self.store()
    local remaining = {}
    for bk, d in pairs(map) do
        if d.store == cur_store then
            local left
            local latest_ok = false
            if d.chapter then
                local ckind = d.chapter.intent_only and "chapter_intent" or "chapter"
                local ok = self.on_checkpoint(d.pub, d.chapter.position, ckind, true)
                if not ok then
                    left = {pub = d.pub, store = d.store, chapter = d.chapter}
                end
            end
            if d.latest and d.latest ~= d.chapter then
                local ok = self.on_checkpoint(d.pub, d.latest.position, d.latest.kind, false)
                if ok then
                    latest_ok = true
                    -- Newer local position is now durable: any retained chapter retry must only
                    -- enqueue its website intent, never overwrite local progress back to an older
                    -- chapter or XPointer.
                    if left and left.chapter then left.chapter.intent_only = true end
                else
                    left = left or {pub = d.pub, store = d.store}
                    left.latest = d.latest
                end
            elseif left then
                left.latest = d.latest
            else
                latest_ok = true
            end
            if left then
                remaining[bk] = left
            elseif latest_ok and self.publication == d.pub and self.ready and d.latest
                and d.latest.move_seq == (self.move_seq or 0) then
                self.checkpoint:written(self.clock(), d.latest.kind)
            end
        end
    end
    self._deferred_map = next(remaining) and remaining or nil
end

function ReaderPort:_armStall()
    local due = self.checkpoint:nextDue(self.clock())
    if self.stall_timer then self.unschedule(self.stall_timer); self.stall_timer = nil end
    if not due then return end
    local gen = self.generation
    self.stall_timer = function()
        self.stall_timer = nil
        if gen ~= self.generation or self.suspended then return end
        if self.checkpoint:stallDue(self.clock()) then
            self:_write("stall")
        else
            self:_armStall()
        end
    end
    self.schedule(math.max(0.5, due - self.clock()), self.stall_timer)
end

function ReaderPort:_armChapter(ui, index, req)
    if self.chapter_timer then self.unschedule(self.chapter_timer) end
    local gen = self.generation
    local timer
    timer = function()
        if self.chapter_timer ~= timer then return end
        self.chapter_timer, self.chapter_req = nil, nil
        if gen ~= self.generation or self.suspended then return end
        if req and not wanted(req) then return end
        local xp = self:_xpointer(ui)
        if xp and self:_chapterIndex(ui, xp) == index then self:_write("chapter", true) end
    end
    self.chapter_timer, self.chapter_req = timer, req
    self.schedule(self.chapter_dwell, timer)
end

-- PageUpdate / PosUpdate: no write; the position is compared once the event chain has settled.
function ReaderPort:moved(ui)
    if not self.publication or not self.ready or self.suspended then return false end
    if self.capture_timer then return true end
    local gen = self.generation
    self.capture_timer = function()
        self.capture_timer = nil
        if gen ~= self.generation or not ui.document then return end
        local xp = self:_xpointer(ui)
        if not xp or xp == self.last_xpointer then return end
        self.last_xpointer, self.move_seq = xp, (self.move_seq or 0) + 1
        self.checkpoint:moved(self.clock())
        self:_armStall()
        local index = self:_chapterIndex(ui, xp)
        if index and index ~= self.current_index then
            self.current_index = index
            self:_armChapter(ui, index)
        end
    end
    self.schedule(0.1, self.capture_timer)
    return true
end

-- The position right now, also when the last page turn's capture has not run yet. Returns true when
-- that position is in another chapter than the one recorded.
function ReaderPort:_settle()
    local ui = self.ui
    local xp = ui and ui.document and self:_xpointer(ui)
    if not xp or xp == self.last_xpointer then return false end
    self.last_xpointer, self.move_seq = xp, (self.move_seq or 0) + 1
    self.checkpoint:moved(self.clock())
    local index = self:_chapterIndex(ui, xp)
    if index and index ~= self.current_index then
        self.current_index = index
        return true
    end
    return false
end

function ReaderPort:suspend()
    ReaderPort.voidOpens()
    if self.publication and self.ready then
        local crossed = self:_settle()
        -- A chapter entered less than chapter_dwell ago (or just now) is entered again after the wake-up.
        if crossed or self.chapter_timer then self._chapter_pending = self.current_index end
        if self.checkpoint:isDirty() then self:_write("suspend") end
    end
    self:_cancel()
    self.generation = self.generation + 1
    self.suspended = true
end

function ReaderPort:resume()
    if not self.publication then return end
    self.suspended = false
    self.generation = self.generation + 1
    if self.ready then
        if self:_settle() then self._chapter_pending = self.current_index end
        if self._chapter_pending then
            self:_armChapter(self.ui, self._chapter_pending)
            self._chapter_pending = nil
        end
    else
        self:attach(self.ui, self.publication)
    end
end

function ReaderPort:close()
    if self.publication and self.ready then
        self:_settle()
        if self.checkpoint:isDirty() then self:_write("close") end
    end
    self:_cancel()
    self.generation = self.generation + 1
    self.publication, self.ui, self.ready = nil, nil, false
end

-- Another account became current: the open document (if any) belongs to the previous one. Nothing
-- of it is written any more; pending opens and cached lookups are dropped.
function ReaderPort:accountChanged()
    self._deferred_map = nil
    self:_cancel()
    self.generation = self.generation + 1
    self.publication, self.ready, self.context, self.context_book = nil, false, nil, nil
    self._cache, self._cache_n, self._cache_gen, self._cache_store = {}, 0, nil, nil
    pending_open = {}
end

return ReaderPort
