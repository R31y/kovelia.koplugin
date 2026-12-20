-- Discovery and search share list filters and the two catalog presentations.
local Meta = require("kovelia.domain.novelia_meta")
local Discover = {}

local function copy(t)
    local out = {}
    for k, v in pairs(t) do out[k] = v end
    return out
end

local function restricted(kind, level)
    if kind == "web" then return level ~= Meta.filters.web.guest_level end
    return level > Meta.filters.wenku.guest_max_level
end

local names = {providers = "来源", type = "类型", level = "分级", translate = "译文", sort = "排序"}
function Discover.filters(screens, kind, saved, search, change)
    local def = Meta.filters[kind]
    local defaults = copy(def.defaults)
    if search and kind == "web" then defaults.sort = def.search_sort end
    local params = copy(defaults)
    for k, v in pairs(saved or {}) do params[k] = v end
    local function guest(level) return not screens.app.session:isSignedIn() and restricted(kind, level) end
    if guest(params.level) then params.level = defaults.level end
    local filters = {}
    for _, key in ipairs(kind == "web" and {"providers", "type", "level", "translate", "sort"} or {"level"}) do
        local choices, current, label, changed = {}, params[key]
        if key == "providers" then
            local id = #current == 1 and current[1]
            label = id and Meta.sources[id].label or ("来源 " .. (#current == #def.providers and "全部" or #current))
            current, changed = id or "all", #current ~= #def.providers
            choices[1] = {value = "all", text = "全部"}
            for _, provider in ipairs(def.providers) do
                choices[#choices+1] = {value = provider, text = Meta.sources[provider].label}
            end
        else
            label, changed = def[key][current], current ~= defaults[key]
            if label == "全部" then label = names[key] .. " " .. label end
            for n = 0, #def[key] do choices[#choices+1] = {value = n, text = def[key][n]} end
        end
        filters[#filters+1] = {key = key, text = label, non_default = changed, callback = function()
            screens:choose(names[key], choices, current, function(value)
                if key == "level" and guest(value) then return screens:notify(def.guest_note) end
                local updated = copy(params)
                if key == "providers" then value = value == "all" and def.providers or {value} end
                updated[key] = value
                change(updated)
            end)
        end}
    end
    return filters, params
end

local function ranks(screens, state)
    local sources = screens.app.catalog:rankSources()
    local source, choices = sources[1], {}
    local rank = state.rank or {}
    state.rank = rank
    for _, item in ipairs(sources) do
        if item.provider_id == rank.provider_id then source = item end
        choices[#choices+1] = {value = item.provider_id, text = Meta.sources[item.provider_id].label}
    end
    rank.provider_id = source.provider_id
    local filters = {}
    local function selector(key, label, values)
        local current = values[1]
        for _, choice in ipairs(values) do if choice.value == rank[key] then current = choice end end
        rank[key] = current.value
        filters[#filters+1] = {key = key, text = current.text, non_default = current ~= values[1], callback = function()
            screens:choose(label, values, current.value, function(value)
                rank[key] = value
                screens:openDiscover("rank")
            end)
        end}
    end
    selector("provider_id", "排行来源", choices)
    local labels = {type = "类型", genre = "流派", range = "周期", status = "状态"}
    for _, key in ipairs({"type", "genre", "range", "status"}) do
        local options = source[key]
        if key == "genre" and source.type then options = options[rank.type] end
        if options then
            local values = {}
            for i, value in ipairs(options) do values[i] = {text = value, value = value} end
            selector(key, labels[key], values)
        else rank[key] = nil end
    end
    return filters, copy(rank), source.single_page
end

-- Pick the translator with the highest count (Sakura > GPT > Youdao on ties) for grid subtitles.
local function primary_coverage(book)
    local counts = book.counts
    if not counts or not (counts.sakura and counts.gpt and counts.youdao) then return nil end
    local best_key, best_n
    for _, key in ipairs({"sakura", "gpt", "youdao"}) do
        local n = tonumber(counts[key]) or 0
        if not best_n or n > best_n then best_key, best_n = key, n end
    end
    if not best_n or best_n == 0 then return "未译" end
    local label = Meta.translators[best_key] or best_key
    local total = tonumber(book.total)
    if total and total > 0 then return string.format("%s %d/%d", label, best_n, total) end
    return string.format("%s %d", label, best_n)
end

local function source_label(book)
    local source = Meta.sources[book.provider_id]
    return source and source.label or book.provider_id or ""
end

function Discover.results(screens, view, kind, params, query, hint, single_page)
    local app = screens.app
    local prepare
    if kind == "wenku" then
        prepare = function(books, first)
            for i = first, #books do
                local book = books[i]
                local cached = app.catalog:cachedDetail(book.ref)
                book.volumes_count = cached and cached.volumes_count
                book.meta = (book.volumes_count and (book.volumes_count .. " 卷 · ") or "") .. book.title_jp
            end
        end
    elseif kind == "rank" then
        prepare = function(books, first)
            for i = first, #books do
                local book = books[i]
                book.rank_index = i
                local parts = {"#" .. i}
                local src = source_label(book)
                if src ~= "" then parts[#parts+1] = src end
                book.meta = table.concat(parts, " · ")
            end
        end
    else
        prepare = function(books, first)
            for i = first, #books do
                local book = books[i]
                local parts = {}
                local src = source_label(book)
                if src ~= "" then parts[#parts+1] = src end
                local cov = primary_coverage(book)
                if cov then parts[#parts+1] = cov end
                book.meta = table.concat(parts, " · ")
            end
        end
    end
    return screens:bookList(view, function(page, done, opts)
        local p = copy(params)
        p.page = page
        if query then app.search:search(kind, query, p, done, opts)
        elseif kind == "web" then app.catalog:webList(p, done, opts)
        elseif kind == "wenku" then app.catalog:wenkuList(p, done, opts)
        else app.catalog:rank(p, done, opts) end
    end, {rank = kind == "rank", single_page = single_page, hint = hint, empty = query and "无匹配结果" or "暂无作品",
        prepare = prepare})
end

function Discover.open(screens, tab, hint)
    local state = screens:rootState("discover")
    tab = tab or state.tab or "web"
    state.tab = tab
    local chips = {}
    for _, item in ipairs({{"web", "网络小说"}, {"wenku", "文库"}, {"rank", "排行"}}) do
        chips[#chips+1] = {key = item[1], text = item[2], active = item[1] == tab,
            callback = function() screens:openDiscover(item[1]) end}
    end
    local filters, params, single_page
    if tab == "rank" then filters, params, single_page = ranks(screens, state)
    else
        filters, params = Discover.filters(screens, tab, state[tab], false, function(updated)
            state[tab] = updated
            screens:openDiscover(tab)
        end)
    end
    local view
    view = screens:bookView("grid", {title = "发现", tab = tab, hide_progress = true,
        nav = screens:nav("discover"), actions = screens:rootActions(function() view.reload() end),
        search_kind = tab == "wenku" and "wenku" or "web", chip_rows = {chips}, filters = filters, grid_rows = 3,
        notice = hint and {text = hint} or screens:offlineNotice(), empty_title = "正在加载…", empty_text = "正在加载…"})
    screens:showRoot(view)
    return Discover.results(screens, view, tab, params, nil, hint, single_page)
end

return Discover
