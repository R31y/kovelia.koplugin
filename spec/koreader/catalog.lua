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
local Screens=require("novelia.ui.screens")
local K=require("novelia.ui.kit")
local current,index,scans=nil,{},0
local reading={}
function reading:progress() return current and {entry_id=current} end
function reading:index() scans=scans+1; return index end
function reading:exists(pub) return pub.present==true and not pub.removed end
local screens=Screens.new{app={covers={queue=function() end,unwatch=function() end},
    context=function() return {reading=reading} end}}
local chosen
screens.read=function(_,book,entry) chosen={book=book,entry=entry} end
local function paint() UIManager:forceRePaint() end
local function control(key)
    for _,row in ipairs(screens.view.layout) do
        for _,widget in ipairs(row) do if widget.action_key==key or widget.text==key then return widget end end
    end
end
local function find(widget,text)
    if widget.text==text then return widget end
    for _,child in ipairs(widget) do
        if type(child)=="table" then local found=find(child,text); if found then return found end end
    end
end
local function visible(widget)
    local r=assert(widget.dimen)
    assert(r.x>=0 and r.y>=0 and r.x+r.w<=Device.screen:getWidth() and r.y+r.h<=screens.view.content_bottom,
        "catalog control outside content")
end
local function bounds()
    paint()
    assert(not screens.view.nav and not screens.view.nav_buttons and screens.view.back and #screens.view.actions==0)
    assert(screens.view.content_bottom==Device.screen:getHeight())
    for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do visible(widget) end end
end
local function tap(key)
    bounds()
    local widget=assert(control(key),"missing catalog control: "..key)
    local r=widget.dimen
    UIManager:handleInputEvent(Event:new("Gesture",{ges="tap",pos=Geom:new{x=r.x+r.w/2,y=r.y+r.h/2}}))
    bounds()
end
local function swipe(direction)
    UIManager:handleInputEvent(Event:new("Gesture",{ges="swipe",direction=direction,
        pos=Geom:new{x=Device.screen:getWidth()/2,y=Device.screen:getHeight()/2}}))
    bounds()
end
local complete=false
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize():copy()})
UIManager:scheduleIn(0.1,function()
    local ok,e=xpcall(function()
        for _,kind in ipairs({"web","wenku"}) do
            local book={ref={kind=kind,key=kind..":catalog"},title="合成测试作品：很长的书名用于验证目录分页与底部按钮位置",entries={}}
            for i=1,73 do
                book.entries[i]={id=tostring(i),kind=kind=="web" and "chapter" or "volume",title="合成条目 "..i}
            end
            book.entries[1]={kind="heading",title="第一部"}
            book.entries[2].title="合成条目 2.TxT"
            book.entries[73].title="合成条目 73.EpUb"
            book.entries[36].title=string.rep("当前章节的长标题",20)
            current="36"
            index={current={ref=book.ref,entry_id="36",present=true},valid={ref=book.ref,entry_id="37",present=true},
                duplicate={ref=book.ref,entry_id="37",present=true},removed={ref=book.ref,entry_id="38",present=true,removed=true},
                missing={ref=book.ref,entry_id="39"},other={ref={key="other"},entry_id="40",present=true}}
            local before=scans
            screens:catalog(book); bounds()
            assert(scans==before+1 and screens.view.caption==book.title)
            assert(screens.view.title==(kind=="web" and "章节目录" or "卷目录"))
            local state=screens.state
            local step=state.capacity
            assert(state.offset==math.floor(35/step)*step and state.offset>0,"catalog did not open on the current entry")
            local row=assert(control("36"))
            assert(find(row,"读到这里") and not find(row,"已下载"))
            local title=assert(find(row,book.entries[36].title))
            local draw=title.paintTo
            function title:paintTo(bb,x,y) self.draw_x=x; return draw(self,bb,x,y) end
            UIManager:setDirty(screens.view,"ui"); paint()
            assert(title.bold and title:isTruncated() and title.draw_x==row.dimen.x)
            assert(row:getSize().h==K.px(50))
            tap("36"); assert(chosen.book==book and chosen.entry==book.entries[36])
            local offset=state.offset
            Device.screen:shot(evidence.."/"..kind.."-current.png")
            tap("下一页 ›"); assert(state.offset==offset+step)
            tap("‹ 上一页"); assert(state.offset==offset)
            swipe("west"); assert(state.offset==offset+step)
            swipe("east"); assert(state.offset==offset)
            UIManager:handleInputEvent(Event:new("NextPage")); bounds(); assert(state.offset==offset+step)
            UIManager:handleInputEvent(Event:new("PrevPage")); bounds(); assert(state.offset==offset)
            for _,id in ipairs({"37","38","39","40"}) do
                state.offset=math.floor((tonumber(id)-1)/step)*step; screens:refresh(state); bounds()
                local target=assert(control(id))
                assert((find(target,"已下载")~=nil)==(id=="37"))
                assert(not find(target,"读到这里"))
            end
            while state.offset>0 do tap("‹ 上一页") end
            assert(not control("‹ 上一页").enabled and not control("1") and not control("第一部"))
            local heading=assert(find(screens.view,"第一部"))
            assert(heading.bold and heading.fgcolor==K.MUTED)
            local function headingSlot(widget)
                if widget.dimen and widget:getSize().h==K.px(50) and find(widget,"第一部") then return widget end
                for _,child in ipairs(widget) do
                    if type(child)=="table" then local found=headingSlot(child); if found then return found end end
                end
            end
            local slot=assert(headingSlot(screens.view))
            assert(control("2").dimen.y==slot.dimen.y-math.floor((K.px(50)-heading:getSize().h)/2)+K.px(50))
            assert(find(control("2"),"合成条目 2") and not find(control("2"),book.entries[2].title))
            assert(find(screens.view,"1 / "..math.ceil(#book.entries/step)))
            tap("‹ 上一页"); assert(state.offset==0)
            for _=1,30 do
                if not control("下一页 ›").enabled then break end
                tap("下一页 ›")
            end
            assert(not control("下一页 ›").enabled,"last page was not reached")
            local last=state.offset
            UIManager:handleInputEvent(Event:new("NextPage")); bounds(); assert(state.offset==last)
            assert(find(control("73"),"合成条目 73") and not find(control("73"),book.entries[73].title))
            tap("73"); assert(chosen.book==book and chosen.entry==book.entries[73] and state.offset==last)
            assert(scans==before+1,"catalog rescanned downloads while paging")
            Device.screen:shot(evidence.."/"..kind.."-last.png")
            screens:back()
            current="missing"; screens:catalog(book); bounds()
            assert(screens.state.offset==0,"missing progress target skipped the first page")
            screens:back()
        end
        current=nil; index={}
        local empty={ref={kind="web",key="empty"},title="空目录",entries={}}
        screens:catalog(empty); bounds()
        assert(not control("‹ 上一页") and not control("下一页 ›"),"single-page pager was not hidden")
        swipe("west"); swipe("east"); assert(screens.state.offset==0)
        screens.view:close()
        complete=true
        print("PASS native catalogs: current page, current/downloaded markers, uniform heading slots, bounded titles, taps, swipes, page actions and empty catalogs")
        UIManager:quit(0)
    end,debug.traceback)
    if not ok then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
end)
UIManager:run()
assert(complete,"catalog pagination regression did not finish")
