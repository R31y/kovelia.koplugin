-- Wenku volume verification after download (ARCHITECTURE 8, 3.6): the file was hashed while it
-- streamed in; this is the one read-back pass. EPUB: libarchive walks every member and checks its CRC
-- without extracting (member count, per-member and total expanded size checked while reading, safe
-- paths, regular files only, mimetype, container and OPF elements with the OPF namespace and a spine);
-- metadata kept in memory is bounded in total. TXT keeps its type; the whole file must be text (no web
-- page, error payload or binary data). Both yield every 256 KiB read.
local Errors = require("kovelia.core.domain.errors")

local Verify = {}

Verify.MAX_FILE_BYTES = 256 * 1024 * 1024
Verify.MAX_EXPANDED_BYTES = 512 * 1024 * 1024
Verify.MAX_MEMBER_BYTES = 128 * 1024 * 1024
Verify.MAX_MEMBERS = 20000
Verify.MAX_METADATA_BYTES = 2 * 1024 * 1024
Verify.MAX_METADATA_TOTAL = 4 * 1024 * 1024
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
    local seen, texts, total, count, meta_total, since_yield = {}, {}, 0, 0, 0, 0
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
        seen[name] = true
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
    if not opf or not texts[opf] or not Verify.packageWithSpine(texts[opf]) then
        return bad("EPUB 缺少可读的书籍目录")
    end
    return {format = "epub", members = count, expanded_bytes = total}
end

-- Markup only: comments, CDATA and processing instructions removed, so text that merely mentions an
-- element does not count as one.
local function markup(xml)
    return (xml:gsub("<!%-%-.-%-%->", ""):gsub("<!%[CDATA%[.-%]%]>", ""):gsub("<%?.-%?>", ""))
end

-- The OPF path of the first <rootfile> element of container.xml.
function Verify.rootfile(xml)
    if type(xml) ~= "string" then return nil end
    local tag = markup(xml):match("<[%w_]*:?rootfile%s[^>]*>")
    if not tag then return nil end
    local path = tag:match('%sfull%-path%s*=%s*"([^"]+)"') or tag:match("%sfull%-path%s*=%s*'([^']+)'")
    return path and Verify.safeMember(path) and path or nil
end

-- A <package> element in the OPF namespace that contains a <spine> element.
function Verify.packageWithSpine(xml)
    local m = markup(xml)
    local prefix, attrs = m:match("<([%w_]*:?)package(%s[^>]*)>")
    if not attrs then return false end
    local ns = prefix ~= "" and ("xmlns:" .. prefix:sub(1, -2)) or "xmlns"
    local uri = attrs:match("%s" .. ns:gsub("%p", "%%%0") .. '%s*=%s*"([^"]+)"')
        or attrs:match("%s" .. ns:gsub("%p", "%%%0") .. "%s*=%s*'([^']+)'")
    if uri ~= "http://www.idpf.org/2007/opf" then return false end
    return m:find("<" .. prefix:gsub("%p", "%%%0") .. "spine[%s/>]") ~= nil
end

-- The whole file is read: control bytes anywhere mean binary data, not text.
function Verify.txt(path, head, yield)
    local content = head:gsub("^\239\187\191", ""):lower():match("^%s*(.*)")
    if content:match("^<!doctype") or content:match("^<html") or content:match("^<%?xml") or content:match('^{%s*"') then
        return bad("TXT 内容包含网页、错误响应或不支持的编码")
    end
    local f = io.open(path, "rb")
    if not f then return bad("找不到下载文件") end
    while true do
        local chunk = f:read(Verify.YIELD_BYTES)
        if not chunk then break end
        if chunk:find("[%z\1-\8\11\12\14-\31]") then
            f:close()
            return bad("TXT 内容包含网页、错误响应或不支持的编码")
        end
        if yield and not yield() then f:close(); return nil, Errors.new("CANCELLED", "已取消") end
    end
    f:close()
    return {format = "txt"}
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
        result, e = Verify.txt(path, head, yield)
    else
        return bad("文件签名与 EPUB/TXT 格式不符")
    end
    if not result then return nil, e end
    result.bytes = size
    return result
end

return Verify
