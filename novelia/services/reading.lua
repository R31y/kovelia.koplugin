local Identity=require("novelia.domain.identity")
local Language=require("novelia.domain.language")
local Epub=require("novelia.infra.epub")
local Files=require("novelia.infra.files")
local Hash=require("novelia.infra.sha256")
local Reading={}; Reading.__index=Reading

function Reading.new(opts)
    local self=setmetatable({store=opts.store,app=opts.app,root=opts.store.root,sequence=0,budget=128*1024*1024},Reading)
    Epub.mkdir(self.root.."/staging"); Epub.mkdir(self.root.."/files")
    return self
end
function Reading:index() return self.store:get("downloads/index",{}) or {} end
function Reading:progress(ref) return self.store:get("progress/"..ref.storage_key) end
function Reading:book(ref) return self.store:get("books/"..ref.storage_key) end

function Reading:safePath(pub)
    return pub and type(pub.id)=="string" and #pub.id==64 and pub.id:match("^[a-f0-9]+$")
        and (pub.format=="epub" or pub.format=="txt") and pub.path==self.root.."/files/"..pub.id.."."..pub.format
end
function Reading:exists(pub)
    return self:safePath(pub) and not pub.removed and Files.size(pub.path)==pub.bytes
end

function Reading:ready(book,entry,profile)
    profile=Language.profile(profile)
    local selected
    for _,pub in pairs(self:index()) do
        if pub.ref.key==book.ref.key and pub.entry_id==entry.id and pub.language.key==profile.key and self:exists(pub)
            and (not selected or pub.downloaded_at>selected.downloaded_at) then selected=pub end
    end
    return selected
end

local function entryById(book,id)
    for _,entry in ipairs(book.entries or {}) do if entry.id==id then return entry end end
end
Reading.entryById=entryById

function Reading:resolveResume(book,profile)
    profile=Language.profile(profile)
    local progress=self:progress(book.ref)
    if progress then
        local pub=self:index()[progress.publication_id]
        if pub and pub.language.key==profile.key and self:exists(pub) then return {publication=pub,progress=progress} end
        local entry=entryById(book,progress.entry_id)
        if not entry then return nil,{code="RESUME_TARGET_MISSING",message="上次阅读的章节或卷已不在目录中，请手动选择；本机断点已保留"} end
        return {entry=entry,progress=progress,reacquire=true,profile=profile}
    end
    for _,entry in ipairs(book.entries or {}) do if entry.id then return {entry=entry,profile=profile} end end
    return nil,{code="NO_READABLE_ENTRY",message="此作品暂无可读取的章节或卷"}
end

function Reading:_stage()
    self.sequence=self.sequence+1
    return self.root.."/staging/"..Hash(tostring(os.time())..":"..tostring(self)..":"..self.sequence)..".part"
end

