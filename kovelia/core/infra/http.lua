-- Site-independent HTTP client over Http11 with named trust origins.
-- Every origin declares how it may be authenticated:
--   auth = "bearer": Authorization: Bearer <token> only on paths under bearer_prefix; once a
--                    redirect leaves that prefix the token is dropped for the rest of the chain.
--   auth = "cookie": the cookie jar (whose domain policy belongs to the caller) is sent and updated.
--   auth = "none":   no credentials ever.
-- Redirects must stay on the same origin; one monotonic deadline covers the whole chain.
-- Public assets (fetchAsset) are anonymous, resolved only to public addresses and pinned to them.
local Jar = require("kovelia.core.infra.cookiejar")
local Http11 = require("kovelia.core.infra.http11")
local Telemetry = require("kovelia.core.infra.telemetry")

local Http = {}
Http.__index = Http

local DEFAULT_TIMEOUT = 30
local MAX_REDIRECTS = 4
local ERROR_EXCERPT = 512

local function err(code, message, retryable)
    return nil, {code = code, message = message, retryable = retryable or false}
end

local function default_clock()
    return Telemetry.monotonicNow() or Telemetry.now()
end

-- https://host[:port] in production; http://127.0.0.1:<port> only in test mode.
local function valid_origin(url, test_mode)
    if type(url) ~= "string" then return false end
    if url:match("^https://[%w%.%-]+$") and url:find("%.") then return true end
    return test_mode == true and url:match("^http://127%.0%.0%.1:%d+$") ~= nil
end

Http.hostnameMatches = Http11.hostnameMatches

-- opts.origins: name -> {url, auth = "bearer"|"cookie"|"none", bearer_prefix = "/api/"}
-- opts.rate_limits: shared table scope -> monotonic time until which that scope is throttled.
function Http.new(opts)
    opts = opts or {}
    local origins = {}
    for name, o in pairs(opts.origins or {}) do
        assert(valid_origin(o.url, opts.test_mode), "Origin not allowed: " .. tostring(name))
        assert(o.auth == "bearer" or o.auth == "cookie" or o.auth == "none", "Unknown auth mode for " .. tostring(name))
        assert(o.auth ~= "bearer" or (type(o.bearer_prefix) == "string" and o.bearer_prefix:match("^/.*/$")),
            "Bearer origins need a /prefix/")
        origins[name] = {url = o.url, auth = o.auth, bearer_prefix = o.bearer_prefix,
            host = o.url:match("^https?://([^:/]+)"), secure = o.url:match("^https:") ~= nil}
    end
    return setmetatable({
        origins = origins,
        test_mode = opts.test_mode == true,
        token = opts.token,
        jar = opts.jar or Jar.new(),
        user_agent = opts.user_agent or "KOReader",
        cafile = opts.cafile,
        keep_alive = opts.keep_alive ~= false,
        allow_gzip = opts.allow_gzip ~= false,
        pool = opts.pool,
        clock = opts.clock or default_clock,
        is_cancelled = opts.is_cancelled,
        on_wait = opts.on_wait,
        default_timeout = tonumber(opts.timeout) or DEFAULT_TIMEOUT,
        min_interval = tonumber(opts.min_interval) or 0,
        last_request = opts.last_request or {},
        rate_limits = opts.rate_limits or {},
        transport = opts.transport,
        -- Test mode only: a loopback origin that stands in for public image hosts.
        asset_test_origin = opts.test_mode == true and type(opts.asset_test_origin) == "string"
            and opts.asset_test_origin:match("^http://127%.0%.0%.1:%d+$") or nil,
    }, Http)
end

function Http:setToken(token) self.token = token end

-- Scope names rate limits so credentialed limits can be dropped on account change.
function Http.rateScope(origin_name, credentialed)
    return (credentialed and "auth:" or "anon:") .. origin_name
end

local function retry_after(headers, now)
    local raw = headers and (headers["retry-after"] or headers["Retry-After"]) or ""
    local delay = tonumber(raw)
    if not delay then
        local date = Jar.parseHttpDate(raw)
        if date then delay = date - os.time() end
    end
    return now + math.max(1, math.min(delay or 60, 86400))
