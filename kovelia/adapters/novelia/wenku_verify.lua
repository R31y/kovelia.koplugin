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
    local opf = Verify.rootfile(texts["META-INF/container.xml"], yield)
    if not opf or not texts[opf] or not Verify.package(texts[opf], opf, seen, yield) then
        return bad("EPUB 缺少可读的书籍目录")
    end
    return {format = "epub", members = count, expanded_bytes = total}
end

local OPF_NS = "http://www.idpf.org/2007/opf"
Verify.MAX_ELEMENTS = 100000
Verify.MAX_DEPTH = 64
local YIELD_ELEMENTS = 4096

local function utf8_char(cp)
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64) end
    if cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
    end
    return string.char(0xF0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64, 0x80 + math.floor(cp / 64) % 64,
        0x80 + cp % 64)
end

local ENTITIES = {amp = "&", lt = "<", gt = ">", quot = '"', apos = "'"}
local function entities(value)
    return (value:gsub("&(#?[xX]?%w+);", function(e)
        local hex = e:match("^#[xX](%x+)$")
        local dec = e:match("^#(%d+)$")
        local cp = hex and tonumber(hex, 16) or dec and tonumber(dec)
        if cp then return cp <= 0x10FFFF and utf8_char(cp) or "" end
        return ENTITIES[e]
    end))
end

Verify.MAX_ATTRIBUTES = 256
Verify.MAX_PREFIXES = 64
local YIELD_SCAN_BYTES = 64 * 1024
-- XML names: ASCII letters, digits and punctuation, plus any byte of a UTF-8 sequence.
local NAME = "[%a_\128-\255][%w_%.%-\128-\255]*"
local QNAME = "^(" .. NAME .. ")(:?)(" .. "[%w_%.%-\128-\255]*" .. ")"

-- The attribute area of a start tag, consumed in order: name, '=', a quoted value, whitespace between.
-- A repeated name, a malformed pair or anything left over makes the tag malformed (nil).
local function attributes(text)
    local out, n, pos = {}, 0, 1
    while true do
        pos = text:find("%S", pos)
        if not pos then return out end
        local name, sep = text:match("^(" .. NAME .. "[:%w_%.%-\128-\255]*)(%s*=%s*)", pos)
        if not name then return nil end
        pos = pos + #name + #sep
        local q = text:sub(pos, pos)
        if q ~= '"' and q ~= "'" then return nil end
        local close = text:find(q, pos + 1, true)
        if not close or out[name] ~= nil then return nil end
        n = n + 1
        if n > Verify.MAX_ATTRIBUTES then return nil end
        out[name] = entities(text:sub(pos + 1, close - 1))
        pos = close + 1
        -- Pairs are separated by whitespace.
        if pos <= #text and not text:sub(pos, pos):match("%s") then return nil end
    end
end

-- The end of a DOCTYPE declaration starting at s ("<!DOCTYPE"): quoted literals, comments and
-- processing instructions inside the internal subset are skipped, so a '>' or ']' in them does not end
-- it. Returns the position of its closing '>' or nil.
local function doctype_end(xml, s)
    local i, subset = s + 9, false
    while true do
        local j = xml:find(subset and "[\"'<%]]" or "[\"'%[>]", i)
        if not j then return nil end
        local ch = xml:sub(j, j)
        if ch == '"' or ch == "'" then
            local k = xml:find(ch, j + 1, true)
            if not k then return nil end
            i = k + 1
        elseif ch == "[" then
            subset, i = true, j + 1
        elseif ch == "]" then
            subset, i = false, j + 1
        elseif ch == ">" then
            return j
        elseif xml:sub(j, j + 3) == "<!--" then
            local k = xml:find("-->", j + 4, true)
            if not k then return nil end
            i = k + 3
        elseif xml:sub(j, j + 1) == "<?" then
            local k = xml:find("?>", j + 2, true)
            if not k then return nil end
            i = k + 2
        else
            i = j + 1
        end
    end
end

