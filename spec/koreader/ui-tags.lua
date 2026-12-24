-- The detail page answers "is this for me" before reading and "where was I" afterwards; its tags find
-- works like it.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local Identity = require("kovelia.domain.identity")
    local K = require("kovelia.core.ui.kit")
    local screens, app = h.screens, h.app
    local story = {}
    for i = 1, 40 do story[i] = "　第" .. i .. "段，这是一段用来测试排版的简介文字，长度足够占满一行还要多一些。" end
    h.ctl{op = "serial", key = "hameln/a", count = 30, title = "甲", tags = {"戦国", "異世界転生", "長い タグ"}, intro = table.concat(story, "\n\n")}
    h.ctl{op = "serial", key = "hameln/b", count = 3, title = "乙", tags = {"戦国"}, intro = "短简介。　第二段！　还是第二段"}
    h.ctl{op = "serial", key = "syosetu/c", count = 3, title = "丙", tags = {"異世界転生"}}
    local a = Identity.book("web", "hameln", "a")
    local function detail(ref)
        local view = screens:openDetail(ref)
        h.wait(function() return h.top() == view and not view.loading end, "detail")
        h.manager:forceRePaint()
        return view
    end
    local function chip(view, tag)
        for _, row in ipairs(view.tag_focus) do for _, c in ipairs(row) do if c.tag == tag then return c end end end
    end
    local function top(widget) return assert(widget.dimen and widget.dimen.y) end

    local view = detail(a)
    assert(not view.cover_slot and view.primary.text == "从第 1 话开始读" and view.primary.subtext == "中文 · 已译 5 / 30 话", view.primary.subtext)
    assert(view.intro_cut and view.preview[1].ordinal == 30 and #view.preview == 2)
    assert(view.preview[1].child[2].text == "2023-11-14", view.preview[1].child[2].text)
    assert(top(view.intro) > top(view.primary) and top(chip(view, "戦国")) > top(view.intro) and top(view.preview[1]) > top(chip(view, "戦国")))
    h.tap(view.intro); assert(h.top().text:find("第40段", 1, true) and not h.top().text:find("\n\n", 1, true)); h.manager:close(h.top())
    assert(top(view.all) >= top(view.primary) + view.primary.dimen.h + K.px(52), "the list heading covers the rule above it")
    assert(not chip(view, "長い タグ"), "a tag the site cannot search is not tappable")
    view:close()

    view = detail(Identity.book("web", "hameln", "b"))
    assert(not view.intro_cut and #view.preview == 3 and view.preview[3].ordinal == 1, "a short story leaves room for chapters")
    h.tap(view.intro); assert(h.top().text == "　　短简介。\n　　第二段！ 还是第二段", h.top().text); h.manager:close(h.top())
    view:close()

    assert(app.sync:recordReading(a, "12", {}, "甲", {intent = false}))
    view = detail(a)
    assert(view.primary.text == "继续读第 12 话" and view.preview[1].ordinal == 11 and view.preview[2].ordinal == 12 and #view.preview > 3)
    assert(view.preview[2].child[2].text:find("读到这里", 1, true) and top(view.preview[1]) < top(view.intro), "chapters come first while reading")
    print("PASS detail: story first before reading, chapters first while reading, dates and coverage")

    h.ctl{op = "clear_log"}
    h.tap(chip(view, "戦国"))
    local list = h.page("标签：战国")
    assert(#list.books == 2 and list.filter_buttons.sort.label.text:find("最近更新", 1, true) and not list.filter_buttons.scope)
    assert(list.chip_buttons["異世界転生"] and not list.chip_buttons["長い タグ"])
    local function asked()
        local query
        for _, req in ipairs(h.log()) do if req.path == "/api/novel" then query = req.query end end
        return query
    end
    assert(asked():find("query=%E6%88%A6%E5%9B%BD%24", 1, true), asked())
    h.tap(list.chip_buttons["異世界転生"])
    list = h.page("标签：战国、异世界转生")
    assert(#list.books == 1 and list.books[1].ref.key == a.key)
    h.tap(list.chip_buttons["戦国"]); list = h.page("标签：异世界转生"); assert(#list.books == 2)
    h.tap(list.chip_buttons["異世界転生"]); assert(list.title == "标签：异世界转生" and not list.loading, "the last tag stays")
    assert(#app.search:history("web") == 0, "tag searches are not typed searches")
    print("PASS tags: exact words, combined, removed again, not recorded")

    -- Nothing found: say which filters did that and undo them in one tap.
    h.choose(list, "providers", "Kakuyomu"); list = h.page("标签：异世界转生")
    assert(#list.books == 0 and list.empty_text == "当前筛选：Kakuyomu" and list.empty_action.text == "清除筛选")
    assert(not next(app:uiPref("search_filters").web or {}), "tag filters stay with this search")
    list.empty_action.callback(); list = h.page("标签：异世界转生"); assert(#list.books == 2)
    -- A typed search from here is an ordinary one.
    h.tap(list.title_button); assert(h.input():getInputText() == ""); h.submit("没有这本书")
    list = h.page("没有这本书")
    assert(not list.chip_rows and #list.books == 0 and list.empty_action.text == "改搜文库" and list.filter_buttons.scope)
    assert(app.search:history("web")[1] == "没有这本书")
    list.empty_action.callback(); h.page("没有这本书"); assert(h.top().search_kind == "wenku")
    h.top():close(); assert(h.top() == view); view:close()
    print("PASS no match: names the filters, clears them, offers the other scope")

    -- Reading something found by tag returns to that list.
    view = detail(a); h.tap(chip(view, "戦国")); list = h.page("标签：战国")
    h.tap(list.cells[1]); h.tap(h.page("作品详情").primary)
    h.reader():onHome()
    h.wait(function() return h.top().title == "作品详情" and not h.top().loading end, "back on detail")
    h.top():close(); list = h.page("标签：战国")
    assert(#list.books == 2 and list.chip_buttons["異世界転生"])
    assert(K.px(44) <= list.chip_buttons["異世界転生"].dimen.h)
    print("PASS return: the tag list and its tags come back after reading")

    -- Menus are sheets: as tall as their content, over a page that stays as it was.
    list:close(); h.top():close()
    local shelf = screens:openShelf("reading"); h.page("书架")
    local Geom, Event = require("ui/geometry"), require("ui/event")
    local function gesture(ges, y, extra)
        local ev = {ges = ges, time = require("ui/time").now(), pos = Geom:new{x = 60, y = y, w = 0, h = 0}}
        for k, v in pairs(extra or {}) do ev[k] = v end
        h.manager:sendEvent(Event:new("Gesture", ev)); h.manager:forceRePaint()
    end
    local widget = shelf[1]
    h.tap(shelf.lead_widget, "hold")
    local sheet = h.top()
    assert(sheet.name == "kovelia_sheet" and sheet.title == "甲" and sheet.caption:find("第 12 / 30 话", 1, true), sheet.caption)
    assert(sheet.area.y > shelf.height * 0.4 and sheet.area.y + sheet.area.h == shelf.height and not sheet.pager_jump)
    gesture("tap", sheet.area.y + 5); assert(h.top() == sheet, "a tap on the title does nothing")
    gesture("tap", sheet.area.y - 5); assert(h.top() == shelf and shelf[1] == widget and sheet.closed)
    h.tap(shelf.lead_widget, "hold"); gesture("swipe", h.top().area.y + 80, {direction = "south"}); assert(h.top() == shelf)
    h.tap(shelf.lead_widget, "hold"); h.tap(h.top().close_button); assert(h.top() == shelf)
    -- What a range means is written next to it.
    h.tap(shelf.lead_widget, "hold"); h.pick("下载"); h.wait(function() return h.top() ~= shelf end, "ranges")
    local ranges = {}
    for _, row in ipairs(h.top().rows) do ranges[#ranges + 1] = row.text .. "=" .. tostring(row.value) end
    ranges = table.concat(ranges, ",")
    assert(ranges == "从当前话起 19 话=第 12～30 话,本卷=第 1～30 话,全部未读=第 13～30 话,自己选=nil", ranges)
    h.top():close()
    -- A long choice list has pages and starts at the current one.
    local rank = screens:openDiscover("rank"); h.page("发现")
    h.choose(rank, "genre", "其他：散文"); rank = h.page("发现")
    h.tap(rank.filter_buttons.genre); sheet = h.top()
    assert(#sheet.rows == 19 and #sheet.pages > 1 and sheet.page == sheet._page_of[18] and sheet.rows[18].value == "✓" and sheet.area.h <= math.floor(rank.height * 0.72), sheet.area.h)
    for _, entry in ipairs(sheet.pages[sheet.page]) do assert(entry.widget.dimen.h >= K.px(44)) end
    h.tap(sheet.prev_button); assert(sheet.page < sheet._page_of[18] and h.top() == sheet)
    sheet:close(); assert(h.top() == rank)
    print("PASS sheets: sized to content, closed beside, by swipe and button, ranges named, long choices paged")

    -- More tags than one line holds: the rest is behind the last chip. Every space is refused.
    local many = {}
    for i = 1, 16 do many[i] = "とても長いタグ" .. i end
    many[17] = "空\194\160白"
    h.ctl{op = "serial", key = "hameln/many", count = 2, title = "丁", tags = many}
    h.ctl{op = "serial", key = "hameln/other", count = 2, title = "戊", tags = {many[1], many[16]}}
    view = detail(Identity.book("web", "hameln", "many"))
    h.tap(chip(view, many[1])); list = h.page("标签：" .. many[1])
    assert(#list.books == 2 and not list.chip_buttons[many[16]] and list.chip_action_button)
    assert(list.chip_action_button.dimen.x + list.chip_action_button.dimen.w <= list.width)
    h.tap(list.chip_action_button); sheet = h.top()
    assert(#sheet.rows == 16 and sheet.rows[1].value == "✓"); h.pick(many[16])
    list = h.page("标签：" .. many[1] .. "、" .. many[16]); assert(#list.books == 2)
    h.tap(list.chip_action_button); h.pick(many[1]); list = h.page("标签：" .. many[16]); assert(#list.books == 2)
    -- A first tag that leaves no room for the way to the others gives way to it.
    local wide = ("長"):rep(34)
    h.ctl{op = "serial", key = "hameln/wide", count = 1, title = "己", tags = {wide, "短い", "別の"}}
    screens:openTag("web", {wide, "短い", "別の"}, wide); list = h.page("标签：" .. wide)
    local first, action = list.chip_buttons[wide], list.chip_action_button
    assert(action and action.dimen.x + action.dimen.w <= list.width and (not first or first.dimen.x + first.dimen.w <= action.dimen.x), "chips overlap")
    h.tap(action); h.pick("別の"); list = h.page("标签：" .. wide .. "、別の"); assert(#list.books == 1); list:close()

    -- More than one page of the website, narrowed, read from and continued.
    for i = 1, 25 do h.ctl{op = "serial", key = "hameln/m" .. i, count = 1, title = "多" .. i, tags = {"多い", i <= 23 and "共通" or "他"}} end
    screens:openTag("web", {"多い", "共通"}, "多い"); list = h.page("标签：多い")
    h.tap(list.chip_buttons["共通"]); list = h.page("标签：多い、共通"); assert(#list.books == 20 and list.on_next)
    while list.page < 3 do local page = list.page; list:onNextPage(); h.wait(function() return not list.loading and list.page > page end, "next page") end
    assert(#list.books == 23 and list.page == 3)
    local shown = list.cells[1].book.ref.key
    h.tap(list.cells[1]); h.tap(h.page("作品详情").primary); h.reader():onHome()
    h.wait(function() return h.top().title == "作品详情" and not h.top().loading end, "detail again"); h.top():close()
    h.plugin = require("apps/filemanager/filemanager").instance.kovelia
    list = h.page("标签：多い、共通")
    assert(#list.books == 23 and list.page == 3 and list.cells[1].book.ref.key == shown and list.chip_buttons["多い"])
    assert(#app.search:history("web") == 1, "tag searches stay out of the history"); list:close()
    local Search = require("kovelia.ui.screens.search")
    for tag, ok in pairs({["A&B"] = true, ["C++"] = true, ["#100%"] = true, ["空 白"] = false, ["空　白"] = false, ["空\194\160白"] = false,
        ["空\226\128\137白"] = false, ["a$"] = false, ["-a"] = false, [""] = false}) do assert(Search.isTag(tag) == ok, tag) end
    print("PASS tags: the ones that do not fit can still be chosen")

    -- A note on a sheet is part of it.
    sheet = screens:menu("说明", {{text = "一项", callback = function() end}})
    local height = sheet.area.h
    sheet:setNotice{text = "目录未能更新"}; h.manager:forceRePaint()
    assert(sheet.area.h > height and sheet.notice_widget.dimen.y > sheet.area.y and sheet.notice_widget.dimen.y < sheet._entry_of[1].widget.dimen.y)
    sheet:close()
    print("PASS sheets: a notice is drawn and counted")
end)
