-- Guarded rapidjson adapter for hot cache/DTO JSON paths.
-- Rejects literal NUL bytes, normalizes rapidjson.null, enforces size/depth caps,
-- and falls back cleanly to kovelia.core.infra.codec outside KOReader.
-- Note: strict duplicate-key rejection (v1 snapshots / session imports) stays on Codec.
local Codec = require("kovelia.core.infra.codec")

local JsonFast = {}
local DEFAULT_MAX_BYTES = 4 * 1024 * 1024
local MAX_DEPTH = 64

local ok_rj, rapidjson = pcall(require, "rapidjson")
if not (ok_rj and type(rapidjson) == "table" and type(rapidjson.decode) == "function" and type(rapidjson.encode) == "function") then
    rapidjson = nil
end

local rj_null = rapidjson and rapidjson.null or nil

local function err(code, message)
    return nil, {code = code, message = message, retryable = false}
end

-- Normalizes in place: freshly decoded tables are private to this call, so copying them (as the
-- reference adapter did) only doubled the allocation of every large detail response.
local function normalize_decoded(value, depth, preserve_null)
    if depth > MAX_DEPTH then error("JSON nesting limit", 0) end
    if (rj_null ~= nil and value == rj_null) or value == Codec.null then
        return preserve_null and Codec.null or nil
    end
    if type(value) ~= "table" then return value end
    for k, v in pairs(value) do
        if type(v) == "table" or v == rj_null then
            -- Assigning to an existing key (including nil) is allowed during pairs().
            value[k] = normalize_decoded(v, depth + 1, preserve_null)
        end
    end
    return value
end

local function prepare_encode(value, depth, seen)
    if value == nil or value == Codec.null or (rj_null ~= nil and value == rj_null) then
        return rj_null
    end
    local typ = type(value)
    if typ == "string" or typ == "boolean" then return value end
    if typ == "number" then
        if value ~= value or math.abs(value) == math.huge then error("Invalid JSON number", 0) end
        return value
    end
    if typ ~= "table" or seen[value] then error("Invalid JSON value", 0) end
    -- `depth` containers enclose this one; the decoder rejects more than MAX_DEPTH in total.
    if depth >= MAX_DEPTH then error("JSON nesting limit", 0) end
    seen[value] = true

    local n, count, is_array = #value, 0, true
    for k in pairs(value) do
        count = count + 1
        if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then is_array = false end
    end
    is_array = is_array and count == n and n > 0

    local out = {}
    if is_array then
        for i = 1, n do
            local item = prepare_encode(value[i], depth + 1, seen)
            out[i] = item == nil and rj_null or item
        end
        seen[value] = nil
        return rapidjson.array(out)
    else
        for k, v in pairs(value) do
            if type(k) ~= "string" then error("JSON object key must be string", 0) end
            local encoded = prepare_encode(v, depth + 1, seen)
            if encoded ~= nil then out[k] = encoded end
        end
        seen[value] = nil
        return rapidjson.object(out)
    end
end

function JsonFast.backend()
    return rapidjson and "rapidjson" or "codec"
end

-- One pass before native rapidjson.decode: rejects literal NUL bytes (NiLuJe's rapidjson stream stops
-- early at one) and nesting beyond MAX_DEPTH, so malformed payloads never reach C++ or table building.
-- An FFI byte loop: pattern-based string.find is not JIT-compiled and cost more than decoding itself.
local ok_ffi, ffi = pcall(require, "ffi")
local function preflight(source, max_depth)
    local p = ok_ffi and ffi.cast("const uint8_t *", source) or nil
    local depth, in_str, escaped = 0, false, false
    for i = 0, #source - 1 do
        local b = p and p[i] or source:byte(i + 1)
        if b == 0 then return "nul" end
        if in_str then
            if escaped then escaped = false
            elseif b == 92 then escaped = true
            elseif b == 34 then in_str = false end
        elseif b == 34 then in_str = true
        elseif b == 91 or b == 123 then
            depth = depth + 1
            if depth > max_depth then return "depth" end
        elseif b == 93 or b == 125 then
            depth = depth - 1
            if depth < 0 then return "depth" end
        end
    end
end

function JsonFast.decode(source, opts)
    opts = opts or {}
    local max_bytes = opts.max_bytes or DEFAULT_MAX_BYTES
    if type(source) ~= "string" then return err("JSON_INVALID", "JSON string required") end
    if #source > max_bytes then return err("JSON_TOO_LARGE", "JSON input exceeds byte budget") end
    local rejected = preflight(source, MAX_DEPTH)
    if rejected == "nul" then return err("JSON_INVALID", "Literal NUL byte rejected in JSON input") end
    if rejected then return err("JSON_INVALID", "JSON nesting limit exceeded") end

    if not rapidjson then
        local ok, value = pcall(Codec.decode, source)
        if not ok then return err("JSON_INVALID", tostring(value)) end
        if value == Codec.null and not opts.preserve_null then return nil end
        if type(value) == "table" and not opts.preserve_null then
            local ok_n, clean = pcall(normalize_decoded, value, 0, false)
            if not ok_n then return err("JSON_INVALID", tostring(clean)) end
            return clean
        end
        return value
    end

    local ok, value, msg = pcall(rapidjson.decode, source)
    if not ok then return err("JSON_INVALID", tostring(value)) end
    -- Distinguish JSON `false` and `null` from decode error (nil, msg).
    if value == nil and msg ~= nil then return err("JSON_INVALID", tostring(msg)) end
    local ok_n, clean = pcall(normalize_decoded, value, 0, opts.preserve_null == true)
    if not ok_n then return err("JSON_INVALID", tostring(clean)) end
    return clean
end

function JsonFast.encode(value, opts)
    opts = opts or {}
    local max_bytes = opts.max_bytes or DEFAULT_MAX_BYTES
    if not rapidjson then
        local ok, raw = pcall(Codec.encode, value)
        if not ok then return err("JSON_INVALID", tostring(raw)) end
        -- Codec counts depth differently; never write what decode() would refuse.
        if preflight(raw, MAX_DEPTH) then return err("JSON_INVALID", "JSON nesting limit exceeded") end
        if #raw > max_bytes then return err("JSON_TOO_LARGE", "JSON output exceeds byte budget") end
        return raw
    end

    local ok_prep, prepared = pcall(prepare_encode, value, 0, {})
    if not ok_prep then return err("JSON_INVALID", tostring(prepared)) end
    local ok_enc, raw = pcall(rapidjson.encode, prepared, opts.pretty and {pretty = true} or nil)
    if not ok_enc or type(raw) ~= "string" then return err("JSON_INVALID", tostring(raw)) end
    if #raw > max_bytes then return err("JSON_TOO_LARGE", "JSON output exceeds byte budget") end
    return raw
end

return JsonFast
