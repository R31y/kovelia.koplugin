-- Native input submission, source filters and persistent history; no network.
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
local Identity=require("novelia.domain.identity")
local Search=require("novelia.services.search")
local Store=require("novelia.infra.store")
local store=Store.new{root=evidence.."/history",sync=false}
local requests={}
local app={covers={queue=function() end,unwatch=function() end,path=function() end},pool={cancelGroup=function() end}}
function app:context() return {store=store} end
function app:request(method,args,done) requests[#requests+1]={method=method,opts=args[1],done=done} end
local screens=require("novelia.ui.screens").new{app=app}
local function paint() UIManager:forceRePaint() end
local function control(key)
    for _,row in ipairs(screens.view.layout) do
        for _,widget in ipairs(row) do if widget.action_key==key or widget.text==key then return widget end end
    end
end
local function visible(widget)
    assert(not screens.view.nav and screens.view.content_bottom==Device.screen:getHeight())
    local r=assert(widget.dimen)
    assert(r.x>=0 and r.y>=0 and r.x+r.w<=Device.screen:getWidth()
        and r.y+r.h<=screens.view.content_bottom,"control outside content: "..tostring(widget.action_key or widget.text))
end
local function tapWidget(widget)
    paint()
    local r=assert(widget.dimen)
    UIManager:handleInputEvent(Event:new("Gesture",{ges="tap",pos=Geom:new{x=r.x+r.w/2,y=r.y+r.h/2}}))
    paint()
end
local function tap(key)
    paint()
    local widget=assert(control(key),"missing control: "..key); visible(widget); tapWidget(widget)
end
local function shot(name)
    paint()
    Device.screen:shot(evidence.."/"..name..".png")
end
local function form()
    paint()
    assert(screens.state.scope=="web" or screens.state.scope=="wenku")
    assert(not control("scope:all") and not control("返回") and control("submit-search")
        and screens.view.title=="" and not screens.view.caption and screens.view.header_field.key=="query")
    assert(control("query").dimen.y<control("scope:web").dimen.y)
    assert(control("submit-search").enabled==(screens.state.scope~="web" or screens.state.filters.web.providers~=""))
    for _,row in ipairs(screens.view.layout) do
        for _,widget in ipairs(row) do
            if widget.action_key and not widget.action_key:find("history:",1,true) then visible(widget) end
        end
    end
end
local function find(widget,text)
    if widget.text==text and widget.callback then return widget end
    for _,child in ipairs(widget) do
        if type(child)=="table" then local found=find(child,text); if found then return found end end
    end
end
local function input(value,cancel,disabled)
    tap("query")
    local dialog=UIManager._window_stack[#UIManager._window_stack].widget
    assert(dialog.getInputText and dialog.input_hint=="搜索")
    dialog:setInputText(value); paint()
    if disabled then
        local submit=assert(find(dialog,"搜索"))
        assert(not submit.enabled)
        tapWidget(submit)
        assert(UIManager._window_stack[#UIManager._window_stack].widget==dialog)
    end
    tapWidget(assert(find(dialog,cancel and "取消" or "搜索")))
    for _,window in ipairs(UIManager._window_stack) do
        assert(window.widget~=dialog,"submitted input/keyboard remained on screen")
    end
end
local function reply(index,kind,page)
    local items={}
    for i=1,requests[index].opts.page_size do items[i]={ref=Identity.book(kind,kind..page.."-"..i,kind=="web" and "hameln" or nil),
        title=i==1 and "这是一个很长的合成标题，用来验证书名不会覆盖下一行" or "合成作品 "..i} end
    requests[index].done({items=items,page_index=page,page_count=3,has_more=page<2,fingerprint=kind..page})
    paint()
    local count=0
    for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do
        if widget.book then count=count+1; visible(widget) end
    end end
    assert(count==requests[index].opts.page_size,"server page does not fit one screen")
    assert(#screens.view.visible_books==(kind=="wenku" and count or 0))
end
local function textIn(widget,text)
    if widget.text==text then return widget end
    for _,child in ipairs(widget) do if type(child)=="table" then local found=textIn(child,text); if found then return found end end end
end
local function valueChip(field,text,active)
    local chip=assert(control("result-filter:"..field))
    assert(textIn(chip,text.." ▾") and chip.active==active)
    local K=require("novelia.ui.kit")
    assert(textIn(chip,text.." ▾").fgcolor==(active and K.WHITE or K.BLACK))
end
local complete=false
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize():copy()})
UIManager:scheduleIn(0.1,function()
    local ok,e=xpcall(function()
        assert(Search.remember(store,"要删除的记录")); assert(Search.remember(store,"历史关键词"))
        screens:show({kind="home",title="首页",tab="novels",groups={}})
        screens:searchInput(); form(); shot("web-search-history")
        assert(screens.state.scope=="web" and #requests==0)
        tap("delete-history:要删除的记录")
        assert(#requests==0 and #Search.recent(store)==1 and not control("history:要删除的记录"))
        screens:back(); screens:searchInput()
        assert(not control("history:要删除的记录"),"deleted history reappeared after reopening")
        input("取消的输入",true); assert(screens.state.kind=="search_form" and #requests==0)
        for _,id in ipairs({"kakuyomu","syosetu","novelup","hameln","pixiv","alphapolis"}) do tap("provider:"..id) end
        input("未选来源",true,true); assert(#requests==0)
        tap("scope:wenku"); form()
        tap("filter:wenku:level:6"); shot("wenku-search-history")
        tap("scope:web"); tap("provider:hameln"); tap("provider:pixiv")
        tap("filter:web:type:2"); tap("filter:web:level:2"); tap("filter:web:translate:2"); tap("filter:web:sort:0")
        form(); input(" 作者 / 日本語 ")
        assert(screens.state.kind=="search" and #requests==1 and requests[1].method=="listWeb")
        local result=screens.state
        assert(result.query=="作者 / 日本語" and #screens.stack==1,"search left an intermediate form in the navigation stack")
        local opts=requests[1].opts
        assert(opts.providers=="hameln,pixiv" and opts.type==2 and opts.level==2 and opts.translate==2 and opts.sort==0)
        assert(opts.query=="作者 / 日本語" and opts.page_size==result.search.page_size.web)
        assert(Search.recent(store)[1]=="作者 / 日本語")
        reply(1,"web",0)
        assert(#screens.view.visible_books==0 and not control("返回") and not control("全部") and not control("search"))
        for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do if widget.book then visible(widget) end end end
        valueChip("providers","2 个来源",true); valueChip("type","已完结",true)
        valueChip("level","R18",true); valueChip("translate","Sakura",true); valueChip("sort","按更新",true)
        assert(not textIn(screens.view,"2 个来源 · 已完结 · R18 · Sakura · 更新"))
        shot("web-search-results")
        tap("下一页 ›"); assert(#requests==2 and requests[2].opts.page==1 and requests[2].opts.providers==opts.providers)
        reply(2,"web",1)
        tap("search-filters"); tap("filter:web:type:1"); form(); tap("‹")
        assert(screens.state==result and result.search.web.page_index==1 and result.search.filters.web.type==2)
        tap("文库小说")
        assert(#requests==3 and requests[3].method=="listWenku" and requests[3].opts.level==6 and requests[3].opts.page_size==9)
        reply(3,"wenku",0); tap("网络小说")
        assert(#requests==3 and result.search.web.page_index==1)
        UIManager:handleInputEvent(Event:new("PrevPage")); paint()
        assert(result.search.web.page_index==0 and #requests==3)
        tap("search-filters"); tap("scope:wenku"); screens.state.query=""; tap("submit-search")
        assert(screens.state==result and #requests==4 and requests[4].opts.query=="" and screens.view.caption=="按条件浏览")
        assert(#Search.recent(store)==2,"blank search was saved")
        reply(4,"wenku",0); valueChip("level","R18女性向",true)
        tap("search-filters"); form(); tap("history:历史关键词")
        assert(screens.state==result and #requests==5 and requests[5].opts.query=="历史关键词")
        reply(5,"wenku",0)
        tap("search-filters"); tap("delete-history:历史关键词"); tap("delete-history:作者 / 日本語")
        assert(#Search.recent(Store.new{root=evidence.."/history",sync=false})==0 and #requests==5)
        shot("empty-search-history")
        screens:back()
        tap("网络小说")
        assert(#requests==6); reply(6,"web",0)
        local function chooseResult(field,text)
            tap("result-filter:"..field)
            local dialog=UIManager._window_stack[#UIManager._window_stack].widget
            tapWidget(assert(find(dialog,text)))
            assert(screens.state==result and screens.state.kind=="search")
        end
        chooseResult("type","连载中"); assert(#requests==7 and requests[7].opts.type==1); reply(7,"web",0)
        chooseResult("level","一般向"); assert(#requests==8 and requests[8].opts.level==1); reply(8,"web",0); valueChip("level","一般向",false)
        chooseResult("translate","GPT"); assert(#requests==9 and requests[9].opts.translate==1); reply(9,"web",0)
        chooseResult("sort","点击"); assert(#requests==10 and requests[10].opts.sort==1); reply(10,"web",0)
        tap("result-filter:providers")
        local dialog=UIManager._window_stack[#UIManager._window_stack].widget
        local hameln=dialog:getButtonById("hameln")
        local draw=hameln.label_widget.paintTo
        function hameln.label_widget:paintTo(bb,x,y)
            self.draw_x=x; self.draw_y=y
            return draw(self,bb,x,y)
        end
        UIManager:setDirty(dialog,"ui")
        paint(); shot("source-checkboxes")
        local x,y,w=hameln.label_widget.draw_x,hameln.label_widget.draw_y,hameln.dimen.w
        local font=hameln.label_widget.face.orig_size
        tapWidget(hameln)
        assert(x and hameln.label_widget.draw_x==x and hameln.label_widget.draw_y==y and hameln.dimen.w==w
            and hameln.label_widget.face.orig_size==font,"unchecking source moved or resized the label")
        tapWidget(hameln)
        assert(hameln.label_widget.draw_x==x and hameln.dimen.w==w,"rechecking source moved the label")
        tapWidget(dialog:getButtonById("hameln")); tapWidget(dialog:getButtonById("pixiv"))
        assert(not dialog:getButtonById("apply").enabled and #requests==10)
        tapWidget(dialog:getButtonById("kakuyomu")); tapWidget(dialog:getButtonById("apply"))
        assert(#requests==11 and requests[11].opts.providers=="kakuyomu"); reply(11,"web",0); valueChip("providers","Kakuyomu",true)
        tap("下一页 ›")
        assert(#requests==12 and requests[12].opts.page==1 and requests[12].opts.providers=="kakuyomu"
            and requests[12].opts.type==1 and requests[12].opts.level==1 and requests[12].opts.translate==1 and requests[12].opts.sort==1)
        reply(12,"web",1); shot("result-filters-grid")
        screens:back(); screens:searchInput(); form()
        assert(screens.state.scope=="web","new search did not default to web novels")
        tap("scope:wenku"); screens.state.query=""; input("")
        assert(requests[#requests].opts.query=="" and screens.view.caption=="按条件浏览")
        local before=#requests
        screens:search("",{scope="wenku",filters={web=Search.defaults.web,wenku={level=0}}})
        assert(#requests==before+1 and requests[#requests].method=="listWenku")
        tap("网络小说")
        assert(#requests==before+2 and requests[#requests].method=="listWeb"
            and requests[#requests].opts.page_size==screens.state.search.page_size.web,"wenku-first search could not switch to web")
        screens.view:close(); complete=true
        print("PASS native search: input submit/close, web default, two scopes, form/result filters, sized cards/grids and value chips, pagination/back, history replay/delete/persistence and empty history")
        UIManager:quit(0)
    end,debug.traceback)
    if not ok then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
end)
UIManager:run()
assert(complete,"search regression did not finish")
