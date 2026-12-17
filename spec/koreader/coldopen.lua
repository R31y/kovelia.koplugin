-- Stage 4 P10 from a cold start: a Kovelia publication opened from KOReader's own history in a process
-- where the plugin has not built its Application yet. Store calls are counted from before the plugin
-- exists: opening (ReaderReady and the first repaint, and the time a reader needs to look at the page)
-- costs at most the one lookup of the file; building the reader menu and evaluating its checks costs
-- none. Queued work (downloads, sync) starts only after the start-up delay.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local source = assert(os.getenv("KOVELIA_SOURCE_DIR"))
local evidence = assert(os.getenv("KOVELIA_EVIDENCE_DIR"))
local result_file = os.getenv("KOVELIA_RESULT_FILE")
package.path = source .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
G_reader_settings:saveSetting("extra_plugin_paths", {evidence .. "/plugins"})
G_reader_settings:saveSetting("reader_font_face", "Noto Serif CJK SC")
local rapidjson = require("rapidjson")

local DataStorage = require("datastorage")
local data_root = (os.getenv("KOVELIA_DATA_TMP") or "/tmp") .. "/kovelia-coldopen-" .. os.time() .. "-" .. math.random(1e6)
os.execute("mkdir -p '" .. data_root .. "/cache' '" .. data_root .. "/history' '" .. data_root .. "/settings' '" .. data_root .. "/docsettings'")
DataStorage.getDataDir = function() return data_root end

local Device = require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")
local UIManager = require("ui/uimanager")
local ReaderUI = require("apps/reader/readerui")
local Telemetry = require("kovelia.core.infra.telemetry")
local Epub = require("kovelia.core.infra.epub_writer")
local Hash = require("kovelia.core.infra.hash")
local SqlStore = require("kovelia.core.infra.sql_store")
local Config = require("kovelia.core.config")
local Identity = require("kovelia.domain.identity")
local now = Telemetry.monotonicNow

-- Every store call of every SqlStore (GlobalDB and AccountDB), by name.
local calls = {}
local real_call = SqlStore._call
SqlStore._call = function(store, name, ...)
    calls[#calls + 1] = name
    return real_call(store, name, ...)
end

-- 1. An earlier session: a separate Application stores a chapter publication and the language settings
--    (mirrored into KOReader's settings the way the plugin does), then closes.
local data_dir = data_root .. "/" .. Config.data_dir
local book_key = Identity.book("web", "hameln", "100").key
local path
do
    local Application = require("kovelia.services.application")
    local Source = require("kovelia.adapters.novelia.data_source")
    local Bus = require("kovelia.core.worker.bus")
    local bus = Bus.new{plugin_root = source, staging_dir = data_root .. "/staging", idle_timeout_s = 5}
    local app = Application.new{data_dir = data_dir, source = Source.new{bus = bus}, bus = bus,
        language_mirror = {get = function() return G_reader_settings:readSetting("kovelia_language") end,
            set = function(v) G_reader_settings:saveSetting("kovelia_language", {mode = v.mode, translators = v.translators}) end}}
    assert(app:setLanguageSettings({mode = "zh_ja", translators = {"gpt", "sakura"}}))
    local staged = data_root .. "/staged.epub"
    assert(Epub.build{path = staged, title = "冷启动 — 第1话", language = "zh-CN", source_url = "https://n.novelia.cc/novel/hameln/100",
        book_id = "b", revision = "1", chapters = {{chapter_key = "1", title = "第1话",
            xhtml = string.rep("<p>冷启动正文。</p>", 300)}}})
    local f = assert(io.open(staged, "rb")); local bytes = f:read("*a"); f:close()
    local pub = assert(app.library:commitPublication(app:account(), {book_key = book_key, kind = "chapter", family_key = "1",
        profile_key = "p", title = "冷启动 — 第1话", chapters = {{chapter_id = "1", title = "第1话"}}, pinned = false,
        format = "epub"}, staged, Hash.sha256(bytes), #bytes))
    path = pub.path
    app:close()
    bus:shutdown()
end

-- 2. A new process state for the plugin: KOReader loads it, the file is opened from history.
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
local function wait_until(pred, timeout, what)
    local deadline = now() + (timeout or 20)
    while not pred() do
        assert(now() < deadline, "timed out: " .. tostring(what))
        coroutine.yield()
    end
end
local function sleep(seconds) local t = now() + seconds; while now() < t do coroutine.yield() end end

local scenario = function()
    calls = {}
    ReaderUI:showReader(path)
    wait_until(function() return paint_at and K.port and K.port().ready end, 60, "cold open")
    sleep(0.5)
    local open_calls = calls
    results.open_calls = open_calls
    assert(#open_calls <= 1, "a cold open costs at most one store query: " .. table.concat(open_calls, ","))
    assert(K.port().publication and K.port().publication.path == path, "the publication is attached")
    calls = {}
    local c = ReaderUI.instance.kovelia.reader_controller
    local function walk(items)
        for _, item in ipairs(items) do
            if item.enabled_func then item.enabled_func() end
            if item.checked_func then item.checked_func() end
            if item.sub_item_table then walk(item.sub_item_table) end
        end
    end
    walk(c:menuItems())
    local mode = K.app():languageSettings().mode
    results.menu_calls = calls
    assert(#calls == 0, "menu and its checks touch no store: " .. table.concat(calls, ","))
    assert(mode == "zh_ja", "the saved language from the mirror")
    -- After the start-up delay the queued work looks for jobs once.
    calls = {}
    sleep(2.5)
    results.after_start_delay = calls
    print(string.format("PASS coldopen: open %d store call(s) [%s], menu 0, start-up work after the delay [%s]",
        #open_calls, table.concat(open_calls, ","), table.concat(calls, ",")))
    ReaderUI.instance:onClose()
    K.bus():shutdown()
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
os.execute("rm -rf '" .. data_root .. "'")
if result_file then local f = assert(io.open(result_file, "w")); f:write(rapidjson.encode(results)); f:close() end
assert(finished and not failure, failure or "scenario did not finish")
print("PASS coldopen: all checks")
os.exit(0)
