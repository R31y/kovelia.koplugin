-- Novelia work identity: (kind, provider_id, novel_id) with length-prefixed serialization.
-- Storage keys are SHA-256 of the serialized identity, so no user or site text reaches a path.
local Hash = require("kovelia.core.infra.hash")
local Identity = {}

function Identity.pack(...)
    local out = {}
    for i = 1, select("#", ...) do
        local s = select(i, ...)
        assert(type(s) == "string", "Identity components must be strings")
        out[#out + 1] = #s .. ":" .. s
    end
    return table.concat(out)
end

function Identity.validId(id)
    return type(id) == "string" and #id > 0 and #id <= 4096
        and not id:find("[%z\r\n]") and id ~= "." and id ~= ".."
end

function Identity.book(kind, provider_id, novel_id)
    assert(kind == "web" or kind == "wenku", "Unknown novel kind")
    assert(Identity.validId(novel_id), "Invalid novel ID")
    assert(kind ~= "web" or Identity.validId(provider_id), "Missing provider")
    local key = Identity.pack(kind, kind == "web" and provider_id or "", novel_id)
    return {kind = kind, provider_id = kind == "web" and provider_id or nil, novel_id = novel_id,
        key = key, storage_key = Hash.sha256(key)}
end

-- Inverse of Identity.book(...).key.
function Identity.fromKey(key)
    local parts, i = {}, 1
    while i <= #key do
        local len = tonumber(key:match("^(%d+):", i))
        if not len then return nil end
        local start = i + #tostring(len) + 1
        parts[#parts + 1] = key:sub(start, start + len - 1)
        i = start + len
    end
    if #parts ~= 3 then return nil end
    local ok, ref = pcall(Identity.book, parts[1], parts[2] ~= "" and parts[2] or nil, parts[3])
    return ok and ref or nil
end

function Identity.account(uid)
    assert(Identity.validId(uid), "Missing confirmed account ID")
    return Hash.sha256(Identity.pack("novelia-account", uid))
end

-- RFC 3986 unreserved characters pass; everything else, including "/", is percent-encoded once.
function Identity.segment(value)
    return (tostring(value):gsub("[^%w%-._~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

-- A pair list preserves order and repeated parameters (translations=… may appear several times).
function Identity.query(pair_list)
    local out = {}
    for _, pair in ipairs(pair_list) do
        if pair[2] ~= nil then
            out[#out + 1] = Identity.segment(pair[1]) .. "=" .. Identity.segment(pair[2])
        end
    end
    return table.concat(out, "&")
end

return Identity
