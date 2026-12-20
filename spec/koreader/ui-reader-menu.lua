-- Drive KOReader's TouchMenu and Dispatcher rather than calling screen callbacks directly.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local Dispatcher = require("dispatcher")
    local Db = require("kovelia.core.infra.db")
    local Identity = require("kovelia.domain.identity")
    local function idle(reader) h.wait(function() return h.top() == reader end, "uncovered ReaderUI") end
    local function memoryOnly(reader, labels)
        local plugin = reader.kovelia
        local calls = 0
        local observed = {[Db.stmt] = true, [Db.execRaw] = true, [Db.open] = true, [io.open] = true,
            [require("kovelia.core.infra.sql_store")._call] = true, [plugin.screens] = true}
        debug.sethook(function() if observed[debug.getinfo(2, "f").func] then calls = calls + 1 end end, "c")
        local entries, names = {}, {}
        plugin:addToMainMenu(entries)
        local items = entries.kovelia_reader.sub_item_table_func()
        for i, item in ipairs(items) do
            names[i] = item.text
            for _, sub in ipairs(item.sub_item_table or {}) do sub.checked_func() end
        end
        debug.sethook()
        assert(calls == 0 and table.concat(names, ",") == labels, table.concat(names, ","))
        return items
    end
    local function choose(reader, text)
        idle(reader)
        reader.menu:onShowMenu()
        local menu = reader.menu.menu_container[1]
        local function tap(label)
            for i, item in ipairs(menu.item_table) do
                if item.text == label then
                    menu:updateItems(math.ceil(i / menu.perpage)); h.manager:forceRePaint()
                    for _, w in ipairs(menu.item_group) do
                        if w.item == item then h.tap(w); return end
                    end
                end
            end
            error("missing host menu item " .. label)
        end
        for tab, list in ipairs(menu.tab_item_table) do
            for _, item in ipairs(list) do
                if item.text == "Kovelia：本书" then
                    menu:switchMenuTab(tab); tap(item.text); tap(text)
                    return
                end
            end
        end
        error("missing reader group")
    end
    local function dispatch(key)
        Dispatcher:execute({["kovelia_" .. key] = true})
        h.manager:forceRePaint()
    end
    h.tap(h.screens.root._entry_of[1].widget)
    h.tap(h.page("作品详情").primary)
    local reader = h.reader()
    memoryOnly(reader, "返回详情,目录,上一话,下一话,切换语言,切换译源,作品评论")
    for _, pair in ipairs({{"返回详情", "作品详情"}, {"作品评论", "作品评论"}, {"目录", "目录"}}) do
        choose(reader, pair[1]); h.page(pair[2]):close()
    end
    idle(reader); dispatch("toc")
    local toc = h.page("目录")
    h.tap(toc._entry_of[toc.positions[2]].widget)
    h.wait(function() return h.plugin.port().ready and h.plugin.port():position().chapter_id == "2" end, "reader to catalog to reader")
    reader = h.reader(); idle(reader)
    dispatch("language"); h.page("语言与译源"); h.pick("日文原文")
    h.wait(function() return h.app:languageSettings().mode == "ja" and h.plugin.port().ready and reader ~= require("apps/reader/readerui").instance end,
        "Dispatcher switch")
    reader = h.reader()
    assert(h.plugin.port():position().chapter_id == "2")
    print("PASS reader menu: seven actions, 0 SQL/opens, TouchMenu taps, Dispatcher TOC and switch language")
    reader:onClose()
    assert(h.app:setLanguageSettings({mode = "zh", translators = {"sakura", "gpt", "youdao"}}))
    local detail = h.screens:openDetail(Identity.book("wenku", nil, "64a0000000000000000000a1"))
    h.wait(function() return h.top() == detail and not detail.loading end, "wenku detail")
    h.tap(detail.primary); reader = h.reader(); idle(reader)
    local items = memoryOnly(reader, "返回详情,切换语言,切换译源,作品评论")
    assert(#items[2].sub_item_table == 3 and #items[3].sub_item_table == 2)
    for _, item in ipairs(items[2].sub_item_table) do assert(item.text ~= "日文原文") end
    for _, item in ipairs(items[3].sub_item_table) do assert(item.text ~= "百度" and item.text ~= "GPT") end
    dispatch("toc")
    assert(not h.screens:hasOpenWindows() and reader.document)
    idle(reader); dispatch("language"); local dialog = h.page("语言与译源")
    for _, item in ipairs(dialog.rows) do assert(item.text ~= "日文原文" and item.text ~= "百度" and item.text ~= "GPT") end
    print("PASS reader menu: wenku four actions, no chapter controls, unsupported languages and translators excluded")
end)
