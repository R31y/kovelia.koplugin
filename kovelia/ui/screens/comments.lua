-- The pager targets server pages, not a scrolling list. One compact row per comment; the
-- unabridged text lives in a separate viewer and replies have their own page cursor.
local Rows = require("kovelia.core.ui.rows")
local Util = require("kovelia.core.domain.util")
local K = require("kovelia.core.ui.kit")
local Geom = require("ui/geometry")
local Left = require("ui/widget/container/leftcontainer")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local VerticalGroup = require("ui/widget/verticalgroup")
local Comments = Rows:extend{no_progress_strip = true}

-- Keep all ten entries reachable even in a short landscape viewport.
function Comments:_row(item, inner)
    local h = self:_height()
    local side = math.floor(inner * 0.29)
    local width = inner - side
    local text = VerticalGroup:new{align = "left",
        K.text(item.text, {size = 14, bold = true, width = width - K.px(8)}),
        K.text(item.subtitle, {size = 13, width = width - K.px(8)})}
    local row = HorizontalGroup:new{align = "center", Left:new{dimen = Geom:new{w = width, h = h - K.px(1)}, text},
        K.text(item.value .. " ›", {size = 13, color = K.MUTED, width = side})}
    return K.tap(VerticalGroup:new{align = "left", row, K.rule(inner)}, function() if not self.closed then item.callback() end end)
end
function Comments:_height() return math.max(K.px(44), math.floor(self._body_h / 10)) end

function Comments:needsPager() return self:pageCount() > 1 end
function Comments:pageCount() return self.page_count or 1 end
function Comments:renderBody(width, height)
    local server_page = self.page
    self.page = 1
    local body = Rows.renderBody(self, width, height)
    self.page = server_page
    return body
end
function Comments:goToPage(page)
    page = tonumber(page)
    if not page or self.closed or self.loading then return false end
    page = math.max(1, math.min(self:pageCount(), math.floor(page)))
    if page == self.page then return false end
    self.fetch(page)
    return true
end
function Comments:onNextPage() self:goToPage(self.page + 1); return true end
function Comments:onPrevPage() self:goToPage(self.page - 1); return true end

local function open(screens, ref, root_id, on_close)
    local view, catalog = nil, screens.app.catalog
    local function render(result)
        local rows = {}
        for i, item in ipairs(result.items) do
            local author = item.author ~= "" and item.author or "匿名"
            local body = Util.stripUnsupportedGlyphs(item.content)
            local function full() screens:fullText(author, body) end
            local replies = not root_id and item.reply_count > 0 and ("查看 " .. item.reply_count .. " 条回复")
            rows[i] = {text = author .. " · " .. tostring(item.created_at or ""),
                subtitle = body:gsub("%s+", " "), value = replies or "展开全文", callback = function()
                    if not replies then return full() end
                    screens:menu("评论", {{text = "展开全文", callback = full},
                        {text = replies, callback = function() open(screens, ref, item.id) end}})
                end}
        end
        view.rows, view.page, view.page_count = rows, result.page_index + 1, math.max(1, result.page_count)
        view.empty_text = "暂无评论"
        view:refreshBody()
    end
    local function fetch(page, refresh)
        screens:load(view, function(done, opts)
            opts.max_age = refresh and 0 or catalog.MAX_AGE.comments
            catalog:comments({kind = ref.kind, provider_id = ref.provider_id, novel_id = ref.novel_id,
                page = page - 1, root_id = root_id}, done, opts)
        end, render, {refresh = refresh, local_only = true, retry = function() fetch(page, true) end})
    end
    view = Comments:new{title = root_id and "评论回复" or "作品评论", back = true, fetch = fetch, on_close = on_close,
        empty_text = "正在加载…", actions = {{key = "refresh", text = "刷新", icon = "refresh", callback = function() fetch(view.page, true) end}}}
    screens:showWindow(view)
    fetch(1)
    return view
end

function Comments.open(screens, ref, _, on_close) return open(screens, ref, nil, on_close) end
return Comments
