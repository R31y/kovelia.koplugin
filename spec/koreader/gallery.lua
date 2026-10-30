-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root=assert(os.getenv("NOVELIA_SOURCE_DIR"))
local evidence=assert(os.getenv("NOVELIA_EVIDENCE_DIR"))
package.path=root.."/?.lua;"..package.path
G_defaults=require("luadefaults"):open()
G_reader_settings=require("luasettings"):open(evidence.."/settings.reader.lua")
local Device=require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")
local UIManager=require("ui/uimanager")
local App=require("novelia.services.application")
local Models=require("novelia.adapters.novelia.models")
local Identity=require("novelia.domain.identity")
local app=App.new{root=evidence.."/app"}
local screens=require("novelia.ui.screens").new{app=app}
local web=Models.web({providerId="kakuyomu",novelId="gallery-web",
    titleZh="星空之下的书店：从一封迟到的信开始",titleJp="星空の下の本屋と、届かなかった手紙",
    authors={{name="青空栞"},{name="月见灯"}},type="连载中",totalCharacters=1388000,visited=63000,points=7800,
    attentions={"暴力描写"},keywords={"ヤンデレ","ハーレム","シリアス","冒険"},
    introductionZh=string.rep("在城市即将入睡的时刻，一间只在夜晚营业的书店亮起了灯。旅人带着未读完的故事，推开了那扇门。\n\n",10),
    introductionJp="夜だけ開く小さな本屋。届かなかった手紙から、新しい物語が始まります。",toc={}})
