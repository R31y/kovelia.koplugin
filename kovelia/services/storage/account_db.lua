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
    getCache = true, putCache = true, invalidateCache = true, clearCache = true, cacheStats = true,
    getTocState = true, putTocState = true,
    getProgress = true, recordProgress = true, listRecentProgress = true,
    enqueueIntent = true, getIntent = true, listOutbox = true, dueIntents = true, markInFlight = true,
    settleIntent = true, dropIntent = true, recoverInFlight = true, nextRetryAt = true, wakeAuthWaits = true,
    getSyncState = true, setBaseline = true, setConflict = true, clearConflict = true, listConflicts = true,
    getSearchHistory = true, addSearchHistory = true, clearSearchHistory = true,
}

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
            progress.book_key, progress.kind, progress.provider_id, progress.novel_id, progress.title,
            progress.chapter_id, progress.position and encode(progress.position) or nil, now)
        if not ok then return nil, e end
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
function AccountDB:setBaseline(book_key, chapter)
    return self.db:transaction(function(d) return apply_side_effects(self, d, {baseline = {book_key = book_key, chapter = chapter}}) end)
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

function AccountDB:clearSearchHistory(kind)
    return self.db:run("DELETE FROM search_history WHERE kind = ?;", kind)
end

return AccountDB
