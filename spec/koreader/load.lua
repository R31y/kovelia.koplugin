-- Stage 1 native load check.
-- 1. With ESJ_SOURCE_DIR set, the native layers of both plugins are first loaded in the order given by
--    KVL_ORDER (esj-first | kvl-first) in this fresh process, before PluginLoader runs ESJReader's
--    main.lua, and each side is asserted to be unloaded when the other loads first.
-- 2. The real PluginLoader then loads kovelia.koplugin (and ESJReader when installed); every module under
--    kovelia/ must resolve to a file inside the plugin directory, the shell registers its menu, and the
--    v0.1 data directory is never created.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local source = assert(os.getenv("KOVELIA_SOURCE_DIR"))
local evidence = assert(os.getenv("KOVELIA_EVIDENCE_DIR"))
local esj_dir = os.getenv("ESJ_SOURCE_DIR")
esj_dir = esj_dir ~= "" and esj_dir or nil
local order = os.getenv("KVL_ORDER") or "kvl-first"
assert(order == "kvl-first" or order == "esj-first", "KVL_ORDER must be kvl-first or esj-first")
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
G_reader_settings:saveSetting("extra_plugin_paths", {evidence .. "/plugins"})
local Device = require("device")
require("document/canvascontext"):init(Device)
local lfs = require("libs/libkoreader-lfs")
local DataStorage = require("datastorage")
local Loader = require("pluginloader")

local KVL_NATIVE = {"kovelia.core.infra.zlib_stream", "kovelia.core.infra.hash", "kovelia.core.infra.telemetry",
    "kovelia.core.worker.posix_ipc"}
local ESJ_NATIVE = {"esjzone.infra.zlib_stream", "esjzone.infra.hash", "esjzone.infra.telemetry", "esjzone.worker.posix_ipc"}
local SHA_ABC = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
local function unloaded(names, who)
    for _, name in ipairs(names) do assert(package.loaded[name] == nil, who .. " module already loaded: " .. name) end
end
local function exercise(prefix, label)
    local Zlib = require(prefix .. "infra.zlib_stream")
    local body = string.rep(label .. " 共存测试 ", 400)
    assert(Zlib.decompress(assert(Zlib.compress(body, "gzip")), {encoding = "gzip"}) == body, label .. " gzip")
    assert(require(prefix .. "infra.hash").sha256("abc") == SHA_ABC, label .. " sha256")
    assert(require(prefix .. "infra.telemetry").monotonicNow() > 0, label .. " clock")
    assert(require(prefix .. "worker.posix_ipc").ignoreSigpipe(), label .. " SIGPIPE")
end

if esj_dir then
    local saved = package.path
    package.path = source .. "/?.lua;" .. esj_dir .. "/?.lua;" .. saved
    if order == "esj-first" then
        unloaded(KVL_NATIVE, "kovelia"); unloaded(ESJ_NATIVE, "esj")
        exercise("esjzone.", "ESJ")
        unloaded(KVL_NATIVE, "kovelia")
        exercise("kovelia.core.", "Kovelia")
    else
        unloaded(ESJ_NATIVE, "esj"); unloaded(KVL_NATIVE, "kovelia")
        exercise("kovelia.core.", "Kovelia")
        unloaded(ESJ_NATIVE, "esj")
        exercise("esjzone.", "ESJ")
    end
    -- Both sides keep working after the other one has declared its prototypes.
    exercise("esjzone.", "ESJ"); exercise("kovelia.core.", "Kovelia")
    package.path = saved
end
local native_checked = esj_dir ~= nil

local loaded = {}
for _, item in ipairs(Loader:loadPlugins()) do loaded[item.name] = item end
local found = assert(loaded.kovelia, "PluginLoader did not load kovelia")
assert(found.path:match("kovelia%.koplugin$"), "unexpected plugin directory " .. tostring(found.path))
if esj_dir then assert(loaded.esjzone, "ESJReader was installed but PluginLoader did not load it") end

local registered
local ok, plugin = Loader:createPluginInstance(found, {ui = {menu = {registerToMainMenu = function(_, p) registered = p end}}})
assert(ok and registered == plugin, "plugin did not register its menu")
local items = {}
plugin:addToMainMenu(items)
assert(items.kovelia and items.kovelia.text == "Kovelia", "menu entry missing")

-- Module closure: every Lua file under kovelia/ loads, and resolves to a file inside the plugin directory.
local modules = {}
local function walk(dir, prefix)
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then
            local full = dir .. "/" .. name
            if lfs.attributes(full, "mode") == "directory" then walk(full, prefix .. name .. ".")
            elseif name:match("%.lua$") then modules[#modules + 1] = prefix .. name:sub(1, -5) end
        end
    end
end
walk(found.path .. "/kovelia", "kovelia.")
table.sort(modules)
for _, name in ipairs(modules) do
    local resolved = package.searchpath(name, package.path)
    assert(resolved and resolved:sub(1, #found.path + 1) == found.path .. "/", name .. " resolves outside the plugin: " .. tostring(resolved))
    local ok_mod, mod = pcall(require, name)
    assert(ok_mod, name .. ": " .. tostring(mod))
    assert(type(mod) == "table", name .. " must return a table")
end

-- Without ESJReader the native smoke test runs on the modules just loaded from the plugin path.
if not native_checked then exercise("kovelia.core.", "Kovelia") end
assert(not lfs.attributes(DataStorage:getDataDir() .. "/novelia"), "v0.1 data directory was created")
print(string.format("PASS kovelia load: %d modules from %s, order=%s, esjreader=%s", #modules, found.path, order,
    esj_dir and "loaded-and-checked" or "absent"))
os.exit(0)
