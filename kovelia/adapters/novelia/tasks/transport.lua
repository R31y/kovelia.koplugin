-- Worker-side transport tasks shared by every Novelia request. Stage 3 adds endpoint IDs and DTO
-- trimming on top of `api`; Stage 4 builds wenku volume URLs and verification on top of `download`.
local Jar = require("kovelia.core.infra.cookiejar")
local Hash = require("kovelia.core.infra.hash")
local Trust = require("kovelia.adapters.novelia.trust")

local Transport = {}

local MAX_VOLUME_BYTES = 256 * 1024 * 1024
local VOLUME_TIMEOUT = 900

local function client(ctx, payload)
    local test = ctx.testMode()
    local jar
    if payload.origin == Trust.AUTH then
        local session = ctx.session()
        jar = Jar.new(session and session.cookies or {}, {domains = Trust.COOKIE_DOMAINS, test_mode = test})
    end
    return ctx.http{origins = Trust.origins(ctx.options, test), jar = jar, user_agent = Trust.USER_AGENT,
        timeout = payload.timeout}, jar
end

-- payload: origin, path, method, body, headers, anonymous, timeout, accept_statuses
function Transport.api(ctx, payload)
    local http, jar = client(ctx, payload)
    local accept
    for _, status in ipairs(type(payload.accept_statuses) == "table" and payload.accept_statuses or {}) do
        accept = accept or {}
        accept[tonumber(status)] = true
    end
    local res, err = http:request{origin = payload.origin, path = payload.path, method = payload.method,
        body = payload.body, headers = payload.headers, anonymous = payload.anonymous == true, accept = accept}
    if not res then return nil, err end
    local out = {status = res.status, body = res.body or "", content_type = res.headers["content-type"],
        final_path = res.final_path, reused = res.reused == true, wire_bytes = res.wire_bytes,
        decoded_bytes = res.decoded_bytes}
    if jar then
        out.cookies = jar:snapshot()
        ctx.setCookies(out.cookies)
    end
    return out
end

-- Streams a large credentialed file into this job's staging directory while hashing it.
-- payload: path, timeout (default 900 s), max_bytes (default 256 MiB)
function Transport.download(ctx, payload)
    local target, pe = ctx.stagePath("download.part")
    if not target then return nil, pe end
    local file = io.open(target, "wb")
    if not file then return nil, {code = "DISK_FULL", message = "无法创建下载文件", retryable = false} end
    -- sha256_s: time spent hashing inside the stream (P4 reports it on its own).
    local digest, size, hash_s = Hash.newSha256(), 0, 0
    local now = require("kovelia.core.infra.telemetry").monotonicNow
    local http = client(ctx, {origin = Trust.API, timeout = tonumber(payload.timeout) or VOLUME_TIMEOUT})
    local res, err = http:request{origin = Trust.API, path = payload.path, allow_gzip = false,
        max_bytes = math.min(tonumber(payload.max_bytes) or MAX_VOLUME_BYTES, MAX_VOLUME_BYTES),
        sink = function(chunk)
            local ok = file:write(chunk)
            if not ok then return nil, {code = "DISK_FULL", message = "存储空间不足", retryable = false} end
            size = size + #chunk
            local h0 = now()
            digest:update(chunk)
            hash_s = hash_s + (now() - h0)
            return true
        end}
    local closed = file:close()
    if not res or not closed then
        os.remove(target)
        return nil, err or {code = "DISK_FULL", message = "写入下载文件失败", retryable = false}
    end
    local h0 = now()
    local sha256 = digest:finish()
    hash_s = hash_s + (now() - h0)
    return {path = target, bytes = size, sha256 = sha256, sha256_s = hash_s, content_type = res.headers["content-type"],
        content_disposition = res.headers["content-disposition"], final_path = res.final_path}
end

return Transport
