-- Declarations of every Novelia worker task (ARCHITECTURE 3.3), shared by both sides of the bus:
-- the worker registers them with their run functions; the parent takes each task's lane from here,
-- so polling cadence and lane cancellation always agree with worker-side dispatch.
local Specs = {}

-- foreground: one interactive request at a time; background: chapter and pack share one slot;
-- volume: one wenku download; cover: 2 on Paperwhite, 3 on Scribe.
function Specs.slots(options)
    local cover = math.max(1, math.min(tonumber(options and options.cover_slots) or 2, 4))
    return {foreground = 1, background = 1, volume = 1, cover = cover}
end

Specs.tasks = {
    api = {lane = "interactive", slot = "foreground",
        credentials = function(payload) return payload.anonymous ~= true end},
    -- Requests to the authentication host may renew cookies, so they also run exclusively.
    auth = {lane = "interactive", slot = "foreground", credentials = true, exclusive = true},
    wenku_volume = {lane = "background", slot = "volume", credentials = true},
    -- Chapter text is public: no credentials. chapter and pack share the background slot.
    chapter = {lane = "background", slot = "background", credentials = false},
    pack = {lane = "background", slot = "background", credentials = false},
    cover = {lane = "cover", slot = "cover", credentials = false},
    -- Decoration of a list on screen, like its covers: behind user requests, public data.
    points = {lane = "cover", slot = "cover", credentials = false},
}

function Specs.lanes(extra)
    local out = {}
    for op, spec in pairs(Specs.tasks) do out[op] = spec.lane end
    for op, spec in pairs(extra or {}) do out[op] = spec.lane end
    return out
end

return Specs
