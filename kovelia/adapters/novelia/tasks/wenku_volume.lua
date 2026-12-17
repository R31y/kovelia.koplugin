-- Worker task `wenku_volume` (ARCHITECTURE 3.3, 8): one wenku volume for an effective profile.
-- Streamed to the staging directory while hashed (one download pass), then read back once by
-- wenku_verify. Any failure removes the staged file; nothing unverified is returned.
local Routes = require("kovelia.adapters.novelia.routes")
local Transport = require("kovelia.adapters.novelia.tasks.transport")
local Verify = require("kovelia.adapters.novelia.wenku_verify")
local Telemetry = require("kovelia.core.infra.telemetry")

local Volume = {}

-- payload: novel_id, volume_id, profile (effective, wenku), timeout
function Volume.run(ctx, payload)
    local route, re = Routes.build("wenku_file", {novel_id = payload.novel_id, volume_id = payload.volume_id,
        profile = payload.profile})
    if not route then return nil, re end
    local t0 = Telemetry.monotonicNow()
    local res, de = Transport.download(ctx, {path = route.path, timeout = payload.timeout})
    if not res then return nil, de end
    local t1 = Telemetry.monotonicNow()
    local verified, ve = Verify.file(res.path, payload.volume_id, res.content_type, function() return ctx.yield() end)
    if not verified then
        os.remove(res.path)
        return nil, ve
    end
    local t2 = Telemetry.monotonicNow()
    return {path = res.path, bytes = res.bytes, sha256 = res.sha256, format = verified.format,
        members = verified.members, expanded_bytes = verified.expanded_bytes, filename = route.filename,
        download_s = t1 - t0, verify_s = t2 - t1}
end

return Volume
