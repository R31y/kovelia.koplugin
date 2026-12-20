-- GlobalDB (ARCHITECTURE 5.1): data that carries no account information: preferences and image
-- blocks (BB8+ZSTD) of covers (variant "grid") and rendered title pages (variant "title"), one 32 MiB
-- least-recently-used budget for both. Never API responses or credentials.
-- Image-block methods follow ESJReader v2 infra/global_db.lua (e42622f).
local Schema = require("kovelia.services.storage.schema")
local JsonFast = require("kovelia.core.infra.json_fast")
local Config = require("kovelia.core.config")
local Db = require("kovelia.core.infra.db")

local GlobalDB = {}
GlobalDB.__index = GlobalDB

GlobalDB.VERSION = 1
GlobalDB.STORE_METHODS = {integrityCheck = true, getPref = true, setPref = true, setPrefs = true,
    putCoverBlob = true, getCoverBlob = true, listCoverKeys = true, touchCoverBlobs = true, deleteCoverBlob = true,
    clearCoverBlobs = true, evictCoversToBudget = true, coverStats = true}

local SQL = Schema.OWNER_SQL .. [[
CREATE TABLE preferences (
    key        TEXT PRIMARY KEY,
    value      TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE TABLE cover_blobs (
    cover_key     TEXT NOT NULL,
    variant       TEXT NOT NULL,
    w             INTEGER NOT NULL,
    h             INTEGER NOT NULL,
    bb_type       INTEGER NOT NULL,
    stride        INTEGER NOT NULL,
    decoded_bytes INTEGER NOT NULL,
    zstd_bytes    INTEGER NOT NULL,
    codec_version INTEGER NOT NULL DEFAULT 1,
    last_used_at  INTEGER NOT NULL,
    blob          BLOB NOT NULL,
    PRIMARY KEY (cover_key, variant)
);
CREATE INDEX cover_blobs_lru ON cover_blobs(last_used_at);
]]

function GlobalDB.open(path, opts)
    opts = opts or {}
    local db, err = Schema.open(path, {app_id = Config.db_global_app_id, version = GlobalDB.VERSION, sql = SQL}, opts)
    if not db then return nil, err end
    return setmetatable({db = db, clock = opts.clock or os.time}, GlobalDB)
end

function GlobalDB:close()
    if self.db then self.db:close(); self.db = nil end
end

function GlobalDB:integrityCheck() return self.db:integrityCheck() end

function GlobalDB:getPref(key, default)
    local row, e = self.db:queryOne("SELECT value FROM preferences WHERE key = ?;", {key})
    if e then return nil, e end
    if not row then return default end
    local boxed = JsonFast.decode(row[1])
    if type(boxed) ~= "table" or boxed[1] == nil then return default end
    return boxed[1]
end

function GlobalDB:setPref(key, value)
    if value == nil then return self.db:run("DELETE FROM preferences WHERE key = ?;", key) end
    local encoded, e = JsonFast.encode({value})
    if not encoded then return nil, e end
    -- Stored as a one-element array so scalars and false round-trip through the JSON codec.
    return self.db:run([[INSERT INTO preferences(key, value, updated_at) VALUES (?, ?, ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at;]],
        key, encoded, self.clock())
end

function GlobalDB:setPrefs(map)
    return self.db:transaction(function()
        for key, value in pairs(map) do
            local ok, e = self:setPref(key, value)
            if not ok then return nil, e end
        end
        return true
    end)
end

-- Image blocks ---------------------------------------------------------------------------------

local function invalid(message) return nil, {code = "INVALID_META", message = message, retryable = false} end

-- meta: cover_key, variant, w, h, bb_type, stride, decoded_bytes, codec_version, last_used_at.
-- zstd_bytes is taken from the bound payload, never from the caller.
function GlobalDB:putCoverBlob(meta, bytes)
    if type(meta) ~= "table" or type(meta.cover_key) ~= "string" or #meta.cover_key == 0
        or type(meta.w) ~= "number" or type(meta.h) ~= "number" or type(meta.bb_type) ~= "number"
        or type(meta.stride) ~= "number" or type(meta.decoded_bytes) ~= "number" then
        return invalid("图像缓存元数据不完整")
    end
    if type(bytes) ~= "string" or #bytes == 0 then return invalid("图像压缩数据为空") end
    local blob, be = Db.makeBlob(bytes)
    if not blob then return nil, be end
    return self.db:run([[INSERT OR REPLACE INTO cover_blobs(cover_key, variant, w, h, bb_type, stride, decoded_bytes,
            zstd_bytes, codec_version, last_used_at, blob) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);]],
        meta.cover_key, meta.variant or "grid", math.floor(meta.w), math.floor(meta.h), math.floor(meta.bb_type),
        math.floor(meta.stride), math.floor(meta.decoded_bytes), #bytes, math.floor(meta.codec_version or 1),
        math.floor(meta.last_used_at or self.clock()), blob)
end

-- {w, h, bb_type, stride, decoded_bytes, zstd_bytes, bytes} or nil when absent.
function GlobalDB:getCoverBlob(cover_key, variant)
    return self.db:queryOne([[SELECT w, h, bb_type, stride, decoded_bytes, zstd_bytes, codec_version, last_used_at, blob
        FROM cover_blobs WHERE cover_key = ? AND variant = ?;]], {cover_key, variant or "grid"}, function(row)
        return {cover_key = cover_key, variant = variant or "grid", w = Db.toNumber(row[1]), h = Db.toNumber(row[2]),
            bb_type = Db.toNumber(row[3]), stride = Db.toNumber(row[4]), decoded_bytes = Db.toNumber(row[5]),
            zstd_bytes = Db.toNumber(row[6]), codec_version = Db.toNumber(row[7]), last_used_at = Db.toNumber(row[8]),
            bytes = Db.copyBlobToString(row[9])}
    end)
end

-- Set of stored keys of a variant (a few KB even for a large library).
function GlobalDB:listCoverKeys(variant)
    local rows, e = self.db:queryAll("SELECT cover_key FROM cover_blobs WHERE variant = ?;", {variant or "grid"})
    if not rows then return nil, e end
    local out = {}
    for i = 1, #rows do out[rows[i][1]] = true end
    return out
end

-- Recent use of several blocks in one transaction (before an eviction, never per page turn).
-- keys: {[key] = variant}.
function GlobalDB:touchCoverBlobs(keys, at)
    at = math.floor(at or self.clock())
    return self.db:transaction(function(d)
        for key, variant in pairs(keys or {}) do
            local ok, e = d:run("UPDATE cover_blobs SET last_used_at = ? WHERE cover_key = ? AND variant = ?;", at, key, variant)
            if not ok then return nil, e end
        end
        return true
    end)
end

function GlobalDB:deleteCoverBlob(cover_key, variant)
    return self.db:run("DELETE FROM cover_blobs WHERE cover_key = ? AND variant = ?;", cover_key, variant or "grid")
end

function GlobalDB:clearCoverBlobs(variant)
    if variant then return self.db:run("DELETE FROM cover_blobs WHERE variant = ?;", variant) end
    return self.db:run("DELETE FROM cover_blobs;")
end

-- Least recently used blocks go until the total fits; pinned: {[key] = true}. Returns the count and
-- the removed {[key] = variant}.
function GlobalDB:evictCoversToBudget(max_bytes, pinned)
    pinned = pinned or {}
    local row, e = self.db:queryOne("SELECT COALESCE(SUM(zstd_bytes), 0) FROM cover_blobs;", {})
    if e then return nil, e end
    local total = row and row[1] or 0
    if total <= max_bytes then return 0, {} end
    local victims, ve = self.db:queryAll("SELECT cover_key, variant, zstd_bytes FROM cover_blobs ORDER BY last_used_at ASC, rowid ASC;", {})
    if not victims then return nil, ve end
    local removed, keys = 0, {}
    local ok, te = self.db:transaction(function(d)
        for i = 1, #victims do
            if total <= max_bytes then break end
            local key, variant, size = victims[i][1], victims[i][2], victims[i][3]
            if not pinned[key] then
                local done, de = d:run("DELETE FROM cover_blobs WHERE cover_key = ? AND variant = ?;", key, variant)
                if not done then return nil, de end
                total, removed, keys[key] = total - size, removed + 1, variant
            end
        end
        return true
    end)
    if not ok then return nil, te end
    return removed, keys
end

-- {[variant] = {count, bytes}} for the storage screen.
function GlobalDB:coverStats()
    local rows, e = self.db:queryAll("SELECT variant, COUNT(*), COALESCE(SUM(zstd_bytes), 0) FROM cover_blobs GROUP BY variant;", {})
    if not rows then return nil, e end
    local out = {}
    for _, r in ipairs(rows) do out[r[1]] = {count = r[2], bytes = r[3]} end
    return out
end

return GlobalDB
