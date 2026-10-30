local Codec = require("novelia.infra.codec")
local Http = require("novelia.infra.http")
local Identity = require("novelia.domain.identity")
local Page = require("novelia.domain.page")
local Models = require("novelia.adapters.novelia.models")
local Language = require("novelia.domain.language")
local Client = {}; Client.__index = Client
Client.providers = "kakuyomu,syosetu,novelup,hameln,pixiv,alphapolis"

function Client.new(opts)
    opts = opts or {}
    return setmetatable({http=opts.http or Http.new(opts),token=opts.token},Client)
end

function Client:_json(path, params)
    if params then path=path.."?"..Identity.query(params) end
    local response,e = self.http:request{path="/api/"..path,token=self.token}
    if not response then return nil,e end
    local ok,value = pcall(Codec.decode,response.body or "")
    if not ok then return nil,{code="INVALID_JSON",message="网站返回的数据无法解析",retryable=false} end
    return value
end

local function webParams(opts)
    opts = opts or {}
    return {{"page",opts.page or 0},{"pageSize",opts.page_size or 20},{"query",opts.query or ""},
        {"provider",opts.providers or Client.providers},{"type",opts.type or 0},{"level",opts.level or 1},{"translate",opts.translate or 0},
        {"sort",opts.sort or (opts.query and opts.query ~= "" and 2 or 1)}}
end

function Client:listWeb(opts)
    opts = opts or {}
    local value,e = self:_json("novel",webParams(opts))
    if not value then return nil,e end
    return Page.from(value,opts.page or 0,Models.web)
end

function Client:listWenku(opts)
    opts = opts or {}
    local value,e = self:_json("wenku",{{"page",opts.page or 0},{"pageSize",opts.page_size or 24},
        {"query",opts.query or ""},{"level",opts.level or 0}})
    if not value then return nil,e end
    return Page.from(value,opts.page or 0,Models.wenku)
end

function Client:getWebDetail(ref)
    local value,e = self:_json("novel/"..Identity.segment(ref.provider_id).."/"..Identity.segment(ref.novel_id))
    if not value then return nil,e end
    local ok,book = pcall(Models.web,value,ref)
    if not ok or not book.entries then return nil,{code="INVALID_RESPONSE",message="网络小说目录格式有误"} end
    return book
end

function Client:getWenkuDetail(ref)
    local value,e = self:_json("wenku/"..Identity.segment(ref.novel_id))
    if not value then return nil,e end
    local ok,book = pcall(Models.wenku,value,ref)
    if not ok or not book.entries then return nil,{code="INVALID_RESPONSE",message="文库文件目录格式有误"} end
    return book
end

function Client:getWebChapter(ref, chapter_id)
    if not Identity.validId(chapter_id) then return nil,{code="INVALID_CHAPTER",message="目录标题不能作为章节读取"} end
    return self:_json("novel/"..Identity.segment(ref.provider_id).."/"..Identity.segment(ref.novel_id)
        .."/chapter/"..Identity.segment(chapter_id))
end

-- Forum pages are one-based and return a total item count, unlike novel lists.
function Client:listComments(ref,opts)
    opts=opts or {}
    local subject=ref.kind=="web" and ("web-"..ref.provider_id.."-"..ref.novel_id) or ("wenku-"..ref.novel_id)
    local path="/api/v1/external/comment/novel/"..Identity.segment(subject)
    if opts.root_id then
        if type(opts.root_id)~="number" or opts.root_id<1 or opts.root_id~=math.floor(opts.root_id) then
            return nil,{code="INVALID_COMMENT",message="评论编号无效"}
        end
        path=path.."/"..string.format("%.0f",opts.root_id).."/reply"
    end
    local page=opts.page or 1
    local page_size=opts.page_size or 3
    path=path.."?"..Identity.query{{"page",page},{"page_size",page_size}}
    local response,e=self.http:request{path=path,forum=true,token=self.token}
    if not response then return nil,e end
    local ok,value=pcall(Codec.decode,response.body or "")
    if not ok or type(value)~="table" or type(value.items)~="table" or type(value.total)~="number" or value.total<0 then
        return nil,{code="INVALID_RESPONSE",message="评论列表格式有误"}
    end
    for _,item in ipairs(value.items) do
        if type(item)~="table" or type(item.id)~="number" or type(item.content)~="string" then
            return nil,{code="INVALID_RESPONSE",message="评论内容格式有误"}
        end
        if item.status~=0 then item.content=item.status==1 and "该评论已隐藏" or "该评论已删除"
        elseif item.authorBlocked then item.content="[屏蔽]" end
        -- Replies use their own paged request; do not cache unfiltered nested bodies.
        item.replies=nil
    end
    return {items=value.items,total=value.total,page_index=page,page_count=math.ceil(value.total/page_size),
        has_more=page*page_size<value.total}
end

function Client:listFavoriteFolders()
    local value,e = self:_json("user/favored")
    if not value then return nil,e end
    return Models.folders(value)
end

function Client:listWebFavorites(folder_id, opts)
    opts = opts or {}
    local params = webParams(opts)
    params[#params][2] = "update"
    local value,e = self:_json("user/favored-web/"..Identity.segment(folder_id),params)
    if not value then return nil,e end
    return Page.from(value,opts.page or 0,Models.web)
end

function Client:listWenkuFavorites(folder_id, opts)
    opts = opts or {}
    local value,e = self:_json("user/favored-wenku/"..Identity.segment(folder_id),
        {{"page",opts.page or 0},{"pageSize",opts.page_size or 12},{"sort","update"}})
    if not value then return nil,e end
    return Page.from(value,opts.page or 0,Models.wenku)
end

function Client:listWebHistory(opts)
    opts = opts or {}
    local value,e = self:_json("user/read-history",{{"page",opts.page or 0},{"pageSize",opts.page_size or 12}})
    if not value then return nil,e end
    return Page.from(value,opts.page or 0,Models.web)
end

function Client:getHistoryPaused()
    local value,e = self:_json("user/read-history/paused")
    if value == nil then return nil,e end
    if type(value) ~= "boolean" then return nil,{code="INVALID_RESPONSE",message="网站历史暂停状态无效"} end
    return value
end

function Client:resolveWenkuDownload(ref, volume_id, profile)
    profile = Language.profile(profile)
    if not Identity.validId(volume_id) then return nil,{code="INVALID_VOLUME",message="缺少实际文件卷标识"} end
    if profile.mode == "jp" then return nil,{code="UNSUPPORTED_MODE",message="文库下载请选择中文或双语模式"} end
    local selected = {}
    for _, name in ipairs(profile.translations) do if name ~= "baidu" then selected[#selected+1]=name end end
    if #selected == 0 then return nil,{code="UNSUPPORTED_MODE",message="文库下载至少需要一个支持的译源"} end
    local filename = profile.mode..".Y"..table.concat(selected,"-").."."..volume_id
    local params = {{"mode",profile.mode},{"translationsMode","priority"},{"filename",filename}}
    for _, name in ipairs(selected) do params[#params+1]={"translations",name} end
    return {path="/api/wenku/"..Identity.segment(ref.novel_id).."/file/"..Identity.segment(volume_id)
        .."?"..Identity.query(params),filename=filename}
end

return Client
