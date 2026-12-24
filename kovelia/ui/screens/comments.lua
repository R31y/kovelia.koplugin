-- Comments as they are read: the whole text when it is short, its first lines when it is not, and the
-- first replies below it. The list answer already contains every reply, so nothing here is requested twice.
local Rows = require("kovelia.core.ui.rows")
local Util = require("kovelia.core.domain.util")
local Messages = require("kovelia.core.ui.messages")
local K = require("kovelia.core.ui.kit")
local Geom = require("ui/geometry")
local Left = require("ui/widget/container/leftcontainer")
local Right = require("ui/widget/container/rightcontainer")
local Overlap = require("ui/widget/overlapgroup")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local VerticalGroup = require("ui/widget/verticalgroup")
local px = K.px
local Comments = Rows:extend{no_progress_strip = true}
local LINES, REPLIES = 4, 2

local function spread(width, height, left, right)
    return Overlap:new{dimen = Geom:new{w = width, h = height}, allow_mirroring = false,
        Left:new{dimen = Geom:new{w = width, h = height}, left}, Right:new{dimen = Geom:new{w = width, h = height}, right}}
end

local function replyLine(reply, width)
    local name = K.text(reply.author, {size = 13, bold = true, width = math.floor(width * 0.35)})
    local body = K.text(reply.body:gsub("%s+", " "), {size = 13, width = width - name:getSize().w - px(10)})
    return HorizontalGroup:new{align = "center", name, K.hspace(px(10)), body}, body:isTruncated()
end

function Comments:_bodyRow(item, inner, lines)
    local when = K.text(item.value, {size = 12, color = K.MUTED})
    local box = K.box(item.body, {width = inner, size = 15, lines = lines or item.body_lines})
    local cell = VerticalGroup:new{align = "left", K.vspace(px(8)),
        spread(inner, px(20), K.text(item.text, {size = 13, bold = true, width = inner - when:getSize().w - px(12)}), when), box}
    local cut = #box.vertical_string_list > box.lines_per_page
    if #item.replies > 0 then
        local replies = VerticalGroup:new{align = "left"}
        for i = 1, math.min(REPLIES, #item.replies) do
            local line, shortened = replyLine(item.replies[i], inner - px(13))
            replies[i], cut = line, cut or shortened
        end
        cell[#cell + 1] = K.vspace(px(4))
        cell[#cell + 1] = HorizontalGroup:new{align = "center",
            K.rule(px(2), {h = replies:getSize().h}), K.hspace(px(11)), replies}
    end
    -- Only a comment with something left to show can be tapped; measuring the text is what tells.
    local more = {}
    if cut then more[1] = "展开全文" end
    if item.reply_count > REPLIES then more[#more + 1] = "全部 " .. item.reply_count .. " 条回复" end
    item.callback = #more > 0 and item.open or nil
    if item.callback then
        cell[#cell + 1] = K.vspace(px(4))
        cell[#cell + 1] = K.text(table.concat(more, " · ") .. " ›", {size = 13, bold = true, width = inner})
    end
    cell[#cell + 1] = K.vspace(px(8))
    cell[#cell + 1] = K.rule(inner)
    if not item.callback then return cell end
    return K.tap(cell, function() if not self.closed and item.callback then item.callback() end end)
end

local function shown(item, now)
    local body = Util.stripUnsupportedGlyphs(item.content):match("^%s*(.-)%s*$")
    local author = Util.stripUnsupportedGlyphs(item.author)
    return {author = author ~= "" and author or "匿名", body = body ~= "" and body or "［表情］", when = Messages.when(item.created_at, now)}
end

function Comments.open(screens, ref, _, on_close)
    local view, app = nil, screens.app
    local pages, last, fetch = {}, -1, nil
    local function row(item)
        local now = app.clock()
        local comment, replies = shown(item, now), {}
        for i, reply in ipairs(item.replies or {}) do replies[i] = shown(reply, now) end
        local function open()
            local text = {comment.body}
            if #replies > 0 then text[2] = "\n—— " .. #replies .. " 条回复 ——" end
            for _, reply in ipairs(replies) do
                text[#text + 1] = "\n" .. reply.author .. " · " .. reply.when .. "\n" .. reply.body
            end
            screens:fullText(comment.author .. " · " .. comment.when, table.concat(text, "\n"))
        end
        return {text = comment.author, value = comment.when, body = comment.body, body_lines = LINES,
            -- The list carries every reply; the site's own count may lag behind it.
            replies = replies, reply_count = #replies, open = open}
    end
    local function next_page() if not view.loading then fetch(last + 1, false, true) end end
    fetch = function(page, refresh, advance)
        app = screens.app
        screens:load(view, function(done, opts)
            opts.max_age = refresh and 0 or app.catalog.MAX_AGE.comments
            app.catalog:comments({kind = ref.kind, provider_id = ref.provider_id, novel_id = ref.novel_id, page = page}, done, opts)
        end, function(result)
            if page == 0 then pages = {} end
            pages[page], last = result, page
            -- A comment written meanwhile pushes the previous ones onto the next website page.
            local rows, seen, first = {}, {}, nil
            for i = 0, last do
                if i == page then first = #rows + 1 end
                for _, item in ipairs(pages[i].items) do
                    if not seen[item.id] then seen[item.id] = true; rows[#rows + 1] = row(item) end
                end
            end
            view.rows, view.on_next = rows, result.has_more and next_page or nil
            view.empty_text = "还没有评论"
            if page == 0 then view.page = 1 end
            view:setCaption(result.total > 0 and result.total .. " 条" or nil)
            view:refreshBody()
            if advance and rows[first] then view:goToIndex(first) end
        end, {refresh = refresh, local_only = true, retry = function() fetch(page, true, advance) end})
    end
    view = Comments:new{title = "评论", back = true, on_close = on_close, empty_text = "正在加载…",
        actions = {{key = "refresh", text = "刷新", icon = "refresh", callback = function() fetch(0, true) end}}}
    screens:showWindow(view)
    fetch(0)
    return view
end
return Comments
