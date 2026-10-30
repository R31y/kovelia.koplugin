local App=require("novelia.services.application")
local Store=require("novelia.infra.store")
local Cache=require("novelia.services.cache")
local Models=require("novelia.adapters.novelia.models")
local Identity=require("novelia.domain.identity")
local root=".work/unit-detail-cache-"..os.time().."-"..tostring({}):gsub("[^%w]","")

local function fixture(name,kind)
    local cache=Cache.new{store=Store.new{root=root.."/"..name,sync=false}}
    local context={partition="guest",cache=cache}
    local app=setmetatable({session={generation=0},inflight={},requests={}},App)
    function app:context() return context end
    function app:request(method,args,done)
        self.requests[#self.requests+1]={method=method,ref=args[1],done=done}
    end
    local ref=Identity.book(kind,"synthetic",kind=="web" and "kakuyomu" or nil)
    return app,cache,ref,"detail:"..ref.key
end

return function(t)
    t.test("Fresh legacy details refresh once and persist enriched metadata for both kinds",function()
        for _,kind in ipairs({"web","wenku"}) do
            local app,cache,ref,key=fixture("upgrade-"..kind,kind)
            t.ok(cache:put(key,{ref=ref,title="旧详情",summary="可离线查看"}))
            local seen={}
            local function receive(value,e,meta) seen[#seen+1]={value=value,error=e,meta=meta} end
            app:detail({ref=ref},receive)
            t.eq(#seen,1); t.eq(seen[1].value.title,"旧详情"); t.ok(seen[1].meta.stale)
            t.eq(#app.requests,1); t.eq(app.requests[1].method,kind=="web" and "getWebDetail" or "getWenkuDetail")
            t.eq(app.requests[1].ref.key,ref.key)
            app:detail({ref=ref},receive)
            t.eq(#app.requests,1) -- Concurrent opens share the enrichment request.
            local enriched=Models[kind]({titleZh="新详情",keywords={"奇幻"},authors={"作者"}},ref)
            app.requests[1].done(enriched)
            t.eq(#seen,4); t.eq(seen[3].value.tags[1],"奇幻"); t.eq(seen[4].value.authors[1],"作者")
            t.eq(cache:get(key).tags[1],"奇幻")
            app:detail({ref=ref},receive)
            t.eq(#app.requests,1); t.eq(#seen,5); t.eq(seen[5].meta.stale,false)
        end
    end)
    t.test("Fresh details with empty metadata arrays do not refetch unless explicitly refreshed",function()
        for _,kind in ipairs({"web","wenku"}) do
            local app,cache,ref,key=fixture("empty-"..kind,kind)
            t.ok(cache:put(key,Models[kind]({},ref)))
            local calls=0
            local function receive(value,_,meta)
                calls=calls+1; t.eq(#value.tags,0); t.eq(meta.stale,false)
            end
            app:detail({ref=ref},receive)
            app:detail({ref=ref},receive)
            t.eq(calls,2); t.eq(#app.requests,0)
            app:detail({ref=ref},receive,true)
            t.eq(#app.requests,1)
        end
    end)
    t.test("Failed enrichment keeps legacy details available offline and allows retry",function()
        local app,cache,ref,key=fixture("offline","web")
        t.ok(cache:put(key,{ref=ref,title="离线详情",entries={{id="saved"}}}))
        local displayed,last_error,retained
        local function receive(value,e,meta)
            if value then displayed=value end
            last_error=e; retained=meta.retained
        end
        app:detail({ref=ref},receive)
        app.requests[1].done(nil,{code="NETWORK",message="离线"})
        t.eq(displayed.title,"离线详情"); t.eq(displayed.entries[1].id,"saved")
        t.eq(last_error.code,"NETWORK"); t.ok(retained)
        t.eq(cache:get(key).title,"离线详情")
        app:detail({ref=ref},receive)
        t.eq(#app.requests,2)
    end)
end
