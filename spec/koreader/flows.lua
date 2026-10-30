-- Full native UI and ReaderUI flows against the loopback HTTP fixture.
require("setupkoenv")
local root=assert(os.getenv("NOVELIA_SOURCE_DIR"))
local evidence=assert(os.getenv("NOVELIA_EVIDENCE_DIR"))
assert(os.getenv("NOVELIA_TEST_MODE")=="1")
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
local screens,app=plugin.screens,plugin.app
local function shot(name) UIManager:forceRePaint(); Device.screen:shot(evidence.."/"..name..".png") end
local function hasText(widget,text)
    if widget.text==text then return widget end
    for _,child in ipairs(widget) do if type(child)=="table" then local value=hasText(child,text); if value then return value end end end
end
local function focusByText(text)
    for _,row in ipairs(screens.view.layout) do
        for _,widget in ipairs(row) do if hasText(widget,text) then return widget end end
    end
    error("native focus target not found: "..text)
end
local function firstBookRow(kind)
    for _,row in ipairs(screens.view.layout) do
        for _,widget in ipairs(row) do if widget.book and widget.book.ref.kind==kind then return widget end end
    end
end
local function tap(widget)
    UIManager:forceRePaint()
    local rect=assert(widget.dimen)
    local nav=screens.view.nav_buttons or {}
    local bottom=(widget==nav[1] or widget==nav[2]) and Device.screen:getHeight() or screens.view.content_bottom
    assert(rect.x>=0 and rect.y>=0 and rect.x+rect.w<=Device.screen:getWidth() and rect.y+rect.h<=bottom)
    UIManager:handleInputEvent(require("ui/event"):new("Gesture",{ges="tap",pos=require("ui/geometry"):new{
        x=rect.x+math.floor(rect.w/2),y=rect.y+math.floor(rect.h/2)}}))
end
local scenario,resume
local clock=require("socket").gettime
local function await(predicate,seconds)
    local deadline=clock()+(seconds or 10)
    while not predicate() do
        assert(clock()<deadline,"native flow condition timed out")
        UIManager:scheduleIn(0.04,resume)
        coroutine.yield()
    end
end
local function api(method,args)
    local value,err,done
    app:request(method,args,function(v,e) value,err,done=v,e,true end)
    await(function() return done end)
    assert(value,err and err.message)
    return value
end
local function readerReady(kind,id)
    local reader=require("apps/reader/readerui").instance
    local port=reader and reader.novelia and reader.novelia.port
    local pub=port and port.publication
    return reader and port and port.ready and pub and pub.ref.kind==kind and (not id or pub.entry_id==id) and reader
