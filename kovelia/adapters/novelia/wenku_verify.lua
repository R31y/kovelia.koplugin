-- Wenku volume verification after download (ARCHITECTURE 8, 3.6): the file was hashed while it
-- streamed in; this is the one read-back pass. EPUB: libarchive walks every member and checks its CRC
-- without extracting (member count, member path bytes, per-member and total expanded size checked while
-- reading, safe paths, regular files only, mimetype). The container's rootfile element names the OPF;
-- its package element (OPF namespace) holds a manifest and a non-empty spine whose every itemref names
-- a manifest item that is a member of the archive, so the reader has something to open. Metadata kept
-- in memory is bounded in total. TXT keeps its type; the whole file must be text (its first content no
-- web page or error payload, no control bytes anywhere). Both yield every 256 KiB read.
local Errors = require("kovelia.core.domain.errors")

local Verify = {}

Verify.MAX_FILE_BYTES = 256 * 1024 * 1024
Verify.MAX_EXPANDED_BYTES = 512 * 1024 * 1024
Verify.MAX_MEMBER_BYTES = 128 * 1024 * 1024
Verify.MAX_MEMBERS = 20000
Verify.MAX_METADATA_BYTES = 2 * 1024 * 1024
Verify.MAX_METADATA_TOTAL = 4 * 1024 * 1024
Verify.MAX_PATHS_TOTAL = 2 * 1024 * 1024
Verify.YIELD_BYTES = 256 * 1024

local function bad(message) return nil, Errors.new("INVALID_FILE", message) end

function Verify.safeMember(path)
    return type(path) == "string" and #path > 0 and #path < 4096 and not path:find("[%z\\]")
        and not path:match("^/") and not path:match("^%a:") and not ("/" .. path .. "/"):find("/../", 1, true)
        and not ("/" .. path .. "/"):find("/./", 1, true)
end

local archive_lib
local function libarchive()
    if archive_lib then return archive_lib end
    local ffi = require("ffi")
    if not pcall(require, "ffi/libarchive_h") then return nil end
    local ok, lib = pcall(ffi.loadlib, "archive", "13")
    if ok then archive_lib = lib end
    return archive_lib
end

