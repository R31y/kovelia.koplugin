-- Native shelves: real taps, account placement, paging, restoration and stale replies.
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
local Identity=require("novelia.domain.identity")
local app=App.new{root=evidence.."/app"}
local screens=require("novelia.ui.screens").new{app=app}
local books={}
local titles={"星空之下的书店","旅人的手记","雨后的图书馆","异世界的慢生活","写给明天的信","月光与咖啡"}
for i=1,17 do
    books[i]={ref=Identity.book("web","shelf-"..i,"kakuyomu"),title=titles[(i-1)%#titles+1].." · "..i,
        summary="用于书架界面验证的合成内容。",last_read_at=os.time()-7200,entries={{id="one",title="第一章"}}}
end
local wenkus={}
for i=1,12 do wenkus[i]={ref=Identity.book("wenku","shelf-"..i),title="文库作品 "..i,entries={{id="第一卷.epub",title="第一卷.epub"}}} end
local pending,requests={},{}
local wenku_size
local delay=false
function app:cached(key,method,args,done,opts)
    if method=="listComments" then done({items={},total=0,page_index=1,page_count=0,has_more=false})
    elseif method=="listFavoriteFolders" then done({web={{id="main",title="默认收藏夹"}},wenku=app.session.state.uid=="alpha" and {{id="wenku",title="文库收藏夹"}} or {}})
    elseif method=="listWebFavorites" then
        local page,size=args[2].page,args[2].page_size
        requests[#requests+1]={page=page,size=size,force=opts.force}
        assert(key==Identity.pack("favorites","web",args[1],tostring(size),tostring(page)))
        local count=math.ceil(#books/size)
        local value={items={},page_index=page,page_count=count,has_more=page+1<count,fingerprint="shelf-page-"..page}
        for i=page*size+1,math.min(#books,(page+1)*size) do value.items[#value.items+1]=books[i] end
        if delay then pending[#pending+1]=function() done(value) end else done(value) end
    elseif method=="listWenkuFavorites" then
        local query=args[2]
        wenku_size=query.page_size
        assert(key==Identity.pack("favorites","wenku",args[1],tostring(wenku_size),tostring(query.page)))
        local items={}
        for i=query.page*wenku_size+1,math.min(#wenkus,(query.page+1)*wenku_size) do items[#items+1]=wenkus[i] end
        done({items=items,page_index=query.page,page_count=math.ceil(#wenkus/wenku_size),
            has_more=(query.page+1)*wenku_size<#wenkus,fingerprint="wenku-"..query.page})
    elseif method=="getWenkuDetail" then
        for _,book in ipairs(wenkus) do if book.ref.key==args[1].key then done(book); return end end
    elseif method=="listWebHistory" then
        done({items={books[2]},page_index=0,page_count=1,has_more=false,fingerprint="website-history"})
    elseif method=="getWebDetail" then
        for _,book in ipairs(books) do if book.ref.key==args[1].key then done(book); return end end
    else error("unexpected fixture request: "..method) end
end
local function paint() UIManager:forceRePaint() end
local function shot(name) paint(); Device.screen:shot(evidence.."/"..name..".png") end
local function control(key)
    for _,row in ipairs(screens.view.layout) do
        for _,widget in ipairs(row) do
            if widget.action_key==key or widget.text==key then return widget end
        end
    end
end
local function textIn(widget,text)
    if widget.text==text then return widget end
    for _,child in ipairs(widget) do if type(child)=="table" then local found=textIn(child,text); if found then return found end end end
end
local function shownBooks()
    local result={}
    for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do if widget.book then result[#result+1]=widget.book end end end
    return result
end
local function bounds()
    paint()
    assert(not control("close"),"mine or subpage has a close control")
    local bottom=screens.view.content_bottom
    for _,row in ipairs(screens.view.layout) do
        for _,widget in ipairs(row) do
            local r=assert(widget.dimen)
            if row~=screens.view.nav_buttons then
                assert(r.x>=0 and r.y>=0 and r.x+r.w<=Device.screen:getWidth() and r.y+r.h<=bottom,
                    "control outside content: "..tostring(widget.action_key or widget.text))
            end
        end
    end
end
local function tap(key,gesture)
    paint()
    local widget=assert(control(key),"missing control: "..key)
    local r=widget.dimen
    UIManager:handleInputEvent(Event:new("Gesture",{ges=gesture or "tap",pos=Geom:new{x=r.x+r.w/2,y=r.y+r.h/2}}))
    bounds()
end
local function seedReading()
    local reading=app:context().reading
    local history,index={},{}
    for i,book in ipairs(books) do
        assert(reading.store:put("books/"..book.ref.storage_key,book))
        assert(reading.store:put("progress/"..book.ref.storage_key,{entry_id="one"}))
        history[book.ref.storage_key]={book_ref=book.ref,title=book.title,updated_at=os.time()-i}
        index[tostring(i)]={ref=book.ref,title=book.title,entry_title="第一章",entry_id="one",bytes=1024,downloaded_at=i}
    end
    assert(reading.store:put("history/index",history))
    -- Synthetic index is deliberately confined to this disposable UI profile.
    reading.index=function() return index end
    reading.exists=function() return true end
end
local complete=false
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize():copy()})
UIManager:scheduleIn(0.1,function()
    local ok,e=xpcall(function()
        screens:mine(); bounds()
        assert(screens.state.shelf=="favorites" and control("settings") and not control("close") and control("login") and not control("refresh"))
        tap("login")
        local login=UIManager._window_stack[#UIManager._window_stack].widget
        assert(login.getFields and #login.input_fields==2 and login.input_fields[2].text_type=="password")
        login.buttons[1][2].callback()
        assert(UIManager._window_stack[#UIManager._window_stack].widget==login)
        login.buttons[1][1].callback()
        shot("mine-guest")
        tap("shelf:history"); assert(screens.state.history_source=="local")
        tap("history:website"); assert(screens.state.collection=="website_history")
        tap("history:local"); assert(not screens.state.collection)
        tap("shelf:downloads"); tap("settings")
        assert(screens.state.kind=="settings" and control("account"))
        tap("阅读语言与译源"); assert(screens.state.kind=="reading_settings")
        tap("cancel"); assert(screens.state.kind=="settings")
        tap("account")
        local dialog=UIManager._window_stack[#UIManager._window_stack].widget
        assert(dialog.getFields and #dialog.input_fields==2 and dialog.input_fields[2].text_type=="password")
        UIManager:close(dialog)
        screens:back()
        assert(screens.state.shelf=="downloads")
        assert(app.session:_install{uid="alpha",username="书架测试",token="synthetic",verified=true})
        seedReading()
        screens:mine("favorites"); bounds()
        assert(#shownBooks()==requests[#requests].size and #screens.view.visible_books==0)
        assert(control("refresh").enabled and control("folder"))
        assert(control("folder").dimen.y==control("source:web").dimen.y)
        local before=#requests
        tap("folder")
        local folders=UIManager._window_stack[#UIManager._window_stack].widget
        folders.buttons[1][1].callback(); bounds()
        assert(#requests==before+1 and screens.state.folder_id=="main")
        tap("refresh"); assert(requests[#requests].force)
        tap("source:wenku")
        assert(#screens.view.visible_books==wenku_size and #shownBooks()==wenku_size and wenku_size%3==0)
        tap(wenkus[1].ref.key); assert(screens.state.kind=="detail" and screens.state.book.ref.key==wenkus[1].ref.key)
        screens:back(); tap("source:web")
        assert(#shownBooks()==requests[#requests].size)
        shot("mine-favorites")
        local favorites=screens.state
        local selected
        screens.continueBook=function(_,book) selected=book end
        tap(books[1].ref.key)
        assert(screens.state.kind=="detail" and screens.state.book.ref.key==books[1].ref.key and not selected,
            "favorite book did not open details before reading")
        screens:back(); assert(screens.state==favorites)
        local capacity=favorites.capacity
        screens.view:onNextPage(); bounds()
        assert(favorites.offset==0 and favorites.server_page==1 and requests[#requests].size==capacity)
        tap("shelf:history"); shot("mine-history")
        assert(textIn(screens.view,"Kakuyomu · 读到 第一章 · 刚刚"))
        local history=screens.state
        tap(books[1].ref.key)
        assert(screens.state.kind=="detail" and screens.state.book.ref.key==books[1].ref.key and not selected,
            "history book did not open details before reading")
        tap("read")
        assert(selected and selected.ref.key==books[1].ref.key,"detail read action lost selected book")
        selected=nil
        screens:back(); assert(screens.state==history)
        screens.view:onNextPage(); bounds()
        assert(history.offset>0)
        tap("shelf:favorites")
        assert(screens.state==favorites and favorites.offset==0 and favorites.server_page==1,"shelf page was lost")
        screens.view:onNextPage(); bounds()
        assert(favorites.server_page==2 and favorites.offset==0)
        tap("shelf:downloads"); shot("mine-downloads")
        assert(textIn(screens.view,"17 部 · 0.0 MiB") and textIn(screens.view,"Kakuyomu · 1 章 · 0.0 MiB"))
        local downloads=screens.state
        tap("manage-downloads"); assert(screens.state.kind=="manage_downloads")
        tap("‹"); assert(screens.state==downloads)
        local key=shownBooks()[1].ref.key
        tap(key)
        assert(screens.state.kind=="detail" and screens.state.book.ref.key==key and not selected,
            "downloaded book did not open details before reading")
        local detail=screens.state
        assert(control("downloaded").enabled)
        tap("downloaded")
        assert(screens.state.kind=="downloads" and screens.state.book.ref.key==key)
        screens:back(); assert(screens.state==detail)
        screens:back(); assert(screens.state==downloads)
        tap("settings"); shot("mine-settings")
        tap("account")
        dialog=UIManager._window_stack[#UIManager._window_stack].widget
        dialog.buttons[1][1].callback()
        assert(not app.session.state and screens.state.kind=="settings")
        screens:back(); tap("shelf:history")
        assert(#shownBooks()>0,"logout hid offline history")
        assert(app.session:_install{uid="beta",token="synthetic",verified=true})
        screens:mine("history"); bounds()
        assert(#shownBooks()==0,"another account saw previous history")
        screens:mine("favorites"); delay=true
        tap("刷新")
        tap("source:wenku")
        assert(screens.state.source=="wenku" and not screens.state.folder_id and not screens.state.page_count and not control("folder"))
        for _,reply in ipairs(pending) do reply() end
        bounds()
        assert(not screens.state.page and #shownBooks()==0,"late web response contaminated wenku shelf")
        tap("shelf:history"); tap("history:website"); bounds()
        assert(screens.state.page and #shownBooks()==1 and control("refresh").enabled)
        assert(textIn(screens.view,"Kakuyomu · 看过 2 小时前"))
        local website_history=screens.state
        tap(books[2].ref.key)
        assert(screens.state.kind=="detail" and screens.state.book.ref.key==books[2].ref.key and not selected,
            "website history book did not open details before reading")
        screens:back(); assert(screens.state==website_history)
        tap("history:local"); assert(#shownBooks()==0 and not control("refresh"))
        screens.view:close()
        complete=true
        print("PASS native mine: no close on shelves or subpages, shelf tabs, guest login, account settings, cards and one-row sub-bar, bounds, paging/restoration, all shelves open details, explicit read, download management, offline logout, account isolation and stale response")
        UIManager:quit(0)
    end,debug.traceback)
    if not ok then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
end)
UIManager:run()
assert(complete,"mine regression did not finish")
