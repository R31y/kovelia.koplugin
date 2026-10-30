-- Native reading preferences: ordered selection, draft/cancel, durable save.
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
local Language=require("novelia.domain.language")
local app=App.new{root=evidence.."/preferences"}
local screens=require("novelia.ui.screens").new{app=app}
local function paint() UIManager:forceRePaint() end
local function button(key)
    for _,row in ipairs(screens.view.layout) do
        for _,widget in ipairs(row) do if widget.action_key==key then return widget end end
    end
    error("missing control: "..key)
end
local function visible(widget)
    assert(not screens.view.nav and screens.view.content_bottom==Device.screen:getHeight())
    local r=assert(widget.dimen)
    assert(r.x>=0 and r.y>=0 and r.x+r.w<=Device.screen:getWidth()
        and r.y+r.h<=screens.view.content_bottom,"settings control outside content")
end
local function tap(key)
    paint()
    local widget=button(key)
    visible(widget)
    local r=widget.dimen
    UIManager:handleInputEvent(Event:new("Gesture",{ges="tap",pos=Geom:new{x=r.x+r.w/2,y=r.y+r.h/2}}))
    paint()
end
local function order(expected)
    assert(table.concat(screens.state.draft.translations,",")==expected)
    for _,source in ipairs(Language.defaults.translations) do
        local rank
        for i,value in ipairs(screens.state.draft.translations) do if value==source then rank=i end end
        assert(button("source:"..source).rank==rank,"visible priority differs from selection")
        visible(button("source:"..source))
    end
    visible(button("save")); visible(button("cancel"))
end
local function find(widget,text)
    if widget.text==text then return widget end
    for _,child in ipairs(widget) do if type(child)=="table" then local value=find(child,text); if value then return value end end end
end
local complete=false
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen=Device.screen:getSize():copy()})
UIManager:scheduleIn(0.1,function()
    local ok,e=xpcall(function()
        screens:settings(); paint()
        for _,text in ipairs({"账号","阅读","下载与缓存"}) do
            local label=assert(find(screens.view,text))
            assert(label.bold and label.fgcolor==require("novelia.ui.kit").MUTED)
        end
        for _,key in ipairs({"account","阅读语言与译源","章节预加载","封面并发"}) do visible(button(key)) end
        assert(button("阅读语言与译源").dimen.y<button("章节预加载").dimen.y
            and button("章节预加载").dimen.y<button("封面并发").dimen.y)
        assert(not pcall(button,"阅读语言") and not pcall(button,"译源优先级"),"reading settings still use two rows")
        assert(find(screens.view,"中文 · Sakura、GPT、有道、百度  ›"),"merged row lost the language or source summary")
        Device.screen:shot(evidence.."/settings.png")
        tap("阅读语言与译源")
        order("sakura,gpt,youdao,baidu")
        assert(button("save"):getSize().h==require("novelia.ui.kit").px(48))
        assert(button("cancel"):getSize().h==require("novelia.ui.kit").px(42))
        Device.screen:shot(evidence.."/reading-settings.png")
        local original=app.preferences.language.key
        tap("source:sakura"); order("gpt,youdao,baidu")
        tap("source:sakura"); order("gpt,youdao,baidu,sakura")
        tap("mode:zh-jp")
        assert(app.preferences.language.key==original,"draft mutated saved preferences")
        tap("cancel")
        assert(screens.state.kind=="settings" and app.preferences.language.key==original)
        tap("阅读语言与译源")
        order("sakura,gpt,youdao,baidu")
        tap("清空重选"); order("")
        assert(not button("save").enabled)
        tap("save")
        assert(screens.state.kind=="reading_settings" and app.preferences.language.key==original)
        Device.screen:shot(evidence.."/empty-selection.png")
        for _,source in ipairs({"gpt","baidu","sakura","youdao"}) do tap("source:"..source) end
        order("gpt,baidu,sakura,youdao")
        tap("mode:jp-zh")
        Device.screen:shot(evidence.."/reordered.png")
        tap("save")
        local saved=App.new{root=app.root}.preferences.language
        assert(saved.mode=="jp-zh" and table.concat(saved.translations,",")=="gpt,baidu,sakura,youdao")
        assert(saved.key~=original)
        -- The saved mode and chosen source must reach the actual chapter renderer.
        local chapter={paragraphs={"日文段落"},sakuraParagraphs={"Sakura译文"},gptParagraphs={"GPT译文"}}
        local body=Language.xhtml(assert(Language.select(chapter,saved)))
        assert(body:find("日文段落",1,true)<body:find("GPT译文",1,true))
        assert(not body:find("Sakura译文",1,true))
        for _,mode in ipairs({"zh","zh-jp","jp-zh","jp"}) do
            tap("阅读语言与译源"); tap("mode:"..mode); tap("save")
            saved=App.new{root=app.root}.preferences.language
            assert(saved.mode==mode)
            body=Language.xhtml(assert(Language.select(chapter,saved)))
            local jp,zh=body:find("日文段落",1,true),body:find("GPT译文",1,true)
            if mode=="zh" then assert(zh and not jp)
            elseif mode=="jp" then assert(jp and not zh)
            elseif mode=="zh-jp" then assert(zh<jp)
            else assert(jp<zh) end
        end
        tap("阅读语言与译源"); tap("恢复默认")
        order("sakura,gpt,youdao,baidu")
        assert(screens.state.draft.mode=="jp","source reset changed language")
        screens.view:close(); paint()
        assert(screens.state.kind=="settings")
        assert(table.concat(app.preferences.language.translations,",")=="gpt,baidu,sakura,youdao")
        -- A failed write keeps the editor and rolls back in-memory preferences.
        tap("阅读语言与译源"); tap("清空重选"); tap("source:youdao")
        local previous=app.preferences.language.key
        local save=app.savePreferences
        local failure
        app.savePreferences=function() return nil,{message="synthetic write failure"} end
        screens.info=function(_,message) failure=message end
        tap("save")
        assert(failure=="synthetic write failure" and app.preferences.language.key==previous)
        assert(screens.state.kind=="reading_settings")
        app.savePreferences=save
        tap("save")
        assert(table.concat(App.new{root=app.root}.preferences.language.translations,",")=="youdao")
        screens.view:close()
        complete=true
        print("PASS native reading settings: numbered selection, reorder, empty guard, cancel/back, save/reload, four language modes, write failure")
        UIManager:quit(0)
    end,debug.traceback)
    if not ok then io.stderr:write(tostring(e).."\n"); UIManager:quit(1) end
end)
UIManager:run()
assert(complete,"reading settings regression did not finish")
