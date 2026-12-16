-- Stage 1 shell: proves the renamed package loads in KOReader. Screens arrive in Stage 5.
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local Config = require("kovelia.core.config")

local Kovelia = WidgetContainer:extend{name = Config.namespace, is_doc_only = false}

function Kovelia:init()
    self.ui.menu:registerToMainMenu(self)
end

function Kovelia:addToMainMenu(items)
    items[Config.namespace] = {text = Config.display_name, sorting_hint = "more_tools", callback = function()
        UIManager:show(require("ui/widget/infomessage"):new{text = Config.display_name .. " 正在重构，界面将在后续阶段提供。"})
    end}
end

return Kovelia
