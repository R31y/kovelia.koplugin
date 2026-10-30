require("setupkoenv")
local root,origin,output=assert(arg[1]),assert(arg[2]),assert(arg[3])
package.path=root.."/?.lua;"..package.path
local Http=require("novelia.infra.http")
local Auth=require("novelia.adapters.novelia.auth")
local Client=require("novelia.adapters.novelia.client")
local Identity=require("novelia.domain.identity")
local Reading=require("novelia.services.reading")
local Language=require("novelia.domain.language")
local Store=require("novelia.infra.store")
local Codec=require("novelia.infra.codec")
local Files=require("novelia.infra.files")
local opts={origin=origin,auth_origin=origin,test_mode=true}
local http=Http.new(opts)
local session,e=Auth.login(http,"alpha","synthetic-password")
assert(session,e and e.message)
assert(session.verified and session.uid=="alpha" and #session.cookies==1)
local client=Client.new{http=http,token=session.token}
assert(client:listWeb{query="filters-contract",providers="hameln,pixiv",type=2,level=2,translate=2,sort=0})
assert(client:listWenku{query="filters-contract",level=6})
print("PASS distinct web/wenku search filters across real loopback HTTP")
local folders=assert(client:listFavoriteFolders())
assert(#folders.web==2 and folders.web[1].id~="default")
assert(#assert(client:listWebFavorites(folders.web[1].id)).items==1)
assert(#assert(client:listWenkuFavorites(folders.wenku[1].id)).items==0)
local history=assert(client:listWebHistory())
assert(history.items[1].last_read_at and not history.items[1].website_chapter_id)
assert(client:getHistoryPaused()==false)
local web=assert(client:getWebDetail(Identity.book("web","web-0","kakuyomu")))
assert(web.website_chapter_id=="chapter-2")
assert(web.summary_jp=="日本語の合成紹介" and web.total_characters==1388000 and web.visited==63000)
assert(web.points==7800 and web.updated_at==1700000003 and web.tags[1]=="病娇")
local comments=assert(client:listComments(web.ref,{page=1,page_size=3}))
assert(comments.total==7 and comments.page_count==3 and comments.has_more and #comments.items==3)
assert(comments.items[1].subjectKey=="web-kakuyomu-web-0")
assert(comments.items[2].content=="该评论已隐藏" and comments.items[3].content=="[屏蔽]")
comments=assert(client:listComments(web.ref,{page=3,page_size=3}))
assert(#comments.items==1 and comments.items[1].id==7 and not comments.has_more)
local replies=assert(client:listComments(web.ref,{page=2,page_size=3,root_id=1}))
assert(#replies.items==1 and replies.items[1].rootId==1 and not replies.has_more)
local wenku_comments=assert(client:listComments(Identity.book("wenku","卷 / 一"),{page=1}))
assert(wenku_comments.items[1].subjectKey=="wenku-卷 / 一")
print("PASS bilingual metadata and actual forum requests: encoded subjects, one-based pages, replies, moderation and cookie isolation")
local refreshed=assert(Auth.refreshSession(http,session))
assert(refreshed.uid==session.uid and refreshed.token~=session.token)
print("PASS login, cookie refresh, custom folders, empty wenku favorites and distinct website position")
local reading=Reading.new{store=Store.new{root=output.."/library"}}
local wenku=assert(client:getWenkuDetail(Identity.book("wenku","wenku-0")))
local result,err=Reading.prepareWenku(client,wenku,wenku.entries[1],Language.profile(),reading.root.."/staging/volume.part")
assert(result,err and err.message)
assert(result.integrity.format=="epub" and result.integrity.bytes>1000)
local pub=assert(reading:commit(wenku,wenku.entries[1],Language.profile(),result,{}))
assert(reading:exists(pub))
for _,name in ipairs({"html.epub","bad.epub"}) do
    local value,failure=Reading.prepareWenku(client,wenku,{id=name},Language.profile(),reading.root.."/staging/failure.part")
    assert(not value and failure.code=="INVALID_FILE",name.." was accepted")
    assert(not Files.size(reading.root.."/staging/failure.part"),"failed file was retained")
end
local plain=assert(Reading.prepareWenku(client,wenku,{id="plain.txt"},Language.profile(),reading.root.."/staging/plain.part"))
assert(plain.integrity.format=="txt")
print("PASS real redirects, auth stripping, streaming EPUB/TXT, corrupt CRC and HTML rejection")

-- Use the actual process pool without a display; the event scheduler is explicit.
local now=require("socket").gettime
local scheduled={}
local pool=require("novelia.koreader.pool").new{
    schedule=function(delay,fn) scheduled[#scheduled+1]={time=now()+delay,fn=fn} end,
    unschedule=function(fn) for i=#scheduled,1,-1 do if scheduled[i].fn==fn then table.remove(scheduled,i) end end end,
}
local function waitUntil(condition,seconds)
    local deadline=now()+seconds
    while not condition() do
        assert(now()<deadline,"async contract timeout")
        table.sort(scheduled,function(a,b) return a.time<b.time end)
        if scheduled[1] and scheduled[1].time<=now() then local task=table.remove(scheduled,1); task.fn()
        else require("ffi/util").usleep(10000) end
    end
end
local app=require("novelia.services.application").new{root=output.."/app",pool=pool,http_options=opts}
local login_done=false
app:login("alpha","synthetic-password",function(value,failure) assert(value,failure and failure.message); login_done=true end)
waitUntil(function() return login_done end,5)
local function stats()
    local raw=assert(Http.new(opts):request{path="/__stats"})
    return Codec.decode(raw.body)
end
local before=stats()["/api/v1/auth/refresh"] or 0
app.session.state.expires_at=0
local reads=0
for _=1,2 do app:request("listFavoriteFolders",{},function(value,failure) assert(value,failure and failure.message); reads=reads+1 end,{auth=true}) end
waitUntil(function() return reads==2 end,8)
assert(stats()["/api/v1/auth/refresh"]==before+1,"concurrent expired requests triggered multiple refreshes")
print("PASS two concurrent expired reads share one refresh and retry successfully")

assert(Http.new(opts):request{path="/__expire",method="POST"})
before=stats()["/api/v1/auth/refresh"]
reads=0
for _=1,2 do app:request("listFavoriteFolders",{},function(value,failure) assert(value,failure and failure.message); reads=reads+1 end,{auth=true}) end
waitUntil(function() return reads==2 end,8)
assert(stats()["/api/v1/auth/refresh"]==before+1,"concurrent 401s triggered redundant refreshes")
print("PASS concurrent unexpected 401s refresh once; later responses reuse the new token")

local alpha_partition=app.session:partition()
local late_done=false
app:request("listWeb",{{query="slow"}},function(value,failure)
    assert(not value and failure and failure.code=="CANCELLED","late old-account result escaped guard")
    late_done=true
end)
login_done=false
app:login("beta","synthetic-password",function(value,failure) assert(value,failure and failure.message); login_done=true end)
waitUntil(function() return login_done and late_done end,8)
assert(app.session:partition()~=alpha_partition)
local beta_partition=app.session:partition()
assert(app:logout())
assert(not app.session.state and app.session:partition()==beta_partition)
assert(not app.store:get("session"),"logout retained a session or backup")
print("PASS account generation rejects late results; logout clears session and keeps isolated offline partition")

local cancelled=false
local job=pool:submit(function() require("ffi/util").usleep(5000000); return "late" end,function(value,failure)
    assert(not value and failure.code=="CANCELLED"); cancelled=true
end)
pool:cancel(job)
waitUntil(function() return cancelled end,5)
assert(not next(pool.running),"cancelled child process was not reaped")
print("PASS native process cancellation and child collection")
