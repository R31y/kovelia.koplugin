-- Run native screen scenarios in KOReader's event loop, with a separate Linux data root and server.
-- luacheck: globals G_defaults G_reader_settings
local ffi = require("ffi")
ffi.cdef("int setenv(const char *name, const char *value, int overwrite);")
local pipe = assert(io.popen("mktemp -d"))
local home = assert(pipe:read("*l"))
pipe:close()
ffi.C.setenv("KO_HOME", home, 1)
require("setupkoenv")
local root, evidence = assert(os.getenv("KOVELIA_SOURCE_DIR")), assert(os.getenv("KOVELIA_EVIDENCE_DIR"))
package.path = root .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(home .. "/settings.reader.lua")
G_reader_settings:saveSetting("extra_plugin_paths", {evidence .. "/plugins"})
G_reader_settings:saveSetting("language", "zh_CN")
G_reader_settings:saveSetting("virtual_keyboard_enabled", true)
require("gettext").changeLang("zh_CN")
local Device = require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")
local UIManager = require("ui/uimanager")
local Geom = require("ui/geometry")
local Event = require("ui/event")
local socket, http, json = require("socket"), require("socket.http"), require("rapidjson")
local H = {manager = UIManager, screen = Device.screen}
local base

function H.ctl(params)
    local _, status = http.request(base .. "/__ctl", json.encode(params))
    assert(status == 200, "loopback control: " .. params.op)
end
function H.log() return json.decode((http.request(base .. "/__ctl/state"))).log end
function H.site(user) return json.decode((http.request(base .. "/__ctl/state"))).users[user] end
function H.wait(predicate, message)
    local deadline = socket.gettime() + 15
    while not predicate() do
        assert(socket.gettime() < deadline, "timeout: " .. message)
        coroutine.yield()
    end
    UIManager:forceRePaint()
end
function H.call(start)
    local ready, value, err
    start(function(v, e) ready, value, err = true, v, e end)
    H.wait(function() return ready end, "service callback")
    return assert(value, err and err.code)
