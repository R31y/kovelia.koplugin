-- At most one real web chapter and one official wenku volume. No account writes.
require("setupkoenv")
local root,output=assert(arg[1]),assert(arg[2])
package.path=root.."/?.lua;"..package.path
local Client=require("novelia.adapters.novelia.client")
local Identity=require("novelia.domain.identity")
local Store=require("novelia.infra.store")
local Reading=require("novelia.services.reading")
local Language=require("novelia.domain.language")
local Codec=require("novelia.infra.codec")
local clock=require("socket").gettime
local client=Client.new{}
local report={environment="WSL Ubuntu-24.04 / KOReader v2026.07.1 / anonymous",checks={},started_at=os.date("!%Y-%m-%dT%H:%M:%SZ")}
local function save()
    local f=assert(io.open(output.."/report.json","wb")); f:write(Codec.encode(report)); f:close()
end
local function check(name,task)
    local start=clock()
    local ok,value,e=pcall(task)
    local passed=ok and value~=nil
    report.checks[#report.checks+1]={name=name,passed=passed,seconds=clock()-start,error=not passed and (e and e.code or "PROBE_FAILED") or nil}
    print((passed and "PASS " or "FAIL ")..name..string.format(" %.3fs",clock()-start))
    save()
    return passed and value or nil
end
local web_page=check("anonymous_web_home",function() return client:listWeb{page_size=2} end)
check("anonymous_wenku_home",function() return client:listWenku{page_size=2} end)
check("web_unicode_search",function() return client:listWeb{query="魔法",page_size=2} end)
check("wenku_unicode_search",function() return client:listWenku{query="魔法",page_size=2} end)
local store=Store.new{root=output.."/library",max_bytes=16*1024*1024}
local reading=Reading.new{store=store}
if web_page and web_page.items[1] then
    local book=check("web_detail",function() return client:getWebDetail(web_page.items[1].ref) end)
    if book then
        local entry
        for _,candidate in ipairs(book.entries) do if candidate.id then entry=candidate; break end end
        if entry then
            local result=check("web_chapter_to_epub",function()
                return Reading.prepareWeb(client,book,entry,Language.profile(),reading.root.."/staging/live-web.part",{allow_original=true})
            end)
            if result then
                local pub=assert(reading:commit(book,entry,Language.profile(),result,{}))
                report.web_publication=pub; report.web_integrity=result.integrity; save()
            end
        end
    end
end
-- Ordinary public sample already identified during planning, not a guessed ASIN.
local wenku=check("wenku_detail",function() return client:getWenkuDetail(Identity.book("wenku","6450c3fd84972153850fa7ab")) end)
if wenku and wenku.entries[1] then
    local entry=wenku.entries[1]
    local result=check("wenku_official_volume_stream",function()
        return Reading.prepareWenku(client,wenku,entry,Language.profile(),reading.root.."/staging/live-wenku.part")
    end)
    if result then
        report.wenku_publication=assert(reading:commit(wenku,entry,Language.profile(),result,{}))
        report.wenku_integrity=result.integrity; save()
    end
end
report.finished_at=os.date("!%Y-%m-%dT%H:%M:%SZ")
save()
for _,item in ipairs(report.checks) do if not item.passed then os.exit(1) end end