end

function Http:_send(options)
    if self.transport then return self.transport(options) end
    return Http11.request{
        url = options.url, method = options.method, headers = options.headers, body = options.body,
        cafile = self.cafile, connect_ip = options.connect_ip,
        keep_alive = self.keep_alive, allow_gzip = options.allow_gzip,
        allow_raw_unknown_encoding = options.allow_raw_unknown_encoding == true,
        pool = self.pool, lane = options.lane,
        max_bytes = options.max_bytes, deadline = options.deadline, sink = options.sink,
        clock = self.clock, is_cancelled = self.is_cancelled, on_wait = self.on_wait,
    }
end

function Http:_pace(origin_name, deadline)
    if self.min_interval <= 0 then return true end
    local last = self.last_request[origin_name]
    local now = self.clock()
    if last and now - last < self.min_interval then
        local wake = last + self.min_interval
        if wake > deadline then return err("TIMEOUT", "等待网站响应超时，请稍后重试", true) end
        if self.on_wait then
            local ok, e = self.on_wait(nil, false, false, wake)
            if not ok then return nil, e or {code = "CANCELLED", message = "请求已取消", retryable = false} end
        else
            require("socket").sleep(wake - now)
        end
    end
    self.last_request[origin_name] = self.clock()
    return true
end

local function status_error(status, body)
    local excerpt = type(body) == "string" and body:sub(1, ERROR_EXCERPT) or ""
    local challenge = excerpt:find("<title>Just a moment", 1, true) or excerpt:find("cf-chl-", 1, true)
        or excerpt:find("challenge-form", 1, true)
    local code, message, retryable
    if challenge and (status == 403 or status == 503) then
        code, message = "CHALLENGE_REQUIRED", "网站要求人工验证，请稍后在浏览器中打开网站"
    elseif status == 401 then
        code, message = "AUTH_REQUIRED", "登录已过期，请重新登录"
    elseif status == 403 then
        code, message = "FORBIDDEN", "没有权限查看此内容"
    elseif status == 404 then
        code, message = "NOT_FOUND", "内容不存在或已删除"
    elseif status >= 500 then
        code, message, retryable = "SERVER_ERROR", "网站暂时无法使用", true
    else
        code, message = "HTTP_ERROR", "网站响应异常"
    end
    -- Novelia reports errors as plain text; the adapter maps body to a message.
    return nil, {code = code, message = message, retryable = retryable == true, status = status, body = excerpt}
end

