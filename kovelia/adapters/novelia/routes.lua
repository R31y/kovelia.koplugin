-- Every Novelia endpoint (docs/endpoints.md 0.7) as a pure request builder. A route returns the
-- request {origin, method, path, body, headers, anonymous, accept}, how to decode the response
-- (`decode`: json | text | none | exist) and which model maps it. Page indexes are zero-based for
-- callers; syosetu rank and forum pages are one-based upstream and converted here. Requests that the
-- server would answer with an empty page (no providers, a rank source without rankings) are answered
-- locally with `empty_page`.
local Identity = require("kovelia.domain.identity")
local Errors = require("kovelia.core.domain.errors")

local Routes = {}

Routes.PROVIDERS = {"kakuyomu", "syosetu", "novelup", "hameln", "pixiv", "alphapolis"}
Routes.RANK_PROVIDERS = {syosetu = true, kakuyomu = true}
Routes.FAVORITE_SORTS = {update = true, create = true}
Routes.WEB_PAGE_SIZE, Routes.WENKU_PAGE_SIZE, Routes.HISTORY_PAGE_SIZE = 20, 24, 30
Routes.FOLDER_TITLE_MAX = 20

local API, AUTH, FORUM = "api", "auth", "forum"
local TEXT_PLAIN = {["Content-Type"] = "text/plain; charset=utf-8"}
local JSON_BODY = {["Content-Type"] = "application/json"}

local function invalid(message)
    return nil, Errors.new("INVALID_REQUEST", message)
end

local function seg(value) return Identity.segment(value) end

local function nonneg_int(value, default)
    local n = tonumber(value)
    if n == nil then return default end
    if n < 0 or n ~= math.floor(n) then return nil end
    return n
end

local function page_args(p, default_size)
    local page = nonneg_int(p.page, 0)
    local size = nonneg_int(p.page_size, default_size)
    if not page then return invalid("页码无效") end
    if not size or size < 1 or size > 100 then return invalid("每页数量应在 1～100") end
    return page, size
end

local function provider_list(value)
    if value == nil then return table.concat(Routes.PROVIDERS, ",") end
    if type(value) == "table" then value = table.concat(value, ",") end
    if type(value) ~= "string" then return nil end
    return value
end

-- syosetu ids are lowercase upstream; anything else is rejected with 400 "成为小说家id应当小写".
local function web_ids(p)
    if not Identity.validId(p.provider_id) or not Identity.validId(p.novel_id) then return invalid("缺少作品标识") end
    local novel_id = p.provider_id == "syosetu" and p.novel_id:lower() or p.novel_id
    return p.provider_id, novel_id
end

local function wenku_id(p)
    if not Identity.validId(p.novel_id) then return invalid("缺少文库作品标识") end
    return p.novel_id
end

local function get(path, params, extra)
    local r = {origin = API, method = "GET", path = path .. (params and ("?" .. Identity.query(params)) or "")}
    for k, v in pairs(extra or {}) do r[k] = v end
    return r
end

-- Search terms and filters shared by the novel list and the web favorites list.
local function web_filters(p, page, size, sort)
    local providers = provider_list(p.providers)
    if not providers then return invalid("来源无效") end
    return {{"page", page}, {"pageSize", size}, {"provider", providers}, {"type", nonneg_int(p.type, 0)},
        {"level", nonneg_int(p.level, 1)}, {"translate", nonneg_int(p.translate, 0)}, {"sort", sort},
        {"query", (type(p.query) == "string" and p.query:match("%S")) and p.query or nil}}, providers
end

local R = {}

-- Without a query the site sorts by update time (0); with one, by relevance (2).
function R.web_list(p)
    local page, size = page_args(p, Routes.WEB_PAGE_SIZE); if not page then return nil, size end
    local has_query = type(p.query) == "string" and p.query:match("%S") ~= nil
    local params, providers = web_filters(p, page, size, nonneg_int(p.sort, has_query and 2 or 0))
    if not params then return nil, providers end
    if providers == "" then return {empty_page = true, page_index = page} end
    return get("/api/novel", params, {decode = "json", map = "web_page", page_index = page})
end

