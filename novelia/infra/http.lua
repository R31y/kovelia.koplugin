local Jar = require("novelia.infra.cookiejar")
local Http = {}; Http.__index = Http
local function failure(code, message, retryable)
    return nil, {code=code,message=message,retryable=retryable == true}
end
local function originAllowed(origin, production, test_mode)
    return origin == production or test_mode and origin:match("^http://127%.0%.0%.1:%d+$") ~= nil
end

function Http.new(opts)
    opts = opts or {}
    local origin, auth = opts.origin or "https://n.novelia.cc", opts.auth_origin or "https://auth.novelia.cc"
    local forum=opts.forum_origin or (opts.test_mode and opts.origin) or "https://forum.novelia.cc"
    assert(originAllowed(origin,"https://n.novelia.cc",opts.test_mode),"Unapproved API origin")
    assert(originAllowed(auth,"https://auth.novelia.cc",opts.test_mode),"Unapproved auth origin")
    assert(originAllowed(forum,"https://forum.novelia.cc",opts.test_mode),"Unapproved forum origin")
    return setmetatable({origin=origin,auth_origin=auth,forum_origin=forum,test_mode=opts.test_mode,transport=opts.transport,
        jar=Jar.new(opts.cookies),cafile=opts.cafile,user_agent="NoveliaReader/0.1.0 (KOReader)",
        timeout=opts.timeout or 30,max_bytes=8*1024*1024},Http)
end

function Http.hostnameMatches(host, names)
    for _, name in ipairs(names or {}) do
        if type(name) == "string" and not name:find("[%z\r\n]") then
            name = name:lower()
            if name == host then return true end
            local suffix = name:match("^%*%.([%w%.%-]+)$")
            local remaining = host:match("^[^.]+%.(.+)$")
            if suffix and suffix:find("%.") and remaining == suffix then return true end
        end
    end
    return false
end

local function caFile(configured)
    local paths = configured and {configured} or {"data/ca-bundle.crt","common/ca-certificates.crt",
        "data/ca-certificates.crt","/etc/ssl/certs/ca-certificates.crt"}
    for _, path in ipairs(paths) do
        local f = io.open(path,"rb")
        if f then f:close(); return path end
    end
end

