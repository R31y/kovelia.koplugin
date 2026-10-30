local Codec = require("novelia.infra.codec")
local Client = require("novelia.adapters.novelia.client")
local Auth = {}

function Auth.claims(token)
    if type(token) ~= "string" or #token > 32768 then return nil end
    local payload = token:match("^[A-Za-z0-9_%-]+%.([A-Za-z0-9_%-]+)%.[A-Za-z0-9_%-]+$")
    if not payload then return nil end
    payload = payload:gsub("-","+"):gsub("_","/")
    payload = payload .. string.rep("=",(4-#payload%4)%4)
    local ok,claims = pcall(function() return Codec.decode(require("mime").unb64(payload)) end)
    if not ok or type(claims) ~= "table" or (type(claims.uid) ~= "string" and type(claims.uid) ~= "number")
        or type(claims.exp) ~= "number" then return nil end
    claims.uid = tostring(claims.uid)
    if not require("novelia.domain.identity").validId(claims.uid) then return nil end
    return claims
end

local function verified(http, response, expected_uid, username)
    local token = type(response.body) == "string" and response.body:match("^%s*(.-)%s*$")
    local claims = Auth.claims(token)
    if not claims or claims.exp <= os.time() then return nil,{code="INVALID_SESSION",message="认证服务返回无效会话"} end
    if expected_uid and claims.uid ~= expected_uid then return nil,{code="ACCOUNT_CHANGED",message="刷新返回了不同账号，已拒绝使用"} end
    local folders,e = Client.new{http=http,token=token}:listFavoriteFolders()
    if not folders then return nil,e end
    -- Account identity becomes usable only after this authenticated API read.
    return {uid=claims.uid,username=username,token=token,expires_at=claims.exp,cookies=http.jar:snapshot(),verified=true}
end

function Auth.login(http, username, password)
    if type(username) ~= "string" or username == "" or type(password) ~= "string" or password == "" then
        return nil,{code="CREDENTIALS_REQUIRED",message="请输入用户名和密码"}
    end
    local response,e = http:request{auth=true,path="/api/v1/auth/login",method="POST",
        content_type="application/json",body=Codec.encode{username=username,password=password,app="n"}}
    if not response then return nil,e end
    return verified(http,response,nil,username)
end

function Auth.refreshSession(http, state)
    if not state or not state.uid then return nil,{code="AUTH_REQUIRED",message="请先登录"} end
    local response,e = http:request{auth=true,path="/api/v1/auth/refresh?app=n",method="POST"}
    if not response then return nil,e end
    return verified(http,response,state.uid,state.username)
end

return Auth
