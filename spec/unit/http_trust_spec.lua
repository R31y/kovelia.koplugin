local Http = require("kovelia.core.infra.http")
local Jar = require("kovelia.core.infra.cookiejar")
local Registry = require("kovelia.core.worker.registry")
local Trust = require("kovelia.adapters.novelia.trust")

local ORIGINS = {
    api = {url = "https://n.novelia.cc", auth = "bearer", bearer_prefix = "/api/"},
    auth = {url = "https://auth.novelia.cc", auth = "cookie"},
    pub = {url = "https://pub.example.org", auth = "none"},
}

-- Scripted transport: each call pops the next response and records what was sent.
local function scripted(responses)
    local sent = {}
    local function transport(options)
        local copy = {}
        for k, v in pairs(options.headers) do copy[k] = v end
        sent[#sent + 1] = {url = options.url, method = options.method, body = options.body, headers = copy,
            deadline = options.deadline, lane = options.lane}
        local r = table.remove(responses, 1)
        if not r then return nil, {code = "NETWORK_OFFLINE"} end
        return {status = r[1], headers = r[2] or {}, body = r[3] or ""}
    end
    return transport, sent
end

local function client(responses, extra)
    local transport, sent = scripted(responses)
    local now = 1000
    local opts = {origins = ORIGINS, token = "T0K", transport = transport, clock = function() return now end,
        jar = Jar.new({}, {domains = {"auth.novelia.cc"}})}
    for k, v in pairs(extra or {}) do opts[k] = v end
    return Http.new(opts), sent, function(dt) now = now + dt end
end

