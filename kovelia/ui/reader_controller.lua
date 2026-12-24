-- Reader integration (ARCHITECTURE 4.5, 4.6, 7): binds one ReaderUI to the shared ReaderPort, turns past
-- the ends of a publication into the neighbouring chapter (opened from the catalog order), prefetches
-- the next chapter once the reader has entered one, and switches language or translators in place.
-- Book data comes with the open request or, for a file opened from KOReader's own history, from the
-- account cache the first time it is needed.
-- Each navigation is an operation: only the current one may clear `busy`, report and open its target,
-- and only while the same publication is still open in this reader. A changed language or translator
-- order is saved once its target file exists; when it cannot be made the reader and the settings stay
-- as they were.
local ReaderPort = require("kovelia.core.koreader.reader_port")
local Reading = require("kovelia.services.reading")
local Identity = require("kovelia.domain.identity")
local Language = require("kovelia.domain.language")
local Toc = require("kovelia.domain.toc")

local Controller = {}
Controller.__index = Controller

local Meta = require("kovelia.domain.novelia_meta")
local NAMES, MODES = Meta.translators, Meta.modes

local function ui_manager() return require("ui/uimanager") end

local function notice(text)
    local ok, Notification = pcall(require, "ui/widget/notification")
    -- Without a source the host drops it: its default filter hides everything but its own bottom menu.
    if ok and Notification.notify then return Notification:notify(text, Notification.SOURCE_ALWAYS_SHOW) end
    ui_manager():show(require("ui/widget/infomessage"):new{text = text, timeout = 4})
end

-- opts: app (Application), port (shared ReaderPort), ui (ReaderUI)
function Controller.new(opts)
    return setmetatable({app = opts.app, port = opts.port, ui = opts.ui, open_screens = opts.open_screens, op = nil, op_seq = 0}, Controller)
end

function Controller:attached()
    return self.port.publication ~= nil and self.port.ui == self.ui
end

-- A new operation: opens requested by earlier ones and not yet handed to KOReader are void.
-- key: what was asked for; asking the same again while it is on its way changes nothing.
function Controller:_begin(key)
    self.op_seq = self.op_seq + 1
    ReaderPort.voidOpens()
    local op = {id = self.op_seq, key = key, nav = ReaderPort.navigate(), pub = self.port.publication, gen = self.port.generation}
    self.op = op
    return op
end

-- The operation still owns the reader: nothing newer started, its publication is still open here, and
-- the reader was not suspended, resumed or closed meanwhile.
function Controller:_live(op)
    return self.op == op and op.nav == ReaderPort.navigation() and self:attached() and self.port.publication == op.pub and self.port.generation == op.gen
        and not self.port.suspended
end

function Controller:_end(op)
    if self.op == op then self.op = nil end
end

-- Waiting for the target of a command (this one, with `key`) that nothing has replaced.
function Controller:_busy(key)
    return self.op ~= nil and self.op.nav == ReaderPort.navigation() and (key == nil or self.op.key == key)
end

function Controller:onReaderReady()
    local doc = self.ui and self.ui.document
    local pub = doc and self.port:findPublication(doc.file)
    if not pub then return false end
    self.port:attach(self.ui, pub)
    self:_hook()
    return true
end

