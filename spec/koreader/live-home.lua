require("setupkoenv")
local root=assert(os.getenv("NOVELIA_SOURCE_DIR"))
local evidence=assert(os.getenv("NOVELIA_EVIDENCE_DIR"))
package.path=root.."/?.lua;"..package.path
G_defaults=require("luadefaults"):open()
G_reader_settings=require("luasettings"):open(evidence.."/settings.reader.lua")
G_reader_settings:saveSetting("language","zh_CN")
G_reader_settings:saveSetting("extra_plugin_paths",{evidence.."/plugins"})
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
local app,screens=plugin.app,plugin.screens
local requests=0
local original=app.request
app.request=function(self,...) requests=requests+1; return original(self,...) end
local start=require("socket").gettime()
local report={environment="WSL/Xvfb 600x800, 167 dpi; real anonymous API",kindle=false}
local complete=false
local check
check=function()
    local success,err=xpcall(function()
        local elapsed=require("socket").gettime()-start
        assert(elapsed<45,"live home/cover timeout")
        local groups=screens.state.groups
        if groups.web and groups.web.error then error(groups.web.error.code) end
        if groups.wenku and groups.wenku.error then error(groups.wenku.error.code) end
        if groups.web and groups.web.page and groups.wenku and groups.wenku.page then
            if not report.cold_page_seconds then
                report.cold_page_seconds=elapsed
                UIManager:forceRePaint(); Device.screen:shot(evidence.."/real-home-before-covers.png")
            end
            if next(app.covers.index) then
                report.first_cover_seconds=elapsed
                UIManager:forceRePaint(); Device.screen:shot(evidence.."/real-home.png")
                local before=requests
                local cache_start=require("socket").gettime()
                screens:mine(); screens:home(); UIManager:forceRePaint()
                report.cached_return_seconds=require("socket").gettime()-cache_start
                assert(requests==before,"fresh cached homepage triggered another API request")
                report.cache_extra_requests=requests-before
                local f=assert(io.open(evidence.."/performance.json","wb")); f:write(require("novelia.infra.codec").encode(report)); f:close()
                print("PASS live home, current-screen image download, cache return without API request")
                print(string.format("Cold page %.3fs; first cover %.3fs; cached render %.3fs",report.cold_page_seconds,report.first_cover_seconds,report.cached_return_seconds))
                complete=true; app.pool:cancelGroup(); UIManager:quit(0); return
            end
        end
        UIManager:scheduleIn(0.04,check)
    end,debug.traceback)
    if not success then io.stderr:write(tostring(err).."\n"); UIManager:quit(1) end
end
plugin:launch()
UIManager:scheduleIn(0.04,check)
UIManager:run()
assert(complete,"live homepage validation did not complete")