-- Rank options are the site's Chinese labels, passed through. Pages: zero-based for callers.
function R.web_rank(p)
    local page = nonneg_int(p.page, 0); if not page then return invalid("页码无效") end
    local provider = p.provider_id
    if type(provider) ~= "string" then return invalid("缺少排行来源") end
    if not Routes.RANK_PROVIDERS[provider] or (provider == "kakuyomu" and page > 0) then
        return {empty_page = true, page_index = page}
    end
    local params = {}
    for _, key in ipairs({"type", "genre", "range", "status"}) do
        if p[key] ~= nil then params[#params + 1] = {key, tostring(p[key])} end
    end
    if provider == "syosetu" then params[#params + 1] = {"page", page + 1} end
    return get("/api/novel/rank/" .. seg(provider), params,
        {anonymous = true, decode = "json", map = "web_page", page_index = page, rank = true})
end

function R.web_detail(p)
    local provider, novel = web_ids(p); if not provider then return nil, novel end
    return get("/api/novel/" .. seg(provider) .. "/" .. seg(novel), nil,
        {decode = "json", map = "web_detail", provider_id = provider, novel_id = novel})
end

-- The same record without an account: not counted as a visit.
function R.web_points(p)
    local provider, novel = web_ids(p); if not provider then return nil, novel end
    return get("/api/novel/" .. seg(provider) .. "/" .. seg(novel), nil, {anonymous = true, decode = "json", map = "web_points"})
end

function R.web_chapter(p)
    local provider, novel = web_ids(p); if not provider then return nil, novel end
    if not Identity.validId(p.chapter_id) then return invalid("目录标题不能作为章节读取") end
    return get("/api/novel/" .. seg(provider) .. "/" .. seg(novel) .. "/chapter/" .. seg(p.chapter_id), nil,
        {anonymous = true, decode = "json", map = "web_chapter"})
end

function R.web_exist(p)
    local provider, novel = web_ids(p); if not provider then return nil, novel end
    return get("/api/novel/" .. seg(provider) .. "/" .. seg(novel) .. "/exist", nil,
        {anonymous = true, decode = "exist", accept = {204}})
end

-- profile: an effective language profile (domain/language.lua).
local function file_selection(profile, wenku)
    if type(profile) ~= "table" or type(profile.protocol_mode) ~= "string" then return invalid("缺少语言设置") end
    local mode = profile.protocol_mode
    local translators = {}
    for _, name in ipairs(profile.translators or {}) do
        if not (wenku and name == "baidu") then translators[#translators + 1] = name end
    end
    if wenku and mode == "jp" then return invalid("文库不提供日文原文下载") end
    if wenku and #translators == 0 then return invalid("文库下载至少需要一个支持的译源") end
    local initials = {}
    for i, name in ipairs(translators) do initials[i] = name:sub(1, 1) end
    return mode, translators, "Y" .. table.concat(initials)
end

local function file_params(mode, translators, filename, extra)
    local params = {{"mode", mode}, {"translationsMode", "priority"}}
    for _, name in ipairs(translators) do params[#params + 1] = {"translations", name} end
    for _, pair in ipairs(extra or {}) do params[#params + 1] = pair end
    params[#params + 1] = {"filename", filename}
    return params
end

-- Filenames follow the site: mode.Y<initials>.<title>.<type> for web novels.
function R.web_file(p)
    local provider, novel = web_ids(p); if not provider then return nil, novel end
    local mode, translators, tag = file_selection(p.profile, false); if not mode then return nil, translators end
    local file_type = p.type == "txt" and "txt" or "epub"
    local title = tostring(p.title or novel):gsub('[/|\\:*?"<>]', "")
    local parts = {mode}
    if mode ~= "jp" then parts[#parts + 1] = tag end
    parts[#parts + 1] = title
    parts[#parts + 1] = file_type
    local filename = table.concat(parts, ".")
    return get("/api/novel/" .. seg(provider) .. "/" .. seg(novel) .. "/file",
        file_params(mode, translators, filename, {{"type", file_type}}), {filename = filename, download = true})
end

function R.wenku_list(p)
    local page, size = page_args(p, Routes.WENKU_PAGE_SIZE); if not page then return nil, size end
    return get("/api/wenku", {{"page", page}, {"pageSize", size}, {"level", nonneg_int(p.level, 0)},
        {"query", (type(p.query) == "string" and p.query:match("%S")) and p.query or nil}},
        {decode = "json", map = "wenku_page", page_index = page})
end

function R.wenku_detail(p)
    local id, e = wenku_id(p); if not id then return nil, e end
    return get("/api/wenku/" .. seg(id), nil, {decode = "json", map = "wenku_detail", novel_id = id})
end

function R.wenku_exist(p)
    local id, e = wenku_id(p); if not id then return nil, e end
    return get("/api/wenku/" .. seg(id) .. "/exist", nil, {anonymous = true, decode = "exist", accept = {204}})
end

-- Filenames follow the site: mode.Y<initials>.<volumeId>.
function R.wenku_file(p)
    local id, e = wenku_id(p); if not id then return nil, e end
    local volume = p.volume_id
    if not Identity.validId(volume) or not (volume:match("%.epub$") or volume:match("%.txt$"))
        or volume:find('[<>:"/\\|?*%c]') then
        return invalid("卷文件名无效")
    end
    local mode, translators, tag = file_selection(p.profile, true); if not mode then return nil, translators end
    local filename = mode .. "." .. tag .. "." .. volume
    return get("/api/wenku/" .. seg(id) .. "/file/" .. seg(volume), file_params(mode, translators, filename),
        {filename = filename, download = true})
end

function R.favored_folders()
    return get("/api/user/favored", nil, {decode = "json", map = "folders"})
end

local function folder_kind(p)
    if p.kind ~= "web" and p.kind ~= "wenku" then return invalid("收藏夹类型无效") end
    return "/api/user/favored-" .. p.kind
end

local function folder_title(p)
    if type(p.title) ~= "string" or not p.title:match("%S") then return invalid("请输入收藏夹名称") end
    local n = 0
    for _ in p.title:gmatch("[%z\1-\127\194-\244][\128-\191]*") do n = n + 1 end
    if n > Routes.FOLDER_TITLE_MAX then return invalid("收藏夹标题至多为20个字符") end
    return p.title
end

function R.folder_create(p)
    local base, e = folder_kind(p); if not base then return nil, e end
    local title, te = folder_title(p); if not title then return nil, te end
    return {origin = API, method = "POST", path = base, headers = JSON_BODY, json_body = {title = title}, decode = "text", write = true}
end

function R.folder_rename(p)
    local base, e = folder_kind(p); if not base then return nil, e end
    if not Identity.validId(p.folder_id) then return invalid("缺少收藏夹标识") end
    local title, te = folder_title(p); if not title then return nil, te end
    return {origin = API, method = "PUT", path = base .. "/" .. seg(p.folder_id), headers = JSON_BODY,
        json_body = {title = title}, decode = "none", write = true}
end

function R.folder_delete(p)
    local base, e = folder_kind(p); if not base then return nil, e end
    if not Identity.validId(p.folder_id) then return invalid("缺少收藏夹标识") end
    if p.folder_id == "default" then return invalid("不可以删除默认收藏夹") end
    return {origin = API, method = "DELETE", path = base .. "/" .. seg(p.folder_id), decode = "none", write = true}
end

-- `sort` is required upstream (update | create); folder "all" lists every favorite.
function R.favored_web_list(p)
    if not Identity.validId(p.folder_id) then return invalid("缺少收藏夹标识") end
    local page, size = page_args(p, Routes.WEB_PAGE_SIZE); if not page then return nil, size end
    local sort = p.sort or "update"
    if not Routes.FAVORITE_SORTS[sort] then return invalid("排序方式无效") end
    local params, providers = web_filters(p, page, size, sort)
    if not params then return nil, providers end
    if providers == "" then return {empty_page = true, page_index = page} end
    return get("/api/user/favored-web/" .. seg(p.folder_id), params,
        {decode = "json", map = "web_page", page_index = page})
end

function R.favored_wenku_list(p)
    if not Identity.validId(p.folder_id) then return invalid("缺少收藏夹标识") end
    local page, size = page_args(p, Routes.WENKU_PAGE_SIZE); if not page then return nil, size end
    local sort = p.sort or "update"
    if not Routes.FAVORITE_SORTS[sort] then return invalid("排序方式无效") end
    return get("/api/user/favored-wenku/" .. seg(p.folder_id), {{"page", page}, {"pageSize", size}, {"sort", sort}},
        {decode = "json", map = "wenku_page", page_index = page})
end

-- PUT moves the work into the folder (one folder per work); DELETE ignores the folder in the path.
local function favorite_path(p)
    if not Identity.validId(p.folder_id) then return invalid("缺少收藏夹标识") end
    if p.kind == "web" then
        local provider, novel = web_ids(p); if not provider then return nil, novel end
        return "/api/user/favored-web/" .. seg(p.folder_id) .. "/" .. seg(provider) .. "/" .. seg(novel)
    elseif p.kind == "wenku" then
        local id, e = wenku_id(p); if not id then return nil, e end
        return "/api/user/favored-wenku/" .. seg(p.folder_id) .. "/" .. seg(id)
    end
    return invalid("作品类型无效")
end

function R.favorite_put(p)
    local path, e = favorite_path(p); if not path then return nil, e end
    return {origin = API, method = "PUT", path = path, decode = "none", write = true}
end

function R.favorite_delete(p)
    local path, e = favorite_path{kind = p.kind, provider_id = p.provider_id, novel_id = p.novel_id,
        folder_id = Identity.validId(p.folder_id) and p.folder_id or "all"}
    if not path then return nil, e end
    return {origin = API, method = "DELETE", path = path, decode = "none", write = true}
end

function R.history_list(p)
    local page, size = page_args(p, Routes.HISTORY_PAGE_SIZE); if not page then return nil, size end
    return get("/api/user/read-history", {{"page", page}, {"pageSize", size}},
        {decode = "json", map = "web_page", page_index = page})
end

function R.history_clear()
    return {origin = API, method = "DELETE", path = "/api/user/read-history", decode = "none", write = true}
end

function R.paused_get()
    return get("/api/user/read-history/paused", nil, {decode = "json", map = "paused"})
end

function R.paused_set(p)
    return {origin = API, method = p.paused and "PUT" or "DELETE", path = "/api/user/read-history/paused",
        decode = "none", write = true}
end

-- The body is the raw chapterId sent as text/plain, as the site does; not JSON.
function R.history_put(p)
    local provider, novel = web_ids(p); if not provider then return nil, novel end
    if not Identity.validId(p.chapter_id) then return invalid("缺少章节标识") end
    return {origin = API, method = "PUT", path = "/api/user/read-history/" .. seg(provider) .. "/" .. seg(novel),
        headers = TEXT_PLAIN, body = p.chapter_id, decode = "none", write = true}
end

function R.history_delete(p)
    local provider, novel = web_ids(p); if not provider then return nil, novel end
    return {origin = API, method = "DELETE", path = "/api/user/read-history/" .. seg(provider) .. "/" .. seg(novel),
        decode = "none", write = true}
end

-- Credentials travel only in this request body; the response is the token as plain text.
function R.auth_login(p)
    if type(p.username) ~= "string" or p.username == "" or type(p.password) ~= "string" or p.password == "" then
        return nil, Errors.new("CREDENTIALS_REQUIRED", "请输入用户名和密码")
    end
    return {origin = AUTH, method = "POST", path = "/api/v1/auth/login", headers = JSON_BODY,
        json_body = {username = p.username, password = p.password, app = "n"}, decode = "text", map = "token"}
end

function R.auth_refresh()
    return {origin = AUTH, method = "POST", path = "/api/v1/auth/refresh?app=n", body = "", decode = "text", map = "token"}
end

-- Comment subjects are per work: web-<provider>-<novel> or wenku-<novel>.
function R.comments(p)
    local subject
    if p.kind == "web" then
        local provider, novel = web_ids(p); if not provider then return nil, novel end
        subject = "web-" .. provider .. "-" .. novel
    elseif p.kind == "wenku" then
        local id, e = wenku_id(p); if not id then return nil, e end
        subject = "wenku-" .. id
    else
        return invalid("作品类型无效")
    end
    local page, size = page_args(p, 10); if not page then return nil, size end
    local path = "/api/v1/external/comment/novel/" .. seg(subject)
    if p.root_id ~= nil then
        local root = nonneg_int(p.root_id)
        if not root or root < 1 then return invalid("评论编号无效") end
        path = path .. "/" .. string.format("%d", root) .. "/reply"
    end
    return {origin = FORUM, method = "GET", path = path .. "?" .. Identity.query{{"page", page + 1}, {"page_size", size}},
        decode = "json", map = "comments", page_index = page, page_size = size}
end

Routes.builders = R

function Routes.build(endpoint, params)
    local builder = R[endpoint]
    if not builder then return nil, Errors.new("INVALID_REQUEST", "未知接口：" .. tostring(endpoint)) end
    return builder(type(params) == "table" and params or {})
end

return Routes
