-- GlobalDB (ARCHITECTURE 5.1): data that carries no account information. Preferences now; cover
-- blocks and title-page parameters join in Stages 4 and 5. Never API responses or credentials.
local Schema = require("kovelia.services.storage.schema")
local JsonFast = require("kovelia.core.infra.json_fast")
local Config = require("kovelia.core.config")

local GlobalDB = {}
GlobalDB.__index = GlobalDB

GlobalDB.VERSION = 1
GlobalDB.STORE_METHODS = {integrityCheck = true, getPref = true, setPref = true}

local SQL = Schema.OWNER_SQL .. [[
CREATE TABLE preferences (
    key        TEXT PRIMARY KEY,
    value      TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);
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

return GlobalDB