-- yield(): called between members so a worker stays responsive; a falsy return cancels.
function Verify.epub(path, yield)
    local lib = libarchive()
    if not lib then return nil, Errors.new("ARCHIVE_UNAVAILABLE", "当前 KOReader 缺少文件校验库") end
    local ffi = require("ffi")
    local archive, entry = lib.archive_read_new(), lib.archive_entry_new()
    if archive == nil or entry == nil then return bad("无法初始化 EPUB 校验") end
    local function close()
        lib.archive_read_close(archive); lib.archive_free(archive); lib.archive_entry_free(entry)
    end
    lib.archive_read_support_format_all(archive)
    lib.archive_read_support_filter_all(archive)
    if lib.archive_read_open_filename(archive, path, 262144) ~= 0 then close(); return bad("EPUB 压缩结构损坏") end
    local seen, texts, total, count, meta_total, since_yield, path_total = {}, {}, 0, 0, 0, 0, 0
    local buffer = ffi.new("char[262144]")
    while true do
        local status = lib.archive_read_next_header2(archive, entry)
        if status == 1 then break end
        if status ~= 0 then close(); return bad("EPUB 目录或校验码损坏") end
        local name_ptr = lib.archive_entry_pathname(entry)
        local name = name_ptr ~= nil and ffi.string(name_ptr) or nil
        local kind = lib.archive_entry_filetype(entry)
        local size = tonumber(lib.archive_entry_size(entry))
        count = count + 1
        if not Verify.safeMember(name) or seen[name] or count > Verify.MAX_MEMBERS or size < 0
            or size > Verify.MAX_MEMBER_BYTES or (kind ~= 32768 and kind ~= 16384) then
            close(); return bad("EPUB 包含无效路径或异常文件")
        end
        path_total = path_total + #name
        if path_total > Verify.MAX_PATHS_TOTAL then close(); return bad("EPUB 包含无效路径或异常文件") end
        seen[name] = kind == 32768 or nil
        local collect = name == "mimetype" or name == "META-INF/container.xml" or name:lower():match("%.opf$")
        if collect and size > Verify.MAX_METADATA_BYTES then close(); return bad("EPUB 元数据过大") end
        if collect then
            meta_total = meta_total + size
            if meta_total > Verify.MAX_METADATA_TOTAL then close(); return bad("EPUB 元数据过大") end
        end
        local chunks, read = {}, 0
        while true do
            local n = tonumber(lib.archive_read_data(archive, buffer, 262144))
            if n == 0 then break end
            if n < 0 then close(); return bad("EPUB 内容不完整或 CRC 校验失败") end
            read, total, since_yield = read + n, total + n, since_yield + n
            if read > size or read > Verify.MAX_MEMBER_BYTES then close(); return bad("EPUB 文件长度不符") end
            if total > Verify.MAX_EXPANDED_BYTES then close(); return bad("EPUB 解压体积超过限制") end
            if collect then chunks[#chunks + 1] = ffi.string(buffer, n) end
            if since_yield >= Verify.YIELD_BYTES then
                since_yield = 0
                if yield and not yield() then close(); return nil, Errors.new("CANCELLED", "已取消") end
            end
        end
        if kind == 32768 and read ~= size then close(); return bad("EPUB 文件长度不符") end
        if collect then texts[name] = table.concat(chunks) end
        if yield and not yield() then close(); return nil, Errors.new("CANCELLED", "已取消") end
    end
    close()
    if texts.mimetype ~= "application/epub+zip" then return bad("下载的 ZIP 不是 EPUB") end
    local opf = Verify.rootfile(texts["META-INF/container.xml"])
    if not opf or not texts[opf] or not Verify.package(texts[opf], opf, seen) then
        return bad("EPUB 缺少可读的书籍目录")
    end
    return {format = "epub", members = count, expanded_bytes = total}
end

-- Markup only: comments, CDATA and processing instructions removed, so text that merely mentions an
-- element does not count as one.
local function markup(xml)
    return (xml:gsub("<!%-%-.-%-%->", ""):gsub("<!%[CDATA%[.-%]%]>", ""):gsub("<%?.-%?>", ""):gsub("<!.->", ""))
end

local function attr(attrs, name)
    local q = name:gsub("%p", "%%%0")
    return attrs:match("%s" .. q .. '%s*=%s*"([^"]*)"') or attrs:match("%s" .. q .. "%s*=%s*'([^']*)'")
end

-- Elements in document order: {close, prefix, name (local), attrs, empty}.
local function elements(xml)
    local out = {}
    for close, qname, attrs, empty in markup(xml):gmatch("<(/?)([%a_][%w_%.%-]*:?[%w_%.%-]*)(.-)(/?)>") do
        local prefix, name = qname:match("^([^:]+):(.+)$")
        out[#out + 1] = {close = close == "/", prefix = prefix or "", name = name or qname, attrs = attrs,
            empty = empty == "/"}
    end
    return out
end

-- The OPF path of the first rootfile element of container.xml.
function Verify.rootfile(xml)
    if type(xml) ~= "string" then return nil end
    for _, e in ipairs(elements(xml)) do
        if not e.close and e.name == "rootfile" then
            local path = attr(e.attrs, "full-path")
            return path and Verify.safeMember(path) and path or nil
        end
    end
end

local function unescape(href)
    return (href:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end):gsub("&amp;", "&"))
end

