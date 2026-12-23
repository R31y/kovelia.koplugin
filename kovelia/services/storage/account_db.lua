-- AccountDB (ARCHITECTURE 5.1): one SQLite file per account, `guest` for the signed-out partition.
-- Every API page and detail lives here because Novelia injects per-account fields (favored,
-- lastReadChapterId) into them. Also: local progress, the sync outbox and its baselines, the
-- volume-grouping state of each catalog, and search history. The parent process is the only writer.
--
-- Outbox (ARCHITECTURE 6.1): one row per (kind, target) holding the latest intent. A newer intent
-- replaces the payload and takes a higher intent_id; `sent_intent` remembers a request still in flight,
-- so a receipt settles the row only when it answers the current intent, and nothing is sent for a
-- target while an older request is outstanding. `readback` marks a write whose outcome is unknown: the
-- next attempt reads the site first, whatever state the row passes through until then.
local Meta = require("kovelia.domain.novelia_meta")
local Publication = require("kovelia.domain.publication")
local Schema = require("kovelia.services.storage.schema")
local JsonFast = require("kovelia.core.infra.json_fast")
local Config = require("kovelia.core.config")

local AccountDB = {}
AccountDB.__index = AccountDB

AccountDB.VERSION = 1
AccountDB.STATES = {pending = true, in_flight = true, uncertain = true, retry_wait = true, failed = true,
    conflict = true}

AccountDB.STORE_METHODS = {
    integrityCheck = true, accountKey = true,
    getCache = true, putCache = true, visitCachedLists = true, invalidateCache = true, clearCache = true, cacheStats = true,
    getSeen = true, putSeen = true, listSeen = true, resumeCoverage = true, progressOfBooks = true, storedWorkTitles = true, deleteSearchHistory = true,
    fragmentTranslators = true, listArchivedPublications = true, storageSummary = true,
    getTocState = true, putTocState = true,
    getProgress = true, recordProgress = true, listRecentProgress = true,
    enqueueIntent = true, getIntent = true, listOutbox = true, dueIntents = true, markInFlight = true,
    settleIntent = true, dropIntent = true, recoverInFlight = true, nextRetryAt = true, wakeAuthWaits = true,
    getSyncState = true, setBaseline = true, setConflict = true, clearConflict = true, listConflicts = true,
    getSearchHistory = true, addSearchHistory = true, clearSearchHistory = true,
    putFragment = true, getFragment = true, fragmentStats = true, fragmentPathUsed = true, deleteFragments = true,
    deleteFragment = true, allFragments = true, allPublications = true,
    commitPublication = true, findPublicationByPath = true, getPublication = true, listPublications = true,
    touchPublication = true, archivePublication = true, restoreArchivedPublication = true, removePublication = true, prefetchPublications = true,
    demotePrefetch = true, filePathUsed = true,
    saveJob = true, getJob = true, listJobs = true, deleteJob = true,
}

-- Publication-changing methods: SqlStore bumps publicationGen() after each successful call, which
-- invalidates ReaderPort's path cache.
AccountDB.GENERATION_METHODS = {commitPublication = true, archivePublication = true, restoreArchivedPublication = true, removePublication = true}

