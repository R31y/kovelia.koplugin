-- The reading panel: a tap where the host shows its bottom menu, neighbours, catalog, language, the way
-- back after a jump, and the shelf.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local Geom, Event = require("ui/geometry"), require("ui/event")
    local ReaderUI = require("apps/reader/readerui")
    local Identity = require("kovelia.domain.identity")
    local screens, app = h.screens, h.app
    assert(app:setUiPref("prefetch_count", 0))
    h.ctl{op = "serial", key = "hameln/p", count = 30, title = "面板"}
    local ref = Identity.book("web", "hameln", "p")
    local function gesture(ges, extra)
        local zone = G_defaults:readSetting("DTAP_ZONE_CONFIG")
        local ev = {ges = ges, time = require("ui/time").now(), pos = Geom:new{x = math.floor(h.screen:getWidth() * (zone.x + zone.w / 2)),
            y = math.floor(h.screen:getHeight() * (zone.y + zone.h / 4)), w = 0, h = 0}}
        for k, v in pairs(extra or {}) do ev[k] = v end
        h.manager:sendEvent(Event:new("Gesture", ev)); h.manager:forceRePaint()
    end
    local function quiet()
        for i = #h.manager._window_stack, 1, -1 do
            local w = h.manager._window_stack[i].widget
            if w.text and not screens.windows[w] then h.manager:close(w) end
        end
    end
    local function panel()
        quiet()
        gesture("tap")
        local sheet = h.top()
        assert(sheet.name == "kovelia_sheet", "no panel: " .. tostring(sheet.name or sheet.title))
        return sheet
    end
    local function at(chapter)
        h.wait(function() local p = h.plugin.port(); return p.ready and p:position() and p:position().chapter_id == chapter end, "chapter " .. chapter)
        h.reader()
    end
    local function texts(sheet)
        local out = {}
        for _, row in ipairs(sheet.rows) do out[#out + 1] = row.text end
        return table.concat(out, ",")
    end

    screens:openDetail(ref); h.tap(h.page("作品详情").primary); at("1")
    local sheet = panel()
    assert(sheet.title == "话1" and sheet.caption == "第 1 / 30 话 · 中文 · Sakura", sheet.title .. sheet.caption)
    assert(texts(sheet) == "语言与译源,作品详情与评论,排版设置,回书架", texts(sheet))
    assert(not sheet.button_widgets[1].enabled and sheet.button_widgets[3].enabled and sheet.area.y > h.screen:getHeight() * 0.4)
    for i, b in ipairs(sheet.button_widgets) do
        assert(b.dimen.h >= require("kovelia.core.ui.kit").px(52) and b[1].bordersize > 0, "button " .. i .. " has no outline")
        assert(b.dimen.h == sheet.button_widgets[1].dimen.h and b.dimen.w == sheet.button_widgets[1].dimen.w, "uneven buttons")
    end
    h.tap(sheet.button_widgets[3]); at("2")
    local function pages() return ReaderUI.instance.document:getPageCount() end
    sheet = panel(); h.tap(sheet.button_widgets[1]); at("1")
    assert(pages() > 1, "the fixture needs more than one page")
    assert(ReaderUI.instance.rolling.current_page == 1, "the button leads to the beginning of the previous chapter")
    sheet = panel(); h.tap(sheet.button_widgets[3]); at("2")
    quiet(); ReaderUI.instance.rolling:onGotoPage(1); ReaderUI.instance.rolling:onGotoViewRel(-1); at("1")
    assert(ReaderUI.instance.rolling.current_page == pages(), "a page turn leads to its last page")
    ReaderUI.instance.rolling:onGotoPage(1)
    print("PASS panel: a tap at the bottom, title, position and neighbours")

    -- A look at the newest chapter does not lose the place.
    sheet = panel(); h.tap(sheet.button_widgets[2])
    local toc = h.page("目录")
    toc:goToIndex(toc.positions[30]); h.manager:forceRePaint(); h.tap(toc._entry_of[toc.positions[30]].widget); at("30")
    sheet = panel()
    assert(sheet.rows[1].text == "回到第 1 话" and not sheet.button_widgets[3].enabled, texts(sheet))
    h.pick("回到第 1 话"); at("1")
    sheet = panel(); assert(sheet.rows[1].text == "回到第 30 话"); sheet:close()
    print("PASS panel: back to the chapter a jump left, and forth again")

    panel(); h.pick("语言与译源"); assert(h.top().title == "语言与译源"); h.pick("日文原文")
    local original = require("kovelia.domain.language").original("web").key
    h.wait(function() local p = h.plugin.port(); return p.ready and p.publication and p.publication.profile_key == original end, "original"); at("1")
    sheet = panel(); assert(sheet.caption == "第 1 / 30 话 · 日文原文", sheet.caption)
    h.pick("排版设置"); local host = h.top()
    assert(host ~= sheet and host.config_options, "the host layout menu")
    ReaderUI.instance.config:onCloseConfigMenu()
    gesture("swipe", {direction = "north", distance = 200}); assert(h.top().config_options, "a swipe still opens the host menu")
    ReaderUI.instance.config:onCloseConfigMenu()
    panel(); h.pick("作品详情与评论"); h.page("作品详情"):close(); assert(h.reader())

    ReaderUI.instance.rolling:onGotoPage(2)
    panel(); h.pick("回书架")
    h.wait(function() return not ReaderUI.instance and h.top().title == "书架" and not h.top().loading end, "shelf")
    assert(h.top().tab == "reading" and h.top().lead.book.ref.key == ref.key)
    h.plugin = require("apps/filemanager/filemanager").instance.kovelia

    -- A wenku volume has the host's table of contents and no neighbours.
    assert(app:setLanguageSettings{mode = "zh", translators = {"sakura", "gpt", "youdao"}})
    local wenku = Identity.book("wenku", nil, "64a0000000000000000000a1")
    local view = screens:openDetail(wenku); h.wait(function() return h.top() == view and not view.loading end, "wenku")
    h.tap(view.primary); h.reader()
    sheet = panel(); assert(not sheet.buttons and texts(sheet) == "本卷目录,语言与译源,作品详情与评论,排版设置,回书架", texts(sheet)); sheet:close()
    ReaderUI.instance:onHome()
    h.wait(function() return not ReaderUI.instance end, "closed")
    screens:exit()
    -- Any other book keeps the host's menu.
    local other = os.getenv("KO_HOME") .. "/other.txt"
    local f = io.open(other, "w"); f:write(("外部书\n"):rep(50)); f:close()
    ReaderUI:showReader(other)
    h.wait(function() return ReaderUI.instance and ReaderUI.instance.document.file == other end, "foreign book")
    quiet(); gesture("tap"); assert(h.top().config_options, "foreign book lost its menu")
    ReaderUI.instance.config:onCloseConfigMenu(); ReaderUI.instance:onClose()
    print("PASS panel: language, host layout menu, details, shelf, wenku and foreign books")
end)
