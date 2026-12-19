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
Verify.MAX_NS_URI_BYTES = 4096
local YIELD_SCAN_BYTES = 64 * 1024
-- XML names: ASCII letters, digits and punctuation, plus any byte of a UTF-8 sequence.
-- Split into start-byte and continuation-byte classes so every match is strictly linear (no
-- overlapping quantifiers to backtrack on malformed input).
local NAME_START = "[%a_\128-\255]"
local NAME_CONT = "[%w_%.%-\128-\255]"
local NAME = NAME_START .. NAME_CONT .. "*"
Verify.MAX_NAME_BYTES = 1024
Verify.MAX_HREF_BYTES = 3 * 4096

-- Checks that a parsed QName (no ':' or exactly one ':' with valid NCName on both sides) is valid.
-- Returns prefix ("" if unprefixed), local_name; or nil if invalid.
local function split_qname(qname)
    local colon = qname:find(":", 1, true)
    if not colon then
        if qname:find("^" .. NAME .. "$") then return "", qname end
        return nil
    end
    if qname:find(":", colon + 1, true) then return nil end
    local p, l = qname:sub(1, colon - 1), qname:sub(colon + 1)
    if p:find("^" .. NAME .. "$") and l:find("^" .. NAME .. "$") then return p, l end
    return nil
end

-- Accounts `delta` scanned bytes toward `since_ref`, yielding once per YIELD_SCAN_BYTES chunk.
local function account_bytes(delta, yield, since_ref)
    if delta <= 0 then return true end
    since_ref[1] = since_ref[1] + delta
    while since_ref[1] >= YIELD_SCAN_BYTES do
        since_ref[1] = since_ref[1] - YIELD_SCAN_BYTES
        if yield and not yield() then return false end
    end
    return true
end

-- Bounded chunk search for literal `needle` starting at `from`. Scans at most YIELD_SCAN_BYTES per
-- chunk (so each byte is visited once and yield runs BEFORE scanning further). Returns match index,
-- false if absent, or nil + err when cancelled.
-- Windows start small and double up to YIELD_SCAN_BYTES, so a nearby match costs only the distance
-- to it (no 64 KiB copy per short token) while a far one is still scanned chunk by chunk.
local FIRST_WINDOW = 256
local function find_literal_yield(xml, needle, from, yield, since_ref)
    local pos, len, nlen, window = from, #xml, #needle, FIRST_WINDOW
    while pos <= len do
        local chunk_end = math.min(len, pos + window - 1)
        window = math.min(window * 2, YIELD_SCAN_BYTES)
        local slice_end = math.min(len, chunk_end + nlen - 1)
        local rel = xml:sub(pos, slice_end):find(needle, 1, true)
        if rel then
            local found = pos + rel - 1
            if not account_bytes(found + nlen - pos, yield, since_ref) then
                return nil, Errors.new("CANCELLED", "已取消")
            end
            return found
        end
        if not account_bytes(chunk_end - pos + 1, yield, since_ref) then
            return nil, Errors.new("CANCELLED", "已取消")
        end
        pos = chunk_end + 1
    end
    return false
end

-- Bounded chunk search for a single-byte character class pattern (no multi-byte matches).
local function find_char_yield(xml, pat, from, yield, since_ref)
    local pos, len, window = from, #xml, FIRST_WINDOW
    while pos <= len do
        local chunk_end = math.min(len, pos + window - 1)
        window = math.min(window * 2, YIELD_SCAN_BYTES)
        local rel = xml:sub(pos, chunk_end):find(pat)
        if rel then
            local found = pos + rel - 1
            if not account_bytes(found - pos + 1, yield, since_ref) then
                return nil, Errors.new("CANCELLED", "已取消")
            end
            return found
        end
        if not account_bytes(chunk_end - pos + 1, yield, since_ref) then
            return nil, Errors.new("CANCELLED", "已取消")
        end
        pos = chunk_end + 1
    end
    return false
end