-- Walks the elements of `xml` in document order, with their namespace (resolved through the xmlns
-- declarations in scope) and parent: fn(element) for every start tag, where element = {name (local),
-- uri, attrs, parent}. Comments, CDATA, processing instructions and the DOCTYPE are skipped; a '>' inside
-- a quoted attribute value does not end a tag; every end tag must close the open element; exactly one
-- root element. Bounded in elements, depth, attributes and prefixes in scope; yields every
-- YIELD_ELEMENTS elements and every YIELD_SCAN_BYTES scanned. Returns true, or false for malformed or
-- oversized markup (nil, err when cancelled).
local function walk(xml, fn, yield)
    local pos, count, roots, since = 1, 0, 0, 0
    local top = {ns = {xml = "http://www.w3.org/XML/1998/namespace"}, prefixes = 1, depth = 0}
    while true do
        local s = xml:find("<", pos, true)
        if not s then return top.depth == 0 and roots == 1 end
        since = since + (s - pos)
        if xml:sub(s, s + 3) == "<!--" then
            local e = xml:find("-->", s + 4, true)
            if not e then return false end
            pos = e + 3
        elseif xml:sub(s, s + 8) == "<![CDATA[" then
            if top.depth == 0 then return false end
            local e = xml:find("]]>", s + 9, true)
            if not e then return false end
            pos = e + 3
        elseif xml:sub(s + 1, s + 1) == "?" then
            local e = xml:find("?>", s + 2, true)
            if not e then return false end
            pos = e + 2
        elseif xml:sub(s, s + 8) == "<!DOCTYPE" then
            if roots > 0 then return false end
            local e = doctype_end(xml, s)
            if not e then return false end
            pos = e + 1
        elseif xml:sub(s + 1, s + 1) == "!" then
            return false
        else
            local i, quote = s + 1, nil
            while true do
                i = xml:find(quote or "[\"'>]", i, quote ~= nil)
                if not i then return false end
                local ch = xml:sub(i, i)
                if quote then quote = nil
                elseif ch == ">" then break
                else quote = ch end
                i = i + 1
            end
            local body = xml:sub(s + 1, i - 1)
            since = since + (i - s)
            pos = i + 1
            local close = body:sub(1, 1) == "/"
            if close then body = body:sub(2) end
            local prefix_or_name, colon, local_name = body:match(QNAME)
            if not prefix_or_name or (colon == ":" and local_name == "") then return false end
            local qname = prefix_or_name .. colon .. local_name
            local rest = body:sub(#qname + 1)
            if close then
                if top.depth == 0 or top.qname ~= qname or not rest:match("^%s*$") then return false end
                top = top.parent_frame
            else
                local empty = rest:match("/%s*$") ~= nil
                if empty then rest = rest:gsub("/%s*$", "") end
                if rest ~= "" and not rest:match("^%s") then return false end
                count = count + 1
                if top.depth == 0 then roots = roots + 1 end
                if roots > 1 or count > Verify.MAX_ELEMENTS or top.depth + 1 > Verify.MAX_DEPTH then return false end
                local attrs = attributes(rest)
                if not attrs then return false end
                local ns, prefixes = top.ns, top.prefixes
                for k, v in pairs(attrs) do
                    local prefix = k == "xmlns" and "" or k:match("^xmlns:(.+)$")
                    if prefix then
                        if ns == top.ns then
                            ns = {}
                            for a, b in pairs(top.ns) do ns[a] = b end
                        end
                        if ns[prefix] == nil then prefixes = prefixes + 1 end
                        if prefixes > Verify.MAX_PREFIXES then return false end
                        ns[prefix] = v
                    end
                end
                local prefix = colon == ":" and prefix_or_name or ""
                local name = colon == ":" and local_name or prefix_or_name
                if prefix ~= "" and ns[prefix] == nil then return false end
                local frame = {qname = qname, name = name, ns = ns, prefixes = prefixes, uri = ns[prefix], attrs = attrs,
                    parent = top.depth > 0 and top or nil, parent_frame = top, depth = top.depth + 1}
                fn(frame)
                if not empty then top = frame end
                if count % YIELD_ELEMENTS == 0 and yield and not yield() then return nil, Errors.new("CANCELLED", "已取消") end
            end
        end
        if since >= YIELD_SCAN_BYTES then
            since = 0
            if yield and not yield() then return nil, Errors.new("CANCELLED", "已取消") end
        end
    end
end
Verify.walk = walk

local function is(e, name, uri) return e and e.name == name and (uri == nil or e.uri == uri) end

local CONTAINER_NS = "urn:oasis:names:tc:opendocument:xmlns:container"

-- The OPF path of the first rootfile element (container > rootfiles > rootfile, in the container
-- namespace) of container.xml; the whole document must be well formed.
function Verify.rootfile(xml, yield)
    if type(xml) ~= "string" then return nil end
    local found
    local ok = walk(xml, function(e)
        if not found and is(e, "rootfile", CONTAINER_NS) and is(e.parent, "rootfiles", CONTAINER_NS)
            and is(e.parent.parent, "container", CONTAINER_NS) and not e.parent.parent.parent then
            found = e.attrs["full-path"]
        end
    end, yield)
    if not ok or not found then return nil end
    return Verify.safeMember(found) and found or nil
end

-- An OPF href relative to the OPF's directory, as an archive member name (case kept).
local function resolve(base_dir, href)
    href = href:gsub("[#?].*$", ""):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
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

-- The root package element in the OPF namespace with a manifest and a non-empty spine as its children;
-- every itemref (a child of the spine) has an idref naming a manifest item whose file is a member
-- (`members`: set of regular member names). Elements are identified by namespace URI, not prefix.
function Verify.package(xml, opf_path, members, yield)
    local root, items, itemrefs, manifests, spines, bad_ref = nil, {}, {}, 0, 0, false
    local ok = walk(xml, function(e)
        if not e.parent then
            root = root or e
            return
        end
        if e.parent ~= root or not is(root, "package", OPF_NS) then
            if is(e, "item", OPF_NS) and is(e.parent, "manifest", OPF_NS) and e.parent.parent == root then
                if e.attrs.id and e.attrs.href then items[e.attrs.id] = e.attrs.href end
            elseif is(e, "itemref", OPF_NS) and is(e.parent, "spine", OPF_NS) and e.parent.parent == root then
                if not e.attrs.idref then bad_ref = true else itemrefs[#itemrefs + 1] = e.attrs.idref end
            end
            return
        end
        if is(e, "manifest", OPF_NS) then manifests = manifests + 1
        elseif is(e, "spine", OPF_NS) then spines = spines + 1 end
    end, yield)
    if not ok or bad_ref or not is(root, "package", OPF_NS) or manifests ~= 1 or spines ~= 1 or #itemrefs == 0 then
        return false
    end
    local base_dir = opf_path:match("^(.*)/[^/]*$") or ""
    for _, idref in ipairs(itemrefs) do
        local href = items[idref]
        local member = href and resolve(base_dir, href)
        if not member or not (members and members[member]) then return false end
    end
    return true
end

-- The whole file is read: control bytes anywhere mean binary data, not text; the first content after a
-- BOM and blank space (wherever it starts) must not be a web page or an error payload. Constant memory:
-- blank space is dropped as it is read and at most 32 bytes of the first content are kept.
local function page_like(text)
    local content = text:lower()
    return content:match("^<!doctype") or content:match("^<html") or content:match("^<%?xml") or content:match('^{%s*"')
end

function Verify.txt(path, yield)
    local f = io.open(path, "rb")
    if not f then return bad("找不到下载文件") end
    local lead, started, bytes = "", false, 0
    -- A JSON body (an error object or array), however it is indented: '{' then '"' or '}', or '[' then
    -- '{', '"' or ']', as the first two characters other than blank space.
    local json, first = nil, nil
    local function json_scan(chunk)
        local pos = 1
        while json == nil do
            local i = chunk:find("%S", pos)
            if not i then return end
            local c = chunk:sub(i, i)
            if not first then
                first = c
                if c ~= "{" and c ~= "[" then json = false end
            else
                json = (first == "{" and (c == '"' or c == "}")) or (first == "[" and (c == "{" or c == '"' or c == "]"))
            end
            pos = i + 1
        end
    end
    while true do
        local chunk, re = f:read(Verify.YIELD_BYTES)
        if not chunk then
            f:close()
            if re then return bad("读取下载文件失败") end
            break
        end
        if bytes == 0 then chunk = chunk:gsub("^\239\187\191", "") end
        bytes = bytes + #chunk
        if chunk:find("[%z\1-\8\11\12\14-\31]") then
            f:close()
            return bad("TXT 内容包含网页、错误响应或不支持的编码")
        end
        json_scan(chunk)
        if json then f:close(); return bad("TXT 内容包含网页、错误响应或不支持的编码") end
        if not started then
            if lead == "" then chunk = chunk:match("^%s*(.*)$") end
            lead = lead .. chunk:sub(1, 32 - #lead)
            if #lead >= 16 then
                started = true
                if page_like(lead) then f:close(); return bad("TXT 内容包含网页、错误响应或不支持的编码") end
            end
        end
        if yield and not yield() then f:close(); return nil, Errors.new("CANCELLED", "已取消") end
    end
    if not started then
        if lead == "" then return bad("下载文件为空") end
        if page_like(lead) then return bad("TXT 内容包含网页、错误响应或不支持的编码") end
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
