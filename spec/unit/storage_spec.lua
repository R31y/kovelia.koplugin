local Store=require("novelia.infra.store")
local Cache=require("novelia.services.cache")
local Reading=require("novelia.services.reading")
local Identity=require("novelia.domain.identity")
local Language=require("novelia.domain.language")
local Epub=require("novelia.infra.epub")
local root=".work/unit-"..os.time().."-"..tostring({}):gsub("[^%w]","")
local function newStore(name) return Store.new{root=root.."/"..name,sync=false} end
return function(t)
    t.test("Atomic snapshots recover backup and reject executable or traversing keys",function()
        local store=newStore("atomic")
        t.ok(store:put("value",{n=1})); t.ok(store:put("value",{n=2}))
        local f=assert(io.open(assert(store:path("value")),"wb")); f:write("invalid"); f:close()
        t.eq(assert(store:get("value")).n,1)
        t.eq(store:put("../outside",{}),nil)
        t.ok(store:remove("value")); t.eq(store:get("value"),nil)
    end)
    t.test("Cache TTL serves stale data and LRU budget evicts only page cache",function()
        local store=newStore("cache"); local clock=10
        local cache=Cache.new{store=store,clock=function() return clock end,ttl=12,budget=1400}
        t.ok(store:put("progress/book",{chapter="kept"}))
        t.ok(cache:put("one",{body=string.rep("a",200)})); clock=11
        t.ok(cache:put("two",{body=string.rep("b",200)})); clock=12
        t.ok(cache:get("one")); clock=13
        t.ok(cache:put("three",{body=string.rep("c",200)}))
        t.eq(cache:get("two"),nil); t.ok(cache:get("one"))
        clock=30; local value,fresh=cache:get("one"); t.ok(value); t.eq(fresh,false)
        t.eq(store:get("progress/book").chapter,"kept")
    end)
    t.test("Missing web download resumes saved chapter and never the first chapter",function()
        local store=newStore("resume-web")
        local reading=Reading.new{store=store}
        local ref=Identity.book("web","novel","kakuyomu")
        local book={ref=ref,entries={{id="first"},{id="saved"},{id="last"}}}
        store:put("progress/"..ref.storage_key,{entry_id="saved",publication_id="deleted"})
        local resume=assert(reading:resolveResume(book,Language.profile()))
        t.eq(resume.entry.id,"saved"); t.ok(resume.reacquire)
        table.remove(book.entries,2)
        local missing,e=reading:resolveResume(book,Language.profile())
        t.eq(missing,nil); t.eq(e.code,"RESUME_TARGET_MISSING")
    end)
    t.test("Missing wenku download uses exact saved Unicode volume ID",function()
        local store=newStore("resume-wenku"); local reading=Reading.new{store=store}
        local ref=Identity.book("wenku","n")
        local book={ref=ref,entries={{id="一.epub"},{id="二 (新版).epub"}}}
        store:put("progress/"..ref.storage_key,{entry_id="二 (新版).epub",publication_id="gone"})
        t.eq(assert(reading:resolveResume(book)).entry.id,"二 (新版).epub")
    end)
    t.test("Preload skips headings and honours 0 through 3 on both sides",function()
        local book={entries={{id="a"},{kind="heading"},{id="b"},{id="c"},{kind="heading"},{id="d"},{id="e"},{id="f"},{id="g"}}}
        for n=0,3 do t.eq(#Reading.neighbors(book,"d",n),n*2) end
        local reading=Reading.new{store=newStore("preload")}
        local calls=0; reading.ready=function() return false end
        reading.obtain=function(_,_,_,_,done) calls=calls+1; done({}) end
        book.ref=Identity.book("web","n","p")
        reading:preload(book,{entry_id="d",language=Language.profile()},0); t.eq(calls,0)
        reading:preload(book,{entry_id="d",language=Language.profile()},2); t.eq(calls,4)
        t.eq(reading.store:get("history/index"),nil)
    end)
    t.test("Deleting one entry keeps other files, progress and sidecar annotations",function()
        local reading=Reading.new{store=newStore("delete")}
        local ref=Identity.book("wenku","book")
        local index={}
        for _,letter in ipairs({"a","b"}) do
            local id=string.rep(letter,64)
            local path=reading.root.."/files/"..id..".epub"
            assert(Epub.atomicWrite(path,"bytes"))
            index[id]={id=id,path=path,ref=ref,entry_id=letter,format="epub",bytes=5,language=Language.profile(),pinned=true}
            Epub.mkdir(path..".sdr"); assert(Epub.atomicWrite(path..".sdr/note","annotation"))
        end
        reading.store:put("downloads/index",index)
        reading.store:put("progress/"..ref.storage_key,{entry_id="a"})
        t.ok(reading:removeEntry(ref,"a"))
        t.eq(Epub.exists(index[string.rep("a",64)].path),false)
        t.ok(Epub.exists(index[string.rep("a",64)].path..".sdr/note"))
        t.ok(Epub.exists(index[string.rep("b",64)].path))
        t.eq(reading:progress(ref).entry_id,"a")
    end)
    t.test("Batch deletion removes selected versions and isolates books with matching chapter IDs",function()
        local reading=Reading.new{store=newStore("batch-delete")}
        local web=Identity.book("web","same","kakuyomu")
        local other=Identity.book("web","same","hameln")
        local wenku=Identity.book("wenku","same")
        local index={}
        for i,ref in ipairs({web,web,web,other,wenku}) do
            local id=string.rep(tostring(i),64)
            local path=reading.root.."/files/"..id..".txt"
            assert(Epub.atomicWrite(path,"bytes"))
            index[id]={id=id,path=path,ref=ref,entry_id=i==3 and "keep" or "same",format="txt",bytes=5}
            Epub.mkdir(path..".sdr"); assert(Epub.atomicWrite(path..".sdr/note","annotation"))
        end
        assert(reading.store:put("downloads/index",index))
        assert(reading.store:put("history/index",{saved=true}))
        assert(reading.store:put("progress/"..web.storage_key,{entry_id="same"}))
        t.ok(reading:removeEntries({[web.key]={same=true},[wenku.key]={same=true}}))
        for id,pub in pairs(index) do
            local kept=pub.ref.key==other.key or pub.entry_id=="keep"
            t.eq(Epub.exists(pub.path),kept)
            t.eq(reading:index()[id].removed==true,not kept)
            t.ok(Epub.exists(pub.path..".sdr/note"))
        end
        t.eq(reading:progress(web).entry_id,"same"); t.ok(reading.store:get("history/index").saved)
    end)
    t.test("Batch deletion reports failures, records partial success and rejects paths outside files",function()
        local reading=Reading.new{store=newStore("batch-delete-failure")}
        local ref=Identity.book("wenku","failure")
        local index={}
        for i=1,3 do
            local id=string.rep(tostring(i),64)
            local path=reading.root..(i==3 and "/outside-" or "/files/")..id..".txt"
            assert(Epub.atomicWrite(path,"bytes"))
            index[id]={id=id,path=path,ref=ref,entry_id=tostring(i),format="txt",bytes=5}
        end
        assert(reading.store:put("downloads/index",index))
        local remove=os.remove
        os.remove=function(path) -- luacheck: ignore 122 (temporary filesystem failure injection)
            if path==index[string.rep("2",64)].path then return nil,"synthetic denial" end
            return remove(path)
        end
        local ran,ok,e=pcall(reading.removeEntries,reading,{[ref.key]={["1"]=true,["2"]=true,["3"]=true}})
        os.remove=remove -- luacheck: ignore 122 (restore after protected call)
        t.ok(ran); t.eq(ok,nil); t.eq(e.code,"STORAGE_WRITE")
        t.eq(Epub.exists(index[string.rep("1",64)].path),false)
        t.ok(reading:index()[string.rep("1",64)].removed)
        t.ok(Epub.exists(index[string.rep("2",64)].path))
        t.ok(Epub.exists(index[string.rep("3",64)].path))
        t.eq(reading:index()[string.rep("2",64)].removed,nil)
    end)
end
