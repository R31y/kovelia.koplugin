-- Worker task `api` / `auth` (ARCHITECTURE 3.3): endpoint ID + parameters in, trimmed record out.
-- The route is built, sent, decoded and mapped here, so the parent never decodes a large response.
-- Errors carry the server's plain-text reason; a write whose outcome is unknown is marked uncertain.
local JsonFast = require("kovelia.core.infra.json_fast")
local Telemetry = require("kovelia.core.infra.telemetry")
local Errors = require("kovelia.core.domain.errors")
local Routes = require("kovelia.adapters.novelia.routes")
local Models = require("kovelia.adapters.novelia.models")
local Transport = require("kovelia.adapters.novelia.tasks.transport")
local Trust = require("kovelia.adapters.novelia.trust")

local Api = {}

-- Transport failures after a write may have been sent leave its outcome unknown.
local DEFINITE = {INVALID_REQUEST = true, INVALID_URL = true, INVALID_HEADER = true, RATE_LIMITED = true,
    AUTH_REQUIRED = true, FORBIDDEN = true, NOT_FOUND = true, HTTP_ERROR = true, SERVER_ERROR = true,
    CHALLENGE_REQUIRED = true, TLS_UNAVAILABLE = true, TLS_VERIFY_FAILED = true, SUSPENDED = true}

local function decode_json(raw)
    return (JsonFast.decode(raw))
end

local function server_error(err, route)
    -- lifecycle: cancelled by suspend, network loss or account change (not a failed connection).
    local out = {code = err.code, message = err.message, retryable = err.retryable == true, status = err.status,
        lifecycle = err.lifecycle}
    -- Upstream reasons are plain Chinese text ("小说不存在", "收藏夹最多只能创建20个"). Answers of the
    -- authentication host are not shown: they may echo the submitted credentials.
    local reason = type(err.body) == "string" and err.body:match("^%s*(.-)%s*$") or ""
    if route.origin ~= Trust.AUTH and reason ~= "" and #reason <= 200 and not reason:find("<", 1, true)
        and err.status and err.status < 500 then
        out.message = reason
    end
    if err.code == "RATE_LIMITED" and type(err.retry_until) == "number" then
        out.retry_after_s = math.max(1, math.ceil(err.retry_until - Telemetry.monotonicNow()))
    end
    if route.write and not DEFINITE[err.code] then out.uncertain = true end
    return out
end

local function map(route, value, ctx_extra)
    if not route.map then return value end
    local ok, result = pcall(Models[route.map], value, ctx_extra)
    if not ok then
        if type(result) == "table" and result.code then return nil, result end
        return nil, Errors.new("INVALID_RESPONSE", "网站返回的数据格式有误")
    end
    return result
end

-- payload: {endpoint, params, timeout}
function Api.run(ctx, payload, origin)
    local route, re = Routes.build(payload.endpoint, payload.params)
    if not route then return nil, re end
    if route.download then return nil, Errors.new("INVALID_REQUEST", "下载地址须由下载任务使用") end
    if route.empty_page then return Models.empty_page(route) end
    if (route.origin == Trust.AUTH) ~= (origin == Trust.AUTH) then
        return nil, Errors.new("INVALID_REQUEST", "认证接口须使用 auth 任务")
    end
    local body = route.body
    if route.json_body then
        local encoded, ee = JsonFast.encode(route.json_body)
        if not encoded then return nil, ee end
        body = encoded
    end
    local res, err = Transport.api(ctx, {origin = route.origin, path = route.path, method = route.method,
        body = body, headers = route.headers, anonymous = route.anonymous, timeout = payload.timeout,
        accept_statuses = route.accept})
    if not res then
        if route.decode == "exist" and err and err.code == "NOT_FOUND" then return {exists = false} end
        return nil, server_error(err or Errors.new("NETWORK_OFFLINE", "网络请求失败", true), route)
    end
    local result
    if route.decode == "exist" then
        result = {exists = res.status == 204 or res.status == 200}
    elseif route.decode == "none" then
        result = {ok = true}
    elseif route.decode == "text" then
        local mapped, me = map(route, res.body, {decode_json = decode_json})
        if mapped == nil then return nil, me end
        result = route.map and mapped or {text = res.body:match("^%s*(.-)%s*$")}
    else
        local value, de = JsonFast.decode(res.body)
        if value == nil and de then return nil, Errors.new("INVALID_JSON", "网站返回的数据无法解析") end
        local mapped, me = map(route, value, route)
        if mapped == nil and me then return nil, me end
        result = mapped
    end
    if route.origin == Trust.AUTH then
        if type(result) ~= "table" then result = {value = result} end
        result.cookies = res.cookies
    end
    return result
end

return Api
