-- Closing a book: back to the Kovelia page it was opened from, never into Kovelia's own storage.
dofile(os.getenv("KOVELIA_SOURCE_DIR") .. "/spec/helpers/ui_native.lua").run(function(h)
    local FileManager = require("apps/filemanager/filemanager")
    local ReaderUI = require("apps/reader/readerui")
    local lfs = require("libs/libkoreader-lfs")
    local screens, app = h.screens, h.app
    local books = os.getenv("KO_HOME") .. "/mybooks"
    lfs.mkdir(books); lfs.mkdir(books .. "/sub")
    assert(app:setUiPref("prefetch_count", 0))
    h.ctl{op = "paged_catalog"}
    screens:exit()
    FileManager:showFiles(books)
    -- Browsing does not update "lastdir"; the folder on screen is what must come back.
    FileManager.instance.file_chooser:changeToPath(books .. "/sub")
    h.plugin = FileManager.instance.kovelia

    local function titles()
        local out = {}
        for _, entry in ipairs(h.manager._window_stack) do
            if screens.windows[entry.widget] then out[#out + 1] = tostring(entry.widget.title) end
        end
        return table.concat(out, ">")
    end
    -- Host plugins greet a new profile with their own messages.
    local function quiet()
        for i = #h.manager._window_stack, 1, -1 do
            local w = h.manager._window_stack[i].widget
            if w.text and not screens.windows[w] then h.manager:close(w) end
        end
    end
    local function closed(expected, label, dir)
        h.wait(function() return not ReaderUI.instance and FileManager.instance and titles() == expected end, label .. ": " .. expected)
        h.wait(function() return not h.top().loading end, label)
        assert(FileManager.instance.file_chooser.path == (dir or books .. "/sub"), FileManager.instance.file_chooser.path)
        assert(not h.plugin.ownsFile(G_reader_settings:readSetting("lastdir") .. "/x"))
        quiet()
        h.plugin = FileManager.instance.kovelia
        return h.top()
    end
    local function read(button)
        h.tap(button)
        return h.reader()
    end

    -- Opened by the host before anything was read: still the shelf.
    local function file_of(id)
        local work = h.call(function(cb) app.catalog:freshDetail(require("kovelia.domain.identity").book("web", "hameln", id), cb) end)
        return h.call(function(cb) app.reading:openChapter(work, "1", {}, cb) end).path
    end
    ReaderUI:showReader(file_of("1040")); h.reader():onHome()
    -- The host remembers the folder it last opened a book from, not the one on screen.
    closed("书架", "no history", books); screens:exit()
    FileManager.instance.file_chooser:changeToPath(books .. "/sub")

    -- Third page of a website list, then the work: both come back, the list without a request.
    quiet()
    h.plugin:onKoveliaOpen()
    local list = screens:openDiscover("web"); h.page("发现")
    for _ = 1, 2 do
        local before = list.page
        list:onNextPage(); h.wait(function() return list.page > before and not list.loading end, "next list page")
    end
    local page, first, count = list.page, list.cells[1].book.ref.key, #list.books
    h.tap(list.cells[3])
    local view = h.page("作品详情")
    local ref = view.book.ref
    local reader = read(view.primary)
    -- Crossing chapters replaces the document, not the way back.
    reader.kovelia:controller():step(1)
    h.wait(function() local p = h.plugin.port(); return p.ready and p:position() and p:position().chapter_id == "2" end, "second chapter")
    reader = ReaderUI.instance
    reader.rolling:onGotoPage(2)
    h.ctl{op = "clear_log"}
    reader:onHome()
    view = closed("发现>作品详情", "home")
    assert(view.book.ref.key == ref.key and view.current == 2)
    for _, req in ipairs(h.log()) do assert(req.path ~= "/api/novel", "the list was requested again") end
    view:close()
    list = h.top()
    assert(list.title == "发现" and list.page == page and list.cells[1].book.ref.key == first and #list.books == count,
        "list position " .. tostring(list.page))
    list:onNextPage(); h.wait(function() return list.page == page + 1 and not list.loading end, "the list still continues")
    print("PASS return: list page and detail after crossing chapters, no list request")

    -- Loading the same document again (a changed setting) is not another book.
    view = screens:openDetail(ref); h.page("作品详情")
    read(view.primary):reloadDocument()
    h.wait(function() return ReaderUI.instance and h.plugin.port().ready end, "reloaded")
    ReaderUI.instance:onHome(); view = closed("发现>作品详情", "reloaded"); view:close()

    -- The menu's file browser button, from the catalog.
    view = screens:openDetail(ref); h.page("作品详情")
    h.tap(view.buttons.toc)
    local toc = h.page("目录")
    reader = read(toc._entry_of[toc.positions[1]].widget)
    for _, tab in pairs(reader.menu.menu_items) do
        if type(tab) == "table" and tab.icon == "appbar.filebrowser" then tab.callback(); break end
    end
    closed("发现>作品详情>目录", "menu")
    print("PASS return: the file browser button leads to the catalog it was opened from")

    -- Search results.
    screens:openSearch("web")
    h.wait(function() return h.input() end, "search input")
    local input = h.input(); input:setInputText("测试"); input.button_table:getButtonById("submit").callback()
    h.wait(function() return h.top().title == "测试" and not h.top().loading end, "results")
    h.tap(h.top().cells[1]); read(h.page("作品详情").primary):onHome()
    view = closed("发现>作品详情>目录>测试>作品详情", "search")
    view:close(); assert(h.top().title == "测试" and #h.top().cells > 0)
    screens:exit()

    -- Opened by the host itself: the shelf.
    local store = app:account()
    local path = assert(store:listPublications(ref.key)[1]).path
    ReaderUI:showReader(path); h.reader():onHome()
    closed("书架", "host history")
    -- Another book chosen in the host's own history does not lead back to where the first came from.
    screens:exit(); screens:openDiscover("web"); h.page("发现"); screens:openDetail(ref)
    read(h.page("作品详情").primary)
    path = file_of("1041"); ReaderUI.instance:switchDocument(path)
    h.wait(function() return ReaderUI.instance and ReaderUI.instance.document.file == path and h.plugin.port().ready end, "host switch")
    ReaderUI.instance:onHome(); closed("书架", "host switched books")
    -- Signing in while reading leaves nothing of the previous page.
    screens:exit()
    h.plugin:onKoveliaOpen(); view = screens:openDetail(ref); h.page("作品详情")
    read(view.primary)
    local source = screens.back; assert(source)
    screens:openSettings(); h.page("我的"); h.pick("未登录"); h.login(); screens:exit()
    assert(screens.back == source and source.account ~= app.session:accountKey())
    ReaderUI.instance:onHome()
    closed("书架", "account changed")
    print("PASS return: search results, host history and a changed account")

    -- Someone else's book: the host's own behavior.
    screens:exit()
    local other = books .. "/other.txt"
    local f = io.open(other, "w"); f:write("外部书\n"); f:close()
    ReaderUI:showReader(other)
    h.wait(function() return ReaderUI.instance and ReaderUI.instance.document.file == other end, "foreign book")
    assert(not rawget(ReaderUI.instance, "showFileManager"))
    ReaderUI.instance:onHome()
    h.wait(function() return not ReaderUI.instance and FileManager.instance end, "foreign book closed")
    assert(FileManager.instance.file_chooser.path == books and titles() == "")
    FileManager.instance:onClose()
    print("PASS return: a foreign book closes to its own folder")
end)