-- An OPF href relative to the OPF's directory, as an archive member name.
local function resolve(base_dir, href)
    href = unescape((href:gsub("[#?].*$", "")))
    if href == "" or href:match("^%a[%w+.-]*:") or href:sub(1, 1) == "/" then return nil end
    local parts = {}
    for part in ((base_dir ~= "" and base_dir .. "/" or "") .. href):gmatch("[^/]+") do
        if part == ".." then
            if #parts == 0 then return nil end
            parts[#parts] = nil
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    return table.concat(parts, "/")
end

-- The package element in the OPF namespace with a manifest and a non-empty spine inside it; every
-- itemref names a manifest item whose file is a member (`members`: set of regular member names).
function Verify.package(xml, opf_path, members)
    local list = elements(xml)
    local prefix, depth, in_manifest, in_spine
    local items, itemrefs, saw_manifest, saw_spine = {}, {}, false, false
    for _, e in ipairs(list) do
        if not prefix then
            if not e.close and e.name == "package" then
                local ns = e.prefix ~= "" and ("xmlns:" .. e.prefix) or "xmlns"
                if attr(e.attrs, ns) ~= "http://www.idpf.org/2007/opf" then return false end
                prefix, depth = e.prefix, e.empty and 0 or 1
                if e.empty then break end
            end
        elseif e.prefix == prefix then
            if e.close then
                if e.name == "manifest" then in_manifest = false
                elseif e.name == "spine" then in_spine = false
                elseif e.name == "package" then depth = 0; break end
            elseif e.name == "manifest" and not e.empty then
                in_manifest, saw_manifest = true, true
            elseif e.name == "spine" then
                saw_spine = true
                in_spine = not e.empty
            elseif e.name == "item" and in_manifest then
                local id, href = attr(e.attrs, "id"), attr(e.attrs, "href")
                if id and href then items[id] = href end
            elseif e.name == "itemref" and in_spine then
                itemrefs[#itemrefs + 1] = attr(e.attrs, "idref")
            end
        end
    end
    if not prefix or depth ~= 0 or not saw_manifest or not saw_spine or #itemrefs == 0 then return false end
    local base_dir = opf_path:match("^(.*)/[^/]*$") or ""
    for _, idref in ipairs(itemrefs) do
        local href = idref and items[idref]
        local member = href and resolve(base_dir, href)
        if not member or not (members and members[member]) then return false end
    end
    return true
end

-- The whole file is read: control bytes anywhere mean binary data, not text; the first content after a
-- BOM and blank space (wherever it starts) must not be a web page or an error payload.
local function page_like(text)
    local content = text:lower()
    return content:match("^<!doctype") or content:match("^<html") or content:match("^<%?xml") or content:match('^{%s*"')
end

function Verify.txt(path, yield)
    local f = io.open(path, "rb")
    if not f then return bad("找不到下载文件") end
    local lead, started, bytes = "", false, 0
    while true do
        local chunk, re = f:read(Verify.YIELD_BYTES)
        if not chunk then
            f:close()
            if re then return bad("读取下载文件失败") end
            break
        end
        bytes = bytes + #chunk
        if chunk:find("[%z\1-\8\11\12\14-\31]") then
            f:close()
            return bad("TXT 内容包含网页、错误响应或不支持的编码")
        end
        if not started then
            lead = (lead .. chunk):gsub("^\239\187\191", "")
            local rest = lead:match("^%s*(.*)$")
            if #rest >= 16 then
                started = true
                if page_like(rest) then f:close(); return bad("TXT 内容包含网页、错误响应或不支持的编码") end
            end
        end
        if yield and not yield() then f:close(); return nil, Errors.new("CANCELLED", "已取消") end
    end
    if not started then
        local rest = lead:match("^%s*(.*)$")
        if rest == "" then return bad("下载文件为空") end
        if page_like(rest) then return bad("TXT 内容包含网页、错误响应或不支持的编码") end
    end
    return {format = "txt", bytes_read = bytes}
end

-- path: the downloaded file; volume_id: decides the expected type (.epub / .txt);
-- content_type: response header. Returns {format, bytes, ...} or nil, err.
function Verify.file(path, volume_id, content_type, yield)
    local f = io.open(path, "rb")
    if not f then return bad("找不到下载文件") end
    local head = f:read(4096) or ""
    local size = f:seek("end")
    f:close()
    if size == 0 then return bad("下载文件为空") end
    if size > Verify.MAX_FILE_BYTES then return bad("文件超过 256 MiB 上限") end
    local mime = (content_type or ""):lower()
    if mime:find("text/html", 1, true) or mime:find("application/json", 1, true) then
        return bad("服务器返回了页面或错误数据，未保存为书籍")
    end
    local want = type(volume_id) == "string" and volume_id:lower():match("%.(%a+)$")
    local result, e
    if head:sub(1, 4) == "PK\3\4" and want == "epub" then
        result, e = Verify.epub(path, yield)
    elseif want == "txt" and head:sub(1, 4) ~= "PK\3\4" then
        result, e = Verify.txt(path, yield)
    else
        return bad("文件签名与 EPUB/TXT 格式不符")
    end
    if not result then return nil, e end
    result.bytes = size
    return result
end

return Verify
