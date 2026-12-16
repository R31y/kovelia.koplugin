-- Worker composition root (ARCHITECTURE 3.3): registers the declared tasks with their run functions.
-- Stage 2 runs the transport tasks; chapter, pack and cover arrive in Stage 4.
local Specs = require("kovelia.adapters.novelia.tasks.specs")
local Transport = require("kovelia.adapters.novelia.tasks.transport")
local Trust = require("kovelia.adapters.novelia.trust")

local RUN = {
    api = function(ctx, payload)
        if payload.origin == Trust.AUTH then
            return nil, {code = "INVALID_REQUEST", message = "认证请求须使用 auth 任务", retryable = false}
        end
        return Transport.api(ctx, payload)
    end,
    auth = function(ctx, payload)
        payload.origin = Trust.AUTH
        return Transport.api(ctx, payload)
    end,
    wenku_volume = Transport.download,
}

return function(registry, options)
    for name, capacity in pairs(Specs.slots(options)) do registry:slot(name, capacity) end
    for op, spec in pairs(Specs.tasks) do
        registry:register(op, {lane = spec.lane, slot = spec.slot, credentials = spec.credentials,
            exclusive = spec.exclusive, run = assert(RUN[op], "no run function for " .. op)})
    end
end