function Reading.prepareWeb(client,book,entry,profile,stage,opts)
    local chapter,e=client:getWebChapter(book.ref,entry.id)
    if not chapter then return nil,e end
    local selection,err=Language.select(chapter,profile,opts.allow_original)
    if not selection then return nil,err end
    local images,assets,asset_bytes,asset_versions,attempted={}, {},0,{},{}
    local image_count=0
    local image_deadline=require("socket").gettime()+30
    for _,paragraph in ipairs(selection.paragraphs) do
        local url=paragraph.image_url
        if url and not attempted[url] and image_count<20 and asset_bytes<32*1024*1024 and require("socket").gettime()<image_deadline then
            attempted[url]=true; image_count=image_count+1
            local asset=client.http:fetchAsset(url,{timeout=math.min(10,image_deadline-require("socket").gettime())})
            if asset and asset_bytes+#asset.body<=32*1024*1024 then
                local name="images/"..Hash(url).."."..asset.extension
                images[url]=name; asset_bytes=asset_bytes+#asset.body
                assets[#assets+1]={name=name,data=asset.body,media_type=asset.mime}
                asset_versions[#asset_versions+1]=Hash(asset.body)
            end
        end
    end
    local xhtml,missing_images=Language.xhtml(selection,images)
    local revision=Hash(Identity.pack(profile.key,xhtml,table.concat(asset_versions)))
    local built,build_error=Epub.build{path=stage,title=book.title.." — "..entry.title,book_id=book.ref.storage_key,
        revision=revision,author=book.author,source_url=book.canonical_url,assets=assets,
        chapters={{chapter_key=entry.id,title=entry.title,xhtml=xhtml,content_revision=revision}}}
    if not built then return nil,build_error end
    local integrity,validation_error=Files.validate(stage,"chapter.epub")
    if not integrity then os.remove(stage); return nil,validation_error end
    integrity.missing_images=missing_images; integrity.missing_translations=selection.missing
    integrity.complete=missing_images==0 and (selection.complete or opts.allow_original==true)
    return {staging=stage,integrity=integrity,prev_id=chapter.prevId,next_id=chapter.nextId,
        original_only=selection.original_only}
end

function Reading.prepareWenku(client,book,entry,profile,stage)
    local target,e=client:resolveWenkuDownload(book.ref,entry.id,profile)
    if not target then return nil,e end
    local response,err=client.http:request{path=target.path,token=client.token,output=stage,
        accept="application/epub+zip, text/plain, application/octet-stream",max_bytes=256*1024*1024,idle_timeout=30,total_timeout=900}
    if not response then return nil,err end
    local integrity,validation_error=Files.validate(stage,target.filename,response.headers)
    if not integrity then os.remove(stage); return nil,validation_error end
    integrity.complete=true
    return {staging=stage,integrity=integrity}
end

function Reading:commit(book,entry,profile,result,opts)
    local integrity=result.integrity
    local id=Hash(Identity.pack(book.ref.key,entry.id,profile.key,integrity.sha256))
    local path=self.root.."/files/"..id.."."..integrity.format
    local ok,e=Files.commit(result.staging,path,integrity.sha256,result.existing_sha256)
    if not ok then return nil,e end
    local index=self:index()
    local prior=index[id]
    local pub={id=id,ref=book.ref,title=book.title,entry_id=entry.id,entry_title=entry.title,language=profile,
        revision=integrity.sha256,path=path,format=integrity.format,bytes=integrity.bytes,integrity=integrity,
        pinned=not opts.prefetch or prior and prior.pinned or false,downloaded_at=os.time(),accessed_at=os.time(),
        prev_id=result.prev_id,next_id=result.next_id}
    index[id]=pub
    ok,e=self.store:put("books/"..book.ref.storage_key,book)
    if not ok then return nil,e end
    ok,e=self.store:put("downloads/index",index)
    if not ok then return nil,e end
    self:evictPrefetch()
    return pub
end

function Reading:obtain(book,entry,profile,done,opts)
    opts=opts or {}; profile=Language.profile(profile)
    if not entry or not entry.id then done(nil,{code="INVALID_ENTRY",message="请选择章节或实际文件卷"}); return end
    if not opts.force then
        local ready=self:ready(book,entry,profile)
        if ready then if not opts.prefetch then self:pin(ready) end; done(ready); return end
    end
    local stage=self:_stage()
    local function cleanup() os.remove(stage); os.remove(stage..".tmp") end
    local generation=self.app.session.generation
    self.app:task(function(client)
        local result,e
        if book.ref.kind=="web" then result,e=Reading.prepareWeb(client,book,entry,profile,stage,opts)
        else result,e=Reading.prepareWenku(client,book,entry,profile,stage) end
        if result then
            local id=Hash(Identity.pack(book.ref.key,entry.id,profile.key,result.integrity.sha256))
            -- Hash a duplicate large volume in the worker, before the parent commits its index.
            result.existing_sha256=Hash.file(self.root.."/files/"..id.."."..result.integrity.format)
        end
        return result,e
    end,function(result,e)
        if result and generation==self.app.session.generation then
            local pub,err=self:commit(book,entry,profile,result,opts)
            if not pub then cleanup() end
            done(pub,err)
        else cleanup(); done(nil,e or {code="CANCELLED",message="操作已取消"}) end
    end,{kind="download",group=opts.prefetch and "prefetch" or "reading",priority=opts.prefetch and 80 or 2,
        timeout=book.ref.kind=="wenku" and 950 or 180,cleanup=cleanup})
end

function Reading:pin(pub)
    local index=self:index()
    if index[pub.id] then
        index[pub.id].pinned=true; index[pub.id].accessed_at=os.time()
        self.store:put("downloads/index",index)
    end
end

function Reading:removeEntry(ref,entry_id)
    return self:removeEntries({[ref.key]={[entry_id]=true}})
end

-- Selection is keyed by full book identity and chapter/volume ID, not title.
function Reading:removeEntries(selected)
    local index=self:index()
    local failure
    for _,pub in pairs(index) do
        local entries=selected[pub.ref.key]
        if entries and entries[pub.entry_id] and not pub.removed then
            if not self:safePath(pub) then
                failure=failure or {code="STORAGE_WRITE",message="下载路径无效，未删除该文件"}
            elseif Epub.exists(pub.path) and not os.remove(pub.path) then
                failure=failure or {code="STORAGE_WRITE",message="部分下载文件无法删除，请重试"}
            else pub.removed=true end
        end
    end
    -- Native .sdr files, local history, book metadata and older annotations stay intact.
    local ok,e=self.store:put("downloads/index",index)
    if not ok then return nil,e end
    if failure then return nil,failure end
    return true
end

function Reading:evictPrefetch()
    local index=self:index()
    local candidates,total={},0
    for _,pub in pairs(index) do
        if not pub.pinned and self:exists(pub) then total=total+pub.bytes; candidates[#candidates+1]=pub end
    end
    table.sort(candidates,function(a,b) return a.accessed_at<b.accessed_at end)
    local changed=false
    for _,pub in ipairs(candidates) do
        if total<=self.budget then break end
        if os.remove(pub.path) then total=total-pub.bytes; pub.removed=true; changed=true end
    end
    if changed then self.store:put("downloads/index",index) end
end

function Reading.neighbors(book,id,count)
    local index
    for i,entry in ipairs(book.entries or {}) do if entry.id==id then index=i; break end end
    local entries={}
    if not index then return entries end
    for _,step in ipairs({1,-1}) do
        local found,i=0,index+step
        while book.entries[i] and found<count do
            if book.entries[i].id then entries[#entries+1]=book.entries[i]; found=found+1 end
            i=i+step
        end
    end
    return entries
end

function Reading:preload(book,pub,count)
    if book.ref.kind~="web" or count==0 then return end
    for _,entry in ipairs(Reading.neighbors(book,pub.entry_id,count)) do
        if not self:ready(book,entry,pub.language) then self:obtain(book,entry,pub.language,function() end,{prefetch=true}) end
    end
end

function Reading:saveProgress(pub,xpointer)
    if not xpointer or not pub then return end
    local old=self:progress(pub.ref) or {}
    local same=old.publication_id==pub.id and old.xpointer==xpointer
    local position={book_ref=pub.ref,title=pub.title,entry_id=pub.entry_id,
        chapter_id=pub.ref.kind=="web" and pub.entry_id or nil,volume_id=pub.ref.kind=="wenku" and pub.entry_id or nil,
        publication_id=pub.id,file_revision=pub.revision,language=pub.language,xpointer=xpointer,
        local_seq=(old.local_seq or 0)+(same and 0 or 1),updated_at=os.time()}
    local ok,e=self.store:put("progress/"..pub.ref.storage_key,position)
    if not ok then return nil,e end
    local history=self.store:get("history/index",{}) or {}
    history[pub.ref.storage_key]=position
    ok,e=self.store:put("history/index",history)
    if not ok then return nil,e end
    self:pin(pub)
    return position
end
return Reading
