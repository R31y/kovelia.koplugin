local Hash=require("novelia.infra.sha256")
local Epub=require("novelia.infra.epub")
local Http=require("novelia.infra.http")
local Covers={}; Covers.__index=Covers

function Covers.new(opts)
    local root=opts.store.root.."/covers"
    Epub.mkdir(root)
    return setmetatable({store=opts.store,pool=opts.pool,root=root,budget=opts.budget or 64*1024*1024,
        index=opts.store:get("covers/index",{}) or {},jobs={},failures={},visible={},watchers={}},Covers)
end

function Covers:path(book)
    if not book.cover_url then return nil end
    local id=Hash(book.cover_url)
    local item=self.index[id]
    if item and Epub.exists(self.root.."/"..id.."."..item.extension) then
        item.accessed_at=os.time()
        return self.root.."/"..id.."."..item.extension
    end
end

function Covers:_save(id,asset)
    local path=self.root.."/"..id.."."..asset.extension
    if asset.bytes>self.budget then os.remove(asset.staging); return false end
    if Epub.exists(path) then os.remove(asset.staging)
    elseif not os.rename(asset.staging,path) then return false end
    self.index[id]={extension=asset.extension,bytes=asset.bytes,accessed_at=os.time()}
    local total,items=0,{}
    for key,item in pairs(self.index) do total=total+item.bytes; items[#items+1]={id=key,item=item} end
    table.sort(items,function(a,b) return a.item.accessed_at<b.item.accessed_at end)
    for _,candidate in ipairs(items) do
        if total<=self.budget then break end
        if not self.visible[candidate.id] then
            local old=self.root.."/"..candidate.id.."."..candidate.item.extension
            if os.remove(old) then total=total-candidate.item.bytes; self.index[candidate.id]=nil end
        end
    end
    self.store:put("covers/index",self.index)
    return true
end

-- Call with current, next, next-next screen in that order. Repaint never cancels jobs.
function Covers:queue(screens,view_id,on_ready)
    local rank={}
    self.visible={}
    self.watchers[view_id]=on_ready
    for screen,books in ipairs(screens) do
        for _,book in ipairs(books) do
            if book.cover_url then
                local id=Hash(book.cover_url)
                rank[id]=math.min(rank[id] or 999,screen)
                if screen==1 then self.visible[id]=true end
                local failure=self.failures[id]
                if not self:path(book) and not self.jobs[id] and (not failure or failure.attempts<2 and os.time()>failure.retry_at) then
                    local url=book.cover_url
                    local stage=self.root.."/"..id..".part"
                    local function cleanup() os.remove(stage); os.remove(stage..".tmp") end
                    local job=self.pool:submit(function()
                        local asset,e=Http.new{}:fetchAsset(url,{webp=true})
                        if not asset then return nil,e end
                        local ok,err=Epub.atomicWrite(stage,asset.body)
                        if not ok then return nil,err end
                        return {staging=stage,bytes=#asset.body,extension=asset.extension}
                    end,function(asset,e)
                        self.jobs[id]=nil
                        if asset then
                            if self:_save(id,asset) then
                                for _,watcher in pairs(self.watchers) do watcher(id) end
                            end
                        elseif not e or e.code~="CANCELLED" then
                            self.failures[id]={attempts=(failure and failure.attempts or 0)+1,retry_at=os.time()+(e and e.retry_after or 2)}
                        end
                    end,{kind="cover",priority=50+screen,group="covers",cleanup=cleanup})
                    job.cover_id=id
                    self.jobs[id]=job
                end
            end
        end
    end
    self.pool:reprioritize("covers",function(job) return 50+(rank[job.cover_id] or 20) end)
end

function Covers:unwatch(view_id) self.watchers[view_id]=nil end
return Covers
