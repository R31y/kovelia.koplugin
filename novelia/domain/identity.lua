local hash = require("novelia.infra.sha256")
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

function Identity.book(kind, novel_id, provider_id)
    assert(kind == "web" or kind == "wenku", "Unknown novel kind")
    assert(Identity.validId(novel_id), "Invalid novel ID")
    assert(kind ~= "web" or Identity.validId(provider_id), "Missing provider")
    local key = Identity.pack(kind, kind == "web" and provider_id or "", novel_id)
    return {kind=kind, novel_id=novel_id, provider_id=kind == "web" and provider_id or nil,
        key=key, storage_key=hash(key)}
end

function Identity.entry(ref, id, language)
    assert(Identity.validId(id), "Missing chapter or volume ID")
    return hash(Identity.pack(ref.key, id, language or ""))
end

function Identity.account(uid)
    assert(Identity.validId(uid), "Missing confirmed account ID")
    return hash(Identity.pack("novelia-account", uid))
end

function Identity.segment(value)
    return (tostring(value):gsub("[^%w%-._~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

-- A pair list preserves repeated query parameters (especially translations).
function Identity.query(pairs_list)
    local out = {}
    for _, pair in ipairs(pairs_list) do
        if pair[2] ~= nil then
            out[#out + 1] = Identity.segment(pair[1]) .. "=" .. Identity.segment(pair[2])
        end
    end
    return table.concat(out, "&")
end

return Identity
