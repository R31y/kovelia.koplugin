local Identity = require("kovelia.domain.identity")
local Language = require("kovelia.domain.language")
local Hash = require("kovelia.core.infra.hash")

return function(t)
    t.test("Identity separates kinds and providers and never lets text reach a path", function()
        local a = Identity.book("web", "syosetu", "n1")
        local b = Identity.book("web", "kakuyomu", "n1")
        local c = Identity.book("wenku", nil, "n1")
        t.ok(a.key ~= b.key and a.key ~= c.key)
        t.eq(a.storage_key, Hash.sha256(a.key))
        t.ok(a.storage_key:match("^%x+$") and #a.storage_key == 64)
        t.eq(c.provider_id, nil)
        t.eq(Identity.pack("ab", "c"), Identity.pack("ab", "c"))
        t.ok(Identity.pack("a", "bc") ~= Identity.pack("ab", "c"), "length prefix keeps components apart")
        t.ok(not pcall(Identity.book, "web", nil, "n1"), "web works need a provider")
        t.ok(not pcall(Identity.book, "web", "syosetu", "a\nb"))
        t.eq(Identity.segment("第一卷/上.epub"), "%E7%AC%AC%E4%B8%80%E5%8D%B7%2F%E4%B8%8A.epub")
        t.eq(Identity.query({{"translations", "sakura"}, {"translations", "gpt"}, {"skip", nil}}),
            "translations=sakura&translations=gpt")
    end)

    t.test("Language settings: strict save, lenient load, site default without baidu", function()
        t.ok(Language.validate({mode = "zh_ja", translators = {"gpt"}}))
        local _, empty = Language.validate({mode = "zh", translators = {}})
        t.eq(empty.code, "EMPTY_TRANSLATORS")
        local _, bad = Language.validate({mode = "jp", translators = {"gpt"}})
        t.eq(bad.code, "INVALID_LANGUAGE")
        local loaded = Language.settings({mode = "zh", translators = {}})
        t.eq(loaded.mode, "zh"); t.eq(table.concat(loaded.translators, ","), "sakura,gpt,youdao")
        local kept = Language.settings({mode = "ja_zh", translators = {"baidu", "gpt", "baidu", "nope"}})
        t.eq(kept.mode, "ja_zh"); t.eq(table.concat(kept.translators, ","), "baidu,gpt")
    end)

    t.test("Language.fromKey rebuilds the profile of a stored key", function()
        local cases = {{"web", {mode = "zh", translators = {"sakura"}}}, {"web", {mode = "zh_ja", translators = {"gpt", "sakura"}}},
            {"web", {mode = "ja_zh", translators = {"baidu", "youdao", "gpt", "sakura"}}}, {"wenku", {mode = "zh", translators = {"youdao", "sakura"}}}}
        for _, c in ipairs(cases) do
            local want = assert(Language.effective(c[2], c[1]))
            local got = Language.fromKey(c[1], want.key)
            t.ok(got and got.key == want.key and got.mode == want.mode and table.concat(got.translators, ",") == table.concat(want.translators, ","),
                c[1] .. " " .. c[2].mode .. " " .. table.concat(c[2].translators, ","))
        end
        local ja = assert(Language.original("web"))
        t.eq(Language.fromKey("web", ja.key).mode, "ja")
        t.eq(Language.fromKey("web", "p1:0000000000000000"), nil)
        t.eq(Language.fromKey("wenku", ja.key), nil, "a key of another kind")
    end)

    t.test("Effective profile: web keeps only available translators, ja drops them", function()
        local settings = {mode = "zh", translators = {"baidu", "sakura", "gpt"}}
        local p = assert(Language.effective(settings, "web", {sakura = true, baidu = true}))
        t.eq(table.concat(p.translators, ","), "baidu,sakura")
        t.eq(p.protocol_mode, "zh")
        local all = assert(Language.effective(settings, "web", nil))
        t.eq(#all.translators, 3)
        local ja = assert(Language.effective({mode = "ja", translators = {"gpt"}}, "web", {}))
        t.eq(#ja.translators, 0); t.eq(ja.protocol_mode, "jp")
        local _, none = Language.effective(settings, "web", {youdao = true})
        t.eq(none.code, "NO_SELECTED_TRANSLATION")
        t.eq(assert(Language.effective({mode = "zh_ja", translators = {"gpt"}}, "web")).protocol_mode, "zh-jp")
        t.eq(assert(Language.effective({mode = "ja_zh", translators = {"gpt"}}, "web")).protocol_mode, "jp-zh")
    end)

    t.test("Effective profile: wenku refuses ja, strips baidu and reports an empty volume", function()
        local _, ja = Language.effective({mode = "ja", translators = {"gpt"}}, "wenku")
        t.eq(ja.code, "WENKU_JA_UNSUPPORTED")
        local _, baidu = Language.effective({mode = "zh", translators = {"baidu"}}, "wenku")
        t.eq(baidu.code, "WENKU_BAIDU_ONLY"); t.eq(baidu.message, "文库不支持百度译文")
        local p = assert(Language.effective({mode = "zh", translators = {"baidu", "gpt", "sakura"}}, "wenku"))
        t.eq(table.concat(p.translators, ","), "gpt,sakura")
        local _, empty = Language.effective({mode = "zh", translators = {"gpt"}}, "wenku", {sakura = true})
        t.eq(empty.code, "NO_VOLUME_TRANSLATION")
    end)

    t.test("Profile keys are stable SHA-256 keys that change with every effective field", function()
        local base = assert(Language.effective({mode = "zh", translators = {"sakura", "gpt"}}, "web"))
        t.ok(base.key:match("^p1:%x+$") and #base.key == 19)
        t.eq(base.key, assert(Language.effective({mode = "zh", translators = {"sakura", "gpt"}}, "web")).key)
        local variants = {
            assert(Language.effective({mode = "zh", translators = {"gpt", "sakura"}}, "web")).key,
            assert(Language.effective({mode = "zh_ja", translators = {"sakura", "gpt"}}, "web")).key,
            assert(Language.effective({mode = "zh", translators = {"sakura", "gpt"}}, "wenku")).key,
            Language.key("web", "zh", {"sakura", "gpt"}, Language.RENDERER + 1),
        }
        local seen = {[base.key] = true}
        for _, key in ipairs(variants) do t.ok(not seen[key], "key collision"); seen[key] = true end
        local counts = Language.availableFromCounts({sakura = 668, gpt = 0, youdao = 3})
        t.ok(counts.sakura and counts.youdao and not counts.gpt and not counts.baidu)
    end)
end
