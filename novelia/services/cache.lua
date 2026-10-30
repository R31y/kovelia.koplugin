local Codec = require("novelia.infra.codec")
local hash = require("novelia.infra.sha256")
local Cache = {}; Cache.__index = Cache

function Cache.new(opts)
    return setmetatable({store=assert(opts.store),clock=opts.clock or os.time,ttl=opts.ttl or 12*3600,
        budget=opts.budget or 16*1024*1024,index=opts.store:get("cache/index",{}) or {}},Cache)
end

function Cache:get(key)
    local id = hash(key)
    local item = self.store:get("cache/items/"..id)
    if type(item)~="table" or type(item.created_at)~="number" or item.value==nil then return nil end
    local meta = self.index[id]
    if meta then meta.accessed_at=self.clock() end
    return item.value,self.clock()-item.created_at < self.ttl,item.created_at
end

function Cache:put(key,value)
    local id, now = hash(key), self.clock()
    local bytes = #Codec.encode(value)
    -- Both an atomic snapshot and its recovery backup count against the cache allowance.
    if 2*(bytes+128) > self.budget then return false end
    local ok,e = self.store:put("cache/items/"..id,{value=value,created_at=now})
    if not ok then return nil,e end
    self.index[id]={bytes=2*(bytes+128),accessed_at=now}
    local total, candidates = 0, {}
    for k, entry in pairs(self.index) do total=total+entry.bytes; candidates[#candidates+1]={key=k,meta=entry} end
    table.sort(candidates,function(a,b) return a.meta.accessed_at < b.meta.accessed_at end)
    for _, candidate in ipairs(candidates) do
        if total <= self.budget then break end
        if candidate.key ~= id then
            local removed = self.store:remove("cache/items/"..candidate.key)
            if removed then total=total-candidate.meta.bytes; self.index[candidate.key]=nil end
        end
    end
    return self.store:put("cache/index",self.index)
end

function Cache:invalidate(key)
    local id = hash(key)
    local ok,e = self.store:remove("cache/items/"..id)
    if not ok then return nil,e end
    self.index[id]=nil
    return self.store:put("cache/index",self.index)
end
return Cache
