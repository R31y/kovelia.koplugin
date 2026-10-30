local Page = require("novelia.domain.page")
local Util = require("novelia.domain.util")
local Search = {}; Search.__index = Search
Search.defaults={web={providers="kakuyomu,syosetu,novelup,hameln,pixiv,alphapolis",type=0,level=1,translate=0,sort=2},wenku={level=0}}
local function group()
    return {pages={},page_index=0,next_page=0,offset=0,loading=false,error=nil,fingerprints={}}
end

function Search.new(opts)
    return setmetatable({request=assert(opts.request),cancel=opts.cancel or function() end,
        generation=0,scope="web",filters=Util.copy(Search.defaults),web=group(),wenku=group(),page_size=opts.page_size or 9},Search)
end

function Search:submit(query,on_change,options)
    self.generation=self.generation+1
    self.cancel()
    if options then
        assert(options.scope=="web" or options.scope=="wenku")
        self.scope=options.scope
        self.filters=Util.copy(options.filters or self.filters)
    end
    self.query=query; self.web=group(); self.wenku=group(); self.on_change=on_change
    self:load(self.scope,0)
end

function Search:load(kind,index,force)
    local state = self[kind]
    if state.loading then return end
    if state.pages[index] and not force then state.page_index=index; state.offset=0; if self.on_change then self.on_change(kind) end; return end
    state.loading=true; state.error=nil; state.requested_page=index
    local generation=self.generation
    if self.on_change then self.on_change(kind) end
    local opts=Util.copy(self.filters[kind])
    opts.query=self.query; opts.page=index; opts.page_size=type(self.page_size)=="table" and assert(self.page_size[kind]) or self.page_size
    self.request(kind,opts,function(page,e)
        if generation ~= self.generation then return end
        state.loading=false
        if page then
            local accepted,err=Page.accept(state,page)
            if accepted then state.page_index=index; state.offset=0 else e=err end
        end
        state.error=e and e.code~="CANCELLED" and e or nil
        state.failed_page=e and index or nil
        if self.on_change then self.on_change(kind) end
    end)
end

function Search:setScope(scope)
    assert(scope=="web" or scope=="wenku")
    self.scope=scope
    for _,kind in ipairs({"web","wenku"}) do
        if scope==kind then
            if self.query and not self[kind].pages[0] and not self[kind].loading then self:load(kind,0) end
        end
    end
    if self.on_change then self.on_change() end
end

function Search.recent(store)
    local saved=store:get("search/recent",{})
    local recent,seen={},{}
    if type(saved)~="table" then return recent end
    for _,query in ipairs(saved) do
        if type(query)=="string" and query~="" and not seen[query] then
            recent[#recent+1]=query; seen[query]=true
            if #recent==12 then break end
        end
    end
    return recent
end

function Search.remember(store,query)
    query=query:match("^%s*(.-)%s*$")
    if query=="" then return true end
    local recent={query}
    for _,previous in ipairs(Search.recent(store)) do
        if previous~=query and #recent<12 then recent[#recent+1]=previous end
    end
    return store:put("search/recent",recent)
end

function Search.forget(store,query)
    local recent={}
    for _,previous in ipairs(Search.recent(store)) do
        if previous~=query then recent[#recent+1]=previous end
    end
    return store:put("search/recent",recent)
end
return Search