function Http:_send(options)
    if self.transport then return self.transport(options) end
    local http, socket, ltn12 = require("socket.http"), require("socket"), require("ltn12")
    if http.PROXY then return failure("UNSUPPORTED_PROXY","当前 HTTP 代理不支持安全认证连接") end
    local deadline = socket.gettime() + (options.total_timeout or self.timeout)
    local idle = options.idle_timeout or self.timeout
    local function setDeadline(sock)
        local remaining = deadline - socket.gettime()
        if remaining <= 0 then return nil,"timeout" end
        sock:settimeout(math.min(idle,remaining),"b")
        return sock:settimeout(remaining,"t")
    end
    local chunks, total, file = {}, 0, nil
    if options.output then
        file = io.open(options.output,"wb")
        if not file then return failure("DISK_FULL","无法创建下载临时文件") end
    end
    local request = {url=options.url,method=options.method,headers=options.headers,redirect=false,
        sink=function(chunk)
            if chunk then
                total = total + #chunk
                if total > (options.max_bytes or self.max_bytes) then return nil,"response limit" end
                if socket.gettime() >= deadline then return nil,"timeout" end
                if file then
                    if not file:write(chunk) then return nil,"disk write" end
                else chunks[#chunks+1] = chunk end
            end
            return 1
        end}
    if options.body then request.source = ltn12.source.string(options.body) end
    local expected_host = options.url:match("^https://([^/:]+)")
    local cafile = expected_host and caFile(self.cafile)
    if expected_host and not cafile then
        if file then file:close(); os.remove(options.output) end
        return failure("TLS_UNAVAILABLE","找不到受信任 CA 证书")
    end
    request.create = function()
        local conn = {sock=(options.connect_ip and options.connect_ip:find(":",1,true) and socket.tcp6 or socket.tcp)()}
        setmetatable(conn,{__index=function(_,name) return function(c,...) return c.sock[name](c.sock,...) end end})
        function conn.settimeout(c,...) return c.sock:settimeout(...) end
        function conn.connect(c,host,port)
            if expected_host and (host ~= expected_host or tonumber(port) ~= 443) then return nil,"TLS hostname mismatch" end
            local ready, reason = setDeadline(c.sock)
            if not ready then return nil,reason end
            local connected, why = c.sock:connect(options.connect_ip or host,port)
            if not connected then return nil,why end
            if not expected_host then return connected end
            local ssl = require("ssl")
            local wrapped, wrap_error = ssl.wrap(c.sock,{mode="client",verify="peer",cafile=cafile,
                protocol="any",options={"all","no_sslv2","no_sslv3","no_tlsv1","no_tlsv1_1"}})
            if not wrapped then return nil,wrap_error end
            c.sock = wrapped
            ready, reason = setDeadline(c.sock)
            if not ready then return nil,reason end
            c.sock:sni(host)
            connected, why = c.sock:dohandshake()
            if not connected then return nil,why end
            local cert = c.sock:getpeercertificate()
            local extensions = cert and cert:extensions()
            local names = extensions and extensions["2.5.29.17"]
            if not Http.hostnameMatches(host,names and names.dNSName) then c:close(); return nil,"TLS hostname mismatch" end
            return 1
        end
        for _, method in ipairs({"send","receive"}) do
            conn[method] = function(c,...)
                local ready, reason = setDeadline(c.sock)
                if not ready then return nil,reason end
                return c.sock[method](c.sock,...)
            end
        end
        return conn
    end
    local ok, sent, status, headers = pcall(http.request,request)
    local closed = not file or file:close()
    if not ok or not sent or not closed then
        if options.output then os.remove(options.output) end
        local reason = tostring(status or sent)
        if not closed or reason:find("disk",1,true) then return failure("DISK_FULL","文件未完整写入") end
        if reason:find("certificate",1,true) or reason:find("TLS hostname",1,true) then
            return failure("TLS_VERIFY_FAILED","TLS 证书或主机名验证失败")
        end
        if reason:find("limit",1,true) then return failure("RESPONSE_TOO_LARGE","网站响应超过容量限制") end
        if reason:find("timeout",1,true) or reason == "wantread" or reason == "wantwrite" then
            return failure("TIMEOUT","连接或等待网站响应超时，请重试",true)
        end
        return failure("NETWORK_OFFLINE","网络连接失败，请检查网络后重试",true)
    end
    headers = headers or {}
    local expected_length = tonumber(headers["content-length"])
    if expected_length and expected_length ~= total then
        if options.output then os.remove(options.output) end
        return failure("INCOMPLETE_DOWNLOAD","下载长度与服务器声明不符",true)
    end
    return {status=tonumber(status),headers=headers,body=not options.output and table.concat(chunks) or nil,
        path=options.output,size=total}
end

local function validPath(path)
    return type(path) == "string" and #path < 16384 and path:sub(1,1) == "/"
        and path:sub(1,2) ~= "//" and not path:find("[%z\r\n\\]")
end

function Http:request(opts)
    local origin = opts.auth and self.auth_origin or opts.forum and self.forum_origin or self.origin
    local path, method, body = opts.path, opts.method or "GET", opts.body
    if not validPath(path) then return failure("INVALID_URL","无效站内路径") end
    local headers = {["User-Agent"]=self.user_agent,["Accept-Encoding"]="identity",Connection="close",
        Accept=opts.accept or "application/json"}
    if opts.content_type then headers["Content-Type"] = opts.content_type end
    if opts.token and not opts.auth then
        if type(opts.token) ~= "string" or opts.token:find("[%z\r\n]") then return failure("INVALID_TOKEN","会话格式无效") end
        headers.Authorization = "Bearer " .. opts.token
    end
    local host = origin:match("^https?://([^:/]+)")
    for redirect = 0, 4 do
        if opts.auth then
            local cookie = self.jar:header(host,path,origin:match("^https:") ~= nil)
            headers.Cookie = cookie ~= "" and cookie or nil
        end
        headers["Content-Length"] = body and tostring(#body) or method == "POST" and "0" or nil
        local response, e = self:_send{url=origin..path,method=method,body=body,headers=headers,
            output=opts.output,max_bytes=opts.max_bytes,idle_timeout=opts.idle_timeout,total_timeout=opts.total_timeout}
        if not response then return nil,e end
        if opts.auth then self.jar:receive(response.headers,host,path) end
        local status = response.status
        if status == 301 or status == 302 or status == 303 or status == 307 or status == 308 then
            local location = response.headers.location or response.headers.Location
            if type(location) == "string" and location:sub(1,#origin+1) == origin.."/" then location=location:sub(#origin+1) end
            if opts.output then os.remove(opts.output) end
            if redirect == 4 or not validPath(location) or method ~= "GET" then
                return failure("REDIRECT_REJECTED","下载重定向目标不受信任或重定向次数过多")
            end
            -- Generated files use a same-origin public URL; never send the bearer to file storage.
            if not location:match("^/api/") then headers.Authorization=nil end
            path = location
        else
            local code, message, retryable
            if status == 401 then code,message="AUTH_REQUIRED","会话已过期，请登录"
            elseif status == 403 then code,message="FORBIDDEN","当前账号无权访问此内容"
            elseif status == 404 then code,message="NOT_FOUND","作品、章节或文件不存在"
            elseif status == 429 then code,message,retryable="RATE_LIMITED","网站要求稍后重试",true
            elseif status and status >= 500 then code,message,retryable="SERVER_ERROR","网站暂时无法提供内容",true
            elseif status ~= 200 then code,message="HTTP_ERROR","网站响应异常（" .. tostring(status) .. "）" end
            if code then
                if opts.output then os.remove(opts.output) end
                local _, err = failure(code,message,retryable)
                err.status = status
                if status == 429 then
                    local raw = response.headers["retry-after"]
                    local delay = tonumber(raw) or (Jar.parseHttpDate(raw) or os.time()+60)-os.time()
                    err.retry_after=math.max(1,math.min(delay,86400))
                end
                return nil,err
            end
            local encoding = response.headers["content-encoding"]
            if encoding and encoding ~= "identity" then
                if opts.output then os.remove(opts.output) end
                return failure("UNSUPPORTED_ENCODING","服务器返回不支持的内容编码")
            end
            response.final_path = path
            return response
        end
    end
end

function Http.isPublicAddress(ip)
    if type(ip) ~= "string" then return false end
    local a,b,c,d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if a then
        a,b,c,d=tonumber(a),tonumber(b),tonumber(c),tonumber(d)
        if a>255 or b>255 or c>255 or d>255 or a==0 or a==10 or a==127 or a>=224
            or a==100 and b>=64 and b<=127 or a==169 and b==254 or a==172 and b>=16 and b<=31
            or a==192 and (b==168 or b==0 or b==88 and c==99)
            or a==198 and (b==18 or b==19 or b==51 and c==100) or a==203 and b==0 and c==113 then return false end
        return true
    end
    if ip:find("[%.%%]") or not ip:match("^[%x:]+$") then return false end
    local first = ip:match("^(%x+):")
    local n = first and tonumber(first,16)
    return n ~= nil and n >= 8192 and n <= 16383 and n ~= 8194
        and not ip:lower():match("^2001:db8:") and not ip:lower():match("^2001:0*:")
end

function Http:fetchAsset(url, opts)
    opts = opts or {}
    for redirect = 0, 3 do
        if type(url) ~= "string" or #url > 4096 or url:find("[%z\r\n\\]") then return failure("UNSAFE_ASSET_URL","插图网址无效") end
        url = url:gsub("[\128-\255 ]",function(c) return string.format("%%%02X",c:byte()) end)
        local host,path = url:match("^https://([%w%.%-]+)(/.*)$")
        if not host or not host:find("%.") or host:find("%.%.") or host:match("^%d+[%d%.]*$") then
            return failure("UNSAFE_ASSET_URL","插图需要公开 HTTPS 来源")
        end
        local addresses = require("socket").dns.getaddrinfo(host)
        if not addresses or #addresses == 0 then return failure("NETWORK_OFFLINE","无法解析插图来源",true) end
        for _, address in ipairs(addresses) do
            if not Http.isPublicAddress(address.addr) then return failure("UNSAFE_ASSET_URL","插图来源不是公开地址") end
        end
        local r,e = self:_send{url="https://"..host..path,method="GET",connect_ip=addresses[1].addr,
            max_bytes=opts.max_bytes or 8*1024*1024,total_timeout=opts.timeout,idle_timeout=opts.timeout,
            headers={["User-Agent"]=self.user_agent,["Accept-Encoding"]="identity",Connection="close"}}
        if not r then return nil,e end
        if r.status == 301 or r.status == 302 or r.status == 303 or r.status == 307 or r.status == 308 then
            local location = r.headers.location
            if type(location) ~= "string" or redirect == 3 then return failure("REDIRECT_REJECTED","插图重定向失败") end
            if location:sub(1,1) == "/" and location:sub(1,2) ~= "//" then location="https://"..host..location end
            url = location
        else
            if r.status ~= 200 then return failure("ASSET_FAILED","插图下载失败",true) end
            local bytes = r.body or ""
            local mime,ext
            if bytes:sub(1,8) == "\137PNG\13\10\26\10" then mime,ext="image/png","png"
            elseif bytes:sub(1,3) == "\255\216\255" then mime,ext="image/jpeg","jpg"
            elseif bytes:sub(1,6) == "GIF87a" or bytes:sub(1,6) == "GIF89a" then mime,ext="image/gif","gif"
            elseif opts.webp and bytes:sub(1,4) == "RIFF" and bytes:sub(9,12) == "WEBP" then mime,ext="image/webp","webp" end
            if not mime then return failure("INVALID_ASSET","插图格式无法识别") end
            return {body=bytes,mime=mime,extension=ext}
        end
    end
end

return Http
