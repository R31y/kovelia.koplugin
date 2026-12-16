-- Novelia capabilities. Write capabilities start "unverified" and change to "verified" only after
-- scripts/write-probe.lua has passed on a real account (BENCHMARK 4); the evidence is
-- docs/capabilities.json. Unverified writes are neither offered nor sent.
local Capabilities = {}

Capabilities.DEFAULT = {
    progress_write = "unverified",
    favorite_write = "unverified",
    rank_providers = {"syosetu", "kakuyomu"},
    comments_read = true,
    wenku_progress = false,
}

-- overrides: explicit values for tests and for a verified build.
function Capabilities.resolve(overrides)
    local out = {}
    for k, v in pairs(Capabilities.DEFAULT) do out[k] = v end
    for k, v in pairs(overrides or {}) do out[k] = v end
    return out
end

return Capabilities
