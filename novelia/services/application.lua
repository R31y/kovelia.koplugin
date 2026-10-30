local Store=require("novelia.infra.store")
local Cache=require("novelia.services.cache")
local Session=require("novelia.services.session")
local Client=require("novelia.adapters.novelia.client")
local Pool=require("novelia.koreader.pool")
local Identity=require("novelia.domain.identity")
local Language=require("novelia.domain.language")
local Util=require("novelia.domain.util")
local App={}; App.__index=App

function App.new(opts)
    local store=Store.new{root=opts.root,max_bytes=16*1024*1024}
    assert(store:mkdir(opts.root))
    local preferences=store:get("preferences",{}) or {}
    local self=setmetatable({root=opts.root,store=store,partitions={},inflight={},http_options=opts.http_options or {},
        preferences={preload=({[0]=0,[1]=1,[2]=2,[3]=3})[preferences.preload] or 1,
            cover_concurrency=({[4]=4,[8]=8,[16]=16})[preferences.cover_concurrency] or 8,
            language=Language.profile(preferences.language)}},App)
    self.pool=opts.pool or Pool.new{covers=self.preferences.cover_concurrency}
    self.session=Session.new{store=store,pool=self.pool,http_options=self.http_options}
    self.covers=require("novelia.services.covers").new{store=store,pool=self.pool}
    return self
end

function App:context()
    local partition=self.session:partition()
    if not self.partitions[partition] then
        local store=Store.new{root=self.root.."/accounts/"..partition,max_bytes=16*1024*1024}
        store:mkdir(store.root)
        local context={partition=partition,store=store,cache=Cache.new{store=store}}
        context.reading=require("novelia.services.reading").new{store=store,app=self}
        self.partitions[partition]=context
    end
    return self.partitions[partition]
end

function App:savePreferences()
    self.pool.limits.cover=self.preferences.cover_concurrency
    return self.store:put("preferences",self.preferences)
end

-- Read tasks only. A single Session owner coordinates refresh and retries one read.
function App:task(task,done,opts)
    opts=opts or {}
    local generation=self.session.generation
    local function finish(value,e)
        if generation~=self.session.generation then
            if opts.cleanup then pcall(opts.cleanup) end
            done(nil,{code="CANCELLED",message="账号已切换"})
        else done(value,e) end
    end
    local function dispatch(snapshot,retried)
        if generation~=self.session.generation then finish(nil); return end
        if self.retry_until and os.time()<self.retry_until then
            finish(nil,{code="RATE_LIMITED",message="网站要求稍后重试",retryable=true,retry_after=self.retry_until-os.time()}); return
        end
        local http_options=Util.copy(self.http_options)
        local token=snapshot and snapshot.token
        self.pool:submit(function()
            local client=Client.new{http=require("novelia.infra.http").new(http_options),token=token}
            return task(client)
        end,function(value,e)
            if generation~=self.session.generation then finish(nil); return end
            if e and e.code=="AUTH_REQUIRED" and self.session.state and not retried then
                if self.session.state.token~=token then dispatch(self.session:snapshot(),true)
                else self.session:ensure(function(state,err) if state then dispatch(state,true) else finish(nil,err) end end,true) end
            else
                if e and e.retry_after then self.retry_until=os.time()+e.retry_after end
                finish(value,e)
            end
        end,opts)
    end
    if opts.auth and not self.session.state then finish(nil,{code="AUTH_REQUIRED",message="请先登录"}); return end
    if self.session.state then
        self.session:ensure(function(state,e) if state then dispatch(state,false) else finish(nil,e) end end)
    else dispatch(nil,false) end
end

function App:request(method,args,done,opts)
    args=args or {}
    self:task(function(client) return client[method](client,unpack(args)) end,done,opts)
end

function App:cached(key,method,args,done,opts)
    opts=opts or {}
    if opts.auth and not self.session.state then done(nil,{code="AUTH_REQUIRED",message="请先登录"}); return end
    local context=self:context()
    local value,fresh=context.cache:get(key)
    if fresh and opts.validate and not opts.validate(value) then fresh=false end
    if value~=nil then done(value,nil,{cached=true,stale=not fresh}) end
    if fresh and not opts.force then return end
    local request_key=Identity.pack(context.partition,key,tostring(self.session.generation))
    if self.inflight[request_key] then self.inflight[request_key][#self.inflight[request_key]+1]=done; return end
    self.inflight[request_key]={done}
    self:request(method,args,function(result,e)
        local callbacks=self.inflight[request_key] or {}
        self.inflight[request_key]=nil
        if result~=nil then context.cache:put(key,result) end
        for _,callback in ipairs(callbacks) do callback(result,e,{refresh=true,retained=value~=nil}) end
    end,{auth=opts.auth,group=opts.group or "pages",priority=opts.force and 4 or value and 30 or 10})
end

function App:detail(book,done,force)
    self:cached("detail:"..book.ref.key,book.ref.kind=="web" and "getWebDetail" or "getWenkuDetail",{book.ref},done,
        {force=force,validate=function(value)
            -- Pre-metadata caches remain readable offline, but need enrichment even inside the TTL.
            -- Empty arrays are valid: some sources have no tags or named authors.
            return type(value)=="table" and type(value.tags)=="table" and type(value.attentions)=="table"
                and type(value.authors)=="table"
        end})
end

function App:login(username,password,done)
    self.pool:cancelGroup()
    self.session:login(username,password,done)
end

function App:logout()
    local ok,e=self.session:logout()
    self.pool:cancelGroup()
    return ok,e
end
return App
