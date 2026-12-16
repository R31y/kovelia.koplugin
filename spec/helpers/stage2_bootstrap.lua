-- Test worker composition root: the production tasks plus fixtures that exercise the scheduler,
-- staging, cancellation and crash recovery without any network.
local production = require("kovelia.worker_bootstrap")

return function(registry, options)
    production(registry, options)
    registry:register("echo", {run = function(_, payload) return {echo = payload.value} end})
    -- A result well over the 48 KiB frame threshold: travels as staged JSON.
    registry:register("big", {run = function(_, payload)
        local items = {}
        for i = 1, tonumber(payload.count) or 4000 do items[i] = {id = i, title = "第 " .. i .. " 话 合成标题"} end
        return {items = items}
    end})
    -- Writes a staged file and returns its path.
    registry:register("stage_file", {run = function(ctx, payload)
        local path, e = ctx.stage("payload.bin", string.rep("k", tonumber(payload.bytes) or 1024))
        if not path then return nil, e end
        return {path = path}
    end})
    -- Waits cooperatively until cancelled (or for payload.seconds), leaving a staged file behind.
    registry:register("slow", {lane = "background", slot = "background", run = function(ctx, payload)
        assert(ctx.stage("partial.bin", "partial"))
        local deadline = os.time() + (tonumber(payload.seconds) or 3600)
        while os.time() < deadline do
            local ok, e = ctx.yield(require("kovelia.core.infra.telemetry").monotonicNow() + 0.2)
            if not ok then return nil, e end
        end
        return {done = true}
    end})
    registry:register("crash", {run = function(ctx)
        assert(ctx.stage("orphan.bin", "orphan"))
        os.exit(3)
    end})
    registry:register("token_probe", {credentials = true, run = function(ctx)
        local s = ctx.session()
        return {has_token = s ~= nil and s.token ~= nil, token_len = s and s.token and #s.token or 0}
    end})
    registry:register("no_token_probe", {credentials = false, run = function(ctx)
        return {session_visible = ctx.session() ~= nil}
    end})
end