end
local complete=false
scenario=coroutine.create(function()
    await(function() return screens.state.groups.web and screens.state.groups.web.page and screens.state.groups.wenku and screens.state.groups.wenku.page end)
    assert(#screens.view.nav.items==2)
    local web_cards,wenku_covers=0,0
    for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do
        if widget.book then
            if widget.book.ref.kind=="web" then web_cards=web_cards+1 else wenku_covers=wenku_covers+1 end
        end
    end end
    assert(web_cards==3 and wenku_covers==3 and #screens.view.visible_books==3)
    shot("mock-home")
    local search_button
    for _,row in ipairs(screens.view.layout) do for _,widget in ipairs(row) do if widget.action_key=="search" then search_button=widget end end end
    tap(assert(search_button))
    assert(screens.state.kind=="search_form" and screens.view.header_field.key=="query","search tap did not open filters")
    local function formButton(key)
        for _,row in ipairs(screens.view.layout) do
            for _,widget in ipairs(row) do if widget.action_key==key then return widget end end
        end
        error("missing search control: "..key)
    end
    tap(formButton("query"))
    local dialog=UIManager._window_stack[#UIManager._window_stack].widget
    assert(dialog.getInputText,"search tap did not open native input")
    dialog:setInputText("slow"); dialog.buttons[1][2].callback()
    assert(screens.state.kind=="search","input submit did not open results")
    screens.state.search:setScope("wenku")
    await(function() return screens.state.kind=="search" and screens.state.search.wenku.pages[0] end)
    local search_state=screens.state
    assert(search_state.search.web.loading and not search_state.search.web.pages[0],"fast result was withheld until both queries finished")
    shot("search-fast-source")
    local marker=assert(firstBookRow("wenku"))
    local marker_y=marker.dimen.y
    await(function() return search_state.search.web.pages[0] end)
    UIManager:forceRePaint()
    assert(assert(firstBookRow("wenku")).dimen.y==marker_y,"late source shifted the other result group")
    search_state.search:load("web",1)
    await(function() return search_state.search.web.page_index==1 end)
    assert(search_state.search.wenku.page_index==0)
    local book=search_state.search.web.pages[1].items[1]
    screens:detail(book)
    await(function() return screens.state.book.entries end)
    screens:back()
    assert(screens.state==search_state and search_state.search.web.page_index==1)
    search_state.search:setScope("wenku"); search_state.search:setScope("web")
    assert(search_state.search.web.page_index==1)
    shot("search-paged")
    screens:search("partial")
    screens.state.search:setScope("wenku")
    await(function() return screens.state.search.wenku.error end)
    assert(screens.state.search.web.pages[0] and screens.state.search.wenku.error.code=="SERVER_ERROR")
    shot("search-partial-error")
    print("PASS native search tap, independently arriving results, stable groups, separate pagination, back and partial failure")

    while screens.state.kind~="home" do
        assert(not screens.view.nav)
        tap(focusByText("‹"))
    end
    tap(screens.view.nav_buttons[2])
    assert(screens.state.kind=="mine")
    screens:login()
    dialog=UIManager._window_stack[#UIManager._window_stack].widget
    assert(dialog.getFields and #dialog.input_fields==2 and dialog.input_fields[2].text_type=="password")
    dialog.input_fields[1]:setText("alpha"); dialog.input_fields[2]:setText("synthetic-password")
    dialog.buttons[1][2].callback()
    for _,window in ipairs(UIManager._window_stack) do assert(window.widget~=dialog) end
    await(function() return app.session.state and app.session.state.uid=="alpha" end)
    screens:favorites()
    await(function() return screens.state.page and screens.state.folder_id end)
    assert(screens.state.folder_id=="alpha-shelf-α" and #screens.state.page.items==1)
    shot("favorites")
    tap(focusByText("文库小说"))
    await(function() return screens.state.source=="wenku" and screens.state.page end)
    assert(#screens.state.page.items==0 and not screens.state.error)
    screens:history("website")
    await(function() return screens.state.page end)
    assert(screens.state.page.items[1].last_read_at and not screens.state.page.items[1].website_chapter_id)
    shot("website-history")
    print("PASS native username/password login, custom favorite folders, empty wenku favorites and website history")

    local Identity=require("novelia.domain.identity")
    local web=api("getWebDetail",{Identity.book("web","web-0","kakuyomu")})
    local reading=app:context().reading
    app.preferences.preload=1
    screens:read(web,web.entries[3]) -- chapter 2, not the first chapter.
    await(function() return readerReady("web","chapter-2") end)
    local reader=readerReady("web","chapter-2")
    local second=reader.novelia.port.publication
    await(function() return reading:ready(web,web.entries[2],second.language) and reading:ready(web,web.entries[4],second.language) end,15)
    assert(reading:progress(web.ref).entry_id=="chapter-2","prefetch changed the reading chapter")
    app.preferences.preload=0; app.pool:cancelGroup("prefetch")
    reader.rolling:onGotoPage(3)
    local pointer=reader.document:getXPointer()
    shot("web-reader")
    reader:onClose()
    assert(reading:removeEntry(web.ref,"chapter-2"))
    assert(reading:progress(web.ref).entry_id=="chapter-2")
    screens:continueBook(web)
    await(function() return readerReady("web","chapter-2") end)
    reader=readerReady("web","chapter-2")
    assert(reader.document:getXPointer()==pointer,"deleted download did not reacquire the saved chapter and exact file version")
    print("PASS bidirectional prefetch leaves progress unchanged; deleted web download reacquires chapter 2 and exact XPointer")

    local Board=require("novelia.ui.board")
    local original_paint=Board.paintTo
    local transition,flashes=false,0
    Board.paintTo=function(self,...)
        if transition then flashes=flashes+1 end
        return original_paint(self,...)
    end
    reader.rolling:onGotoPercent(100)
    UIManager:forceRePaint(); transition=true
    reader.rolling:onGotoViewRel(1)
    await(function() return readerReady("web","chapter-3") end)
    reader=readerReady("web","chapter-3")
    assert(reader.rolling.current_page==1,"forward boundary reused an old page position")
    transition=false
    assert(flashes==0,"book shelf was repainted during cached chapter transition")
    UIManager:forceRePaint(); transition=true
    reader.rolling:onGotoViewRel(-1)
    await(function() return readerReady("web","chapter-2") end)
    reader=readerReady("web","chapter-2")
    assert(reader.rolling.current_page==reader.document:getPageCount(),"backward boundary did not open previous chapter's last page")
    transition=false; Board.paintTo=original_paint
    assert(flashes==0,"underlying tabs flashed during backward transition")
    print("PASS real ReaderRolling boundaries: next first page, previous last page, no underlying tab repaint")
    reader:onClose()

    local wenku=api("getWenkuDetail",{Identity.book("wenku","wenku-0")})
    screens:read(wenku,wenku.entries[1])
    await(function() return readerReady("wenku") end)
    reader=readerReady("wenku")
    reader.rolling:onGotoPage(3); pointer=reader.document:getXPointer()
    shot("wenku-reader"); reader:onClose()
    assert(reading:removeEntry(wenku.ref,wenku.entries[1].id))
    screens:continueBook(wenku)
    await(function() return readerReady("wenku") end)
    reader=readerReady("wenku")
    assert(reader.document:getXPointer()==pointer,"wenku exact resume after file removal failed")
    reader:onClose()
    assert(app:logout())
    require("novelia.infra.http")._send=function() error("offline UI must not request network") end
    screens:history("local")
    local history=reading.store:get("history/index")
    assert(history[web.ref.storage_key] and history[wenku.ref.storage_key])
    screens:downloads(); shot("downloads")
    screens:continueBook(wenku)
    await(function() return readerReady("wenku") end)
    readerReady("wenku"):onClose()
    print("PASS official-volume contract path, deletion recovery and logged-out offline library for both kinds")
    complete=true
end)
resume=function()
    local success,err=coroutine.resume(scenario)
    if not success then io.stderr:write(debug.traceback(scenario,tostring(err)).."\n"); UIManager:quit(1)
    elseif coroutine.status(scenario)=="dead" then UIManager:quit(complete and 0 or 1) end
end
plugin:launch()
UIManager:scheduleIn(0.1,resume)
UIManager:run()
assert(complete,"native UI flow suite did not complete")
