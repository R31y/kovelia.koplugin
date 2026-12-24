local Rows = require("kovelia.core.ui.rows")
local Discover = require("kovelia.ui.screens.discover")
local Browse = require("kovelia.domain.browse")
local Search = {}

-- The site's exact form is the original word followed by "$"; a space means "and also", so a tag that
-- contains one cannot be asked for.
function Search.isTag(tag)
    if tag == "" or tag:find("[%s$|]") or tag:sub(1, 1) == "-" then return false end
    -- No-break, typographic and ideographic spaces.
    return not (tag:find("\194\160") or tag:find("\226\128[\128-\138\175]") or tag:find("\226\129\159") or tag:find("\227\128\128"))
end

-- query: results to show again after reading, instead of asking for one. tags: {list = the site's words,
-- on = {[word] = true}, filters}, a search by tags in which others of the same work can be added.
function Search.open(screens, kind, query, tags)
    local app, view = screens.app
    local again = query ~= nil or tags ~= nil
    local saved, err = app:uiPref("search_filters")
    if not saved then return screens:error(err) end
    kind = kind or "web"
    local show
    local function submit(text)
        if view.closed then return end
        text = text:match("^%s*(.-)%s*$")
        if text == "" then return screens:notify("请输入搜索内容") end
        query, tags = text, nil
        show()
    end
    local function edit()
        screens:input("搜索", not tags and query or nil, "请输入关键词", submit, {submit = "搜索"})
    end
    local function history()
        local rows = {}
        for _, text in ipairs(app.search:history(kind)) do
            rows[#rows+1] = {text = text, callback = function() submit(text) end, remove_callback = function()
                local ok, e = app.search:removeHistory(kind, text)
                if not ok then return screens:error(e) end
                history()
            end}
        end
        view.rows = rows
        view.footer = #rows > 0 and {text = "清空搜索历史", secondary = true, callback = view.clear_history} or nil
        view:refresh()
    end
    local function clear()
        local ok, e = app.search:clearHistory(kind)
        if not ok then return screens:error(e) end
        history()
    end
    local function change_filters(filters)
        if tags then tags.filters = filters; return show() end
        local updated = {web = saved.web, wenku = saved.wenku}
        updated[kind] = filters
        local ok, e = app:setUiPref("search_filters", updated)
        if not ok then return screens:error(e) end
        saved = updated
        show()
    end
    show = function()
        local old = view
        local scopes = {{value = "web", text = "网络小说"}, {value = "wenku", text = "文库"}}
        local function switch(value)
            if kind ~= value then kind = value; show() end
        end
        local title, chips, more = query or "搜索", nil, nil
        if tags then
            local words, names = {}, {}
            chips = {}
            for i, tag in ipairs(tags.list) do
                local on = tags.on[tag]
                if on then words[#words+1], names[#names+1] = tag .. "$", Browse.tag(tag) end
                chips[i] = {key = tag, text = Browse.tag(tag), active = on, callback = function()
                    if on and #words == 1 then return end
                    tags.on[tag] = not on or nil
                    show()
                end}
            end
            more = {text = "更多标签", callback = function()
                local items = {}
                for i, chip in ipairs(chips) do
                    items[i] = {text = chip.text, bold = chip.active, value = chip.active and "✓" or nil, callback = chip.callback}
                end
                screens:menu("标签", items)
            end}
            query, title = table.concat(words, " "), "标签：" .. table.concat(names, "、")
        end
        local options = {title = title, search_kind = kind, back = true, edit_title = edit,
            actions = {{key = "search", icon = "appbar.search", text = "搜索", callback = edit}}}
        if not query then
            chips = {}
            for i, scope in ipairs(scopes) do
                chips[i] = {key = scope.value, text = scope.text, active = scope.value == kind, callback = function() switch(scope.value) end}
            end
            options.chip_rows = {chips}
            options.empty_text, options.edit_hint, options.clear_history = "还没有搜索过", "输入书名", clear
            view = screens:showWindow(Rows:new(options))
            history()
        else
            local filters, params = Discover.filters(screens, kind, tags and tags.filters or not tags and saved[kind], not tags, change_filters)
            -- Web tags are Japanese and wenku tags Chinese: the other scope would find nothing.
            if not tags then table.insert(filters, 1, {key = "scope", text = kind == "web" and "网络小说" or "文库", emphasis = true,
                callback = function() screens:choose("搜索范围", scopes, kind, switch) end}) end
            if old and old.query and old.search_kind == kind then
                -- Keep the last successful viewport until this query has an answer, including on failure.
                view.title, view.filters, view.on_next, view.advance_pending = title, filters, nil, nil
                view.chip_rows, view.more_chips = tags and {chips} or nil, more
                view:refresh()
            else
                options.filters, options.cover_grid = filters, kind == "wenku"
                options.chip_rows, options.single_chip_line, options.more_chips = tags and {chips} or nil, true, more
                options.empty_text, options.empty_title = "", "正在搜索…"
                view = screens:showWindow(screens:bookView(options))
            end
            view.query = query
            view.reopen = function(target) return Search.open(target, kind, query, tags) end
            local narrowed = {}
            for _, filter in ipairs(filters) do if filter.non_default then narrowed[#narrowed+1] = filter.text end end
            view.no_match = #narrowed > 0 and {text = "当前筛选：" .. table.concat(narrowed, "、"), action = {text = "清除筛选", callback = function() change_filters({}) end}}
                or not tags and {text = "可以换个说法再试。", action = {text = "改搜" .. (kind == "web" and "文库" or "网络小说"),
                    callback = function() switch(kind == "web" and "wenku" or "web") end}}
                or {text = "可以在上方去掉一个标签。"}
            Discover.results(screens, view, kind, params, query, nil, tags)
        end
        if old and old ~= view then old:close() end
    end
    show()
    -- The keyboard would cover the history, which is the faster way when there is one.
    if not again and #view.rows == 0 then edit() end
    return view
end

return Search
