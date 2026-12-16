-- Stage 1 native load check: the real PluginLoader finds kovelia.koplugin, every module under
-- kovelia/ loads from the plugin path, the shell registers its menu, nothing is written to the
-- v0.1 data directory, and (when ESJReader is installed next to it) both plugins' native layers
-- work in the requested load order: KVL_ORDER=esj-first or kvl-first.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local source = assert(os.getenv("KOVELIA_SOURCE_DIR"))
local evidence = assert(os.getenv("KOVELIA_EVIDENCE_DIR"))
local order = os.getenv("KVL_ORDER") or "kvl-first"
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
G_reader_settings:saveSetting("extra_plugin_paths", {evidence .. "/plugins"})
local Device = require("device")
require("document/canvascontext"):init(Device)
local lfs = require("libs/libkoreader-lfs")
local DataStorage = require("datastorage")
local Loader = require("pluginloader")

local loaded = {}
for _, item in ipairs(Loader:loadPlugins()) do loaded[item.name] = item end
local found = assert(loaded.kovelia, "PluginLoader did not load kovelia")
assert(found.path:match("kovelia%.koplugin$"), "unexpected plugin directory " .. tostring(found.path))
assert(not package.path:find(source, 1, true) or package.path:find(found.path, 1, true), "source tree leaked onto package.path")

local registered
local ok, plugin = Loader:createPluginInstance(found, {ui = {menu = {registerToMainMenu = function(_, p) registered = p end}}})
assert(ok and registered == plugin, "plugin did not register its menu")
local items = {}
plugin:addToMainMenu(items)
assert(items.kovelia and items.kovelia.text == "Kovelia", "menu entry missing")

-- Module closure: every Lua file under kovelia/ is required through the plugin path.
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
    local ok_mod, mod = pcall(require, name)
    assert(ok_mod, name .. ": " .. tostring(mod))
    assert(type(mod) == "table", name .. " must return a table")
end

local function kovelia_native()
    local Zlib = require("kovelia.core.infra.zlib_stream")
    local Hash = require("kovelia.core.infra.hash")
    local Telemetry = require("kovelia.core.infra.telemetry")
    local PosixIpc = require("kovelia.core.worker.posix_ipc")
    local body = string.rep("Kovelia 共存测试 ", 400)
    assert(Zlib.decompress(assert(Zlib.compress(body, "gzip")), {encoding = "gzip"}) == body, "kovelia gzip")
    assert(Hash.sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "kovelia sha256")
    assert(Telemetry.monotonicNow() > 0 and PosixIpc.ignoreSigpipe(), "kovelia clock/signal")
end
local esj_checked = false
local function esj_native()
    if not loaded.esjzone then return end
    local Zlib = require("esjzone.infra.zlib_stream")
    local Hash = require("esjzone.infra.hash")
    local body = string.rep("ESJ coexistence ", 400)
    assert(Zlib.decompress(assert(Zlib.compress(body, "gzip")), {encoding = "gzip"}) == body, "esj gzip")
    assert(Hash.sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "esj sha256")
    assert(require("esjzone.infra.telemetry").monotonicNow() > 0, "esj clock")
    assert(require("esjzone.worker.posix_ipc").ignoreSigpipe(), "esj signal")
    esj_checked = true
end
if order == "esj-first" then esj_native(); kovelia_native() else kovelia_native(); esj_native() end

assert(not lfs.attributes(DataStorage:getDataDir() .. "/novelia"), "v0.1 data directory was created")
print(string.format("PASS kovelia load: %d modules, order=%s, esjreader=%s", #modules, order,
    esj_checked and "checked" or "absent"))
os.exit(0)