return function(t)
    t.test("Bearer goes only to the API prefix and stays off once a redirect leaves it", function()
        local h, sent = client({
            {302, {location = "/files-temp/v.epub"}}, {302, {location = "/api/back"}}, {200, {}, "ok"},
        })
        local r = assert(h:request{origin = "api", path = "/api/wenku/1/file/2"})
        t.eq(r.final_path, "/api/back")
        t.eq(sent[1].headers.Authorization, "Bearer T0K")
        t.eq(sent[2].headers.Authorization, nil)
        t.eq(sent[3].headers.Authorization, nil, "never restored after leaving /api/")
        t.eq(sent[1].deadline, sent[3].deadline, "one deadline for the whole chain")
        t.eq(sent[1].lane, "auth")
        local h2, sent2 = client({{200, {}, "x"}})
        assert(h2:request{origin = "api", path = "/robots.txt"})
        t.eq(sent2[1].headers.Authorization, nil, "outside the prefix from the start")
        local h3, sent3 = client({{200, {}, "x"}})
        assert(h3:request{origin = "api", path = "/api/novel", anonymous = true})
        t.eq(sent3[1].headers.Authorization, nil); t.eq(sent3[1].lane, "anon")
        local h4, sent4 = client({{200, {}, "x"}})
        assert(h4:request{origin = "pub", path = "/api/x"})
        t.eq(sent4[1].headers.Authorization, nil, "auth=none origins never get the token")
    end)

    t.test("Cookies go only to cookie origins and only for allowed domains", function()
        local h, sent = client({
            {200, {["set-cookie"] = {"refresh=r1; Path=/"}}},
            {200, {}}, {200, {["set-cookie"] = {"leak=1; Path=/"}}}, {200, {}},
        })
        assert(h:request{origin = "auth", path = "/api/v1/auth/refresh"})
        assert(h:request{origin = "auth", path = "/api/v1/auth/whoami"})
        t.eq(sent[2].headers.Cookie, "refresh=r1")
        t.eq(sent[2].headers.Authorization, nil, "the auth host never sees the Bearer token")
        assert(h:request{origin = "api", path = "/api/novel"})
        t.eq(sent[3].headers.Cookie, nil)
        t.eq(#h.jar.cookies, 1, "Set-Cookie from a Bearer origin is ignored")
        assert(h:request{origin = "pub", path = "/x"})
        t.eq(sent[4].headers.Cookie, nil)
        local jar = Jar.new({{name = "a", value = "1", domain = "n.novelia.cc", path = "/"},
            {name = "b", value = "2", domain = ".auth.novelia.cc", path = "/"}}, {domains = Trust.COOKIE_DOMAINS})
        t.eq(#jar.cookies, 1); t.eq(jar.cookies[1].name, "b")
        jar:set("c=3; Domain=novelia.cc; Path=/", "auth.novelia.cc", "/")
        t.eq(#jar.cookies, 1, "a parent-domain cookie is refused")
        t.eq(#Jar.new({{name = "l", value = "1", domain = "127.0.0.1", path = "/"}}).cookies, 0, "loopback only in test mode")
        t.eq(#Jar.new({{name = "l", value = "1", domain = "127.0.0.1", path = "/"}}, {test_mode = true}).cookies, 1)
    end)

    t.test("Redirect rules: same origin only, writes never follow, 303 switches to GET", function()
        local h = client({{302, {location = "https://evil.example/api/x"}}})
        local _, e = h:request{origin = "api", path = "/api/a"}
        t.eq(e.code, "REDIRECT_REJECTED")
        local h2, sent2 = client({{301, {location = "https://n.novelia.cc/api/b"}}, {200, {}, "b"}})
        t.eq(assert(h2:request{origin = "api", path = "/api/a"}).final_path, "/api/b")
        t.eq(sent2[2].url, "https://n.novelia.cc/api/b")
        local h3 = client({{302, {location = "/api/c"}}})
        local _, w = h3:request{origin = "api", path = "/api/user/read-history/a/b", method = "PUT", body = "12"}
        t.eq(w.code, "WRITE_UNCERTAIN")
        local h4, sent4 = client({{303, {location = "/api/done"}}, {200, {}, "ok"}})
        assert(h4:request{origin = "api", path = "/api/form", method = "POST", body = "x"})
        t.eq(sent4[2].method, "GET"); t.eq(sent4[2].body, nil)
        local h5 = client({{302, {location = "/a"}}, {302, {location = "/b"}}, {302, {location = "/c"}}, {302, {location = "/d"}}, {302, {location = "/e"}}})
        local _, loop = h5:request{origin = "api", path = "/start"}
        t.eq(loop.code, "REDIRECT_REJECTED")
    end)

    t.test("Status mapping keeps the plain-text body; 429 limits one scope; headers cannot be injected", function()
        local h, sent, advance = client({{404, {}, "未找到小说"}, {429, {["retry-after"] = "30"}, "slow"}, {200, {}, "anon ok"}, {200, {}, "later"}})
        local _, nf = h:request{origin = "api", path = "/api/novel/x/y"}
        t.eq(nf.code, "NOT_FOUND"); t.eq(nf.status, 404); t.eq(nf.body, "未找到小说")
        local _, rl = h:request{origin = "api", path = "/api/a"}
        t.eq(rl.code, "RATE_LIMITED"); t.eq(rl.rate_scope, "auth:api"); t.eq(rl.retry_until, 1030)
        local _, again = h:request{origin = "api", path = "/api/b"}
        t.eq(again.code, "RATE_LIMITED"); t.eq(#sent, 2, "a limited scope is not contacted")
        assert(h:request{origin = "api", path = "/api/c", anonymous = true}, "the anonymous scope is separate")
        advance(31)
        t.eq(assert(h:request{origin = "api", path = "/api/d"}).body, "later")
        for _, header in ipairs({"Authorization", "Cookie", "Host", "Connection", "Content-Length"}) do
            local _, e = h:request{origin = "api", path = "/api/e", headers = {[header] = "x"}}
            t.eq(e.code, "INVALID_HEADER", header)
        end
        local _, bad = h:request{origin = "api", path = "//evil/x"}
        t.eq(bad.code, "INVALID_URL")
        local _, unknown = h:request{origin = "nope", path = "/x"}
        t.eq(unknown.code, "INVALID_URL")
    end)

    t.test("Origins: HTTPS only; loopback only in test mode; Trust binds Novelia hosts", function()
        t.ok(not pcall(Http.new, {origins = {x = {url = "http://n.novelia.cc", auth = "none"}}}))
        t.ok(not pcall(Http.new, {origins = {x = {url = "http://127.0.0.1:8080", auth = "none"}}}))
        t.ok(pcall(Http.new, {test_mode = true, origins = {x = {url = "http://127.0.0.1:8080", auth = "none"}}}))
        t.ok(not pcall(Http.new, {origins = {x = {url = "https://n.novelia.cc", auth = "bearer"}}}), "Bearer needs a prefix")
        local prod = Trust.origins({test_origin = "http://127.0.0.1:1"}, false)
        t.eq(prod.api.url, "https://n.novelia.cc"); t.eq(prod.auth.url, "https://auth.novelia.cc")
        t.eq(prod.forum.url, "https://forum.novelia.cc"); t.eq(prod.auth.auth, "cookie"); t.eq(prod.forum.bearer_prefix, "/api/v1/")
        t.eq(Trust.origins({test_origin = "http://127.0.0.1:1"}, true).api.url, "http://127.0.0.1:1")
        t.eq(Trust.origins({}, true).api.url, "https://n.novelia.cc")
    end)

    t.test("Registry declares lanes, slots, credentials and exclusivity", function()
        local r = Registry.new():slot("background", 1)
        r:register("a", {lane = "background", slot = "background", credentials = true, run = function() end})
        t.ok(not pcall(r.register, r, "a", {run = function() end}), "duplicate")
        t.ok(not pcall(r.register, r, "ping", {run = function() end}), "ping is built in")
        t.ok(not pcall(r.register, r, "b", {slot = "nope", run = function() end}), "undeclared slot")
        t.ok(not pcall(r.register, r, "c", {lane = "fast", run = function() end}), "unknown lane")
        t.ok(not pcall(r.slot, r, "x", 0))
        r:register("d", {credentials = function(p) return p.anonymous ~= true end, exclusive = true, run = function() end})
        t.eq(r:usesCredentials(r:get("a"), {}), true)
        t.eq(r:usesCredentials(r:get("d"), {anonymous = true}), false)
        t.eq(r:get("d").exclusive, true); t.eq(r:get("a").exclusive, false); t.eq(r:get("d").lane, "interactive")
    end)
end
