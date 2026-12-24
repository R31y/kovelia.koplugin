local Volume = require("kovelia.domain.volume")

-- File names as the site returned them on 2026-12-23, in its order.
local function labels(title, ids)
    local volumes, out = {}, {}
    for i, id in ipairs(ids) do volumes[i] = {volume_id = id} end
    for i, v in ipairs(Volume.arrange(volumes, title)) do out[i] = v.label end
    return table.concat(out, "|"), volumes
end

return function(t)
    t.test("Volume.arrange orders uploaded files by their number, side stories after the series", function()
        local got, volumes = labels("Only Sense Online　―オンリーセンス・オンライン―", {
            "[アロハ 座長] Only Sense Online 18　―オンリーセンス・オンライン―.epub",
            "[アロハ 座長] Only Sense Online 白銀の女神 3　―オンリーセンス・オンライン―.epub",
            "[アロハ 座長] Only Sense Online 3 ―オンリーセンス・オンライン―〈ファンタジア文庫電子応援店限定版〉.epub",
            "Only Sense Online 25　―オンリーセンス・オンライン― [5851e092].epub",
            "[アロハ 座長] Only Sense Online 1 ―オンリーセンス・オンライン― .epub",
            "[アロハ 座長] Only Sense Online 白銀の女神 ─オンリーセンス・オンライン─〈電子特別版〉.epub"})
        t.eq(got, "第 1 卷|第 3 卷|第 18 卷|第 25 卷|白銀の女神|白銀の女神 3")
        t.eq(volumes[3].volume_id, "[アロハ 座長] Only Sense Online 18　―オンリーセンス・オンライン―.epub", "ids stay as the site sent them")
        t.eq(Volume.labelOf({volumes = volumes}, volumes[3].volume_id), "第 18 卷")
    end)
    t.test("Volume.arrange joins a katakana spelling of the title that fills the gap", function()
        t.eq((labels("穏やか貴族の休暇のすすめ。", {"穏やか貴族の休暇のすすめ。21【電子書籍限定書き下ろしSS付き】.epub",
            "オダヤカキゾクノキュウカノススメ011オダヤカキゾクノキュウカノススメ.epub",
            "穏やか貴族の休暇のすすめ。15【電子書籍限定書き下ろしSS付き】 (TOブックスラノベ) - 岬.epub",
            "[岬] 穏やか貴族の休暇のすすめ。.epub", "[岬] 穏やか貴族の休暇のすすめ。２.epub",
            "穏やか貴族の休暇のすすめ。短編集３ [00182a07].epub"})), "第 1 卷|第 2 卷|第 11 卷|第 15 卷|第 21 卷|短編集3")
    end)
    t.test("Volume.arrange does not take a number of the title for the volume", function()
        t.eq((labels("男女比１：３０の貞操逆転世界で", {"男女比１：３０の貞操逆転世界で_2.epub", "男女比１：３０の貞操逆転世界で１【特典】.epub"})),
            "第 1 卷|第 2 卷")
        t.eq((labels("1LDK、そして2JK。", {"1LDK、そして2JK。.epub"})), "全一卷")
        t.eq((labels("別の題名", {"1LDK、そして2JK。3.epub", "1LDK、そして2JK。2.epub"})), "第 2 卷|第 3 卷")
    end)
    t.test("Volume.arrange separates bonus stories, parts, kanji numbers and decomposed kana", function()
        t.eq((labels("組織の宿敵", {"『組織の宿敵４』BOOK☆WALKER限定書き下ろしショートストーリー [b749ba0a].epub", "組織の宿敵４.epub", "組織の宿敵.epub"})),
            "第 1 卷|第 4 卷|第 4 卷 特典")
        t.eq((labels("恋の予言", {"恋の予言（下） (エンジェライト文庫) - 氷雨そら.epub", "恋の予言（上） (エンジェライト文庫) - 氷雨そら.epub"})), "上卷|下卷")
        t.eq((labels("测试文库JP", {"第二卷.txt", "第十一卷.epub", "第一卷.epub"})), "第 1 卷|第 2 卷|第 11 卷")
        t.eq((labels("八男でしょう", {"八男て\227\130\153しょう 5.epub", "八男でしょう 4.epub"})), "第 4 卷|第 5 卷")
    end)
    t.test("Volume.arrange reads 第2巻, 第２巻 and 第二巻 as the same series", function()
        t.eq((labels("作品", {"作品 第2巻.epub", "作品.epub"})), "第 1 卷|第 2 卷")
        t.eq((labels("作品", {"作品 第二巻.epub", "作品 第1巻.epub"})), "第 1 卷|第 2 卷")
        t.eq((labels("作品", {"作品 第１１巻.epub", "作品 第三卷.epub", "作品 2.epub", "作品 第 1 巻.epub"})), "第 1 卷|第 2 卷|第 3 卷|第 11 卷")
        t.eq((labels("作品", {"作品 下巻.epub", "作品 上巻.epub"})), "上卷|下卷")
        t.eq((labels("作品", {"『作品３』ショートストーリー.epub", "『作品』ショートストーリー.epub", "『作品１』ショートストーリー.epub", "作品 1.epub"})),
            "第 1 卷|第 1 卷 特典|第 3 卷 特典|特典")
        local got, volumes = labels("作品", {"作品 第1巻 購入特典SS.epub", "作品.epub", "作品 2.epub"})
        t.eq(got, "第 1 卷|第 2 卷|第 1 卷 特典"); t.eq(volumes[1].volume_id, "作品.epub")
        got, volumes = labels("作品", {"作品 2 電子特典SS付き.epub", "作品 1 書き下ろしショートストーリー付き.epub"})
        t.eq(got, "第 1 卷|第 2 卷"); t.eq(volumes[2].volume_id, "作品 2 電子特典SS付き.epub")
        got, volumes = labels("作品", {"下巻.epub", "中巻.epub", "上巻.epub"})
        t.eq(got, "上卷|中卷|下卷"); t.eq(volumes[1].volume_id, "上巻.epub")
        t.eq((labels("転生特典", {"転生特典 2.epub", "転生特典.epub"})), "第 1 卷|第 2 卷")
        t.eq((labels("雲の上", {"雲の上 2.epub", "雲の上.epub"})), "第 1 卷|第 2 卷")
    end)
    t.test("Volume.ratio counts finished volumes and the read part of the current one", function()
        t.eq(Volume.ratio(1, 1, {percent = 0.25}), 0.25); t.eq(Volume.ratio(3, 4, {percent = 0.5}), 0.625)
        t.eq(Volume.ratio(1, 1, {}), 0); t.eq(Volume.ratio(2, 4), 0.25); t.eq(Volume.ratio(4, 4, {percent = 1}), 1)
    end)
    t.test("Volume.arrange never invents a number", function()
        t.eq((labels("アンチヒーロー", {"アンチヒーロー3 東方大征伐.epub", "アンチヒーロー　常勝無双の反逆者.epub"})), "常勝無双の反逆者|第 3 卷")
        t.eq((labels("花鳥風月", {"雪色吐息.epub", "永远虹路.epub"})), "雪色吐息|永远虹路")
        t.eq((labels("作品", {"作品 2 旧版.epub", "作品 2 新版.epub"})), "作品 2 旧版|作品 2 新版")
        t.eq((labels(nil, {"x.epub"})), "x"); t.eq((labels("", {"【】.epub"})), "【】.epub"); t.eq((labels("a", {})), "")
    end)
end
