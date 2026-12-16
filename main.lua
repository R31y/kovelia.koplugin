-- UI composition root. Stage 2: one WorkerBus per KOReader process (shared by the FileManager and
-- ReaderUI plugin instances), lifecycle events forwarded to it, and the Dispatcher actions.
-- Screens arrive in Stage 5.
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local Config = require("kovelia.core.config")

-- A process-wide bus: plugin instances come and go with documents, the worker should not.
local shared_bus

local Kovelia = WidgetContainer:extend{name = Config.namespace, is_doc_only = false}

local function dispatcher_key(suffix) return Config.dispatcher_prefix .. suffix end

function Kovelia.bus()
    if not shared_bus then
        local DataStorage = require("datastorage")
        local WorkerBus = require("kovelia.core.worker.bus")
        local Device = require("device")
        local scribe = Device.screen and Device.screen:getWidth() * Device.screen:getHeight() > 1600 * 2200
        shared_bus = WorkerBus.new{
            task_lanes = require("kovelia.adapters.novelia.tasks.specs").lanes(),
            staging_dir = DataStorage:getDataDir() .. "/cache/" .. Config.data_dir .. "-staging",
            worker_options = {cover_slots = scribe and 3 or 2},
            -- Loopback servers are allowed only for explicit development runs.
            config = {test_mode = os.getenv("KOVELIA_TEST_MODE") == "1"},
        }
    end
    return shared_bus
end

function Kovelia:init()
    self.ui.menu:registerToMainMenu(self)
    self:onDispatcherRegisterActions()
    -- A reconnect broadcast while no instance existed leaves the bus offline; ask KOReader.
    if shared_bus then
        shared_bus:reconcileNetwork(function() return require("ui/network/manager"):isConnected() end)
    end
end

function Kovelia:onDispatcherRegisterActions()
    local ok, Dispatcher = pcall(require, "dispatcher")
    if not ok or not Dispatcher then return end
    Dispatcher:registerAction(dispatcher_key("open"), {category = "none", event = "KoveliaOpen",
        title = Config.display_name .. "：打开", general = true})
end

function Kovelia:addToMainMenu(items)
    items[Config.namespace] = {text = Config.display_name, sorting_hint = "more_tools", callback = function()
        self:onKoveliaOpen()
    end}
end

function Kovelia:onKoveliaOpen()
    UIManager:show(require("ui/widget/infomessage"):new{text = Config.display_name .. " 正在重构，界面将在后续阶段提供。"})
    return true
end

-- Lifecycle: forwarded only when the bus exists; nothing is started by an event.
function Kovelia:onSuspend() if shared_bus then shared_bus:onSuspend() end end
function Kovelia:onResume() if shared_bus then shared_bus:onResume() end end
function Kovelia:onNetworkConnected() if shared_bus then shared_bus:onNetworkConnected() end end
function Kovelia:onNetworkDisconnecting() if shared_bus then shared_bus:onNetworkDisconnecting() end end
function Kovelia:onNetworkDisconnected() if shared_bus then shared_bus:onNetworkDisconnected() end end

return Kovelia
