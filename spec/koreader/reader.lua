-- Stage 4 native end-to-end reading in a real ReaderUI/CREngine with the production plugin (loaded by
-- PluginLoader, as KOReader does), the production worker tasks and the loopback Novelia:
--   E1  click a chapter -> ReaderReady -> first repaint, prefetch miss and hit
--   E2  turn past the end into the next chapter: prefetch hit, miss; jump inside a downloaded volume
--       (no reload); turn into the next volume (reload); turn back into the previous chapter's end
--   E3  switch the reading language in the reader, to a profile without and with a local file
--   P10 store calls: opening ≤ 1 lookup, menu build 0, page turns 0
--   ARCHITECTURE 7: a manual download stays queued across suspend and finishes after resume
--   coexistence: a foreign EPUB is never looked up or hooked (run with ESJ_SOURCE_DIR in both orders)
-- Timings and counters go to KOVELIA_RESULT_FILE.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local source = assert(os.getenv("KOVELIA_SOURCE_DIR"))
local evidence = assert(os.getenv("KOVELIA_EVIDENCE_DIR"))
local lfs = require("libs/libkoreader-lfs")
local root_case = os.getenv("KOVELIA_READER_ROOT")
local result_file = not root_case and os.getenv("KOVELIA_RESULT_FILE")
if not root_case then
    local function link_resources(runtime, dest)
        assert(lfs.mkdir(dest))
        assert(lfs.mkdir(dest .. "/data"))
        -- DataStorage creates writable data/dict and data/tessdata alongside bundled styles.
        for _, item in ipairs({"luajit", "libs", "common", "frontend", "plugins", "resources", "fonts", "ffi", "jit", "l10n",
            "datastorage.lua", "defaults.lua", "setupkoenv.lua", "git-rev", "data/epub.css", "data/cr3.css", "data/cr3.ini", "data/hyph"}) do
            assert(lfs.link(runtime .. "/" .. item, dest .. "/" .. item, true))
        end
    end
    local function dot_runtime(tmp)
        local runtime = tmp .. "/runtime"
        link_resources(lfs.currentdir(), runtime)
        local guest = runtime .. "/kovelia/accounts/guest"
        assert(os.execute(string.format("mkdir -p %q", guest)) == 0)
        local db = require("lua-ljsqlite3/init").open(guest .. "/account.sqlite3", "rwc")
        db:exec("CREATE TABLE sentinel(value TEXT); INSERT INTO sentinel VALUES ('original')")
        db:close()
        assert(os.execute(string.format("cp -a %q %q", runtime .. "/kovelia", tmp .. "/original")) == 0)
        local sentinel = runtime .. "/same-as-w.epub"
        local f = assert(io.open(sentinel, "wb"))
        assert(f:write("original EPUB")); f:close()
        link_resources(runtime, tmp .. "/profile")
        return function()
            local check = assert(io.open(sentinel, "rb"))
            local bytes = check:read("*a")
            check:close()
            assert(bytes == "original EPUB", "dot overwrote the runtime EPUB sentinel")
            assert(os.execute(string.format("diff -r %q %q", runtime .. "/kovelia", tmp .. "/original")) == 0,
                "dot changed the runtime guest database or directory")
        end
    end
    -- Both DataStorage and the plugin cache their roots for the lifetime of a process.
    for _, name in ipairs({"dot", "slash", "link"}) do
        local pipe = assert(io.popen("mktemp -d"))
        local tmp = assert(pipe:read("*l"))
        assert(pipe:close())
        local home, cwd, check = tmp .. "/profile/", "."
        if name == "dot" then
            home, cwd, check = ".", tmp .. "/profile", dot_runtime(tmp)
        elseif name == "link" then
            home = tmp .. "/alias"
            assert(os.execute(string.format("mkdir %q && ln -s profile %q", tmp .. "/profile", home)) == 0)
        end
        local rc = os.execute(string.format("cd %q && KO_HOME=%q KOVELIA_READER_ROOT=%s ./luajit %q", cwd, home, name, arg[0]))
        local ok, err = true
        if check then ok, err = pcall(check) end
        os.execute(string.format("rm -rf %q", tmp))
        assert(ok, err)
        assert(rc == 0, "reader root failed: " .. name)
        if check then print("PASS reader: review r14 dot profile isolated from runtime EPUB and guest database") end
    end
end
local esj_dir = os.getenv("ESJ_SOURCE_DIR")
esj_dir = esj_dir ~= "" and esj_dir or nil
local order = os.getenv("KVL_ORDER") or "kvl-first"
package.path = source .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(root_case == "dot" and "./settings.reader.lua"
    or evidence .. "/settings." .. (root_case or "reader") .. ".lua")
G_reader_settings:saveSetting("extra_plugin_paths", {evidence .. "/plugins"})
G_reader_settings:saveSetting("reader_font_face", "Noto Serif CJK SC")
local ffi = require("ffi")
pcall(ffi.cdef, "int setenv(const char *name, const char *value, int overwrite);")
local socket = require("socket")
local http = require("socket.http")
local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")

-- Loopback Novelia, then the plugin's test origin (read when the bus is created).
local port_file, pid_file = evidence .. "/novelia.port", evidence .. "/novelia.pid"
local base
if not root_case then
    os.execute(string.format("python3 %q %q >%q 2>&1 & echo $! > %q", source .. "/spec/helpers/novelia_server.py",
        port_file, evidence .. "/novelia.log", pid_file))
    local port
    for _ = 1, 100 do
        local f = io.open(port_file, "rb")
        if f then port = tonumber(f:read("*a")); f:close() end
        if port then break end
        socket.sleep(0.05)
    end
    assert(port, "loopback Novelia did not start")
    base = "http://127.0.0.1:" .. port
    ffi.C.setenv("KOVELIA_TEST_MODE", "1", 1)
    ffi.C.setenv("KOVELIA_TEST_ORIGIN", base, 1)
end
local function kill_server()
    local f = io.open(pid_file, "rb")
    local pid = f and tonumber(f:read("*a"))
    if f then f:close() end
    if pid then os.execute("kill " .. pid .. " >/dev/null 2>&1") end
