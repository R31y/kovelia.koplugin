-- Worker task registry. The worker composition root (a bootstrap module) registers every task the
-- worker can run; core only schedules them. A task declares:
--   lane:        "interactive" | "cover" | "background"   (dispatch priority, in that order)
--   slot:        name of a capacity group shared between tasks (nil = unlimited)
--   credentials: true | false | function(payload) -> boolean
--                Whether the task may read the session token and cookies at all.
--   exclusive:   true for tasks that may change session state (cookie renewal, login): they run one
--                at a time. Read-only token use is not serialized, so a long credentialed download
--                never blocks a foreground request.
--   run:         function(ctx, payload) -> value | nil, err   (runs in a coroutine; may yield via ctx)
local Registry = {}
Registry.__index = Registry

local LANES = {interactive = true, cover = true, background = true}

function Registry.new()
    return setmetatable({tasks = {}, slots = {}}, Registry)
end

-- Capacity of a slot group; tasks naming an undeclared slot fail at registration.
function Registry:slot(name, capacity)
    assert(type(name) == "string" and name ~= "", "slot name required")
    capacity = tonumber(capacity)
    assert(capacity and capacity >= 1 and capacity == math.floor(capacity), "slot capacity must be a positive integer")
    self.slots[name] = capacity
    return self
end

function Registry:register(op, spec)
    assert(type(op) == "string" and op:match("^[%w_]+$"), "task name must be an identifier")
    assert(op ~= "ping", "ping is built in")
    assert(self.tasks[op] == nil, "task registered twice: " .. op)
    assert(type(spec) == "table" and type(spec.run) == "function", "task needs run()")
    local lane = spec.lane or "interactive"
    assert(LANES[lane], "unknown lane " .. tostring(lane))
    assert(spec.slot == nil or self.slots[spec.slot], "undeclared slot " .. tostring(spec.slot))
    local credentials = spec.credentials
    if credentials == nil then credentials = false end
    assert(type(credentials) == "boolean" or type(credentials) == "function", "credentials must be boolean or function")
    assert(spec.exclusive == nil or type(spec.exclusive) == "boolean", "exclusive must be boolean")
    self.tasks[op] = {op = op, lane = lane, slot = spec.slot, credentials = credentials, exclusive = spec.exclusive == true,
        run = spec.run}
    return self
end

function Registry:get(op)
    return self.tasks[op]
end

function Registry:usesCredentials(task, payload)
    local c = task.credentials
    if type(c) == "function" then
        local ok, value = pcall(c, payload)
        return ok and value == true
    end
    return c == true
end

return Registry
