-- luacheck: globals G_reader_settings
-- UI composition root: one WorkerBus and one Application per KOReader process (shared by the
-- FileManager and ReaderUI plugin instances), lifecycle events forwarded to them, and the Dispatcher
-- actions. The Application (databases, session, sync) is built on first open, not at start-up.
-- One ReaderPort per process follows the open document; a ReaderController per reader instance binds
-- it. Screens arrive in Stage 5.
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local Config = require("kovelia.core.config")

-- A process-wide bus: plugin instances come and go with documents, the worker should not.
local shared_bus, shared_app, shared_port, active_controller
local process_suspended = false

-- One device suspend/resume per process: a broadcast reaches every window (FileManager, ReaderUI, the
-- hand-over listener), but the shared services pause and wake once.
local function process_suspend()
    if process_suspended then return end
    process_suspended = true
    require("kovelia.core.koreader.reader_port").onSystemSuspend()
    if shared_app then shared_app:onSuspend() end
    if shared_bus then shared_bus:onSuspend() end
end

local function process_resume()
    if not process_suspended then return end
    process_suspended = false
    require("kovelia.core.koreader.reader_port").onSystemResume()
    if shared_bus then shared_bus:onResume() end
    if shared_app then shared_app:onResume() end
end

local Kovelia = WidgetContainer:extend{name = Config.namespace, is_doc_only = false}

local function dispatcher_key(suffix) return Config.dispatcher_prefix .. suffix end

-- Device class by screen: Scribe-class (1 GiB) or PW-class (512 MiB) budgets (ARCHITECTURE 4.3, 9).
function Kovelia.budgets(w, h)
    local scribe = w * h > 1600 * 2200
    return {mem_mib = scribe and 1024 or 512, cover_memory = scribe and 6 * 1024 * 1024 or 2 * 1024 * 1024,
        cover_slots = scribe and 3 or 2}
end

local function device_budgets()
    local Device = require("device")
    return Kovelia.budgets(Device.screen:getWidth(), Device.screen:getHeight())
end

function Kovelia.bus()
    if not shared_bus then
        local DataStorage = require("datastorage")
        local WorkerBus = require("kovelia.core.worker.bus")
        local budgets = device_budgets()
        shared_bus = WorkerBus.new{
            task_lanes = require("kovelia.adapters.novelia.tasks.specs").lanes(),
            staging_dir = DataStorage:getDataDir() .. "/cache/" .. Config.data_dir .. "-staging",
            -- Loopback servers (KOVELIA_TEST_ORIGIN) are allowed only for explicit development runs.
            worker_options = {cover_slots = budgets.cover_slots,
                test_origin = os.getenv("KOVELIA_TEST_MODE") == "1" and os.getenv("KOVELIA_TEST_ORIGIN") or nil},
            config = {test_mode = os.getenv("KOVELIA_TEST_MODE") == "1"},
        }
    end
    return shared_bus
end

function Kovelia.app()
    if not shared_app then
        local DataStorage = require("datastorage")
        local Application = require("kovelia.services.application")
        local Source = require("kovelia.adapters.novelia.data_source")
        local bus = Kovelia.bus()
        local Device = require("device")
        local budgets = device_budgets()
        shared_app = Application.new{
            screen = {w = Device.screen:getWidth(), h = Device.screen:getHeight()},
            mem_mib = budgets.mem_mib,
            cover_memory = budgets.cover_memory,
            cover_slots = budgets.cover_slots,
            is_protected = Kovelia.isProtected,
            language_mirror = {
                get = function() return G_reader_settings:readSetting("kovelia_language") end,
                set = function(v)
                    G_reader_settings:saveSetting("kovelia_language", {mode = v.mode, translators = v.translators})
                    G_reader_settings:flush()
                end,
            },
            data_dir = DataStorage:getDataDir() .. "/" .. Config.data_dir,
            source = Source.new{bus = bus},
            bus = bus,
            scheduler = {
                schedule = function(seconds, fn) UIManager:scheduleIn(seconds, fn); return fn end,
                cancel = function(fn) UIManager:unschedule(fn) end,
            },
            is_offline = function() return bus:isNetworkDown() end,
        }
        -- The open document belongs to the previous account after a switch: the reader stops writing for it.
        -- Opens requested for that account are void even before any port exists.
        require("kovelia.core.koreader.reader_port").setAccount(function() return (shared_app:account()) end)
        shared_app:onLoginSettled(function() if shared_port then shared_port:loginSettled() end end)
        shared_app:onDecision(function(root, book_key)
            if shared_port then shared_port:supersede(root, book_key) end
        end)
        -- A job state that could not be saved halts the queue (resumed on wake-up or reconnect): say so.
        shared_app:onDownloadChange(function(_, err)
            if shared_app.download.halted and err then
                UIManager:show(require("ui/widget/infomessage"):new{text = "下载记录保存失败，下载已暂停：" .. tostring(err.message or err.code),
                    timeout = 5})
            end
        end)
        shared_app:onAccountChange(function()
            require("kovelia.core.koreader.reader_port").onAccountChanged()
            if shared_port then shared_port:accountChanged() end
        end)
    end
    return shared_app
