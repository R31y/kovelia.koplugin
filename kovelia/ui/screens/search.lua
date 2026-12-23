local Rows = require("kovelia.core.ui.rows")
local Discover = require("kovelia.ui.screens.discover")
local Search = {}

-- query: results to show again after reading, instead of asking for one.
function Search.open(screens, kind, query)
    local app, view = screens.app
    local again = query ~= nil
    local saved, err = app:uiPref("search_filters")
    if not saved then return screens:error(err) end
    kind = kind or "web"
    local show
    local function submit(text)
        if view.closed then return end
        text = text:match("^%s*(.-)%s*$")
        if text == "" then return screens:notify("请输入搜索内容") end
        query = text
        show()
    end
    local function edit()
        screens:input("搜索", query, "请输入关键词", submit, {submit = "搜索"})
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
        view:refreshBody()
    end
    local function clear()
        local ok, e = app.search:clearHistory(kind)
        if not ok then return screens:error(e) end
        history()
    end
    local function change_filters(filters)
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
        local options = {title = query or "搜索", search_kind = kind, back = true, edit_title = edit,
            actions = {{key = "search", icon = "appbar.search", text = "搜索", callback = edit}}}
        if not query then
            local chips = {}
            for i, scope in ipairs(scopes) do
                chips[i] = {key = scope.value, text = scope.text, active = scope.value == kind, callback = function() switch(scope.value) end}
            end
            options.chip_rows = {chips}
            options.empty_text, options.footer = "暂无搜索历史", {text = "清空历史", secondary = true, callback = clear}
            view = screens:showWindow(Rows:new(options))
            history()
        else
            local filters, params = Discover.filters(screens, kind, saved[kind], true, change_filters)
            table.insert(filters, 1, {key = "scope", text = kind == "web" and "网络小说" or "文库", emphasis = true,
                callback = function() screens:choose("搜索范围", scopes, kind, switch) end})
            if old and old.query and old.search_kind == kind then
                -- Keep the last successful viewport until this query has an answer, including on failure.
                view.title, view.filters, view.on_next, view.advance_pending = query, filters, nil, nil
                view:refresh()
            else
                options.filters, options.cover_grid = filters, kind == "wenku"
                options.empty_text, options.empty_title = "正在搜索…", "正在搜索…"
                view = screens:showWindow(screens:bookView(options))
            end
            view.query = query
            view.reopen = function(target) return Search.open(target, kind, query) end
            Discover.results(screens, view, kind, params, query)
        end
        if old and old ~= view then old:close() end
    end
    show()
    if not again then edit() end
    return view
end

return Search