local SQL = Schema.OWNER_SQL .. [[
CREATE TABLE page_cache (
    cache_key  TEXT PRIMARY KEY,
    kind       TEXT NOT NULL,
    book_key   TEXT,
    value      TEXT NOT NULL,
    fetched_at INTEGER NOT NULL
);
CREATE INDEX page_cache_kind ON page_cache(kind);
CREATE INDEX page_cache_book ON page_cache(book_key);
CREATE TABLE toc_state (
    book_key   TEXT PRIMARY KEY,
    state      TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE progress (
    book_key    TEXT PRIMARY KEY,
    kind        TEXT NOT NULL,
    provider_id TEXT,
    novel_id    TEXT NOT NULL,
    title       TEXT,
    chapter_id  TEXT,
    position    TEXT,
    updated_at  INTEGER NOT NULL,
    local_seq   INTEGER NOT NULL
);
CREATE INDEX progress_recent ON progress(updated_at);
CREATE TABLE sync_outbox (
    kind        TEXT NOT NULL,
    target      TEXT NOT NULL,
    account_key TEXT NOT NULL,
    intent_id   INTEGER NOT NULL,
    payload     TEXT NOT NULL,
    state       TEXT NOT NULL,
    attempts    INTEGER NOT NULL DEFAULT 0,
    retry_at    INTEGER,
    sent_intent INTEGER,
    readback    INTEGER NOT NULL DEFAULT 0,
    last_error  TEXT,
    created_at  INTEGER NOT NULL,
    updated_at  INTEGER NOT NULL,
    PRIMARY KEY (kind, target)
);
CREATE TABLE sync_state (
    book_key               TEXT PRIMARY KEY,
    baseline_chapter       TEXT,
    conflict_site_chapter  TEXT,
    conflict_local_chapter TEXT,
    conflict_at            INTEGER,
    updated_at             INTEGER NOT NULL
);
CREATE TABLE counters (
    name  TEXT PRIMARY KEY,
    value INTEGER NOT NULL
);
CREATE TABLE follow_seen (
    book_key   TEXT PRIMARY KEY,
    seen_total INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE fragments (
    book_key         TEXT NOT NULL,
    chapter_id       TEXT NOT NULL,
    profile_key      TEXT NOT NULL,
    content_revision TEXT NOT NULL,
    path             TEXT NOT NULL,
    bytes            INTEGER NOT NULL,
    title            TEXT,
    assets           TEXT NOT NULL,
    translators      TEXT,
    complete         INTEGER NOT NULL,
    fetched_at       INTEGER NOT NULL,
    PRIMARY KEY (book_key, chapter_id, profile_key)
);
CREATE INDEX fragments_path ON fragments(path);
CREATE TABLE publications (
    pub_id      TEXT PRIMARY KEY,
    book_key    TEXT NOT NULL,
    kind        TEXT NOT NULL,
    family_key  TEXT NOT NULL,
    profile_key TEXT NOT NULL,
    revision    TEXT NOT NULL,
    path        TEXT NOT NULL UNIQUE,
    format      TEXT NOT NULL,
    bytes       INTEGER NOT NULL,
    title       TEXT,
    work_title  TEXT,
    chapters    TEXT NOT NULL,
    pinned      INTEGER NOT NULL,
    archived    INTEGER NOT NULL DEFAULT 0,
    created_at  INTEGER NOT NULL,
    accessed_at INTEGER NOT NULL,
    seq         INTEGER NOT NULL
);
CREATE INDEX publications_book ON publications(book_key, profile_key);
CREATE INDEX publications_family ON publications(book_key, kind, family_key, profile_key);
CREATE TABLE download_jobs (
    job_id     TEXT PRIMARY KEY,
    book_key   TEXT NOT NULL,
    spec       TEXT NOT NULL,
    state      TEXT NOT NULL,
    progress   TEXT NOT NULL,
    error      TEXT,
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE search_history (
    kind    TEXT NOT NULL,
    query   TEXT NOT NULL,
    used_at INTEGER NOT NULL,
    PRIMARY KEY (kind, query)
);
]]

-- opts: account_key (required), clock, and Db.open options.
function AccountDB.open(path, opts)
    assert(type(opts.account_key) == "string" and #opts.account_key > 0, "AccountDB needs the account key")
    local db, err = Schema.open(path, {app_id = Config.db_account_app_id, version = AccountDB.VERSION, sql = SQL,
        owner = opts.account_key}, opts)
    if not db then return nil, err end
    return setmetatable({db = db, account_key = opts.account_key, clock = opts.clock or os.time}, AccountDB)
end

function AccountDB:close()
    if self.db then self.db:close(); self.db = nil end
end

function AccountDB:integrityCheck() return self.db:integrityCheck() end
function AccountDB:accountKey() return self.account_key end

local function encode(value)
    local s, e = JsonFast.encode(value)
    if not s then error(e, 0) end
    return s
end

local function decode(s)
    if s == nil then return nil end
    return (JsonFast.decode(s))
end

-- Cache ----------------------------------------------------------------------------------------

function AccountDB:getCache(cache_key)
    local row, e = self.db:queryOne("SELECT value, fetched_at, kind, book_key FROM page_cache WHERE cache_key = ?;",
        {cache_key})
    if e then return nil, e end
    if not row then return nil end
    return {value = decode(row[1]), fetched_at = row[2], kind = row[3], book_key = row[4]}
end

-- Decode one list at a time so a cold reader does not retain the entire page cache.
function AccountDB:visitCachedLists(visit)
    local rows, err = self.db:queryAll([[SELECT value, kind FROM page_cache
        WHERE kind IN ('list', 'rank', 'history', 'favorites');]], {}, function(row)
        local page = decode(row[1])
        if page then visit(page, row[2]) end
    end)
    return rows ~= nil, err
end

function AccountDB:putCache(cache_key, kind, book_key, value, fetched_at)
    return self.db:run([[INSERT INTO page_cache(cache_key, kind, book_key, value, fetched_at) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(cache_key) DO UPDATE SET kind = excluded.kind, book_key = excluded.book_key,
        value = excluded.value, fetched_at = excluded.fetched_at;]],
        cache_key, kind, book_key, encode(value), fetched_at or self.clock())
end

local function invalidate(db, spec)
    for _, kind in ipairs(spec.kinds or {}) do
        local ok, e = db:run("DELETE FROM page_cache WHERE kind = ?;", kind)
        if not ok then return nil, e end
    end
    if spec.book_key then
        local ok, e = db:run("DELETE FROM page_cache WHERE book_key = ?;", spec.book_key)
        if not ok then return nil, e end
    end
    for _, key in ipairs(spec.keys or {}) do
        local ok, e = db:run("DELETE FROM page_cache WHERE cache_key = ?;", key)
        if not ok then return nil, e end
    end
    return true
end

-- spec: {kinds = {...}, book_key = ..., keys = {...}}
function AccountDB:invalidateCache(spec)
    return self.db:transaction(function(d) return invalidate(d, spec or {}) end)
end

function AccountDB:clearCache()
    return self.db:run("DELETE FROM page_cache;")
end

function AccountDB:cacheStats()
    local row, e = self.db:queryOne("SELECT COUNT(*), COALESCE(SUM(LENGTH(value)), 0) FROM page_cache;", {})
    if e then return nil, e end
    return {entries = row[1], bytes = row[2]}
end

-- Volume grouping state (ARCHITECTURE 4.3): kept apart from the cache and never expires with it.

function AccountDB:getTocState(book_key)
    local row, e = self.db:queryOne("SELECT state FROM toc_state WHERE book_key = ?;", {book_key})
    if e then return nil, e end
    return row and decode(row[1]) or nil
end

function AccountDB:putTocState(book_key, state)
    return self.db:run([[INSERT INTO toc_state(book_key, state, updated_at) VALUES (?, ?, ?)
        ON CONFLICT(book_key) DO UPDATE SET state = excluded.state, updated_at = excluded.updated_at;]],
        book_key, encode(state), self.clock())
end

function AccountDB:getSeen(book_key)
    local row, e = self.db:queryOne("SELECT seen_total FROM follow_seen WHERE book_key = ?;", {book_key})
    return row and row[1], e
end

function AccountDB:putSeen(book_key, seen_total, now, offline)
    return self.db:run([[INSERT INTO follow_seen(book_key, seen_total, updated_at) VALUES (?, ?, ?)
        ON CONFLICT(book_key) DO UPDATE SET seen_total = excluded.seen_total, updated_at = excluded.updated_at
        WHERE ? = 0 OR excluded.seen_total >= follow_seen.seen_total;]],
        book_key, seen_total, now or self.clock(), offline and 1 or 0)
end

-- Version 1 stores chapter membership as JSON in publications. Read it in bulk; only activation
-- checks the file. An exact checkpoint (including an archive) overrides any earlier fallback.
-- Return the actual profile key so the lead card describes the same edition that opens.
function AccountDB:resumeCoverage(targets)
    local rows, e = self.db:queryAll([[SELECT p.book_key, p.pub_id, p.revision, p.profile_key, p.archived,
        p.kind, p.family_key, p.chapters FROM publications p JOIN progress USING(book_key);]], {})
    if not rows then return nil, e end
    local covered = {}
    for _, row in ipairs(rows) do
        local key = row[1]
        local target = targets[key]
        if target then
            local pos = target.position or {}
            local exact = row[2] == pos.pub_id and (not pos.revision or row[3] == pos.revision)
            if exact or not covered[key] and row[4] == target.profile_key and row[5] == 0 then
                if row[6] == "wenku" then
                    if row[7] == target.id then covered[key] = row[4] end
                else
                    for _, chapter in ipairs(decode(row[8]) or {}) do
                        if chapter.chapter_id == target.id then covered[key] = row[4]; break end
                    end
                end
            end
        end
    end
    return covered
end

function AccountDB:listSeen()
    local rows, e = self.db:queryAll("SELECT book_key, seen_total FROM follow_seen;", {})
    if not rows then return nil, e end
    local out = {}
    for _, row in ipairs(rows) do out[row[1]] = row[2] end
    return out
end

-- Progress -------------------------------------------------------------------------------------

local function progress_row(row)
    if not row then return nil end
    return {book_key = row[1], kind = row[2], provider_id = row[3], novel_id = row[4], title = row[5],
        chapter_id = row[6], position = decode(row[7]), updated_at = row[8], local_seq = row[9]}
end

local PROGRESS_COLS = "book_key, kind, provider_id, novel_id, title, chapter_id, position, updated_at, local_seq"

function AccountDB:getProgress(book_key)
    local row, e = self.db:queryOne("SELECT " .. PROGRESS_COLS .. " FROM progress WHERE book_key = ?;", {book_key})
    if e then return nil, e end
    return progress_row(row)
end

function AccountDB:progressOfBooks(book_keys)
    local out = {}
    -- Stay below the legacy SQLite host parameter limit even for a large library.
    for start = 1, #book_keys, 900 do
        local args = {unpack(book_keys, start, math.min(start + 899, #book_keys))}
        local rows, e = self.db:queryAll("SELECT " .. PROGRESS_COLS .. " FROM progress WHERE book_key IN (?"
            .. string.rep(",?", #args - 1) .. ");", args)
        if not rows then return nil, e end
        for _, row in ipairs(rows) do out[row[1]] = progress_row(row) end
    end
    return out
end

-- Fallback names for outbox entries without a cached detail or progress. Prefer job metadata,
-- then active publications, then protected archives. Do not load chapter manifests.
function AccountDB:storedWorkTitles(keys)
    local names = {}
    for start = 1, #keys, 900 do
        local args = {unpack(keys, start, math.min(start + 899, #keys))}
        local filter = " WHERE book_key IN (?" .. string.rep(",?", #args - 1) .. ")"
        local jobs, e = self.db:queryAll("SELECT book_key, spec FROM download_jobs" .. filter .. " ORDER BY updated_at DESC;", args)
        if not jobs then return nil, e end
        for _, row in ipairs(jobs) do
            local spec = decode(row[2])
            names[row[1]] = names[row[1]] or spec and spec.meta and Meta.workName(spec.meta)
        end
        local pubs, pe = self.db:queryAll("SELECT book_key, work_title FROM publications" .. filter
            .. " AND work_title IS NOT NULL ORDER BY archived, seq DESC;", args)
        if not pubs then return nil, pe end
        for _, row in ipairs(pubs) do names[row[1]] = names[row[1]] or Meta.realTitle(row[2]) end
    end
    return names
end

function AccountDB:listRecentProgress(limit)
    local rows, e = self.db:queryAll("SELECT " .. PROGRESS_COLS .. " FROM progress ORDER BY updated_at DESC, local_seq DESC LIMIT ?;",
        {limit or 50})
    if e then return nil, e end
    local out = {}
    for i, row in ipairs(rows) do out[i] = progress_row(row) end
    return out
end

local function next_intent_id(d)
    local ok, e = d:run([[INSERT INTO counters(name, value) VALUES ('intent', 1)
        ON CONFLICT(name) DO UPDATE SET value = value + 1;]])
    if not ok then return nil, e end
    local row, re = d:queryOne("SELECT value FROM counters WHERE name = 'intent';", {})
    if re then return nil, re end
    return row[1]
end

local function enqueue(self, d, kind, target, payload)
    local id, e = next_intent_id(d)
    if not id then return nil, e end
    local now = self.clock()
    local ok, we = d:run([[INSERT INTO sync_outbox(kind, target, account_key, intent_id, payload, state, attempts,
            retry_at, sent_intent, last_error, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, 'pending', 0, NULL, NULL, NULL, ?, ?)
        ON CONFLICT(kind, target) DO UPDATE SET intent_id = excluded.intent_id, payload = excluded.payload,
            state = 'pending', attempts = 0, retry_at = NULL, readback = 0, last_error = NULL,
            updated_at = excluded.updated_at;]],
        kind, target, self.account_key, id, encode(payload), now, now)
    if not ok then return nil, we end
    return id
end

-- One transaction: the local position and, when given, the website intent it implies.
-- progress: {book_key, kind, provider_id, novel_id, title, chapter_id, position}
-- intent: payload of a `progress` intent, or nil when this reading produces none.
function AccountDB:recordProgress(progress, intent)
    return self.db:transaction(function(d)
        local now = self.clock()
        local ok, e = d:run([[INSERT INTO progress(book_key, kind, provider_id, novel_id, title, chapter_id, position,
                updated_at, local_seq) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1)
            ON CONFLICT(book_key) DO UPDATE SET title = COALESCE(excluded.title, progress.title),
                chapter_id = excluded.chapter_id, position = excluded.position, updated_at = excluded.updated_at,
                local_seq = progress.local_seq + 1;]],
            progress.book_key, progress.kind, progress.provider_id, progress.novel_id, Meta.realTitle(progress.title),
            progress.chapter_id, progress.position and encode(progress.position) or nil, now)
        if not ok then return nil, e end
        -- The publication being read is the most recently used one (prefetch LRU), in the same transaction.
        local pub_id = type(progress.position) == "table" and progress.position.pub_id
        if type(pub_id) == "string" then
            ok, e = d:run("UPDATE publications SET accessed_at = ? WHERE pub_id = ?;", now, pub_id)
            if not ok then return nil, e end
        end
        local intent_id
        if intent then
            intent_id, e = enqueue(self, d, "progress", progress.book_key, intent)
            if not intent_id then return nil, e end
        end
        return {intent_id = intent_id}
    end)
end

-- Outbox ---------------------------------------------------------------------------------------

local OUTBOX_COLS = "kind, target, account_key, intent_id, payload, state, attempts, retry_at, sent_intent, last_error, created_at, updated_at, readback"

local function intent_row(row)
    if not row then return nil end
    return {kind = row[1], target = row[2], account_key = row[3], intent_id = row[4], payload = decode(row[5]),
        state = row[6], attempts = row[7], retry_at = row[8], sent_intent = row[9], last_error = row[10],
        created_at = row[11], updated_at = row[12], readback = row[13] == 1}
end

local function intent_rows(rows)
    local out = {}
    for i, row in ipairs(rows) do out[i] = intent_row(row) end
    return out
end

function AccountDB:enqueueIntent(kind, target, payload)
    return self.db:transaction(function(d) return enqueue(self, d, kind, target, payload) end)
end

function AccountDB:getIntent(kind, target)
    local row, e = self.db:queryOne("SELECT " .. OUTBOX_COLS .. " FROM sync_outbox WHERE kind = ? AND target = ?;",
        {kind, target})
    if e then return nil, e end
    return intent_row(row)
end

function AccountDB:listOutbox()
    local rows, e = self.db:queryAll("SELECT " .. OUTBOX_COLS .. " FROM sync_outbox ORDER BY intent_id;", {})
    if e then return nil, e end
    return intent_rows(rows)
end

-- Intents that may be sent now: pending or uncertain, or retry_wait whose time has come; never one
-- whose target still has a request in flight.
function AccountDB:dueIntents(now)
    local rows, e = self.db:queryAll("SELECT " .. OUTBOX_COLS .. [[ FROM sync_outbox
        WHERE sent_intent IS NULL AND account_key = ?
          AND (state IN ('pending', 'uncertain') OR (state = 'retry_wait' AND retry_at <= ?))
        ORDER BY intent_id;]], {self.account_key, now or self.clock()})
    if e then return nil, e end
    return intent_rows(rows)
end

-- Returns true only when (kind, target) still holds intent_id and nothing is in flight for it.
function AccountDB:markInFlight(kind, target, intent_id)
    return self.db:transaction(function(d)
        local row, re = d:queryOne("SELECT intent_id, sent_intent, account_key FROM sync_outbox WHERE kind = ? AND target = ?;",
            {kind, target})
        if re then return nil, re end
        if not row or row[1] ~= intent_id or row[2] ~= nil or row[3] ~= self.account_key then return false end
        local ok, e = d:run([[UPDATE sync_outbox SET state = 'in_flight', sent_intent = intent_id,
                attempts = attempts + 1, updated_at = ? WHERE kind = ? AND target = ?;]], self.clock(), kind, target)
        if not ok then return nil, e end
        return true
    end)
end

local function apply_side_effects(self, d, side)
    if not side then return true end
    if side.baseline then
        local ok, e = d:run([[INSERT INTO sync_state(book_key, baseline_chapter, updated_at) VALUES (?, ?, ?)
            ON CONFLICT(book_key) DO UPDATE SET baseline_chapter = excluded.baseline_chapter,
                conflict_site_chapter = NULL, conflict_local_chapter = NULL, conflict_at = NULL,
                updated_at = excluded.updated_at;]], side.baseline.book_key, side.baseline.chapter, self.clock())
        if not ok then return nil, e end
    end
    if side.conflict then
        local c = side.conflict
        local ok, e = d:run([[INSERT INTO sync_state(book_key, conflict_site_chapter, conflict_local_chapter, conflict_at,
                updated_at) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(book_key) DO UPDATE SET conflict_site_chapter = excluded.conflict_site_chapter,
                conflict_local_chapter = excluded.conflict_local_chapter, conflict_at = excluded.conflict_at,
                updated_at = excluded.updated_at;]], c.book_key, c.site_chapter, c.local_chapter, self.clock(), self.clock())
        if not ok then return nil, e end
    end
    if side.invalidate then
        local ok, e = invalidate(d, side.invalidate)
        if not ok then return nil, e end
    end
    return true
end

-- Settles the receipt of a request for intent_id. The in-flight marker is cleared when it belongs to
-- this request; the state changes only if intent_id is still the row's current intent, so an old
-- receipt never settles a newer intent. outcome: {state = done|paused_skip|retry_wait|uncertain|
-- failed|conflict|pending, retry_at, error, readback}; done and paused_skip delete the row. side:
-- effects committed in the same transaction when the outcome applies ({baseline}, {conflict},
-- {invalidate}); side.always holds effects that hold even for a stale receipt (a confirmed write
-- changed the site whichever intent is current). Returns "applied" or "stale".
function AccountDB:settleIntent(kind, target, intent_id, outcome, side)
    return self.db:transaction(function(d)
        local ok, e = d:run([[UPDATE sync_outbox SET sent_intent = NULL
            WHERE kind = ? AND target = ? AND sent_intent = ?;]], kind, target, intent_id)
        if not ok then return nil, e end
        local row, re = d:queryOne("SELECT intent_id, account_key FROM sync_outbox WHERE kind = ? AND target = ?;",
            {kind, target})
        if re then return nil, re end
        if not row or row[1] ~= intent_id or row[2] ~= self.account_key then
            if side and side.always then
                local ok_a, ea = apply_side_effects(self, d, side.always)
                if not ok_a then return nil, ea end
            end
            return "stale"
        end
        if outcome.state == "done" or outcome.state == "paused_skip" then
            ok, e = d:run("DELETE FROM sync_outbox WHERE kind = ? AND target = ? AND intent_id = ?;", kind, target, intent_id)
        else
            assert(AccountDB.STATES[outcome.state], "unknown outbox state " .. tostring(outcome.state))
            ok, e = d:run([[UPDATE sync_outbox SET state = ?, retry_at = ?, last_error = ?, updated_at = ?,
                    readback = MAX(readback, ?)
                WHERE kind = ? AND target = ? AND intent_id = ?;]], outcome.state, outcome.retry_at,
                outcome.error and encode(outcome.error) or nil, self.clock(), outcome.readback and 1 or 0,
                kind, target, intent_id)
        end
        if not ok then return nil, e end
        local se_ok, se = apply_side_effects(self, d, side)
        if not se_ok then return nil, se end
        if side and side.always then
            se_ok, se = apply_side_effects(self, d, side.always)
            if not se_ok then return nil, se end
        end
        return "applied"
    end)
end

-- Removes the row only if it still holds intent_id (nil: whatever it holds).
function AccountDB:dropIntent(kind, target, intent_id)
    if intent_id then
        return self.db:run("DELETE FROM sync_outbox WHERE kind = ? AND target = ? AND intent_id = ?;", kind, target, intent_id)
    end
    return self.db:run("DELETE FROM sync_outbox WHERE kind = ? AND target = ?;", kind, target)
end

-- At startup nothing can still be in flight: an interrupted request's outcome is unknown.
function AccountDB:recoverInFlight()
    return self.db:transaction(function(d)
        local ok, e = d:run([[UPDATE sync_outbox SET state = 'uncertain', readback = 1, updated_at = ?
            WHERE state = 'in_flight';]], self.clock())
        if not ok then return nil, e end
        return d:run("UPDATE sync_outbox SET sent_intent = NULL WHERE sent_intent IS NOT NULL;")
    end)
end

-- After a new sign-in, intents that waited for one (401 with a failed renewal) are due at once.
function AccountDB:wakeAuthWaits()
    return self.db:run([[UPDATE sync_outbox SET retry_at = ? WHERE state = 'retry_wait'
        AND json_extract(last_error, '$.code') = 'AUTH_REQUIRED';]], self.clock())
end

function AccountDB:nextRetryAt()
    local row, e = self.db:queryOne([[SELECT MIN(retry_at) FROM sync_outbox
        WHERE state = 'retry_wait' AND sent_intent IS NULL AND account_key = ?;]], {self.account_key})
    if e then return nil, e end
    return row and row[1] or nil
end

-- Sync state -----------------------------------------------------------------------------------

local function sync_row(row)
    if not row then return nil end
    return {book_key = row[1], baseline_chapter = row[2], conflict = row[3] and {site_chapter = row[3],
        local_chapter = row[4], at = row[5]} or nil}
end

function AccountDB:getSyncState(book_key)
    local row, e = self.db:queryOne([[SELECT book_key, baseline_chapter, conflict_site_chapter, conflict_local_chapter,
        conflict_at FROM sync_state WHERE book_key = ?;]], {book_key})
    if e then return nil, e end
    return sync_row(row)
end

-- Setting the baseline resolves any conflict on the work.
function AccountDB:setBaseline(book_key, chapter, drop_progress)
    return self.db:transaction(function(d)
        if drop_progress then
            local ok, e = self:dropIntent("progress", book_key)
            if not ok then return nil, e end
        end
        return apply_side_effects(self, d, {baseline = {book_key = book_key, chapter = chapter}})
    end)
end

function AccountDB:setConflict(book_key, site_chapter, local_chapter)
    return self.db:transaction(function(d)
        return apply_side_effects(self, d, {conflict = {book_key = book_key, site_chapter = site_chapter,
            local_chapter = local_chapter}})
    end)
end

function AccountDB:clearConflict(book_key)
    return self.db:run([[UPDATE sync_state SET conflict_site_chapter = NULL, conflict_local_chapter = NULL,
        conflict_at = NULL, updated_at = ? WHERE book_key = ?;]], self.clock(), book_key)
end

function AccountDB:listConflicts()
    local rows, e = self.db:queryAll([[SELECT book_key, baseline_chapter, conflict_site_chapter, conflict_local_chapter,
        conflict_at FROM sync_state WHERE conflict_site_chapter IS NOT NULL ORDER BY conflict_at;]], {})
    if e then return nil, e end
    local out = {}
    for i, row in ipairs(rows) do out[i] = sync_row(row) end
    return out
end

-- Chapter fragments (ARCHITECTURE 4.3): one rendered chapter per effective profile, the building block
-- of every web-novel publication. Files are content-addressed, so equal text is stored once.

function AccountDB:putFragment(f)
    return self.db:run([[INSERT INTO fragments(book_key, chapter_id, profile_key, content_revision, path, bytes, title,
            assets, complete, fetched_at, translators) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(book_key, chapter_id, profile_key) DO UPDATE SET content_revision = excluded.content_revision,
            path = excluded.path, bytes = excluded.bytes, title = excluded.title, assets = excluded.assets,
            complete = excluded.complete, fetched_at = excluded.fetched_at, translators = excluded.translators;]],
        f.book_key, f.chapter_id, f.profile_key, f.content_revision, f.path, f.bytes, f.title, encode(f.assets or {}),
        f.complete and 1 or 0, f.fetched_at or self.clock(),
        f.translators and (#f.translators == 0 and "[]" or encode(f.translators)))
end

local FRAGMENT_COLS = "book_key, chapter_id, profile_key, content_revision, path, bytes, title, assets, complete, fetched_at, translators"
local function fragment_row(row)
    if not row then return nil end
    return {book_key = row[1], chapter_id = row[2], profile_key = row[3], content_revision = row[4], path = row[5],
        bytes = row[6], title = row[7], assets = decode(row[8]) or {}, complete = row[9] == 1, fetched_at = row[10],
        translators = decode(row[11])}
end

function AccountDB:getFragment(book_key, chapter_id, profile_key)
    local row, e = self.db:queryOne("SELECT " .. FRAGMENT_COLS .. " FROM fragments WHERE book_key = ? AND chapter_id = ? AND profile_key = ?;",
        {book_key, chapter_id, profile_key})
    if e then return nil, e end
    return fragment_row(row)
end

-- Chapter ids of a work held for a profile (complete ones only): the catalog's "cached" mark.
function AccountDB:fragmentStats(book_key, profile_key)
    local rows, e = self.db:queryAll("SELECT chapter_id, translators, bytes, assets FROM fragments WHERE book_key = ? AND profile_key = ? AND complete = 1;",
        {book_key, profile_key})
    if e then return nil, e end
    local out = {}
    for _, row in ipairs(rows) do
        out[row[1]] = {translators = decode(row[2]), bytes = row[3], assets = decode(row[4])}
    end
    return out
end

-- Absence means unknown. An empty array means we fetched the original and found no translations.
function AccountDB:fragmentTranslators(book_key)
    local rows, e = self.db:queryAll([[SELECT chapter_id, translators FROM fragments
        WHERE book_key = ? AND translators IS NOT NULL ORDER BY fetched_at DESC;]], {book_key})
    if not rows then return nil, e end
    local out, seen = {}, {}
    for _, row in ipairs(rows) do
        local id = row[1]
        if not out[id] then out[id], seen[id] = {}, {} end
        for _, name in ipairs(decode(row[2])) do
            if not seen[id][name] then
                out[id][#out[id] + 1] = name
                seen[id][name] = true
            end
        end
    end
    return out
end

function AccountDB:fragmentPathUsed(path)
    local row, e = self.db:queryOne("SELECT 1 FROM fragments WHERE path = ? OR assets LIKE ? LIMIT 1;", {path, "%" .. path .. "%"})
    if e then return nil, e end
    return row ~= nil
end

-- Removes fragment rows of a work (all profiles, or one); returns their rows for file cleanup.
function AccountDB:deleteFragments(book_key, profile_key)
    local rows, e = self.db:queryAll("SELECT " .. FRAGMENT_COLS .. " FROM fragments WHERE book_key = ? AND (? IS NULL OR profile_key = ?);",
        {book_key, profile_key, profile_key})
    if e then return nil, e end
    local ok, de = self.db:run("DELETE FROM fragments WHERE book_key = ? AND (? IS NULL OR profile_key = ?);", book_key, profile_key, profile_key)
    if not ok then return nil, de end
    local out = {}
    for i, row in ipairs(rows) do out[i] = fragment_row(row) end
    return out
end

function AccountDB:deleteFragment(book_key, chapter_id, profile_key)
    return self.db:run("DELETE FROM fragments WHERE book_key = ? AND chapter_id = ? AND profile_key = ?;",
        book_key, chapter_id, profile_key)
end

function AccountDB:allFragments()
    local rows, e = self.db:queryAll("SELECT " .. FRAGMENT_COLS .. " FROM fragments;", {})
    if not rows then return nil, e end
    local out = {}
    for i, row in ipairs(rows) do out[i] = fragment_row(row) end
    return out
end

-- Publications -----------------------------------------------------------------------------------

local PUB_COLS = "pub_id, book_key, kind, family_key, profile_key, revision, path, format, bytes, title, chapters, pinned, archived, created_at, accessed_at, work_title"
local function pub_row(row)
    if not row then return nil end
    local chapters = decode(row[11]) or {}
    local index = {}
    for i, c in ipairs(chapters) do index[c.chapter_id] = i end
    return {pub_id = row[1], book_key = row[2], kind = row[3], family_key = row[4], profile_key = row[5], revision = row[6],
        path = row[7], format = row[8], bytes = row[9], title = row[10], chapters = chapters, chapter_index = index,
        pinned = row[12] == 1, archived = row[13] == 1, created_at = row[14], accessed_at = row[15], work_title = row[16]}
end
local function pub_rows(rows)
    local out = {}
    for i, row in ipairs(rows) do out[i] = pub_row(row) end
    return out
end

-- Registers a publication file; a re-commit of the same file only renews it. Older revisions of the
-- family (book, kind, family, profile) beyond the newest `keep` are returned for the caller to delete or,
-- when protected (open, annotated), to archive (ARCHITECTURE 4.2).
function AccountDB:commitPublication(p, keep)
    return self.db:transaction(function(d)
        local now = self.clock()
        -- seq orders commits, re-commits included: second-resolution times and rowids cannot.
        local ok, e = d:run([[INSERT INTO publications(pub_id, book_key, kind, family_key, profile_key, revision, path, format,
                bytes, title, work_title, chapters, pinned, archived, created_at, accessed_at, seq)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, (SELECT COALESCE(MAX(seq), 0) + 1 FROM publications))
            ON CONFLICT(pub_id) DO UPDATE SET pinned = MAX(pinned, excluded.pinned), archived = 0,
                work_title = COALESCE(excluded.work_title, work_title), accessed_at = excluded.accessed_at, created_at = excluded.created_at, seq = excluded.seq;]],
            p.pub_id, p.book_key, p.kind, p.family_key, p.profile_key, p.revision, p.path, p.format, p.bytes, Meta.realTitle(p.title), Meta.realTitle(p.work_title),
            encode(p.chapters or {}), p.pinned and 1 or 0, now, now)
        if not ok then return nil, e end
        local rows, re = d:queryAll("SELECT " .. PUB_COLS .. [[ FROM publications
            WHERE book_key = ? AND kind = ? AND family_key = ? AND profile_key = ? AND archived = 0
            ORDER BY seq DESC;]], {p.book_key, p.kind, p.family_key, p.profile_key})
        if re then return nil, re end
        if #rows <= (keep or 2) then return {stale = {}} end
        return {stale = Publication.staleRevisions(pub_rows(rows), keep or 2)}
    end)
end

function AccountDB:findPublicationByPath(path)
    local row, e = self.db:queryOne("SELECT " .. PUB_COLS .. " FROM publications WHERE path = ?;", {path})
    if e then return nil, e end
    return pub_row(row)
end

function AccountDB:getPublication(pub_id)
    local row, e = self.db:queryOne("SELECT " .. PUB_COLS .. " FROM publications WHERE pub_id = ?;", {pub_id})
    if e then return nil, e end
    return pub_row(row)
end

-- Readable publications of a work, newest first; profile_key nil: every profile.
function AccountDB:listPublications(book_key, profile_key, opts)
    local rows, e = self.db:queryAll("SELECT " .. PUB_COLS .. [[ FROM publications
        WHERE book_key = ? AND (archived = 0 OR ? = 1) AND (? IS NULL OR profile_key = ?) ORDER BY seq DESC;]],
        {book_key, opts and opts.include_archived and 1 or 0, profile_key, profile_key})
    if e then return nil, e end
    return pub_rows(rows)
end

function AccountDB:listArchivedPublications(book_key)
    local rows, e = self.db:queryAll("SELECT " .. PUB_COLS .. [[ FROM publications
        WHERE book_key = ? AND archived = 1 ORDER BY seq DESC;]], {book_key})
    if not rows then return nil, e end
    return pub_rows(rows)
end

-- Every publication, archived ones included (they keep their fragments' content alive).
function AccountDB:allPublications()
    local rows, e = self.db:queryAll("SELECT " .. PUB_COLS .. " FROM publications;", {})
    if not rows then return nil, e end
    return pub_rows(rows)
end

-- Count content-addressed files once, charging shared files to a retained publication before
-- prefetch. file_count counts publication files; fragments/assets contribute only to storage bytes.
function AccountDB:storageSummary()
    local pubs, e = self:allPublications()
    if not pubs then return nil, e end
    local fragments, fe = self:allFragments()
    if not fragments then return nil, fe end
    local summary = {downloaded_bytes = 0, prefetch_bytes = 0, archived_bytes = 0, by_book = {}}
    local fields = {"prefetch_bytes", "archived_bytes", "downloaded_bytes"}
    local function book(key)
        local b = summary.by_book[key]
        if not b then
            b = {downloaded_bytes = 0, prefetch_bytes = 0, archived_bytes = 0, pinned_count = 0, archived_count = 0, file_count = 0}
            summary.by_book[key] = b
        end
        return b
    end
    local function charge(key, tier, bytes)
        local b, field = book(key), fields[tier]
        b[field], summary[field] = b[field] + bytes, summary[field] + bytes
    end
    local owners, files = {}, {}
    for _, pub in ipairs(pubs) do
        local b = book(pub.book_key)
        b.file_count = b.file_count + 1
        if pub.archived then b.archived_count = b.archived_count + 1
        elseif pub.pinned then b.pinned_count = b.pinned_count + 1 end
        local tier = pub.archived and 2 or pub.pinned and 3 or 1
        charge(pub.book_key, tier, pub.bytes)
        for _, c in ipairs(pub.chapters) do
            local k = pub.book_key .. "\0" .. c.chapter_id .. "\0" .. pub.profile_key
            owners[k] = math.max(owners[k] or 1, tier)
        end
    end
    for _, f in ipairs(fragments) do
        local tier = owners[f.book_key .. "\0" .. f.chapter_id .. "\0" .. f.profile_key] or 1
        local function claim(file)
            local owner = files[file.path]
            if not owner or owner.tier < tier then files[file.path] = {key = f.book_key, tier = tier, bytes = file.bytes or 0} end
        end
        claim(f)
        for _, asset in ipairs(f.assets) do claim(asset) end
    end
    for _, file in pairs(files) do charge(file.key, file.tier, file.bytes) end
    return summary
end

function AccountDB:touchPublication(pub_id, pin)
    return self.db:run("UPDATE publications SET accessed_at = ?, pinned = MAX(pinned, ?) WHERE pub_id = ?;",
        self.clock(), pin and 1 or 0, pub_id)
end

function AccountDB:archivePublication(pub_id)
    return self.db:run("UPDATE publications SET archived = 1 WHERE pub_id = ?;", pub_id)
end

function AccountDB:restoreArchivedPublication(p)
    return self.db:run([[INSERT INTO publications(pub_id, book_key, kind, family_key, profile_key, revision, path, format,
            bytes, title, work_title, chapters, pinned, archived, created_at, accessed_at, seq)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, (SELECT COALESCE(MAX(seq), 0) + 1 FROM publications));]],
        p.pub_id, p.book_key, p.kind, p.family_key, p.profile_key, p.revision, p.path, p.format, p.bytes, Meta.realTitle(p.title), Meta.realTitle(p.work_title),
        encode(p.chapters), p.pinned and 1 or 0, p.created_at, p.accessed_at)
end

function AccountDB:removePublication(pub_id)
    return self.db:run("DELETE FROM publications WHERE pub_id = ?;", pub_id)
end

-- Prefetched (unpinned) chapter publications of every work, least recently used first, with their total.
function AccountDB:prefetchPublications()
    local rows, e = self.db:queryAll("SELECT " .. PUB_COLS .. [[ FROM publications
        WHERE pinned = 0 ORDER BY accessed_at ASC, rowid ASC;]], {})
    if e then return nil, e end
    local list, total = pub_rows(rows), 0
    for _, p in ipairs(list) do total = total + p.bytes end
    return list, total
end

-- After a profile change, prefetched files of other profiles are evicted first.
function AccountDB:demotePrefetch(keep_profile_key)
    return self.db:run("UPDATE publications SET accessed_at = 0 WHERE pinned = 0 AND profile_key <> ?;", keep_profile_key)
end

function AccountDB:filePathUsed(path)
    local row, e = self.db:queryOne("SELECT 1 FROM publications WHERE path = ? LIMIT 1;", {path})
    if e then return nil, e end
    return row ~= nil
end

-- Download jobs ----------------------------------------------------------------------------------

local function job_row(row)
    if not row then return nil end
    return {job_id = row[1], book_key = row[2], spec = decode(row[3]), state = row[4], progress = decode(row[5]) or {},
        error = row[6] and decode(row[6]) or nil, created_at = row[7], updated_at = row[8]}
end
local JOB_COLS = "job_id, book_key, spec, state, progress, error, created_at, updated_at"

function AccountDB:saveJob(job)
    local now = self.clock()
    return self.db:run([[INSERT INTO download_jobs(job_id, book_key, spec, state, progress, error, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(job_id) DO UPDATE SET spec = excluded.spec, state = excluded.state,
        progress = excluded.progress, error = excluded.error, updated_at = excluded.updated_at;]],
        job.job_id, job.book_key, encode(job.spec), job.state, encode(job.progress or {}),
        job.error and encode(job.error) or nil, job.created_at or now, now)
end

-- Job records carry the account they belong to (`account`): a handle kept across a switch is told apart
-- from the new account's job of the same id.
function AccountDB:getJob(job_id)
    local row, e = self.db:queryOne("SELECT " .. JOB_COLS .. " FROM download_jobs WHERE job_id = ?;", {job_id})
    if e then return nil, e end
    local job = job_row(row)
    if job then job.account = self.account_key end
    return job
end

function AccountDB:listJobs(book_key)
    local filter = book_key and " WHERE book_key = ?" or ""
    local rows, e = self.db:queryAll("SELECT " .. JOB_COLS .. " FROM download_jobs" .. filter .. " ORDER BY created_at, rowid;", {book_key})
    if e then return nil, e end
    local out = {}
    for i, row in ipairs(rows) do
        out[i] = job_row(row)
        out[i].account = self.account_key
    end
    return out
end

function AccountDB:deleteJob(job_id)
    return self.db:run("DELETE FROM download_jobs WHERE job_id = ?;", job_id)
end

-- Search history -------------------------------------------------------------------------------

function AccountDB:getSearchHistory(kind, limit)
    local rows, e = self.db:queryAll("SELECT query FROM search_history WHERE kind = ? ORDER BY used_at DESC LIMIT ?;",
        {kind, limit or 20})
    if e then return nil, e end
    local out = {}
    for i, row in ipairs(rows) do out[i] = row[1] end
    return out
end

function AccountDB:addSearchHistory(kind, query, keep)
    return self.db:transaction(function(d)
        local ok, e = d:run([[INSERT INTO search_history(kind, query, used_at) VALUES (?, ?, ?)
            ON CONFLICT(kind, query) DO UPDATE SET used_at = excluded.used_at;]], kind, query, self.clock())
        if not ok then return nil, e end
        return d:run([[DELETE FROM search_history WHERE kind = ? AND query NOT IN
            (SELECT query FROM search_history WHERE kind = ? ORDER BY used_at DESC LIMIT ?);]], kind, kind, keep or 20)
    end)
end

function AccountDB:deleteSearchHistory(kind, query)
    return self.db:run("DELETE FROM search_history WHERE kind = ? AND query = ?;", kind, query)
end

function AccountDB:clearSearchHistory(kind)
    return self.db:run("DELETE FROM search_history WHERE kind = ?;", kind)
end

return AccountDB
