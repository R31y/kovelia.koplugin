-- Catalog service: lists, rankings, details, favorites, website history and comments, cached per
-- account (ARCHITECTURE 5.1). A fresh answer replaces the cached one; when the network fails, the
-- cached answer is returned with meta.stale = true. `max_age` lets a caller accept a recent cached
-- answer without a request. Web details are normalized into chapters and stable volume groups with
-- the persisted grouping state of the work (domain/toc.lua).
local Identity = require("kovelia.domain.identity")
local Meta = require("kovelia.domain.novelia_meta")
local Volume = require("kovelia.domain.volume")
local Toc = require("kovelia.domain.toc")
local Errors = require("kovelia.core.domain.errors")

local Catalog = {}
Catalog.__index = Catalog

-- Seconds a cached answer counts as recent, per cache kind.
Catalog.MAX_AGE = {list = 600, rank = 7200, detail = 1800, folders = 300, favorites = 300, history = 120,
    comments = 600, exists = 3600}

-- opts: source (DataSource), session (Session), account (function -> current AccountDB store),
-- clock, on_web_detail (function(ref, detail) called for every fresh signed-in web detail)
function Catalog.new(opts)
    return setmetatable({totals = {}, source = opts.source, session = opts.session, account = opts.account,
        clock = opts.clock or os.time, on_web_detail = opts.on_web_detail}, Catalog)
end

