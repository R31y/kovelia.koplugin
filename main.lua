-- luacheck: globals G_reader_settings
-- UI composition root: one WorkerBus and one Application per KOReader process (shared by the
-- FileManager and ReaderUI plugin instances), lifecycle events forwarded to them, and the Dispatcher
-- actions. The Application (databases, session, sync) is built on first open, not at start-up.
-- One ReaderPort per process follows the open document; a ReaderController per reader instance binds
-- it. The window router is shared too, but is only created when the user opens the plugin.
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local Config = require("kovelia.core.config")
local ffiUtil = require("ffi/util")
local cwd = require("libs/libkoreader-lfs").currentdir()

local Kovelia = WidgetContainer:extend{name = Config.namespace, is_doc_only = false}

local function clean(path)
    path = path:gsub("/+", "/")
    while path:find("/./", 1, true) do path = path:gsub("/%./", "/") end
    return path
end

local function data_dirs()
    local DataStorage = require("datastorage")
    local raw, full = DataStorage:getDataDir(), DataStorage:getFullDataDir()
    local plugin = raw .. "/" .. Config.data_dir
    local canonical = require("util").makePath(plugin) and ffiUtil.realpath(plugin)
    local home = (canonical and ffiUtil.realpath(raw)) or full or (cwd .. "/" .. raw)
    home = clean(home .. "/"):gsub("/+$", "")
    local prefixes = {}
    for _, root in ipairs({raw, full or home, home}) do
        prefixes[clean(root .. "/" .. Config.data_dir .. "/accounts/")] = true
    end
    return home, canonical or (home .. "/" .. Config.data_dir), prefixes
end
local host_dir, data_dir, prefixes = data_dirs()
local accounts = data_dir .. "/accounts/"
prefixes[accounts] = nil
local aliases = {}
local dir_cache = {}

