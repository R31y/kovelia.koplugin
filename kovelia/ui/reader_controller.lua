-- Reader integration (ARCHITECTURE 4.5, 7): binds one ReaderUI to the shared ReaderPort, turns past the
-- ends of a publication into the neighbouring chapter (opened from the catalog order), prefetches
-- the next chapter once the reader has entered one, and switches language or translators in place.
-- Book data comes with the open request or, for a file opened from KOReader's own history, from the
-- account cache the first time it is needed.
local ReaderPort = require("kovelia.core.koreader.reader_port")
local Reading = require("kovelia.services.reading")
local Identity = require("kovelia.domain.identity")

local Controller = {}
Controller.__index = Controller

local function ui_manager() return require("ui/uimanager") end

local function notice(text)
    ui_manager():show(require("ui/widget/infomessage"):new{text = text, timeout = 4})
end

-- opts: app (Application), port (shared ReaderPort), ui (ReaderUI)
function Controller.new(opts)
    return setmetatable({app = opts.app, port = opts.port, ui = opts.ui, busy = false}, Controller)
end

function Controller:attached()
    return self.port.publication ~= nil and self.port.ui == self.ui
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
    -- Inserted after the ReaderReady dispatch: inserting into ReaderUI while it walks its children would
    -- shift them and deliver the event to this plugin a second time.
    ui_manager():nextTick(function() if ui.document then table.insert(ui, 2, listener) end end)
    local rolling = ui.rolling
    if rolling then
        local original = rolling.onGotoViewRel
        rolling.onGotoViewRel = function(reader, diff, ...)
            local at_start = reader.view.view_mode == "page" and reader.current_page == 1
                or reader.view.view_mode == "scroll" and reader.current_pos == 0
            if diff < 0 and at_start and self:attached() and self.port.publication.kind ~= "wenku" and self:step(-1) then
                return true
            end
            return original(reader, diff, ...)
        end
    end
end

-- Book data for the attached publication: in memory, or the cached detail (no network).
function Controller:book(done)
    if self.port.context then return done(self.port.context) end
    local pub = self.port.publication
    local ref = pub and Identity.fromKey(pub.book_key)
    if not ref then return done(nil) end
    local function keep(book)
        if book and self.port.publication == pub then self.port.context = book end
        done(book)
    end
    if ref.kind == "wenku" then
        return self.app.catalog:wenkuDetail({novel_id = ref.novel_id}, keep, {max_age = math.huge})
    end
    self.app.catalog:webDetail({provider_id = ref.provider_id, novel_id = ref.novel_id}, keep, {max_age = math.huge})
end

-- Next (1) or previous (-1) chapter: inside the open file a jump, otherwise another publication.
function Controller:step(step)
    if not self:attached() or self.busy then return true end
    local inside = self.port:neighbor(step)
    if inside then
        self.port:gotoChapter(inside)
        return true
    end
    local position = self.port:position()
    local from = position and position.chapter_id
    if not from then return false end
    self.busy = true
    self:book(function(book)
        if not book then self.busy = false; notice("没有本书的目录，请从详情页打开下一话。"); return end
        local target = Reading.neighbor(book, from, step)
        if not target then
            self.busy = false
            notice(step > 0 and "已经是最后一话。" or "已经是第一话。")
            return
        end
        self:openChapter(book, target, {at_end = step < 0})
    end)
    return true
end

-- Opens a chapter of `book` under the current settings; reports a missing translation with the
-- choice to read the original.
function Controller:openChapter(book, chapter_id, target, opts)
    self.busy = true
    self.app.reading:openChapter(book, chapter_id, opts, function(pub, err)
        self.busy = false
        if not pub then return self:_failed(book, chapter_id, target, err) end
        ReaderPort.open(pub, {chapter_id = chapter_id, at_end = target and target.at_end, user = true, context = book})
    end)
end

function Controller:_failed(book, chapter_id, target, err)
    if err and err.code == "NO_CHAPTER_TRANSLATION" then
        local ConfirmBox = require("ui/widget/confirmbox")
        ui_manager():show(ConfirmBox:new{text = "本话没有所选译源的译文。\n可以阅读日文原文，或在设置中改用其他译源。",
            ok_text = "读日文原文", cancel_text = "取消",
            ok_callback = function() self:openChapter(book, chapter_id, target, {allow_original = true}) end})
        return
    end
    notice((err and err.message) or "章节打开失败，请重试。")
end

-- After a chapter checkpoint: prepare the next chapter while the reader reads this one.
function Controller:afterCheckpoint(kind, position)
    if kind ~= "chapter" or not position.chapter_id or self.app.bus:isNetworkDown() then return end
    self:book(function(book)
        if book then self.app.reading:prefetchNext(book, position.chapter_id) end
    end)
end

-- Language or translators changed while reading (ARCHITECTURE 4.5). A web chapter reopens under the
-- new profile at its start. A wenku volume opens in the new translation at its beginning (positions do
-- not carry across translations of a volume). Whatever cannot be made leaves the open file as it is.
function Controller:switchLanguage(settings)
    local ok, e = self.app:setLanguageSettings(settings)
    if not ok then return notice(e and e.message or "设置无效") end
    if not self:attached() then return end
    local pub = self.port.publication
    local position = self.port:position()
    local chapter = position and position.chapter_id
    self:book(function(book)
        if not book then return notice("没有本书的目录，请从详情页重新打开。") end
        self.app.reading:profileChanged(book)
        if pub.kind == "wenku" then return self:_switchVolume(book, pub) end
        if chapter then self:openChapter(book, chapter, nil) end
    end)
end

function Controller:_switchVolume(book, pub)
    local profile, pe = self.app.reading:profile(book)
    if not profile then return notice((pe and pe.message or "所选语言不可用") .. "，仍在阅读当前译本。") end
    if profile.key == pub.profile_key then return end
    self.busy = true
    self.app.reading:openWenku(book, pub.family_key, {profile = profile}, function(target, err)
        self.busy = false
        if not target then return notice((err and err.message or "切换失败") .. "，仍在阅读当前译本。") end
        ReaderPort.open(target, {user = true, context = book})
        notice("已切换译本，已回到本卷开头。")
    end)
end

local MODES = {{"zh", "中文"}, {"zh_ja", "中文 + 日文对照"}, {"ja_zh", "日文 + 中文对照"}, {"ja", "日文原文"}}

-- Reader menu (P10: built from memory — the attached publication and the cached settings).
function Controller:menuItems()
    local items = {
        {text = "上一话", enabled_func = function() return self:attached() end, callback = function() self:step(-1) end},
        {text = "下一话", enabled_func = function() return self:attached() end, callback = function() self:step(1) end},
    }
    local modes = {}
    for _, m in ipairs(MODES) do
        modes[#modes + 1] = {text = m[2], radio = true,
            checked_func = function() return self.app:languageSettings().mode == m[1] end,
            callback = function()
                local s = self.app:languageSettings()
                self:switchLanguage({mode = m[1], translators = s.translators})
            end}
    end
    items[#items + 1] = {text = "阅读语言", sub_item_table = modes, separator = true}
    return items
end

function Controller:onPageUpdate() if self:attached() then self.port:moved(self.ui) end end
function Controller:onSuspend() if self:attached() then self.port:suspend() end end
function Controller:onResume() if self:attached() then self.port:resume() end end
function Controller:onCloseDocument() if self:attached() then self.port:close() end end
function Controller:onPendingTarget() if self:attached() then self.port:onPendingTarget() end end

return Controller