-- Ahead of ReaderStatus so its end-of-book dialog never shows for a Kovelia chapter; CREngine has no
-- beginning-of-book event, so a backward turn on the first page is caught in onGotoViewRel.
function Controller:_hook()
    local ui = self.ui
    if ui.__kovelia_hooked then return end
    ui.__kovelia_hooked = true
    local listener = require("ui/widget/container/widgetcontainer"):new{}
    listener.onEndOfBook = function()
        if not self:attached() or self.port.publication.kind == "wenku" then return false end
        return self:step(1)
    end
    -- Inserted after the ReaderReady dispatch (inserting into ReaderUI while it walks its children would
    -- shift them and deliver the event to this plugin a second time), before the first input.
    local function insert() if ui.document then table.insert(ui, 2, listener) end end
    if type(ui.postReaderReadyCallback) == "table" then ui:registerPostReaderReadyCallback(insert)
    else ui_manager():nextTick(insert) end
    -- The tap that shows the host's bottom menu shows what a serial needs; the layout menu is one line in
    -- it, and still one swipe away. Overriding the method keeps the host's zones and their priorities.
    local config = ui.config
    if config and config.onTapShowConfigMenu then
        local original = config.onTapShowConfigMenu
        config.onTapShowConfigMenu = function(host, ...)
            if host.activation_menu ~= "swipe" and self:attached() and self:openPanel() then return true end
            return original(host, ...)
        end
    end
    local rolling = ui.rolling
    if rolling then
        local original = rolling.onGotoViewRel
        rolling.onGotoViewRel = function(reader, diff, ...)
            local at_start = reader.view.view_mode == "page" and reader.current_page == 1
                or reader.view.view_mode == "scroll" and reader.current_pos == 0
            if diff < 0 and at_start and self:attached() and self.port.publication.kind ~= "wenku" and self:step(-1, true) then
                return true
            end
            return original(reader, diff, ...)
        end
    end
end