-- Flat browsing and recursive search preserve the spelling of the starting directory.
function Kovelia.canonicalOwned(path)
    if type(path) ~= "string" or path:find("%z") then return end
    if path:sub(1, 2) == "./" then path = cwd .. path:sub(2) end
    if path:find("//", 1, true) or path:find("/./", 1, true) then path = clean(path) end
    if path == ".." or path:sub(1, 3) == "../" or path:find("/../", 1, true) or path:sub(-3) == "/.."
        or path:sub(-2) == "/." or path:sub(-1) == "/" then return end
    if path:sub(1, #accounts) == accounts then return path end
    for prefix in pairs(prefixes) do
        if path:sub(1, #prefix) == prefix then return accounts .. path:sub(#prefix + 1) end
    end
    local dir, name = path:match("^(.+)/([^/]+)$")
    if not dir then return end
    local resolved = dir_cache[dir]
    if resolved == nil then
        resolved = ffiUtil.realpath(dir)
        if not resolved or (resolved .. "/"):sub(1, #accounts) ~= accounts then return end
        dir_cache[dir] = resolved
        aliases[resolved] = aliases[resolved] or {}
        aliases[resolved][dir] = true
    end
    return resolved .. "/" .. name
end

-- Centralized sidecars include the document path, not its filesystem identity.
local function sidecar_paths(path)
    local paths = {path}
    for prefix in pairs(prefixes) do paths[#paths + 1] = prefix .. path:sub(#accounts + 1) end
    local dir, name = path:match("^(.+)(/[^/]+)$")
    if aliases[dir] then
        for alias in pairs(aliases[dir]) do paths[#paths + 1] = alias .. name end
    end
    return paths
end

local function purge_sidecar(path)
    path = Kovelia.canonicalOwned(path)
    if not path then return end
    local Sidecar = require("kovelia.core.koreader.sidecar")
    for _, file in ipairs(sidecar_paths(path)) do Sidecar.purge(file) end
end

-- A process-wide bus: plugin instances come and go with documents, the worker should not.
local shared_bus, shared_app, shared_port, shared_screens, active_controller
local process_suspended = false

-- One device suspend/resume per process: a broadcast reaches every window (FileManager, ReaderUI, the
-- hand-over listener), but the shared services pause and wake once.
local function process_suspend()
    if process_suspended then return end
    process_suspended = true
    if shared_port and shared_port.publication then shared_port:suspend() end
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
        local WorkerBus = require("kovelia.core.worker.bus")
        local budgets = device_budgets()
        shared_bus = WorkerBus.new{
            task_lanes = require("kovelia.adapters.novelia.tasks.specs").lanes(),
            staging_dir = host_dir .. "/cache/" .. Config.data_dir .. "-staging",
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
        local Meta = require("kovelia.domain.novelia_meta")
        require("kovelia.core.ui.title_page").setSources(Meta.sources, Meta.wenku)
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
            purge_sidecar = purge_sidecar,
            language_mirror = {
                get = function() return G_reader_settings:readSetting("kovelia_language") end,
                set = function(v)
                    G_reader_settings:saveSetting("kovelia_language", {mode = v.mode, translators = v.translators})
                    G_reader_settings:flush()
                end,
            },
            data_dir = data_dir,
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
            -- Back on the account whose file is still open: it is read, recorded and navigated again.
            if active_controller and shared_app:account() then active_controller:onReaderReady() end
        end)
    end
    return shared_app
end

function Kovelia.isProtected(path)
    path = Kovelia.canonicalOwned(path)
    if not path then return false end
    local ReaderUI = require("apps/reader/readerui")
    local current = ReaderUI.instance and ReaderUI.instance.document and ReaderUI.instance.document.file
    if Kovelia.canonicalOwned(current) == path then return true end
    local RP = require("kovelia.core.koreader.reader_port")
    if RP.isPending(path) or RP.isRequested(path) then return true end
    local Sidecar = require("kovelia.core.koreader.sidecar")
    for _, file in ipairs(sidecar_paths(path)) do
        if Sidecar.isProtected(file) then return true end
    end
    return false
end

-- Kovelia publications live under <data>/kovelia/accounts/; any other document is never looked up, so
-- opening a foreign book costs no database query and does not start Kovelia's services.
function Kovelia.ownsFile(path)
    return Kovelia.canonicalOwned(path) ~= nil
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
        self.reader_controller = Controller.new{app = Kovelia.app(), port = Kovelia.port(), ui = self.ui,
            open_screens = function() return self:screens() end}
    end
    return self.reader_controller
end

-- Closing a book makes the host show the folder it is in; for a publication that is Kovelia's own
-- storage. This one reader goes back to the user's folder and the Kovelia page reading started from.
local last_file
local function return_to_kovelia(ui)
    if rawget(ui, "showFileManager") then return end
    local show = ui.showFileManager
    ui.showFileManager = function(reader, file, selected_files)
        local shown = file or not reader.last_dir_for_file_browser and G_reader_settings:readSetting("lastfile")
        if selected_files or not Kovelia.ownsFile(shown) then return show(reader, file, selected_files) end
        local FileManager = require("apps/filemanager/filemanager")
        local is_dir = require("util").directoryExists
        local dir
        local back = shared_screens and shared_screens.back
        for _, path in ipairs({back and back.dir or false, G_reader_settings:readSetting("lastdir") or false}) do
            if path and is_dir(path) and not Kovelia.ownsFile(path .. "/x") then dir = path; break end
        end
        FileManager:showFiles(dir or require("apps/filemanager/filemanagerutil").getDefaultDir())
        local plugin = FileManager.instance and FileManager.instance[Config.namespace]
        if plugin then plugin:onKoveliaReturn() end
    end
end

function Kovelia:onReaderReady()
    local doc = self.ui and self.ui.document
    if not doc then return end
    if not Kovelia.ownsFile(doc.file) then
        if shared_screens then shared_screens.back = nil end
        last_file = nil
        return
    end
    return_to_kovelia(self.ui)
    local c = self:controller()
    local attached = c:onReaderReady()
    -- Also when the file is of another account: it is attached once that account is back.
    active_controller = c
    -- Another book chosen in the host itself does not lead back to where the previous one came from.
    if shared_screens and last_file ~= doc.file and not (attached and shared_port.requested) then shared_screens.back = nil end
    last_file = doc.file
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
function Kovelia:onKoveliaPendingTarget()
    local c = self.reader_controller
    if c and not c:attached() then c:onReaderReady() end
    self:_reader("onPendingTarget")
    return true
end
function Kovelia:onKoveliaPanel() self:_reader("openPanel"); return true end
function Kovelia:onKoveliaOpenToc() self:_reader("openToc"); return true end
function Kovelia:onKoveliaSwitchLanguage() self:_reader("chooseLanguage"); return true end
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
    Dispatcher:registerAction(dispatcher_key("panel"), {category = "none", event = "KoveliaPanel",
        title = Config.display_name .. "：阅读面板", reader = true})
    Dispatcher:registerAction(dispatcher_key("toc"), {category = "none", event = "KoveliaOpenToc",
        title = Config.display_name .. "：目录", reader = true})
    Dispatcher:registerAction(dispatcher_key("language"), {category = "none", event = "KoveliaSwitchLanguage",
        title = Config.display_name .. "：切换语言", reader = true})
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

function Kovelia:screens()
    if not shared_screens then shared_screens = require("kovelia.ui.screens").new(Kovelia.app(), {host = self, reader_at = function()
        -- Asked for when needed: a stored place would outlive a chapter change or a sign-out.
        local pub = shared_port and shared_port.publication
        local position = pub and shared_port:position()
        return position and {book_key = pub.book_key, chapter_id = position.chapter_id}
    end}) end
    shared_screens.host = self
    return shared_screens
end

function Kovelia:onKoveliaOpen()
    Kovelia.app():onOpened()
    self:screens():open()
    return true
end

function Kovelia:onKoveliaReturn()
    Kovelia.app():onOpened()
    self:screens():returnFromReader()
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
require("kovelia.core.koreader.reader_port").install(Kovelia.canonicalOwned, host_dir)
require("kovelia.core.koreader.reader_port").setLifecycle{suspend = process_suspend, resume = process_resume}

return Kovelia
