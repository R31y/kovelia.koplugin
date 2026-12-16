-- Novelia trust origins (ARCHITECTURE 3.1). Credentials are bound to origins here and nowhere else:
--   api    https://n.novelia.cc        Bearer token, only under /api/
--   auth   https://auth.novelia.cc     authentication cookies, only for this host
--   forum  https://forum.novelia.cc    Bearer token, only under /api/v1/
-- Public images go through Http:fetchAsset (anonymous, public addresses only) and need no origin.
-- A loopback origin replaces all three only when the worker runs in test mode with options.test_origin.
local Trust = {}

Trust.API, Trust.AUTH, Trust.FORUM = "api", "auth", "forum"
Trust.COOKIE_DOMAINS = {"auth.novelia.cc"}
Trust.USER_AGENT = "KOReader-Kovelia/2"

local PRODUCTION = {
    api = {url = "https://n.novelia.cc", auth = "bearer", bearer_prefix = "/api/"},
    auth = {url = "https://auth.novelia.cc", auth = "cookie"},
    forum = {url = "https://forum.novelia.cc", auth = "bearer", bearer_prefix = "/api/v1/"},
}

function Trust.origins(options, test_mode)
    local loopback = test_mode == true and type(options) == "table" and options.test_origin
    local out = {}
    for name, o in pairs(PRODUCTION) do
        out[name] = {url = loopback or o.url, auth = o.auth, bearer_prefix = o.bearer_prefix}
    end
    return out
end

return Trust
