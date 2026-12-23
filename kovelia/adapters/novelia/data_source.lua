-- Novelia implementation of ports/data_source.lua. Every call becomes one `api` or `auth` job on the
-- worker bus; routing, decoding and DTO trimming happen in the worker (tasks/api.lua).
local Capabilities = require("kovelia.adapters.novelia.capabilities")
local Routes = require("kovelia.adapters.novelia.routes")

local Source = {}
Source.__index = Source

-- opts: bus (WorkerBus), capabilities (overrides of Capabilities.DEFAULT)
function Source.new(opts)
    assert(opts.bus, "Novelia DataSource needs the worker bus")
    local self = setmetatable({bus = opts.bus, caps = Capabilities.resolve(opts.capabilities)}, Source)
    local function call(op, endpoint)
        return function(_, params, done, request_opts) return self:_submit(op, endpoint, params, done, request_opts) end
    end
    local function api(endpoint) return call("api", endpoint) end
    self.session = {login = call("auth", "auth_login"), refresh = call("auth", "auth_refresh")}
    self.catalog = {
        webList = api("web_list"), wenkuList = api("wenku_list"), rank = api("web_rank"),
        webDetail = api("web_detail"), wenkuDetail = api("wenku_detail"), chapter = api("web_chapter"),
        exists = function(_, params, done)
            return self:_submit("api", params.kind == "wenku" and "wenku_exist" or "web_exist", params, done)
        end,
        -- Download addresses for the download tasks (Stage 4); no request is made here.
        fileRoute = function(_, params)
            return Routes.build(params.kind == "wenku" and "wenku_file" or "web_file", params)
        end,
    }
    self.favorites = {
        folders = api("favored_folders"),
        list = function(_, params, done)
            return self:_submit("api", params.kind == "wenku" and "favored_wenku_list" or "favored_web_list", params, done)
        end,
        createFolder = api("folder_create"), renameFolder = api("folder_rename"), deleteFolder = api("folder_delete"),
        -- params.folder_id == nil removes the work from favorites (DELETE ignores the folder).
        set = function(_, params, done, request_opts)
            return self:_submit("api", params.folder_id and "favorite_put" or "favorite_delete", params, done, request_opts)
        end,
    }
    self.progress = {
        history = api("history_list"), paused = api("paused_get"), write = api("history_put"),
        remove = api("history_delete"), setPaused = api("paused_set"),
    }
    self.comments = {list = api("comments")}
    return self
end

function Source:sourceId() return "novelia" end
function Source:capabilities() return self.caps end

-- Automatic sync shares the interactive slot but does not need a sub-frame poll.
function Source:_submit(op, endpoint, params, done, opts)
    local payload = {endpoint = endpoint, params = params}
    return self.bus:submit(op, payload, opts, done)
end

return Source
