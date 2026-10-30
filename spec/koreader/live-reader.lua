-- Opens the two artifacts produced by live-probe.sh, with networking disabled.
require("setupkoenv")
local root=assert(os.getenv("NOVELIA_SOURCE_DIR"))
local evidence=assert(os.getenv("NOVELIA_EVIDENCE_DIR"))
local live=assert(os.getenv("NOVELIA_LIVE_DIR"),"Run live-probe.sh and set NOVELIA_LIVE_DIR")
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
local ok,plugin=Loader:createPluginInstance(assert(found),{ui={menu={registerToMainMenu=function() end}}})
assert(ok)
plugin.app.preferences.preload=0
local Codec=require("novelia.infra.codec")
local f=assert(io.open(live.."/report.json","rb")); local report=Codec.decode(f:read("*a")); f:close()
assert(report.web_publication and report.wenku_publication)
local Store=require("novelia.infra.store")
local source_store=Store.new{root=live.."/library"}
local reading=plugin.app:context().reading
local publications={}
for _,key in ipairs({"web_publication","wenku_publication"}) do
    local pub=report[key]
    local destination=reading.root.."/files/"..pub.id.."."..pub.format
    local input=assert(io.open(pub.path,"rb")); local output=assert(io.open(destination,"wb"))
    while true do local chunk=input:read(65536); if not chunk then break end; assert(output:write(chunk)) end
    input:close(); output:close(); pub.path=destination
    local index=reading:index(); index[pub.id]=pub; assert(reading.store:put("downloads/index",index))
    local book=assert(source_store:get("books/"..pub.ref.storage_key))
    assert(reading.store:put("books/"..pub.ref.storage_key,book))
    publications[#publications+1]=pub
end
-- Any accidental network request is a hard error, including background prefetch.
require("novelia.infra.http")._send=function() error("network forbidden during offline native reopen") end
local completed=false
local function guard(fn)
    return function()
        local success,err=xpcall(fn,debug.traceback)
        if not success then io.stderr:write(tostring(err).."\n"); UIManager:quit(1) end
    end
end
local ReaderPort=require("novelia.koreader.reader_port")
local saved={}
local function open(index)
    assert(ReaderPort.open(publications[index],{resume=true,user_initiated=true}))
end
open(1)
UIManager:scheduleIn(1.6,guard(function()
    local reader=assert(require("apps/reader/readerui").instance)
    assert(reader.document:getPageCount()>0)
    reader.rolling:onGotoPage(math.min(2,reader.document:getPageCount()))
    reader.toc:fillToc(); assert(#reader.toc.toc>0)
    saved[1]=reader.document:getXPointer(); reader:onClose(); open(1)
end))
UIManager:scheduleIn(2.9,guard(function()
    local reader=assert(require("apps/reader/readerui").instance)
    assert(reader.document:getXPointer()==saved[1],"real web chapter resume mismatch")
    reader:onClose(); open(2)
end))
UIManager:scheduleIn(4.4,guard(function()
    local reader=assert(require("apps/reader/readerui").instance)
    assert(reader.document:getPageCount()>3,"real wenku file did not paginate")
    reader.rolling:onGotoPage(3)
    reader.toc:fillToc(); assert(#reader.toc.toc>1,"official volume TOC missing")
    saved[2]=reader.document:getXPointer(); reader:onClose(); open(2)
end))
UIManager:scheduleIn(5.8,guard(function()
    local reader=assert(require("apps/reader/readerui").instance)
    assert(reader.document:getXPointer()==saved[2],"real official volume resume mismatch")
    reader:onClose()
    for _,pub in ipairs(publications) do
        local p=reading:progress(pub.ref)
        assert(p and p.entry_id==pub.entry_id and p.file_revision==pub.revision)
    end
    completed=true
    print("PASS actual anonymous chapter and official wenku EPUB: native open, real TOC, offline reopen, exact XPointer for both")
    UIManager:quit(0)
end))
UIManager:run()
assert(completed,"live native reading checks did not complete")