end

-- A file that must not be deleted when its revision or prefetch slot is retired: open in the reader,
-- about to be opened, or with KOReader metadata (annotations, position) in any sidecar location.
-- Backups (metadata.*.lua.old) count: KOReader restores from them. A check that fails protects.
function Kovelia.isProtected(path)
    local ReaderUI = require("apps/reader/readerui")
    local current = ReaderUI.instance and ReaderUI.instance.document and ReaderUI.instance.document.file
    if current == path then return true end
    local RP = require("kovelia.core.koreader.reader_port")
    if RP.isPending(path) or RP.isRequested(path) then return true end
    -- The candidates KOReader's DocSettings:open restores from: the document's own .sdr directory (any
    -- content: only KOReader creates it), metadata files and their backups in the docsettings and hash
    -- folders, the legacy history file and its backup, the legacy .kpdfview.lua.
    local ok, has = pcall(function()
        local DocSettings = require("docsettings")
        if DocSettings:hasSidecarFile(path) then return true end
        local lfs = require("libs/libkoreader-lfs")
        local function exists(p) return lfs.attributes(p, "mode") ~= nil end
        if exists(DocSettings:getSidecarDir(path, "doc")) then return true end
        if exists((path:gsub("%.[^./]+$", "")) .. ".sdr") then return true end
        for _, location in ipairs({"dir", "hash"}) do
            local d = DocSettings:getSidecarDir(path, location)
            if d and lfs.attributes(d, "mode") == "directory" then
                for name in lfs.dir(d) do
                    if name:match("^metadata%..+%.lua") then return true end
                end
            end
        end
        local history = DocSettings:getHistoryPath(path)
        if history ~= "" and (exists(history) or exists(history .. ".old")) then return true end
        return exists(path .. ".kpdfview.lua")
    end)
    return not ok or has == true
end

