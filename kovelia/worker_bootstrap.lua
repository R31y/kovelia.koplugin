-- Worker composition root (ARCHITECTURE 3.3): registers the tasks the worker can run.
-- Slots: one background slot shared by chapter and pack, one for wenku volumes, and a cover slot
-- sized for the device (options.cover_slots: 2 on Paperwhite, 3 on Scribe).
-- Stage 2 registers the transport tasks; chapter, pack and cover arrive in Stage 3 and 4.
local Transport = require("kovelia.adapters.novelia.tasks.transport")
local Trust = require("kovelia.adapters.novelia.trust")

return function(registry, options)
    local cover_slots = math.max(1, math.min(tonumber(options.cover_slots) or 2, 4))
    registry:slot("background", 1):slot("volume", 1):slot("cover", cover_slots)
    registry:register("api", {
        lane = "interactive",
        -- Authentication-host requests may renew cookies, so they run one at a time.
        credentials = function(payload) return payload.anonymous ~= true end,
        exclusive = false,
        run = function(ctx, payload)
            if payload.origin == Trust.AUTH then return nil, {code = "INVALID_REQUEST", message = "认证请求须使用 auth 任务", retryable = false} end
            return Transport.api(ctx, payload)
        end,
    })
    registry:register("auth", {
        lane = "interactive",
        credentials = true,
        exclusive = true,
        run = function(ctx, payload)
            payload.origin = Trust.AUTH
            return Transport.api(ctx, payload)
        end,
    })
    registry:register("wenku_volume", {
        lane = "background",
        slot = "volume",
        credentials = true,
        run = Transport.download,
    })
end
