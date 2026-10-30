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
local Event=require("ui/event")
local Geom=require("ui/geometry")
local App=require("novelia.services.application")
local Models=require("novelia.adapters.novelia.models")
local Identity=require("novelia.domain.identity")
local app=App.new{root=evidence.."/app"}
local screens=require("novelia.ui.screens").new{app=app}
local K=require("novelia.ui.kit")
local book=Models.web({providerId="kakuyomu",novelId="detail",titleZh="因为爱读书，所以开了一间书店，结果发现大家都喜欢阅读",
    titleJp="本が好きだから小さな本屋を始めたら、みんな読書好きだった",authors={{name="恒例行事"},{name="另一作者"}},
    type="连载中",totalCharacters=1388000,visited=63000,points=7800,attentions={"性描写","暴力描写","残酷描写"},
    keywords={"勘違い","曇らせ","ヤンデレ","激重感情","ハーレム","シリアス"},
    introductionZh=string.rep("这是合成的中文简介，用于验证长文本预览与完整简介。\n\n",12).."中文简介末尾",
    introductionJp=string.rep("これは合成された日本語の紹介です。\n\n",8).."日本語紹介の末尾",
    toc={{titleJp="第一部"},{chapterId="one",titleJp="第一章",createAt=os.time()-19*3600}}})
local wenku=Models.wenku({id="wenku",title=string.rep("文庫の原題",8),titleZh=string.rep("文库中文标题",10),
    authors={"文库作者"},keywords={"轻小说","ヤンデレ"},level="轻小说",introduction="文库简介",visited=63000,
    latestPublishAt=1709251200,volumeJp={{volumeId="第一卷.epub"},{volumeId="第二卷.epub"}}},Identity.book("wenku","wenku"))
local loading={ref=Identity.book("web","loading","syosetu"),title="等待详情",total=12}
local reading=app:context().reading
local progress,index=nil,{}
function reading:progress() return progress end
function reading:index() return index end
function reading:exists(pub) return pub.present==true and not pub.removed end
function app.covers:path() end
function app.covers:queue() end
function app:request(method,args,done)
    assert(method=="listWeb" or method=="listWenku")
    self.requested={method=method,options=args[1]}
    done({items={},page_index=0,page_count=0,has_more=false,fingerprint="empty"})
