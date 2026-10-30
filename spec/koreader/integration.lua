require("setupkoenv")
local root=assert(os.getenv("NOVELIA_SOURCE_DIR"))
local evidence=assert(os.getenv("NOVELIA_EVIDENCE_DIR"))
package.path=root.."/?.lua;"..package.path
G_defaults=require("luadefaults"):open()
G_reader_settings=require("luasettings"):open(evidence.."/settings.reader.lua")
G_reader_settings:saveSetting("language","zh_CN")
G_reader_settings:saveSetting("extra_plugin_paths",{evidence.."/plugins"})
G_reader_settings:saveSetting("reader_font_face","Noto Serif CJK SC")
G_reader_settings:saveSetting("show_cbook_alt_toc",false)
require("gettext").changeLang("zh_CN")
local Device=require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")
local UIManager=require("ui/uimanager")
local Loader=require("pluginloader")
local found
for _,item in ipairs(Loader:loadPlugins()) do if item.name=="novelia" then found=item end end
assert(found,"PluginLoader did not load NoveliaReader")
local registered
local menu_tabs={}
local host_menu={activation_menu="swipe_tap",registerToMainMenu=function(_,instance) registered=instance end,
    _getTabIndexFromLocation=function() return 1 end,onShowMenu=function(_,tab) menu_tabs[#menu_tabs+1]=tab end}
local ok,plugin=Loader:createPluginInstance(found,{ui={menu=host_menu}})
assert(ok and registered==plugin,"Plugin did not register menu")
local Identity=require("novelia.domain.identity")
local web_ref=Identity.book("web","synthetic-book","kakuyomu")
local wenku_ref=Identity.book("wenku","synthetic-wenku")
local web={ref=web_ref,title="星空之下的书店 · 合成测试",label="kakuyomu",summary="一部用来验证电子墨水屏布局与原生阅读的合成小说。",
    tags={},attentions={},authors={},
    entries={{kind="heading",title="第一部"},{kind="chapter",id="one",title="第一章 开端"},{kind="chapter",id="two",title="第二章 旅途"}}}
local wenku={ref=wenku_ref,title="旅人的手记 · 合成文库",label="一般向",summary="合成文库元数据，不涉及真实正文。",
    entries={{kind="volume",id="合成 第一卷.epub",title="合成 第一卷.epub"}}}
-- Prime only this disposable profile. This suite tests native UI/reader; separate live probes test HTTP.
local cache=plugin.app:context().cache
local web_grid,wenku_grid={},{}
for i=1,9 do
    web_grid[i]={ref=Identity.book("web","grid-"..i,"kakuyomu"),title="星空之下的书店 · "..i,type="连载中",total=21,updated_at=os.time()-3600}
    wenku_grid[i]={ref=Identity.book("wenku","grid-"..i),title="旅人的手记 · "..i}
end
cache:put("home:web",{items=web_grid,page_index=0,page_count=1,has_more=false})
cache:put("home:wenku",{items=wenku_grid,page_index=0,page_count=1,has_more=false})
local cached=plugin.app.cached
local list_size
function plugin.app:cached(key,method,args,done,opts)
    if method=="listWeb" and key:match("^list:") then
        local query=args[1]
        list_size=list_size or query.page_size
        assert(query.page_size==list_size and key=="list:web:"..list_size..":"..query.page)
        local items={}
        if query.page==0 then for i=1,query.page_size do items[i]=web_grid[i] end else items={web} end
        done({items=items,page_index=query.page,page_count=2,has_more=query.page==0,fingerprint="page-"..query.page})
    else return cached(self,key,method,args,done,opts) end
end
cache:put("detail:"..web.ref.key,web)
cache:put(Identity.pack("comments",web.ref.key,"roots","10","1"),{items={},total=0,page_index=1,page_count=0,has_more=false})
plugin.app.preferences.preload=0
plugin:launch()
local completed=false
local function guard(fn)
    return function(...)
        local args={...}
        local success,err=xpcall(function() fn(unpack(args)) end,debug.traceback)
        if not success then io.stderr:write(tostring(err).."\n"); UIManager:quit(1) end
    end
end
local function shot(name) UIManager:forceRePaint(); Device.screen:shot(evidence.."/"..name..".png") end
local function textIn(widget,text)
    if widget.text==text then return widget end
    for _,child in ipairs(widget) do if type(child)=="table" then local match=textIn(child,text); if match then return match end end end
end
local function closeControl(view)
    local close=assert(textIn(view,"×"),"missing close control")
    local header=assert(view.layout[1])
    assert(close.action_key=="close" and close.enabled and header[#header]==close,"close is not the last header control")
    local r=assert(close.dimen)
    local K=require("novelia.ui.kit")
    assert(r.x+r.w==Device.screen:getWidth()-K.px(18) and r.y<K.px(52),"close is not at the top right")
    for _,widget in ipairs(header) do
        if widget~=close then
            local other=assert(widget.dimen)
            assert(other.y==r.y and other.x+other.w<=r.x,"header control overlaps or follows close")
        end
    end
    return close
end
local function cards()
    local items={}
    for _,row in ipairs(plugin.screens.view.layout) do for _,widget in ipairs(row) do
        if widget.book and widget.book.ref.kind=="web" then items[#items+1]=widget.book end
    end end
    return items
end
local function bounds()
    UIManager:forceRePaint()
    local view,state=plugin.screens.view,plugin.screens.state
    local root_page=state.kind=="home" or state.kind=="mine"
    assert((view.nav~=nil)==root_page and view.back==not root_page)
    assert(view.content_bottom>0 and view.content_bottom<=Device.screen:getHeight())
    assert((view.content_bottom<Device.screen:getHeight())==root_page)
    for _,row in ipairs(view.layout) do for _,widget in ipairs(row) do
        if row~=view.nav_buttons then
            local r=assert(widget.dimen)
            assert(r.x>=0 and r.y>=0 and r.x+r.w<=Device.screen:getWidth() and r.y+r.h<=view.content_bottom)
        end
    end end
end
UIManager:scheduleIn(0.2,guard(function()
    local view=plugin.screens.view
    assert(view.nav and #view.nav.items==2 and view.nav.items[1].text=="首页" and view.nav.items[2].text=="我的")
    assert(#view.visible_books==3 and #cards()==3)
    local more
    for _,row in ipairs(view.layout) do for _,widget in ipairs(row) do if widget.action_key=="more:web" then more=widget end end end
    local label=assert(more)[1][1][1]
    local draw=label.paintTo
    function label:paintTo(bb,x,y) self.draw_x=x; return draw(self,bb,x,y) end
    UIManager:setDirty(view,"ui")
    shot("home"); bounds()
    assert(label.draw_x+label:getSize().w==Device.screen:getWidth()-require("novelia.ui.kit").px(18))
    closeControl(view)
    local Event,Geom=require("ui/event"),require("ui/geometry")
    local function gesture(ges,x,y,direction)
        UIManager:forceRePaint()
        UIManager:handleInputEvent(Event:new("Gesture",{ges=ges,direction=direction,pos=Geom:new{x=x,y=y}}))
    end
    local function closeAndRelaunch(kind)
        local screens=plugin.screens
        assert(screens.state.kind==kind)
        local state=screens.state
        -- Keep a return stack so a single back action cannot pass as exit.
        screens:settings(); screens:show(state,true)
        assert(#screens.stack>0,"close fixture needs a nonempty return stack")
        bounds()
        local closing=screens.view
        local r=closeControl(closing).dimen
        local menu_count=#menu_tabs
        gesture("tap",r.x+r.w/2,r.y+r.h/2)
        assert(screens.view==nil and screens.state==nil and #screens.stack==0,kind.." close left views or history open")
        for _,window in ipairs(UIManager._window_stack) do
            assert(window.widget.name~="novelia_board","close left a NoveliaReader window open")
        end
        assert(#menu_tabs==menu_count,"close tap was forwarded to the KOReader menu")
        plugin:launch()
        assert(screens.view and screens.view~=closing and screens.state.kind=="home" and #screens.stack==0,
            "close prevented a clean relaunch")
        bounds()
    end
    local center,top=math.floor(Device.screen:getWidth()/2),math.floor(Device.screen:getHeight()/40)
    gesture("tap",center,top); assert(#menu_tabs==1,"top tap did not open the KOReader menu")
    gesture("swipe",center,top,"south"); assert(#menu_tabs==2,"top swipe did not open the KOReader menu")
    gesture("swipe",center,top,"west"); assert(#menu_tabs==2,"page swipe opened the KOReader menu")
    host_menu.activation_menu="swipe"; gesture("tap",center,top)
    assert(#menu_tabs==2,"tap ignored the swipe-only menu setting"); host_menu.activation_menu="swipe_tap"
    closeAndRelaunch("home")
    plugin.screens:list("web")
    assert(#cards()==list_size and #plugin.screens.view.visible_books==0)
    assert(textIn(plugin.screens.view,"Kakuyomu · 连载中 · 21 章 · 1 小时前更新"))
    shot("more-grid"); bounds()
    plugin.screens.view:onNextPage()
    assert(plugin.screens.state.server_page==1 and cards()[1].ref.key==web_ref.key)
    plugin.screens.view:onPrevPage()
    assert(plugin.screens.state.server_page==0 and #cards()==list_size)
    plugin.screens:back()
    assert(plugin.screens.state.kind=="home")
    plugin.screens:mine(); shot("mine"); bounds()
    assert(not textIn(plugin.screens.view,"×"),"mine has a close control")
    plugin.screens:settings(); shot("settings"); bounds()
    plugin.screens:back(); plugin.screens:home(); plugin.screens:detail(web); shot("detail"); bounds()
    plugin.screens:catalog(web); shot("catalog"); bounds()
    plugin.screens:back(); plugin.screens:back()
    plugin.screens:detail(web); gesture("tap",center,top); assert(#menu_tabs==3,"detail top tap did not open the menu")
    local back
    for _,row in ipairs(plugin.screens.view.layout) do for _,widget in ipairs(row) do if widget.text=="‹" then back=widget end end end
    gesture("tap",back.dimen.x+back.dimen.w/2,back.dimen.y+back.dimen.h/2)
    assert(plugin.screens.state.kind=="home" and #menu_tabs==3,"back arrow lost its tap to the menu zone")
    local items={}; plugin:addToMainMenu(items)
    assert(items.novelia.text_func()=="退出 NoveliaReader")
    items.novelia.callback(); assert(not plugin.screens.view and items.novelia.text_func()=="NoveliaReader","exit left views open")
    items.novelia.callback(); assert(plugin.screens.state.kind=="home","menu entry did not relaunch")
    local dialog=plugin.screens:input("密码显示验证",true,"synthetic-not-a-secret",function() end)
    assert(dialog.text_type=="password"); shot("password"); UIManager:close(dialog)
    -- Real two-process execution: the faster second job must finish first.
    local start=require("socket").gettime()
    local order={}
    plugin.app.pool:submit(function() require("ffi/util").usleep(700000); return "slow" end,guard(function(value,e)
        assert(not e and value=="slow"); order[#order+1]=value
        assert(order[1]=="fast" and #order==2,"search jobs did not finish independently")
        assert(require("socket").gettime()-start<1.3,"jobs appear serialized")
        print("PASS native concurrent jobs: fast source returned while slow source was pending")
    end))
    plugin.app.pool:submit(function() require("ffi/util").usleep(100000); return "fast" end,guard(function(value,e)
        assert(not e and value=="fast"); order[#order+1]=value
    end))
end))
local publication,saved_xpointer
UIManager:scheduleIn(1.7,guard(function()
    local Epub=require("novelia.infra.epub")
    local Files=require("novelia.infra.files")
    local Language=require("novelia.domain.language")
    local paragraphs={}
    for n=1,170 do paragraphs[#paragraphs+1]="<p>合成段落 "..n.."：这是 NoveliaReader 的原生阅读、字典、目录和断点恢复测试。正文完全合成，不来自线上小说。</p>" end
    local reading=plugin.app:context().reading
    local path=reading.root.."/staging/native.part"
    assert(Epub.build{path=path,title=web.title,book_id=web.ref.storage_key,revision="test",
        chapters={{chapter_key="one",title="第一章 开端",xhtml=table.concat(paragraphs)}}})
    local integrity,e=Files.validate(path,"test.epub")
    assert(integrity,e and e.message)
    publication=assert(reading:commit(web,web.entries[2],Language.profile(),{staging=path,integrity=integrity},{}))
    assert(require("novelia.koreader.reader_port").open(publication,{user_initiated=true}))
end))
UIManager:scheduleIn(3,guard(function()
    local reader=assert(require("apps/reader/readerui").instance)
    assert(reader.document:getPageCount()>3)
    assert(reader.novelia,"ReaderUI did not instantiate NoveliaReader")
    reader.rolling:onGotoPage(3)
    saved_xpointer=reader.document:getXPointer()
    shot("reader")
    reader:onClose()
    local progress=plugin.app:context().reading:progress(web.ref)
    assert(progress and progress.entry_id=="one" and progress.xpointer==saved_xpointer,"plugin did not persist actual reading position")
    require("novelia.koreader.reader_port").open(publication,{resume=true,user_initiated=true})
end))
UIManager:scheduleIn(4.4,guard(function()
    local reader=assert(require("apps/reader/readerui").instance)
    assert(reader.document:getXPointer()==saved_xpointer,"native same-file XPointer was not restored")
    shot("reader-restored"); reader:onClose()
    completed=true
    print("PASS native PluginLoader, two tabs, five views, hidden password, EPUB integrity, ReaderUI, TOC and exact local reopen")
    UIManager:quit(0)
end))
UIManager:run()
assert(completed,"native integration did not complete")