-- Kovelia publications live under <data>/kovelia/accounts/; any other document is never looked up, so
-- opening a foreign book costs no database query and does not start Kovelia's services.
function Kovelia.ownsFile(path)
    local DataStorage = require("datastorage")
    local prefix = DataStorage:getDataDir() .. "/" .. Config.data_dir .. "/accounts/"
    return type(path) == "string" and path:sub(1, #prefix) == prefix
end

function Kovelia.port()
    if not shared_port then
        local ReaderPort = require("kovelia.core.koreader.reader_port")
        shared_port = ReaderPort.new{
            store = function() return (Kovelia.app():account()) end,
            on_checkpoint = function(pub, position, kind, entered)
                local ok, e, intent_id = Kovelia.app():checkpoint(pub, position, kind, entered)
                if ok and active_controller then active_controller:afterCheckpoint(kind, position) end
                return ok, e, intent_id
            end,
        }
    end
    return shared_port
end

function Kovelia:controller()
    if not self.reader_controller then
        local Controller = require("kovelia.ui.reader_controller")
        self.reader_controller = Controller.new{app = Kovelia.app(), port = Kovelia.port(), ui = self.ui}
    end
    return self.reader_controller
end

function Kovelia:onReaderReady()
    local doc = self.ui and self.ui.document
    if not (doc and Kovelia.ownsFile(doc.file)) then return end
    local c = self:controller()
    if c:onReaderReady() then active_controller = c end
end

function Kovelia:_reader(method)
    local c = self.reader_controller
    if c and c:attached() then c[method](c) end
end

function Kovelia:onPageUpdate() self:_reader("onPageUpdate") end
function Kovelia:onPosUpdate() self:_reader("onPageUpdate") end
function Kovelia:onCloseDocument()
    self:_reader("onCloseDocument")
    if active_controller == self.reader_controller then active_controller = nil end
end
function Kovelia:onKoveliaPendingTarget() self:_reader("onPendingTarget"); return true end
function Kovelia:onKoveliaNextChapter() local c = self.reader_controller; if c and c:attached() then c:step(1) end; return true end
function Kovelia:onKoveliaPrevChapter() local c = self.reader_controller; if c and c:attached() then c:step(-1) end; return true end

function Kovelia:init()
    self.ui.menu:registerToMainMenu(self)
    self:onDispatcherRegisterActions()
    -- A reconnect broadcast while no instance existed leaves the bus offline; ask KOReader.
    -- Queues that paused for the outage continue as if the broadcast had arrived.
    if shared_bus and shared_bus:reconcileNetwork(function() return require("ui/network/manager"):isConnected() end)
        and shared_app then
        shared_app:onNetworkConnected()
    end
end

function Kovelia:onDispatcherRegisterActions()
    local ok, Dispatcher = pcall(require, "dispatcher")
    if not ok or not Dispatcher then return end
    Dispatcher:registerAction(dispatcher_key("open"), {category = "none", event = "KoveliaOpen",
        title = Config.display_name .. "：打开", general = true})
    Dispatcher:registerAction(dispatcher_key("next_chapter"), {category = "none", event = "KoveliaNextChapter",
        title = Config.display_name .. "：下一话", reader = true})
    Dispatcher:registerAction(dispatcher_key("prev_chapter"), {category = "none", event = "KoveliaPrevChapter",
        title = Config.display_name .. "：上一话", reader = true})
end

function Kovelia:addToMainMenu(items)
    items[Config.namespace] = {text = Config.display_name, sorting_hint = "more_tools", callback = function()
        self:onKoveliaOpen()
    end}
    -- In a Kovelia publication: chapter navigation and the reading language, built from memory.
    local c = self.reader_controller
    if c and c:attached() then
        items[Config.namespace .. "_reader"] = {text = Config.display_name .. "：本书", sorting_hint = "navi",
            sub_item_table_func = function() return c:menuItems() end}
    end
end

function Kovelia:onKoveliaOpen()
    Kovelia.app():onOpened()
    UIManager:show(require("ui/widget/infomessage"):new{text = Config.display_name .. " 正在重构，界面将在后续阶段提供。"})
    return true
end

-- Lifecycle: forwarded only when the bus exists; nothing is started by an event.
-- Pending/handed opens are voided unconditionally on suspend (even when no reader is attached yet).
-- The reader position is written before the bus stops (ARCHITECTURE 7).
function Kovelia:onSuspend()
    self:_reader("onSuspend")
    process_suspend()
end
function Kovelia:onResume()
    process_resume()
    self:_reader("onResume")
end
function Kovelia:onNetworkConnected()
    if shared_bus then shared_bus:onNetworkConnected() end
    if shared_app then shared_app:onNetworkConnected() end
end
function Kovelia:onNetworkDisconnecting() if shared_bus then shared_bus:onNetworkDisconnecting() end end
function Kovelia:onNetworkDisconnected() if shared_bus then shared_bus:onNetworkDisconnected() end end

-- Direct cold opens may reach the host archive before plugins load; isolation starts here.
require("kovelia.core.koreader.reader_port").install(Kovelia.ownsFile)
require("kovelia.core.koreader.reader_port").setLifecycle{suspend = process_suspend, resume = process_resume}

return Kovelia
