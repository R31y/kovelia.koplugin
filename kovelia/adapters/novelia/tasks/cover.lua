-- Worker task `cover` (ARCHITECTURE 3.3): a public cover image fetched anonymously, decoded, scaled
-- and stored as a ZSTD-compressed BB8 block in this job's staging directory.
local Hash = require("kovelia.core.infra.hash")
local CoverCodec = require("kovelia.core.infra.cover_codec")
local Trust = require("kovelia.adapters.novelia.trust")

local Cover = {}

-- payload: url, max_w, max_h
function Cover.run(ctx, payload)
    local key, ke = CoverCodec.key(payload.url)
    local test = ctx.testMode() and ctx.options.test_origin
    if not key and not (test and type(payload.url) == "string" and payload.url:sub(1, #test + 1) == test .. "/") then
        return nil, ke
    end
    key = key or Hash.sha256(payload.url)
    local http = ctx.http{origins = {}, user_agent = Trust.USER_AGENT, asset_test_origin = test or nil}
    local asset, ae = http:fetchAsset(payload.url, {max_bytes = 16 * 1024 * 1024, allow_webp = true, timeout = 30})
    if not asset then return nil, ae end
    local stats = {decode_attempts = 0, decode_successes = 0}
    local encoded, ee = CoverCodec.encode(asset.body, asset.mime, {max_w = payload.max_w, max_h = payload.max_h, stats = stats})
    asset = nil -- luacheck: ignore 311 (release the source bytes before staging)
    local path, err
    if encoded then path, err = ctx.stage("cover.zst", encoded.bytes) else err = ee end
    if not path then
        err.decode_attempts, err.decode_successes = stats.decode_attempts, stats.decode_successes
        return nil, err
    end
    return {decode_attempts = stats.decode_attempts, decode_successes = stats.decode_successes,
        url = payload.url, cover_key = key, variant = payload.variant or CoverCodec.VARIANT, w = encoded.w,
        h = encoded.h, bb_type = encoded.bb_type, stride = encoded.stride, decoded_bytes = encoded.decoded_bytes,
        zstd_bytes = #encoded.bytes, sha256 = Hash.sha256(encoded.bytes), path = path}
end

return Cover