end
function H.top()
    return UIManager._window_stack[#UIManager._window_stack].widget
end
function H.find(predicate)
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if predicate(widget) then return widget end
    end
end
function H.confirm(yes)
    local dialog = H.top()
    local function button(widget)
        if widget.callback and widget.text == (yes and dialog.ok_text or dialog.cancel_text) then return widget end
        for _, child in ipairs(widget) do
            local found = button(child)
            if found then return found end
        end
    end
    H.tap((assert(button(dialog), "confirmation button not found")))
end
function H.reader()
    local ReaderUI = require("apps/reader/readerui")
    H.wait(function() return ReaderUI.instance and H.plugin.port().ready and not H.screens:hasOpenWindows() end, "ReaderReady")
    return ReaderUI.instance
end
function H.login()
    local login = H.input()
    login.input_fields[1]:setText("alice")
    login.input_fields[2]:setText("pw-a")
    login.button_table:getButtonById("submit").callback()
    H.wait(function() return H.app.session:isSignedIn() and H.top() == H.screens.root end, "sign-in")
end
function H.input() return assert(H.find(function(w) return w._input_widget and w.button_table end), "input not shown") end
function H.tap(widget, gesture)
    local d = assert(widget and widget.dimen, "target missing")
    UIManager:sendEvent(Event:new("Gesture", {ges = gesture or "tap", time = require("ui/time").now(),
        pos = Geom:new{x = d.x + math.floor(d.w / 2), y = d.y + math.floor(d.h / 2), w = 0, h = 0}}))
    UIManager:forceRePaint()
end
function H.page(title)
    local view = H.top()
    assert(not title or view.title == title, "expected " .. tostring(title) .. ", got " .. tostring(view.title))
    H.wait(function() return not view.loading end, "loading " .. tostring(view.title))
    return view
end
function H.pick(label, gesture)
    local menu = H.top()
    for i, row in ipairs(menu.rows) do
        if row.text == label then
            menu:goToIndex(i)
            UIManager:forceRePaint()
            local widget = menu._entry_of[i].widget
            H.tap(widget, gesture)
            if gesture == "hold" then H.tap(widget, "hold_release") end
            return
        end
    end
    error("missing choice " .. label)
end
function H.choose(view, key, label)
    H.tap(view.filter_buttons[key])
    H.wait(function() return H.top() ~= view end, "choices: " .. key)
    H.pick(label)
end
function H.submit(text)
    -- A search page with a history shows that first.
    if H.top().title_button then H.tap(H.top().title_button) end
    local dialog = H.input()
    assert(dialog:isKeyboardVisible(), "keyboard must open immediately")
    dialog:setInputText(text)
    dialog.button_table:getButtonById("submit").callback()
    UIManager:forceRePaint()
end

-- Count real account-file operations, excluding KOReader's own resources and native SQLite I/O.
function H.measureShelf()
    local data_dir = H.app.data_dir
    local function count(api, name)
        local original, calls = api[name], 0
        api[name] = function(path, ...)
            if type(path) == "string" and path:sub(1, #data_dir) == data_dir then calls = calls + 1 end
            return original(path, ...)
        end
        return function() api[name] = original; return calls end
    end
    local stat, open = count(H.app.library.lfs, "attributes"), count(io, "open")
    return function()
        local stats, opens = stat(), open()
        assert(stats == 0 and opens == 0, string.format("shelf stats=%d opens=%d", stats, opens))
    end
end

function H.shelfRatio(view, ref)
    if view.lead and view.lead.book.ref.key == ref.key then return view.lead.book.ratio or 0 end
    for _, book in ipairs(view.books) do
        if book.ref.key == ref.key then return book.ratio or 0 end
    end
    error("missing shelf card: " .. ref.key)
end

function H.run(scenario)
    local port_file = evidence .. "/novelia.port"
    local proc = assert(io.popen(string.format("python3 %q %q >%q 2>&1 & echo $!", root .. "/spec/helpers/novelia_server.py",
        port_file, evidence .. "/novelia.log")))
    local pid = assert(tonumber(proc:read("*l")))
    proc:close()
    local function start()
        local port
        for _ = 1, 150 do
            local file = io.open(port_file, "r")
            if file then port = tonumber(file:read("*a")); file:close() end
            if port then break end
            socket.sleep(0.05)
        end
        base = "http://127.0.0.1:" .. assert(port, "server did not start")
        ffi.C.setenv("KOVELIA_TEST_MODE", "1", 1)
        ffi.C.setenv("KOVELIA_TEST_ORIGIN", base, 1)
        H.ctl{op = "ui_catalog"}
        for _, plugin in ipairs(require("pluginloader"):loadPlugins()) do
            if plugin.name == "kovelia" then H.plugin = plugin end
        end
        assert(H.plugin, "plugin not loaded")
        assert(not package.loaded["kovelia.ui.screens"], "screens initialized before opening the plugin")
        H.plugin:onKoveliaOpen()
        H.app, H.screens = H.plugin.app(), H.plugin:screens()
        -- The isolated worker accepts its explicit loopback origin; production cover keys require HTTPS.
        H.app.covers.key_of = require("kovelia.core.infra.hash").sha256
        H.page("发现")
        scenario(H)
    end
    local co, failure = coroutine.create(start)
    local function tick()
        local ok, err = coroutine.resume(co)
        if not ok then failure = debug.traceback(co, type(err) == "table" and err.code or tostring(err)) end
        if not ok or coroutine.status(co) == "dead" then UIManager:quit(0); return end
        UIManager:scheduleIn(0.02, tick)
    end
    H.host = require("ui/widget/container/widgetcontainer"):new{dimen = Device.screen:getSize():copy(), covers_fullscreen = true}
    UIManager:show(H.host)
    UIManager:scheduleIn(0.05, tick)
    local success, err = pcall(UIManager.run, UIManager)
    if H.app then H.app.bus:shutdown(); H.app:close() end
    os.execute("kill " .. pid .. "; rm -rf '" .. home .. "'")
    assert(success, err)
    assert(not failure and coroutine.status(co) == "dead", failure or "scenario stopped")
    os.exit(0)
end
return H
