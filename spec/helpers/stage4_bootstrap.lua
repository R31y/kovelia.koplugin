-- The P4 control uses the download worker's libcrypto binding and excludes file I/O, like the sink.
local production = require("kovelia.worker_bootstrap")
local Hash = require("kovelia.core.infra.hash")
local now = require("kovelia.core.infra.telemetry").monotonicNow

local function hash_sample(path)
    assert(Hash.backend().sha256 == "libcrypto")
    local file = assert(io.open(path, "rb"))
    local digest, elapsed, buffered = Hash.newSha256(), 0, 0
    while true do
        local chunk = file:read(262144)
        if not chunk then break end
        local start = now()
        digest:update(chunk)
        elapsed = elapsed + (now() - start)
        -- Do not retain a volume of temporary strings until the worker's end-of-task GC.
        buffered = buffered + #chunk
        if buffered >= 4 * 1024 * 1024 then
            collectgarbage("collect")
            buffered = 0
        end
    end
    file:close()
    local start = now()
    local sha256 = digest:finish()
    return sha256, (elapsed + (now() - start)) * 1000
end

return function(registry, options)
    production(registry, options)
    -- A separate reference job may land on a replacement worker after a heavy download.
    local volume = registry:get("wenku_volume")
    local download = volume.run
    volume.run = function(ctx, payload)
        local res, err = download(ctx, payload)
        if res and payload.p4_control then
            local start = now()
            res.control_sha256, res.libcrypto_sha256_ms = hash_sample(res.path)
            res.control_s = now() - start
        end
        return res, err
    end
end
