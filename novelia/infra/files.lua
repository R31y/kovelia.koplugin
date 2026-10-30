local Hash = require("novelia.infra.sha256")
local Epub = require("novelia.infra.epub")
local Files = {}
local function failure(message)
    return nil,{code="INVALID_FILE",message=message,retryable=false}
end
function Files.size(path)
    local f=io.open(path,"rb"); if not f then return nil end
    local size=f:seek("end"); f:close(); return size
end
function Files.safeMember(path)
    return type(path)=="string" and #path>0 and #path<4096 and not path:find("[%z\\]")
        and not path:match("^/") and not path:match("^%a:") and not ("/"..path.."/"):find("/../",1,true)
        and not ("/"..path.."/"):find("/./",1,true)
end

-- Stream every archive member through libarchive's CRC verification. Never extract.
function Files.validateEpub(path)
    local loaded,ffi=pcall(require,"ffi")
    if not loaded or not pcall(require,"ffi/libarchive_h") then
        return nil,{code="ARCHIVE_UNAVAILABLE",message="当前 KOReader 缺少文件校验库"}
    end
    local lib=ffi.loadlib("archive","13")
    local archive=lib.archive_read_new()
    local entry=lib.archive_entry_new()
    if archive==nil or entry==nil then return failure("无法初始化 EPUB 校验") end
    local function close()
        lib.archive_read_close(archive); lib.archive_free(archive); lib.archive_entry_free(entry)
    end
    lib.archive_read_support_format_all(archive)
    lib.archive_read_support_filter_all(archive)
    if lib.archive_read_open_filename(archive,path,65536)~=0 then close(); return failure("EPUB 压缩结构损坏") end
    local seen,texts,total,count={}, {},0,0
    local buffer=ffi.new("char[65536]")
    while true do
        local status=lib.archive_read_next_header2(archive,entry)
        if status==1 then break end
        if status~=0 then close(); return failure("EPUB 目录或校验码损坏") end
        local name_ptr=lib.archive_entry_pathname(entry)
        local name=name_ptr~=nil and ffi.string(name_ptr)
        local kind=lib.archive_entry_filetype(entry)
        local size=tonumber(lib.archive_entry_size(entry))
        count=count+1
        if not Files.safeMember(name) or seen[name] or count>20000 or size<0 or size>128*1024*1024
            or kind~=32768 and kind~=16384 then close(); return failure("EPUB 包含无效路径或异常文件") end
        seen[name]=true
        local collect=name=="mimetype" or name=="META-INF/container.xml" or name:lower():match("%.opf$")
        if collect and size>2*1024*1024 then close(); return failure("EPUB 元数据过大") end
        local chunks,read={},0
        while true do
            local n=tonumber(lib.archive_read_data(archive,buffer,65536))
            if n==0 then break end
            if n<0 then close(); return failure("EPUB 内容不完整或 CRC 校验失败") end
            read=read+n; total=total+n
            if total>512*1024*1024 then close(); return failure("EPUB 解压体积超过限制") end
            if collect then chunks[#chunks+1]=ffi.string(buffer,n) end
        end
        if read~=size and kind==32768 then close(); return failure("EPUB 文件长度不符") end
        if collect then texts[name]=table.concat(chunks) end
    end
    close()
    if texts.mimetype~="application/epub+zip" then return failure("下载的 ZIP 不是 EPUB") end
    local container=texts["META-INF/container.xml"] or ""
    local opf=container:match('full%-path%s*=%s*"([^"]+)"') or container:match("full%-path%s*=%s*'([^']+)'")
    if not opf or not texts[opf] or not texts[opf]:find("<[%w_:]*package[%s>]")
        or not texts[opf]:find("<[%w_:]*spine[%s>]") then return failure("EPUB 缺少可读的书籍目录") end
    return {format="epub",members=count,uncompressed_bytes=total}
end

function Files.validate(path,filename,headers)
    local f=io.open(path,"rb"); if not f then return failure("找不到下载文件") end
    local head=f:read(4096) or ""
    local size=f:seek("end"); f:close()
    if size==0 then return failure("下载文件为空") end
    local mime=(headers and headers["content-type"] or ""):lower()
    if mime:find("text/html",1,true) or mime:find("application/json",1,true) then
        return failure("服务器返回了页面或错误数据，未保存为书籍")
    end
    local integrity,e
    if head:sub(1,4)=="PK\3\4" then integrity,e=Files.validateEpub(path)
    elseif filename and filename:lower():match("%.txt$") then
        local content=head:gsub("^\239\187\191",""):lower():match("^%s*(.*)")
        if content:match("^<!doctype") or content:match("^<html") or content:match("^<%?xml")
            or content:match('^%{%s*"') or head:find("[%z\1-\8\11\12\14-\31]") then
            return failure("TXT 内容包含网页、错误响应或不支持的编码")
        end
        integrity={format="txt"}
    else return failure("文件签名与 EPUB/TXT 格式不符") end
    if not integrity then return nil,e end
    integrity.bytes=size
    integrity.sha256=Hash.file(path)
    return integrity
end

function Files.commit(staging,final,sha256,existing_sha256)
    if Epub.exists(final) then
        if (existing_sha256 or Hash.file(final))~=sha256 then return nil,{code="CACHE_CORRUPT",message="已有文件校验失败，未覆盖标注文件"} end
        os.remove(staging); return true
    end
    local ok,e=Epub.mkdir(final:match("^(.*)/[^/]+$"))
    if not ok then return nil,e end
    if not os.rename(staging,final) then return nil,{code="DISK_FULL",message="无法提交完整下载文件"} end
    return true
end
return Files