end
local pending,detail_pending={},{}
local delay,delay_detail=false,false
local comments_requested=0
function app:cached(key,method,args,done,opts)
    if method=="getWebDetail" or method=="getWenkuDetail" then
        local value=args[1].key==book.ref.key and book or args[1].key==wenku.ref.key and wenku or loading
        if delay_detail then detail_pending[#detail_pending+1]={done=done,force=opts.force}
        else done(value) end
    elseif method=="listComments" then
        comments_requested=comments_requested+1
        local query=args[2]
        assert(query.page_size==10 and opts.group=="comments")
        assert(key==Identity.pack("comments",args[1].key,tostring(query.root_id or "roots"),"10",tostring(query.page)))
        local total=query.root_id and 14 or 27
        local items={}
        for i=(query.page-1)*10+1,math.min(total,query.page*10) do
            items[#items+1]={id=i,content=string.rep("合成评论正文。",30).."第 "..query.page.." 页",
                authorUsername="合成读者 "..i,createdAt="2026-10-29T00:00:00Z",replyCount=14}
        end
        local data={items=items,total=total,page_index=query.page,page_count=math.ceil(total/10),has_more=query.page*10<total}
        if delay then pending[#pending+1]=function() done(data) end else done(data) end
    else error("unexpected detail fixture: "..method) end
end
local function paint() UIManager:forceRePaint() end
local function shot(name) paint(); Device.screen:shot(evidence.."/"..name..".png") end
local function control(key)
    for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do
        if widget.action_key==key or widget.text==key then return widget end
    end end
end
local function find(widget,text)
    if widget.text==text then return widget end
    for _,child in ipairs(widget) do
        if type(child)=="table" then local found=find(child,text); if found then return found end end
    end
end
local function tapWidget(widget)
    paint()
    local r=assert(widget.dimen)
    UIManager:handleInputEvent(Event:new("Gesture",{ges="tap",pos=Geom:new{x=r.x+r.w/2,y=r.y+r.h/2}}))
    paint()
end
local function tap(key)
    paint()
    local widget=assert(control(key),"missing detail control: "..key)
    local r=widget.dimen
    assert(r.x>=0 and r.y>=0 and r.x+r.w<=Device.screen:getWidth() and r.y+r.h<=screens.view.content_bottom,"control clipped: "..key)
    tapWidget(widget)
end
local function choose(text)
    local dialog=UIManager._window_stack[#UIManager._window_stack].widget
    assert(dialog.buttons,"expected native chooser")
    tapWidget(assert(find(dialog,text),"missing choice: "..text))
end
local function reveal(key)
    paint()
    local scroll=assert(screens.view.cropping_widget)
    local widget=assert(control(key))
    scroll:_scrollBy(0,widget.dimen.y-scroll.dimen.y)
    paint()
    local r=widget.dimen
    assert(r.y>=scroll.dimen.y and r.y+r.h<=scroll.dimen.y+scroll.dimen.h)
end
local function detailBounds()
    paint()
    local view=screens.view
    assert(not view.nav and not view.nav_buttons and not view.cropping_widget)
    assert(view.back and #view.actions==0 and view.content_bottom==Device.screen:getHeight())
    for _,row in ipairs(view.layout) do for _,widget in ipairs(row) do
        local r=widget.dimen
        assert(r.x>=0 and r.y>=0 and r.x+r.w<=Device.screen:getWidth() and r.y+r.h<=view.content_bottom)
    end end
    assert(view.stats_row:getSize().h==K.px(58))
    local read=assert(control("read"))
    assert(read:getSize().h==K.px(48) and read.text_font_size==18 and read.text_font_bold and read.avoid_text_truncation==false)
    for _,key in ipairs({"catalog","comments","downloaded","more"}) do
        assert(control(key):getSize().h==K.px(42))
        assert(control(key).dimen.y>read.dimen.y+read.dimen.h)
    end
    local summary=view.summary_widget
    assert(summary.dimen.y+summary:getSize().h<=view.content_bottom)
    assert(summary.line_height==0.3 and summary.height_overflow_show_ellipsis)
end
local complete=false
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize():copy()})
UIManager:scheduleIn(0.1,function()
    local ok,e=xpcall(function()
        screens:detail(book); detailBounds()
        local state=screens.state
        assert(comments_requested==0 and not screens.view.cover_widget and #screens.view.visible_books==0)
        assert(find(screens.view,book.title) and find(screens.view,book.original_title))
        for _,text in ipairs({"连载中","1","138.8万","19 小时前","状态","章节","字数","更新"}) do
            assert(find(screens.view.stats_row,text),"missing stat: "..text)
        end
        assert(find(screens.view,"Kakuyomu · 6.3 万浏览 · ★7.8k"))
        assert(control("read").text=="开始阅读" and control("read").enabled and control("catalog").enabled)
        assert(not control("downloaded").enabled and control("author") and control("tags"))
        assert(screens.view.summary_truncated and control("summary"))
        local selected
        screens.continueBook=function(_,value) selected=value end
        tap("read"); assert(selected==book)
        tap("downloaded"); assert(screens.state==state)
        shot("detail-web")
        tap("author"); choose("恒例行事")
        assert(app.requested.method=="listWeb" and app.requested.options.query=="恒例行事" and app.requested.options.level==1)
        tap("‹"); assert(screens.state==state)
        tap("tags"); choose("病娇")
        assert(app.requested.options.query=="ヤンデレ$")
        tap("‹"); detailBounds()
        tap("summary")
        local viewer=UIManager._window_stack[#UIManager._window_stack].widget
        assert(viewer.title==book.title and viewer.text==book.summary_zh.."\n\n"..book.summary_jp)
        viewer:onClose(); paint(); assert(screens.state==state)
        progress={entry_id="one"}; screens:refresh(state)
        assert(control("read").text=="继续阅读 · 第一章")
        progress={entry_id="missing"}; screens:refresh(state)
        assert(control("read").text=="继续阅读" and control("read").enabled)
        progress=nil
        index={missing={ref=book.ref,entry_id="one"},removed={ref=book.ref,entry_id="one",present=true,removed=true},
            other={ref=wenku.ref,entry_id="one",present=true}}
        screens:refresh(state); assert(not control("downloaded").enabled)
        index.valid={ref=book.ref,entry_id="one",entry_title="第一章",title=book.title,bytes=10,downloaded_at=1,present=true}
        screens:refresh(state); assert(control("downloaded").enabled)
        tap("downloaded"); assert(screens.state.kind=="downloads" and screens.state.book==book)
        tap("‹"); assert(screens.state==state)
        tap("catalog"); assert(screens.state.kind=="catalog" and screens.view.caption==book.title)
        tap("‹"); detailBounds()
        tap("more")
        local dialog=UIManager._window_stack[#UIManager._window_stack].widget
        assert(not find(dialog,"从网站位置打开")); choose("取消")
        app.session.state={uid="synthetic"}
        local website
        screens.websitePosition=function(_,value) website=value end
        tap("more"); choose("从网站位置打开"); assert(website==book)
        app.session.state=nil
        tap("comments")
        assert(screens.state.kind=="comments" and screens.view.title=="评论" and screens.view.caption==book.title)
        assert(not screens.view.nav and screens.state.comment_data.total==27 and #screens.state.comment_data.items==10 and comments_requested==1)
        local comments=screens.state
        shot("comments")
        tap("下一页 ›"); assert(comments.comment_page==2 and screens.view.cropping_widget:getScrolledOffset().y==0)
        reveal("comment:11")
        assert(control("comment:11").align=="left" and control("comment:11").text=="回复 14 ›")
        local offset=screens.view.cropping_widget:getScrolledOffset().y
        tap("comment:11")
        assert(screens.view.title=="回复" and screens.state.root_id==11 and find(screens.view,comments.comment_data.items[1].content))
        assert(find(screens.view,"全部回复 · 14") and #screens.state.comment_data.items==10)
        assert(find(screens.view,"1 / 2"))
        shot("replies")
        tap("下一页 ›"); assert(screens.state.comment_page==2)
        tap("‹")
        assert(screens.state==comments and comments.comment_page==2 and screens.view.cropping_widget:getScrolledOffset().y==offset)
        delay=true
        screens:loadComments(comments,1); screens:loadComments(comments,3)
        pending[2](); pending[1]()
        assert(comments.comment_page==3,"late comment page replaced newer page")
        delay=false; tap("‹"); assert(screens.state==state)
        local before=comments_requested
        delay_detail=true; tap("more"); choose("刷新详情")
        assert(detail_pending[#detail_pending].force and comments_requested==before and state.loading)
        detail_pending[#detail_pending].done(nil,{code="TIMEOUT",message="请求超时"})
        assert(screens.view.caption=="请求超时，显示本机缓存" and control("read").text=="开始阅读" and control("read").enabled)
        detailBounds()
        screens:detail(loading); detailBounds()
        local waiting=screens.state
        assert(control("read").text=="正在加载…" and not control("read").enabled and not control("catalog").enabled)
        local count=#detail_pending
        tap("read"); tap("catalog"); assert(#detail_pending==count and screens.state==waiting)
        detail_pending[count].done(nil,{code="TIMEOUT",message="请求超时"})
        assert(control("read").text=="加载失败，点此重试" and control("read").enabled)
        tap("read")
        assert(detail_pending[#detail_pending].force and not control("read").enabled and not screens.view.caption)
        detail_pending[#detail_pending].done({ref=loading.ref,title=loading.title,entries={}})
        assert(not control("read").enabled and not control("catalog").enabled)
        screens:loadDetail(waiting,true); screens:loadDetail(waiting,true)
        local latest=#detail_pending
        detail_pending[latest].done({ref=loading.ref,title="新详情",entries={{id="new",title="新章节"}}})
        detail_pending[latest-1].done(nil,{code="TIMEOUT",message="旧请求"})
        assert(waiting.book.title=="新详情" and not waiting.error and control("read").enabled)
        delay_detail=false
        screens:detail(wenku); detailBounds(); shot("detail-wenku")
        local view=screens.view
        assert(view.cover_widget and #view.visible_books==1 and view.visible_books[1]==wenku)
        local cover=view.cover_widget:getSize()
        assert(cover.w==math.floor(math.min(K.px(150),(Device.screen:getWidth()-K.px(36))*0.32)))
        local draw=view.cover_widget.paintTo
        function view.cover_widget:paintTo(bb,x,y) self.draw_x=x; return draw(self,bb,x,y) end
        UIManager:setDirty(view,"ui"); paint()
        assert(cover.h==math.floor(cover.w*1.45) and view.title_widget.dimen.x>=view.cover_widget.draw_x+cover.w+K.px(18))
        assert(find(view.stats_row,"2") and find(view.stats_row,"6.3 万") and find(view.stats_row,os.date("%Y-%m-%d",wenku.updated_at)))
        assert(not control("summary") and control("catalog").text=="卷目录")
        progress={entry_id="第一卷.epub"}; screens:refresh(screens.state)
        assert(control("read").text=="继续阅读 · 第一卷" and wenku.entries[1].title=="第一卷.epub")
        progress=nil
        tap("author")
        assert(app.requested.method=="listWenku" and app.requested.options.query=="文库作者")
        tap("‹"); tap("tags"); choose("病娇")
        assert(app.requested.method=="listWenku" and app.requested.options.query=="ヤンデレ$")
        tap("‹")
        local unknown={ref=wenku.ref,title="待加载文库"}
        screens:show({kind="detail",title="作品详情",book=unknown,loading=true},true); detailBounds()
        assert(find(screens.view.stats_row,"—") and not find(screens.view.stats_row,"0"))
        screens.view:close()
        complete=true
        print("PASS native detail: bounded hero/stats, read states, author/tag search, summary viewer, downloads, paged comments/replies, stale responses and wenku cover")
        UIManager:quit(0)
    end,debug.traceback)
    if not ok then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
end)
UIManager:run()
assert(complete,"detail regression did not finish")