web.entries[1]={title="第一部 · 夜间书店"}
for i=1,48 do web.entries[#web.entries+1]={id=tostring(i),title="第 "..i.." 章 · "..({"未寄出的信","旅人的手记","雨后的图书馆"})[(i-1)%3+1]} end
web.updated_at=os.time()-19*3600
local wenku=Models.wenku({id="gallery-wenku",title="旅人の手帳と、雨の日の図書館",titleZh="旅人的手记与雨天的图书馆",
    authors={"雨宫灯","白川栞"},level="轻小说",keywords={"旅行","成长","日常"},visited=63000,latestPublishAt=1709251200,
    introduction=string.rep("少女沿着旧地图上的铁路，寻找曾经约定相见的图书馆。每到一个车站，她就写下一页手记。\n\n",10),
    volumeJp={{volumeId="第一卷.epub"},{volumeId="第二卷.epub"},{volumeId="第三卷.epub"},
        {volumeId="第四卷.epub"},{volumeId="第五卷.epub"}}})
local loading={ref=Identity.book("web","gallery-loading","syosetu"),title="等待春天的书店",
    original_title="春を待つ本屋",authors={"白川栞"},summary="正在获取作品详情。"}
local Util=require("novelia.domain.util")
local context=app:context()
function app:context() return context end
local reading=context.reading
local books,by_key={web={},wenku={}},{[web.ref.key]=web,[wenku.ref.key]=wenku}
local history,index={},{}
for _,kind in ipairs({"web","wenku"}) do
    for i=1,30 do
        local book=Util.copy(kind=="web" and web or wenku)
        book.ref=Identity.book(kind,"gallery-"..i,kind=="web" and "kakuyomu" or nil)
        book.title=({"星空之下的书店","旅人的手记","雨后的图书馆"})[(i-1)%3+1].." · "..i
        book.last_read_at=os.time()-i*3600
        books[kind][i]=book; by_key[book.ref.key]=book
        if i<=9 then
            history[book.ref.storage_key]={book_ref=book.ref,title=book.title,updated_at=os.time()-i*3600}
            for n=1,3 do
                local entry=book.entries[n+1]
                index[#index+1]={ref=book.ref,title=book.title,entry_id=entry.id,entry_title=entry.title,
                    bytes=kind=="web" and 24000 or 1400000,downloaded_at=i}
            end
        end
    end
end
index[#index+1]={ref=web.ref,title=web.title,entry_id="2",entry_title=web.entries[3].title,bytes=24000,downloaded_at=1}
index[#index+1]={ref=wenku.ref,title=wenku.title,entry_id="第三卷.epub",entry_title="第三卷.epub",bytes=1400000,downloaded_at=1}
assert(reading.store:put("history/index",history))
assert(require("novelia.services.search").remember(context.store,"书店"))
assert(require("novelia.services.search").remember(context.store,"旅人"))
function reading:progress(ref)
    if by_key[ref.key] then return {entry_id=ref.kind=="web" and "3" or "第三卷.epub"} end
end
function reading:book(ref) return by_key[ref.key] end
function reading:index() return index end
function reading:exists() return true end
function app.covers:path(book) return book.ref.kind=="wenku" and os.getenv("NOVELIA_GALLERY_COVER") or nil end
function app.covers:queue() end
local function page(kind,opts)
    local items={}
    for i=opts.page*opts.page_size+1,math.min(#books[kind],(opts.page+1)*opts.page_size) do items[#items+1]=books[kind][i] end
    local count=math.ceil(#books[kind]/opts.page_size)
    return {items=items,page_index=opts.page,page_count=count,has_more=opts.page+1<count,fingerprint=kind..opts.page}
end
function app:request(method,args,done)
    assert(method=="listWeb" or method=="listWenku","gallery must not request network")
    done(page(method=="listWeb" and "web" or "wenku",args[1]))
end
function app:cached(_,method,args,done)
    if method=="getWebDetail" then
        if args[1].key~=loading.ref.key then done(by_key[args[1].key]) end
    elseif method=="getWenkuDetail" then done(by_key[args[1].key])
    elseif method=="listWeb" or method=="listWenku" then self:request(method,args,done)
    elseif method=="listFavoriteFolders" then done({web={{id="web",title="默认收藏夹"}},wenku={{id="wenku",title="文库收藏夹"}}})
    elseif method=="listWebFavorites" or method=="listWenkuFavorites" then done(page(method=="listWebFavorites" and "web" or "wenku",args[2]))
    elseif method=="listWebHistory" then done(page("web",args[1]))
    elseif method=="listComments" then
        local opts=args[2]
        local items={}
        for i=1,opts.page_size do
            items[i]={id=(opts.page-1)*opts.page_size+i,authorUsername=({"书页间的风","夜行读者","月光书签"})[(i-1)%3+1],
                createdAt="2026-10-29T00:00:00Z",replyCount=14,
                content=string.rep(opts.root_id and "这一段和前面的伏笔呼应了，期待下一章。" or "很喜欢书店和旅人的故事，尤其是那封迟到的信。",(i-1)%3+1)}
        end
        done({items=items,total=opts.root_id and 14 or 27,page_index=opts.page,
            page_count=opts.root_id and 2 or 3,has_more=opts.page==1})
    else error("unexpected gallery request: "..method) end
end
local function shot(name)
    UIManager:forceRePaint()
    local root_page=screens.state.kind=="home" or screens.state.kind=="mine"
    assert((screens.view.nav~=nil)==root_page)
    assert(screens.view.content_bottom<=Device.screen:getHeight())
    Device.screen:shot(evidence.."/"..name..".png")
end
local complete=false
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize():copy()})
UIManager:scheduleIn(0.1,function()
    local ok,e=xpcall(function()
        screens:home(); shot("home")
        screens:list("web"); shot("list-web")
        screens:list("wenku"); shot("list-wenku")
        screens:searchInput(); shot("search-form-web")
        screens.state.scope="wenku"; screens:searchField(screens.state); screens:refresh(screens.state); shot("search-form-wenku")
        screens:search("书店"); shot("results-web")
        screens.state.search:setScope("wenku"); shot("results-wenku")
        screens:detail(web); shot("detail-web")
        screens:detail(wenku); shot("detail-wenku")
        screens:detail(loading); shot("detail-loading")
        screens:catalog(web); shot("catalog")
        screens:comments(web); shot("comments")
        screens:comments(web,screens.state.comment_data.items[1]); shot("replies")
        screens:mine(); shot("mine-guest")
        app.session.state={uid="gallery",username="合成读者"}
        screens:mine("favorites"); shot("mine-favorites-web")
        screens.state.source="wenku"; screens:refresh(screens.state); screens:selectFirstFolder(screens.state); shot("mine-favorites-wenku")
        screens:mine("history"); shot("mine-history")
        screens:mine("downloads"); shot("mine-downloads")
        screens:settings(); shot("settings")
        screens:readingSettings(); shot("reading-settings")
        screens:downloads(wenku); shot("downloads-book")
        screens:manageDownloads(wenku); shot("manage-downloads")
        complete=true
        print("PASS gallery: all 22 redesign pages, synthetic data only")
        UIManager:quit(0)
    end,debug.traceback)
    if not ok then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
end)
UIManager:run()
assert(complete,"gallery did not finish")