-- Book data for the attached publication: in memory, or the cached detail (no network). done(nil) when
-- the publication changed meanwhile.
function Controller:book(done)
    local pub = self.port.publication
    local cached = self.port.context
    -- An offline book's fixed profile belongs to the publication it was built for.
    if cached and not (cached.fixed_profile and pub and cached.fixed_profile.key ~= pub.profile_key) then return done(cached) end
    local ref = pub and Identity.fromKey(pub.book_key)
    if not ref then return done(nil) end
    local function keep(book)
        if self.port.publication ~= pub then return done(nil) end
        if book then self.port.context = book end
        done(book)
    end
    -- Any cached detail, however old; without one, the chapter order kept in the account's volume
    -- state (it outlives the detail cache, which a sync invalidates); the network only when neither exists.
    local function fetch(opts, next_step)
        local function got(book)
            if book or not next_step then return keep(book) end
            next_step()
        end
        if ref.kind == "wenku" then return self.app.catalog:wenkuDetail({novel_id = ref.novel_id}, got, opts) end
        self.app.catalog:webDetail({provider_id = ref.provider_id, novel_id = ref.novel_id}, got, opts)
    end
    fetch({max_age = math.huge, cache_only = true}, function()
        local store = self.app:account()
        local state = ref.kind == "web" and store and store:getTocState(pub.book_key)
        if type(state) == "table" and type(state.volumes) == "table" and #state.volumes > 0 then
            local chapters = {}
            for _, v in ipairs(state.volumes) do
                for _, id in ipairs(v.chapter_ids or {}) do chapters[#chapters + 1] = {id = id} end
            end
            -- Neighbours are looked for under the open book's own profile (rebuilt from its key), the
            -- work's data from a download of the work under that profile when there is one.
            local meta, name = {}, nil
            for _, job in ipairs(store:listJobs(pub.book_key) or {}) do
                local spec = job.spec
                if spec.meta then
                    name = name or Meta.workName(spec.meta)
                    if spec.profile and spec.profile.key == pub.profile_key then
                        meta = spec.meta
                        if Meta.workName(meta) and pub.family_key:sub(1, #(spec.family_key or "") + 1) == (spec.family_key or "") .. "#" then break end
                    end
                end
            end
            if not Meta.workName(meta) then
                name = name or Meta.realTitle(pub.work_title)
                if not name then
                    local progress = store:getProgress(pub.book_key)
                    name = progress and Meta.realTitle(progress.title)
                end
                meta.title_zh = name
            end
            return keep({ref = ref, detail = meta, toc = {chapters = chapters},
                fixed_profile = Language.fromKey(ref.kind, pub.profile_key)})
        end
        if self.app.bus:isNetworkDown() then return keep(nil) end
        fetch({max_age = math.huge})
    end)
end

-- Next (1) or previous (-1) chapter: a jump inside the open file when it holds the catalog neighbour,
-- otherwise another publication. A file that lacks the neighbour (a range packed while a chapter was
-- missing) is not trusted for the order. turned: by a page turn, which goes back to the last page; a
-- command for the previous chapter means its beginning.
function Controller:step(step, turned)
    if not self:attached() then return true end
    local position = self.port:position()
    local from = position and position.chapter_id
    -- The same request is the same way from the same chapter to the same end of the next: pages can be
    -- turned into another chapter while an answer is awaited.
    local at_end = turned and step < 0 or false
    local key = table.concat({"step", step, tostring(from), tostring(at_end)}, ":")
    if self:_busy(key) then return true end
    local inside = self.port:neighbor(step)
    local context = self.port.context
    if inside and context and from then
        local expected = Reading.neighbor(context, from, step)
        if expected and expected ~= inside then inside = nil end
    end
    if inside then
        -- The jump is the newest navigation: an open still on its way for an earlier one is void.
        ReaderPort.navigate()
        ReaderPort.voidOpens()
        self.op = nil
        self.port:gotoChapter(inside)
        return true
    end
    if not from then return false end
    local op = self:_begin(key)
    self:book(function(book)
        if not self:_live(op) then return self:_end(op) end
        if not book then self:_end(op); return notice("没有本书的目录，请从详情页打开下一话。") end
        local target = Reading.neighbor(book, from, step)
        if not target then
            self:_end(op)
            return notice(step > 0 and "已经是最后一话。" or "已经是第一话。")
        end
        self:_open(op, book, target, {at_end = at_end})
    end)
    return true
end

-- Opens a chapter of `book` (under opts.profile, or the saved settings). on_opened runs once the file
-- exists, before it is opened; false from it cancels the open. The newest request wins in ReaderPort
-- (an older one that completes later never switches the document).
-- The book data handed on with publication `pub`: an offline book's fixed profile follows the
-- publication (a language switch opens one of another profile).
local function context_for(book, pub, profile)
    if not (book and book.fixed_profile) or book.fixed_profile.key == pub.profile_key then return book end
    local copy = {}
    for k, v in pairs(book) do copy[k] = v end
    copy.fixed_profile = (profile and profile.key == pub.profile_key) and profile or Language.fromKey(book.ref.kind, pub.profile_key)
    return copy
end

function Controller:_open(op, book, chapter_id, target, opts, on_opened)
    self.app.reading:openChapter(book, chapter_id, opts, function(pub, err)
        if not self:_live(op) then return self:_end(op) end
        self:_end(op)
        if not pub then return self:_failed(book, chapter_id, target, err, opts and opts.candidate) end
        if on_opened and on_opened() == false then return end
        ReaderPort.open(pub, {chapter_id = chapter_id, at_end = target and target.at_end, user = true,
            arrived = target and target.arrived, context = context_for(book, pub, opts and opts.profile)})
    end)
end

-- Saves the settings a switch was made with, once its target exists; false (and a notice) when the
-- save fails, so the reader stays on the current file.
function Controller:_commitSettings(candidate, profile)
    local ok, e = self.app:setLanguageSettings(candidate, nil, profile)
    if not ok then
        notice("阅读设置保存失败：" .. tostring(e and e.message or "未知错误"))
        return false
    end
    return true
end

-- The missing chapter itself (not the chapter on screen) under another first translator.
-- `patch` carries only the user's intent ({first_translator, optional mode}), reconciled against
-- GlobalDB before computing the target profile so a stale mirror cannot overwrite authoritative fields.
function Controller:_retryWith(book, chapter_id, target, patch)
    if not self:attached() then return end
    local candidate, ce = self.app:resolveLanguageChange(patch)
    if not candidate then return notice(ce and ce.message or "读取阅读设置失败") end
    local profile, pe = self.app.reading:profile(book, nil, candidate)
    if not profile then return notice(pe and pe.message or "所选译源不可用") end
    self:_open(self:_begin(), book, chapter_id, target, {profile = profile, candidate = candidate},
        function() return self:_commitSettings(candidate, profile) end)
end

function Controller:openChapter(book, chapter_id, target, opts)
    if not self:attached() then return end
    self:_open(self:_begin(), book, chapter_id, target, opts)
end

local function with_first(settings, name)
    local list = {name}
    for _, t in ipairs(settings.translators) do if t ~= name then list[#list + 1] = t end end
    return {mode = settings.mode, translators = list}
end

-- candidate: the settings the failed open was made with (a language switch in progress), else the
-- saved ones; another translator changes only their order.
function Controller:_failed(book, chapter_id, target, err, candidate)
    if not (err and (err.code == "NO_CHAPTER_TRANSLATION" or err.code == "NO_SELECTED_TRANSLATION")) then
        return notice((err and err.message) or "章节打开失败，请重试。")
    end
    -- Already reading the original: a neighbour without a translation continues in it unasked.
    local pub = self.port.publication
    if not candidate and pub and pub.profile_key == Reading.originalProfile("web").key then
        return self:openChapter(book, chapter_id, target, {profile = Reading.originalProfile("web")})
    end
    local settings = candidate or self.app:languageSettings()
    local dialog
    local buttons = {{{text = "读日文原文", callback = function()
        ui_manager():close(dialog)
        self:openChapter(book, chapter_id, target, {profile = Reading.originalProfile("web")})
    end}}}
    for _, name in ipairs(Language.alternatives(book.detail and book.detail.counts, settings)) do
        buttons[#buttons + 1] = {{text = "改用 " .. (NAMES[name] or name), callback = function()
            ui_manager():close(dialog)
            -- Only carry candidate.mode when this dialog came from an explicit language switch;
            -- otherwise merge first_translator against GlobalDB's authoritative mode & order.
            local patch = {first_translator = name}
            if candidate then patch.mode = candidate.mode end
            self:_retryWith(book, chapter_id, target, patch)
        end}}
    end
    buttons[#buttons + 1] = {{text = "取消", callback = function() ui_manager():close(dialog) end}}
    dialog = require("ui/widget/buttondialog"):new{title = "本话没有所选译源的译文", buttons = buttons}
    ui_manager():show(dialog)
end

-- After a chapter checkpoint: prepare the next chapter while the reader reads this one.
function Controller:afterCheckpoint(kind, position)
    if kind ~= "chapter" or not position.chapter_id or self.app.bus:isNetworkDown() then return end
    self:book(function(book)
        if book then self.app.reading:prefetchNext(book, position.chapter_id) end
    end)
end

-- Language or translator order changed while reading. A web chapter reopens under the new profile at
-- its start; a wenku volume opens in the new translation at its beginning (positions do not carry across
-- translations of a volume). Reconciles against GlobalDB BEFORE computing the target profile so the
-- opened publication, saved preference and prefetch demotion all use the exact same immutable candidate.
-- settings: full settings, or a patch ({mode = ...} / {first_translator = ...}) when `patch` is true.
function Controller:switchLanguage(settings, patch)
    local candidate, ve
    if patch then
        candidate, ve = self.app:resolveLanguageChange(settings)
    else
        local valid
        valid, ve = Language.validate(settings)
        if valid then
            local shown = self.app:languageSettings()
            local changed_mode = settings.mode ~= shown.mode
            local changed_tr = table.concat(settings.translators, ",") ~= table.concat(shown.translators, ",")
            if not self.app._language_checked and (not changed_mode or not changed_tr) then
                local p = {}
                if changed_mode then p.mode = settings.mode end
                if changed_tr then p.translators = {unpack(settings.translators)} end
                candidate, ve = self.app:resolveLanguageChange(p)
            else
                candidate = Language.settings(settings)
            end
        end
    end
    if not candidate then return notice(ve and ve.message or "设置无效") end
    if not self:attached() then return self.app:setLanguageSettings(candidate) end
    local pub = self.port.publication
    local position = self.port:position()
    local chapter = position and position.chapter_id
    local key = table.concat({"language", candidate.mode, table.concat(candidate.translators, ","), chapter or pub.family_key}, ":")
    if self:_busy(key) then return end
    local op = self:_begin(key)
    self:book(function(book)
        if not self:_live(op) then return self:_end(op) end
        if not book then self:_end(op); return notice("没有本书的目录，请从详情页重新打开。") end
        local volume = pub.kind == "wenku" and pub.family_key or nil
        local profile, pe = self.app.reading:profile(book, volume, candidate)
        if not profile then
            self:_end(op)
            return notice((pe and pe.message or "所选语言不可用") .. "，仍在阅读当前版本。")
        end
        local function commit() return self:_commitSettings(candidate, profile) end
        if profile.key == pub.profile_key then self:_end(op); commit(); return end
        if pub.kind ~= "wenku" then
            if not chapter then self:_end(op); commit(); return end
            return self:_open(op, book, chapter, nil, {profile = profile, candidate = candidate}, commit)
        end
        self.app.reading:openWenku(book, volume, {profile = profile, foreground = true}, function(target, err)
            if not self:_live(op) then return self:_end(op) end
            self:_end(op)
            if not target then return notice((err and err.message or "切换失败") .. "，仍在阅读当前译本。") end
            if not commit() then return end
            ReaderPort.open(target, {at_start = true, user = true, context = context_for(book, target, profile)})
            notice("已切换译本，已回到本卷开头。")
        end)
    end)
end

function Controller:openPage(method)
    if not self:attached() or not self.open_screens then return end
    local pub = self.port.publication
    if method == "openToc" and pub.kind == "wenku" then return notice("文库作品没有分话目录。") end
    local ref = Identity.fromKey(pub.book_key)
    if not ref then return end
    local screens = self.open_screens()
    if method == "openToc" then return screens:openToc(ref, self.app.catalog:cachedDetail(ref) or self.port.context) end
    screens[method](screens, ref)
end

function Controller:openToc() self:openPage("openToc") end

-- The chapter being read, its neighbours, and the ways out of it.
function Controller:openPanel()
    if not self:attached() or not self.open_screens then return false end
    local pub, position = self.port.publication, self.port:position()
    local ui = self.ui
    self:book(function(book)
        if not self:attached() or self.port.publication ~= pub then return end
        local from = position and position.chapter_id
        local toc = pub.kind ~= "wenku" and book and book.toc
        local ordinal = toc and from and Toc.ordinalOf(toc, from)
        local title, caption, buttons = pub.title, {}, nil
        local shown = self:_shown()
        if ordinal then
            title = toc.chapters[ordinal].title or title
            caption[1] = "第 " .. ordinal .. " / " .. #toc.chapters .. " 话"
        end
        for _, m in ipairs(MODES) do if m[1] == shown.mode then caption[#caption + 1] = m[2] end end
        if shown.mode ~= "ja" and pub.kind ~= "wenku" then caption[#caption + 1] = NAMES[shown.translators[1]] end
        local function step(n)
            if ordinal and not toc.chapters[ordinal + n] then return nil end
            return function() self:step(n) end
        end
        if pub.kind ~= "wenku" then
            buttons = {{text = "上一话", callback = step(-1)}, {text = "目录", callback = function() self:openToc() end},
                {text = "下一话", primary = true, callback = step(1)}}
        end
        local items = {}
        local left = ordinal and self.app:leftAt(pub.book_key)
        local back = left and Toc.ordinalOf(toc, left)
        if back and math.abs(back - ordinal) > 1 then
            items[1] = {text = "回到第 " .. back .. " 话", value = "跳转前在读", callback = function()
                -- Exchanged once the chapter is there: a failed or cancelled return can be tried again.
                self:openChapter(book, left, {arrived = function() self.app:leftAt(pub.book_key, from) end})
            end}
        end
        if pub.kind == "wenku" and ui.toc then
            items[#items + 1] = {text = "本卷目录", more = true, callback = function() ui.toc:onShowToc() end}
        end
        items[#items + 1] = {text = "语言与译源", more = true, callback = function() self:chooseLanguage() end}
        items[#items + 1] = {text = "作品详情与评论", more = true, callback = function() self:openPage("openDetail") end}
        items[#items + 1] = {text = "排版设置", value = "字号、行距、边距", more = true, callback = function() ui.config:onShowConfigMenu() end}
        items[#items + 1] = {text = "回书架", value = "位置会自动保存", callback = function()
            local screens = self.open_screens()
            if screens.back then screens.back.pages = {{root = true, reopen = function(s) return s:openShelf("reading") end}} end
            ui:onHome()
        end}
        self.open_screens():menu(title, items, table.concat(caption, " · "), buttons)
    end)
    return true
end

-- What the open file is in, which a one-off original or an older download can make differ from the settings.
function Controller:_shown()
    local pub = self.port.publication
    if self.shown_key ~= pub.profile_key then
        self.shown_key, self.shown = pub.profile_key, Language.fromKey(pub.kind == "wenku" and "wenku" or "web", pub.profile_key)
    end
    return self.shown or self.app:languageSettings()
end

-- Both the host radio menus and the Dispatcher use the attached volume's in-memory capabilities.
function Controller:languageItems()
    local pub, context = self.port.publication, self.port.context
    local wenku = pub.kind == "wenku"
    local available
    local shown = self:_shown()
    if wenku and context and context.detail then
        for _, volume in ipairs(context.detail.volumes or {}) do
            if volume.volume_id == pub.family_key and next(volume.counts or {}) then
                available = Language.availableFromCounts(volume.counts)
                break
            end
        end
    end
    local modes, first = {}, {}
    local function choice(text, patch, checked)
        return {text = text, radio = true, checked_func = checked, callback = function()
            if self:attached() and self.port.publication == pub then self:switchLanguage(patch, true) end
        end}
    end
    for _, m in ipairs(MODES) do
        if not wenku or m[1] ~= "ja" then
            modes[#modes + 1] = choice(m[2], {mode = m[1]}, function() return shown.mode == m[1] end)
        end
    end
    for _, name in ipairs(Language.TRANSLATORS) do
        if not wenku or name ~= "baidu" and (not available or available[name]) then
            first[#first + 1] = choice(NAMES[name], {first_translator = name},
                function() return shown.translators[1] == name end)
        end
    end
    return modes, first
end

function Controller:chooseLanguage()
    if not self:attached() or not self.open_screens then return end
    local rows = {}
    for i, choices in ipairs({self:languageItems()}) do
        rows[#rows + 1] = {section = true, text = i == 1 and "切换语言" or "切换译源"}
        for _, item in ipairs(choices) do
            rows[#rows + 1] = {text = item.text, bold = item.checked_func(), value = item.checked_func() and "✓" or nil, callback = item.callback}
        end
    end
    self.open_screens():menu("语言与译源", rows)
end

-- P10: no catalog lookups, screen construction or disk reads until a callback is invoked.
function Controller:menuItems()
    if not self:attached() then return {} end
    local items = {{text = "返回详情", callback = function() self:openPage("openDetail") end}}
    if self.port.publication.kind ~= "wenku" then
        items[#items + 1] = {text = "目录", callback = function() self:openToc() end}
        items[#items + 1] = {text = "上一话", callback = function() self:step(-1) end}
        items[#items + 1] = {text = "下一话", callback = function() self:step(1) end}
    end
    local modes, first = self:languageItems()
    items[#items + 1] = {text = "切换语言", sub_item_table = modes}
    items[#items + 1] = {text = "切换译源", sub_item_table = first}
    items[#items + 1] = {text = "作品评论", callback = function() self:openPage("openComments") end}
    return items
end

function Controller:onPageUpdate() if self:attached() then self.port:moved(self.ui) end end
function Controller:onSuspend() if self:attached() then self.port:suspend() end end
function Controller:onResume() if self:attached() then self.port:resume() end end
function Controller:onCloseDocument()
    if self:attached() then self.port:close() end
    self.op = nil
end
function Controller:onPendingTarget() if self:attached() then self.port:onPendingTarget() end end

Controller.withFirst = with_first
return Controller
