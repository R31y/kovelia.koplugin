-- Points of listed web novels: looked up for the screen, drawn together, remembered, never in the way.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local app, screens = h.app, h.screens
    local Points = require("kovelia.services.points")
    h.page("发现"); screens:exit()
    for i = 1, 25 do h.ctl{op = "serial", key = "hameln/p" .. i, count = 2, title = "分" .. i, tags = {"分数"}} end
    h.ctl{op = "serial", key = "pixiv/q1", count = 2, title = "没有分数", tags = {"无分"}}
    h.wait(function() return app.points:inFlight() == 0 end, "idle")
    local function asked()
        local out = {}
        for _, req in ipairs(h.log()) do if req.path:match("^/api/novel/[^/]+/[^/]+$") then out[#out + 1] = req end end
        return out
    end
    local function left(view, i) return view.cells[i].child.left.text end
    local function settled(view)
        h.wait(function() return not view.loading and app.points:inFlight() == 0 and left(view, 1) ~= "" end, "points settled")
    end
    screens:openSettings(); h.page("我的"); h.pick("未登录"); h.login()
    h.wait(function() return app.points:inFlight() == 0 end, "idle"); h.ctl{op = "clear_log"}
    screens:openTag("web", {"分数"}, "分数")
    local view, heads = h.page("标签：分数"), 0
    local refresh = view.refreshHeads
    view.refreshHeads = function(...) heads = heads + 1; return refresh(...) end
    assert(left(view, 1) == "" and view.cells[1].child.right.text == "2 话", "the list does not wait for points")
    settled(view)
    for i = 1, 10 do assert(left(view, i) == "9,636 pt", i) end
    assert(heads <= 3, "drawn card by card: " .. heads)
    -- This screen and the next, each once, without the account.
    local seen = {}
    for _, req in ipairs(asked()) do
        assert(req.bearer ~= true and not seen[req.path], req.path); seen[req.path] = true
    end
    assert(#asked() == 20, #asked())
    local cell = view.cells[1].child
    assert(cell.left.cell_x + cell.left:getWidth() <= cell.right.cell_x and cell.left:getSize().w > 0)
    view:onNextPage(); assert(left(view, 1) == "9,636 pt", "known before the page is turned"); view:close()
    print("PASS points: one screen ahead, anonymous, drawn together")

    -- Remembered; asked again after a day; an old value is shown meanwhile.
    h.wait(function() return app.points:inFlight() == 0 end, "idle"); h.ctl{op = "clear_log"}
    app.points._known = nil
    screens:openTag("web", {"分数"}, "分数"); view = h.page("标签：分数"); assert(left(view, 1) == "9,636 pt")
    h.manager:forceRePaint(); local t = app.clock() + 1; h.wait(function() return app.clock() > t end, "a moment")
    assert(#asked() == 0, "asked again within a day"); view:close()
    local fresh = Points.FRESH; Points.FRESH = -1
    screens:openTag("web", {"分数"}, "分数"); view = h.page("标签：分数"); assert(left(view, 1) == "9,636 pt")
    h.wait(function() return #asked() >= 1 end, "refreshed"); view:close(); Points.FRESH = fresh
    h.wait(function() return app.points:inFlight() == 0 end, "idle")

    -- No points on Pixiv, no request either. A failure leaves the place empty and is not repeated.
    h.ctl{op = "clear_log"}
    screens:openTag("web", {"无分"}, "无分"); view = h.page("标签：无分")
    t = app.clock() + 1; h.wait(function() return app.clock() > t end, "a moment")
    assert(left(view, 1) == "" and view.cells[1].child.right.text == "2 话" and #asked() == 0); view:close()
    assert(app:clearStorage("page_cache"))
    h.ctl{op = "status", prefix = "/api/novel/hameln/p", status = 500, times = 99}
    for _ = 1, 2 do
        screens:openTag("web", {"分数"}, "分数"); view = h.page("标签：分数")
        h.wait(function() return #asked() == 20 and app.points:inFlight() == 0 end, "failures")
        assert(left(view, 1) == "" and not view.notice); view:close()
    end
    t = app.clock() + 1; h.wait(function() return app.clock() > t end, "a moment"); assert(#asked() == 20, "failures repeated")
    print("PASS points: remembered for a day, silent when missing or failing")
end)
