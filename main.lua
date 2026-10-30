local WidgetContainer=require("ui/widget/container/widgetcontainer")
local UIManager=require("ui/uimanager")
local App=require("novelia.services.application")
local ReaderPort=require("novelia.koreader.reader_port")
local shared_app
local Novelia=WidgetContainer:extend{name="novelia",is_doc_only=false,version="0.1.0"}

function Novelia:init()
    if not shared_app then
        local test=os.getenv("NOVELIA_TEST_MODE")=="1"
        shared_app=App.new{root=require("datastorage"):getDataDir().."/novelia",http_options={test_mode=test,
            origin=test and os.getenv("NOVELIA_TEST_ORIGIN") or nil,
            auth_origin=test and os.getenv("NOVELIA_TEST_AUTH_ORIGIN") or nil}}
    end
    self.app=shared_app
    self.screens=require("novelia.ui.screens").new{app=self.app,plugin=self}
    self.ui.menu:registerToMainMenu(self)
end

function Novelia:addToMainMenu(items)
    items.novelia={text_func=function() return self.screens.view and "退出 NoveliaReader" or "NoveliaReader" end,
        sorting_hint="more_tools",callback=function()
            if self.screens.view then self.screens:exit() else self:launch() end
        end}
    if self.ui.document then
        local pub=self:readerPort():findPublication(self.ui.document.file)
        if pub then
            items.novelia_reading={text="NoveliaReader",sorting_hint="main",sub_item_table={
                {text="作品详情与目录",callback=function() self:backToDetail() end},
                {text="上一章（开头）",enabled=pub.ref.kind=="web",callback=function() self:openNeighbor(-1,false) end},
                {text="下一章（开头）",enabled=pub.ref.kind=="web",callback=function() self:openNeighbor(1,false) end},
            }}
        end
    end
end

function Novelia:launch() self.screens:home() end
function Novelia:readerPort()
    if not self.port then
        local reading=self.app:context().reading
        self.port=ReaderPort.new{reading=reading,on_stable=function(pub)
            local book=reading:book(pub.ref)
            if book then reading:preload(book,pub,self.app.preferences.preload) end
        end}
    end
    return self.port
end

function Novelia:openNeighbor(step,boundary)
    if self.switching then return true end
    local port=self:readerPort()
    local pub=port.publication
    if not pub or pub.ref.kind~="web" then return false end
    local book=port.reading:book(pub.ref)
    if not book then return false end
    local index
    for i,entry in ipairs(book.entries or {}) do if entry.id==pub.entry_id then index=i; break end end
    if not index then return false end
    local next_index=index+step
    while book.entries[next_index] and not book.entries[next_index].id do next_index=next_index+step end
    local entry=book.entries[next_index]
    if not entry then self.screens:info(step>0 and "已是最后一章" or "已是第一章"); return true end
    self.switching=true
    self.app.pool:cancelGroup("prefetch")
    self.screens:read(book,entry,{profile=pub.language,start_at_beginning=step>0 or not boundary,
        start_at_end=step<0 and boundary,on_complete=function() self.switching=false end})
    return true
end

function Novelia:hookReader()
    local ui=self.ui
    if ui._novelia_hooked or not self.port.publication or self.port.publication.ref.kind~="web" then return end
    ui._novelia_hooked=true
    local listener=WidgetContainer:new{}
    listener.onEndOfBook=function() return self:openNeighbor(1,true) end
    table.insert(ui,2,listener)
    local rolling=ui.rolling
    if rolling then
        local original=rolling.onGotoViewRel
        rolling.onGotoViewRel=function(reader,diff,...)
            local at_start=reader.view.view_mode=="page" and reader.current_page==1
                or reader.view.view_mode=="scroll" and reader.current_pos==0
            if diff<0 and at_start and self:openNeighbor(-1,true) then return true end
            return original(reader,diff,...)
        end
    end
end

function Novelia:backToDetail()
    local port=self:readerPort()
    local pub=port.publication or port:findPublication(self.ui.document.file)
    if not pub then return end
    local book=port.reading:book(pub.ref)
    local file=pub.path
    self.ui:onClose(); self.ui:showFileManager(file)
    UIManager:nextTick(function()
        local FileManager=require("apps/filemanager/filemanager")
        local plugin=FileManager.instance and FileManager.instance.novelia or self
        if book then plugin.screens:detail(book) else plugin:launch() end
    end)
end

function Novelia:onReaderReady()
    if self:readerPort():attach(self.ui) then self:hookReader() end
end
function Novelia:onPageUpdate() if self.port then self.port:observe("PageUpdate") end end
function Novelia:onPosUpdate() if self.port then self.port:observe("PosUpdate") end end
function Novelia:onCloseDocument()
    if self.port then self.port:observe("CloseDocument") end
    self.app.pool:cancelGroup("prefetch")
end
function Novelia:onSuspend()
    if self.port then self.port:observe("Suspend") end
    self.app.pool:cancelGroup()
end
function Novelia:onResume() if self.port then self.port:observe("Resume") end end
function Novelia:onExit()
    if self.port then self.port:save() end
    self.app.pool:cancelGroup()
end
return Novelia
