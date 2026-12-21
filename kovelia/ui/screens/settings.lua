local Rows = require("kovelia.core.ui.rows")
local Messages = require("kovelia.core.ui.messages")
local Identity = require("kovelia.domain.identity")
local Language = require("kovelia.domain.language")
local Meta = require("kovelia.domain.novelia_meta")
local Downloads = require("kovelia.ui.screens.downloads")
local Settings = {}

local densities = {{value = "compact", text = "紧凑"}, {value = "standard", text = "标准"}, {value = "comfortable", text = "宽松"}}
local prefetch = {{value = 0, text = "0"}, {value = 1, text = "1"}, {value = 2, text = "2"}}
local storage = {{"covers", "封面缓存", "cover_bytes"}, {"page_cache", "页面缓存", "page_cache_bytes"},
    {"prefetch", "预取章节", "prefetch_bytes"}, {"downloads", "已下载", "downloaded_bytes"}}

local function saveLanguage(screens, patch, reload)
    local app = screens.app
    local candidate, e = app:resolveLanguageChange(patch)
    if not candidate then return screens:error(e) end
    local saved, err = app:setLanguageSettings(candidate)
    if not saved then return screens:error(err) end
    reload()
end

function Settings.language(screens, kind, reload)
    local choices = {}
    for _, pair in ipairs(Meta.modes) do
        if kind ~= "wenku" or pair[1] ~= "ja" then choices[#choices + 1] = {value = pair[1], text = pair[2]} end
    end
    screens:choose("阅读语言", choices, screens.app:languageSettings().mode, function(value)
        saveLanguage(screens, {mode = value}, reload)
    end)
end

function Settings.translators(screens, kind, reload)
    local app = screens.app
    -- Reconcile the cold-start mirror before editing a full ordered selection.
    local settings, e = app:resolveLanguageChange({})
    if not settings then return screens:error(e) end
    local view = Rows:new{title = "优先译源", back = true}
    local function visible(name) return kind ~= "wenku" or name ~= "baidu" end
    local function refresh()
        local rows, enabled, indices = {}, {}, {}
        for i, name in ipairs(settings.translators) do
            if visible(name) then
                enabled[#enabled + 1] = {text = Meta.translators[name], value = name}
                indices[name] = i
            end
        end
        local function change(patch)
            saveLanguage(screens, patch, function()
                settings = app:languageSettings()
                refresh()
                reload()
            end)
        end
        for _, name in ipairs(Language.TRANSLATORS) do
            if visible(name) then
                local index = indices[name]
                rows[#rows + 1] = {text = Meta.translators[name], check = index ~= nil, callback = function()
                    local translators = {unpack(settings.translators)}
                    if index then
                        if #enabled == 1 then return screens:error("EMPTY_TRANSLATORS") end
                        table.remove(translators, index)
                    else
                        translators[#translators + 1] = name
                    end
                    change({translators = translators})
                end}
            end
        end
        rows[#rows + 1] = {text = "设为首位", value = enabled[1] and enabled[1].text, callback = function()
            if not enabled[1] then return screens:error("EMPTY_TRANSLATORS") end
            screens:choose("设为首位", enabled, enabled[1].value, function(name) change({first_translator = name}) end)
        end}
        rows[#rows + 1] = {text = "恢复默认（Sakura › GPT › 有道）", callback = function()
            change({translators = Language.DEFAULT.translators})
        end}
        local order = {}
        for i, choice in ipairs(enabled) do order[i] = choice.text end
        view.rows = rows
        view:setCaption(table.concat(order, " › "))
        view:refreshBody()
    end
    screens:showWindow(view)
    refresh()
end

local function summary(data)
    return string.format("待发送 %d · 冲突 %d · 失败 %d", #data.pending, #data.conflicts, #data.failed)
end

local function outbox(screens, on_close)
    local sync, view = screens.app.sync
    local function actions(item)
        local choices = {}
        if item.conflict then
            local ref = Identity.fromKey(item.target)
            choices[#choices + 1] = {text = "选择进度", callback = function()
                local latest = sync:conflict(ref)
                if not latest then
                    view.reload()
                    return screens:info("没有需要处理的进度差异")
                end
                screens:resolveConflict({ref = ref}, latest, nil, view.reload)
            end}
        elseif not item.sent_intent and (item.state == "pending" or item.state == "failed" or item.state == "retry_wait") then
            choices[#choices + 1] = {text = "重试", callback = function()
                local ok, e = sync:retryIntent(item.kind, item.target)
                if not ok then return screens:error(e) end
                view.reload()
                sync:flush(view.reload)
            end}
        end
        if item.intent_id then
            choices[#choices + 1] = {text = "丢弃", callback = function()
                screens:confirm("丢弃这条同步记录？本机阅读进度将保留。", function()
                    local ok, e = sync:dropIntent(item.kind, item.target, item.intent_id)
                    if not ok then return screens:error(e) end
                    view.reload()
                end, {ok_text = "丢弃"})
            end}
        end
        if #choices == 1 and item.conflict then return choices[1].callback() end
        screens:menu(item.title, choices)
    end
    local function reload()
        if view.closed then return end
        local data, e = sync:outboxView()
        if not data then return screens:error(e) end
        local rows = {}
        for _, group in ipairs({{"待发送", data.pending}, {"冲突", data.conflicts}, {"失败", data.failed}}) do
            if #group[2] > 0 then rows[#rows + 1] = {section = true, text = group[1]} end
            for _, item in ipairs(group[2]) do
                local subtitle = item.kind == "progress" and "阅读进度" or "收藏"
                if item.error then subtitle = subtitle .. " · " .. Messages.text(item.error) end
                if item.conflict then subtitle = screens:conflictText(Identity.fromKey(item.target), item.conflict) end
                rows[#rows + 1] = {text = item.title, subtitle = subtitle, callback = function() actions(item) end}
            end
        end
        view.rows = rows
        view:setCaption(summary(data))
        view:refreshBody()
    end
    view = Rows:new{title = "同步状态", back = true, reload = reload, empty_text = "暂无待同步记录", on_close = on_close,
        actions = {{key = "sync", text = "立即同步", callback = function() sync:flush(reload) end}}}
    screens:showWindow(view)
    reload()
end

local function accountText(session)
    if session:isExpired() then return "会话已过期 · " .. session:username() end
    return session:isSignedIn() and "已登录 · " .. session:username() or "未登录"
end

local function diagnostics(screens)
    local app = screens.app
    local d = app:diagnostics()
    local function state(key) return d.capabilities[key] == "verified" and "已验证" or "未验证" end
    local rows = {
        {text = "版本", value = d.version},
        {text = "数据目录", subtitle = d.data_dir, callback = function() screens:fullText("数据目录", d.data_dir) end},
        {text = d.transitioning and "正在登录" or accountText(app.session), subtitle = d.account},
        {text = "进度写入", value = state("progress_write")}, {text = "收藏写入", value = state("favorite_write")},
        {text = "封面", subtitle = string.format("解码 %d · 读盘 %d · 获取 %d · 在途 %d", d.covers.decodes,
            d.covers.disk_reads, d.covers.fetched, d.covers.in_flight)},
        {text = "Bus", value = d.bus.running and "运行中" or "未运行", subtitle = string.format("代次 %s · 在途 %d · 定时器%s",
            tostring(d.bus.epoch), d.bus.in_flight, d.bus.timer and "开启" or "关闭")},
        {text = "网络", value = (d.offline and "离线" or "在线") .. (d.paused and " · 已暂停" or " · 未暂停")},
    }
    screens:showWindow(Rows:new{title = "诊断信息", rows = rows, back = true})
end

function Settings.open(screens)
    local app, view = screens.app
    local function reload()
        if view.closed then return end
        local usage, e = app:storageUsage()
        if not usage then return screens:error(e) end
        local data, err = app.sync:outboxView()
        if not data then return screens:error(err) end
        local session, settings = app.session, app:languageSettings()
        local mode, translators = settings.mode, {}
        for _, pair in ipairs(Meta.modes) do if pair[1] == mode then mode = pair[2] end end
        for i, name in ipairs(settings.translators) do translators[i] = Meta.translators[name] end
        local function logout()
            screens:confirm("退出当前账号？", function()
                local ok, reason = session:logout()
                if not ok then screens:error(reason) end
            end, {ok_text = "退出登录"})
        end
        local function login() return screens:loginDialog(reload) end
        local function account()
            if session:isExpired() then
                return screens:menu("管理账号", {
                    {text = "重新登录", callback = login},
                    {text = "退出当前账号", callback = logout},
                })
            end
            if session:isSignedIn() then return logout() end
            return login()
        end
        local function pref(key, label, choices)
            local current = app:uiPref(key)
            local text
            for _, c in ipairs(choices) do if c.value == current then text = c.text end end
            return {text = label, value = text, callback = function()
                screens:choose(label, choices, current, function(value)
                    local ok, reason = app:setUiPref(key, value)
                    if not ok then return screens:error(reason) end
                    reload()
                end)
            end}
        end
        local rows = {
            {section = true, text = "账号"}, {text = accountText(session), value = session:isExpired() and "管理"
                or session:isSignedIn() and "退出登录" or "登录", callback = account},
            {section = true, text = "阅读"},
            {text = "阅读语言", value = mode, callback = function() Settings.language(screens, nil, reload) end},
            {text = "优先译源", subtitle = table.concat(translators, " › "),
                callback = function() Settings.translators(screens, nil, reload) end},
            pref("prefetch_count", "预取章数", prefetch), {section = true, text = "下载与存储"},
        }
        for _, entry in ipairs(storage) do
            local kind, title, bytes = unpack(entry)
            rows[#rows + 1] = {text = title, value = Downloads.size(usage[bytes]),
                subtitle = kind == "covers" and "含书名页" or nil, callback = function()
                    local text = "清理「" .. title .. "」？"
                    if kind == "downloads" then
                        text = text .. "\n正在阅读或有标注、书签的受保护修订将归档保留。本机阅读进度与受保护的 .sdr 标注将保留。"
                    end
                    screens:confirm(text, function()
                        local ok, reason = app:clearStorage(kind)
                        if not ok then screens:error(reason) end
                        reload()
                    end, {ok_text = "清理"})
                end}
        end
        rows[#rows + 1] = {section = true, text = "同步状态"}
        rows[#rows + 1] = {text = summary(data), callback = function() outbox(screens, reload) end}
        rows[#rows + 1] = {section = true, text = "外观与诊断"}
        rows[#rows + 1] = pref("grid_density", "网格密度", densities)
        rows[#rows + 1] = {text = "诊断信息", callback = function() diagnostics(screens) end}
        view.rows = rows
        view:refreshBody()
    end
    view = Rows:new{title = "我的", nav = screens:nav("settings"), actions = screens:rootActions(reload), reload = reload}
    screens:showRoot(view)
    reload()
    return view
end

return Settings
