-- Native download management uses only disposable files; no network or user books.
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
local Hash=require("novelia.infra.sha256")
local Epub=require("novelia.infra.epub")
local App=require("novelia.services.application")
local app=App.new{root=evidence.."/app"}
function app:cached() error("download management must work offline") end
local reading=app:context().reading
local screens=require("novelia.ui.screens").new{app=app}
local web={ref=Identity.book("web","same","kakuyomu"),title="A 网络小说",entries={}}
local wenku={ref=Identity.book("wenku","same"),title="B 文库小说",entries={{id="1",title="第一卷.EpUb"}}}
local other={ref=Identity.book("web","same","hameln"),title="C 网络小说",entries={{id="1",title="第一章"}}}
for i=1,20 do web.entries[i]={id=tostring(i),title="第 "..i.." 章 · 用来检查长章节标题不会挤到勾选框或屏幕外的合成文字"} end
local index={}
local function seed(book,entry,version)
    local id=Hash(Identity.pack(book.ref.key,entry.id,tostring(version or 1)))
    local path=reading.root.."/files/"..id..".txt"
    assert(Epub.atomicWrite(path,"synthetic"))
    Epub.mkdir(path..".sdr"); assert(Epub.atomicWrite(path..".sdr/note","annotation"))
    local pub={id=id,path=path,ref=book.ref,title=book.title,entry_id=entry.id,entry_title=entry.title,
        format="txt",bytes=9,downloaded_at=tonumber(entry.id)}
    index[id]=pub
    return pub
end
for _,book in ipairs({web,wenku,other}) do
    for _,entry in ipairs(book.entries) do seed(book,entry) end
    assert(reading.store:put("books/"..book.ref.storage_key,book))
end
local duplicate=seed(web,web.entries[1],2)
assert(reading.store:put("downloads/index",index))
assert(reading.store:put("progress/"..web.ref.storage_key,{entry_id="1"}))
assert(reading.store:put("history/index",{saved=true}))
local function paint() UIManager:forceRePaint() end
local function control(key)
    for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do
        if widget.action_key==key or widget.text==key then return widget end
    end end
end
local function shownCount()
    local count=0
    for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do if widget.book then count=count+1 end end end
    return count
end
local function textIn(widget,text)
    if widget.text==text then return widget end
    for _,child in ipairs(widget) do if type(child)=="table" then local found=textIn(child,text); if found then return found end end end
end
local function bounds()
    paint()
    local bottom=screens.view.content_bottom
    for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do
        if row~=screens.view.nav_buttons then
            local r=assert(widget.dimen)
            assert(r.x>=0 and r.y>=0 and r.x+r.w<=Device.screen:getWidth() and r.y+r.h<=bottom,
                "download control outside viewport: "..tostring(widget.action_key or widget.text))
        end
    end end
end
local function tapWidget(widget)
    paint()
    local r=assert(widget.dimen)
    UIManager:handleInputEvent(Event:new("Gesture",{ges="tap",pos=Geom:new{x=r.x+r.w/2,y=r.y+r.h/2}}))
    bounds()
end
local function tap(key) tapWidget(assert(control(key),"missing download control: "..key)) end
local function find(widget,text)
    if widget.text==text and widget.callback then return widget end
    for _,child in ipairs(widget) do
        if type(child)=="table" then local found=find(child,text); if found then return found end end
    end
end
local function confirm(cancel)
    tap("delete-downloads")
    local dialog=UIManager._window_stack[#UIManager._window_stack].widget
    tapWidget(assert(find(dialog,cancel and "取消" or "删除")))
end
local function shot(name) paint(); Device.screen:shot(evidence.."/"..name..".png") end
local function selected(entry) return "select:"..Identity.entry(web.ref,tostring(entry)) end
local complete=false
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize():copy()})
UIManager:scheduleIn(0.1,function()
    local ok,e=xpcall(function()
        screens:mine("downloads"); bounds()
        assert(control("manage-downloads") and control("settings")); shot("downloads-entry")
        local shelf=screens.state
        tap("manage-downloads")
        local state=screens.state
        assert(state.kind=="manage_downloads" and state.total_count==22 and state.selected_count==0)
        assert(not control("delete-downloads").enabled and control("delete-downloads").text=="删除所选（0）")
        tap("expand:"..web.ref.key)
        assert(state.selected_count==0,"expanding selected the whole book")
        tap(selected(1)); assert(state.selected_count==1 and state.groups[1].selected_count==1)
        shot("downloads-partial-selection")
        while not control(selected(20)) do tap("下一页 ›") end
        tap(selected(20)); assert(state.selected_count==2,"pagination lost selection")
        confirm(true); assert(state.selected_count==2 and reading:exists(duplicate),"cancel deleted downloads")
        confirm(false)
        assert(state.total_count==20 and state.selected_count==0 and not reading:exists(duplicate))
        for _,pub in pairs(index) do
            local deleted=pub.ref.key==web.ref.key and (pub.entry_id=="1" or pub.entry_id=="20")
            assert(Epub.exists(pub.path)==not deleted)
            assert(Epub.exists(pub.path..".sdr/note"))
        end
        assert(reading:progress(web.ref).entry_id=="1" and reading.store:get("history/index").saved)
        while state.offset>0 do tap("‹ 上一页") end
        tap("select:"..web.ref.key); assert(state.selected_count==18)
        tap("expand:"..web.ref.key); assert(state.selected_count==18,"collapse changed selection")
        shot("downloads-book-selection")
        tap("select-all-downloads"); assert(state.selected_count==20)
        tap("select-all-downloads"); assert(state.selected_count==0)
        tap("select:"..web.ref.key); confirm(false)
        assert(state.total_count==2 and #state.groups==2 and state.offset==0)
        tap("‹"); assert(screens.state==shelf and shownCount()==2)
        screens:downloads(wenku); bounds()
        assert(screens.view.title=="已下载的卷" and screens.view.caption==wenku.title)
        assert(textIn(screens.view,"第一卷") and not textIn(screens.view,"第一卷.EpUb"))
        tap("第一卷.EpUb · 0.0 MiB")
        local choices=UIManager._window_stack[#UIManager._window_stack].widget
        assert(choices.title=="第一卷" and find(choices,"离线打开") and find(choices,"删除此章节或卷的下载"))
        UIManager:close(choices); tap("manage-downloads")
        assert(textIn(screens.view,"第一卷") and wenku.entries[1].title=="第一卷.EpUb")
        assert(screens.state.total_count==1 and screens.state.expanded[wenku.ref.key])
        tap("select-all-downloads"); confirm(false)
        assert(screens.state.total_count==0 and not control("delete-downloads").enabled)
        shot("downloads-empty")
        tap("‹"); tap("‹")
        assert(screens.state==shelf and shownCount()==1)
        tap("manage-downloads"); tap("select:"..other.ref.key)
        tap("‹"); tap("manage-downloads")
        assert(screens.state.selected_count==0,"selection survived leaving management")
        tap("select-all-downloads"); confirm(false); tap("‹")
        assert(shownCount()==0)
        screens.view:close(); complete=true
        print("PASS native downloads: visible entry, separate book selection/expand, partial and cross-page selection, confirm/cancel, all versions, book/source isolation, progress/annotations, select all, empty state and shelf refresh")
        UIManager:quit(0)
    end,debug.traceback)
    if not ok then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
end)
UIManager:run()
assert(complete,"downloads regression did not finish")
