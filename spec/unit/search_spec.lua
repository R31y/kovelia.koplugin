local Search=require("novelia.services.search")
local function page(id,index,more)
    return {items={{ref={key=id}}},page_index=index or 0,page_count=3,has_more=more,fingerprint=id}
end
return function(t)
    t.test("Two sources return independently and preserve separate pages",function()
        local requests={}
        local s=Search.new{request=function(kind,opts,done) requests[#requests+1]={kind=kind,done=done,opts=opts} end}
        s:submit("one"); t.eq(#requests,1); t.eq(requests[1].kind,"web")
        s:setScope("wenku"); t.eq(#requests,2)
        requests[2].done(page("w0",0,true)); t.ok(s.wenku.pages[0]); t.eq(s.web.pages[0],nil)
        requests[1].done(page("n0",0,true)); s:load("web",1)
        requests[3].done(page("n1",1,false))
        t.eq(s.web.page_index,1); t.eq(s.wenku.page_index,0)
    end)
    t.test("Page sizes are independent by kind, with numeric compatibility",function()
        for _,sizes in ipairs({7,{web=5,wenku=9}}) do
            local requests={}
            local s=Search.new{page_size=sizes,request=function(kind,opts,done)
                requests[#requests+1]={kind=kind,opts=opts}; done(page(kind..opts.page,opts.page,true))
            end}
            s:submit(""); s:load("web",1); s:setScope("wenku"); s:setScope("web")
            t.eq(#requests,3); t.eq(s.web.page_index,1); t.eq(s.wenku.page_index,0)
            t.eq(requests[1].opts.page_size,type(sizes)=="table" and 5 or 7)
            t.eq(requests[2].opts.page_size,requests[1].opts.page_size)
            t.eq(requests[3].opts.page_size,type(sizes)=="table" and 9 or 7)
            s:submit("again"); t.eq(requests[4].opts.page_size,requests[1].opts.page_size)
        end
    end)
    t.test("Render callback can initialize a kind before its first request",function()
        local calls={}
        local s=Search.new{page_size={wenku=9},request=function(kind,opts,done)
            calls[#calls+1]=opts.page_size; done(page(kind))
        end}
        s:submit("",function() if s.scope=="web" then s.page_size.web=s.page_size.web or 4 end end,{scope="wenku"})
        s:setScope("web")
        t.eq(calls[1],9); t.eq(calls[2],4)
    end)
    t.test("Failed source retains sibling results and can retry",function()
        local requests={}
        local s=Search.new{request=function(_,_,done) requests[#requests+1]=done end}
        s:submit("x"); s:setScope("wenku"); requests[1](page("web")); requests[2](nil,{code="TIMEOUT"})
        t.ok(s.web.pages[0]); t.eq(s.wenku.error.code,"TIMEOUT")
        s:load("wenku",0,true); requests[3](page("wenku")); t.eq(s.wenku.error,nil)
    end)
    t.test("New generation rejects stale replies and resubmit uses the network",function()
        local callbacks={}
        local s=Search.new{request=function(_,_,cb) callbacks[#callbacks+1]=cb end}
        s:submit("old"); s:submit("new")
        callbacks[1](page("old")); t.eq(s.web.pages[0],nil)
        callbacks[2](page("new")); t.eq(s.web.pages[0].fingerprint,"new")
        s:submit("new"); t.eq(#callbacks,3)
    end)
    t.test("Scope switch reuses in-memory results",function()
        local calls=0
        local s=Search.new{request=function(kind,_,cb) calls=calls+1; cb(page(kind)) end}
        s:submit("x"); s:setScope("wenku"); s:setScope("web"); t.eq(calls,2)
    end)
    t.test("Filters are snapshotted, retained across pages and isolated by collection",function()
        local requests={}
        local s=Search.new{request=function(kind,opts,done) requests[#requests+1]={kind=kind,opts=opts,done=done} end}
        local filters={web={providers="hameln,pixiv",type=2,level=2,translate=2,sort=0},wenku={level=6}}
        s:submit("タイトル",nil,{scope="web",filters=filters}); s:setScope("wenku")
        filters.web.type=1; filters.wenku.level=4
        t.eq(requests[1].opts.providers,"hameln,pixiv"); t.eq(requests[1].opts.type,2)
        t.eq(requests[1].opts.level,2); t.eq(requests[1].opts.translate,2); t.eq(requests[1].opts.sort,0)
        t.eq(requests[2].opts.level,6); t.eq(requests[2].opts.providers,nil); t.eq(requests[2].opts.sort,nil)
        requests[1].done(page("first",0,true)); s:load("web",1)
        t.eq(requests[3].opts.type,2); t.eq(requests[3].opts.page,1); t.eq(requests[3].opts.query,"タイトル")
        requests[3].opts.type=3; t.eq(s.filters.web.type,2)
    end)
    t.test("Changing filters discards late responses and resets both result pages",function()
        local calls={}
        local s=Search.new{request=function(_,_,done) calls[#calls+1]=done end}
        s:submit("same"); s:setScope("wenku")
        local old=s.web
        s:submit("same",nil,{scope="web",filters={web={type=2},wenku={level=3}}})
        calls[1](page("old")); calls[2](page("old-wenku"))
        t.eq(s.web.pages[0],nil); t.eq(s.wenku.pages[0],nil); t.ok(s.web~=old)
        calls[3](page("new")); t.eq(s.web.pages[0].fingerprint,"new")
        t.eq(#calls,3)
    end)
    t.test("Blank keywords browse by filters and later scope switches retain them",function()
        local calls={}
        local s=Search.new{request=function(kind,opts,done) calls[#calls+1]={kind=kind,opts=opts}; done(page(kind)) end}
        s:submit("",nil,{scope="wenku",filters={web={providers="pixiv",level=0},wenku={level=5}}})
        t.eq(#calls,1); t.eq(calls[1].kind,"wenku"); t.eq(calls[1].opts.query,"")
        s:setScope("web"); t.eq(#calls,2); t.eq(calls[2].opts.providers,"pixiv"); t.eq(calls[2].opts.level,0)
        s:setScope("wenku"); t.eq(#calls,2)
    end)
    t.test("Search history persists, deduplicates, deletes one entry and isolates stores",function()
        local Store=require("novelia.infra.store")
        local root=".work/search-history-"..os.time().."-"..tostring({}):gsub("[^%w]","")
        local store=Store.new{root=root.."/alpha",sync=false}
        for i=1,15 do t.ok(Search.remember(store,"查询 "..i)) end
        t.ok(Search.remember(store,"  查询 8  ")); t.ok(Search.remember(store,"  "))
        local recent=Search.recent(Store.new{root=root.."/alpha",sync=false})
        t.eq(#recent,12); t.eq(recent[1],"查询 8"); t.eq(recent[2],"查询 15")
        t.ok(Search.forget(store,"查询 8")); recent=Search.recent(store)
        t.eq(#recent,11); t.eq(recent[1],"查询 15")
        t.eq(#Search.recent(Store.new{root=root.."/beta",sync=false}),0)
        for _,query in ipairs(recent) do t.ok(Search.forget(store,query)) end
        t.eq(#Search.recent(Store.new{root=root.."/alpha",sync=false}),0)
    end)
end
