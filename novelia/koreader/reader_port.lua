local Epub=require("novelia.infra.epub")
local ReaderPort={}; ReaderPort.__index=ReaderPort
local pending={}
local function manager() return require("ui/uimanager") end

local function positionAtBoundary(reader,opts)
    if not reader.rolling or not opts then return false end
    if opts.start_at_end then reader.rolling:onGotoPercent(100); return true end
    if opts.start_at_beginning then reader.rolling:onGotoPercent(0); return true end
    return false
end

-- Preserve the rendered page across switchDocument's forced repaint.
local function holdPage(reader)
    local screen=require("device").screen
    local buffer=screen.bb:copy()
    reader:paintTo(buffer,0,0)
    local widget=require("ui/widget/container/widgetcontainer"):new{
        name="novelia_chapter_transition",covers_fullscreen=true,dimen=screen:getSize(),
        paintTo=function(_,bb,x,y) bb:blitFrom(buffer,x,y,0,0,buffer:getWidth(),buffer:getHeight()) end,
        onGesture=function() return true end,onKeyPress=function() return true end,
    }
    local released=false
    local release
    release=function()
        if released then return end
        released=true; manager():unschedule(release); manager():close(widget); buffer:free()
    end
    manager():show(widget); manager():scheduleIn(15,release)
    return release
end

function ReaderPort.open(pub,opts)
    if not pub or not Epub.exists(pub.path) then return nil,{code="FILE_MISSING",message="下载文件已不存在"} end
    opts=opts or {}; pending[pub.path]=opts
    local ReaderUI=require("apps/reader/readerui")
    if ReaderUI.instance then
        local original=ReaderUI.instance
        manager():nextTick(function()
            if ReaderUI.instance~=original then pending[pub.path]=nil; return end
            local release=holdPage(original)
            local ok=pcall(original.switchDocument,original,pub.path,true,function(reader)
                positionAtBoundary(reader,opts); manager():nextTick(release)
            end)
            if not ok then
                release(); pending[pub.path]=nil
                manager():show(require("ui/widget/infomessage"):new{text="书籍打开失败，请重新下载后重试。"})
            end
        end)
    else ReaderUI:showReader(pub.path,nil,nil,nil,function(reader) positionAtBoundary(reader,opts) end) end
    return true
end

function ReaderPort.new(opts)
    return setmetatable({reading=opts.reading,on_stable=opts.on_stable,generation=0,
        schedule=opts.schedule or function(delay,fn) manager():scheduleIn(delay,fn) end,
        unschedule=opts.unschedule or function(fn) manager():unschedule(fn) end},ReaderPort)
end

function ReaderPort:findPublication(file)
    for _,pub in pairs(self.reading:index()) do if pub.path==file and self.reading:safePath(pub) then return pub end end
end

function ReaderPort:xpointer()
    local ui=self.ui
    if not ui or not ui.document or not ui.rolling then return nil end
    if ui.rolling.getLastProgress then return ui.rolling:getLastProgress() end
    if ui.document.getXPointer then return ui.document:getXPointer() end
end

function ReaderPort:cancelTimers()
    for _,key in ipairs({"ready_timer","save_timer","stable_timer"}) do
        if self[key] then self.unschedule(self[key]); self[key]=nil end
    end
end

function ReaderPort:attach(ui)
    self:cancelTimers(); self.generation=self.generation+1
    self.ui=ui; self.publication=self:findPublication(ui.document and ui.document.file)
    self.ready=false; self.suspended=false
    if not self.publication then return false end
    local generation=self.generation
    self.ready_timer=function()
        self.ready_timer=nil
        if generation~=self.generation or not ui.document then return end
        local opts=pending[self.publication.path]
        local boundary=positionAtBoundary(ui,opts)
        pending[self.publication.path]=nil
        local old=self.reading:progress(self.publication.ref)
        if not boundary and old and old.entry_id==self.publication.entry_id then
            if old.file_revision==self.publication.revision then
                if old.xpointer and ui.document.isXPointerInDocument and ui.document:isXPointerInDocument(old.xpointer) then
                    ui.rolling:onGotoXPointer(old.xpointer)
                end
            elseif opts and opts.resume then
                manager():show(require("ui/widget/infomessage"):new{
                    text="正文或语言版本已变化，已打开上次章节或卷的开头；旧文件与标注已保留。",timeout=6})
                positionAtBoundary(ui,{start_at_beginning=true})
            end
        end
        self.ready=true
        self.stable_timer=function()
            self.stable_timer=nil
            if generation~=self.generation or self.suspended or not ui.document then return end
            self:save()
            if self.on_stable then self.on_stable(self.publication) end
        end
        self.schedule(2,self.stable_timer)
    end
    self.schedule(0.15,self.ready_timer)
    return true
end

function ReaderPort:save()
    if not self.ready or not self.publication then return end
    return self.reading:saveProgress(self.publication,self:xpointer())
end

function ReaderPort:observe(event)
    if event=="CloseDocument" then
        self:save(); self:cancelTimers(); self.generation=self.generation+1; self.publication=nil; self.ready=false
    elseif event=="Suspend" then self:save(); self:cancelTimers(); self.suspended=true
    elseif event=="Resume" then self.suspended=false
    elseif (event=="PageUpdate" or event=="PosUpdate") and self.ready and not self.suspended and not self.save_timer then
        local generation=self.generation
        self.save_timer=function() self.save_timer=nil; if generation==self.generation then self:save() end end
        self.schedule(3,self.save_timer)
    end
end
return ReaderPort