-- Stable key over an endpoint and its parameters (sorted keys, nested tables flattened).
local function canonical(value)
    if type(value) ~= "table" then return tostring(value) end
    local keys = {}
    for k in pairs(value) do keys[#keys + 1] = tostring(k) end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do
        local v = value[k]
        if v == nil then v = value[tonumber(k)] end
        parts[#parts + 1] = k .. "=" .. canonical(v)
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

function Catalog.cacheKey(endpoint, params)
    return endpoint .. ":" .. canonical(params or {})
end

-- Cache key of the first page of website history, which a confirmed progress write invalidates.
function Catalog.historyFirstPageKey()
    return Catalog.cacheKey("history", {page = 0})
end

-- The active account owns these observations. Only a site detail can settle a list count,
-- including when the author has removed chapters since the list was fetched.
function Catalog:resetTotals()
    self.totals = {}
end

function Catalog:_observeList(page, kind)
    for _, item in ipairs(page.items or {}) do
        if kind == "rank" and item.total == 0 then item.total = nil end
        local n = item.total
        if item.kind == "web" and type(n) == "number" and n > 0 and n % 1 == 0 then
            item.ref = item.ref or Identity.book(item.kind, item.provider_id, item.novel_id)
            local key = item.ref.key
            local counts = self.totals[key] or {}
            -- Each distinct total stays known after a detail clears all outstanding observations.
            if not counts[n] then
                counts[n] = true
                counts.pending = math.max(n, counts.pending or 0)
            end
            self.totals[key] = counts
        end
    end
end

function Catalog:needsRefresh(book)
    local counts = self.totals[book.ref.key]
    return book.toc and counts and counts.pending and #book.toc.chapters < counts.pending
end

-- spec: {endpoint, params, kind, book_key, call = function(done), max_age, cache_only (never the network)}
function Catalog:_fetch(spec, done)
    local store = self.account()
    local key = Catalog.cacheKey(spec.endpoint, spec.params)
    local function deliver(value, meta)
        if spec.kind == "list" or spec.kind == "rank" or spec.kind == "history" or spec.kind == "favorites" then
            self:_observeList(value, spec.kind)
        end
        return done(value, nil, meta)
    end
    if store and (spec.cache_only or spec.max_age and spec.max_age > 0) then
        local cached = store:getCache(key)
        if cached and (spec.cache_only or self.clock() - (cached.fetched_at or 0) <= spec.max_age) then
            return deliver(cached.value, {cached = true, fetched_at = cached.fetched_at})
        end
    end
    if spec.cache_only then return done(nil, Errors.new("NOT_CACHED", "本机没有缓存")) end
    local account = store and store:accountKey()
    self.session:call(spec.call, function(value, err)
        local current = self.account()
        if not current or current:accountKey() ~= account then
            return done(nil, Errors.new("ACCOUNT_CHANGED", "账号已切换，请重新打开"))
        end
        if value == nil then
            if err and (err.code == "NETWORK_OFFLINE" or err.code == "TIMEOUT" or err.code == "SERVER_ERROR"
                or err.code == "RATE_LIMITED" or err.code == "SUSPENDED"
                or spec.endpoint == "web_detail" and err.code ~= "ACCOUNT_CHANGED" and err.code ~= "NOT_CACHED") then
                local cached = current:getCache(key)
                if cached then return deliver(cached.value, {cached = true, stale = true, fetched_at = cached.fetched_at, error = err}) end
            end
            return done(nil, err)
        end
        current:putCache(key, spec.kind, spec.book_key, value, self.clock())
        deliver(value, {fetched_at = self.clock()})
    end)
end

local function list_call(self, port, method, params, opts)
    return function(cb) return self.source[port][method](self.source[port], params, cb, opts and opts.automatic and opts or nil) end
end

function Catalog:webList(params, done, opts)
    self:_fetch({endpoint = "web_list", params = params, kind = "list", max_age = opts and opts.max_age, cache_only = opts and opts.cache_only,
        call = list_call(self, "catalog", "webList", params)}, done)
end

function Catalog:wenkuList(params, done, opts)
    self:_fetch({endpoint = "wenku_list", params = params, kind = "list", max_age = opts and opts.max_age, cache_only = opts and opts.cache_only,
        call = list_call(self, "catalog", "wenkuList", params)}, done)
end

function Catalog:rank(params, done, opts)
    self:_fetch({endpoint = "rank", params = params, kind = "rank", max_age = opts and opts.max_age, cache_only = opts and opts.cache_only,
        call = list_call(self, "catalog", "rank", params)}, done)
end

function Catalog:folders(done, opts)
    if not self.session:isSignedIn() then return done(nil, Errors.new("AUTH_REQUIRED", "请先登录")) end
    self:_fetch({endpoint = "folders", params = {}, kind = "folders", max_age = opts and opts.max_age, cache_only = opts and opts.cache_only,
        call = list_call(self, "favorites", "folders", {})}, done)
end

-- params: {kind = web|wenku, folder_id, page, sort, ...}
function Catalog:favorites(params, done, opts)
    if not self.session:isSignedIn() then return done(nil, Errors.new("AUTH_REQUIRED", "请先登录")) end
    self:_fetch({endpoint = "favorites", params = params, kind = "favorites", max_age = opts and opts.max_age, cache_only = opts and opts.cache_only,
        call = list_call(self, "favorites", "list", params)}, done)
end

function Catalog:history(params, done, opts)
    if not self.session:isSignedIn() then return done(nil, Errors.new("AUTH_REQUIRED", "请先登录")) end
    self:_fetch({endpoint = "history", params = {page = params.page or 0}, kind = "history",
        max_age = opts and opts.max_age, cache_only = opts and opts.cache_only, call = list_call(self, "progress", "history", params)}, done)
end

function Catalog:comments(params, done, opts)
    params = {kind = params.kind, provider_id = params.provider_id, novel_id = params.novel_id,
        page = params.page or 0, root_id = params.root_id, page_size = params.page_size ~= 10 and params.page_size or nil}
    self:_fetch({endpoint = "comments", params = params, kind = "comments", max_age = opts and opts.max_age, cache_only = opts and opts.cache_only,
        call = list_call(self, "comments", "list", params)}, done)
end

local function book_ref(params)
    return Identity.book(params.kind, params.provider_id, params.novel_id)
end

-- Normalizes the catalog with the work's persisted grouping state and stores the new state.
local function same(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return a == b end
    for k, v in pairs(a) do if not same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end

-- The volume state is written only when it changed: reopening a work from its cache writes nothing.
function Catalog:_withToc(ref, detail)
    local store = self.account()
    local state = store and store:getTocState(ref.key)
    local toc = Toc.normalize(detail.toc, state)
    if store and not same(state, toc.state) then store:putTocState(ref.key, toc.state) end
    return toc
end

-- done({detail, toc}, err, meta). opts.max_age accepts a recent cached detail.
function Catalog:webDetail(params, done, opts)
    local ok, ref = pcall(book_ref, {kind = "web", provider_id = params.provider_id, novel_id = params.novel_id})
    if not ok then return done(nil, Errors.new("INVALID_REQUEST", "作品标识无效")) end
    local p = {provider_id = params.provider_id, novel_id = params.novel_id}
    self:_fetch({endpoint = "web_detail", params = p, kind = "detail", book_key = ref.key,
        max_age = opts and opts.max_age, cache_only = opts and opts.cache_only, call = list_call(self, "catalog", "webDetail", p, opts)},
        function(detail, err, meta)
            if not detail then return done(nil, err) end
            local book = {ref = ref, detail = detail, toc = self:_withToc(ref, detail)}
            if not meta.cached then
                local counts = self.totals[ref.key]
                if counts then counts.pending = nil end
            elseif not meta.stale and not (opts and opts.cache_only) and self:needsRefresh(book) then
                return self:freshDetail(ref, done)
            end
            -- A detail requested solely to open a conflict target must not settle that conflict.
            if not meta.cached and not (opts and opts.resolving_conflict) and self.on_web_detail and self.session:isSignedIn() then
                self.on_web_detail(ref, detail)
            end
            done(book, nil, meta)
        end)
end

-- A detail cached before volumes were ordered still has the order of the site.
local function arranged(detail)
    if detail.volumes and detail.volumes[1] and not detail.volumes[1].label then Volume.arrange(detail.volumes, detail.title_jp) end
    return detail
end

function Catalog:wenkuDetail(params, done, opts)
    local ok, ref = pcall(book_ref, {kind = "wenku", novel_id = params.novel_id})
    if not ok then return done(nil, Errors.new("INVALID_REQUEST", "作品标识无效")) end
    local p = {novel_id = params.novel_id}
    self:_fetch({endpoint = "wenku_detail", params = p, kind = "detail", book_key = ref.key,
        max_age = opts and opts.max_age, cache_only = opts and opts.cache_only, call = list_call(self, "catalog", "wenkuDetail", p, opts)},
        function(detail, err, meta)
            if not detail then return done(nil, err) end
            done({ref = ref, detail = arranged(detail)}, nil, meta)
        end)
end

-- Request a site detail by default. Page opens may pass cache_only or max_age.
function Catalog:freshDetail(ref, done, opts)
    local params = {provider_id = ref.provider_id, novel_id = ref.novel_id}
    if ref.kind == "web" then return self:webDetail(params, done, opts) end
    return self:wenkuDetail(params, done, opts)
end

-- Display-only lookups must never save a new grouping state or observe a sync conflict.
function Catalog:cachedDetail(ref)
    local store = self.account()
    if not store then return nil end
    local params = {provider_id = ref.provider_id, novel_id = ref.novel_id}
    local cache = store:getCache(Catalog.cacheKey(ref.kind .. "_detail", params))
    if not cache then return nil end
    local d = ref.kind == "wenku" and arranged(cache.value) or cache.value
    local toc = ref.kind == "web" and Toc.normalize(d.toc, store:getTocState(ref.key)) or nil
    return {ref = ref, detail = d, toc = toc, volumes_count = d.volumes and #d.volumes, favored = d.favored}
end

function Catalog:commentCount(ref)
    local store = self.account()
    local cache = store and store:getCache(Catalog.cacheKey("comments", {kind = ref.kind, provider_id = ref.provider_id,
        novel_id = ref.novel_id, page = 0}))
    return cache and cache.value.total
end

function Catalog:folderName(kind, folder_id)
    local store = self.account()
    local cache = store and store:getCache(Catalog.cacheKey("folders", {}))
    for _, folder in ipairs(cache and cache.value[kind] or {}) do
        if folder.id == folder_id then return folder.title end
    end
end

function Catalog:rankSources() return Meta.ranks end

return Catalog
