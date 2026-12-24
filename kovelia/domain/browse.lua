-- List-only copy. Keep the original DTOs intact for detail pages and menus.
local Meta = require("kovelia.domain.novelia_meta")
local Browse = {}

local zh = {
    ["ファンタジー"]="奇幻", ["ホラー"]="恐怖", ["転生"]="转生", ["現代"]="现代", ["ギャグ"]="搞笑",
    ["シリアス"]="严肃", ["冒険"]="冒险", ["ダンジョン"]="迷宫", ["コメディ"]="喜剧", ["チート"]="外挂",
    ["身分差"]="身份差", ["年の差"]="年龄差", ["異世界転移"]="异世界转移", ["ほのぼの"]="温馨",
    ["ハーレム"]="后宫", ["ラブコメ"]="恋爱喜剧", ["異世界転生"]="异世界转生", ["主人公最強"]="主角最强",
    ["電脳世界"]="虚拟世界", ["勘違い"]="误会", ["異世界"]="异世界", ["ヤンデレ"]="病娇", ["学園"]="校园",
    ["オリジナル戦記"]="原创战记", ["性転換"]="性转换", ["スクールラブ"]="校园恋爱", ["バトル"]="战斗",
    ["貴族"]="贵族", ["高校生"]="高中生", ["ダーク"]="黑暗", ["悪役転生"]="反派转生", ["ゲーム"]="游戏",
    ["最強"]="最强", ["冒険・バトル"]="冒险与战斗", ["修羅場"]="修罗场", ["ヒロイン"]="女主角",
    ["ライト文芸"]="轻文学", ["伝奇"]="传奇", ["ヒーロー"]="英雄", ["聖女"]="圣女", ["騎士"]="骑士",
    ["恋愛"]="恋爱", ["スローライフ"]="慢生活", ["ダンジョン攻略"]="迷宫攻略", ["ライトノベル"]="轻小说",
    ["戦国"]="战国", ["戦記"]="战记", ["ハッピーエンド"]="圆满结局", ["オリ主"]="原创主角", ["転生／転移"]="转生／转移", ["クロスオーバー"]="跨界联动", ["成り上がり"]="逆袭", ["配信者"]="主播", ["ガールズラブ"]="百合", ["ボーイズラブ"]="BL", ["残酷な描写あり"]="残酷描写", ["ざまぁ"]="打脸", ["主従"]="主从", ["幼馴染"]="青梅竹马", ["婚約破棄"]="毁弃婚约", ["悪役令嬢"]="反派千金", ["乙女ゲーム"]="乙女游戏", ["ミステリー"]="推理", ["現代日本"]="现代日本",
}

-- A site tag as shown; searching needs the original word.
function Browse.tag(tag) return zh[tag] or tag end

local trim = Meta.trimTitle
function Browse.title(book)
    local original = trim(Meta.workTitle(book))
    local text = original
    while text:find("^【") do
        local rest = text:match("^【.-】%s*(.*)$")
        if not rest then break end
        text = rest
    end
    text = text:gsub("【[Ww][Ee][Bb]版】.*$", ""):gsub("【旧标题】.*$", "")
    while text:find("】$") do
        local main = text:match("^(.*)【.-】$")
        if not main then break end
        text = trim(main)
    end
    text = trim(text):gsub("〜", "～"):gsub("~", "～"):gsub("%s*～%s*", "～"):gsub("～$", "")
    text = trim(text)
    return text ~= "" and text or original
end

local function chapter_count(book)
    local total, counts = book.total, book.counts or {}
    if not total then return end
    local chapters = total .. " 话"
    if not (counts.sakura and counts.gpt and counts.youdao) then return chapters end
    local n = math.max(counts.sakura, counts.gpt, counts.youdao)
    if n == 0 then return "未译 · " .. chapters, {"未译"} end
    if n < total then
        local compact = "已译 " .. n .. "/" .. total
        return "已译 " .. n .. " / " .. chapters, {compact .. " 话", compact, "已译 " .. n .. " 话"}
    end
    return chapters
