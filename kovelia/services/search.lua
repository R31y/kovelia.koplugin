-- Search: unified keyword search over web novels and wenku with a per-account history
-- (AccountDB.search_history). Results come from the catalog and share its cache.
local Errors = require("kovelia.core.domain.errors")

local Search = {}
Search.__index = Search

Search.HISTORY_SIZE = 20

-- opts: catalog, account (function -> AccountDB store)
function Search.new(opts)
    return setmetatable({catalog = opts.catalog, account = opts.account}, Search)
end

-- kind: web | wenku; params: page and list filters. done(page, err, meta)
function Search:search(kind, query, params, done, opts)
    query = type(query) == "string" and query:match("^%s*(.-)%s*$") or ""
    if query == "" then return done(nil, Errors.new("INVALID_REQUEST", "请输入搜索内容")) end
    local p = {}
    for k, v in pairs(params or {}) do p[k] = v end
    p.query = query
    local store = self.account()
    if store and not (opts and (opts.probe or opts.unrecorded)) and (p.page or 0) == 0 then
        store:addSearchHistory(kind, query, Search.HISTORY_SIZE)
    end
    if kind == "wenku" then return self.catalog:wenkuList(p, done, opts) end
    return self.catalog:webList(p, done, opts)
end

function Search:history(kind)
    local store = self.account()
    return store and store:getSearchHistory(kind, Search.HISTORY_SIZE) or {}
end

function Search:removeHistory(kind, query)
    local store = self.account()
    if not store then return nil, Errors.new("ACCOUNT_CHANGED", "账号已切换") end
    return store:deleteSearchHistory(kind, query)
end

function Search:clearHistory(kind)
    local store = self.account()
    if not store then return nil, Errors.new("ACCOUNT_CHANGED", "账号已切换") end
    return store:clearSearchHistory(kind)
end

return Search
