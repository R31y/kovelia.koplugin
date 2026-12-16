-- Opens a Kovelia SQLite database with an application id and one schema version, creating the
-- schema atomically on first use and recording the owner, so a file restored into the wrong
-- directory is refused instead of serving another account's data.
local Db = require("kovelia.core.infra.db")

local Schema = {}

-- spec: {app_id, version, sql, owner (string, nil for GlobalDB)}; opts: Db.open options.
function Schema.open(path, spec, opts)
    opts = opts or {}
    local db, err = Db.open(path, {
        mode = opts.mode, journal_mode = opts.journal_mode, synchronous = opts.synchronous or "FULL",
        busy_timeout_ms = opts.busy_timeout_ms or 250, application_id = spec.app_id, expected_version = spec.version,
    })
    if not db then return nil, err end
    local function fail(e) db:close(); return nil, e end
    local ok_uv, uv = pcall(db.userVersion, db)
    if not ok_uv then return fail({code = "DB_READ_FAILED", message = tostring(uv), retryable = false}) end
    if uv == 0 or db:isInitiallyEmpty() then
        if not db:isInitiallyEmpty() then
            return fail({code = "DB_CORRUPT", message = "数据库缺少 Kovelia 版本标记", retryable = false})
        end
        local ok, se = db:transaction(function(d)
            local current = d:userVersion()
            if current == spec.version then
                if d:applicationId() == spec.app_id then return true end
                return nil, {code = "DB_CORRUPT", message = "数据库标识不符", retryable = false}
            end
            local ok_s, e_s = d:execRaw(spec.sql)
            if not ok_s then return nil, e_s end
            local ok_o, e_o = d:run("INSERT INTO owner(id, owner_key) VALUES (1, ?);", spec.owner or "global")
            if not ok_o then return nil, e_o end
            d:setSchemaMeta(spec.app_id, spec.version)
            return true
        end)
        if not ok then return fail(se) end
    elseif uv ~= spec.version then
        return fail({code = "SCHEMA_UNSUPPORTED", message = "不支持的数据库版本：" .. tostring(uv), retryable = false})
    end
    local row, oe = db:queryOne("SELECT owner_key FROM owner WHERE id = 1;", {})
    if oe then return fail(oe) end
    if not row or row[1] ~= (spec.owner or "global") then
        return fail({code = "ACCOUNT_MISMATCH", message = "数据库不属于当前账号", retryable = false})
    end
    return db
end

Schema.OWNER_SQL = [[
CREATE TABLE owner (
    id        INTEGER PRIMARY KEY CHECK (id = 1),
    owner_key TEXT NOT NULL
);
]]

return Schema