end

-- What a ranking says about a work, in the words of its site: 54,222pt / 連載中(全18エピソード) / ...
local function ranking(extra)
    if type(extra) ~= "string" then return {} end
    local points = extra:match("^([%d,]+)pt")
    return {points = points and points .. " pt", chapters = tonumber((extra:match("全([%d,]+)エピソード") or ""):gsub(",", ""), 10),
        finished = extra:find("完結済", 1, true) ~= nil, short = extra:find("短編", 1, true) ~= nil}
end

local function grouped(n)
    local s = string.format("%d", n):reverse():gsub("(%d%d%d)", "%1,"):reverse()
    return (s:gsub("^,", ""))
end

-- One line above the title: rank, points and the state. A finished work says so instead of its length.
function Browse.catalog(book)
    local card = {title=Browse.title(book), tags={}, rank=book.rank_index, head=true}
    if book.kind == "wenku" then
        card.caption = (book.volumes_count and (book.volumes_count .. " 卷 · ") or "") .. (book.title_jp or "")
        return card
    end
    for _, tag in ipairs(book.keywords or {}) do
        if tag ~= "オリジナル" and tag ~= "" then card.tags[#card.tags+1] = zh[tag] or tag end
    end
    local kind, said = book.type or "", card.rank and ranking(book.extra) or {}
    -- A ranking counts the points of its period, other lists show all of them (looked up afterwards).
    card.left = card.rank and (said.points or "") or book.points and grouped(book.points) .. " pt" or ""
    -- The site has not fetched every ranked work: without a count there is nothing to say about translations.
    local total = (book.total or 0) > 0 and book.total or not card.rank and book.total or nil
    local counts = book.counts or {}
    local untranslated = total and counts.sakura and counts.gpt and counts.youdao
        and math.max(counts.sakura, counts.gpt, counts.youdao) == 0
    if said.finished or kind:find("完结", 1, true) then
        card.badge, card.right = "完结", untranslated and "未译" or nil
    elseif said.short or kind:find("短篇", 1, true) then
        card.right = (untranslated and "未译 · " or "") .. "短篇"
    elseif total then card.right, card.short_right = chapter_count(book)
    elseif said.chapters then card.right = said.chapters .. " 话" end
    return card
end

function Browse.shelf(book, tab)
    local volume = book.kind == "wenku"
    local n = volume and book.volume_index or book.ordinal
    local total = volume and book.volumes_count or book.total
    local unit = volume and " 卷" or " 话"
    local card = {title=Browse.title(book), cover=volume}
    if tab == "follow" then
        card.left = n and ("读到第 " .. n .. " 话") or book.progress and "读到 —" or "未读"
    elseif book.site_only then card.left = "网站记录"
    elseif volume and (book.volume_label or book.progress) then
        -- Volumes are named, not counted: side stories and bonus files share the list.
        local label = book.volume_label or "在读"
        card.left = label .. (total and " · 共 " .. total .. unit or "")
        card.short_left = {label}
        card.progress = book.ratio
    elseif n or book.progress then
        card.left = string.format("第 %s / %s%s", n or "—", total or "—", unit)
        local compact = (n or "—") .. "/" .. (total or "—")
        card.short_left = {"第 " .. compact .. unit, compact .. unit, compact}
        card.progress = book.ratio or (n and total and total > 0 and n / total or nil)
    else card.left = "未读" end
    if tab == "downloaded" then
        card.right = book.storage
        if book.archived_count then card.short_right = {"保留 " .. book.archived_count} end
    elseif tab ~= "follow" and not n and not book.progress then
        if total then card.right = total .. unit end
    elseif book.new_k and book.new_k > 0 then card.badge = "新 " .. book.new_k
    elseif card.progress then card.right = math.floor(card.progress * 100) .. "%"
    end
    return card
end

return Browse
