-- Stage 4 P10 from a cold start, in separate KOReader processes (the driver runs each phase as its own
-- process; nothing is shared but the files on disk):
--   prep     an earlier session: an Application stores a chapter publication and the language settings
--            (mirrored into KOReader's settings, flushed); the file is opened through KOReader with the
--            plugin and closed, leaving its history entry and sidecar.
--   measure  a new process loads the settings from disk and the plugin, then opens the file from
--            history. Counted from before the plugin loads: store calls by name, and SQLite statements
--            executed, split into those run while a database opens (schema and owner checks, pragmas)
--            and the rest. Opening (until the first repaint and a moment to look at the page) costs at
--            most one store call; building the reader menu and evaluating its checks costs none.
-- measure runs four times: with the mirror as left (expect "mirror"), with an outdated mirror (the
-- open still costs one query; after the start-up delay GlobalDB's choice replaces it, in memory and in
-- the mirror), early (a change before the delay reconciles with GlobalDB first and refuses on a read
-- failure), and without a mirror (the open still costs one query; GlobalDB is read after the delay).
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local source = assert(os.getenv("KOVELIA_SOURCE_DIR"))
local evidence = assert(os.getenv("KOVELIA_EVIDENCE_DIR"))
local result_file = os.getenv("KOVELIA_RESULT_FILE")
local phase = os.getenv("KOVELIA_COLDOPEN_PHASE")
package.path = source .. "/?.lua;" .. package.path
local rapidjson = require("rapidjson")

local function read_json(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local text = f:read("*a"); f:close()
    return rapidjson.decode(text)
end
local function write_json(path, value)
    local f = assert(io.open(path, "w")); f:write(rapidjson.encode(value)); f:close()
end

local SAVED = {mode = "zh_ja", translators = {"gpt", "sakura"}}

-- The driver: one process per phase.
if not phase then
    local root = (os.getenv("KOVELIA_DATA_TMP") or "/tmp") .. "/kovelia-coldopen-" .. os.time() .. "-" .. math.random(1e6)
    os.execute("mkdir -p '" .. root .. "'")
    local script = arg[0]
    local function run(name, expect)
        local cmd = string.format("KOVELIA_COLDOPEN_PHASE=%s KOVELIA_COLDOPEN_ROOT='%s' KOVELIA_COLDOPEN_EXPECT=%s ./luajit '%s'",
            name, root, expect or "", script)
        local rc = os.execute(cmd)
        assert(rc == 0 or rc == true, "phase " .. name .. " " .. tostring(expect) .. " failed")
    end
    local function set_mirror(value)
        G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
        if value then G_reader_settings:saveSetting("kovelia_language", value) else G_reader_settings:delSetting("kovelia_language") end
        G_reader_settings:flush()
    end
    run("prep")
    run("measure", "mirror")
    set_mirror({mode = "zh", translators = {"sakura"}})
    run("measure", "stale")
    set_mirror({mode = "zh", translators = {"sakura"}})
    run("measure", "early")
    set_mirror(nil)
    run("measure", "none")
    local results = {}
    for _, name in ipairs({"mirror", "stale", "early", "none"}) do results[name] = assert(read_json(root .. "/measure-" .. name .. ".json")) end
    os.execute("rm -rf '" .. root .. "'")
    if result_file then write_json(result_file, results) end
    print("PASS coldopen: all checks")
    os.exit(0)
end

local root = assert(os.getenv("KOVELIA_COLDOPEN_ROOT"))
local expect = os.getenv("KOVELIA_COLDOPEN_EXPECT")
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
if phase == "prep" then
    G_reader_settings:saveSetting("extra_plugin_paths", {evidence .. "/plugins"})
    G_reader_settings:saveSetting("reader_font_face", "Noto Serif CJK SC")
    G_reader_settings:flush()
end
local DataStorage = require("datastorage")
local data_root = root .. "/data"
os.execute("mkdir -p '" .. data_root .. "/cache' '" .. data_root .. "/history' '" .. data_root .. "/settings' '" .. data_root .. "/docsettings'")
DataStorage.getDataDir = function() return data_root end

-- Counting, installed before anything opens a database: store calls by name, and every SQLite statement
-- stepped on a connection to a file under the data directory, with its SQL. Statements run while a
-- database opens (connection set-up in Db.open, schema and owner check in Schema.open) are its one-time
-- opening cost; every other statement is a query of the operation.
local calls, statements = {}, {init = 0, other = 0, init_sql = {}, other_sql = {}}
local in_open = 0
local function pack(...) return {n = select("#", ...), ...} end
do
    local SQ3 = require("lua-ljsqlite3/init")
    local real_open = SQ3.open
    local function stmt_proxy(stmt, sql)
        local fresh = true
        local proxy
        proxy = setmetatable({}, {__index = function(_, k)
            local v = stmt[k]
            if type(v) ~= "function" then return v end
            return function(_, ...)
                if k == "step" and fresh then
                    fresh = false
                    local text = tostring(sql):gsub("%s+", " "):sub(1, 60)
                    if in_open > 0 then
                        statements.init = statements.init + 1
                        statements.init_sql[#statements.init_sql + 1] = text
                    else
                        statements.other = statements.other + 1
                        statements.other_sql[#statements.other_sql + 1] = text
                    end
                elseif k == "reset" then
                    fresh = true
                end
                -- Chained calls (s:clearbind():reset()) stay on the proxy, so a reused statement is counted.
                local r = pack(v(stmt, ...))
                if r[1] == stmt then r[1] = proxy end
                return unpack(r, 1, r.n)
            end
        end})
        return proxy
    end
    SQ3.open = function(path, ...)
        local conn = real_open(path, ...)
        -- Kovelia's databases only (KOReader's own, e.g. the statistics plugin's, are not counted).
        local own = data_root .. "/" .. require("kovelia.core.config").data_dir .. "/"
        if type(path) ~= "string" or path:sub(1, #own) ~= own then return conn end
        if type(conn) ~= "table" and type(conn) ~= "cdata" and type(conn) ~= "userdata" then return conn end
        return setmetatable({}, {__index = function(_, k)
            local v = conn[k]
            if type(v) ~= "function" then return v end
            return function(_, ...)
                local r = pack(v(conn, ...))
                if k == "prepare" then return stmt_proxy(r[1], (...)) end
                return unpack(r, 1, r.n)
            end
        end})
    end
    local function opening(mod, name)
        local real = mod[name]
        mod[name] = function(...)
            in_open = in_open + 1
            local r = pack(pcall(real, ...))
            in_open = in_open - 1
            if not r[1] then error(r[2], 0) end
            return unpack(r, 2, r.n)
        end
    end
    opening(require("kovelia.core.infra.db"), "open")
    opening(require("kovelia.services.storage.schema"), "open")
    local SqlStore = require("kovelia.core.infra.sql_store")
    local real_call = SqlStore._call
    SqlStore._call = function(store, name, ...)
        calls[#calls + 1] = name
        return real_call(store, name, ...)
    end
end

local Device = require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")
local UIManager = require("ui/uimanager")
local ReaderUI = require("apps/reader/readerui")
local Telemetry = require("kovelia.core.infra.telemetry")
local Config = require("kovelia.core.config")
local Identity = require("kovelia.domain.identity")
local now = Telemetry.monotonicNow

local function wait_until(pred, timeout, what)
    local deadline = now() + (timeout or 20)
    while not pred() do
        assert(now() < deadline, "timed out: " .. tostring(what))
        coroutine.yield()
    end
end
local function sleep(seconds) local t = now() + seconds; while now() < t do coroutine.yield() end end
local function mirror_now()
    return require("luasettings"):open(evidence .. "/settings.reader.lua"):readSetting("kovelia_language")
end

local path_file = root .. "/path.txt"
if phase == "prep" then
    local Epub = require("kovelia.core.infra.epub_writer")
    local Hash = require("kovelia.core.infra.hash")
    local Application = require("kovelia.services.application")
    local Source = require("kovelia.adapters.novelia.data_source")
    local Bus = require("kovelia.core.worker.bus")
    local bus = Bus.new{plugin_root = source, staging_dir = data_root .. "/staging", idle_timeout_s = 5}
    local app = Application.new{data_dir = data_root .. "/" .. Config.data_dir, source = Source.new{bus = bus}, bus = bus,
        language_mirror = {get = function() return G_reader_settings:readSetting("kovelia_language") end,
            set = function(v)
                G_reader_settings:saveSetting("kovelia_language", {mode = v.mode, translators = v.translators})
                G_reader_settings:flush()
            end}}
    assert(app:setLanguageSettings(SAVED))
    local staged = data_root .. "/staged.epub"
    assert(Epub.build{path = staged, title = "冷启动 — 第1话", language = "zh-CN", source_url = "https://n.novelia.cc/novel/hameln/100",
        book_id = "b", revision = "1", chapters = {{chapter_key = "1", title = "第1话",
            xhtml = string.rep("<p>冷启动正文。</p>", 300)}}})
    local f = assert(io.open(staged, "rb")); local bytes = f:read("*a"); f:close()
    local pub = assert(app.library:commitPublication(app:account(), {book_key = Identity.book("web", "hameln", "100").key,
        kind = "chapter", family_key = "1", profile_key = "p", title = "冷启动 — 第1话", chapters = {{chapter_id = "1", title = "第1话"}},
        pinned = false, format = "epub"}, staged, Hash.sha256(bytes), #bytes))
    app:close()
    bus:shutdown()
    local pf = assert(io.open(path_file, "w")); pf:write(pub.path); pf:close()
end
local path = assert(io.open(path_file, "rb")):read("*a")

local PluginLoader = require("pluginloader")
local K
for _, p in ipairs(PluginLoader:loadPlugins()) do if p.name == "kovelia" then K = p end end
assert(K, "PluginLoader did not load kovelia")
local ready_at, paint_at
local original_ready = K.onReaderReady
K.onReaderReady = function(self, ...)
    local r = original_ready(self, ...)
    ready_at = now()
    return r
end
local original_repaint = UIManager._repaint
UIManager._repaint = function(self, ...)
    local dirty = next(self._dirty) ~= nil
    local r = original_repaint(self, ...)
    if dirty and ready_at and not paint_at then paint_at = now() end
    return r
end

local results = {}
local scenario
if phase == "prep" then
    scenario = function()
        ReaderUI:showReader(path)
        wait_until(function() return paint_at and K.port and K.port().ready end, 60, "first open")
        sleep(0.3)
        ReaderUI.instance:onClose()
        K.bus():shutdown()
        G_reader_settings:flush()
        local sidecar = require("docsettings"):hasSidecarFile(path)
        assert(sidecar, "the first open left a sidecar")
        assert(require("readhistory"):getIndexByFile(path), "the first open left a history entry")
        print("PASS coldopen prep: publication, settings, history and sidecar on disk")
    end
else
    scenario = function()
        -- From KOReader's history, as a user does after a restart.
        local entry = require("readhistory"):getIndexByFile(path)
        assert(entry, "the file is in KOReader's history")
        ReaderUI:showReader(path)
        wait_until(function() return paint_at and K.port and K.port().ready end, 60, "cold open")
        sleep(0.5)
        local open_calls = {unpack(calls)}
        local open_statements = {init = statements.init, other = statements.other}
        local init_sql, query_sql = {unpack(statements.init_sql)}, {unpack(statements.other_sql)}
        results.open_calls, results.open_statements = open_calls, open_statements
        results.open_init_sql, results.open_query_sql = init_sql, query_sql
        -- The opening cost of a database is connection set-up and the schema and owner check, nothing
        -- else (no query of the operation hides in it).
        local OPENING = {"^PRAGMA ", "^BEGIN", "^COMMIT", "^SELECT COUNT%(%*%) FROM sqlite_master", "^SELECT owner_key FROM owner"}
        for _, sql in ipairs(init_sql) do
            local known = false
            for _, pattern in ipairs(OPENING) do known = known or sql:find(pattern) ~= nil end
            assert(known, "only opening statements while a database opens: " .. sql)
        end
        -- Every cold open (with mirror, stale mirror, or without mirror) executes at most one
        -- business query: looking up the file. Reading GlobalDB is deferred until after the open.
        assert(#query_sql == 1, "queries of a cold open (" .. expect .. "): " .. table.concat(query_sql, " | "))
        assert(query_sql[1]:find("^SELECT pub_id"), "the lookup of the file")
        assert(#open_calls == 1, "store calls of a cold open (" .. expect .. "): " .. table.concat(open_calls, ","))
        assert(K.port().publication and K.port().publication.path == path, "the publication is attached")
        calls = {}
        local s0 = statements.init + statements.other
        local c = ReaderUI.instance.kovelia.reader_controller
        local function walk(items)
            for _, item in ipairs(items) do
                if item.enabled_func then item.enabled_func() end
                if item.checked_func then item.checked_func() end
                if item.sub_item_table then walk(item.sub_item_table) end
            end
        end
        walk(c:menuItems())
        results.menu_calls, results.menu_statements = {unpack(calls)}, statements.init + statements.other - s0
        assert(#results.menu_calls == 0 and results.menu_statements == 0,
            "menu and its checks touch no database: " .. table.concat(results.menu_calls, ","))
        local mode = K.app():languageSettings().mode
        results.mode_at_open = mode
        if expect == "early" then
            -- First: if GlobalDB cannot be read before reconciliation, neither resolveLanguageChange
            -- nor setLanguageSettings may overwrite stored fields with the stale mirror.
            local SQ3 = require("lua-ljsqlite3/init")
            local gdb = data_root .. "/" .. Config.data_dir .. "/global.sqlite3"
            local function run_sql(sql)
                local conn = SQ3.open(gdb)
                local st = conn:prepare(sql)
                st:step(); st:close(); conn:close()
            end
            run_sql("ALTER TABLE preferences RENAME TO preferences_hidden")
            local r_fail, re = K.app():resolveLanguageChange({mode = "ja"})
            assert(r_fail == nil and re ~= nil, "resolve fails when GlobalDB cannot be read")
            local s_fail, se = K.app():setLanguageSettings({mode = "ja", translators = {"sakura"}})
            assert(s_fail == nil and se ~= nil, "setLanguageSettings refuses write when GlobalDB read fails")
            run_sql("ALTER TABLE preferences_hidden RENAME TO preferences")
            -- Now GlobalDB is readable: changing only the mode merges with GlobalDB's translators.
            local resolved = assert(K.app():resolveLanguageChange({mode = "ja"}))
            assert(resolved.mode == "ja" and table.concat(resolved.translators, ",") == "gpt,sakura",
                "resolved merges stored translators: " .. resolved.mode .. " " .. table.concat(resolved.translators, ","))
            assert(K.app():setLanguageSettings(resolved))
            local now_set = K.app():languageSettings()
            assert(now_set.mode == "ja" and table.concat(now_set.translators, ",") == "gpt,sakura",
                "only the changed mode was saved: " .. now_set.mode .. " " .. table.concat(now_set.translators, ","))
            assert(K.app():setLanguageSettings(SAVED))
            ReaderUI.instance:onClose()
            K.bus():shutdown()
            print("PASS coldopen early: read failure refuses overwrite; change before delay keeps stored translators")
            return
        end
        if expect == "stale" or expect == "none" then
            assert(mode == "zh", "mirror/default is used at open before delay (" .. expect .. "): " .. tostring(mode))
        else
            assert(mode == SAVED.mode, "the saved language")
        end
        calls = {}
        sleep(2.5)
        results.after_start_delay = {unpack(calls)}
        local settled = K.app():languageSettings()
        assert(settled.mode == SAVED.mode and settled.translators[1] == "gpt", "GlobalDB's choice after the start-up delay")
        local mirror = mirror_now()
        assert(mirror and mirror.mode == SAVED.mode, "the mirror holds GlobalDB's choice")
        print(string.format("PASS coldopen %s: open %d query [%s]; database opening %d statements (set-up, schema and owner check); "
            .. "menu 0; after the delay [%s]", expect, #query_sql, table.concat(query_sql, " | "), #init_sql, table.concat(calls, ",")))
        ReaderUI.instance:onClose()
        K.bus():shutdown()
    end
end

local co = coroutine.create(scenario)
local finished, failure = false, nil
local function tick()
    local ok, e = coroutine.resume(co)
    if not ok then failure = debug.traceback(co, tostring(e)) end
    if not ok or coroutine.status(co) == "dead" then
        finished = true
        UIManager:quit(0)
        return
    end
    UIManager:scheduleIn(0.01, tick)
end
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen = Device.screen:getSize():copy(), covers_fullscreen = true})
UIManager:scheduleIn(0.05, tick)
UIManager:run()
if phase == "measure" then write_json(root .. "/measure-" .. expect .. ".json", results) end
assert(finished and not failure, failure or "scenario did not finish")
os.exit(0)
