-- Fixture tasks for the Stage 2 worker tests: scheduler, staging, cancellation and crash recovery
-- without any network. `specs` gives lanes to the parent bus; `register` adds them to a registry.
local Telemetry = require("kovelia.core.infra.telemetry")
local Transport = require("kovelia.adapters.novelia.tasks.transport")
local Trust = require("kovelia.adapters.novelia.trust")

local Fixtures = {}

Fixtures.specs = {
    echo = {lane = "interactive"},
    big = {lane = "interactive"},
    hog = {lane = "interactive"},
    wrapped = {lane = "background"},
    finishes = {lane = "background"},
    stage_file = {lane = "interactive"},
    slow = {lane = "background", slot = "background"},
    slow_fg = {lane = "interactive", slot = "foreground"},
    crash = {lane = "interactive"},
    token_probe = {lane = "interactive", credentials = true},
    no_token_probe = {lane = "interactive", credentials = false},
    -- Raw-path transport (production `api`/`auth` take endpoint IDs only).
    raw_api = {lane = "interactive", slot = "foreground", credentials = true},
    raw_auth = {lane = "interactive", slot = "foreground", credentials = true, exclusive = true},
    -- Raw-path download (production wenku_volume takes a volume and a profile).
    raw_download = {lane = "background", slot = "volume", credentials = true},
}

local function wait(ctx, payload)
    assert(ctx.stage("partial.bin", "partial"))
    local deadline = Telemetry.monotonicNow() + (tonumber(payload.seconds) or 3600)
    while Telemetry.monotonicNow() < deadline do
        local ok, e = ctx.yield(Telemetry.monotonicNow() + 0.2)
        if not ok then return nil, e end
    end
    return {done = true}
end

local RUN = {
    echo = function(_, payload) return {echo = payload.value} end,
    -- A result well over the 48 KiB frame threshold: travels as staged JSON.
    big = function(_, payload)
        local items = {}
        for i = 1, tonumber(payload.count) or 4000 do items[i] = {id = i, title = "第 " .. i .. " 话 合成标题"} end
        return {items = items}
    end,
    -- Runs for `seconds` without ever yielding, so requests sent meanwhile stay unread in the pipe, and
    -- keeps what it allocated: the worker's heap stays above its start and it recycles once idle.
    hog = function(_, payload)
        local deadline, kept = Telemetry.monotonicNow() + (tonumber(payload.seconds) or 0.5), {}
        while Telemetry.monotonicNow() < deadline do
            for _ = 1, 1000 do kept[#kept + 1] = {#kept, "x" .. #kept} end
        end
        Fixtures.retained = kept
        return {items = #kept}
    end,
    -- Yields until `seconds` pass; a refused yield (cancellation) becomes its own plain CANCELLED, the
    -- way the EPUB writer and the archive check report it.
    wrapped = function(ctx, payload)
        local deadline = Telemetry.monotonicNow() + (tonumber(payload.seconds) or 30)
        while Telemetry.monotonicNow() < deadline do
            if not ctx.yield(Telemetry.monotonicNow() + 0.05) then
                return nil, {code = "CANCELLED", message = "已取消", retryable = false}
            end
        end
        return {done = true}
    end,
    -- Like a chapter whose last illustration is cut off: a refused yield is treated as a missing part and
    -- the task returns a result anyway.
    finishes = function(ctx, payload)
        local deadline = Telemetry.monotonicNow() + (tonumber(payload.seconds) or 30)
        while Telemetry.monotonicNow() < deadline do
            if not ctx.yield(Telemetry.monotonicNow() + 0.05) then return {complete = false} end
        end
        return {complete = true}
    end,
    stage_file = function(ctx, payload)
        local path, e = ctx.stage("payload.bin", string.rep("k", tonumber(payload.bytes) or 1024))
        if not path then return nil, e end
        return {path = path}
    end,
    raw_api = function(ctx, payload) return Transport.api(ctx, payload) end,
    raw_auth = function(ctx, payload)
        payload.origin = Trust.AUTH
        return Transport.api(ctx, payload)
    end,
    raw_download = Transport.download,
    slow = wait,
    slow_fg = wait,
    crash = function(ctx)
        assert(ctx.stage("orphan.bin", "orphan"))
        os.exit(3)
    end,
    token_probe = function(ctx)
        local s = ctx.session()
        return {has_token = s ~= nil and s.token ~= nil, token_len = s and s.token and #s.token or 0}
    end,
    no_token_probe = function(ctx)
        local probe = ctx.http{origins = {}}
        return {session_visible = ctx.session() ~= nil, http_token = probe.token ~= nil}
    end,
}

function Fixtures.register(registry)
    for op, spec in pairs(Fixtures.specs) do
        registry:register(op, {lane = spec.lane, slot = spec.slot, credentials = spec.credentials or false,
            exclusive = spec.exclusive, run = RUN[op]})
    end
end

return Fixtures