end
local function ctl(op)
    local body = rapidjson.encode(op)
    local ok, code = http.request{url = base .. "/__ctl", method = "POST", source = ltn12.source.string(body),
        headers = {["Content-Type"] = "application/json", ["Content-Length"] = tostring(#body)}, sink = ltn12.sink.null()}
    assert(ok and code == 200, "control " .. tostring(op.op))
end
-- What the loopback site keeps as a user's reading progress of a work (nil when none).
local function server_history(user, key)
    local out = {}
    local ok, code = http.request{url = base .. "/__ctl/state", sink = ltn12.sink.table(out)}
    assert(ok and code == 200)
    local u = rapidjson.decode(table.concat(out)).users[user]
    local h = u and u.history and u.history[key]
    if h == nil or h == rapidjson.null then return nil end
    return type(h) == "table" and rapidjson.encode(h) or h
end
local function server_log()
    local out = {}
    local ok, code = http.request{url = base .. "/__ctl/state", sink = ltn12.sink.table(out)}
    assert(ok and code == 200)
    return rapidjson.decode(table.concat(out)).log
end

-- Coexistence: native layers in the requested order before PluginLoader runs either main.lua.
if esj_dir then
    local saved = package.path
    package.path = source .. "/?.lua;" .. esj_dir .. "/?.lua;" .. saved
    local first, second = "kovelia.core.", os.getenv("ESJ_NAME") .. "."
    if order == "esj-first" then first, second = second, first end
    for _, prefix in ipairs({first, second}) do
        for _, m in ipairs({"infra.zlib_stream", "infra.hash", "infra.telemetry", "worker.posix_ipc"}) do require(prefix .. m) end
    end
    package.path = saved
end

-- Application data on a Linux filesystem (the profile may sit on a Windows mount).
local DataStorage = require("datastorage")
local realpath = require("ffi/util").realpath
local data_root
if root_case then
    local raw = DataStorage:getDataDir()
    data_root = assert(realpath(raw))
    assert((root_case == "dot" and raw == "." and lfs.currentdir() == data_root)
        or (root_case == "slash" and raw == data_root .. "/")
        or (root_case == "link" and lfs.symlinkattributes(raw, "mode") == "link"))
else
    data_root = (os.getenv("KOVELIA_DATA_TMP") or "/tmp") .. "/kovelia-reader-" .. os.time() .. "-" .. math.random(1e6)
    -- KOReader keeps its own caches and sidecars under the data directory as well.
    os.execute("mkdir -p '" .. data_root .. "/cache' '" .. data_root .. "/history' '" .. data_root .. "/settings' '" .. data_root .. "/docsettings'")
    DataStorage.getDataDir = function() return data_root end
end

local Device = require("device")
require("document/canvascontext"):init(Device)
require("ui/bidi").setup("zh_CN")
require("ui/network/manager").isConnected = function() return true end
local UIManager = require("ui/uimanager")
local Event = require("ui/event")
local PluginLoader = require("pluginloader")
local ReaderUI = require("apps/reader/readerui")
local Telemetry = require("kovelia.core.infra.telemetry")
local Epub = require("kovelia.core.infra.epub_writer")
local ReaderPort = require("kovelia.core.koreader.reader_port")

-- A document CREngine cannot load is a failure of the suite, whatever the reader state looks like.
local load_errors = {}
do
    local logger = require("logger")
    local warn = logger.warn
    logger.warn = function(...)
        local text = table.concat((function(...) local t = {} for i = 1, select("#", ...) do t[i] = tostring(select(i, ...)) end return t end)(...), " ")
        if text:find("Cre error loading file", 1, true) then load_errors[#load_errors + 1] = text end
        return warn(...)
    end
end

local K, esj_plugin
for _, p in ipairs(PluginLoader:loadPlugins()) do
    if p.name == "kovelia" then K = p end
    if p.name == os.getenv("ESJ_NAME") then esj_plugin = p end
end
assert(K, "PluginLoader did not load kovelia")
assert(not esj_dir or esj_plugin, "ESJLeaf installed but not loaded")

local now = Telemetry.monotonicNow
local results = {order = esj_dir and order or "kovelia-only"}

-- Instrumentation: ReaderReady and the first repaint after it; store calls by name.
local ready_seq, ready_at, paint_at = 0, nil, nil
local original_ready = K.onReaderReady
K.onReaderReady = function(self, ...)
    local r = original_ready(self, ...)
    ready_seq, ready_at, paint_at = ready_seq + 1, now(), nil
    return r
end
local original_repaint = UIManager._repaint
UIManager._repaint = function(self, ...)
    local dirty = next(self._dirty) ~= nil
    local r = original_repaint(self, ...)
    if dirty and ready_at and not paint_at then paint_at = now() end
    return r
end
-- Review r6 P1-11: every store instance is counted (the class's _call), also the ones an account switch
-- opens later; label "account" unless registered otherwise. Statements actually executed against the
-- test's databases are logged with the store call they belong to.
local calls, sql_log = {}, {}
local store_labels = setmetatable({}, {__mode = "k"})
do
    local function pack(...) return {n = select("#", ...), ...} end
    local SqlStoreClass = require("kovelia.core.infra.sql_store")
    local class_call = SqlStoreClass._call
    local current_call
    SqlStoreClass._call = function(s, name, ...)
        calls[#calls + 1] = (store_labels[s] or "account") .. ":" .. name
        local prev = current_call
        current_call = name
        local r = pack(pcall(class_call, s, name, ...))
        current_call = prev
        if not r[1] then error(r[2], 0) end
        return unpack(r, 2, r.n)
    end
    local SQ3 = require("lua-ljsqlite3/init")
    local real_open = SQ3.open
    local function stmt_proxy(stmt, sql)
        local fresh = true
        local proxy
        proxy = setmetatable({}, {__index = function(_, k)
            local v = stmt[k]
            if type(v) ~= "function" then return v end
            return function(_, ...)
                if k == "step" and fresh then
                    fresh = false
                    sql_log[#sql_log + 1] = {call = current_call, text = tostring(sql):gsub("%s+", " "):sub(1, 60)}
                elseif k == "reset" then
                    fresh = true
                end
                -- Chained calls (s:clearbind():reset()) stay on the proxy, so a reused statement is counted.
                local r = pack(v(stmt, ...))
                if r[1] == stmt then r[1] = proxy end
                return unpack(r, 1, r.n)
            end
        end})
        return proxy
    end
    SQ3.open = function(path, ...)
        local conn = real_open(path, ...)
        -- Kovelia's databases only (KOReader's own, e.g. the statistics plugin's, are not counted).
        local own = data_root .. "/" .. require("kovelia.core.config").data_dir .. "/"
        if type(path) ~= "string" or path:sub(1, #own) ~= own then return conn end
        if type(conn) ~= "table" and type(conn) ~= "cdata" and type(conn) ~= "userdata" then return conn end
        return setmetatable({}, {__index = function(_, k)
            local v = conn[k]
            if type(v) ~= "function" then return v end
            return function(_, ...)
                local r = pack(v(conn, ...))
                if k == "prepare" then return stmt_proxy(r[1], (...)) end
                return unpack(r, 1, r.n)
            end
        end})
    end
end
local function count_store(store, label) if store then store_labels[store] = label end end
local function calls_since(mark)
    local out = {}
    for i = mark + 1, #calls do out[#out + 1] = calls[i] end
    return out
end

local function wait_until(pred, timeout, what)
    local deadline = now() + (timeout or 20)
    while not pred() do
        assert(now() < deadline, "timed out: " .. tostring(what))
        coroutine.yield()
    end
end
local function sleep(seconds)
    local t = now() + seconds
    while now() < t do coroutine.yield() end
end
local function call(fn, what)
    local done, v, e = false, nil, nil
    fn(function(a, b) done, v, e = true, a, b end)
    wait_until(function() return done end, 60, what)
    return v, e
end

-- Starts an operation and waits until a reader is ready and painted. Returns ms to ReaderReady and
-- to the first repaint (the text is on screen and the reader takes input).
local function reader_open(start, what, foreign)
    local seq = ready_seq
    local t0 = now()
    start()
    wait_until(function() return ready_seq > seq and paint_at end, 60, what)
    if not foreign then
        local p = K.port()
        wait_until(function() return p.ready end, 10, what .. " capture")
    end
    return {ready_ms = (ready_at - t0) * 1000, interactive_ms = (paint_at - t0) * 1000}
end
local function controller() return assert(ReaderUI.instance).kovelia.reader_controller end
local function current_file() return ReaderUI.instance and ReaderUI.instance.document and ReaderUI.instance.document.file end
-- Members of an EPUB (name -> content for OPF and XHTML, true for the rest), read with libarchive.
local function epub_members(path)
    require("ffi/libarchive_h")
    local lib = ffi.loadlib("archive", "13")
    local ar, en = lib.archive_read_new(), lib.archive_entry_new()
    lib.archive_read_support_format_all(ar)
    lib.archive_read_support_filter_all(ar)
    assert(lib.archive_read_open_filename(ar, path, 262144) == 0, "open " .. path)
    local out, buf = {}, ffi.new("char[65536]")
    while lib.archive_read_next_header2(ar, en) == 0 do
        local name = ffi.string(lib.archive_entry_pathname(en))
        if name:match("%.opf$") or name:match("%.xhtml$") then
            local chunks = {}
            while true do
                local n = tonumber(lib.archive_read_data(ar, buf, 65536))
                if n <= 0 then break end
                chunks[#chunks + 1] = ffi.string(buf, n)
            end
            out[name] = table.concat(chunks)
        else
            out[name] = true
        end
    end
    lib.archive_read_close(ar); lib.archive_free(ar); lib.archive_entry_free(en)
    return out
end

local function native_sidecars(app)
    local util = require("util")
    local DocSettings = require("docsettings")
    local function new_foreign(name, dir)
        local path = (dir or evidence) .. "/" .. name .. "-" .. os.time() .. ".epub"
        assert(Epub.build{path = path, title = name, language = "zh-CN", source_url = "https://example.com/", book_id = name,
            revision = "1", chapters = {{chapter_key = "1", title = name, xhtml = string.rep("<p>" .. name .. "正文。</p>", 100)}}})
        return path
    end
    local function saved_md5(path) return DocSettings:open(path):readSetting("partial_md5_checksum") end
    local function slurp(path) local f = io.open(path, "rb"); if not f then return nil end; local s = f:read("*a"); f:close(); return s end
    local function arc_of(path) return data_root .. "/arc6/" .. util.partialMD5(path) .. ".lua" end
    os.execute("mkdir -p '" .. data_root .. "/arc6'")
    G_reader_settings:saveSetting("document_metadata_arc_folder", data_root .. "/arc6")
    G_reader_settings:saveSetting("document_metadata_arc_on_closing", true)
    local function publish(name, staged_path, account)
        local staged = staged_path or new_foreign(name)
        local bytes = slurp(staged)
        return assert(app.library:commitPublication(account or app:account(), {book_key = "web:hameln:900", kind = "chapter",
            family_key = staged_path and name or "1", profile_key = "zh", title = name, chapters = {{chapter_id = "1", title = name}}, pinned = true},
            staged, require("kovelia.core.infra.hash").sha256(bytes), #bytes))
    end
    local fm = require("apps/filemanager/filemanager")
    local BookList = require("ui/widget/booklist")
    local function open(path, foreign)
        reader_open(function() fm:openFile(path) end, "native " .. path, foreign)
        assert(current_file() == path)
        return ReaderUI.instance
    end
    local function close()
        ReaderUI.instance:onClose()
        sleep(0.2)
    end
    local function open_owned(path)
        local md5, arc = ReaderUI.md5_checksum, ReaderUI.arc_settings_data
        local get, lookups = DocSettings.getSettingsArcFile, 0
        DocSettings.getSettingsArcFile = function(digest, check, ...)
            if check then lookups = lookups + 1 end
            return get(digest, check, ...)
        end
        reader_open(function()
            fm:openFile(path)
            assert(lookups == 0, "X skips native archive lookup and recovery prompt: " .. path)
            assert(not BookList.hasBookInfoCache(path) and not BookList.hasBookBeenOpened(path),
                "opened override ends before deferred open without populating the cache")
        end, "native X with external archive", true)
        DocSettings.getSettingsArcFile = get
        assert(lookups == 0 and current_file() == path)
        assert(ReaderUI.md5_checksum == md5 and ReaderUI.arc_settings_data == arc, "X leaves class state intact")
        return ReaderUI.instance
    end
    local function copy_of(path)
        local copy = data_root .. "/same-as-w.epub"
        assert(util.writeToFile(assert(slurp(path)), copy))
        return copy
    end
    local function check_bookmark(ui, page, original)
        assert(ui.document:getCurrentPage() == page and ui.annotation.annotations[1]
            and ui.annotation.annotations[1].page == original.annotations[1].page, "restored page and bookmark: " .. ui.document.file)
    end
    local original_location = G_reader_settings:readSetting("document_metadata_folder")
    local saved_pagemap = G_reader_settings:readSetting("pagemap_chars_per_synthetic_page")
    G_reader_settings:saveSetting("pagemap_chars_per_synthetic_page", 1000)
    local other = app:_openAccount("other")
    local function check_location(location)
        G_reader_settings:saveSetting("document_metadata_folder", location)
        ReaderUI.md5_checksum = nil
        do
            local outside = evidence .. "/" .. (root_case or "absolute") .. "/kovelia/accounts/guest/files"
            assert(util.makePath(outside))
            local y = assert(realpath(new_foreign("status-y-" .. location, outside)))
            assert(not K.ownsFile(y), "an external accounts directory is not Kovelia's")
            require("apps/filemanager/filemanagerutil").saveSummary(y, {status = "reading"})
            assert(BookList.hasBookBeenOpened(y) and DocSettings:open(y).data.summary and not saved_md5(y))
            local x = publish("status-x-" .. location)
            local xm, ym = util.partialMD5(x.path), util.partialMD5(y)
            assert(xm ~= ym and not ReaderUI.md5_checksum)
            local native = assert(realpath(x.path))
            assert(not DocSettings:hasSidecarFile(native))
            open(native, true)
            close()
            assert(saved_md5(native) == xm)
            local arc = arc_of(x.path)
            local kept = "return {doc_props = {title = 'previous'}, metadata_arc = {}}\n"
            assert(util.writeToFile(kept, arc))
            open(y, true)
            close()
            assert(saved_md5(y) == ym, "status-only Y records its own MD5 after X")
            assert(DocSettings.openSettingsFile(arc_of(y)).data.partial_md5_checksum == ym and slurp(arc) == kept,
                "Y archived under its own MD5 without overwriting X archive")
            assert(os.remove(arc))
        end
        do
            local y = new_foreign("owned-y-" .. location)
            local ui = open(y, true)
            ui.rolling:onGotoPage(2)
            ui.bookmark:toggleBookmark(2)
            close()
            local own = DocSettings:open(y).data
            local custom = DocSettings.openSettingsFile()
            custom.data = {doc_props = own.doc_props, custom_props = {title = "Y only"}}
            assert(custom:flushCustomMetadata(y))
            local w = new_foreign("archived-w-" .. location)
            ui = open(w, true)
            local css, pages = ui.typeset.css, ui.document:getPageCount()
            assert(ui.document.is_new and ui.document:hasPageMap() and ui.doc_settings.data.pagemap_chars_per_synthetic_page == 1000)
            ui.rolling:onGotoPage(3)
            ui.bookmark:toggleBookmark(3)
            close()
            local arc = arc_of(w)
            assert(os.execute("touch -d '2 minutes ago' '" .. arc .. "'") == 0)
            DocSettings.saveSettingsArcFile(DocSettings:open(w), nil, true)
            local before, backup = assert(slurp(arc)), assert(slurp(arc .. ".old"))
            local original = DocSettings.openSettingsFile(arc).data
            assert(original.annotations[1] and original.last_xpointer)
            DocSettings:open(w):purge()
            BookList.resetBookInfoCache(w)
            assert(not DocSettings:hasSidecarFile(w))
            local function intact()
                assert(slurp(arc) == before and slurp(arc .. ".old") == backup, "W archive and backup untouched")
            end
            for _, first in ipairs({"A", "B"}) do
                local family = "unread-" .. location .. first
                local a = publish(family, copy_of(w))
                local b = publish(family, copy_of(w), other)
                assert(a.path ~= b.path and arc_of(a.path) == arc and arc_of(b.path) == arc)
                assert(not DocSettings:hasSidecarFile(a.path) and not DocSettings:hasSidecarFile(b.path), "unread accounts have no sidecar")
                local removed, x = a, b
                local retired, survivor = app:account(), other
                if first == "B" then removed, x, retired, survivor = b, a, other, app:account() end
                assert(app.library:_retire(retired, removed))
                local row, err = retired:getPublication(removed.pub_id)
                assert(not row and not err, "unread retirement removes the record: " .. first)
                local mode, _, errno = lfs.attributes(removed.path, "mode")
                assert(not mode and errno == 2, "unread retirement unlinks the file: " .. first)
                local kept = assert(survivor:getPublication(x.pub_id))
                assert(not kept.archived and kept.path == x.path and lfs.attributes(x.path, "mode") == "file", "surviving account keeps X")
                local native = assert(realpath(x.path))
                assert(not DocSettings:hasSidecarFile(native), "surviving X still has no sidecar")
                BookList.resetBookInfoCache(native)
                local mark = #sql_log
                ui = open_owned(native)
                assert(K.ownsFile(native) and native == x.path, "native and stored publication paths agree")
                local attached = K.port().publication
                if first == "A" then
                    assert(not attached and not controller():attached(), "other account X is not attached")
                else
                    assert(attached and attached.pub_id == x.pub_id and attached.path == native
                        and controller():attached() and K.port().ready, "current account X attached")
                    local alias = native:gsub("/files/", "/./files//")
                    assert(K.port():findPublication(alias) == attached, "dot spelling uses the same publication cache entry")
                    if root_case == "dot" then
                        assert(K.port():findPublication("." .. native:sub(#data_root + 1)) == attached, "relative Kindle path attaches to X")
                    end
                end
                assert(#sql_log == mark + 1 and sql_log[mark + 1].call == "findPublicationByPath", "P10: one native publication query")
                assert(app.library:_retire(survivor, x))
                local protected = survivor:getPublication(x.pub_id)
                assert(protected and protected.archived and lfs.attributes(native, "mode") == "file", "open X is protected")
                assert(ui.document.is_new and #ui.annotation.annotations == 0, "X is a new document")
                assert(ui.document:hasPageMap() and ui.doc_settings.data.pagemap_chars_per_synthetic_page == 1000
                    and ui.typeset.css == css and ui.document:getPageCount() == pages, "X matches W first-open pagination and style")
                close()
                intact()
                -- A real hash sidecar is shared by KOReader; test recovery with no active copy.
                DocSettings:open(x.path):purge()
            end
            ui = open(y, true)
            check_bookmark(ui, 2, own)
            close()
            local saved = DocSettings:open(y).data
            assert(saved.partial_md5_checksum == util.partialMD5(y) and saved.last_xpointer == own.last_xpointer)
            assert(DocSettings.openSettingsFile(DocSettings:findCustomMetadataFile(y)).data.custom_props.title == "Y only")
            intact()
            publish("still-unread-" .. location, copy_of(w))
            reader_open(function()
                fm:openFile(w)
                local dialog = UIManager:getTopmostVisibleWidget()
                assert(dialog.ok_callback and not ReaderUI.instance, "external W still offers archive recovery")
                dialog.ok_callback()
                UIManager:close(dialog)
            end, "W restores its own archive", true)
            check_bookmark(ReaderUI.instance, 3, original)
            close()
            assert(saved_md5(w) == util.partialMD5(w) and DocSettings:open(w).data.last_xpointer == original.last_xpointer)
            ReaderUI.arc_settings_data = nil
            check_bookmark(open(w, true), 3, original)
            close()
        end
        print("PASS reader: review r13 realpath, ownership, archives, accounts, retirement and P10: " .. (root_case or "absolute") .. " " .. location)
        if root_case == "link" then
            do
                local ffiUtil = require("ffi/util")
                local FileChooser = require("ui/widget/filechooser")
                local FileSearcher = require("apps/filemanager/filemanagerfilesearcher")
                local raw = DataStorage:getDataDir()
                local parent = assert(raw:match("^(.+)/[^/]+$"))
                local alias2 = parent .. "/alias2"
                if not lfs.symlinkattributes(alias2, "mode") then assert(lfs.link("profile", alias2, true)) end
                local function basename(path) return assert(path:match("[^/]+$")) end
                local function flat_find(scan_dir, prefix, name)
                    local prev_flat, prev_unsup = FileChooser.show_flat_view, FileChooser.show_unsupported
                    FileChooser.show_flat_view, FileChooser.show_unsupported = true, true
                    local dirs, files = {}, {}
                    FileChooser:getPathList(scan_dir, FileChooser:getCollate(), dirs, files)
                    FileChooser.show_flat_view, FileChooser.show_unsupported = prev_flat, prev_unsup
                    local found
                    for _, item in ipairs(files) do
                        if type(item) == "table" and type(item.path) == "string"
                            and item.path:sub(1, #prefix + 1) == prefix .. "/"
                            and item.path:sub(-#name - 1) == "/" .. name then
                            found = item.path
                            break
                        end
                    end
                    return assert(found, "flat browse missing " .. prefix .. " / " .. name)
                end
                local function search_find(scan_dir, prefix, name)
                    local prev_path, prev_str = FileSearcher.search_path, FileSearcher.search_string
                    FileSearcher.search_path, FileSearcher.search_string = scan_dir, "*"
                    local searcher = setmetatable({include_subfolders = true, case_sensitive = false, include_metadata = false},
                        {__index = FileSearcher})
                    local _, files = searcher:getList()
                    FileSearcher.search_path, FileSearcher.search_string = prev_path, prev_str
                    local found
                    for _, entry in ipairs(files) do
                        local f, fullpath = entry[1], entry[2]
                        if f == name and fullpath:sub(1, #prefix + 1) == prefix .. "/" then
                            found = fullpath
                            break
                        end
                    end
                    return assert(found, "recursive search missing " .. prefix .. " / " .. name)
                end

                local w_src = new_foreign("r14-alias-w-" .. location)
                local ui = open(w_src, true)
                ui.rolling:onGotoPage(3)
                ui.bookmark:toggleBookmark(3)
                close()
                local arc = arc_of(w_src)
                assert(os.execute("touch -d '2 minutes ago' '" .. arc .. "'") == 0)
                DocSettings.saveSettingsArcFile(DocSettings:open(w_src), nil, true)
                local arc_before, arc_old = assert(slurp(arc)), assert(slurp(arc .. ".old"))
                DocSettings:open(w_src):purge()
                BookList.resetBookInfoCache(w_src)

                local x_cur = publish("r14-alias-cur-" .. location, copy_of(w_src))
                local x_other = publish("r14-alias-other-" .. location, copy_of(w_src), other)
                local alias_cur = flat_find(parent, raw, basename(x_cur.path))
                assert(alias_cur:sub(1, #raw + 1) == raw .. "/" and alias_cur ~= x_cur.path and realpath(alias_cur) == x_cur.path,
                    "flat browse preserves alias prefix and resolves to pub.path")
                local search_cur = search_find(parent, raw, basename(x_cur.path))
                assert(search_cur == alias_cur and realpath(search_cur) == x_cur.path,
                    "recursive search preserves alias prefix and resolves to pub.path")
                local alias_other = flat_find(parent, raw, basename(x_other.path))
                assert(alias_other:sub(1, #raw + 1) == raw .. "/" and realpath(alias_other) == x_other.path)
                local alias2_cur = flat_find(alias2, alias2, basename(x_cur.path))
                assert(alias2_cur:sub(1, #alias2 + 1) == alias2 .. "/" and alias2_cur ~= x_cur.path and realpath(alias2_cur) == x_cur.path,
                    "second symlink flat browse resolves to pub.path")

                -- Known startup prefix maps without realpath; uncached second symlink falls back to dir realpath.
                local orig_realpath, rp_calls = ffiUtil.realpath, 0
                ffiUtil.realpath = function(p)
                    rp_calls = rp_calls + 1
                    return orig_realpath(p)
                end
                assert(K.canonicalOwned(x_cur.path) == x_cur.path and K.ownsFile(x_cur.path))
                assert(K.canonicalOwned(alias_cur) == x_cur.path and K.ownsFile(alias_cur))
                assert(rp_calls == 0, "known alias prefix resolves without realpath")
                ffiUtil.realpath = orig_realpath
                assert(K.canonicalOwned(alias2_cur) == x_cur.path and K.ownsFile(alias2_cur),
                    "uncached second symlink resolves via directory realpath fallback")

                -- Negative ownership controls: external same-name directory and prefix-similar sibling.
                local outside_dir = evidence .. "/r14-outside-" .. location .. "/kovelia/accounts/guest/files"
                assert(util.makePath(outside_dir))
                local ext_same = new_foreign("r14-ext-same-" .. location, outside_dir)
                assert(not K.canonicalOwned(ext_same) and not K.ownsFile(ext_same), "external accounts path is not owned")
                local similar_dir = data_root .. "/kovelia/accounts_similar/guest/files"
                assert(util.makePath(similar_dir))
                local ext_similar = new_foreign("r14-ext-sim-" .. location, similar_dir)
                local ext_similar_alias = raw .. ext_similar:sub(#data_root + 1)
                assert(not K.canonicalOwned(ext_similar) and not K.ownsFile(ext_similar)
                    and not K.canonicalOwned(ext_similar_alias) and not K.ownsFile(ext_similar_alias),
                    "prefix-similar directory outside /accounts/ boundary is not owned")

                -- Status-only external book Y for summary/archive isolation after alias X.
                local y_status = new_foreign("r14-alias-y-" .. location, outside_dir)
                require("apps/filemanager/filemanagerutil").saveSummary(y_status, {status = "reading"})
                assert(BookList.hasBookBeenOpened(y_status) and not saved_md5(y_status))

                ReaderUI.md5_checksum, ReaderUI.arc_settings_data = nil, nil
                BookList.resetBookInfoCache(alias_other)
                assert(not DocSettings:hasSidecarFile(alias_other))
                open_owned(alias_other)
                assert(not K.port().publication and not controller():attached(), "other account alias X is not attached")
                close()
                assert(slurp(arc) == arc_before and slurp(arc .. ".old") == arc_old, "other account alias X keeps archive intact")
                DocSettings:open(alias_other):purge()
                DocSettings:open(x_other.path):purge()

                BookList.resetBookInfoCache(alias_cur)
                assert(not DocSettings:hasSidecarFile(alias_cur))
                local mark = #sql_log
                ui = open_owned(alias_cur)
                local attached = K.port().publication
                assert(attached and attached.pub_id == x_cur.pub_id and attached.path == x_cur.path
                    and controller():attached() and K.port().ready, "current account alias X attached")
                assert(K.port():findPublication(x_cur.path) == attached
                    and K.port():findPublication(alias_cur) == attached
                    and K.port():findPublication(alias2_cur) == attached,
                    "canonical and alias spellings hit the same publication cache entry")
                assert(#sql_log == mark + 1 and sql_log[mark + 1].call == "findPublicationByPath",
                    "P10: native alias open uses at most one business SQL")
                assert(app.library:_retire(app:account(), x_cur))
                local open_row = app:account():getPublication(x_cur.pub_id)
                assert(open_row and open_row.archived and lfs.attributes(x_cur.path, "mode") == "file",
                    "open alias X is protected when retired via canonical path")
                ui.rolling:onGotoPage(2)
                ui.bookmark:toggleBookmark(2)
                close()
                assert(slurp(arc) == arc_before and slurp(arc .. ".old") == arc_old, "alias X leaves archive and backup intact")
                local own_alias = DocSettings:open(alias_cur).data

                open(y_status, true)
                close()
                assert(saved_md5(y_status) == util.partialMD5(y_status), "status-only Y saves its own MD5 after alias X")
                assert(DocSettings.openSettingsFile(arc_of(y_status)).data.partial_md5_checksum == util.partialMD5(y_status),
                    "Y archives under its own key after alias X")
                assert(slurp(arc) == arc_before and slurp(arc .. ".old") == arc_old, "Y archive does not touch X archive")

                ui = open(alias_cur)
                check_bookmark(ui, 2, own_alias)
                close()

                -- Second symlink native open also skips archive lookup and attaches.
                local x_s2 = publish("r14-alias2-" .. location, copy_of(w_src))
                local s2_path = flat_find(alias2, alias2, basename(x_s2.path))
                DocSettings:open(x_cur.path):purge()
                DocSettings:open(alias_cur):purge()
                BookList.resetBookInfoCache(s2_path)
                open_owned(s2_path)
                assert(K.port().publication and K.port().publication.pub_id == x_s2.pub_id and controller():attached(),
                    "second symlink attaches to current account publication")
                close()
                assert(slurp(arc) == arc_before and slurp(arc .. ".old") == arc_old)

                if location == "dir" then
                    -- Closed alias X with bookmark: canonical retire archives only, preserves file, alias sidecar & progress.
                    local Identity = require("kovelia.domain.identity")
                    local d1_book = Identity.book("web", "hameln", "901").key
                    local d1_staged = new_foreign("r14-dir-bm")
                    local d1_bytes = slurp(d1_staged)
                    local d1 = assert(app.library:commitPublication(app:account(), {book_key = d1_book, kind = "chapter",
                        family_key = "r14-dir-bm", profile_key = "zh", title = "r14-dir-bm",
                        chapters = {{chapter_id = "1", title = "r14-dir-bm"}}, pinned = true},
                        d1_staged, require("kovelia.core.infra.hash").sha256(d1_bytes), #d1_bytes))
                    local d1_alias = flat_find(parent, raw, basename(d1.path))
                    BookList.resetBookInfoCache(d1_alias)
                    ui = open_owned(d1_alias)
                    ui.rolling:onGotoPage(2)
                    ui.bookmark:toggleBookmark(2)
                    close()
                    local d1_sidecar = assert(DocSettings:findSidecarFile(d1_alias), "dir bookmark sidecar exists at alias path")
                    assert(d1_sidecar:find(raw, 1, true), "dir sidecar stored under alias path spelling")
                    local d1_saved = DocSettings:open(d1_alias).data
                    local prog_before_row = assert(app:account():getProgress(d1_book), "close checkpoint wrote progress row")
                    assert(prog_before_row.position and prog_before_row.position.pub_id == d1.pub_id)
                    local prog_before = rapidjson.encode(prog_before_row)
                    assert(app.library:_retire(app:account(), d1))
                    local d1_row = app:account():getPublication(d1.pub_id)
                    assert(d1_row and d1_row.archived and lfs.attributes(d1.path, "mode") == "file"
                        and lfs.attributes(d1_sidecar, "mode") == "file",
                        "dir alias bookmark protects closed X from canonical retire")
                    assert(rapidjson.encode(assert(app:account():getProgress(d1_book))) == prog_before,
                        "account DB progress record untouched by canonical retire")
                    ui = open(d1_alias)
                    check_bookmark(ui, 2, d1_saved)
                    close()

                    -- Closed alias X without bookmark: canonical retire removes file and alias dir sidecar.
                    local d2 = publish("r14-dir-plain", new_foreign("r14-dir-plain"))
                    local d2_alias = flat_find(parent, raw, basename(d2.path))
                    BookList.resetBookInfoCache(d2_alias)
                    ui = open_owned(d2_alias)
                    ui.rolling:onGotoPage(2)
                    close()
                    local d2_sidecar = assert(DocSettings:findSidecarFile(d2_alias), "dir plain sidecar exists at alias path")
                    assert(app.library:_retire(app:account(), d2))
                    assert(not app:account():getPublication(d2.pub_id) and not lfs.attributes(d2.path)
                        and not lfs.attributes(d2_sidecar),
                        "dir unbookmarked alias X deleted along with its alias sidecar")

                    -- Second uncached symlink: dir bookmark protection and unbookmarked sidecar cleanup.
                    local d3 = publish("r14-dir-s2-bm", new_foreign("r14-dir-s2-bm"))
                    local d3_s2 = flat_find(alias2, alias2, basename(d3.path))
                    BookList.resetBookInfoCache(d3_s2)
                    ui = open_owned(d3_s2)
                    ui.rolling:onGotoPage(2)
                    ui.bookmark:toggleBookmark(2)
                    close()
                    local d3_sidecar = assert(DocSettings:findSidecarFile(d3_s2))
                    local d3_saved = DocSettings:open(d3_s2).data
                    assert(app.library:_retire(app:account(), d3))
                    local d3_row = app:account():getPublication(d3.pub_id)
                    assert(d3_row and d3_row.archived and lfs.attributes(d3.path, "mode") == "file"
                        and lfs.attributes(d3_sidecar, "mode") == "file",
                        "second symlink dir bookmark protects closed X")
                    ui = open(d3_s2)
                    check_bookmark(ui, 2, d3_saved)
                    close()

                    local d4 = publish("r14-dir-s2-plain", new_foreign("r14-dir-s2-plain"))
                    local d4_s2 = flat_find(alias2, alias2, basename(d4.path))
                    BookList.resetBookInfoCache(d4_s2)
                    ui = open_owned(d4_s2)
                    ui.rolling:onGotoPage(2)
                    close()
                    local d4_sidecar = assert(DocSettings:findSidecarFile(d4_s2))
                    assert(app.library:_retire(app:account(), d4))
                    assert(not app:account():getPublication(d4.pub_id) and not lfs.attributes(d4.path)
                        and not lfs.attributes(d4_sidecar),
                        "second symlink unbookmarked dir X deleted along with its sidecar")
                end
                print("PASS reader: review r14 alias identity, flat browse, search, archives and dir sidecars: " .. location)
            end
        end
        if root_case then return end
        do
            local x = publish("cached-false-" .. location).path
            local w = new_foreign("external-false-" .. location)
            for _, path in ipairs({x, w}) do
                BookList.setBookInfoCacheProperty(path, "been_opened", false)
                local before = BookList.book_info_cache[path]
                local get, lookups = DocSettings.getSettingsArcFile, 0
                DocSettings.getSettingsArcFile = function(md5, check, ...)
                    if check then lookups = lookups + 1 end
                    return get(md5, check, ...)
                end
                reader_open(function()
                    fm:openFile(path)
                    DocSettings.getSettingsArcFile = get
                    assert(lookups == (path == x and 0 or 1), "cached false: only external checks the archive")
                    assert(BookList.book_info_cache[path] == before and before.been_opened == false,
                        "cached false is unchanged before deferred open")
                end, "native cached false", path == w)
                assert(current_file() == path)
                close()
            end
            print("PASS reader: r15 native cached false control: " .. location)
        end
        do
            -- Enter the real inner showReader while the outer provider is being resolved. The outer
            -- provider is deliberately invalid so only the inner book schedules a deferred opening.
            local outer = publish("outer-" .. location).path
            local inner = publish("inner-" .. location).path
            local extend = ReaderUI.extendProvider
            ReaderUI.extendProvider = function(receiver, file, ...)
                if file == outer then
                    assert(BookList.hasBookBeenOpened(outer) and not BookList.hasBookBeenOpened(inner))
                    local ok, err = pcall(receiver.showReader, receiver, inner, true)
                    assert(not ok and tostring(err):find("provider"))
                    assert(BookList.hasBookBeenOpened(outer) and not BookList.hasBookBeenOpened(inner),
                        "nested error restores the outer path")
                    receiver:showReader(inner)
                    assert(BookList.hasBookBeenOpened(outer) and not BookList.hasBookBeenOpened(inner),
                        "nested return restores the outer path")
                elseif file == inner then
                    assert(BookList.hasBookBeenOpened(inner) and not BookList.hasBookBeenOpened(outer),
                        "only the inner path is overridden")
                end
                return extend(receiver, file, ...)
            end
            reader_open(function()
                local ok, err = pcall(ReaderUI.showReader, ReaderUI, outer, true)
                ReaderUI.extendProvider = extend
                assert(not ok and tostring(err):find("provider"), tostring(err))
                assert(not BookList.hasBookBeenOpened(outer) and not BookList.hasBookBeenOpened(inner))
            end, "nested native open")
            assert(current_file() == inner)
            close()
            print("PASS reader: r15 nested showReader restoration: " .. location)
        end
        do
            local x = publish("exception-" .. location)
            local ok, err = pcall(ReaderUI.showReader, ReaderUI, x.path, true)
            assert(not ok and tostring(err):find("provider"), "invalid provider raises from showReader")
            assert(not BookList.hasBookBeenOpened(x.path), "showReader error releases the owned path")
            local w = new_foreign("after-error-" .. location)
            local get, lookups = DocSettings.getSettingsArcFile, 0
            DocSettings.getSettingsArcFile = function(md5, check, ...)
                if check and md5 == util.partialMD5(w) then lookups = lookups + 1 end
                return get(md5, check, ...)
            end
            open(w, true)
            DocSettings.getSettingsArcFile = get
            assert(lookups == 1, "external new book checks its archive after error")
            close()
        end
        do
            local title = "embedded-" .. location
            local x = publish("catalog-" .. location, new_foreign(title))
            local info = require("apps/filemanager/filemanagerbookinfo"):new{ui = fm}
            local props = info:getDocProps(x.path)
            info:show(x.path, props)
            info:setCustomMetadata(x.path, props, "title", "Custom")
            info.kvp_widget:onClose()
            local ui = open(x.path)
            assert(ui.doc_props.title == "Custom")
            info = ui.bookinfo
            info:onShowBookInfo()
            info:showCustomDialog(x.path, ui.doc_props, "title")
            local function shown(module)
                local class = require(module)
                for i = #UIManager._window_stack, 1, -1 do
                    local widget = UIManager._window_stack[i].widget
                    if getmetatable(widget) == class then return widget end
                end
                error("missing " .. module)
            end
            local dialog = shown("ui/widget/buttondialog")
            dialog.buttons[1][2].callback()
            local viewer = shown("ui/widget/textviewer")
            assert(viewer.text == title, "View original shows the embedded EPUB title")
            UIManager:close(viewer)
            UIManager:close(dialog)
            info:setCustomMetadata(x.path, ui.doc_props, "title")
            assert(ui.doc_props.title == title, "reset restores the embedded EPUB title")
            info.kvp_widget:onClose()
            close()
        end
        if location ~= "hash" then
            local x = publish("copy-" .. location)
            local w = data_root .. "/copy-" .. location .. ".epub"
            assert(util.writeToFile(slurp(x.path), w))
            local arc = arc_of(w)
            G_reader_settings:saveSetting("document_metadata_arc_on_deletion", true)
            DocSettings.updateLocation(x.path, w, true)
            DocSettings.updateLocation(w)
            assert(os.remove(w))
            G_reader_settings:delSetting("document_metadata_arc_on_deletion")
            assert(not lfs.attributes(arc), "deleting an unread external copy creates no archive")
            assert(#require("ui/widget/bookmetadataarchive").getBookList() > 0, "host archive list still readable")
            local peer = new_foreign("existing-" .. location, data_root)
            local ui = open(peer, true)
            ui.rolling:onGotoPage(3)
            ui.bookmark:toggleBookmark(3)
            close()
            local original = DocSettings:open(peer).data
            local file, where = DocSettings:findSidecarFile(peer)
            -- DocSettings breaks same-second mtime ties in favor of doc/dir, hiding a newer hash candidate.
            assert(where == location and os.execute("touch -d '2 minutes ago' '" .. file .. "'") == 0)
            G_reader_settings:saveSetting("document_metadata_folder", "hash")
            publish("later-hash-" .. location, copy_of(peer))
            BookList.resetBookInfoCache(peer)
            for _ = 1, 2 do
                check_bookmark(open(peer, true), 3, original)
                close()
                assert(DocSettings:open(peer).data.last_xpointer == original.last_xpointer)
            end
        else
            local w = new_foreign("real-peer")
            local x = publish("shared-first", copy_of(w))
            local ui = open(w, true)
            ui.rolling:onGotoPage(3)
            ui.bookmark:toggleBookmark(3)
            close()
            local original = DocSettings:open(w).data
            local home = G_reader_settings:readSetting("home_dir")
            G_reader_settings:saveSetting("home_dir", data_root)
            local defaults = require("luasettings"):open(DataStorage:getSettingsDir() .. "/directory_defaults.lua")
            defaults:saveSetting(app:account().root .. "/files", {font_size = 23}):flush()
            local control = publish("directory-control")
            assert(open(control.path).doc_settings.data.font_size == 23, "new book applies directory defaults")
            close()
            ui = open(x.path)
            assert(not ui.document.is_new, "X respects W's real shared properties")
            check_bookmark(ui, 3, original)
            close()
            assert(os.remove(DataStorage:getSettingsDir() .. "/directory_defaults.lua"))
            G_reader_settings:saveSetting("home_dir", home)
        end
        print("PASS reader: review r12 native archives, status, accounts, errors, metadata and shared state: " .. location)
    end
    for _, location in ipairs({"doc", "dir", "hash"}) do check_location(location) end
    other:retire()
    if root_case then return end
    G_reader_settings:saveSetting("pagemap_chars_per_synthetic_page", saved_pagemap)
    G_reader_settings:saveSetting("document_metadata_folder", original_location)
    local x = publish("published-x")
    local arc = arc_of(x.path)
    local x_body = "return {doc_props = {title = 'kept'}, metadata_arc = {}, annotations = {{text = 'x'}}}\n"
    local xf = assert(io.open(arc, "w")); xf:write(x_body); xf:close()
    local old = assert(io.open(arc .. ".old", "w")); old:write("backup"); old:close()
    local function intact()
        assert(slurp(arc) == x_body and slurp(arc .. ".old") == "backup", "archive and backup untouched")
        assert(saved_md5(x.path) == util.partialMD5(x.path), "X keeps its own MD5")
    end
    local get, restores = DocSettings.getSettingsArcFile, 0
    DocSettings.getSettingsArcFile = function(md5, check, ...)
        if check then restores = restores + 1 end
        return get(md5, check, ...)
    end
    reader_open(function()
        ReaderUI:showReader(x.path)
        assert(restores == 0, "no native archive lookup for a committed publication")
        assert(not DocSettings:hasSidecarFile(x.path), "no sidecar before first reader initialization")
    end, "native X without restore prompt")
    DocSettings.getSettingsArcFile = get
    assert(restores == 0 and current_file() == x.path)
    assert(ReaderUI.instance.doc_settings.data.partial_md5_checksum == util.partialMD5(x.path))
    ReaderUI.instance:onClose()
    sleep(0.2)
    intact()
    for _, first in ipairs({true, false}) do
        local w = new_foreign(first and "w6" or "w6b")
        assert(not DocSettings:hasSidecarFile(w))
        local seq = ready_seq
        ReaderUI:showReader(first and w or x.path)
        ReaderUI:showReader(first and x.path or w)
        wait_until(function() return ready_seq >= seq + 2 and current_file() == (first and x.path or w) end, 20, "native W/X")
        ReaderUI.instance:onClose()
        sleep(0.2)
        intact()
        assert(saved_md5(w) == util.partialMD5(w), "W records its own MD5")
        assert(lfs.attributes(arc_of(w), "mode") == "file", "W archived under its own MD5")
    end
    do
        local FileManager = require("apps/filemanager/filemanager")
        local function restore(path)
            FileManager:openFile(path)
            local dialog = UIManager:getTopmostVisibleWidget()
            assert(dialog.ok_callback and not ReaderUI.instance, "real archive confirmation")
            dialog.ok_callback()
            UIManager:close(dialog)
            assert(not lfs.attributes(arc_of(path)) and ReaderUI.arc_settings_data, "restore accepted")
        end
        local function native() FileManager:openFile(x.path) end
        reader_open(native, "seed X")
        ReaderUI.instance.rolling:onGotoPage(2)
        ReaderUI.instance.bookmark:toggleBookmark(2)
        close()
        local own = DocSettings:open(x.path).data
        local custom = DocSettings.openSettingsFile()
        custom.data = {doc_props = own.doc_props, custom_props = {title = "own title"}}
        assert(custom:flushCustomMetadata(x.path))
        local function check_x(start)
            reader_open(start, "X after foreign restore")
            local ui = assert(ReaderUI.instance)
            assert(ui.doc_settings.data.partial_md5_checksum == util.partialMD5(x.path), "restore must not replace X checksum")
            assert(ui.document:getCurrentPage() == 2 and ui.annotation.annotations[1].page == own.annotations[1].page,
                "X position and bookmark")
            close()
            local saved = DocSettings:open(x.path).data
            assert(saved.last_xpointer == own.last_xpointer and saved.annotations[1].page == own.annotations[1].page)
            local metadata = assert(DocSettings:findCustomMetadataFile(x.path))
            assert(DocSettings.openSettingsFile(metadata).data.custom_props.title == "own title", "X custom title")
            intact()
        end
        local broken = data_root .. "/invalid.pdf"
        local bad = assert(io.open(broken, "w")); bad:write("not a PDF"); bad:close()
        assert(not require("document/documentregistry"):openDocument(broken), "MuPDF rejects W before ReaderUI:new")
        local archive = require("luasettings"):open(arc_of(broken))
        archive.data = {metadata_arc = {custom_props = {title = "foreign"}}, doc_props = {title = "invalid"},
            partial_md5_checksum = util.partialMD5(broken)}
        archive:flush()
        restore(broken)
        sleep(0.4)
        assert(not ReaderUI.instance and ReaderUI.arc_settings_data.metadata_arc, "failed W left unconsumed metadata")
        check_x(native)
        check_x(function() ReaderPort.open(x) end)
        check_x(native)
        ReaderUI.arc_settings_data = nil
        local w = new_foreign("restored-w")
        reader_open(function() FileManager:openFile(w) end, "seed W", true)
        ReaderUI.instance.bookmark:toggleBookmark(1)
        close()
        DocSettings:open(w):purge()
        require("ui/widget/booklist").resetBookInfoCache(w)
        reader_open(function() restore(w) end, "restore W", true)
        assert(current_file() == w and #ReaderUI.instance.annotation.annotations == 1, "W recovered bookmark")
        close()
        assert(DocSettings.openSettingsFile(arc_of(w)).data.annotations[1] and saved_md5(w) == util.partialMD5(w))
        assert(ReaderUI.arc_settings_data and not ReaderUI.arc_settings_data.metadata_arc, "W consumed its archive")
        check_x(native)
        ReaderUI.arc_settings_data = nil
        assert(os.remove(DocSettings:findCustomMetadataFile(x.path)))
        reader_open(native, "remove X bookmark")
        ReaderUI.instance.bookmark:toggleBookmark(2)
        close()
        os.remove(DocSettings:findSidecarFile(x.path) .. ".old")
        print("PASS reader: review r10 foreign archive failure and successful restoration")
    end
    G_reader_settings:delSetting("document_metadata_arc_on_closing")
    G_reader_settings:delSetting("document_metadata_arc_folder")
    local file = assert(DocSettings:findSidecarFile(x.path))
    assert(DocSettings:open(x.path):readSetting("doc_props"), "KOReader saved reading state")
    publish("revision-2")
    publish("revision-3")
    assert(not app.library:exists(x.path), "opened revision retired")
    assert(not lfs.attributes(file), "opened sidecar removed")
    print("PASS reader: review r9 native X/W (both orders, no restore, own checksums, archives)")
end

local function sidecar_retirement(app)
    local DocSettings = require("docsettings")
    local BookList = require("ui/widget/booklist")
    local Hash = require("kovelia.core.infra.hash")
    local store = app:account()
    local original_location = G_reader_settings:readSetting("document_metadata_folder")
    local function commit(family, revision, prefetch)
        local text = family .. " #" .. revision
        local path = data_root .. "/staged.txt"
        local f = assert(io.open(path, "wb")); f:write(text); f:close()
        local pub = assert(app.library:commitPublication(store, {book_key = "wenku:sidecar", kind = "wenku",
            family_key = family, profile_key = "zh", title = family, format = "txt", pinned = not prefetch, chapters = {}},
            path, Hash.sha256(text), #text))
        return pub
    end
    local function epub(name, kind, account)
        local path = data_root .. "/staged.epub"
        assert(Epub.build{path = path, title = name, language = "zh-CN", source_url = "https://example.com/", book_id = name,
            revision = "1", chapters = {{chapter_key = "1", title = name, xhtml = string.rep("<p>" .. name .. "正文。</p>", 90)}}})
        local bytes = assert(require("util").readFromFile(path))
        return assert(app.library:commitPublication(account or store, {book_key = "web:hameln:901", kind = kind,
            family_key = name, profile_key = "zh", title = name,
            chapters = {{chapter_id = "1", title = name}}},
            path, Hash.sha256(bytes), #bytes))
    end
    do
        local util = require("util")
        G_reader_settings:saveSetting("document_metadata_folder", "hash")
        local x = epub("shared-copy", "chapter")
        local w = data_root .. "/external-copy.epub"
        assert(util.writeToFile(util.readFromFile(x.path), w))
        local function open_w() reader_open(function() ReaderUI:showReader(w) end, "external hash copy", true) end
        open_w()
        ReaderUI.instance.rolling:onGotoPage(3)
        ReaderUI.instance:onClose()
        sleep(0.2)
        local file = assert(DocSettings:findSidecarFile(x.path))
        local before = assert(util.readFromFile(file))
        local saved = DocSettings.openSettingsFile(file).data
        assert(saved.doc_path == w and saved.last_xpointer and not K.isProtected(x.path))
        assert(app.library:_retire(store, x) and not lfs.attributes(x.path))
        assert(util.readFromFile(file) == before, "external hash copy retains its position")
        open_w()
        assert(ReaderUI.instance.document:getCurrentPage() == 3)
        ReaderUI.instance:onClose()
        sleep(0.2)
        local other = app:_openAccount("other")
        local function save_position(path, page, foreign)
            reader_open(function() ReaderUI:showReader(path) end, "shared hash " .. path, foreign)
            if page then
                ReaderUI.instance.rolling:onGotoPage(page)
            else
                assert(ReaderUI.instance.document:getCurrentPage() == 3, "shared position restored")
            end
            ReaderUI.instance:onClose()
            sleep(0.2)
        end
        for _, mode in ipairs({"external", "account", "mixed-backup"}) do
            local name = "last-writer-" .. mode
            local a = epub(name, "chapter")
            local peer
            if mode == "account" then
                peer = epub(name, "chapter", other).path
            else
                peer = data_root .. "/" .. name .. ".epub"
                assert(util.writeToFile(util.readFromFile(a.path), peer))
            end
            save_position(peer, 3, true)
            local shared = assert(DocSettings:findSidecarFile(a.path))
            assert(a.path ~= peer and DocSettings:findSidecarFile(peer) == shared)
            assert(DocSettings.openSettingsFile(shared).data.doc_path == peer)
            for _ = 1, mode == "mixed-backup" and 1 or 2 do
                assert(os.execute("touch -d '2 minutes ago' '" .. shared .. "'") == 0)
                save_position(a.path)
            end
            assert(DocSettings.openSettingsFile(shared).data.doc_path == a.path)
            assert(DocSettings.openSettingsFile(shared .. ".old").data.doc_path == (mode == "mixed-backup" and peer or a.path))
            local main, old = assert(util.readFromFile(shared)), assert(util.readFromFile(shared .. ".old"))
            assert(not K.isProtected(a.path) and app.library:_retire(store, a) and not lfs.attributes(a.path))
            assert(lfs.attributes(peer) and util.readFromFile(shared) == main and util.readFromFile(shared .. ".old") == old,
                "retiring last writer keeps shared hash position and backup: " .. mode)
            save_position(peer, nil, true)
        end
        other:retire()
        G_reader_settings:saveSetting("document_metadata_folder", original_location)
        print("PASS reader: review r11 shared hash positions survive last writer retirement")
    end
    do
        local dir = store.root .. "/files"
        for _, mode in ipairs({"annotation", "open", "broken", "plain", "recommit", "moved", "restore-moved", "unknown"}) do
            local x = epub("retry-" .. mode, "chapter")
            require("apps/filemanager/filemanagerutil").saveSummary(x.path, {status = "reading"})
            local file = assert(DocSettings:findSidecarFile(x.path))
            assert(os.execute("chmod 555 '" .. dir .. "'") == 0)
            assert(app.library:_retire(store, x))
            assert(os.execute("chmod 755 '" .. dir .. "'") == 0)
            assert(app.library.leftover[x.path] and not store:getPublication(x.pub_id) and lfs.attributes(x.path))
            if mode == "annotation" or mode == "moved" or mode == "restore-moved" or mode == "unknown" then
                local settings = DocSettings:open(x.path)
                settings:saveSetting("annotations", {{page = 2, text = "added after failure"}})
                assert(settings:flush())
            elseif mode == "open" then
                reader_open(function() ReaderUI:showReader(x.path) end, "open orphan", true)
                assert(current_file() == x.path)
            elseif mode == "broken" then
                assert(require("util").writeToFile("bad data", file))
            elseif mode == "recommit" then
                assert(epub("retry-" .. mode, "chapter").path == x.path and not app.library.leftover[x.path])
            end
            local bytes = assert(require("util").readFromFile(file))
            if mode == "restore-moved" then
                local conn = require("lua-ljsqlite3/init").open(store.root .. "/account.sqlite3")
                local stmt = conn:prepare("CREATE TRIGGER block_restore BEFORE INSERT ON publications BEGIN SELECT RAISE(ABORT, 'keep'); END")
                stmt:step(); stmt:close()
                app.library:_maintain(store)
                assert(app.library.leftover[x.path].restore and not store:getPublication(x.pub_id))
                conn:exec("DROP TRIGGER block_restore")
                conn:close()
            end
            if mode == "moved" or mode == "restore-moved" then
                assert(os.rename(x.path, data_root .. "/" .. mode .. ".epub"))
            elseif mode == "unknown" then
                assert(os.execute("chmod 000 '" .. dir .. "'") == 0)
                app.library:_maintain(store)
                assert(os.execute("chmod 755 '" .. dir .. "'") == 0)
                assert(app.library.leftover[x.path].restore and not store:getPublication(x.pub_id), "unknown status stays queued")
            end
            for _ = 1, 2 do
                app.library:_maintain(store)
                local pub = store:getPublication(x.pub_id)
                if mode == "moved" or mode == "restore-moved" then
                    assert(not pub and not lfs.attributes(x.path), "no dangling archived publication: " .. mode)
                    assert(require("util").readFromFile(file) == bytes, "moved publication keeps annotated sidecar")
                elseif mode == "plain" then
                    assert(not pub and not lfs.attributes(x.path) and not lfs.attributes(file), "plain retry removes both")
                else
                    assert(pub and pub.archived == (mode ~= "recommit") and pub.path == x.path and pub.book_key == x.book_key
                        and pub.chapters[1].chapter_id == "1" and lfs.attributes(x.path), "retry keeps " .. mode)
                    assert(require("util").readFromFile(file) == bytes)
                end
                assert(not app.library.leftover[x.path])
            end
            if mode == "open" then ReaderUI.instance:onClose(); sleep(0.2) end
        end
        print("PASS reader: review r11 failed publication removals recheck protection and file status")
    end
    do
        local util = require("util")
        G_reader_settings:saveSetting("document_metadata_folder", "doc")
        for _, kind in ipairs({"old", "legacy", "history", "kpdfview"}) do
            local name = "backup-" .. kind
            local x = epub(name, "chapter")
            local function open() ReaderUI:showReader(x.path) end
            reader_open(open, "seed " .. kind)
            ReaderUI.instance.bookmark:toggleBookmark(2)
            ReaderUI.instance:onClose()
            sleep(0.2)
            local file = assert(DocSettings:findSidecarFile(x.path))
            local candidates = {old = file .. ".old", history = DocSettings:getHistoryPath(x.path) .. ".old",
                legacy = DocSettings:getSidecarDir(x.path) .. "/" .. x.path:match("[^/]+$") .. ".lua",
                kpdfview = x.path .. ".kpdfview.lua"}
            local backup = candidates[kind]
            util.makePath(backup:match("(.+)/[^/]+$"))
            os.remove(file .. ".old")
            assert(os.rename(file, backup))
            local bytes = assert(util.readFromFile(backup))
            assert(os.execute("chmod 000 '" .. backup .. "'") == 0 and not io.open(backup, "r"))
            assert(K.isProtected(x.path), "unreadable candidate protected: " .. kind)
            assert(os.execute("chmod 600 '" .. backup .. "'") == 0)
            assert(K.isProtected(x.path) and not lfs.attributes(file) and util.readFromFile(backup) == bytes,
                "only backup protected unchanged: " .. kind)
            reader_open(open, "recover " .. kind)
            assert(#ReaderUI.instance.annotation.annotations == 1, "recovered bookmark: " .. kind)
            ReaderUI.instance:onClose()
            sleep(0.2)
        end
        G_reader_settings:saveSetting("document_metadata_folder", original_location)
        print("PASS reader: review r10 retirement protects unreadable and sole backup candidates")
    end
    do
        local budget = app.library.prefetch_budget
        app.library.prefetch_budget = 0
        for _, field in ipairs({"handmade_toc", "handmade_toc_paging", "handmade_toc_rolling", "handmade_flow_points",
                "handmade_flow_points_paging", "handmade_flow_points_rolling", "book_style_tweak", "summary", "state"}) do
            local x = commit(field, 1, true)
            local settings = DocSettings:open(x.path)
            if field == "state" then
                settings:saveSetting("last_xpointer", "xp")
                settings:saveSetting("summary", {status = "reading", modified = "2026-01-01", note = ""})
                settings:saveSetting("book_style_tweak", "")
                settings:saveSetting("annotations", {})
            elseif field == "summary" then
                settings:saveSetting(field, {note = "my review"})
            elseif field == "book_style_tweak" then
                settings:saveSetting(field, "p { color: black; }")
            else
                settings:saveSetting(field, {{page = 2, title = "mine"}})
            end
            assert(settings:flush())
            local file = assert(DocSettings:findSidecarFile(x.path))
            app.library:evictPrefetch(store)
            if field == "state" then
                assert(not store:getPublication(x.pub_id) and not lfs.attributes(file) and not lfs.attributes(x.path))
            else
                assert(store:getPublication(x.pub_id) and lfs.attributes(file), "prefetch keeps " .. field)
                commit(field, 2)
                commit(field, 3)
                assert(store:getPublication(x.pub_id).archived and lfs.attributes(x.path) and lfs.attributes(file),
                    "archive keeps " .. field)
            end
        end
        app.library.prefetch_budget = budget
        print("PASS reader: review r10 handmade data, CSS and book reviews survive eviction and retirement")
    end
    do
        local util = require("util")
        G_reader_settings:saveSetting("document_metadata_folder", "hash")
        local vol_path = data_root .. "/hash-vol.epub"
        assert(Epub.build{path = vol_path, title = "hash-volume", language = "zh-CN", source_url = "https://example.com/",
            book_id = "hash-volume", revision = "1", chapters = {
                {chapter_key = "1", title = "V1", xhtml = string.rep("<p>分册一。</p>", 60)},
                {chapter_key = "2", title = "V2", xhtml = string.rep("<p>分册二。</p>", 60)},
            }})
        local vol_bytes = assert(util.readFromFile(vol_path))
        local vol = assert(app.library:commitPublication(store, {book_key = "web:hameln:901", kind = "volume",
            family_key = "hash-volume", profile_key = "zh", title = "hash-volume",
            chapters = {{chapter_id = "1", title = "V1"}, {chapter_id = "2", title = "V2"}}},
            vol_path, Hash.sha256(vol_bytes), #vol_bytes))
        local wk = commit("hash-wenku", 1)
        for _, pub in ipairs({vol, wk}) do
            assert(not DocSettings:hasSidecarFile(pub.path), "unread " .. pub.kind .. " has no sidecar")
            reader_open(function() ReaderUI:showReader(pub.path) end, "first open " .. pub.title)
            assert(ReaderUI.instance.document.is_new, "first open keeps is_new: " .. pub.title)
            ReaderUI.instance:onClose()
            sleep(0.2)
            assert(DocSettings:open(pub.path).data.doc_props, "real properties after close: " .. pub.title)
        end
        G_reader_settings:saveSetting("document_metadata_folder", original_location)
    end
    for _, location in ipairs({"doc", "dir", "hash"}) do
        G_reader_settings:saveSetting("document_metadata_folder", location)
        for _, field in ipairs({"empty", "state", "annotations", "highlight", "bookmarks", "annotations_rolling", "backup", "broken"}) do
            local family = location .. field
            local x = commit(family, 1)
            assert(not DocSettings:hasSidecarFile(x.path), "unread publication has no sidecar: " .. location)
            local settings = DocSettings:open(x.path)
            if field ~= "empty" then assert(settings:flush()) end
            local file = DocSettings:getSidecarDir(x.path) .. "/" .. DocSettings.getSidecarFilename(x.path)

            if field == "broken" or field == "backup" then
                local f = assert(io.open(field == "backup" and file .. ".old" or file, "wb"))
                f:write(field == "backup" and "return {bookmarks={{page=2}}}" or "not valid Lua"); f:close()
                if field == "broken" then
                    assert(commit(family, 1).path == x.path, "unreadable sidecar does not block recommit")
                    assert(require("util").readFromFile(file) == "not valid Lua", "damaged sidecar not overwritten")
                end
            elseif field == "state" then
                settings:saveSetting("last_xpointer", "xp")
                settings:saveSetting("annotations", {})
                settings:saveSetting("summary", {status = "reading"})
                assert(settings:flush())
            elseif field ~= "empty" then
                settings:saveSetting(field, {{text = "keep"}})
                assert(settings:flush())
                assert(commit(family, 1).path == x.path)
                assert(DocSettings:open(x.path):readSetting(field)[1].text == "keep", "recommit preserves user data")
            end
            commit(family, 2)
            commit(family, 3)
            local old = store:getPublication(x.pub_id)
            if field == "empty" or field == "state" then
                assert(not old and not app.library:exists(x.path), "unannotated revision retired: " .. family)
                if location == "hash" and field == "state" then
                    assert(DocSettings.openSettingsFile(file).data.last_xpointer == "xp", "shared reading state survives retirement")
                else
                    assert(not lfs.attributes(file) and not lfs.attributes(file .. ".old"), "sidecar removed: " .. family)
                    assert(not BookList.hasBookBeenOpened(x.path))
                end
            else
                assert(old and old.archived and app.library:exists(x.path) and lfs.attributes(file), "kept: " .. family)
            end
        end
    end
    G_reader_settings:saveSetting("document_metadata_folder", original_location)
    print("PASS reader: review r9 sidecar retirement (doc, dir, hash, annotations, unreadable, recommit)")
end

local function signed_jumps(app, book, pub, p)
    local store, key = app:account(), book.ref.key
    assert(app.sync:canWriteProgress() and store:getSyncState(key).baseline_chapter == "4")
    local function puts()
        local n = 0
        for _, entry in ipairs(server_log()) do
            if entry.method == "PUT" and entry.path:find("^/api/user/read%-history/hameln/100") then n = n + 1 end
        end
        return n
    end
    local checkpoints, rows = {}, {}
    local record = app.sync.recordReading
    app.sync.recordReading = function(sync, ref, chapter, position, title, opts)
        local res, err = record(sync, ref, chapter, position, title, opts)
        if ref.key == key and opts.intent then
            checkpoints[#checkpoints + 1] = chapter
            if res and res.intent_id then rows[#rows + 1] = store:getIntent("progress", key) end
        end
        return res, err
    end
    local before = puts()
    ReaderPort.open(pub, {chapter_id = "5", user = true, context = book})
    sleep(ReaderPort.CHAPTER_DWELL + 0.6)
    assert(#checkpoints == 1 and checkpoints[1] == "5", "one chapter checkpoint for a normal jump")
    assert(#rows == 1 and rows[1].payload.chapter_id == "5", "one real outbox row for a normal jump")
    wait_until(function() return not store:getIntent("progress", key) end, 10, "normal jump synchronized")
    assert(puts() == before + 1 and store:getSyncState(key).baseline_chapter == "5"
        and tostring(server_history("alice", "hameln/100")):find("5", 1, true), "normal jump reached site and baseline once")
    ReaderUI.instance:onClose()
    sleep(0.2)

    local Rolling = require("apps/reader/modules/readerrolling")
    local jump, handle = Rolling.onGotoXPointer, ReaderUI.handleEvent
    local in_jump, action, fired, completed
    Rolling.onGotoXPointer = function(rolling, ...)
        in_jump = true
        local result = jump(rolling, ...)
        in_jump = false
        return result
    end
    ReaderUI.handleEvent = function(rui, ev, ...)
        local result = handle(rui, ev, ...)
        if action == "logout" and ev.handler == "onReaderReady" then
            rui:registerPostReaderReadyCallback(function() completed = true end)
        end
        if action and not fired and in_jump and ev.handler == "onPageUpdate" then
            fired = true
            if action == "logout" then app.session:logout() else ReaderPort.voidOpens() end
        end
        return result
    end
    for _, attach in ipairs({true, false}) do
        if not attach then
            reader_open(function() ReaderPort.open(pub, {chapter_id = "3", context = book}) end, "jump base")
            sleep(0.3)
            assert(p:position().chapter_id == "3" and not p.chapter_timer)
        end
        action, fired = "revoke", false
        ReaderPort.open(pub, {chapter_id = "4", user = true, context = book})
        wait_until(function() return fired and p.ready end, 10, "revoke in PageUpdate")
        action = nil
        assert(p:position().chapter_id == "4" and not p.chapter_timer, "revoked jump reached chapter without arming dwell")
        sleep(ReaderPort.CHAPTER_DWELL + 0.6)
        assert(#checkpoints == 1 and #rows == 1 and not store:getIntent("progress", key) and puts() == before + 1
            and store:getSyncState(key).baseline_chapter == "5", "revoked jump left checkpoint, outbox, site and baseline unchanged")
        ReaderUI.instance:onClose()
        sleep(0.2)
    end
    app.sync.recordReading = record
    action, fired = "logout", false
    ReaderPort.open(pub, {chapter_id = "5", user = true, context = book})
    wait_until(function() return fired end, 10, "logout during attach jump")
    ReaderUI.handleEvent, Rolling.onGotoXPointer = handle, jump
    assert(completed and not p.ready and not p.publication and not p.current_index and not p.last_xpointer,
        "reader initialized without restoring a stale baseline after logout")
    local guest = app:account()
    assert(guest ~= store and not app.session:isSignedIn())
    sleep(ReaderPort.CHAPTER_DWELL + 0.3)
    ReaderUI.instance:onClose()
    local progress = guest:getProgress(key)
    assert(not (progress and progress.position.pub_id == pub.pub_id) and not guest:getIntent("progress", key)
        and puts() == before + 1, "no signed-in document progress in guest partition")
    print("PASS reader: review r9 signed jumps (one outbox and PUT, both revocations, logout during attach)")
end

-- A changing chapter list may share a slice family only for a named volume.
local function slice_readback(app, book, profile)
    local store, lib = app:account(), app.library
    local function run(ids, limit, state)
        app.download.limits.max_chapters = limit
        local job = assert(app.download:enqueue(book, {kind = "volume", family_key = "readback", profile = profile, chapter_ids = ids}))
        wait_until(function() return store:getJob(job.job_id).state == state end, 30, "slice read-back: " .. state)
        return store:getJob(job.job_id)
    end
    local function latest(n)
        for _, pub in ipairs(assert(store:listPublications(book.ref.key, profile.key))) do
            if pub.family_key == "readback#" .. n then return pub end
        end
    end
    run({"1", "2", "3"}, 1, "done")
    local x = assert(latest(2))
    local scope = run({"1", "3", "2"}, 1, "done")
    local a, higher = assert(latest(2)), assert(latest(3))
    local conn = require("lua-ljsqlite3/init").open(store.root .. "/account.sqlite3")
    local stmt = conn:prepare("CREATE TRIGGER keep_old BEFORE DELETE ON publications BEGIN SELECT RAISE(ABORT, 'keep'); END")
    stmt:step(); stmt:close()
    assert(lib:retireBeyond(store, scope, 1))
    assert(#lib.retire_retry == 4, "two revisions of each higher slice await retirement")
    conn:exec("DROP TRIGGER keep_old")
    -- The third revision retires X after the transaction but before the new publication is read back.
    local protect, hidden = lib.is_protected, false
    lib.is_protected = function(path)
        if path == x.path then
            conn:exec("ALTER TABLE publications RENAME COLUMN title TO hidden")
            hidden = true
        end
        return protect(path)
    end
    local failed = run({"1", "4", "2", "3"}, 2, "failed")
    lib.is_protected = protect
    assert(hidden and failed.error.code == "STORAGE_READ" and failed.progress.files == 1, "post-commit query failed")
    conn:exec("ALTER TABLE publications RENAME COLUMN hidden TO title")
    conn:close()
    local b = assert(latest(2))
    assert(b.pub_id ~= a.pub_id and not store:getPublication(x.pub_id) and not lib:exists(x.path), "oldest revision retired")
    assert(#lib.retire_retry == 2 and lib:exists(higher.path), "uncommitted higher slice still pending")
    for _, item in ipairs(lib.retire_retry) do assert(item.pub.family_key == "readback#3", "only higher slices retained") end
    lib:_maintain(store)
    for _, pub in ipairs({a, b}) do
        assert(not assert(store:getPublication(pub.pub_id)).archived and lib:exists(pub.path), "committed slice keeps A and B")
    end
    assert(not store:getPublication(higher.pub_id) and not lib:exists(higher.path) and not next(lib.suspended))
    print("PASS reader: review r9 committed slice survives SQLite read-back failure")
end

local function download_cleanup(app, book, profile)
    local store, lib, download = app:account(), app.library, app.download
    local spec = {kind = "volume", family_key = "readback", profile = profile, chapter_ids = {"1", "2"}}
    download.limits.max_chapters = 1
    local function released()
        assert(not download.running and not next(lib.pins) and not next(lib.suspended), "run, pins and family hold released")
    end
    local reset_at, fired, pinned
    app:onDownloadChange(function(job)
        if job.state ~= "running" or not download.running then return end
        if next(lib.pins) and next(lib.suspended) then pinned = true end
        if reset_at and job.progress.files == reset_at then
            reset_at, fired = nil, true
            download:reset()
        end
    end)
    for _, n in ipairs({0, 1}) do
        reset_at, fired = n, false
        local manifests = app.reading.manifest_seq
        local job = assert(download:enqueue(book, spec))
        wait_until(function() return fired end, 10, "reset on running save " .. n)
        released()
        assert(app.reading.manifest_seq == manifests + n, "reset run stopped before next pack")
        assert(store:deleteJob(job.job_id))
    end
    local pending = assert(download:enqueue(book, {kind = "range", family_key = "owner", profile = profile, chapter_ids = {"1"}}))
    local previous = assert(download.running)
    download:reset()
    download:pump()
    local replacement = assert(download.running)
    assert(previous ~= replacement and next(app.reading.pack_pins))
    download:_release(previous)
    assert(download.running == replacement and next(lib.suspended) and next(replacement.pins), "late cleanup cannot release another run")
    download:reset()
    assert(store:deleteJob(pending.job_id))
    wait_until(function() return not next(app.reading.pack_pins) end, 10, "old pack replies drained")
    released()
    for _, pub in ipairs(store:listPublications(book.ref.key, profile.key)) do
        assert(pub.family_key ~= "owner#1", "cancelled pack cannot commit")
    end
    local conn = require("lua-ljsqlite3/init").open(store.root .. "/account.sqlite3")
    local stmt = conn:prepare("CREATE TRIGGER keep_old BEFORE DELETE ON publications BEGIN SELECT RAISE(ABORT, 'keep'); END")
    stmt:step(); stmt:close()
    local scope = {book_key = book.ref.key, spec = {kind = "volume", family_key = "readback", profile = profile,
        chapter_ids = {"1", "2", "3", "4"}}}
    assert(lib:retireBeyond(store, scope, 1))
    assert(#lib.retire_retry == 2)
    local cached = assert(lib:fragment(store, book.ref.key, "2", profile.key))
    conn:exec("UPDATE fragments SET assets = 'true' WHERE chapter_id = '2'")
    for _, async in ipairs({false, true}) do
        if async then assert(store:deleteFragment(book.ref.key, "1", profile.key)) end
        pinned = false
        local job = assert(download:enqueue(book, spec))
        if async then assert(download.running and next(lib.suspended), "worker reply pending") end
        wait_until(function() return store:getJob(job.job_id).state == "failed" end, 10, "exception settled: " .. tostring(async))
        assert(pinned and store:getJob(job.job_id).error.code == "DOWNLOAD_FAILED", "fault after real fragment pin")
        released()
    end
    assert(store:putFragment(cached))
    conn:exec("DROP TRIGGER keep_old")
    conn:close()
    assert(#lib.retire_retry == 2)
    local kept = lib.retire_retry[1].pub
    lib:_maintain(store)
    assert(not next(lib.retire_retry) and not store:getPublication(kept.pub_id) and not lib:exists(kept.path),
        "maintenance retries the family after reset and exceptions")
    print("PASS reader: review r9 download reset and synchronous/asynchronous exception cleanup")
end

local scenario = function()
    local app = K.app()
    local bus = K.bus()
    if root_case then
        sleep(app.START_DELAY + 0.2)
        if root_case == "dot" then
            local root = data_root .. "/kovelia"
            assert(app.data_dir == root and app.session:accountKey() == "guest" and app:account().root == root .. "/accounts/guest")
            assert(app.secrets:path("session") == root .. "/session/session.json" and not lfs.symlinkattributes(app.secrets:path("session")))
            for _, path in ipairs({root .. "/session", root .. "/global.sqlite3", app:accountPath("guest")}) do
                assert(lfs.symlinkattributes(path, "mode") ~= "link" and realpath(path) == path, "dot guest path is not isolated: " .. path)
            end
        end
        native_sidecars(app)
        assert(#load_errors == 0, table.concat(load_errors, " | "))
        bus:shutdown()
        return
    end
    count_store(app.global, "global")
    local book = assert(call(function(cb) app.catalog:webDetail({provider_id = "hameln", novel_id = "100"}, cb) end, "detail"))
    count_store(app:account(), "account")
    local profile = assert(app.reading:profile(book))

    do
        local isolated = require("kovelia.services.application").new{data_dir = data_root .. "/placement",
            source = app.source, bus = bus, cover_key = require("kovelia.core.infra.hash").sha256}
        local store = isolated:account()
        isolated.library.prefetch_budget = 1
        local blocked = assert(io.open(store.root .. "/files", "w")); blocked:close()
        local pub, e = call(function(cb) isolated.reading:openChapter(book, "1", {profile = profile}, cb) end, "blocked placement")
        assert(not pub and e.code == "DISK_FULL" and not next(isolated.reading.inflight))
        assert(#store:allFragments() == 0, "failed chapter collected after inflight release")
        local job = assert(isolated.download:enqueue(book, {kind = "volume", chapter_ids = {"2"}, profile = profile}))
        wait_until(function() return store:getJob(job.job_id).state == "failed" end, 20, "failed volume placement")
        assert(not next(isolated.library.pins) and #store:allFragments() == 0, "failed volume collected after pins and active release")
        isolated:close()
    end

    do
        local isolated = require("kovelia.services.application").new{data_dir = data_root .. "/slices",
            source = app.source, bus = bus, cover_key = require("kovelia.core.infra.hash").sha256}
        slice_readback(isolated, book, profile)
        download_cleanup(isolated, book, profile)
        isolated:close()
    end
    native_sidecars(app)
    sidecar_retirement(app)

    -- E1 miss: nothing local; fetch, pack, open.
    local e1_miss = reader_open(function()
        app.reading:openChapter(book, "1", {}, function(pub, err)
            assert(pub, err and err.message)
            ReaderPort.open(pub, {chapter_id = "1", user = true, context = book})
        end)
    end, "E1 miss")
    local p = K.port()
    assert(p.publication.kind == "chapter" and p.publication.chapters[1].chapter_id == "1")
    assert(controller():attached())
    results.e1_miss = e1_miss

    local mark = #calls
    -- Chapter entry checkpoint after 2 s, then the next chapter is prefetched.
    wait_until(function() return app.library:findChapter(app:account(), book.ref.key, "2", profile.key) end, 30, "prefetch of 2")
    local writes = calls_since(mark)
    local wrote_progress = false
    for _, c in ipairs(writes) do if c == "account:recordProgress" then wrote_progress = true end end
    assert(wrote_progress, "chapter entry checkpoint written")

    -- P10 page turns: no store call, no lookup.
    local ui = ReaderUI.instance
    -- Turns stay inside the chapter: the last page would continue into chapter 2.
    ui.rolling:onGotoPage(1)
    sleep(0.2)
    local lookups
    mark, lookups = #calls, p.stats.lookups
    local pages = ui.document:getPageCount()
    local turns = math.min(3, pages - 1)
    assert(turns >= 1, "chapter 1 has more than one page")
    for _ = 1, turns do ui.rolling:onGotoViewRel(1); sleep(0.2) end
    assert(ReaderUI.instance == ui, "still in chapter 1")
    results.p10_page_turns = turns
    assert(#calls_since(mark) == 0, "page turns touch no store: " .. table.concat(calls_since(mark), ","))
    assert(p.stats.lookups == lookups)
    results.p10_page_turn_calls = 0

    -- P10 menu: KOReader's reader menu with Kovelia's items, and the items' state functions.
    mark = #calls
    ui.menu:onShowMenu()
    local items = controller():menuItems()
    for _, item in ipairs(items) do
        for _, it in ipairs(item.sub_item_table or {}) do it.checked_func() end
    end
    for _, it in ipairs(items) do if it.enabled_func then it.enabled_func() end end
    ui.menu:onCloseReaderMenu()
    local menu_calls = calls_since(mark)
    assert(#menu_calls == 0, "menu touches no store: " .. table.concat(menu_calls, ","))
    results.p10_menu_calls = #menu_calls

    -- E2 prefetch hit: past the end of chapter 1 into the prefetched chapter 2.
    local prefetched = app.library:findChapter(app:account(), book.ref.key, "2", profile.key)
    ui.rolling:onGotoPercent(100)
    sleep(0.3)
    mark, lookups = #calls, p.stats.lookups
    local sql_mark = #sql_log
    results.e2_prefetch_hit = reader_open(function() ReaderUI.instance.rolling:onGotoViewRel(1) end, "E2 hit")
    assert(current_file() == prefetched.path, "opened the prefetched file")
    assert(p.stats.lookups - lookups <= 1, "opening looked the file up at most once")
    results.p10_open_lookups = p.stats.lookups - lookups
    local open_calls = {}
    for _, c in ipairs(calls_since(mark)) do if not c:match("recordProgress$") then open_calls[#open_calls + 1] = c end end
    results.p10_open_calls = open_calls
    -- The statements actually executed for it (the checkpoint written on leaving chapter 1 excluded).
    local open_sql = {}
    for i = sql_mark + 1, #sql_log do
        if sql_log[i].call ~= "recordProgress" then open_sql[#open_sql + 1] = sql_log[i].text end
    end
    results.p10_open_sql = open_sql
    assert(#open_sql <= 1, "opening the next chapter: at most one business query: " .. table.concat(open_sql, " | "))
    assert(#open_calls <= 1, "opening the next chapter: at most one store query: " .. table.concat(open_calls, ","))

    -- E2 prefetch miss: straight on, before chapter 2's checkpoint has prefetched chapter 3.
    ReaderUI.instance.rolling:onGotoPercent(100)
    results.e2_prefetch_miss = reader_open(function() ReaderUI.instance.rolling:onGotoViewRel(1) end, "E2 miss")
    assert(p.publication.chapters[1].chapter_id == "3")
    -- Backwards from the first page of chapter 3 lands at the end of chapter 2.
    sleep(0.3)
    results.e2_back = reader_open(function() ReaderUI.instance.rolling:onGotoViewRel(-1) end, "E2 back")
    assert(p.publication.chapters[1].chapter_id == "2")
    local back_pos = ReaderUI.instance.rolling:getLastPercent()
    assert(back_pos and back_pos > 0.5, "entered the previous chapter at its end: " .. tostring(back_pos))

    -- E6: the chapter with 10 illustrations (plus one scaled, one missing), opened uncached.
    results.e6_open_10_images = reader_open(function()
        app.reading:openChapter(book, "img10", {}, function(pub, err)
            assert(pub, err and err.message)
            ReaderPort.open(pub, {chapter_id = "img10", user = true, context = book})
        end)
    end, "E6")
    results.e6_bytes = p.publication.bytes

    -- Downloads: volume 1 (chapters 1-5), volume 2 (illustrated and partly translated chapters).
    local v1 = assert(app.download:enqueue(book, {kind = "volume", title = "第一卷", chapter_ids = {"1", "2", "3", "4", "5"}}))
    -- A manual download stays queued while the device sleeps and continues afterwards.
    UIManager:broadcastEvent(Event:new("Suspend"))
    sleep(0.3)
    local held = app:account():getJob(v1.job_id)
    assert(held.state == "queued" or held.state == "done", "download kept across suspend: " .. tostring(held.state))
    results.download_across_suspend = held.state
    UIManager:broadcastEvent(Event:new("Resume"))
    wait_until(function() return app:account():getJob(v1.job_id).state == "done" end, 60, "volume 1")
    local v2 = assert(app.download:enqueue(book, {kind = "volume", title = "第二卷", chapter_ids = {"img10", "partial"}}))
    wait_until(function() return app:account():getJob(v2.job_id).state == "done" end, 60, "volume 2")
    local vol1 = app.library:findChapter(app:account(), book.ref.key, "4", profile.key)
    assert(vol1.pinned and vol1.kind == "volume" and #vol1.chapters == 5)

    -- E2 in-volume: open chapter 4 from the volume, then the next chapter is a jump in the same file.
    reader_open(function()
        app.reading:openChapter(book, "4", {}, function(pub) ReaderPort.open(pub, {chapter_id = "4", user = true, context = book}) end)
    end, "volume open")
    assert(current_file() == vol1.path)
    local reader_before, doc_before = ReaderUI.instance, ReaderUI.instance.document
    local t0 = now()
    controller():step(1)
    wait_until(function() return p.current_index == 5 or (p:position() or {}).chapter_id == "5" end, 10, "jump")
    results.e2_in_volume_ms = (now() - t0) * 1000
    assert(ReaderUI.instance == reader_before and ReaderUI.instance.document == doc_before, "no reload inside a volume")
    sleep(0.3)
    assert(p:position().chapter_id == "5", "landed on chapter 5")

    -- E2 next volume: past the end of chapter 5 opens volume 2 at the illustrated chapter.
    ReaderUI.instance.rolling:onGotoPercent(100)
    sleep(0.3)
    local vol2 = app.library:findChapter(app:account(), book.ref.key, "img10", profile.key)
    results.e2_cross_volume = reader_open(function() ReaderUI.instance.rolling:onGotoViewRel(1) end, "E2 cross volume")
    assert(current_file() == vol2.path)
    sleep(0.3)
    assert(p:position().chapter_id == "img10")

    -- E3: the reading language changes in the reader; the chapter reopens under the new profile.
    reader_open(function()
        app.reading:openChapter(book, "2", {}, function(pub) ReaderPort.open(pub, {chapter_id = "2", user = true, context = book}) end)
    end, "back to 2")
    local old_profile = p.publication.profile_key
    local translators = app:languageSettings().translators
    results.e3_miss = reader_open(function() controller():switchLanguage({mode = "zh_ja", translators = translators}) end, "E3 miss")
    assert(p.publication.profile_key ~= old_profile and p.publication.chapters[1].chapter_id == "2")
    results.e3_hit = reader_open(function() controller():switchLanguage({mode = "zh", translators = translators}) end, "E3 hit")
    assert(p.publication.profile_key == old_profile and current_file() == vol1.path, "back to the downloaded volume")
    sleep(0.3)
    assert(p:position().chapter_id == "2")

    -- A chapter without translation in the selected sources is reported; nothing opens.
    local _, nt = call(function(cb) app.reading:openChapter(book, "untranslated", {}, cb) end, "untranslated")
    assert(nt and nt.code == "NO_CHAPTER_TRANSLATION")

    -- E3 wenku (ARCHITECTURE 4.5): a volume switches translation at its beginning; an unavailable
    -- choice (Japanese for wenku) leaves the open volume as it is.
    local wenku = assert(call(function(cb) app.catalog:wenkuDetail({novel_id = "64a0000000000000000000a1"}, cb) end, "wenku detail"))
    local vol = assert(call(function(cb) app.reading:openWenku(wenku, "第一卷.epub", {}, cb) end, "wenku volume"))
    reader_open(function() ReaderPort.open(vol, {user = true, context = wenku}) end, "wenku open")
    assert(p.publication.kind == "wenku" and current_file() == vol.path)
    local before_switch = current_file()
    controller():switchLanguage({mode = "ja", translators = translators})
    sleep(0.5)
    assert(current_file() == before_switch and p.publication.pub_id == vol.pub_id, "Japanese for wenku keeps the open volume")
    results.e3_wenku = reader_open(function() controller():switchLanguage({mode = "zh", translators = {"youdao"}}) end, "E3 wenku")
    assert(p.publication.kind == "wenku" and p.publication.family_key == "第一卷.epub" and p.publication.profile_key ~= vol.profile_key)
    assert(ReaderUI.instance.rolling.current_page == 1, "new translation opened at its beginning")
    assert(app:setLanguageSettings({mode = "zh", translators = translators}))

    -- Downloads (ARCHITECTURE 4.2): device budget slicing, a chapter over the budget alone, a partial
    -- job whose retry asks only for the failed chapter.
    local saved_limits = app.download.limits
    local function files(family)
        local n = 0
        for _, pub in ipairs(app:account():listPublications(book.ref.key, profile.key)) do
            if pub.family_key:sub(1, #family + 1) == family .. "#" then n = n + 1 end
        end
        return n
    end
    -- Books of a family (a book keeps up to two revisions of itself).
    local function books(family)
        local set, n = {}, 0
        for _, pub in ipairs(app:account():listPublications(book.ref.key, profile.key)) do
            if pub.family_key:sub(1, #family + 1) == family .. "#" and not set[pub.family_key] then set[pub.family_key] = true; n = n + 1 end
        end
        return n
    end
    local function book_with(family, ids)
        for _, pub in ipairs(app:account():listPublications(book.ref.key, profile.key)) do
            if pub.family_key == family .. "#1" and #pub.chapters == #ids then
                local same = true
                for i, id in ipairs(ids) do if pub.chapters[i].chapter_id ~= id then same = false end end
                if same then return true end
            end
        end
        return false
    end
    app.download.limits = {max_chapters = 2, max_xhtml_bytes = 64 * 1024 * 1024, max_asset_bytes = 64 * 1024 * 1024}
    local sliced = assert(app.download:enqueue(book, {kind = "range", title = "预算", chapter_ids = {"1", "2", "3", "4", "5"},
        family_key = "budget"}))
    wait_until(function() return app:account():getJob(sliced.job_id).state == "done" end, 60, "sliced download")
    assert(files("budget") == 3, "five chapters in books of two: " .. files("budget"))
    app.download.limits = {max_chapters = 128, max_xhtml_bytes = 100, max_asset_bytes = 64 * 1024 * 1024}
    local alone = assert(app.download:enqueue(book, {kind = "range", title = "超额", chapter_ids = {"1", "2"}, family_key = "over"}))
    wait_until(function() return app:account():getJob(alone.job_id).state == "done" end, 60, "oversize download")
    assert(files("over") == 2, "a chapter over the budget is a book of its own")
    app.download.limits = saved_limits
    -- A chapter that fails once (server error) between two that work, default family: the books never
    -- skip it (3 and 5 are packed apart); the retry is the same job, fetches only chapter 4 and packs
    -- 3-4-5 as one book, retiring the second one.
    assert(app:account():deleteFragments(book.ref.key, profile.key))
    ctl{op = "status", prefix = "/api/novel/hameln/100/chapter/4", status = 500, times = 1}
    local spec = {kind = "range", title = "部分", chapter_ids = {"3", "4", "5"}}
    local partial = assert(app.download:enqueue(book, spec))
    assert(spec.family_key == nil and spec.profile == nil, "the caller's spec is not changed")
    wait_until(function() local st = app:account():getJob(partial.job_id).state; return st == "partial" or st == "failed" end, 60, "partial")
    local pj = app:account():getJob(partial.job_id)
    local family = pj.spec.family_key
    assert(pj.state == "partial" and pj.progress.failed["4"] and pj.progress.done["3"] and pj.progress.done["5"], "partial job")
    assert(files(family) == 2, "3 and 5 in separate books around the failed chapter: " .. files(family))
    local log_before = #server_log()
    local retry = assert(app.download:retry(book, pj))
    assert(retry.job_id == pj.job_id, "the retry is the same job")
    wait_until(function() local st = app:account():getJob(retry.job_id).state; return st ~= "queued" and st ~= "running" end, 60, "retry")
    assert(app:account():getJob(retry.job_id).state == "done")
    local asked = {}
    for i = log_before + 1, #server_log() do
        local path = server_log()[i].path
        local id = path:match("/chapter/([^/?]+)$")
        if id then asked[#asked + 1] = id end
    end
    assert(#asked == 1 and asked[1] == "4", "retry asks only for the failed chapter: " .. table.concat(asked, ","))
    assert(books(family) == 1 and book_with(family, {"3", "4", "5"}), "after the retry one book holds 3-4-5: " .. books(family))
    local same = 0
    for _, job in ipairs(app:account():listJobs()) do if job.spec.family_key == family then same = same + 1 end end
    assert(same == 1, "one job row for the family")
    -- Enqueuing the same request again names the same job.
    assert(app.download:enqueue(book, {kind = "range", title = "部分", chapter_ids = {"3", "4", "5"}}).job_id == pj.job_id)
    wait_until(function() return app:account():getJob(pj.job_id).state == "done" end, 60, "same job again")
    results.downloads = {budget_files = 3, oversize_files = 2, partial = "split around the failed chapter, retry of 1 chapter"}

    do
        -- Review r8 P1-5: a restored slice keeps its old revision even after the delete fault clears
        -- before the new run commits slice 1; real Download:_run -> Reading:pack -> commitPublication.
        local SQ3 = require("lua-ljsqlite3/init")
        local function on_db(sql)
            local c = SQ3.open(app:account().root .. "/account.sqlite3")
            local stmt = c:prepare(sql); stmt:step(); stmt:close(); c:close()
        end
        local saved = app.download.limits
        local two = {max_chapters = 2, max_xhtml_bytes = 64 * 1024 * 1024, max_asset_bytes = 64 * 1024 * 1024}
        local one = {max_chapters = 3, max_xhtml_bytes = 64 * 1024 * 1024, max_asset_bytes = 64 * 1024 * 1024}
        app.download.limits = two
        local r8a = assert(app.download:enqueue(book, {kind = "volume", title = "恢复二册", chapter_ids = {"1", "2", "3"}, family_key = "r8vol"}))
        wait_until(function() return app:account():getJob(r8a.job_id).state == "done" end, 60, "r8 two slices")
        local old
        for _, pub in ipairs(app:account():listPublications(book.ref.key, profile.key)) do
            if pub.family_key == "r8vol#2" then old = pub end
        end
        assert(old and #old.chapters == 1 and old.chapters[1].chapter_id == "3", "second slice is chapter 3")
        on_db("CREATE TRIGGER kvl_r8_keep BEFORE DELETE ON publications WHEN OLD.pub_id = '" .. old.pub_id
            .. "' BEGIN SELECT RAISE(ABORT, 'test: keep A'); END")
        app.download.limits = one
        local r8b = assert(app.download:enqueue(book, {kind = "volume", title = "恢复一册", chapter_ids = {"1", "2", "3"}, family_key = "r8vol"}))
        wait_until(function() return app:account():getJob(r8b.job_id).state == "done" end, 60, "r8 one slice")
        local waiting = false
        for _, item in ipairs(app.library.retire_retry) do
            if item.kind == "beyond" and item.pub.pub_id == old.pub_id then waiting = true end
        end
        assert(app:account():getPublication(old.pub_id) and waiting, "A's retirement waits after the blocked run")
        on_db("DROP TRIGGER kvl_r8_keep")
        app.download.limits = two
        local r8c = assert(app.download:enqueue(book, {kind = "volume", title = "恢复二册新", chapter_ids = {"1", "2", "3", "4"}, family_key = "r8vol"}))
        wait_until(function() return app:account():getJob(r8c.job_id).state == "done" end, 60, "r8 two slices again")
        app.download.limits = saved
        local kept_a, newer_b = false, nil
        for _, pub in ipairs(app:account():listPublications(book.ref.key, profile.key)) do
            if pub.pub_id == old.pub_id and not pub.archived then kept_a = true end
            if pub.family_key == "r8vol#2" and pub.pub_id ~= old.pub_id then newer_b = pub end
        end
        assert(kept_a and lfs.attributes(old.path, "mode") == "file", "A stays readable with its file")
        assert(newer_b and #newer_b.chapters == 2 and lfs.attributes(newer_b.path, "mode") == "file", "B is the new second slice")
        for _, item in ipairs(app.library.retire_retry) do
            assert(not (item.kind == "beyond" and item.pub.pub_id == old.pub_id), "A's old beyond responsibility is settled")
        end
    end

    -- Review r2: production paths of the dialogs, wenku coverage, download lifecycle and sign-in.
    local Language = require("kovelia.domain.language")
    local Download = require("kovelia.services.download")
    local shown = {}
    local real_show = UIManager.show
    UIManager.show = function(um, w, ...) shown[#shown + 1] = w; return real_show(um, w, ...) end
    local function last_dialog()
        for i = #shown, 1, -1 do if shown[i].buttons then return shown[i] end end
    end
    local function press(dialog, text)
        for _, row in ipairs(dialog.buttons) do
            for _, b in ipairs(row) do if b.text == text then return b.callback() end end
        end
        error("no button " .. text)
    end
    local function requests(pattern)
        local n = 0
        for _, e in ipairs(server_log()) do if e.path:find(pattern) then n = n + 1 end end
        return n
    end

    -- A wenku volume without text in the only selected source: refused before any request.
    assert(app:setLanguageSettings({mode = "zh", translators = {"gpt"}}))
    local wenku_before = requests("/files%-temp/wenku/")
    local _, nv = call(function(cb) app.reading:openWenku(wenku, "第二卷.txt", {}, cb) end, "gpt-only volume")
    assert(nv and nv.code == "NO_VOLUME_TRANSLATION" and requests("/files%-temp/wenku/") == wenku_before, "no request")

    -- "读日文原文": the dialog button opens the original under its own ja profile; the Chinese profile
    -- still has no file and reports the missing translation again.
    assert(app:setLanguageSettings({mode = "zh", translators = {"sakura"}}))
    reader_open(function()
        app.reading:openChapter(book, "2", {}, function(pub) ReaderPort.open(pub, {chapter_id = "2", user = true, context = book}) end)
    end, "chapter 2 for the dialogs")
    controller():openChapter(book, "untranslated", nil, nil)
    wait_until(function() return last_dialog() end, 20, "missing-translation dialog")
    local original = assert(Language.original("web"))
    reader_open(function() press(last_dialog(), "读日文原文") end, "original")
    assert(p.publication.profile_key == original.key and p:position().chapter_id == "untranslated", "the ja profile's file")
    local _, still = call(function(cb) app.reading:openChapter(book, "untranslated", {}, cb) end, "zh again")
    assert(still and still.code == "NO_CHAPTER_TRANSLATION", "the Chinese profile is not filled with the original")
    assert(app:languageSettings().mode == "zh", "settings unchanged")

    -- "改用 GPT" retries the missing chapter (not the one on screen) and saves the order with it.
    shown = {}
    reader_open(function()
        app.reading:openChapter(book, "2", {}, function(pub) ReaderPort.open(pub, {chapter_id = "2", user = true, context = book}) end)
    end, "chapter 2 again")
    controller():openChapter(book, "partial", nil, nil)
    wait_until(function() return last_dialog() end, 20, "missing-translation dialog for partial")
    reader_open(function() press(last_dialog(), "改用 GPT") end, "partial under GPT")
    assert(p:position().chapter_id == "partial", "the missing chapter opened")
    assert(app:languageSettings().translators[1] == "gpt", "the new order is saved")
    UIManager.show = real_show
    assert(app:setLanguageSettings({mode = "zh", translators = translators}))

    -- A late cancellation: the network drops and comes back while a chapter is in flight; the job
    -- finishes with no failed chapter.
    assert(app:account():deleteFragments(book.ref.key, profile.key))
    ctl{op = "delay", prefix = "/api/novel/hameln/100/chapter/1", seconds = 1, times = 1}
    local late = assert(app.download:enqueue(book, {kind = "range", title = "断网", chapter_ids = {"1", "2"}}))
    sleep(0.3)
    bus:onNetworkDisconnected()
    bus:onNetworkConnected()
    app:onNetworkConnected()
    wait_until(function() return app:account():getJob(late.job_id).state == "done" end, 30, "job after a reconnect")
    assert(next(app:account():getJob(late.job_id).progress.failed) == nil, "no chapter recorded as failed")

    -- A wenku volume whose download keeps failing while online: three attempts, then failed.
    local saved_retry = Download.WENKU_RETRY
    Download.WENKU_RETRY = {0.2, 0.2}
    ctl{op = "status", prefix = "/files-temp/wenku/", status = 500, times = 10}
    local before_dl = requests("/files%-temp/wenku/")
    local wj = assert(app.download:enqueue(wenku, {kind = "wenku", volume_id = "第二卷.txt", title = "失败"}))
    wait_until(function() return app:account():getJob(wj.job_id).state == "failed" end, 30, "failing wenku job")
    sleep(0.6)
    assert(requests("/files%-temp/wenku/") - before_dl == 3, "three attempts: " .. (requests("/files%-temp/wenku/") - before_dl))
    Download.WENKU_RETRY = saved_retry
    ctl{op = "reset"}

    -- A sign-in that fails while a download runs: the download continues for the same account.
    ctl{op = "delay", prefix = "/api/novel/hameln/100/chapter/3", seconds = 1, times = 1}
    assert(app:account():deleteFragments(book.ref.key, profile.key))
    local during = assert(app.download:enqueue(book, {kind = "range", title = "登录失败", chapter_ids = {"3", "4"}}))
    sleep(0.2)
    local _, wrong = call(function(cb) app.session:login("alice", "nope", cb) end, "wrong password")
    assert(wrong, "the sign-in failed")
    wait_until(function() return app:account():getJob(during.job_id).state == "done" end, 30, "download after a failed sign-in")

    -- While a sign-in is verified nothing starts, and a request decided before it never leaves under
    -- the new credentials.
    ctl{op = "delay", prefix = "/api/user/favored", seconds = 1.5, times = 1}
    local gen_before = bus:sessionGeneration()
    local signed, verifying_seen, refused
    app.session:login("alice", "pw-a", function(ok) signed = ok end)
    wait_until(function() return app.session:isVerifying() end, 10, "verifying")
    verifying_seen = true
    local _, ve = call(function(cb) app.reading:openWenku(wenku, "第一卷.epub", {}, cb) end, "during verification")
    assert(ve and ve.code == "ACCOUNT_CHANGED", "no operation starts while a sign-in is verified")
    bus:submit("ping", {}, {expected_gen = gen_before}, function(_, e) refused = e end)
    assert(refused and refused.code == "ACCOUNT_CHANGED", "a request of the previous generation is refused")
    wait_until(function() return signed ~= nil end, 20, "signed in")
    for _, e in ipairs(server_log()) do
        -- The first hop carries the credentials (the redirected file host never sees them).
        assert(not (e.path:find("^/api/wenku/") and e.user == "alice"), "no wenku request under the new account")
    end
    assert(verifying_seen and signed)
    app.session:logout()
    ctl{op = "reset"}
    print("PASS reader: dialogs, wenku coverage, late cancel, bounded wenku retries, failed and verifying sign-in")

    -- Account isolation (review P0-1, P0-2). A chapter entered as guest, then a sign-in inside the
    -- chapter dwell: nothing of the guest's book is written into alice's account.
    local guest_store = app:account()
    reader_open(function()
        app.reading:openChapter(book, "3", {}, function(pub) ReaderPort.open(pub, {chapter_id = "3", user = true, context = book}) end)
    end, "guest chapter 3")
    assert(p.chapter_timer, "chapter dwell armed")
    assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "sign-in"))
    local alice_store = app:account()
    assert(alice_store ~= guest_store and not p.publication, "the reader no longer writes for the guest's file")
    sleep(3)
    assert(alice_store:getProgress(book.ref.key) == nil, "no guest position in alice's account")
    for _, item in ipairs(alice_store:listOutbox() or {}) do assert(item.target ~= book.ref.key, "no guest intent for alice") end
    -- A download of alice's that is in flight when she signs out: its results are dropped, nothing goes
    -- into the guest's partition, and no further chapter is requested.
    ctl{op = "delay", prefix = "/api/novel/hameln/100/chapter/", seconds = 1.5, times = 3}
    local iso = assert(app.download:enqueue(book, {kind = "range", title = "隔离", chapter_ids = {"3", "4", "5"}, family_key = "iso"}))
    sleep(0.4)
    app.session:logout()
    local out_mark = #server_log()
    local guest_after = app:account()
    sleep(4)
    local later = {}
    for i = out_mark + 1, #server_log() do
        local path = server_log()[i].path
        -- Chapter 3 was sent before the sign-out (the server logs a delayed request when it answers).
        if path:find("/chapter/", 1, true) and not path:find("/chapter/3", 1, true) then later[#later + 1] = path end
    end
    assert(#later == 0, "no further chapter requested after sign-out: " .. table.concat(later, ","))
    assert(guest_after:getJob(iso.job_id) == nil, "alice's job is not in the guest's account")
    for _, pub in ipairs(guest_after:listPublications(book.ref.key) or {}) do
        assert(not pub.family_key:find("^iso"), "no file of alice's job in the guest's account")
    end
    assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "sign-in again"))
    local alice_again = app:account()
    local kept = alice_again:getJob(iso.job_id)
    assert(kept and kept.state ~= "done", "alice's job stays hers, unfinished")
    assert(alice_again:getFragment(book.ref.key, "3", profile.key) == nil, "a result that arrived after the switch was dropped")
    -- A switch of alice's that was requested in the same tick as a sign-out never happens.
    local alice_pub = assert(call(function(cb) app.reading:openChapter(book, "1", {}, cb) end, "alice chapter"))
    local file_before = current_file()
    ReaderPort.open(alice_pub, {chapter_id = "1", user = true, context = book})
    app.session:logout()
    sleep(0.5)
    assert(current_file() == file_before and current_file() ~= alice_pub.path, "no switch to the previous account's file")
    ctl{op = "reset"}
    results.account_isolation = {requests_after_signout = #later}
    print("PASS reader: account switch drops the previous account's reading and download work")

    -- Review r3 regressions (guest from here unless signed in).
    local function chapter_requests(id)
        local n = 0
        for _, e in ipairs(server_log()) do if e.path:match("/chapter/([^/?]+)$") == id then n = n + 1 end end
        return n
    end

    -- P0-1: a failed job of alice's, kept as an object, retried after the switch to the guest: refused,
    -- nothing written for the guest, nothing requested.
    assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "sign-in for the retry check"))
    assert(app:account():deleteFragments(book.ref.key, profile.key))
    ctl{op = "status", prefix = "/api/novel/hameln/100/chapter/1", status = 500, times = 5}
    local alice_job = assert(app.download:enqueue(book, {kind = "range", title = "他人", chapter_ids = {"1"}, family_key = "acct"}))
    wait_until(function() local st = app:account():getJob(alice_job.job_id).state; return st == "failed" or st == "partial" end, 30, "alice job fails")
    alice_job = app:account():getJob(alice_job.job_id)
    ctl{op = "reset"}
    app.session:logout()
    local before_retry = chapter_requests("1")
    local none, ne = app.download:retry(book, alice_job)
    assert(none == nil and ne and ne.code == "NOT_FOUND", "a job of another partition is not retried")
    sleep(0.5)
    assert(app:account():getJob(alice_job.job_id) == nil and chapter_requests("1") == before_retry, "nothing written or requested")

    -- P1-1/P2-1: between sending a sign-in and its answer (authenticating) no operation starts, so no
    -- request decided before it can leave under the credentials the answer installs.
    ctl{op = "delay", prefix = "/api/v1/auth/login", seconds = 1.5, times = 1}
    local auth_done
    app.session:login("alice", "pw-a", function(ok) auth_done = ok end)
    assert(app.session:isTransitioning() and not app.session:isVerifying(), "authenticating")
    local _, during_auth = call(function(cb) app.reading:openWenku(wenku, "第一卷.epub", {}, cb) end, "during authentication")
    assert(during_auth and during_auth.code == "ACCOUNT_CHANGED", "nothing starts while authenticating")
    wait_until(function() return auth_done ~= nil end, 20, "sign-in after the delay")
    app.session:logout()
    ctl{op = "reset"}

    -- P0-2: the account changes after the open was handed over (the reader torn down and ShowingReader
    -- broadcast; the document opens on a later tick): the previous account's file is never opened.
    assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "sign-in for the deferred open"))
    local alice_file = assert(call(function(cb) app.reading:openChapter(book, "2", {}, cb) end, "alice chapter 2"))
    local real_broadcast = UIManager.broadcastEvent
    local handed_then_out = false
    UIManager.broadcastEvent = function(um, ev, ...)
        local r = real_broadcast(um, ev, ...)
        if ev and ev.handler == "onShowingReader" and ReaderPort.isRequested(alice_file.path) then
            handed_then_out = true
            app.session:logout()
        end
        return r
    end
    ReaderPort.open(alice_file, {chapter_id = "2", user = true, context = book})
    sleep(1)
    UIManager.broadcastEvent = real_broadcast
    assert(handed_then_out, "signed out after the hand-over")
    assert(current_file() ~= alice_file.path, "the previous account's file is not opened")
    local guest_pub = assert(call(function(cb) app.reading:openChapter(book, "3", {}, cb) end, "guest chapter 3"))
    reader_open(function()
        if ReaderUI.instance then ReaderUI.instance:switchDocument(guest_pub.path, true) else ReaderUI:showReader(guest_pub.path) end
    end, "guest reader again")

    do
        -- Review r4, opening. (a) Two requests for the same file with no reader open, then a sign-out
        -- before KOReader's deferred openings run: neither opens, the file browser is not in an account
        -- folder. (b) A kept publication of the previous account is refused outright. (c) KOReader's
        -- metadata archive of a Kovelia file is neither offered nor deleted, also when the open is refused.
        assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "sign-in for the same-path opens"))
        local alice_two = assert(call(function(cb) app.reading:openChapter(book, "4", {}, cb) end, "alice chapter 4"))
        local arc_dir = data_root .. "/arc"
        os.execute("mkdir -p '" .. arc_dir .. "'")
        G_reader_settings:saveSetting("document_metadata_arc_folder", arc_dir)
        local arc_file = arc_dir .. "/" .. require("util").partialMD5(alice_two.path) .. ".lua"
        local af = assert(io.open(arc_file, "w")); af:write("return {doc_props = {title = 'archived'}, metadata_arc = {}}\n"); af:close()
        local shown_boxes = 0
        local show_before_arc = UIManager.show
        UIManager.show = function(um, w, ...)
            if w and w.ok_callback and w.cancel_callback then shown_boxes = shown_boxes + 1 end
            return show_before_arc(um, w, ...)
        end
        ReaderUI.instance:onClose()
        sleep(0.2)
        assert(ReaderUI.instance == nil, "no reader open")
        ReaderPort.open(alice_two, {chapter_id = "4", user = true, context = book})
        ReaderPort.open(alice_two, {chapter_id = "4", user = true, context = book})
        app.session:logout()
        sleep(1)
        assert(current_file() ~= alice_two.path, "neither request opened the previous account's file")
        local FileManager = require("apps/filemanager/filemanager")
        assert(FileManager.instance and FileManager.instance.file_chooser, "file browser exists after refused open")
        local fm_path = FileManager.instance.file_chooser.path
        assert(type(fm_path) == "string" and #fm_path > 0 and not fm_path:find("/accounts/", 1, true),
            "file browser outside the accounts: " .. tostring(fm_path))
        assert(ReaderPort.open(alice_two, {chapter_id = "4"}) == nil, "a kept publication of the previous account is refused")
        assert(shown_boxes == 0 and lfs.attributes(arc_file, "mode") == "file" and rawget(ReaderUI, "arc_settings_data") == nil,
            "the archive is not offered, not deleted, not applied")
        UIManager.show = show_before_arc
        G_reader_settings:delSetting("document_metadata_arc_folder")
        local guest_again = assert(call(function(cb) app.reading:openChapter(book, "3", {}, cb) end, "guest chapter 3 again"))
        reader_open(function() ReaderUI:showReader(guest_again.path) end, "guest reader after the refused opens")

        -- (d) An open requested just before a new operation starts in the same tick is not handed over:
        -- the newer operation's chapter is shown. (e) A same-file jump leaves nothing behind that refuses
        -- a later open of that file from KOReader's history.
        -- The newer operation fetches its chapter (not stored, the answer delayed): the older open is due
        -- first and must not take the reader away from it.
        local older = assert(call(function(cb) app.reading:openChapter(book, "5", {}, cb) end, "chapter 5"))
        local bilingual = assert(app.reading:profile(book, nil, {mode = "zh_ja", translators = translators}))
        local store_now = app:account()
        for _, pub in ipairs(store_now:listPublications(book.ref.key, bilingual.key)) do
            os.remove(pub.path); store_now:removePublication(pub.pub_id)
        end
        assert(store_now:deleteFragments(book.ref.key, bilingual.key))
        ctl{op = "delay", prefix = "/api/novel/hameln/100/chapter/1", seconds = 0.8, times = 1}
        reader_open(function()
            ReaderPort.open(older, {chapter_id = "5", user = true, context = book})
            controller():openChapter(book, "1", nil, {profile = bilingual})
        end, "newer operation wins")
        sleep(0.5)
        ctl{op = "reset"}
        assert(p:position().chapter_id == "1", "the newer operation's chapter: " .. tostring(p:position().chapter_id))
        local newer = p.publication
        ReaderPort.open(newer, {chapter_id = "1", user = true, context = book})
        sleep(0.3)
        reader_open(function() ReaderUI:showReader(guest_again.path) end, "away")
        reader_open(function() ReaderUI.instance:switchDocument(newer.path, true) end, "back from history")
        assert(current_file() == newer.path, "the history open is not refused")

        -- (f) Production pack path: the files a pack lists are pinned by their absolute paths while the
        -- worker reads them; a fragment replaced meanwhile keeps its old file until the pack is done.
        local Hash = require("kovelia.core.infra.hash")
        local ctx = assert(app.reading:context())
        local frag = assert(call(function(cb) app.reading:fragment(ctx, book, "2", profile, {}, cb) end, "fragment 2"))
        local packed, pack_err
        app.reading:pack(ctx, book, profile, {frag}, {kind = "chapter", family_key = "pinpack", pinned = false, title = "pin"},
            function(pub, e) packed, pack_err = pub or false, e end)
        assert(app.library.pins[frag.path], "the pack pins the fragment's absolute path")
        local text = "<p>替换后的正文</p>"
        local staged_x = data_root .. "/replace.xhtml"
        local sf = assert(io.open(staged_x, "wb")); sf:write(text); sf:close()
        assert(app.library:commitFragment(ctx.store, book.ref.key, {xhtml_path = staged_x, xhtml_sha256 = Hash.sha256(text),
            chapter_id = "2", profile_key = profile.key, content_revision = "replaced", bytes = #text, title = frag.title,
            complete = true, assets = {}}))
        assert(lfs.attributes(frag.path, "mode") == "file", "the replaced file stays while the pack holds it")
        wait_until(function() return packed ~= nil end, 30, "pack with a replaced fragment")
        assert(packed, "the pack read its files: " .. tostring(pack_err and pack_err.code))
        -- Released; the file remains only while a stored fragment refers to it (a prefetch of chapter 2 may
        -- store the site's text again, at the same content address).
        local referenced = false
        for _, f in ipairs(app:account():allFragments()) do if f.path == frag.path then referenced = true end end
        assert(app.library.pins[frag.path] == nil and app.library.orphans[frag.path] == nil, "released after the pack")
        assert(referenced or lfs.attributes(frag.path, "mode") == nil, "an unreferenced old file is removed with the last pin")

        -- (f2) The original re-entry window (review r2 P0-1): bob's authentication answer is already in the
        -- pipe when a credentialed wenku request decided under alice's generation is submitted; starting the
        -- worker reads the answer inside submit (the sign-in moves on to verifying with bob's token), and the
        -- request is refused before it leaves.
        assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "alice before the re-entry"))
        local wzh = assert(app.reading:profile(wenku, "第一卷.epub"))
        local reentry_mark = #server_log()
        local reentry_done
        app.session:login("bob", "pw-b", function(ok, e) reentry_done = ok or (e and e.code) end)
        local decided_gen = bus:sessionGeneration()
        socket.sleep(0.8)
        local refused_by
        bus:submit("wenku_volume", {novel_id = wenku.ref.novel_id, volume_id = "第一卷.epub", profile = wzh},
            {expected_gen = decided_gen}, function(_, e) refused_by = e and e.code or "sent" end)
        assert(app.session:isVerifying(), "the authentication answer was read inside submit")
        assert(refused_by == "ACCOUNT_CHANGED", "refused: " .. tostring(refused_by))
        wait_until(function() return reentry_done ~= nil end, 20, "bob signed in")
        sleep(0.5)
        for i = reentry_mark + 1, #server_log() do
            local e = server_log()[i]
            assert(not e.path:find("^/api/wenku/"), "no wenku request left (" .. tostring(e.user) .. ")")
        end
        app.session:logout()

        -- (g) Renewal waiters settled by a new sign-in start nothing while it runs, and one failing waiter
        -- does not keep the others waiting. Only the renewal sent before the sign-in reaches the server.
        assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "alice for the renewal checks"))
        ctl{op = "delay", prefix = "/api/v1/auth/refresh", seconds = 1.5, times = 1}
        local r0 = requests("/api/v1/auth/refresh")
        local settled, reentered = {}, nil
        app.session:refresh(function(_, e) settled[1] = e and e.code; error("a failing waiter") end)
        app.session:refresh(function(_, e)
            settled[2] = e and e.code
            app.session:refresh(function(_, e2) reentered = e2 and e2.code end)
        end)
        local again_done
        app.session:login("alice", "pw-a", function(ok, e) again_done = ok or (e and e.code) end)
        assert(settled[1] == "ACCOUNT_CHANGED" and settled[2] == "ACCOUNT_CHANGED", "both waiters settled")
        assert(reentered == "ACCOUNT_CHANGED", "a waiter re-entering during the sign-in starts no renewal")
        wait_until(function() return again_done ~= nil end, 20, "re-sign-in")
        sleep(1.8)
        assert(requests("/api/v1/auth/refresh") - r0 == 1, "only the earlier renewal was sent")

        -- (h) A sign-in replaced while still authenticating: the cookie its late answer carries never
        -- reaches the worker; the current account still renews as itself.
        ctl{op = "delay", prefix = "/api/v1/auth/login", seconds = 1, times = 1}
        local first_done, second_done
        app.session:login("bob", "pw-b", function(ok, e) first_done = ok or (e and e.code) end)
        app.session:login("alice", "wrong", function(ok, e) second_done = ok or (e and e.code) end)
        wait_until(function() return first_done ~= nil and second_done ~= nil end, 20, "both sign-ins answered")
        sleep(0.5)
        assert(first_done == "ACCOUNT_CHANGED" and second_done ~= true, "the first was replaced, the second failed")
        local renewed
        app.session:refresh(function(ok, e) renewed = ok or (e and e.code) end)
        wait_until(function() return renewed ~= nil end, 20, "renewal after the replaced sign-in")
        assert(renewed == true and not app.session:isExpired(), "alice renews as alice: " .. tostring(renewed))

        -- (h2) Review r5 P0-3: callbacks run while a sign-in starts may sign out or sign in again; the
        -- replaced sign-in then stops (no request, no state, nothing persisted). Checked: the session file,
        -- the account partition, the worker's account and the requests the site saw.
        local session_file = app.session.secrets:path("session")
        -- The site logs a request when it answers: the delayed sign-in of (h) lands first.
        sleep(1.2)
        local function login_asks() return requests("/api/v1/auth/login") end
        -- Sign-ins Kovelia dispatched, by user (passed through unchanged).
        local dispatched = {}
        local src = app.session.source.session
        local real_login = src.login
        src.login = function(self_, args, cb)
            dispatched[#dispatched + 1] = args.username
            return real_login(self_, args, cb)
        end
        -- 1. The replaced authentication's own callback signs out.
        app.session:logout()
        ctl{op = "delay", prefix = "/api/v1/auth/login", seconds = 1, times = 1}
        local asks = login_asks()
        local c_done
        app.session:login("bob", "pw-b", function(_, e) if e and e.code == "ACCOUNT_CHANGED" then app.session:logout() end end)
        sleep(0.3)
        app.session:login("alice", "pw-a", function(ok, e) c_done = ok or (e and e.code) end)
        sleep(2)
        assert(c_done == "ACCOUNT_CHANGED", "the sign-in replaced by the sign-out stops: " .. tostring(c_done))
        assert(app.session:accountKey() == "guest" and not app.session:isTransitioning(), "signed out")
        assert(lfs.attributes(session_file, "mode") == nil, "no session file")
        assert(app:account().root:find("/guest", 1, true), "the guest partition")
        assert(bus._synced_account == "guest" and bus:sessionGeneration() >= app.session.generation, "the worker is the guest's")
        assert(#dispatched == 1 and dispatched[1] == "bob" and login_asks() - asks == 1,
            "only the replaced sign-in was sent: " .. table.concat(dispatched, ","))
        -- 2. A renewal waiter settled by a new sign-in signs out; 3. one signs in to another account.
        for _, case in ipairs({"logout", "login"}) do
            assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "alice for the " .. case .. " waiter"))
            ctl{op = "delay", prefix = "/api/v1/auth/refresh", seconds = 1, times = 1}
            local inner_done, outer_done
            app.session:refresh(function()
                if case == "logout" then app.session:logout()
                else app.session:login("alice", "pw-a", function(ok, e) inner_done = ok or (e and e.code) end) end
            end)
            asks, dispatched = login_asks(), {}
            app.session:login("bob", "pw-b", function(ok, e) outer_done = ok or (e and e.code) end)
            wait_until(function() return outer_done ~= nil and (case == "logout" or inner_done ~= nil) end, 20, case .. " waiter")
            sleep(1.5)
            assert(outer_done == "ACCOUNT_CHANGED", case .. ": the outer sign-in stops: " .. tostring(outer_done))
            if case == "logout" then
                assert(app.session:accountKey() == "guest" and lfs.attributes(session_file, "mode") == nil, "signed out by the waiter")
                assert(#dispatched == 0 and login_asks() - asks == 0, "no sign-in request")
            else
                assert(inner_done == true and app.session:accountKey() == app:account():accountKey(), "the waiter's sign-in holds: " .. tostring(inner_done))
                assert(app.session.state.username == "alice" and table.concat(dispatched, ",") == "alice" and login_asks() - asks == 1,
                    "only the waiter's sign-in was sent: " .. table.concat(dispatched, ","))
            end
            app.session:logout()
        end
        -- 4. Review r6 P1-4: during a sign-out, another request settled by the worker move signs in again;
        -- the renewal waiter of the signed-out account runs only after the partition is the guest's.
        assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "alice for the sign-out waiter"))
        ctl{op = "delay", prefix = "/api/v1/auth/refresh", seconds = 1.5, times = 1}
        local in_logout, relogin_in_logout, relogin_done, waiter_saw = false, false, nil, nil
        app.catalog:webDetail({provider_id = "hameln", novel_id = "100"}, function()
            if in_logout and not relogin_in_logout then
                relogin_in_logout = true
                app.session:login("bob", "pw-b", function(ok, e) relogin_done = ok or (e and e.code) end)
            end
        end, {max_age = 0})
        app.session:refresh(function(_, e)
            waiter_saw = {code = e and e.code, session = app.session:accountKey(), root = app:account().root}
        end)
        in_logout = true
        app.session:logout()
        in_logout = false
        assert(relogin_in_logout, "a request settled inside the sign-out signed in again")
        wait_until(function() return waiter_saw ~= nil and relogin_done ~= nil end, 20, "the sign-out waiter")
        assert(waiter_saw.code == "AUTH_REQUIRED" and waiter_saw.session == "guest" and waiter_saw.root:find("/guest", 1, true),
            "the waiter ran after the guest partition: " .. tostring(waiter_saw.code) .. " " .. tostring(waiter_saw.session) .. " " .. waiter_saw.root)
        app.session:logout()
        src.login = real_login
        assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "alice again for (i)"))

        -- (i) Checkpoints refused while a sign-in to the same account runs: a chapter entered and dwelt in,
        -- then the reader closed. Both are written when the sign-in ends (position and website progress).
        local dwell_store = app:account()
        local had = dwell_store:getProgress(book.ref.key)
        local dwell_target = (had and had.chapter_id == "4") and "5" or "4"
        local dwell_pub = assert(call(function(cb) app.reading:openChapter(book, dwell_target, {}, cb) end, "alice dwell chapter"))
        ctl{op = "delay", prefix = "/api/v1/auth/login", seconds = 3.5, times = 1}
        reader_open(function()
            if ReaderUI.instance then ReaderUI.instance:switchDocument(dwell_pub.path, true) else ReaderUI:showReader(dwell_pub.path) end
        end, "alice reader for the dwell")
        ReaderPort.open(dwell_pub, {chapter_id = dwell_target, user = true, context = book})
        wait_until(function() local pos = p.ready and p:position(); return pos and pos.chapter_id == dwell_target end, 20, "at the dwell chapter")
        local same_done
        app.session:login("alice", "pw-a", function(ok, e) same_done = ok or (e and e.code) end)
        sleep(2.6)
        ReaderUI.instance:onClose()
        assert(dwell_store:getProgress(book.ref.key) == nil or dwell_store:getProgress(book.ref.key).chapter_id ~= dwell_target
            or (had and had.chapter_id == dwell_target), "nothing written during the sign-in")
        wait_until(function() return same_done ~= nil end, 20, "same-account sign-in")
        assert(same_done == true and app:account() == dwell_store, "the same account stays")
        sleep(0.5)
        local got = dwell_store:getProgress(book.ref.key)
        assert(got and got.chapter_id == dwell_target, "the refused checkpoints are written: " .. tostring(got and got.chapter_id))
        wait_until(function() return server_history("alice", "hameln/100") ~= nil end, 15, "progress reached the site")
        assert(tostring(server_history("alice", "hameln/100")):find(dwell_target, 1, true), "the website progress is the dwelt chapter: "
            .. tostring(server_history("alice", "hameln/100")))

        -- (i2) Review r5 P1-2. A move after the refused snapshot survives the settlement: the book closed
        -- right after it records the newer position. A settlement that cannot write (a real SQLite
        -- trigger on the progress table) keeps its duty; the next checkpoint writes the chapter entry
        -- first, then its own position.
        local SQ3 = require("lua-ljsqlite3/init")
        local function on_db(sql)
            local c = SQ3.open(app:accountPath(app.session:accountKey()))
            local stmt = c:prepare(sql)
            stmt:step()
            stmt:close()
            c:close()
        end
        local function dwell_in(id, before_sign_in)
            local pub = assert(call(function(cb) app.reading:openChapter(book, id, {}, cb) end, "chapter " .. id))
            reader_open(function()
                if ReaderUI.instance then ReaderUI.instance:switchDocument(pub.path, true) else ReaderUI:showReader(pub.path) end
            end, "reader at " .. id)
            ReaderPort.open(pub, {chapter_id = id, user = true, context = book})
            wait_until(function() local pos = p.ready and p:position(); return pos and pos.chapter_id == id end, 20, "at " .. id)
            ctl{op = "delay", prefix = "/api/v1/auth/login", seconds = 3, times = 1}
            if before_sign_in then before_sign_in() end
            local sign_in_end
            app.session:login("alice", "pw-a", function(ok, e) sign_in_end = ok or (e and e.code) end)
            sleep(ReaderPort.CHAPTER_DWELL + 0.6)
            return function() return sign_in_end end
        end
        local moved_target = dwell_target == "4" and "5" or "4"
        local settled_a = dwell_in(moved_target)
        local x_snap = ReaderUI.instance.document:getXPointer()
        ReaderUI.instance.rolling:onGotoViewRel(1)
        sleep(0.4)
        local y_moved = ReaderUI.instance.document:getXPointer()
        assert(y_moved ~= x_snap, "moved after the snapshot")
        wait_until(function() return settled_a() ~= nil end, 20, "sign-in after the move")
        sleep(0.2)
        ReaderUI.instance:onClose()
        sleep(0.2)
        local closed_moved = dwell_store:getProgress(book.ref.key)
        assert(closed_moved and closed_moved.position.xpointer == y_moved, "the newer position is recorded at close")
        local failing_target = moved_target == "4" and "5" or "4"
        -- The refusal during the sign-in does not touch the database; the settlement's writes then fail.
        local settled_b = dwell_in(failing_target, function()
            on_db("CREATE TRIGGER kvl_p12_u BEFORE UPDATE ON progress BEGIN SELECT RAISE(ABORT, 'test: busy'); END")
            on_db("CREATE TRIGGER kvl_p12_i BEFORE INSERT ON progress BEGIN SELECT RAISE(ABORT, 'test: busy'); END")
        end)
        wait_until(function() return settled_b() ~= nil end, 20, "sign-in with failing writes")
        sleep(0.3)
        assert(p._deferred_map and p._deferred_map[book.ref.key] and p._deferred_map[book.ref.key].chapter, "the chapter entry stays due after a failed settlement")
        assert(dwell_store:getProgress(book.ref.key).chapter_id ~= failing_target, "nothing written yet")
        on_db("DROP TRIGGER kvl_p12_u")
        on_db("DROP TRIGGER kvl_p12_i")
        ReaderUI.instance:onClose()
        sleep(0.3)
        assert(dwell_store:getProgress(book.ref.key).chapter_id == failing_target and not p:hasDeferred(book.ref.key), "written by the next checkpoint")
        wait_until(function() return tostring(server_history("alice", "hameln/100")):find(failing_target, 1, true) end, 15,
            "the website progress of the chapter entry")

        -- (i2b) Review r6 P1-5: the settlement writes the newer position but not the chapter entry's website
        -- intent (a real trigger on the outbox only). Retrying that entry later sends its intent and never
        -- moves the local position back.
        local intent_target = failing_target == "4" and "5" or "4"
        local settled_p15 = dwell_in(intent_target, function()
            on_db("CREATE TRIGGER kvl_p15_o BEFORE INSERT ON sync_outbox BEGIN SELECT RAISE(ABORT, 'test: busy'); END")
        end)
        local x_entry = ReaderUI.instance.document:getXPointer()
        ReaderUI.instance.rolling:onGotoViewRel(1)
        local y_newer = ReaderUI.instance.document:getXPointer()
        assert(y_newer ~= x_entry, "moved after the entry")
        ReaderUI.instance:onClose()
        wait_until(function() return settled_p15() ~= nil end, 20, "sign-in with a failing outbox")
        sleep(0.3)
        local d15 = p._deferred_map and p._deferred_map[book.ref.key]
        assert(d15 and d15.chapter and d15.chapter.intent_only and not d15.latest, "only the entry's website intent stays due")
        assert(dwell_store:getProgress(book.ref.key).position.xpointer == y_newer, "the newer position is written")
        on_db("DROP TRIGGER kvl_p15_o")
        assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "alice again settles the entry"))
        sleep(0.3)
        assert(not p:hasDeferred(book.ref.key), "nothing left due")
        assert(dwell_store:getProgress(book.ref.key).position.xpointer == y_newer, "the local position stays the newer one")
        wait_until(function() return tostring(server_history("alice", "hameln/100")):find(intent_target, 1, true) end, 15,
            "the entry's website progress")

        -- (i3) Review r5 P1-3: what the previous session learned of the paused-history switch is void
        -- before a deferred chapter entry is synced after a same-account sign-in. Paused -> resumed on the
        -- site during the sign-in: the entry reaches the site. Not paused -> paused: it is skipped, the
        -- baseline stays.
        local function history_puts()
            local n = 0
            for _, e in ipairs(server_log()) do
                if e.method == "PUT" and e.path:find("^/api/user/read%-history/hameln/100") then n = n + 1 end
            end
            return n
        end
        do
            local old_settled = dwell_in("2", function()
                on_db([[CREATE TRIGGER kvl_old BEFORE INSERT ON sync_outbox
                    WHEN NEW.payload LIKE '%"chapter_id":"2"%' BEGIN SELECT RAISE(ABORT, 'old intent'); END]])
            end)
            ReaderUI.instance.rolling:onGotoViewRel(1)
            ReaderUI.instance:onClose()
            wait_until(function() return old_settled() ~= nil end, 20, "old chapter refused")
            local deferred = p._deferred_map[book.ref.key]
            assert(deferred and deferred.chapter.intent_only, "only X's intent is outstanding")
            local puts = history_puts()
            local z = assert(call(function(cb) app.reading:openChapter(book, failing_target, {}, cb) end, "new chapter"))
            reader_open(function() ReaderPort.open(z, {chapter_id = failing_target, user = true, context = book}) end, "Z")
            wait_until(function() return history_puts() > puts and not dwell_store:getIntent("progress", book.ref.key) end, 15, "Z synced")
            assert(not p:hasDeferred(book.ref.key), "Z supersedes X's outstanding intent")
            on_db("DROP TRIGGER kvl_old")
            assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "no replay on login"))
            sleep(0.5)
            assert(dwell_store:getProgress(book.ref.key).chapter_id == failing_target and not dwell_store:getIntent("progress", book.ref.key))
            assert(history_puts() == puts + 1 and dwell_store:getSyncState(book.ref.key).baseline_chapter == failing_target
                and tostring(server_history("alice", "hameln/100")):find(failing_target, 1, true), "only Z reached the site")
        end

        do
            -- Review r8 P1-4: a conflict decision commits or drops the work's website progress intent;
            -- ReaderPort then drops that work's old deferred chapter intent, while another work's
            -- deferred checkpoint is untouched and the decision's failed writes keep the old duty.
            local r8_range = assert(app.download:enqueue(book, {kind = "range", title = "r8 决定",
                chapter_ids = {"4", "5"}, family_key = "r8p14"}))
            wait_until(function() return app:account():getJob(r8_range.job_id).state == "done" end, 60, "r8 conflict range book")
            local r8_book2 = assert(call(function(cb) app.catalog:webDetail({provider_id = "syosetu", novel_id = "n200"}, cb) end,
                "r8 second work"))
            local r8_pub2 = assert(call(function(cb) app.reading:openChapter(r8_book2, "a1", {}, cb) end, "r8 second work chapter"))
            local function p14_puts_of(chapter_id)
                local n = 0
                for _, ent in ipairs(server_log()) do
                    if ent.method == "PUT" and ent.path:find("^/api/user/read%-history/hameln/100") and ent.body == chapter_id then
                        n = n + 1
                    end
                end
                return n
            end
            local function p14_pick(banned)
                for _, ch in ipairs({"1", "2", "3"}) do if not banned[ch] then return ch end end
                error("r8: no spare chapter")
            end
            local function p14_run(p14_choice)
                local p14_ref = book.ref
                local p14_x, p14_y = "4", "5"
                on_db("CREATE TRIGGER kvl_r8_x BEFORE INSERT ON sync_outbox WHEN NEW.payload LIKE '%\"chapter_id\":\"" .. p14_x
                    .. "\"%' BEGIN SELECT RAISE(ABORT, 'r8: blocked X'); END")
                on_db("CREATE TRIGGER kvl_r8_b2 BEFORE INSERT ON sync_outbox WHEN NEW.payload LIKE '%\"novel_id\":\"n200\"%' "
                    .. "BEGIN SELECT RAISE(ABORT, 'r8: blocked other'); END")
                -- Another work's deferred chapter checkpoint survives a same-account sign-in whose outbox insert fails.
                reader_open(function()
                    if ReaderUI.instance then ReaderUI.instance:switchDocument(r8_pub2.path, true) else ReaderUI:showReader(r8_pub2.path) end
                end, "r8 other work reader")
                ReaderPort.open(r8_pub2, {chapter_id = "a1", user = true, context = r8_book2})
                wait_until(function() local pos = p.ready and p:position(); return pos and pos.chapter_id == "a1" end, 20,
                    "r8 other work at a1")
                local p14_other_done
                ctl{op = "delay", prefix = "/api/v1/auth/login", seconds = 3, times = 1}
                app.session:login("alice", "pw-a", function(ok, e) p14_other_done = ok or (e and e.code) end)
                sleep(ReaderPort.CHAPTER_DWELL + 0.6)
                wait_until(function() return p14_other_done ~= nil end, 20, "r8 other work sign-in")
                sleep(0.3)
                assert(p14_other_done == true, "r8 other work sign-in: " .. tostring(p14_other_done))
                local p14_d2 = p._deferred_map and p._deferred_map[r8_book2.ref.key]
                assert(p14_d2 and p14_d2.chapter and p14_d2.chapter.position.chapter_id == "a1",
                    "other work's deferred chapter intent waits")
                -- Chapter X's website intent fails during sign-in verification; the later position Y writes locally.
                local p14_settled = dwell_in(p14_x)
                controller():step(1)
                ReaderUI.instance:onClose()
                wait_until(function() return p14_settled() ~= nil end, 20, "r8 sign-in after moving to Y")
                sleep(0.3)
                assert(p14_settled() == true, "r8 sign-in: " .. tostring(p14_settled()))
                local p14_d = p._deferred_map and p._deferred_map[p14_ref.key]
                assert(p14_d and p14_d.chapter and p14_d.chapter.intent_only and not p14_d.latest,
                    "X's website intent stays intent_only after Y's local position was written")
                assert(dwell_store:getProgress(p14_ref.key).chapter_id == p14_y, "Y is the local position")
                assert(p._deferred_map[r8_book2.ref.key] and p._deferred_map[r8_book2.ref.key].chapter,
                    "other work's deferred checkpoint survived the second sign-in")
                -- A third site value S observed through fresh detail forms a real conflict (site S vs local Y).
                local p14_prev = dwell_store:getSyncState(p14_ref.key).baseline_chapter
                local p14_s = p14_pick({[p14_x] = true, [p14_y] = true, [tostring(p14_prev)] = true})
                ctl{op = "set_history", user = "alice", key = "hameln/100", chapter = p14_s}
                assert(call(function(cb) app.catalog:webDetail({provider_id = "hameln", novel_id = "100"}, cb, {max_age = -1}) end,
                    "r8 conflict detail").detail.last_read_chapter_id == p14_s)
                local p14_cf = assert(app.sync:conflict(p14_ref), "conflict formed from the site value")
                assert(p14_cf.site_chapter == p14_s and p14_cf.local_chapter == p14_y, "conflict S vs Y")
                if p14_choice == "local" then
                    -- The outbox write fails: the old deferred chapter intent must stay.
                    on_db("CREATE TRIGGER kvl_r8_outbox BEFORE INSERT ON sync_outbox WHEN NEW.target = '" .. p14_ref.key
                        .. "' BEGIN SELECT RAISE(ABORT, 'r8: outbox'); END")
                    local p14_id, p14_err = app.sync:resolveUseLocal(p14_ref)
                    assert(p14_id == nil and p14_err ~= nil, "outbox failure reported")
                    on_db("DROP TRIGGER kvl_r8_outbox")
                    p14_d = p._deferred_map and p._deferred_map[p14_ref.key]
                    assert(p14_d and p14_d.chapter and p14_d.chapter.intent_only and p14_d.chapter.position.chapter_id == p14_x,
                        "old chapter intent kept after outbox failure")
                    -- That failed write moved the baseline and cleared the conflict: observe another site value.
                    p14_s = p14_pick({[p14_s] = true, [p14_x] = true, [p14_y] = true,
                        [tostring(dwell_store:getSyncState(p14_ref.key).baseline_chapter)] = true})
                    ctl{op = "set_history", user = "alice", key = "hameln/100", chapter = p14_s}
                    assert(call(function(cb) app.catalog:webDetail({provider_id = "hameln", novel_id = "100"}, cb, {max_age = -1}) end,
                        "r8 conflict detail again").detail.last_read_chapter_id == p14_s)
                    p14_cf = assert(app.sync:conflict(p14_ref), "new conflict after the failed outbox write")
                    assert(p14_cf.site_chapter == p14_s and p14_cf.local_chapter == p14_y)
                end
                -- The baseline write fails: the old deferred chapter intent and the conflict stay.
                on_db("CREATE TRIGGER kvl_r8_base BEFORE UPDATE ON sync_state WHEN OLD.book_key = '" .. p14_ref.key
                    .. "' BEGIN SELECT RAISE(ABORT, 'r8: baseline'); END")
                if p14_choice == "local" then
                    local p14_id, p14_err = app.sync:resolveUseLocal(p14_ref)
                    assert(p14_id == nil and p14_err ~= nil, "baseline failure reported")
                else
                    local p14_site, p14_err = app.sync:resolveUseSite(p14_ref)
                    assert(p14_site == nil and p14_err ~= nil, "site baseline failure reported")
                end
                on_db("DROP TRIGGER kvl_r8_base")
                p14_d = p._deferred_map and p._deferred_map[p14_ref.key]
                assert(p14_d and p14_d.chapter and p14_d.chapter.intent_only and p14_d.chapter.position.chapter_id == p14_x,
                    "old chapter intent kept after the failed decision")
                p14_cf = assert(app.sync:conflict(p14_ref), "failed decision kept the conflict")
                assert(p14_cf.site_chapter == p14_s)
                -- The real decision commits or drops the work's website intent.
                if p14_choice == "local" then
                    assert(app.sync:resolveUseLocal(p14_ref))
                    wait_until(function()
                        return not app.sync.running and dwell_store:getIntent("progress", p14_ref.key) == nil
                    end, 20, "r8 local decision synced")
                    assert(tostring(server_history("alice", "hameln/100")) == p14_y, "site took the local Y")
                    assert(dwell_store:getSyncState(p14_ref.key).baseline_chapter == p14_y, "baseline is Y")
                else
                    assert(app.sync:resolveUseSite(p14_ref) == p14_s)
                    assert(tostring(server_history("alice", "hameln/100")) == p14_s, "site keeps S")
                    assert(dwell_store:getSyncState(p14_ref.key).baseline_chapter == p14_s, "baseline is S")
                end
                local p14_hd = p._deferred_map and p._deferred_map[p14_ref.key]
                assert(not (p14_hd and p14_hd.chapter), "the decision superseded the old chapter intent")
                assert(p._deferred_map and p._deferred_map[r8_book2.ref.key] and p._deferred_map[r8_book2.ref.key].chapter,
                    "another work's deferred checkpoint untouched")
                local p14_x_puts = p14_puts_of(p14_x)
                on_db("DROP TRIGGER kvl_r8_x")
                on_db("DROP TRIGGER kvl_r8_b2")
                -- With the fault gone: one more local checkpoint, then a same-account sign-in.
                local p14_cp = assert(call(function(cb) app.reading:openChapter(book, p14_y, {}, cb) end, "r8 checkpoint book"))
                reader_open(function()
                    if ReaderUI.instance then ReaderUI.instance:switchDocument(p14_cp.path, true) else ReaderUI:showReader(p14_cp.path) end
                end, "r8 checkpoint reader")
                ReaderPort.open(p14_cp, {chapter_id = p14_y, user = true, context = book})
                wait_until(function() local pos = p.ready and p:position(); return pos and pos.chapter_id == p14_y end, 20, "r8 checkpoint at Y")
                ReaderUI.instance.rolling:onGotoViewRel(1)
                sleep(0.2)
                ReaderUI.instance:onClose()
                sleep(0.3)
                assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "r8 re-login after decision"))
                wait_until(function()
                    return not app.sync.running and dwell_store:getIntent("progress", r8_book2.ref.key) == nil
                        and tostring(server_history("alice", "syosetu/n200")) == "a1"
                end, 20, "other work's deferred checkpoint settles")
                assert(not p:hasDeferred(r8_book2.ref.key), "other work's deferred checkpoint settled")
                local p14_expected = p14_choice == "local" and p14_y or p14_s
                assert(p14_puts_of(p14_x) == p14_x_puts, "no PUT for the superseded chapter X")
                assert(tostring(server_history("alice", "hameln/100")) == p14_expected, "site holds the chosen value")
                assert(dwell_store:getSyncState(p14_ref.key).baseline_chapter == p14_expected, "baseline holds the chosen value")
            end
            p14_run("local")
            p14_run("site")
        end
        -- The switch is read once per network session: a reconnect starts a new one.
        ctl{op = "set_paused", user = "alice", value = true}
        app:onNetworkConnected()
        local primed = assert(call(function(cb) app.reading:openChapter(book, "1", {}, cb) end, "chapter 1 while paused"))
        reader_open(function() ReaderPort.open(primed, {chapter_id = "1", user = true, context = book}) end, "reader at 1")
        wait_until(function() return app.sync.paused == true end, ReaderPort.CHAPTER_DWELL + 10,
            "the paused switch is known: " .. tostring(app.sync.paused) .. ", outbox " .. #app:account():listOutbox())
        local puts_a = history_puts()
        local settled_c = dwell_in("2", function() ctl{op = "set_paused", user = "alice", value = false} end)
        wait_until(function() return settled_c() ~= nil end, 20, "sign-in while the site resumes")
        wait_until(function() return history_puts() > puts_a end, 15, "the deferred entry reaches the site")
        assert(tostring(server_history("alice", "hameln/100")):find("2", 1, true), "chapter 2 on the site")
        local puts_b = history_puts()
        local settled_d = dwell_in("3", function() ctl{op = "set_paused", user = "alice", value = true} end)
        wait_until(function() return settled_d() ~= nil end, 20, "sign-in while the site pauses")
        sleep(1.5)
        assert(history_puts() == puts_b, "nothing sent to a paused history")
        assert(#app:account():listOutbox() == 0, "the intent was settled as skipped")
        assert(app:account():getSyncState(book.ref.key).baseline_chapter ~= "3", "the baseline stays")
        ctl{op = "set_paused", user = "alice", value = false}
        app.session:logout()
        local guest_back = assert(call(function(cb) app.reading:openChapter(book, "3", {}, cb) end, "guest chapter 3 back"))
        reader_open(function() ReaderUI:showReader(guest_back.path) end, "guest reader after the dwell checks")
    end

    -- P1-2: a chapter entered just before a sign-in that then fails: its checkpoint, refused while the
    -- sign-in ran, is written once the guest stays.
    local prev = app:account():getProgress(book.ref.key)
    local target = (prev and prev.chapter_id == "4") and "5" or "4"
    ctl{op = "delay", prefix = "/api/v1/auth/login", seconds = 3, times = 1}
    -- The chapter may be in the open file (a jump, no new ReaderReady): wait for the position itself.
    app.reading:openChapter(book, target, {}, function(pub) ReaderPort.open(pub, {chapter_id = target, user = true, context = book}) end)
    wait_until(function() local pos = p.ready and p:position(); return pos and pos.chapter_id == target end, 30,
        "chapter before a failing sign-in")
    local failed_login
    app.session:login("alice", "wrong", function(ok) failed_login = ok == nil end)
    wait_until(function() return failed_login ~= nil end, 15, "failing sign-in")
    sleep(0.3)
    local after = app:account():getProgress(book.ref.key)
    assert(after and after.chapter_id == target, "the chapter refused during the sign-in is recorded: " .. tostring(after and after.chapter_id))
    ctl{op = "reset"}

    -- P1-3: a wenku job waiting for its retry (the time is stored with the job) does not hold back a
    -- web download queued after it.
    local saved_wait = Download.WENKU_RETRY
    Download.WENKU_RETRY = {4, 4}
    ctl{op = "status", prefix = "/files-temp/wenku/", status = 500, times = 1}
    local wenku_at_wait = requests("/files%-temp/wenku/")
    -- A volume with no local file (the first one is already downloaded and would not be fetched).
    local waiting = assert(app.download:enqueue(wenku, {kind = "wenku", volume_id = "第二卷.txt", title = "等待重试"}))
    wait_until(function()
        local j = app:account():getJob(waiting.job_id)
        return j.state == "queued" and (j.progress.retry_at or 0) > os.time()
    end, 15, "wenku job waits for its retry: " .. tostring(app:account():getJob(waiting.job_id).state))
    assert(app:account():deleteFragments(book.ref.key, profile.key))
    local t_next = now()
    local next_job = assert(app.download:enqueue(book, {kind = "range", title = "其后", chapter_ids = {"5"}, family_key = "after"}))
    wait_until(function() return app:account():getJob(next_job.job_id).state == "done" end, 15, "the later job")
    assert(now() - t_next < 3 and requests("/files%-temp/wenku/") - wenku_at_wait == 1, "the later job ran during the wait")
    wait_until(function() return app:account():getJob(waiting.job_id).state == "done" end, 20, "wenku job after its wait")
    Download.WENKU_RETRY = saved_wait
    ctl{op = "reset"}

    -- P1-5: a volume download of the family name of an earlier range download leaves that book alone.
    local r1 = assert(app.download:enqueue(book, {kind = "range", title = "同名", chapter_ids = {"1"}, family_key = "fam"}))
    wait_until(function() return app:account():getJob(r1.job_id).state == "done" end, 30, "range fam")
    local vol_fam = assert(app.download:enqueue(book, {kind = "volume", title = "同名卷", chapter_ids = {"1", "2"}, family_key = "fam"}))
    wait_until(function() return app:account():getJob(vol_fam.job_id).state == "done" end, 30, "volume fam")
    local kinds = {}
    for _, pub in ipairs(app:account():listPublications(book.ref.key, profile.key)) do
        if pub.family_key == "fam#1" then kinds[pub.kind] = true end
    end
    assert(kinds.range and kinds.volume, "both books of the family name kept")

    -- P1-7: ja -> zh while reading a chapter Sakura has no text for; "改用 GPT" keeps zh.
    local seen = {}
    local show = UIManager.show
    UIManager.show = function(um, w, ...) seen[#seen + 1] = w; return show(um, w, ...) end
    assert(app:setLanguageSettings({mode = "ja", translators = {"sakura"}}))
    reader_open(function()
        app.reading:openChapter(book, "partial", {}, function(pub) ReaderPort.open(pub, {chapter_id = "partial", user = true, context = book}) end)
    end, "partial in Japanese")
    controller():switchLanguage({mode = "zh", translators = {"sakura"}})
    local dialog
    wait_until(function()
        for i = #seen, 1, -1 do if seen[i].buttons then dialog = seen[i]; return true end end
    end, 20, "missing translation after ja -> zh")
    reader_open(function() press(dialog, "改用 GPT") end, "partial under GPT")
    UIManager.show = show
    local now_settings = app:languageSettings()
    assert(now_settings.mode == "zh" and now_settings.translators[1] == "gpt", "zh kept, GPT first")
    assert(p:position().chapter_id == "partial" and p.publication.profile_key ~= Language.original("web").key, "zh text of partial")
    assert(app:setLanguageSettings({mode = "zh", translators = translators}))

    do
        -- Review r6 P1-7: the missing-translation dialog shown under an outdated mirror (before the delayed
        -- comparison); after it ran, "改用 GPT" keeps GlobalDB's mode and the rest of its order.
        local seen6 = {}
        local show6 = UIManager.show
        UIManager.show = function(um, w, ...) seen6[#seen6 + 1] = w; return show6(um, w, ...) end
        assert(app:setLanguageSettings({mode = "zh_ja", translators = {"sakura", "youdao"}}))
        -- Another chapter on screen, so whatever profile the retry picks opens a new file.
        reader_open(function()
            app.reading:openChapter(book, "2", {}, function(pub) ReaderPort.open(pub, {chapter_id = "2", user = true, context = book}) end)
        end, "chapter 2 before the outdated mirror")
        app._language, app._language_checked = Language.settings({mode = "zh", translators = {"sakura"}}), false
        controller():openChapter(book, "partial", nil, nil)
        local dlg6
        wait_until(function()
            for i = #seen6, 1, -1 do if seen6[i].buttons then dlg6 = seen6[i]; return true end end
        end, 20, "missing translation under the outdated mirror")
        assert(app:_checkLanguage())
        reader_open(function() press(dlg6, "改用 GPT") end, "partial under GPT after the comparison")
        UIManager.show = show6
        local s6 = app:languageSettings()
        assert(s6.mode == "zh_ja" and table.concat(s6.translators, ",") == "gpt,sakura,youdao",
            "GlobalDB's mode and order kept: " .. s6.mode .. " " .. table.concat(s6.translators, ","))
        assert(p:position().chapter_id == "partial", "the missing chapter opened")
        assert(app:setLanguageSettings({mode = "zh", translators = translators}))
    end

    -- P1-10: a downloaded book opened from history (no context) while offline and with no detail cached
    -- (a sync invalidated it): the next chapter's book is found from the saved chapter order.
    local first_book
    for _, pub in ipairs(app:account():listPublications(book.ref.key, profile.key)) do
        if pub.family_key == "budget#1" then first_book = pub end
    end
    assert(first_book, "budget#1 downloaded")
    -- Profile B's chapters 3 and 4, each its own book, for the switch while offline (review r5 P1-5).
    local b_settings = {mode = "zh_ja", translators = {"gpt", "sakura"}}
    local b_profile = assert(app.reading:profile(book, nil, b_settings))
    assert(app:setLanguageSettings(b_settings))
    for _, id in ipairs({"3", "4"}) do
        local bj = assert(app.download:enqueue(book, {kind = "range", title = "B" .. id, chapter_ids = {id}, family_key = "offB" .. id}))
        wait_until(function() return app:account():getJob(bj.job_id).state == "done" end, 30, "B book " .. id)
    end
    assert(app:setLanguageSettings({mode = "zh", translators = translators}))
    reader_open(function() ReaderUI.instance:switchDocument(first_book.path, true) end, "history open of budget#1")
    -- After a restart nothing of the work is in memory (this process kept the context of the same book).
    p.context, p.context_book = nil, nil
    assert(app:account():clearCache())
    bus:onNetworkDisconnected()
    -- The translator order changed since the download (review r4 P1-12): the next book is still found
    -- under the profile it was downloaded with.
    local reordered = {}
    for i = #translators, 1, -1 do reordered[#reordered + 1] = translators[i] end
    assert(app:setLanguageSettings({mode = "zh", translators = reordered}))
    assert(app.reading:profile(book).key ~= profile.key, "the settings now name another profile")
    ReaderUI.instance.rolling:onGotoPercent(100)
    sleep(0.2)
    reader_open(function() controller():step(1) end, "next book offline")
    assert(p:position().chapter_id == "3", "chapter 3 from the next downloaded book: " .. tostring(p:position().chapter_id))
    -- Still offline, switched to B: the next file is B's chapter 4, not the first book's profile again.
    reader_open(function() controller():switchLanguage(b_settings) end, "switched to B offline")
    assert(p.publication.profile_key == b_profile.key and p:position().chapter_id == "3", "B's chapter 3")
    ReaderUI.instance.rolling:onGotoPercent(100)
    sleep(0.2)
    reader_open(function() controller():step(1) end, "next file under B")
    assert(p:position().chapter_id == "4" and p.publication.profile_key == b_profile.key,
        "B's chapter 4: " .. tostring(p:position().chapter_id) .. " " .. tostring(p.publication.profile_key == profile.key and "A" or "?"))
    assert(app:setLanguageSettings({mode = "zh", translators = translators}))
    bus:onNetworkConnected()
    app:onNetworkConnected()

    do
        -- Review r4, downloads. (a) alice and bob each have a failed job of the same id; alice's handle,
        -- retried while bob is signed in, changes nothing of bob's.
        local function chapter_asks(id)
            local n = 0
            for _, e in ipairs(server_log()) do if e.path:match("/chapter/([^/?]+)$") == id then n = n + 1 end end
            return n
        end
        local function failed_job(who, pw)
            assert(call(function(cb) app.session:login(who, pw, cb) end, "sign-in " .. who))
            assert(app:account():deleteFragments(book.ref.key, profile.key))
            ctl{op = "status", prefix = "/api/novel/hameln/100/chapter/2", status = 500, times = 1}
            local j = assert(app.download:enqueue(book, {kind = "range", title = "同号", chapter_ids = {"2"}, family_key = "same-id"}))
            wait_until(function() local st = app:account():getJob(j.job_id).state; return st == "failed" or st == "partial" end, 30, who .. " job fails")
            return app:account():getJob(j.job_id)
        end
        local alice_handle = failed_job("alice", "pw-a")
        local bob_job = failed_job("bob", "pw-b")
        assert(alice_handle.job_id == bob_job.job_id, "the same job id in both accounts")
        local asked2 = chapter_asks("2")
        local none2, ne2 = app.download:retry(book, alice_handle)
        sleep(0.5)
        assert(none2 == nil and ne2 and ne2.code == "NOT_FOUND", "alice's handle is refused under bob")
        assert(app:account():getJob(bob_job.job_id).state == bob_job.state and chapter_asks("2") == asked2, "bob's job untouched")

        -- (b) An overlapping selection cannot claim the older range's family. Retrying the older
        -- job must leave the newer selection's extra chapters intact.
        app.download.limits = {max_chapters = 2, max_xhtml_bytes = 64 * 1024 * 1024, max_asset_bytes = 64 * 1024 * 1024}
        assert(app:account():deleteFragments(book.ref.key, profile.key))
        ctl{op = "status", prefix = "/api/novel/hameln/100/chapter/2", status = 500, times = 1}
        local old_job = assert(app.download:enqueue(book, {kind = "range", title = "旧", chapter_ids = {"1", "2"}, family_key = "fx"}))
        wait_until(function() return app:account():getJob(old_job.job_id).state == "partial" end, 30, "older job partial")
        local new_job = assert(app.download:enqueue(book, {kind = "range", title = "新", chapter_ids = {"1", "2", "3", "4"}, family_key = "fx"}))
        wait_until(function() local st = app:account():getJob(new_job.job_id).state; return st ~= "queued" and st ~= "running" end, 30,
            "newer job: " .. tostring(app:account():getJob(new_job.job_id).state) .. " running " .. tostring(app.download.running and app.download.running.job.job_id)
            .. " paused " .. tostring(app.download.paused) .. " halted " .. tostring(app.download.halted))
        assert(app:account():getJob(new_job.job_id).state == "done", "newer job done: " .. app:account():getJob(new_job.job_id).state)
        assert(app.download:retry(book, app:account():getJob(old_job.job_id)))
        wait_until(function() return app:account():getJob(old_job.job_id).state == "done" end, 30, "older job retried")
        local second
        for _, pub in ipairs(app:account():listPublications(book.ref.key, profile.key)) do
            if pub.family_key == new_job.spec.family_key .. "#2" then second = pub end
        end
        assert(old_job.spec.family_key ~= new_job.spec.family_key, "overlapping ranges have independent families")
        assert(second and second.chapter_index["3"] and second.chapter_index["4"] and lfs.attributes(second.path, "mode") == "file",
            "the newer job's second book (3-4) stays")
        app.download.limits = saved_limits

        -- (c) Suspend while a wenku job waits for its retry: nothing runs or is written while suspended;
        -- on resume the job runs.
        local saved_wait2 = Download.WENKU_RETRY
        -- The queue clock has whole seconds: a shorter wait can already be due when it is saved.
        Download.WENKU_RETRY = {2, 2}
        ctl{op = "status", prefix = "/files-temp/wenku/", status = 500, times = 1}
        local before_s = requests("/files%-temp/wenku/")
        local sj = assert(app.download:enqueue(wenku, {kind = "wenku", volume_id = "第二卷.txt", title = "休眠等待"}))
        wait_until(function() local j = app:account():getJob(sj.job_id); return j.state == "queued" and (j.progress.retry_at or 0) > 0 end, 15, "waiting")
        local updated = app:account():getJob(sj.job_id).updated_at
        local save_mark = #calls
        -- Use the plugin's production lifecycle order (ReaderUI.instance.kovelia:onSuspend/onResume).
        ReaderUI.instance.kovelia:onSuspend()
        assert(app.download._timer == nil, "retry timer disarmed on suspend")
        sleep(2.5)
        local while_asleep = app:account():getJob(sj.job_id)
        local save_calls = 0
        for _, c in ipairs(calls_since(save_mark)) do if c:find("saveJob", 1, true) then save_calls = save_calls + 1 end end
        assert(requests("/files%-temp/wenku/") - before_s == 1 and while_asleep.state == "queued"
            and while_asleep.updated_at == updated and save_calls == 0,
            "nothing ran or was written while suspended (saveJob=" .. save_calls .. ")")
        ReaderUI.instance.kovelia:onResume()
        wait_until(function() return app:account():getJob(sj.job_id).state == "done" end, 20, "wenku job after resume")
        Download.WENKU_RETRY = saved_wait2
        app.session:logout()
    end

    do
        -- Review r5 P0-1/P0-2: Kovelia's opening holds its own request; KOReader's own openings never pass
        -- through it (a deferred showReader scheduled before it, a direct doShowReader as on an SDL drop
        -- or an Android intent). Kovelia files never read or write KOReader's metadata archive, a foreign
        -- book keeps KOReader's behaviour; documents opened in one tick each get their own MD5.
        local util = require("util")
        local DocSettings = require("docsettings")
        local opened = {}
        local real_do = ReaderUI.doShowReader
        ReaderUI.doShowReader = function(rui, file, ...) opened[#opened + 1] = file; return real_do(rui, file, ...) end
        local function count(path) local n = 0; for _, f in ipairs(opened) do if f == path then n = n + 1 end end; return n end
        local function new_foreign(name)
            local path = evidence .. "/" .. name .. "-" .. os.time() .. ".epub"
            assert(Epub.build{path = path, title = name, language = "zh-CN", source_url = "https://example.com/", book_id = name,
                revision = "1", chapters = {{chapter_key = "1", title = name, xhtml = string.rep("<p>" .. name .. "正文。</p>", 40)}}})
            return path
        end
        local function saved_md5(path) return DocSettings:open(path):readSetting("partial_md5_checksum") end

        -- (a) KOReader's own deferred opening of a file scheduled before Kovelia's request for it, then the
        -- account changes: KOReader's opening happens once, Kovelia's request never opens.
        assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "alice for the mixed openings"))
        local mixed = assert(call(function(cb) app.reading:openChapter(book, "3", {}, cb) end, "alice chapter 3"))
        ReaderUI.instance:onClose()
        sleep(0.2)
        opened = {}
        ReaderUI:showReader(mixed.path)
        ReaderPort.open(mixed, {chapter_id = "3", user = true, context = book})
        app.session:logout()
        sleep(1)
        assert(count(mixed.path) == 1, "KOReader's own opening only: " .. count(mixed.path))
        assert(not (p.publication and p.publication.path == mixed.path), "not attached as a publication of the current account")

        -- (b) A direct doShowReader of another file while Kovelia's request waits for its tick: both open,
        -- once each, Kovelia's last at its chapter.
        local g5 = assert(call(function(cb) app.reading:openChapter(book, "5", {}, cb) end, "guest chapter 5"))
        local dropped = new_foreign("dropped")
        ReaderUI.instance:onClose()
        sleep(0.2)
        opened = {}
        local seq0 = ready_seq
        ReaderPort.open(g5, {chapter_id = "5", user = true, context = book})
        ReaderUI:doShowReader(dropped)
        wait_until(function() return ready_seq >= seq0 + 2 and p.ready end, 20, "both opened")
        assert(count(dropped) == 1 and count(g5.path) == 1 and current_file() == g5.path, "the dropped file and then Kovelia's")
        assert(p:position().chapter_id == "5", "at chapter 5")

        -- (c) The metadata archive with closing archives enabled: a Kovelia file opened and closed leaves
        -- its archive exactly as it was; a foreign book is archived on close as KOReader does.
        local arc_dir = data_root .. "/arc5"
        os.execute("mkdir -p '" .. arc_dir .. "'")
        G_reader_settings:saveSetting("document_metadata_arc_folder", arc_dir)
        G_reader_settings:saveSetting("document_metadata_arc_on_closing", true)
        local g3 = assert(call(function(cb) app.reading:openChapter(book, "3", {}, cb) end, "guest chapter 3"))
        local arc3 = arc_dir .. "/" .. util.partialMD5(g3.path) .. ".lua"
        local kept_arc = "return {doc_props = {title = 'archived'}, metadata_arc = {}, annotations = {{text = 'kept'}}}\n"
        local af = assert(io.open(arc3, "w")); af:write(kept_arc); af:close()
        reader_open(function() ReaderPort.open(g3, {chapter_id = "3", user = true, context = book}) end, "Kovelia file with an archive")
        ReaderUI.instance:onClose()
        sleep(0.2)
        local af2 = assert(io.open(arc3, "rb")); local now_arc = af2:read("*a"); af2:close()
        assert(now_arc == kept_arc, "the archive of a Kovelia file is untouched after open and close")
        local outside = new_foreign("archived")
        reader_open(function() ReaderUI:showReader(outside) end, "foreign book", true)
        ReaderUI.instance:onClose()
        sleep(0.2)
        assert(lfs.attributes(arc_dir .. "/" .. util.partialMD5(outside) .. ".lua", "mode") == "file", "a foreign book is archived on close")
        G_reader_settings:delSetting("document_metadata_arc_on_closing")
        G_reader_settings:delSetting("document_metadata_arc_folder")

        -- (d) Kovelia's opening of X and KOReader's opening of a new book W in the same tick (W's MD5 sits
        -- on the ReaderUI prototype in between): each document records its own MD5.
        local w = new_foreign("w")
        opened = {}
        local seq1 = ready_seq
        ReaderPort.open(g3, {chapter_id = "3", user = true, context = book})
        local callbacks = {}
        ReaderUI:showReader(w, nil, nil, nil, function(target_ui) callbacks[#callbacks + 1] = target_ui.document.file end)
        wait_until(function() return ready_seq >= seq1 + 2 and current_file() == w end, 20, "X then W")
        ReaderUI.instance:onClose()
        sleep(0.2)
        assert(#callbacks == 1 and callbacks[1] == w, "only W receives its native callback")
        assert(saved_md5(g3.path) == util.partialMD5(g3.path), "X records its own MD5")
        assert(saved_md5(w) == util.partialMD5(w), "W records its own MD5")
        -- (e) Two Kovelia requests for new files in one tick: only the later one opens, with its MD5.
        opened = {}
        ReaderPort.open(g3, {chapter_id = "3", user = true, context = book})
        reader_open(function() ReaderPort.open(g5, {chapter_id = "5", user = true, context = book}) end, "the later request")
        sleep(0.3)
        assert(count(g3.path) == 0 and count(g5.path) == 1, "only the later request opened")
        assert(not ReaderPort.isPending(g3.path) and not ReaderPort.isRequested(g3.path), "nothing left of the earlier request")
        -- (f) Requests whose document does not open leave nothing pending or protected: a missing file, a
        -- file KOReader has no engine for.
        local root = app:account().root
        local junk = root .. "/files/not-a-book.kvljunk"
        local jf = assert(io.open(junk, "wb")); jf:write("x"); jf:close()
        for _, path in ipairs({root .. "/files/missing.epub", junk}) do
            local fake = {}
            for k, v in pairs(g5) do fake[k] = v end
            fake.path = path
            assert(ReaderPort.open(fake, {chapter_id = "5", arrived = function() error("arrived without a document") end}), "requested " .. path)
            sleep(0.5)
            assert(not ReaderPort.isPending(path) and not ReaderPort.isRequested(path) and not K.isProtected(path),
                "nothing left of a request that did not open: " .. path)
        end
        os.remove(junk)
        ReaderUI.doShowReader = real_do
        local back = assert(call(function(cb) app.reading:openChapter(book, "1", {}, cb) end, "guest chapter 1"))
        reader_open(function() ReaderPort.open(back, {chapter_id = "1", user = true, context = book}) end, "reader for the exit checks")
        assert(saved_md5(g5.path) == util.partialMD5(g5.path), "the later request's MD5")
        print("PASS reader: review r5 openings (KOReader's own and direct openings, archive kept, foreign archived, own MD5s)")
    end

    do
        -- Review r6 P1-1: a successful open leaves nothing requested.
        -- P1-2: KOReader's own opening of X ahead of Kovelia's request leaves the target to Kovelia.
        -- P1-3: a suspend after the hand-over and before the document opens voids the request.
        -- (c) A successful open, then closed with only reading state: neither requested nor protected.
        local g4 = assert(call(function(cb) app.reading:openChapter(book, "4", {}, cb) end, "guest chapter 4"))
        reader_open(function() ReaderPort.open(g4, {chapter_id = "4", user = true, context = book}) end, "g4")
        assert(not ReaderPort.isRequested(g4.path) and not ReaderPort.isPending(g4.path), "nothing requested once open")
        ReaderUI.instance:onClose()
        sleep(0.2)
        assert(not K.isProtected(g4.path), "reading state alone does not protect a closed file")
        -- (d) KOReader's own opening of g4 runs before Kovelia's request for it.
        local seq2 = ready_seq
        ReaderPort.open(g4, {chapter_id = "4", user = true, context = book})
        ReaderUI:doShowReader(g4.path)
        local kept_target = ReaderPort.isPending(g4.path)
        wait_until(function() return ready_seq >= seq2 + 2 and p.ready end, 20, "native then Kovelia")
        assert(kept_target, "KOReader's own opening left Kovelia's target alone")
        assert(not ReaderPort.isPending(g4.path) and p:position().chapter_id == "4", "Kovelia's opening applied it")
        -- (e) Suspend right after the hand-over.
        ReaderUI.instance:onClose()
        sleep(0.2)
        local opened_g4 = 0
        local real_do = ReaderUI.doShowReader
        ReaderUI.doShowReader = function(rui, file, ...)
            if file == g4.path then opened_g4 = opened_g4 + 1 end
            return real_do(rui, file, ...)
        end
        local real_b = UIManager.broadcastEvent
        for _, queued in ipairs({false, true}) do
            local suspended = false
            local function suspend()
                suspended = true
                UIManager:broadcastEvent(Event:new("Suspend"))
            end
            UIManager.broadcastEvent = function(um, ev, ...)
                local r = real_b(um, ev, ...)
                if ev.handler == "onShowingReader" and ReaderPort.isRequested(g4.path) then
                    if queued then UIManager:nextTick(suspend) else suspend() end
                end
                return r
            end
            ReaderPort.open(g4, {chapter_id = "4", user = true, context = book})
            sleep(1)
            UIManager.broadcastEvent = real_b
            UIManager:broadcastEvent(Event:new("Resume"))
            sleep(0.5)
            assert(suspended and opened_g4 == 0, "broadcast suspend voids the hand-over: " .. opened_g4)
            assert(not ReaderPort.isRequested(g4.path) and not ReaderPort.isPending(g4.path), "nothing left of it")
        end
        ReaderUI.doShowReader = real_do
        local back6 = assert(call(function(cb) app.reading:openChapter(book, "1", {}, cb) end, "guest chapter 1"))
        reader_open(function() ReaderPort.open(back6, {chapter_id = "1", user = true, context = book}) end, "reader again")
        print("PASS reader: review r6 openings (nothing left requested, native first, suspend in the hand-over)")
    end

    do
        -- Review r8 P1-2: the temporary hand-over window forwards the device lifecycle to the shared
        -- Application and WorkerBus; Suspend/Resume reach it through the real UIManager broadcast.
        local function p12_test()
            local p12_real_b = UIManager.broadcastEvent
            local p12_target = assert(call(function(cb) app.reading:openChapter(book, "4", {}, cb) end, "r8 lifecycle target"))
            local function p12_on_stack(widget)
                for _, entry in ipairs(UIManager._window_stack) do
                    if entry.widget == widget then return true end
                end
                return false
            end
            local function p12_listener_in_stack()
                for i = #UIManager._window_stack, 1, -1 do
                    local w = UIManager._window_stack[i].widget
                    if rawget(w, "invisible") == true and rawget(w, "onSuspend") ~= nil and rawget(w, "onResume") ~= nil then
                        return w
                    end
                end
            end
            local enabled = Telemetry.enabled()
            Telemetry.setEnabled(true)
            local function polls() return Telemetry.snapshot().counters.bus_timer_callbacks or 0 end
            local slow_path = "/api/novel/hameln/100/chapter/5"
            results.handover_suspend = {}
            if ReaderUI.instance then ReaderUI.instance:onClose(); sleep(0.2) end
            for _, p12_queued in ipairs({false, true}) do
                app:account():deleteFragment(book.ref.key, "5", profile.key)
                local mark_log = #server_log()
                ctl{op = "delay", prefix = slow_path, seconds = 2.5, times = 1}
                local p12_job = assert(app.download:enqueue(book, {kind = "range", title = "休眠转发",
                    chapter_ids = {"5"}, family_key = "r8life" .. tostring(p12_queued)}))
                local slow_index
                wait_until(function()
                    local log = server_log()
                    for i = mark_log + 1, #log do
                        if log[i].path == slow_path and log[i].arrived and not log[i].ts then slow_index = i; return true end
                    end
                end, 15, "slow download arrived and not yet answered")
                assert(app.download.running and bus:inFlightCount() >= 1)
                assert(bus:hasActiveTimer(), "bus poll timer active while the job runs")
                local p12_terminal = 0
                local function p12_count_terminal(job)
                    if job.job_id == p12_job.job_id and (job.state == "done" or job.state == "failed" or job.state == "partial") then
                        p12_terminal = p12_terminal + 1
                    end
                end
                app:onDownloadChange(p12_count_terminal)
                local p12_opens = 0
                local p12_real_do = ReaderUI.doShowReader
                ReaderUI.doShowReader = function(rui, file, ...)
                    if file == p12_target.path then p12_opens = p12_opens + 1 end
                    return p12_real_do(rui, file, ...)
                end
                local p12_captured, p12_delivered = nil, false
                local started, before
                local function p12_suspend()
                    p12_delivered = true
                    UIManager:broadcastEvent(Event:new("Suspend"))
                    started, before = now(), polls()
                end
                UIManager.broadcastEvent = function(um, ev, ...)
                    local r = p12_real_b(um, ev, ...)
                    if ev.handler == "onShowingReader" and ReaderPort.isRequested(p12_target.path) then
                        p12_captured = p12_captured or p12_listener_in_stack()
                        if p12_queued then UIManager:nextTick(p12_suspend) else p12_suspend() end
                    end
                    return r
                end
                ReaderPort.open(p12_target, {chapter_id = "4", user = true, context = book})
                wait_until(function() return p12_delivered end, 10, "suspend broadcast")
                UIManager.broadcastEvent = p12_real_b
                ReaderUI.doShowReader = p12_real_do
                assert(p12_captured ~= nil, "temporary hand-over listener captured")
                assert(p12_opens == 0, "queued open revoked: " .. p12_opens)
                assert(bus:isPaused(), "shared bus paused by the hand-over suspend")
                assert(not bus:hasActiveTimer(), "bus poll timer stopped while suspended")
                assert(app.download.paused, "download queue paused")
                wait_until(function() return app:account():getJob(p12_job.job_id).state == "queued" end, 10, "download requeued by suspend")
                sleep(1.0)
                wait_until(function() return server_log()[slow_index].ts end, 6, "delayed response completed")
                local stopped, log = now(), server_log()
                local callbacks = polls() - before
                results.handover_suspend[#results.handover_suspend + 1] = {queued = p12_queued, start = started, stop = stopped,
                    bus_timer_callbacks = callbacks, arrived = log[slow_index].arrived, answered = log[slow_index].ts}
                assert(callbacks == 0, "no Bus timer callback during hand-over suspend")
                assert(log[slow_index].arrived <= started and log[slow_index].ts > started, "request spans suspend")
                for i = mark_log + 1, #log do
                    assert(log[i].arrived < started or log[i].arrived > stopped, "request arrived during suspend")
                end
                local p12_held = app:account():getJob(p12_job.job_id)
                assert(p12_held.state == "queued" and not p12_held.error and not next(p12_held.progress.failed or {}),
                    "download not recorded as a normal failure: " .. tostring(p12_held.state))
                assert(not p12_on_stack(p12_captured), "temporary listener removed after refusal")
                UIManager:broadcastEvent(Event:new("Resume"))
                wait_until(function() return app:account():getJob(p12_job.job_id).state == "done" end, 30, "download after resume")
                wait_until(function() return not bus:hasActiveTimer() end, 10, "bus timer idle after resume")
                local p12_after = app:account():getJob(p12_job.job_id)
                assert(not p12_after.error and not next(p12_after.progress.failed or {}), "download resumed cleanly")
                assert(p12_terminal == 1, "download settled once after resume: " .. p12_terminal)
                assert(not bus:isPaused() and polls() > before, "bus resumed polling")
                sleep(0.2)
            end
            Telemetry.setEnabled(enabled)
            -- Success path: the temporary listener is removed once the document opens.
            local p12_ok_listener, p12_ok_opens = nil, 0
            local p12_real_ok = ReaderUI.doShowReader
            ReaderUI.doShowReader = function(rui, file, ...)
                if file == p12_target.path then p12_ok_opens = p12_ok_opens + 1 end
                return p12_real_ok(rui, file, ...)
            end
            UIManager.broadcastEvent = function(um, ev, ...)
                local r = p12_real_b(um, ev, ...)
                if ev.handler == "onShowingReader" and ReaderPort.isRequested(p12_target.path) then
                    p12_ok_listener = p12_ok_listener or p12_listener_in_stack()
                end
                return r
            end
            ReaderPort.open(p12_target, {chapter_id = "4", user = true, context = book})
            wait_until(function() return p.ready and p.publication and p.publication.path == p12_target.path end, 30, "successful hand-over open")
            UIManager.broadcastEvent = p12_real_b
            ReaderUI.doShowReader = p12_real_ok
            assert(p12_ok_listener ~= nil and p12_ok_opens == 1 and not p12_on_stack(p12_ok_listener), "listener removed after success")
            -- Exception path: a crash during the hand-over still removes the listener and drops the request.
            ReaderUI.instance:onClose()
            sleep(0.2)
            local p12_bad_listener, p12_crash = nil, 0
            local p12_real_repaint = UIManager.forceRePaint
            UIManager.forceRePaint = function(um, ...)
                if ReaderPort.isRequested(p12_target.path) then
                    p12_crash = p12_crash + 1
                    error("r8 lifecycle hand-over failure")
                end
                return p12_real_repaint(um, ...)
            end
            UIManager.broadcastEvent = function(um, ev, ...)
                local r = p12_real_b(um, ev, ...)
                if ev.handler == "onShowingReader" and ReaderPort.isRequested(p12_target.path) then
                    p12_bad_listener = p12_bad_listener or p12_listener_in_stack()
                end
                return r
            end
            ReaderPort.open(p12_target, {chapter_id = "4", user = true, context = book})
            sleep(0.8)
            UIManager.broadcastEvent = p12_real_b
            UIManager.forceRePaint = p12_real_repaint
            assert(p12_bad_listener ~= nil and p12_crash == 1, "hand-over crashed once: " .. p12_crash)
            assert(not p12_on_stack(p12_bad_listener) and not ReaderPort.isRequested(p12_target.path) and not ReaderPort.isPending(p12_target.path),
                "listener removed and request dropped after a crash")
            -- A normal suspend with a ReaderUI host pauses the shared queues and Bus once, also on a repeated delivery.
            local p12_back = assert(call(function(cb) app.reading:openChapter(book, "1", {}, cb) end, "r8 lifecycle reader"))
            reader_open(function() ReaderPort.open(p12_back, {chapter_id = "1", user = true, context = book}) end, "r8 lifecycle reader")
            local p12_app_s, p12_app_r, p12_bus_s, p12_bus_r = 0, 0, 0, 0
            local p12_real_as, p12_real_ar = app.onSuspend, app.onResume
            local p12_real_bs, p12_real_br = bus.onSuspend, bus.onResume
            app.onSuspend = function(a, ...) p12_app_s = p12_app_s + 1; return p12_real_as(a, ...) end
            app.onResume = function(a, ...) p12_app_r = p12_app_r + 1; return p12_real_ar(a, ...) end
            bus.onSuspend = function(b, ...) p12_bus_s = p12_bus_s + 1; return p12_real_bs(b, ...) end
            bus.onResume = function(b, ...) p12_bus_r = p12_bus_r + 1; return p12_real_br(b, ...) end
            UIManager:broadcastEvent(Event:new("Suspend"))
            UIManager:broadcastEvent(Event:new("Suspend"))
            assert(p12_app_s == 1 and p12_bus_s == 1 and app.download.paused and bus:isPaused() and not bus:hasActiveTimer(),
                "shared services paused once per suspend: app=" .. p12_app_s .. " bus=" .. p12_bus_s)
            UIManager:broadcastEvent(Event:new("Resume"))
            UIManager:broadcastEvent(Event:new("Resume"))
            assert(p12_app_r == 1 and p12_bus_r == 1 and not app.download.paused and not bus:isPaused(),
                "shared services resumed once per resume: app=" .. p12_app_r .. " bus=" .. p12_bus_r)
            app.onSuspend, app.onResume = p12_real_as, p12_real_ar
            bus.onSuspend, bus.onResume = p12_real_bs, p12_real_br
            sleep(0.2)

            -- The listener is already above the old reader when the hand-over calls onClose.
            local old = ReaderUI.instance
            local close, checkpoint = old.onClose, app.checkpoint
            local events, expected, saved = {}, nil, nil
            app.checkpoint = function(a, pub, pos, kind, ...)
                local ok, err, id = checkpoint(a, pub, pos, kind, ...)
                if ok then events[#events + 1] = kind end
                return ok, err, id
            end
            app.onSuspend = function(a, ...)
                events[#events + 1] = "app"
                return p12_real_as(a, ...)
            end
            bus.onSuspend = function(b, ...)
                events[#events + 1] = "bus"
                saved = app:account():getProgress(book.ref.key)
                return p12_real_bs(b, ...)
            end
            old.onClose = function(rui, ...)
                assert(p12_listener_in_stack() and p12_on_stack(rui) and p.ui == rui and p.ready)
                rui.onClose = close
                assert(expected ~= p.last_xpointer, "position has not settled")
                UIManager:broadcastEvent(Event:new("Suspend"))
                return close(rui, ...)
            end
            local alternate = assert(call(function(cb)
                app.reading:openChapter(book, "img10", {}, cb)
            end, "handover to another publication"))
            assert(alternate.path ~= current_file())
            old.rolling:onGotoViewRel(1)
            expected = old.document:getXPointer()
            assert(expected and expected ~= p.last_xpointer and p.capture_timer, "page turn awaiting capture")
            ReaderPort.open(alternate, {chapter_id = "img10", context = book})
            wait_until(function() return bus:isPaused() end, 5, "listener suspended before onClose")
            app.checkpoint, app.onSuspend, bus.onSuspend = checkpoint, p12_real_as, p12_real_bs
            assert(table.concat(events, ",") == "suspend,app,bus", "listener order: " .. table.concat(events, ","))
            assert(saved and saved.position.pub_id == p12_back.pub_id and saved.position.xpointer == expected, "position saved before Bus pause")
            UIManager:broadcastEvent(Event:new("Resume"))
            reader_open(function() ReaderPort.open(p12_back, {chapter_id = "1", context = book}) end, "reader after listener suspend")
        end
        p12_test()
        print("PASS reader: review r8 shared lifecycle (hand-over suspend/resume, listener removal, one pause per broadcast)")
    end

    do
        -- Review r5 P1-6: stale mirror before _checkLanguage; user changes only the reading mode via
        -- the reader menu while chapter download spans the delayed reconciliation. Both the opened
        -- publication and the saved preference must use GlobalDB's authoritative translator order.
        local auth_saved = {mode = "zh", translators = {"gpt", "sakura"}}
        assert(app:setLanguageSettings(auth_saved))
        local want_profile = assert(app.reading:profile(book, nil, {mode = "ja_zh", translators = {"gpt", "sakura"}}))
        local wrong_profile = assert(app.reading:profile(book, nil, {mode = "ja_zh", translators = {"sakura"}}))
        assert(want_profile.key ~= wrong_profile.key, "distinct profiles for authoritative vs stale translators")
        local store_m = app:account()
        for _, pk in ipairs({want_profile.key, wrong_profile.key}) do
            for _, pub in ipairs(store_m:listPublications(book.ref.key, pk) or {}) do
                os.remove(pub.path); store_m:removePublication(pub.pub_id)
            end
            assert(store_m:deleteFragments(book.ref.key, pk))
        end
        -- Simulate cold start with stale mirror before delayed reconciliation.
        app._language = {mode = "zh", translators = {"sakura"}}
        app._language_checked = false
        ctl{op = "delay", prefix = "/api/novel/hameln/100/chapter/1", seconds = 0.8, times = 1}
        local mode_cb
        for _, item in ipairs(controller():menuItems()) do
            if item.text == "切换语言" then
                for _, sub in ipairs(item.sub_item_table or {}) do
                    if sub.text:find("日文 + 中文", 1, true) then mode_cb = sub.callback end
                end
            end
        end
        assert(mode_cb, "found 日中 mode menu item")
        reader_open(function()
            mode_cb()
            -- Simulate delayed reconciliation firing while download is in flight.
            app:_checkLanguage()
        end, "menu mode switch with stale mirror")
        ctl{op = "reset"}
        local saved_after = app:languageSettings()
        assert(saved_after.mode == "ja_zh" and table.concat(saved_after.translators, ",") == "gpt,sakura",
            "authoritative translators kept after async switch: " .. saved_after.mode .. " " .. table.concat(saved_after.translators, ","))
        assert(p.publication and p.publication.profile_key == want_profile.key,
            "opened publication matches authoritative profile")
        assert(app:setLanguageSettings({mode = "zh", translators = translators}))
        print("PASS reader: review r5 P1-6 stale mirror async menu switch uses authoritative translators")
    end

    do
        -- Review r4, Stage 4 exit checks (guest).
        local Packaging = require("kovelia.core.domain.packaging")
        local Hash = require("kovelia.core.infra.hash")
        local x_ctx = assert(app.reading:context())

        -- (x1) Device budgets of the composition root: this screen is PW-class, and the running app, bus
        -- and cover queue use that class's values; a Scribe-sized screen gets the 1 GiB class, verified
        -- against real Download and Covers instances built with that class's budgets.
        local pw, scribe = K.budgets(600, 800), K.budgets(1860, 2480)
        assert(pw.mem_mib == 512 and scribe.mem_mib == 1024 and scribe.cover_slots == 3 and pw.cover_slots == 2)
        local here = K.budgets(Device.screen:getWidth(), Device.screen:getHeight())
        local want_limits = Packaging.limits(here.mem_mib)
        for k, v in pairs(want_limits) do assert(app.download.limits[k] == v, "download limit " .. k) end
        assert(app.covers.max_in_flight == here.cover_slots and app.covers.memory_budget == here.cover_memory, "cover queue budgets")
        local scribe_limits = Packaging.limits(scribe.mem_mib)
        assert(scribe_limits.max_chapters > want_limits.max_chapters, "Scribe class has larger volume slice")
        local Covers = require("kovelia.services.covers")
        local sc = Covers.new{store = function() return app.global end, bus = bus,
            memory_budget = scribe.cover_memory, max_in_flight = scribe.cover_slots}
        assert(sc.max_in_flight == 3 and sc.memory_budget == scribe.cover_memory, "Scribe cover queue budget")

        -- (x2) A reconnect broadcast missed while no plugin instance existed: while NetworkMgr still
        -- reports offline, a new plugin instance must NOT resume download or cover queues; once NetworkMgr
        -- switches to online (without sending a broadcast), a new plugin instance resumes both.
        local NetMgr = require("ui/network/manager")
        local saved_is_connected = NetMgr.isConnected
        NetMgr.isConnected = function() return false end
        bus:onNetworkDisconnected()
        assert(app:account():deleteFragments(book.ref.key, profile.key))
        local x_job = assert(app.download:enqueue(book, {kind = "range", title = "错过重连", chapter_ids = {"5"}, family_key = "missed"}))
        local x_cover_url = base .. "/img/i3.png"
        local saved_key_of = app.covers.key_of
        app.covers.key_of = function(url) return Hash.sha256(url) end
        app.covers:schedule({id = "missed", books = {{id = "c3", cover_url = x_cover_url}}})
        local x_pub = assert(app.library:findChapter(app:account(), book.ref.key, "1", profile.key))
        local x_pub2 = assert(app.library:findChapter(app:account(), book.ref.key, "2", profile.key))
        -- New plugin instance while still offline: must stay paused.
        reader_open(function() ReaderUI.instance:switchDocument(x_pub2.path, true) end, "new plugin instance while offline")
        sleep(0.5)
        assert(app:account():getJob(x_job.job_id).state == "queued" and bus:isNetworkDown(), "still paused while offline")
        assert(not app.covers:has(app.covers:coverKey(x_cover_url)), "cover still paused while offline")
        -- Network comes back silently (probe flips to true, no broadcast sent).
        NetMgr.isConnected = saved_is_connected
        reader_open(function() ReaderUI.instance:switchDocument(x_pub.path, true) end, "new plugin instance after silent reconnect")
        wait_until(function() return app:account():getJob(x_job.job_id).state == "done" end, 20, "download after the missed broadcast")
        wait_until(function() return app.covers:has(app.covers:coverKey(x_cover_url)) end, 20, "cover after the missed broadcast")
        app.covers:drop("missed")
        app.covers.key_of = saved_key_of

        -- (x3) Real SQLite constraints blocking job state persistence across all three states:
        --   (a) queued on enqueue/retry: returns error and notifies listener, does not halt existing queue;
        --   (b) partial and (c) done during a run: halts queue, notifies listener, no further site requests
        --       while halted; after dropping the trigger and resume(), settles cleanly.
        local SQ3 = require("lua-ljsqlite3/init")
        local function on_db(sql)
            local c = SQ3.open(app:accountPath(app.session:accountKey()))
            local stmt = c:prepare(sql)
            stmt:step()
            stmt:close()
            c:close()
        end
        local last_err, halted_err
        app:onDownloadChange(function(_, err)
            if err then last_err = err end
            if app.download.halted and err then halted_err = err end
        end)
        -- (x3a) queued save failure on enqueue.
        on_db([[CREATE TRIGGER kvl_test_q BEFORE INSERT ON download_jobs WHEN NEW.state = 'queued'
            BEGIN SELECT RAISE(ABORT, 'test: queued not saved'); END]])
        last_err = nil
        local q_res, q_err = app.download:enqueue(book, {kind = "range", title = "入队失败", chapter_ids = {"1"}, family_key = "qfail"})
        on_db("DROP TRIGGER kvl_test_q")
        assert(q_res == nil and q_err ~= nil and last_err ~= nil and not app.download.halted,
            "queued save failure returns error and notifies without halting queue")
        -- (x3b) partial save failure during a run, plus retry queued save failure.
        assert(app:account():deleteFragments(book.ref.key, profile.key))
        ctl{op = "status", prefix = "/api/novel/hameln/100/chapter/2", status = 500, times = 1}
        on_db([[CREATE TRIGGER kvl_test_p BEFORE UPDATE OF state ON download_jobs WHEN NEW.state = 'partial'
            BEGIN SELECT RAISE(ABORT, 'test: partial not saved'); END]])
        halted_err = nil
        local p_job = assert(app.download:enqueue(book, {kind = "range", title = "部分失败", chapter_ids = {"1", "2"}, family_key = "pfail"}))
        wait_until(function() return halted_err ~= nil end, 20, "partial save failure reported")
        local reqs_at_p = #server_log()
        sleep(1.5)
        assert(app.download.halted and #server_log() == reqs_at_p, "halted on partial save failure, no further requests")
        on_db("DROP TRIGGER kvl_test_p")
        ctl{op = "status", prefix = "/api/novel/hameln/100/chapter/2", status = 500, times = 1}
        app.download:resume()
        wait_until(function() return app:account():getJob(p_job.job_id).state == "partial" end, 20, "partial after resume")
        -- Retry queued save failure on the partial job.
        on_db([[CREATE TRIGGER kvl_test_rq BEFORE UPDATE OF state ON download_jobs WHEN NEW.state = 'queued'
            BEGIN SELECT RAISE(ABORT, 'test: retry queued not saved'); END]])
        last_err = nil
        local rq_res, rq_err = app.download:retry(book, app:account():getJob(p_job.job_id))
        on_db("DROP TRIGGER kvl_test_rq")
        assert(rq_res == nil and rq_err ~= nil and last_err ~= nil and not app.download.halted,
            "retry queued save failure returns error and notifies without halting queue")
        -- (x3c) done save failure during a run (check server_log count rather than deduped publication count).
        assert(app:account():deleteFragments(book.ref.key, profile.key))
        on_db([[CREATE TRIGGER kvl_test_halt BEFORE UPDATE OF state ON download_jobs WHEN NEW.state = 'done'
            BEGIN SELECT RAISE(ABORT, 'test: state not saved'); END]])
        halted_err = nil
        local h_job = assert(app.download:enqueue(book, {kind = "range", title = "保存失败", chapter_ids = {"1"}, family_key = "halt"}))
        wait_until(function() return halted_err ~= nil end, 20, "done save failure reported")
        local reqs_at_d = #server_log()
        sleep(1.5)
        assert(app.download.halted and app:account():getJob(h_job.job_id).state == "running", "halted; database still says running")
        assert(#server_log() == reqs_at_d, "no further requests while halted")
        on_db("DROP TRIGGER kvl_test_halt")
        app.download:resume()
        wait_until(function() return app:account():getJob(h_job.job_id).state == "done" end, 20, "done after resume")

        -- (x4) A 256-chapter book through the production pack path (manifest file, relative paths, pins,
        -- real Epub.digest content revisions, shared + unique assets, read back via Verify.epub).
        local Verify = require("kovelia.adapters.novelia.wenku_verify")
        local big = {}
        local shared_png_src = data_root .. "/big-shared.png"
        -- Minimal valid 1x1 PNG bytes from server image cache or synthetic.
        local img_bytes = "\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\0\1\0\0\0\1\8\0\0\0\0\58\126\155\85\0\0\0\10IDAT\120\156\99\96\0\0\0\2\0\1\226\33\188\51\0\0\0\0IEND\174\66\96\130"
        local img_sha = Hash.sha256(img_bytes)
        local img_rev = Epub.digest(img_bytes)
        for n = 1, 256 do
            local text = "<p>第" .. n .. "话的正文。</p>" .. (n <= 32 and '<img src="images/s.png" alt=""/>' or "")
            local staged = data_root .. "/big-" .. n .. ".xhtml"
            local f = assert(io.open(staged, "wb")); f:write(text); f:close()
            local assets = {}
            if n <= 32 then
                local sf = assert(io.open(shared_png_src, "wb")); sf:write(img_bytes); sf:close()
                assets[1] = {name = "images/s.png", path = shared_png_src, media_type = "image/png", sha256 = img_sha,
                    content_revision = img_rev, bytes = #img_bytes}
            end
            big[n] = assert(app.library:commitFragment(x_ctx.store, book.ref.key, {xhtml_path = staged, xhtml_sha256 = Hash.sha256(text),
                chapter_id = "big" .. n, profile_key = profile.key, content_revision = Epub.digest(text), bytes = #text,
                title = "第" .. n .. "话", complete = true, assets = assets}))
        end
        local big_pub = assert(call(function(cb)
            app.reading:pack(x_ctx, book, profile, big, {kind = "range", family_key = "big256#1", pinned = true, title = "256"}, cb)
        end, "256-chapter pack"))
        assert(#big_pub.chapters == 256 and lfs.attributes(big_pub.path, "mode") == "file", "a 256-chapter book")
        local verified_big = assert(Verify.epub(big_pub.path), "256-chapter EPUB passes Verify.epub")
        assert(verified_big.members >= 260, "256-chapter EPUB member count: " .. verified_big.members)
        -- Review r6 P1-10: read back from the archive: 256 spine items, every image reference a member.
        local big_members = epub_members(big_pub.path)
        local spine_n, img_refs = 0, 0
        for name, body in pairs(big_members) do
            if name:match("%.opf$") then for _ in body:gmatch("<itemref ") do spine_n = spine_n + 1 end end
            if name:match("%.xhtml$") then
                local dir = name:match("^(.*)/[^/]*$") or ""
                for src in body:gmatch('<img[^>]-src="([^"]+)"') do
                    assert(big_members[(dir ~= "" and dir .. "/" or "") .. src] ~= nil, name .. " refers to a missing member: " .. src)
                    img_refs = img_refs + 1
                end
            end
        end
        assert(spine_n == 256 and img_refs == 32, string.format("256 spine items (%d), 32 image references (%d)", spine_n, img_refs))

        -- (x5) Missing-translation dialog -> click "读日文原文" on `partial`, then Chinese volume download
        -- of `partial`: verify the downloaded EPUB actually contains the Chinese text ("第一段").
        assert(app:setLanguageSettings({mode = "zh", translators = {"sakura"}}))
        local orig_profile = assert(Language.original("web"))
        local seen_dlg = {}
        local real_show_x5 = UIManager.show
        UIManager.show = function(um, w, ...) seen_dlg[#seen_dlg + 1] = w; return real_show_x5(um, w, ...) end
        controller():openChapter(book, "partial")
        local orig_dlg
        wait_until(function()
            for i = #seen_dlg, 1, -1 do if seen_dlg[i].buttons then orig_dlg = seen_dlg[i]; return true end end
        end, 20, "missing translation dialog for partial")
        reader_open(function() press(orig_dlg, "读日文原文") end, "partial opened via 读日文原文 button")
        UIManager.show = real_show_x5
        assert(p.publication and p.publication.profile_key == orig_profile.key, "opened Japanese original via dialog")
        assert(app:setLanguageSettings({mode = "zh", translators = {"gpt", "sakura"}}))
        local zh_profile = assert(app.reading:profile(book))
        local zh_job = assert(app.download:enqueue(book, {kind = "volume", title = "中文卷", chapter_ids = {"partial"}, family_key = "zhpartialvol"}))
        wait_until(function() return app:account():getJob(zh_job.job_id).state == "done" end, 20, "Chinese volume download")
        local f_ja = app:account():getFragment(book.ref.key, "partial", orig_profile.key)
        local f_zh = app:account():getFragment(book.ref.key, "partial", zh_profile.key)
        assert(f_ja and f_zh and f_ja.path ~= f_zh.path and zh_profile.key ~= orig_profile.key, "separate original and Chinese fragments")
        assert(table.concat(f_ja.translators, ",") == "gpt" and table.concat(f_zh.translators, ",") == "gpt",
            "both reading and download exclude the misaligned Youdao translation from partial")
        -- Review r6 P2-7: the book the download made, read back from its archive.
        local zh_book
        for _, pub in ipairs(app:account():listPublications(book.ref.key, zh_profile.key) or {}) do
            if pub.family_key:sub(1, 12) == "zhpartialvol" then zh_book = pub end
        end
        assert(zh_book, "the Chinese volume")
        local zh_text = false
        for name, body in pairs(epub_members(zh_book.path)) do
            if name:match("%.xhtml$") and body:find("第一段", 1, true) then zh_text = true end
        end
        assert(zh_text, "the downloaded Chinese book holds the GPT translation")
        assert(app:setLanguageSettings({mode = "zh", translators = translators}))

        -- (x6) The retried partial download is one book opened ONCE (no double-open warning) that reads
        -- 3 -> 4 -> 5 via natural forward page turns inside the same ReaderUI instance and file.
        local retried
        for _, pub in ipairs(app:account():listPublications(book.ref.key, profile.key)) do
            local ids = {}
            for _, c in ipairs(pub.chapters) do ids[#ids + 1] = c.chapter_id end
            if pub.kind == "range" and table.concat(ids, ",") == "3,4,5" and pub.title:find("部分", 1, true) then retried = pub end
        end
        assert(retried, "the retried book")
        do
            local attach, claimed = p.attach
            p.attach = function(attached, ...)
                local result = attach(attached, ...)
                claimed = attached._claimed_pending
                ReaderPort.voidOpens()
                return result
            end
            reader_open(function() ReaderPort.open(retried, {chapter_id = "5", user = true, context = book,
                arrived = function() error("arrived after it was revoked") end}) end, "void after attach")
            p.attach = attach
            assert(claimed and claimed.chapter_id == "5" and p:position().chapter_id ~= "5" and not p.chapter_timer,
                "a revoked claim neither jumps nor arms an intent")
            ReaderUI.instance:onClose()
            sleep(0.2)
        end

        p.test_arrived = 0
        reader_open(function() ReaderPort.open(retried, {chapter_id = "3", user = true, context = book,
            arrived = function() p.test_arrived = p.test_arrived + 1 end}) end, "retried book")
        assert(p.test_arrived == 1 and p:position().chapter_id == "3", "arrived once")
        wait_until(function() return p:position() and p:position().chapter_id == "3" end, 10, "at 3")
        local retried_ui = ReaderUI.instance
        -- The counter sees this account's current store instance (opened after several switches).
        local probe_mark, sql_probe = #calls, #sql_log
        app:account():getJob("no-such-job")
        app:account():getJob("no-such-job")
        assert(#calls_since(probe_mark) == 2, "the current store is counted")
        assert(#sql_log - sql_probe == 2, "executed SQL is counted, also a reused statement: " .. (#sql_log - sql_probe))
        local turn_mark, turn_lookups, turn_sql, turn_start = #calls, p.stats.lookups, #sql_log, now()
        local ch_order, total_turns = {"3"}, 0
        for _ = 1, 200 do
            retried_ui.rolling:onGotoViewRel(1)
            total_turns = total_turns + 1
            local cur_id = p:position() and p:position().chapter_id
            if cur_id and cur_id ~= ch_order[#ch_order] then ch_order[#ch_order + 1] = cur_id end
            if ch_order[#ch_order] == "5" then break end
        end
        assert(p.capture_timer, "turns scheduled a capture")
        wait_until(function() return not p.capture_timer end, 1, "cross-chapter capture")
        assert(p.current_index == 3 and p.chapter_timer and now() - turn_start < ReaderPort.CHAPTER_DWELL, "captured 5 before dwell")
        assert(ReaderUI.instance == retried_ui and current_file() == retried.path, "same ReaderUI instance and file")
        assert(table.concat(ch_order, ",") == "3,4,5" and total_turns >= 3,
            "natural page turns crossed 3->4->5 (" .. table.concat(ch_order, ",") .. ", turns=" .. total_turns .. ")")
        -- Continuous page turns inside one publication: 0 DB queries, 0 lookups (P10).
        results.p10_cross_turn_calls, results.p10_cross_turn_sql = #calls_since(turn_mark), #sql_log - turn_sql
        results.p10_cross_turn_lookups, results.p10_cross_turns = p.stats.lookups - turn_lookups, total_turns
        assert(results.p10_cross_turn_calls == 0 and results.p10_cross_turn_sql == 0 and results.p10_cross_turn_lookups == 0,
            "continuous page turns including capture touch no store")

        -- (x7) A page turned on the first screen, then the book closed: verify XPointer actually changed
        -- and that the saved position carries this publication's pub_id and revision.
        local first_pub = assert(app.library:findChapter(app:account(), book.ref.key, "2", profile.key))
        reader_open(function() ReaderPort.open(first_pub, {chapter_id = "2", user = true, context = book}) end, "first screen")
        local xp_before = ReaderUI.instance.document:getXPointer()
        ReaderUI.instance.rolling:onGotoViewRel(1)
        local moved_xp = ReaderUI.instance.document:getXPointer()
        assert(moved_xp and moved_xp ~= xp_before, "first page turn changed XPointer")
        ReaderUI.instance:onClose()
        sleep(0.2)
        local closed_at = app:account():getProgress(book.ref.key)
        assert(closed_at and closed_at.position.xpointer == moved_xp
            and closed_at.position.pub_id == first_pub.pub_id and closed_at.position.revision == first_pub.revision,
            "first page turn kept at close with matching pub_id and revision")
        local back_pub = assert(app.library:findChapter(app:account(), book.ref.key, "1", profile.key))
        reader_open(function() ReaderUI:showReader(back_pub.path) end, "reader again")

        -- (x8) A wenku TXT read halfway in translation A, switched to B and back to A: verify A really
        -- moved off page 1 and saved its sidecar before switching out, then reopened at page 1.
        local DocSettings = require("docsettings")
        assert(app:setLanguageSettings({mode = "zh", translators = {"sakura"}}))
        local tA = assert(call(function(cb) app.reading:openWenku(wenku, "第二卷.txt", {}, cb) end, "TXT in A"))
        reader_open(function() ReaderPort.open(tA, {at_start = true, user = true, context = wenku}) end, "TXT A")
        ReaderUI.instance.rolling:onGotoPercent(50)
        sleep(0.3)
        assert(ReaderUI.instance.rolling.current_page > 1, "TXT A moved off page 1 before switch: " .. tostring(ReaderUI.instance.rolling.current_page))
        controller():switchLanguage({mode = "zh", translators = {"youdao"}})
        wait_until(function() return p.publication and p.publication.profile_key ~= tA.profile_key end, 20, "TXT in B")
        local saved_tA = DocSettings:open(tA.path):readSetting("percent_finished")
        assert(saved_tA and saved_tA > 0.1, "TXT A sidecar recorded middle position: " .. tostring(saved_tA))
        controller():switchLanguage({mode = "zh", translators = {"sakura"}})
        wait_until(function() return p.publication and p.publication.profile_key == tA.profile_key and p.ready end, 20, "TXT in A again")
        sleep(0.3)
        assert(ReaderUI.instance.rolling.current_page == 1, "A again opens at its start, not KOReader's saved middle")
        assert(app:setLanguageSettings({mode = "zh", translators = translators}))

        -- (x9) Two callers of one chapter fetch: the first one's callback fails, the second still gets the
        -- file; the prefetch the reader then waits for actually calls bus:promote() and flips the job to
        -- foreground on the bus.
        local wait_profile = orig_profile
        assert(not app.library:findChapter(app:account(), book.ref.key, "4", wait_profile.key), "chapter 4 not on disk")
        ctl{op = "delay", prefix = "/api/novel/hameln/100/chapter/4", seconds = 0.8, times = 1}
        local promoted_ok, real_promote = false, bus.promote
        bus.promote = function(b, jid)
            local ok = real_promote(b, jid)
            if ok then promoted_ok = true end
            return ok
        end
        local first_called, second_got = false, nil
        app.reading:openChapter(book, "4", {prefetch = true, profile = wait_profile}, function()
            first_called = true
            error("a failing waiter")
        end)
        local entry = app.reading.inflight[book.ref.key .. "\0" .. "4" .. "\0" .. wait_profile.key]
        assert(entry and not entry.foreground, "a prefetch in flight")
        app.reading:openChapter(book, "4", {profile = wait_profile}, function(pub2) second_got = pub2 or false end)
        bus.promote = real_promote
        assert(entry.foreground and promoted_ok, "the waiting reader promoted the prefetch on the bus")
        wait_until(function() return second_got ~= nil end, 20, "the second caller")
        assert(first_called, "the failing waiter ran")
        assert(second_got, "the second caller got the chapter")
        print("PASS reader: review r4 exit checks (budgets, missed reconnect, failed state save, 256 chapters, original then Chinese, "
            .. "retried book order, first-screen close, TXT A-B-A, waiter failure)")
    end

    do
        -- Review r4 P2-8: a natural chapter crossing inside a book, suspended in the same tick (well within
        -- 100 ms, before the position capture ran): after the wake-up the new chapter is entered once, one
        -- chapter checkpoint and one website progress write.
        assert(call(function(cb) app.session:login("alice", "pw-a", cb) end, "alice for the crossing"))
        local alice_profile = assert(app.reading:profile(book))
        local cj = assert(app.download:enqueue(book, {kind = "range", title = "跨章休眠", chapter_ids = {"3", "4", "5"}, family_key = "crosssusp"}))
        wait_until(function() return app:account():getJob(cj.job_id).state == "done" end, 30, "the 3-5 book")
        local cross_pub
        for _, pub in ipairs(app:account():listPublications(book.ref.key, alice_profile.key)) do
            if pub.family_key:sub(1, 9) == "crosssusp" then cross_pub = pub end
        end
        assert(cross_pub and #cross_pub.chapters == 3, "a three-chapter book")
        reader_open(function()
            if ReaderUI.instance then ReaderUI.instance:switchDocument(cross_pub.path, true) else ReaderUI:showReader(cross_pub.path) end
        end, "the 3-5 book")
        ReaderPort.open(cross_pub, {chapter_id = "3", user = true, context = book})
        wait_until(function() local pos = p.ready and p:position(); return pos and pos.chapter_id == "3" end, 20, "at 3")
        sleep(ReaderPort.CHAPTER_DWELL + 0.5)
        local intents = {}
        local real_record = app.sync.recordReading
        app.sync.recordReading = function(sync, ref, chapter, position, title, opts)
            if opts and opts.intent then intents[#intents + 1] = chapter end
            return real_record(sync, ref, chapter, position, title, opts)
        end
        local log_mark = #server_log()
        local cui = ReaderUI.instance
        local start_index = p:_chapterIndex(cui, cui.document:getXPointer())
        local cross_turns = 0
        repeat
            cui.rolling:onGotoViewRel(1)
            cross_turns = cross_turns + 1
            assert(cross_turns < 200, "the chapter boundary is reached")
        until p:_chapterIndex(cui, cui.document:getXPointer()) ~= start_index
        local t_cross = now()
        local generation = p.generation
        UIManager:broadcastEvent(Event:new("Suspend"))
        UIManager:broadcastEvent(Event:new("Suspend"))
        assert(p.generation == generation + 1 and p.suspended, "one suspend per crossing")
        assert(now() - t_cross < 0.1, "suspended within 100 ms of the crossing")
        sleep(1)
        UIManager:broadcastEvent(Event:new("Resume"))
        UIManager:broadcastEvent(Event:new("Resume"))
        assert(p.generation == generation + 2 and not p.suspended, "one resume per crossing")
        wait_until(function() return #intents >= 1 end, ReaderPort.CHAPTER_DWELL + 5, "the chapter entered after the wake-up")
        sleep(ReaderPort.CHAPTER_DWELL + 1.5)
        app.sync.recordReading = real_record
        assert(#intents == 1 and intents[1] == "4", "one chapter checkpoint, of chapter 4: " .. table.concat(intents, ","))
        assert(app:account():getProgress(book.ref.key).chapter_id == "4", "the local position is in chapter 4")
        wait_until(function() return tostring(server_history("alice", "hameln/100")):find("4", 1, true) end, 15, "the site has chapter 4")
        sleep(1)
        local puts = 0
        for i = log_mark + 1, #server_log() do
            local e = server_log()[i]
            if e.method == "PUT" and e.path:find("^/api/user/read%-history/hameln/100") then
                assert(e.user == "alice" and e.body == "4")
                puts = puts + 1
            end
        end
        assert(puts == 1, "one website progress write: " .. puts)
        results.review_r4_cross_suspend = {turns = cross_turns, intents = #intents, site_writes = puts}
        signed_jumps(app, book, cross_pub, p)
        local guest_again = assert(call(function(cb) app.reading:openChapter(book, "3", {}, cb) end, "guest chapter 3 again"))
        reader_open(function() ReaderUI:showReader(guest_again.path) end, "guest reader after the crossing")
        print("PASS reader: review r4 crossing then suspend within 100 ms: one chapter checkpoint, one site write")
    end

    results.review_r3 = {retry_other_partition = "refused", deferred_open = "refused", checkpoint_after_failed_sign_in = target}
    print("PASS reader: review r3 regressions (partition retry, deferred open, deferred checkpoint, wenku wait, family kinds, ja->zh dialog, offline order)")

    -- Coexistence: a foreign EPUB is not looked up, not hooked, and its end is left to KOReader.
    local foreign = evidence .. "/foreign.epub"
    os.remove(foreign)
    assert(Epub.build{path = foreign, title = "外部书", language = "zh-CN", source_url = "https://example.com/", book_id = "x",
        revision = "1", chapters = {{chapter_key = "1", title = "外部", xhtml = string.rep("<p>外部书正文。</p>", 50)}}})
    -- The download queue looks for more work on the tick after a job ends.
    sleep(0.2)
    mark, lookups = #calls, p.stats.lookups
    reader_open(function() ReaderUI.instance:switchDocument(foreign, true) end, "foreign", true)
    assert(current_file() == foreign and not p.publication, "the Kovelia publication was closed")
    assert(p.stats.lookups == lookups and #calls_since(mark) == 0, "foreign book: no lookup, no store call: " .. tostring(p.stats.lookups - lookups) .. " " .. table.concat(calls_since(mark), ","))
    local fc = ReaderUI.instance.kovelia and ReaderUI.instance.kovelia.reader_controller
    assert(not ReaderUI.instance.__kovelia_hooked and not (fc and fc:attached()), "foreign book not hooked")
    if esj_plugin then assert(ReaderUI.instance[esj_plugin.name], "ESJLeaf instance present") end
    local foreign_log = #server_log()
    ReaderUI.instance.rolling:onGotoPercent(100)
    ReaderUI.instance.rolling:onGotoViewRel(1)
    sleep(0.5)
    assert(#server_log() == foreign_log and current_file() == foreign, "turning past a foreign book's end stays in KOReader")
    UIManager:broadcastEvent(Event:new("CloseReaderMenu"))
    assert(#load_errors == 0, "documents CREngine could not load: " .. table.concat(load_errors, " | "))
    results.store_calls_total = #calls
    ReaderUI.instance:onClose()
    bus:shutdown()
end

local co = coroutine.create(scenario)
local finished, failure = false, nil
local function tick()
    local ok, e = coroutine.resume(co)
    if not ok then
        local message = type(e) == "table" and ("error " .. tostring(e.code) .. ": " .. tostring(e.message)) or tostring(e)
        failure = debug.traceback(co, message) or message
    end
    if not ok or coroutine.status(co) == "dead" then
        finished = true
        UIManager:quit(0)
        return
    end
    UIManager:scheduleIn(0.01, tick)
end
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen = Device.screen:getSize():copy(), covers_fullscreen = true})
UIManager:scheduleIn(0.05, tick)
UIManager:run()
if not root_case then kill_server() end
if result_file then
    local f = assert(io.open(result_file, "w")); f:write(rapidjson.encode(results)); f:close()
end
if not root_case then os.execute("rm -rf '" .. data_root .. "'") end
assert(finished and not failure, failure or "scenario did not finish")
if not root_case then print("PASS reader: E1, E2, E3, P10, suspend and foreign books (" .. results.order .. ")") end
os.exit(0)