local function read_name(text, pos)
    local name = text:sub(pos, pos + Verify.MAX_NAME_BYTES):match("^[%w_%.%-:\128-\255]+")
    if not name or #name > Verify.MAX_NAME_BYTES then return nil end
    return name
end

-- Keep a reference spanning two chunks intact, without rescanning the whole attribute.
local function attribute_value(text, first, last, yield, since_ref)
    local parts
    while first <= last do
        local stop = math.min(first + YIELD_SCAN_BYTES - 1, last)
        local chunk = text:sub(first, stop)
        if chunk:find("<", 1, true) then return false end
        if stop < last then
            local amp = chunk:find("&[#%w]*$")
            -- A reference (including '&' and ';') must fit in one full scan block.
            if amp == 1 then return false end
            if amp then
                stop = first + amp - 2
                chunk = chunk:sub(1, amp - 1)
            end
        end
        local value = entities(chunk)
        if not account_bytes(#chunk, yield, since_ref) then return nil, Errors.new("CANCELLED", "已取消") end
        if not parts and stop == last then return value end
        parts = parts or {}
        parts[#parts + 1] = value
        first = stop + 1
    end
    return parts and table.concat(parts) or ""
end

-- Parse in place so neither a long tag nor its whitespace tail needs a second full scan.
local function attributes(text, pos, yield, since_ref)
    local out, n = {}, 0
    while true do
        local s, se = find_char_yield(text, "%S", pos, yield, since_ref)
        if s == nil then return nil, se end
        if not s then return false end
        local ch = text:sub(s, s)
        if ch == ">" then return out, s + 1, false end
        if ch == "/" then
            local end_tag, err = find_char_yield(text, "%S", s + 1, yield, since_ref)
            if end_tag == nil then return nil, err end
            if not end_tag or text:sub(end_tag, end_tag) ~= ">" then return false end
            return out, end_tag + 1, true
        end
        if s == pos then return false end
        local name = read_name(text, s)
        if not name or not split_qname(name) or out[name] ~= nil then return false end
        n = n + 1
        if n > Verify.MAX_ATTRIBUTES then return false end
        if not account_bytes(#name, yield, since_ref) then return nil, Errors.new("CANCELLED", "已取消") end
        local eq, eqe = find_char_yield(text, "%S", s + #name, yield, since_ref)
        if eq == nil then return nil, eqe end
        if not eq or text:sub(eq, eq) ~= "=" then return false end
        local qs, qse = find_char_yield(text, "%S", eq + 1, yield, since_ref)
        if qs == nil then return nil, qse end
        if not qs then return false end
        local q = text:sub(qs, qs)
        if q ~= '"' and q ~= "'" then return false end
        local close, ce = find_literal_yield(text, q, qs + 1, yield, since_ref)
        if close == nil then return nil, ce end
        if not close then return false end
        local value, e = attribute_value(text, qs + 1, close - 1, yield, since_ref)
        if not value then return value, e end
        out[name] = value
        pos = close + 1
    end
end

-- The end of a DOCTYPE declaration starting at s ("<!DOCTYPE"): quoted literals, comments and
-- processing instructions inside the internal subset are skipped with bounded chunk searches.
-- Returns the position of its closing '>', false for malformed, or nil + err when cancelled.
local function doctype_end(xml, s, yield, since_ref)
    local i, subset = s + 9, false
    while true do
        local j, je = find_char_yield(xml, subset and "[\"'<%]]" or "[\"'%[>]", i, yield, since_ref)
        if j == nil then return nil, je end
        if not j then return false end
        local ch = xml:sub(j, j)
        if ch == '"' or ch == "'" then
            local k, ke = find_literal_yield(xml, ch, j + 1, yield, since_ref)
            if k == nil then return nil, ke end
            if not k then return false end
            i = k + 1
        elseif ch == "[" then
            subset, i = true, j + 1
        elseif ch == "]" then
            subset, i = false, j + 1
        elseif ch == ">" then
            return j
        elseif xml:sub(j, j + 3) == "<!--" then
            local k, ke = find_literal_yield(xml, "-->", j + 4, yield, since_ref)
            if k == nil then return nil, ke end
            if not k then return false end
            i = k + 3
        elseif xml:sub(j, j + 1) == "<?" then
            local k, ke = find_literal_yield(xml, "?>", j + 2, yield, since_ref)
            if k == nil then return nil, ke end
            if not k then return false end
            i = k + 2
        else
            i = j + 1
        end
    end
end

-- Walks the elements of `xml` in document order, with their namespace (resolved through the xmlns
-- declarations in scope) and parent: fn(element) for every start tag, where element = {name (local),
-- uri, attrs, parent}. An optional UTF-8 BOM at byte 1 is consumed; only whitespace, comments, PIs
-- and (before root) DOCTYPE are allowed outside the root element; every element and attribute prefix
-- must be bound in scope; expanded attribute names are checked via nested tables (zero URI copying);
-- xmlns URIs are capped at MAX_NS_URI_BYTES; raw '<' is forbidden inside attribute values; every end
-- tag must close the open element; exactly one root element. All scanning branches advance in bounded
-- YIELD_SCAN_BYTES chunks.
local function walk(xml, fn, yield)
    local pos, count, roots, since_ref = 1, 0, 0, {0}
    if xml:sub(1, 3) == "\239\187\191" then pos = 4 end
    local top = {ns = {xml = "http://www.w3.org/XML/1998/namespace"}, prefixes = 1, depth = 0}
    while true do
        local s, se
        if top.depth == 0 then
            s, se = find_char_yield(xml, "%S", pos, yield, since_ref)
            if s and xml:sub(s, s) ~= "<" then return false end
        else
            s, se = find_literal_yield(xml, "<", pos, yield, since_ref)
        end
        if s == nil then return nil, se end
        if not s then return top.depth == 0 and roots == 1 end
        if xml:sub(s, s + 3) == "<!--" then
            local e, ce = find_literal_yield(xml, "-->", s + 4, yield, since_ref)
            if e == nil then return nil, ce end
            if not e then return false end
            pos = e + 3
        elseif xml:sub(s, s + 8) == "<![CDATA[" then
            if top.depth == 0 then return false end
            local e, ce = find_literal_yield(xml, "]]>", s + 9, yield, since_ref)
            if e == nil then return nil, ce end
            if not e then return false end
            pos = e + 3
        elseif xml:sub(s + 1, s + 1) == "?" then
            local e, ce = find_literal_yield(xml, "?>", s + 2, yield, since_ref)
            if e == nil then return nil, ce end
            if not e then return false end
            pos = e + 2
        elseif xml:sub(s, s + 8) == "<!DOCTYPE" then
            if roots > 0 or top.depth > 0 then return false end
            local e, ce = doctype_end(xml, s, yield, since_ref)
            if e == nil then return nil, ce end
            if not e then return false end
            pos = e + 1
        elseif xml:sub(s + 1, s + 1) == "!" then
            return false
        else
            local close = xml:sub(s + 1, s + 1) == "/"
            local start = s + (close and 2 or 1)
            local qname = read_name(xml, start)
            if not qname then return false end
            local prefix, name = split_qname(qname)
            if not prefix then return false end
            if not account_bytes(#qname, yield, since_ref) then return nil, Errors.new("CANCELLED", "已取消") end
            pos = start + #qname
            if close then
                local end_tag, err = find_char_yield(xml, "%S", pos, yield, since_ref)
                if end_tag == nil then return nil, err end
                if not end_tag or xml:sub(end_tag, end_tag) ~= ">" or top.qname ~= qname then return false end
                pos, top = end_tag + 1, top.parent_frame
            else
                count = count + 1
                if top.depth == 0 then roots = roots + 1 end
                if roots > 1 or count > Verify.MAX_ELEMENTS or top.depth + 1 > Verify.MAX_DEPTH then return false end
                local attrs, next_pos, empty = attributes(xml, pos, yield, since_ref)
                if not attrs then return attrs, next_pos end
                pos = next_pos
                local ns, prefixes = top.ns, top.prefixes
                for k, v in pairs(attrs) do
                    local declared = k == "xmlns" and "" or k:match("^xmlns:(.+)$")
                    if declared then
                        if declared ~= "" and not declared:find("^" .. NAME .. "$") then return false end
                        if #v > Verify.MAX_NS_URI_BYTES then return false end
                        if ns == top.ns then
                            ns = {}
                            for a, b in pairs(top.ns) do ns[a] = b end
                        end
                        if ns[declared] == nil then prefixes = prefixes + 1 end
                        if prefixes > Verify.MAX_PREFIXES then return false end
                        ns[declared] = v
                    end
                end
                -- Verify attribute prefixes are bound and expanded names are unique using nested
                -- tables (expanded[uri][local] = true) so namespace URIs are never copied per attr.
                local expanded = {}
                for k in pairs(attrs) do
                    if k ~= "xmlns" and not k:match("^xmlns:") then
                        local ap, al = split_qname(k)
                        if not ap then return false end
                        local auri = ""
                        if ap ~= "" then
                            auri = ns[ap]
                            if auri == nil or auri == "" then return false end
                        end
                        local bucket = expanded[auri]
                        if not bucket then bucket = {}; expanded[auri] = bucket end
                        if bucket[al] then return false end
                        bucket[al] = true
                    end
                end
                if prefix ~= "" and (ns[prefix] == nil or ns[prefix] == "") then return false end
                local frame = {qname = qname, name = name, ns = ns, prefixes = prefixes, uri = ns[prefix], attrs = attrs,
                    parent = top.depth > 0 and top or nil, parent_frame = top, depth = top.depth + 1}
                fn(frame)
                if not empty then top = frame end
                if count % YIELD_ELEMENTS == 0 and yield and not yield() then return nil, Errors.new("CANCELLED", "已取消") end
            end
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
local function resolve(base_dir, href, yield, budget)
    if #href > Verify.MAX_HREF_BYTES then return nil end
    if not account_bytes(#href * 2 + #base_dir, yield, budget) then return nil, Errors.new("CANCELLED", "已取消") end
    href = href:gsub("[#?].*$", ""):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
    if href == "" or href:match("^%a[%w+.-]*:") or href:sub(1, 1) == "/" then return nil end
    local parts = {}
    for part in ((base_dir ~= "" and base_dir .. "/" or "") .. href):gmatch("[^/]+") do
        if not account_bytes(#part + 1, yield, budget) then return nil, Errors.new("CANCELLED", "已取消") end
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
                local href = e.attrs.href
                if href and #href > Verify.MAX_HREF_BYTES then bad_ref = true
                elseif e.attrs.id and href then items[e.attrs.id] = href end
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
    local resolved, budget = {}, {0}
    for idx, idref in ipairs(itemrefs) do
        local href = items[idref]
        if not href then return false end
        local member = resolved[href]
        if member == nil then
            local err
            member, err = resolve(base_dir, href, yield, budget)
            if err then return nil, err end
            resolved[href] = member
        end
        if not member or not (members and members[member]) then return false end
        if idx % YIELD_ELEMENTS == 0 and yield and not yield() then return nil, Errors.new("CANCELLED", "已取消") end
    end
    return true
end

-- The whole file is read: control bytes anywhere mean binary data, not text; the first content after a
-- BOM and blank space (wherever it starts) must not be a web page or an error payload. When the first
-- non-blank byte is '{' or '[', an O(1)-memory streaming RFC 8259 JSON recognizer runs across chunks:
--   * any invalid JSON syntax immediately marks it plain text (so "[1] 第一章", '["台词" 并非 JSON]'
--     and arbitrarily large novels starting with '[' are accepted);
--   * a complete valid JSON object or array of ANY size is rejected;
--   * nesting deeper than MAX_JSON_DEPTH while remaining valid JSON syntax is conservatively rejected
--     as a JSON payload rather than silently accepted.
Verify.MAX_JSON_DEPTH = 64

local function page_like(text)
    local content = text:lower()
    return content:match("^<!doctype") or content:match("^<html") or content:match("^<%?xml")
end

-- O(1)-memory streaming RFC 8259 JSON recognizer (for root objects/arrays).
-- status: "active" | "done" (valid complete JSON) | "not_json" | "too_deep"
local function json_stream_new()
    return {status = "active", stack = {}, expect = "value", str_esc = false, str_u = 0,
        lit = nil, lit_pos = 0, num = nil}
end

local function json_after_value(st)
    local n = #st.stack
    if n == 0 then
        st.expect = "eof"
    elseif st.stack[n] == "{" then
        st.expect = "obj_comma_or_end"
    else
        st.expect = "arr_comma_or_end"
    end
end

local function json_stream_feed(st, chunk)
    local i, len = 1, #chunk
    while i <= len and st.status == "active" do
        local ch = chunk:sub(i, i)
        local ex = st.expect
        if ex == "string" or ex == "obj_key_str" then
            if st.str_u > 0 then
                if not ch:match("%x") then st.status = "not_json"; return end
                st.str_u = st.str_u - 1
                i = i + 1
            elseif st.str_esc then
                st.str_esc = false
                if ch == "u" then
                    st.str_u = 4
                elseif not ch:match('^["\\/bfnrt]$') then
                    st.status = "not_json"; return
                end
                i = i + 1
            elseif ch == "\\" then
                st.str_esc = true; i = i + 1
            elseif ch == '"' then
                i = i + 1
                if ex == "obj_key_str" then st.expect = "obj_colon" else json_after_value(st) end
            else
                if ch:byte() < 32 then st.status = "not_json"; return end
                local next_sp = chunk:find('["\\%z\1-\31]', i)
                i = next_sp or (len + 1)
            end
        elseif ex == "lit" then
            if ch ~= st.lit:sub(st.lit_pos, st.lit_pos) then st.status = "not_json"; return end
            st.lit_pos = st.lit_pos + 1
            i = i + 1
            if st.lit_pos > #st.lit then st.lit = nil; json_after_value(st) end
        elseif ex == "num" then
            local phase = st.num
            if phase == "sign" then
                if ch == "0" then st.num = "zero"; i = i + 1
                elseif ch:match("[1-9]") then st.num = "int"; i = i + 1
                else st.status = "not_json"; return end
            elseif phase == "zero" then
                if ch == "." then st.num = "dot"; i = i + 1
                elseif ch == "e" or ch == "E" then st.num = "exp_sign"; i = i + 1
                else st.num = nil; json_after_value(st) end
            elseif phase == "int" then
                if ch:match("%d") then i = i + 1
                elseif ch == "." then st.num = "dot"; i = i + 1
                elseif ch == "e" or ch == "E" then st.num = "exp_sign"; i = i + 1
                else st.num = nil; json_after_value(st) end
            elseif phase == "dot" then
                if ch:match("%d") then st.num = "frac"; i = i + 1 else st.status = "not_json"; return end
            elseif phase == "frac" then
                if ch:match("%d") then i = i + 1
                elseif ch == "e" or ch == "E" then st.num = "exp_sign"; i = i + 1
                else st.num = nil; json_after_value(st) end
            elseif phase == "exp_sign" then
                if ch == "+" or ch == "-" then st.num = "exp_d"; i = i + 1
                elseif ch:match("%d") then st.num = "exp"; i = i + 1
                else st.status = "not_json"; return end
            elseif phase == "exp_d" then
                if ch:match("%d") then st.num = "exp"; i = i + 1 else st.status = "not_json"; return end
            elseif phase == "exp" then
                if ch:match("%d") then i = i + 1 else st.num = nil; json_after_value(st) end
            end
        elseif ch == " " or ch == "\t" or ch == "\r" or ch == "\n" then
            local ns = chunk:find("[^ \t\r\n]", i)
            i = ns or (len + 1)
        elseif ex == "eof" then
            st.status = "not_json"; return
        elseif ex == "obj_key_or_end" then
            if ch == "}" then st.stack[#st.stack] = nil; i = i + 1; json_after_value(st)
            elseif ch == '"' then st.expect = "obj_key_str"; i = i + 1
            else st.status = "not_json"; return end
        elseif ex == "obj_key" then
            if ch == '"' then st.expect = "obj_key_str"; i = i + 1
            else st.status = "not_json"; return end
        elseif ex == "obj_colon" then
            if ch == ":" then st.expect = "value"; i = i + 1
            else st.status = "not_json"; return end
        elseif ex == "obj_comma_or_end" then
            if ch == "," then st.expect = "obj_key"; i = i + 1
            elseif ch == "}" then st.stack[#st.stack] = nil; i = i + 1; json_after_value(st)
            else st.status = "not_json"; return end
        elseif ex == "arr_val_or_end" then
            if ch == "]" then st.stack[#st.stack] = nil; i = i + 1; json_after_value(st)
            else st.expect = "value" end
        elseif ex == "arr_comma_or_end" then
            if ch == "," then st.expect = "value"; i = i + 1
            elseif ch == "]" then st.stack[#st.stack] = nil; i = i + 1; json_after_value(st)
            else st.status = "not_json"; return end
        elseif ex == "value" then
            if ch == "{" or ch == "[" then
                if #st.stack >= Verify.MAX_JSON_DEPTH then st.status = "too_deep"; return end
                st.stack[#st.stack + 1] = ch
                st.expect = ch == "{" and "obj_key_or_end" or "arr_val_or_end"
                i = i + 1
            elseif ch == '"' then
                st.expect = "string"; i = i + 1
            elseif ch == "t" then
                st.expect = "lit"; st.lit = "true"; st.lit_pos = 2; i = i + 1
            elseif ch == "f" then
                st.expect = "lit"; st.lit = "false"; st.lit_pos = 2; i = i + 1
            elseif ch == "n" then
                st.expect = "lit"; st.lit = "null"; st.lit_pos = 2; i = i + 1
            elseif ch == "-" then
                st.expect = "num"; st.num = "sign"; i = i + 1
            elseif ch == "0" then
                st.expect = "num"; st.num = "zero"; i = i + 1
            elseif ch:match("[1-9]") then
                st.expect = "num"; st.num = "int"; i = i + 1
            else
                st.status = "not_json"; return
            end
        end
    end
end

local function json_stream_finish(st)
    if st.status == "too_deep" then return true end
    if st.status == "not_json" then return false end
    if st.expect == "num" and (st.num == "zero" or st.num == "int" or st.num == "frac" or st.num == "exp") then
        st.num = nil; json_after_value(st)
    end
    return st.expect == "eof" and #st.stack == 0
end

function Verify.txt(path, yield)
    local f = io.open(path, "rb")
    if not f then return bad("找不到下载文件") end
    local lead, started, bytes = "", false, 0
    local jstate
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
        local content = chunk
        if not started then
            if lead == "" then content = chunk:match("^%s*(.*)$") end
            if lead == "" and content ~= "" then
                local c1 = content:sub(1, 1)
                if c1 == "{" or c1 == "[" then jstate = json_stream_new() end
            end
            lead = lead .. content:sub(1, 32 - #lead)
            if #lead >= 16 then
                started = true
                if page_like(lead) then f:close(); return bad("TXT 内容包含网页、错误响应或不支持的编码") end
            end
        end
        if jstate and jstate.status == "active" and content ~= "" then
            json_stream_feed(jstate, content)
            if jstate.status == "too_deep" then
                f:close()
                return bad("TXT 内容包含网页、错误响应或不支持的编码")
            end
        end
        if yield and not yield() then f:close(); return nil, Errors.new("CANCELLED", "已取消") end
    end
    if not started then
        if lead == "" then return bad("下载文件为空") end
        if page_like(lead) then return bad("TXT 内容包含网页、错误响应或不支持的编码") end
    end
    if jstate and json_stream_finish(jstate) then
        return bad("TXT 内容包含网页、错误响应或不支持的编码")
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
