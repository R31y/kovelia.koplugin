local Auth = require("novelia.adapters.novelia.auth")
local Http = require("novelia.infra.http")
local Identity = require("novelia.domain.identity")
local Util = require("novelia.domain.util")
local Session = {}; Session.__index = Session

function Session.new(opts)
    local self = setmetatable({store=opts.store,pool=opts.pool,http_options=opts.http_options or {},
        clock=opts.clock or os.time,generation=0,waiters={}},Session)
    local state = self.store:get("session")
    if state and state.verified and Identity.validId(state.uid) and type(state.token) == "string" then self.state=state end
    self.offline_partition = self.store:get("offline-profile","guest")
    if type(self.offline_partition) ~= "string" or not self.offline_partition:match("^[%w%-]+$") then self.offline_partition="guest" end
    return self
end

function Session:partition() return self.state and Identity.account(self.state.uid) or self.offline_partition end
function Session:snapshot() return self.state and Util.copy(self.state) end
function Session:http(snapshot)
    local opts = Util.copy(self.http_options)
    opts.cookies = snapshot and snapshot.cookies or nil
    return Http.new(opts)
end

function Session:_protect()
    local ok, ffi = pcall(require,"ffi")
    if not ok then return end
    pcall(ffi.cdef,"int chmod(const char *path, unsigned int mode);")
    local path = self.store:path("session")
    pcall(function() ffi.C.chmod(path,384); ffi.C.chmod(path..".bak",384) end)
end

function Session:_install(state)
    local ok,e = self.store:put("session",state)
    if not ok then return nil,e end
    self:_protect()
    self.state=state
    self.offline_partition=Identity.account(state.uid)
    self.store:put("offline-profile",self.offline_partition)
    return true
end

function Session:login(username,password,done)
    self.generation=self.generation+1
    local generation=self.generation
    self.pool:cancelGroup("session")
    local pending=self.waiters; self.waiters={}; self.refreshing=false
    for _,callback in ipairs(pending) do callback(nil,{code="CANCELLED",message="账号已切换"}) end
    self.pool:submit(function() return Auth.login(self:http(),username,password) end,function(state,e)
        if generation ~= self.generation then return end
        if state then
            local ok,err=self:_install(state)
            if not ok then state,e=nil,err end
        end
        done(state,e)
    end,{kind="auth",group="session",priority=0,timeout=70})
end

function Session:ensure(done, force)
    if not self.state then done(nil,{code="AUTH_REQUIRED",message="请先登录"}); return end
    if not force and (self.state.expires_at or 0) > self.clock()+60 then done(self:snapshot()); return end
    self.waiters[#self.waiters+1]=done
    if self.refreshing then return end
    self.refreshing=true
    local generation,snapshot=self.generation,self:snapshot()
    self.pool:submit(function() return Auth.refreshSession(self:http(snapshot),snapshot) end,function(state,e)
        if generation ~= self.generation then return end
        self.refreshing=false
        if state then
            local ok,err=self:_install(state)
            if not ok then state,e=nil,err end
        elseif e and (e.code=="AUTH_REQUIRED" or e.code=="FORBIDDEN" or e.code=="ACCOUNT_CHANGED") then
            self.store:remove("session"); self.state=nil
        end
        local waiters=self.waiters; self.waiters={}
        for _,callback in ipairs(waiters) do callback(state,e) end
    end,{kind="auth",group="session",priority=0,timeout=70})
end

function Session:logout()
    self.generation=self.generation+1
    self.pool:cancelGroup("session")
    self.state=nil; self.refreshing=false
    local waiters=self.waiters; self.waiters={}
    for _,callback in ipairs(waiters) do callback(nil,{code="AUTH_REQUIRED",message="已退出账号"}) end
    return self.store:remove("session")
end
return Session
