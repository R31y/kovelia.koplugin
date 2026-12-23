-- Display metadata and wire values shared by the reader, filters and catalog. Colors are palette
-- names, not host objects: the domain must also load in a worker without a screen.
local Meta = {}

Meta.providers = {"kakuyomu", "syosetu", "novelup", "hameln", "pixiv", "alphapolis"}
local function source(id, name, label, mark, bg, band, band_ink, ink)
    return {id = id, name = name, label = label, mark = mark, bg = bg or "light", band = band or bg or "light",
        band_ink = band_ink or "black", ink = ink or "black", rule = not band}
end
Meta.sources = {
    syosetu = source("syosetu", "小説家になろう", "成为小说家吧", "な", "white", "black", "white"),
    kakuyomu = source("kakuyomu", "カクヨム", "Kakuyomu", "カ", "dark", "white", "black", "white"),
    hameln = source("hameln", "ハーメルン", "Hameln", "ハ", "gray"),
    novelup = source("novelup", "ノベルアップ+", "Novelup", "ノ"),
    pixiv = source("pixiv", "pixiv", "Pixiv", "P"),
    alphapolis = source("alphapolis", "アルファポリス", "Alphapolis", "ア"),
}
Meta.wenku = source("wenku", "文库", "文库", "文")
Meta.filters = {
    web = {
        providers = Meta.providers,
        type = {[0] = "全部", "连载中", "已完结", "短篇"},
        level = {[0] = "全部", "一般向", "R18"},
        translate = {[0] = "全部", "GPT3", "Sakura"},
        sort = {[0] = "更新", "点击", "相关"},
        defaults = {providers = Meta.providers, type = 0, level = 1, translate = 0, sort = 0},
        search_sort = 2, guest_level = 1, guest_note = "游客只能查看一般向作品",
    },
    wenku = {
        level = {[0] = "全部", "轻小说", "轻文学", "文学", "非小说", "R18男性向", "R18女性向"},
        defaults = {level = 0}, guest_max_level = 4, guest_note = "游客无法查看成人向作品",
    },
}

-- Catalog pages always start at zero. The route translates the first site's page number.
Meta.ranks = {
    {provider_id = "syosetu", page_base = 1, page_note = "上游页码从 1 开始",
        type = {"流派", "综合", "异世界转生/转移"},
        genre = {
            ["流派"] = {"恋爱：异世界", "恋爱：现实世界", "幻想：高幻想", "幻想：低幻想", "文学：纯文学", "文学：人性剧",
                "文学：历史", "文学：推理", "文学：恐怖", "文学：动作", "文学：喜剧", "科幻：VR游戏", "科幻：宇宙",
                "科幻：空想科学", "科幻：惊悚", "其他：童话", "其他：诗", "其他：散文", "其他：其他"},
            ["异世界转生/转移"] = {"恋爱", "幻想", "文学/科幻/其他"},
        },
        range = {"每日", "每周", "每月", "季度", "每年", "总计"}, status = {"全部", "短篇", "连载", "完结"}},
    {provider_id = "kakuyomu", single_page = true, page_note = "仅一页",
        genre = {"综合", "异世界幻想", "现代幻想", "科幻", "恋爱", "浪漫喜剧", "现代戏剧", "恐怖", "推理", "散文·纪实",
            "历史·时代·传奇", "创作论·评论", "诗·童话·其他"},
        range = {"每日", "每周", "每月", "每年", "总计"}, status = {"全部", "长篇", "短篇"}},
}
Meta.translators = {sakura = "Sakura", gpt = "GPT", youdao = "有道", baidu = "百度"}
Meta.modes = {{"zh", "中文"}, {"zh_ja", "中文 + 日文对照"}, {"ja_zh", "日文 + 中文对照"}, {"ja", "日文原文"}}

-- Neither access path reads host overrides or strips subtitles like the rasterized title page.
function Meta.trimTitle(value)
    return (value or ""):gsub("　", " "):gsub(" ", " "):gsub("[%c]+", " "):match("^%s*(.-)%s*$")
end

function Meta.realTitle(value)
    if type(value) ~= "string" then return end
    local trimmed = Meta.trimTitle(value)
    if trimmed ~= "" and trimmed ~= "未命名作品" then return value end
end

function Meta.workName(item)
    local d = item.detail or item
    return Meta.realTitle(d.title_zh) or Meta.realTitle(d.title_jp) or Meta.realTitle(d.title)
end

-- Only presentation may synthesize a name for an unknown work.
function Meta.workTitle(item)
    return Meta.workName(item) or "未命名作品"
end

function Meta.editionTitle(name, part)
    return name and (name .. " — " .. part) or part
end

function Meta.publicationTitle(pub)
    return pub.title or ""
end

return Meta