-- opts: origin (name), path, method, headers, body, anonymous, timeout, max_bytes, sink,
-- allow_gzip, accept (set of extra success statuses, e.g. {[204] = true}).
function Http:request(opts)
    opts = opts or {}
    local origin = self.origins[opts.origin]
    if not origin then return err("INVALID_URL", "未配置的请求来源") end
    local path = opts.path
    if type(path) ~= "string" or path:sub(1, 1) ~= "/" or path:sub(1, 2) == "//" or path:find("[%z\r\n\\%s]") then
        return err("INVALID_URL", "无效的站内路径")
    end
    local credentialed = not opts.anonymous and origin.auth ~= "none"
    local scope = Http.rateScope(opts.origin, credentialed)
    local now = self.clock()
    local limited = self.rate_limits[scope]
    if limited and now < limited then
        local _, e = err("RATE_LIMITED", "网站要求稍后重试", true)
        e.retry_until, e.rate_scope = limited, scope
        return nil, e
    end
    local deadline = now + (tonumber(opts.timeout) or self.default_timeout)
    local headers = {["User-Agent"] = self.user_agent}
    for k, v in pairs(opts.headers or {}) do
        local lk = tostring(k):lower()
        if lk == "authorization" or lk == "cookie" or lk == "host" or lk == "connection" or lk == "content-length" then
            return err("INVALID_HEADER", "不允许手动指定请求头：" .. tostring(k))
        end
        headers[k] = v
    end
    local method = (opts.method or "GET"):upper()
    local body = opts.body
    local bearer = credentialed and origin.auth == "bearer" and type(self.token) == "string" and self.token ~= "" and self.token or nil
    local allow_gzip = opts.allow_gzip
    if allow_gzip == nil then allow_gzip = self.allow_gzip end
    for hop = 0, MAX_REDIRECTS do
        local paced, pe = self:_pace(opts.origin, deadline)
        if not paced then return nil, pe end
        if bearer and path:sub(1, #origin.bearer_prefix) == origin.bearer_prefix then
            headers.Authorization = "Bearer " .. bearer
        else
            -- Sticky: a chain that left the API prefix never gets the token back.
            headers.Authorization, bearer = nil, nil
        end
        if credentialed and origin.auth == "cookie" then
            local cookie = self.jar:header(origin.host, path, origin.secure)
            headers.Cookie = cookie ~= "" and cookie or nil
        else
            headers.Cookie = nil
        end
        local response, e = self:_send{url = origin.url .. path, method = method, body = body, headers = headers,
            lane = credentialed and "auth" or "anon", deadline = deadline, max_bytes = opts.max_bytes,
            sink = opts.sink, allow_gzip = allow_gzip}
        if not response then return nil, e end
        if credentialed and origin.auth == "cookie" then self.jar:receive(response.headers or {}, origin.host, path) end
        local status = response.status
        if status == 301 or status == 302 or status == 303 or status == 307 or status == 308 then
            local location = response.headers.location
            if type(location) ~= "string" or hop == MAX_REDIRECTS then return err("REDIRECT_REJECTED", "网站重定向异常") end
            if location:sub(1, #origin.url + 1) == origin.url .. "/" then location = location:sub(#origin.url + 1) end
            if location:sub(1, 1) ~= "/" or location:sub(1, 2) == "//" or location:find("[%z\r\n\\%s]") then
                return err("REDIRECT_REJECTED", "已拒绝跨站重定向")
            end
            if method ~= "GET" and method ~= "HEAD" and status ~= 303 then
                return err("WRITE_UNCERTAIN", "写入后被重定向，需要先读回确认")
            end
            if status == 303 then method, body = "GET", nil end
            path = location
        elseif status == 429 then
            local until_t = retry_after(response.headers, self.clock())
            self.rate_limits[scope] = math.max(self.rate_limits[scope] or 0, until_t)
            local _, re = err("RATE_LIMITED", "网站限制请求频率", true)
            re.retry_until, re.rate_scope = until_t, scope
            return nil, re
        elseif (status >= 200 and status < 300 and (status == 200 or status == 206 or (opts.accept and opts.accept[status]))) then
            response.final_path = path
            return response
        else
            return status_error(status, response.body)
        end
    end
end

function Http.isPublicAddress(ip)
    if type(ip) ~= "string" then return false end
    local a, b, c, d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if a then
        a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
        if a > 255 or b > 255 or c > 255 or d > 255 then return false end
        if a == 0 or a == 10 or a == 127 or a >= 224 or (a == 100 and b >= 64 and b <= 127)
            or (a == 169 and b == 254) or (a == 172 and b >= 16 and b <= 31) or (a == 192 and (b == 168 or b == 0))
            or (a == 198 and (b == 18 or b == 19 or (b == 51 and c == 100))) or (a == 203 and b == 0 and c == 113)
            or (a == 192 and b == 88 and c == 99) then return false end
        return true
    end
    -- Only global-unicast IPv6, no embedded IPv4/mapped/zone addresses.
    if ip:find("[%.%%]") or not ip:match("^[%x:]+$") then return false end
    local first = ip:match("^(%x+):")
    local n = first and tonumber(first, 16)
    return n ~= nil and n >= 8192 and n <= 16383 and n ~= 8194 and not ip:lower():match("^2001:db8:") and not ip:lower():match("^2001:0*:")
end

local function asset_target(url)
    if type(url) ~= "string" or #url > 4096 or url:find("[%z\r\n%s\\]") then return nil end
    local host, path = url:match("^https://([%w%.%-]+)(/.*)$")
    if not host or not host:find("%.") or host:match("^%d+[%d%.]*$") or host:find("%.%.") or host:sub(1, 1) == "." then return nil end
    return host:lower(), path
end

-- Anonymous public image download. opts: max_bytes, allow_webp, timeout, resolve (DNS override for tests).
function Http:fetchAsset(url, opts)
    opts = opts or {}
    local max_bytes = math.min(tonumber(opts.max_bytes) or 8388608, 16777216)
    local deadline = self.clock() + (tonumber(opts.timeout) or self.default_timeout)
    local resolve = opts.resolve or function(host) return require("socket").dns.getaddrinfo(host) end
    local test = self.asset_test_origin
    for hop = 0, MAX_REDIRECTS do
        if test and url:sub(1, #test + 1) == test .. "/" then
            local r, e = self:_send{url = url, method = "GET", lane = "asset", headers = {["User-Agent"] = self.user_agent},
                allow_gzip = false, max_bytes = max_bytes, deadline = deadline}
            if not r then return nil, e end
            return Http._assetResult(r, opts)
        end
        -- Image hosts serve raw UTF-8 paths; send them percent-encoded.
        url = url:gsub("[\128-\255 ]", function(ch) return string.format("%%%02X", ch:byte()) end)
        local host, path = asset_target(url)
        if not host then return err("UNSAFE_ASSET_URL", "图片地址必须是公开的 HTTPS 主机") end
        local addresses = resolve(host)
        if not addresses or #addresses == 0 then return err("NETWORK_OFFLINE", "无法解析图片主机", true) end
        for _, address in ipairs(addresses) do
            if not Http.isPublicAddress(address.addr) then return err("UNSAFE_ASSET_URL", "图片主机解析到非公开地址") end
        end
        local r, e = self:_send{url = "https://" .. host .. path, method = "GET", connect_ip = addresses[1].addr,
            lane = "asset", headers = {["User-Agent"] = self.user_agent, ["Accept-Encoding"] = "identity"},
            allow_gzip = false, allow_raw_unknown_encoding = true, max_bytes = max_bytes, deadline = deadline}
        if not r then return nil, e end
        if r.status == 301 or r.status == 302 or r.status == 303 or r.status == 307 or r.status == 308 then
            if hop == MAX_REDIRECTS then return err("REDIRECT_REJECTED", "图片重定向过多") end
            local location = r.headers.location
            if type(location) ~= "string" then return err("REDIRECT_REJECTED", "图片重定向不正确") end
            if location:sub(1, 1) == "/" and location:sub(1, 2) ~= "//" then location = "https://" .. host .. location end
            url = location
        elseif r.status ~= 200 then
            -- Permanent 4xx statuses (except 408/429) will not succeed on automatic retry.
            local _, ae = err("ASSET_FAILED", "图片下载失败", r.status >= 500 or r.status == 408 or r.status == 429)
            ae.status = r.status
            if r.status == 429 then
                ae.retry_until, ae.rate_scope = retry_after(r.headers, self.clock()), "anon:asset:" .. host
            end
            return nil, ae
        else
            return Http._assetResult(r, opts)
        end
    end
end

-- Image hosts often label files application/octet-stream; the file signature decides.
function Http._assetResult(r, opts)
    if r.status ~= 200 then
        local _, ae = err("ASSET_FAILED", "图片下载失败", r.status >= 500 or r.status == 408 or r.status == 429)
        ae.status = r.status
        return nil, ae
    end
    local mime = (r.headers["content-type"] or ""):match("^([^;]+)")
    local body = r.body or ""
    local kind
    if body:sub(1, 8) == "\137PNG\13\10\26\10" then kind = "image/png"
    elseif body:sub(1, 3) == "\255\216\255" then kind = "image/jpeg"
    elseif body:sub(1, 6) == "GIF87a" or body:sub(1, 6) == "GIF89a" then kind = "image/gif"
    elseif opts.allow_webp and body:sub(1, 4) == "RIFF" and body:sub(9, 12) == "WEBP" then kind = "image/webp" end
    if not kind or (mime and mime:match("^text/")) then return err("INVALID_ASSET", "图片格式不支持") end
    return {body = body, mime = kind}
end

return Http
