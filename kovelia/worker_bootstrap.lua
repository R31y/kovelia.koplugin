-- Worker composition root (ARCHITECTURE 3.3): registers the declared tasks with their run functions.
-- api/auth take endpoint IDs (Stage 3); chapter, pack and cover arrive in Stage 4.
local Specs = require("kovelia.adapters.novelia.tasks.specs")
local Transport = require("kovelia.adapters.novelia.tasks.transport")
local Api = require("kovelia.adapters.novelia.tasks.api")
local Trust = require("kovelia.adapters.novelia.trust")

local RUN = {
    api = function(ctx, payload) return Api.run(ctx, payload, Trust.API) end,
    auth = function(ctx, payload) return Api.run(ctx, payload, Trust.AUTH) end,
    wenku_volume = Transport.download,
}

return function(registry, options)
    for name, capacity in pairs(Specs.slots(options)) do registry:slot(name, capacity) end
    for op, spec in pairs(Specs.tasks) do
        registry:register(op, {lane = spec.lane, slot = spec.slot, credentials = spec.credentials,
            exclusive = spec.exclusive, run = assert(RUN[op], "no run function for " .. op)})
    end
end
