-- Delayed real UI pagination: totals survive loading, failures and retries.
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
local pending={}
local app={covers={queue=function() end,unwatch=function() end,path=function() end}}
function app:cached(key,method,args,done)
    assert(method=="listWeb" or method=="listWenku")
    assert(key=="list:"..(method=="listWeb" and "web" or "wenku")..":"..args[1].page_size..":"..args[1].page)
    pending[#pending+1]={page=args[1].page,size=args[1].page_size,done=done}
end
local screens=require("novelia.ui.screens").new{app=app}
local function paint() UIManager:forceRePaint() end
local function hasText(widget,text)
    if widget.text==text then return true end
    for _,child in ipairs(widget) do if type(child)=="table" and hasText(child,text) then return true end end
    return false
end
local function control(text)
    for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do
        if widget.action_key==text or widget.text==text then return widget end
    end end
end
local function tap(text)
    paint()
    local r=assert(control(text),"missing button: "..text).dimen
    assert(not screens.view.nav and r.x>=0 and r.y>=0 and r.x+r.w<=Device.screen:getWidth()
        and r.y+r.h<=screens.view.content_bottom,"pagination control outside content")
    UIManager:handleInputEvent(Event:new("Gesture",{ges="tap",pos=Geom:new{x=r.x+r.w/2,y=r.y+r.h/2}}))
    paint()
end
local function reply(total)
    local request=pending[#pending]
    local items={}
    for i=1,request.size do items[i]={ref=Identity.book("web",request.page.."-"..i,"kakuyomu"),title="分页作品 "..i} end
    request.done({items=items,page_index=request.page,page_count=total,has_more=request.page+1<total,
        fingerprint="page-"..request.page})
    paint()
    local count=0
    for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do if widget.book then count=count+1 end end end
    assert(count==request.size and screens.state.capacity==request.size and #screens.view.visible_books==0)
end
local function label(page,total)
    paint()
    assert(hasText(screens.view,page.." / "..total),"total changed during pagination")
    local count=0
    local function counters(widget)
        if widget.text and widget.text:match("^%d+ / %d+$") then count=count+1 end
        for _,child in ipairs(widget) do if type(child)=="table" then counters(child) end end
    end
    counters(screens.view); assert(count==1,"duplicate pager counter")
end
local complete=false
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize():copy()})
UIManager:scheduleIn(0.1,function()
    local ok,e=xpcall(function()
        screens:list("web"); paint()
        assert(screens.view.title=="网络小说" and hasText(screens.view,"正在加载…"))
        assert(hasText(screens.view,"第 1 页"))
        reply(1112); label(1,1112)
        local refresh=assert(control("刷新"))
        assert(refresh.action_key=="refresh" and refresh.dimen.x>Device.screen:getWidth()/2 and refresh.dimen.y<Device.screen:scaleBySize(52))
        for page=2,4 do
            tap("下一页 ›"); label(page,1112)
            assert(screens.state.loading and not control("下一页 ›").enabled and not control("‹ 上一页").enabled)
            local count=#pending
            tap("下一页 ›"); assert(#pending==count,"double tap skipped a pending page")
            if page==4 then Device.screen:shot(evidence.."/page-four-loading.png") end
            reply(1112); label(page,1112)
        end
        tap("下一页 ›"); label(5,1112)
        pending[#pending].done(nil,{code="TIMEOUT",message="请求超时"}); paint(); label(5,1112)
        tap("请求超时 · 重试"); label(5,1112); reply(1113); label(5,1113)
        tap("‹ 上一页"); label(4,1113); reply(1113); label(4,1113)
        tap("刷新"); label(4,1113); reply(1114); label(4,1114)
        Device.screen:shot(evidence.."/page-four-loaded.png")
        local state=screens.state
        local size=state.page_sizes.web
        local items={}
        for i=1,size+1 do items[i]={ref=Identity.book("web","overflow-"..i,"kakuyomu"),title="额外条目 "..i} end
        state.page={items=items,page_index=state.server_page,page_count=1114,has_more=true}
        state.offset=0; screens:refresh(state); paint()
        local count=#pending
        tap("下一页 ›"); assert(state.offset==size and #pending==count and state.page_sizes.web==size)
        label(4,1114)
        tap("‹ 上一页"); assert(state.offset==0 and #pending==count)
        state.error={code="TIMEOUT",message="请求超时"}; screens:refresh(state); paint()
        tap("下一页 ›"); assert(state.offset==state.capacity and #pending==count)
        state.error=nil; screens:refresh(state); paint()
        assert(state.offset%state.capacity==0,"offset left between pages after the error row was removed")
        screens:list("wenku"); paint()
        assert(screens.view.title=="文库小说" and not screens.state.page_count)
        assert(pending[#pending].size==9 and not hasText(screens.view,"1 / 1114"),"new collection inherited the previous total")
        screens.view:close(); complete=true
        print("PASS native pagination: stable totals while pending/failed, retry and updated totals, previous/refresh, double-tap guard, fresh collection and header refresh")
        UIManager:quit(0)
    end,debug.traceback)
    if not ok then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
end)
UIManager:run()
assert(complete,"pagination regression did not finish")
