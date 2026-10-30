-- Only the authentication host may receive this jar. Never log its contents.
local Jar = {}; Jar.__index = Jar
local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
local function allowed(host) return host == "auth.novelia.cc" or host == "127.0.0.1" end

function Jar.parseHttpDate(value)
    if type(value) ~= "string" then return nil end
    local d, mon, y, h, m, s = value:match("(%d+)[ %-](%a+)[ %-](%d+)%s+(%d+):(%d+):(%d+)")
    local months = {Jan=1,Feb=2,Mar=3,Apr=4,May=5,Jun=6,Jul=7,Aug=8,Sep=9,Oct=10,Nov=11,Dec=12}
    if not d or not months[mon] then return nil end
    local date = os.time{year=tonumber(y),month=months[mon],day=tonumber(d),hour=tonumber(h),min=tonumber(m),sec=tonumber(s)}
    local utc, local_time = os.date("!*t", date), os.date("*t", date)
    utc.isdst = local_time.isdst
    return date + os.difftime(os.time(local_time), os.time(utc))
end

function Jar.new(state)
    local self = setmetatable({cookies={}}, Jar)
    for _, c in ipairs(state or {}) do
        if type(c) == "table" and allowed(c.host) and type(c.name) == "string"
            and c.name:match("^[%w_%-]+$") and type(c.value) == "string"
            and not c.value:find("[%z\r\n;]") and type(c.path) == "string" and c.path:sub(1,1) == "/" then
            self.cookies[#self.cookies + 1] = {host=c.host,domain=c.domain,name=c.name,value=c.value,
                path=c.path,secure=c.secure == true,expires=tonumber(c.expires),host_only=c.host_only ~= false}
        end
    end
    return self
end

function Jar:set(line, host, request_path, now)
    if not allowed(host) or type(line) ~= "string" then return end
    now = now or os.time()
    local first, rest = line:match("^([^;]+)(.*)$")
    local name, value = (first or ""):match("^%s*([%w_%-]+)=([^;]*)$")
    if not name or value:find("[%z\r\n]") then return end
    local path = request_path:match("^([^?]*)"):match("^(.+)/") or "/"
    local c = {host=host,domain=host,name=name,value=value,path=path,host_only=true,secure=false}
    local max_age
    for attr in rest:gmatch(";([^;]+)") do
        local k, v = trim(attr):match("^([^=]+)=?(.*)$")
        k, v = k:lower(), trim(v)
        if k == "domain" then
            v = v:lower():gsub("^%.", "")
            if v ~= host and not (host == "auth.novelia.cc" and v == "novelia.cc") then return end
            c.domain, c.host_only = v, false
        elseif k == "path" and v:sub(1,1) == "/" then c.path = v
        elseif k == "secure" then c.secure = true
        elseif k == "max-age" then max_age = tonumber(v)
        elseif k == "expires" then c.expires = Jar.parseHttpDate(v) end
    end
    if max_age then c.expires = now + max_age end
    for i = #self.cookies, 1, -1 do
        local old = self.cookies[i]
        if old.name == name and old.host == host and old.path == c.path then table.remove(self.cookies, i) end
    end
    if not c.expires or c.expires > now then self.cookies[#self.cookies + 1] = c end
end

function Jar:receive(headers, host, path)
    local lines = headers["set-cookie"] or headers["Set-Cookie"]
    if type(lines) == "string" then
        lines = lines:gsub(",%s*([%w_%-]+)=", "\n%1=")
        for line in lines:gmatch("[^\n]+") do self:set(line, host, path) end
    elseif type(lines) == "table" then
        for _, line in ipairs(lines) do self:set(line, host, path) end
    end
end

function Jar:header(host, path, secure, now)
    if not allowed(host) then return "" end
    now = now or os.time()
    path = path:match("^[^?]*")
    local selected, out = {}, {}
    for _, c in ipairs(self.cookies) do
        local path_matches = path == c.path or path:sub(1,#c.path) == c.path
            and (c.path:sub(-1) == "/" or path:sub(#c.path+1,#c.path+1) == "/")
        if c.host == host and path_matches and (not c.secure or secure) and (not c.expires or c.expires > now) then
            selected[#selected + 1] = c
        end
    end
    table.sort(selected, function(a,b) return #a.path > #b.path end)
    for _, c in ipairs(selected) do out[#out + 1] = c.name .. "=" .. c.value end
    return table.concat(out, "; ")
end

function Jar:snapshot() return require("novelia.domain.util").copy(self.cookies) end
return Jar
