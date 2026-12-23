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
    local list = h.page("标签：戦国")
    assert(#list.books == 2 and list.filter_buttons.sort.label.text:find("最近更新", 1, true) and not list.filter_buttons.scope)
    assert(list.chip_buttons["異世界転生"] and not list.chip_buttons["長い タグ"])
    local function asked()
        local query
        for _, req in ipairs(h.log()) do if req.path == "/api/novel" then query = req.query end end
        return query
    end
    assert(asked():find("query=%E6%88%A6%E5%9B%BD%24", 1, true), asked())
    h.tap(list.chip_buttons["異世界転生"])
    list = h.page("标签：戦国、异世界转生")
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
    view = detail(a); h.tap(chip(view, "戦国")); list = h.page("标签：戦国")
    h.tap(list.cells[1]); h.tap(h.page("作品详情").primary)
    h.reader():onHome()
    h.wait(function() return h.top().title == "作品详情" and not h.top().loading end, "back on detail")
    h.top():close(); list = h.page("标签：戦国")
    assert(#list.books == 2 and list.chip_buttons["異世界転生"])
    assert(K.px(44) <= list.chip_buttons["異世界転生"].dimen.h)
    print("PASS return: the tag list and its tags come back after reading")
end)
