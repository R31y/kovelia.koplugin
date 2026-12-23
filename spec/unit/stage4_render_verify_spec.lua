-- Stage 4: chapter rendering per profile (ARCHITECTURE 4.2) and wenku verification on real files.
local Render = require("kovelia.adapters.novelia.chapter_render")
local Verify = require("kovelia.adapters.novelia.wenku_verify")
local Epub = require("kovelia.core.infra.epub_writer")
local Zlib = require("kovelia.core.infra.zlib_stream")
local lfs = require("lfs")

local tmp = (os.getenv("KOVELIA_TEST_TMP") or ".work/unit-native") .. "/stage4-" .. os.time() .. "-" .. math.floor(os.clock() * 1e6)
local function mkdirs(path)
    local acc = path:sub(1, 1) == "/" and "" or "."
    for part in path:gmatch("[^/]+") do acc = acc .. "/" .. part; lfs.mkdir(acc) end
end
local function write(path, data) local f = assert(io.open(path, "wb")); f:write(data); f:close() end
local function slurp(path) local f = assert(io.open(path, "rb")); local d = f:read("*a"); f:close(); return d end

-- A STORE zip with arbitrary member names, to build archives the EPUB writer refuses to produce.
local function u16(n) return string.char(n % 256, math.floor(n / 256) % 256) end
local function u32(n) return u16(n % 65536) .. u16(math.floor(n / 65536)) end
local function raw_zip(members)
    local out, dir, offset = {}, {}, 0
    for _, m in ipairs(members) do
        local crc = m.crc or Zlib.crc32(0, m.data)
        local head = "PK\3\4" .. u16(20) .. u16(0) .. u16(0) .. u16(0) .. u16(33) .. u32(crc) .. u32(#m.data)
            .. u32(#m.data) .. u16(#m.name) .. u16(0) .. m.name
        dir[#dir + 1] = "PK\1\2" .. u16(20) .. u16(20) .. u16(0) .. u16(0) .. u16(0) .. u16(33) .. u32(crc)
            .. u32(#m.data) .. u32(#m.data) .. u16(#m.name) .. u16(0) .. u16(0) .. u16(0) .. u16(0) .. u32(0)
            .. u32(offset) .. m.name
        out[#out + 1] = head .. m.data
        offset = offset + #head + #m.data
    end
    local cd = table.concat(dir)
    return table.concat(out) .. cd .. "PK\5\6" .. u16(0) .. u16(0) .. u16(#members) .. u16(#members) .. u32(#cd)
        .. u32(offset) .. u16(0)
end
local CONTAINER = '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="c.opf" media-type="application/oebps-package+xml"/></rootfiles></container>'
local OPF = '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata/><manifest>'
    .. '<item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/></spine></package>'
local CHAPTER = {name = "c1.xhtml", data = "<html><body><p>正文</p></body></html>"}

return function(t)
    mkdirs(tmp)
    local chapter = {title_jp = "第1話", title_zh = "第1话",
        paragraphs = {"一", "二", "", "<图片>https://img.example/a.png", "三"},
        translations = {gpt = {"甲", "", "", "", "丙"}, youdao = {"只有一行"}, sakura = {"A", "B", "", "", ""}}}

    t.test("Render: first selected translator with text wins per paragraph; mismatched translations ignored", function()
        local s = assert(Render.select(chapter, {mode = "zh", translators = {"gpt", "youdao", "sakura"}}))
        t.eq(s.paragraphs[1].chinese, "甲"); t.eq(s.paragraphs[2].chinese, "B"); t.eq(s.paragraphs[2].source, "sakura")
        t.eq(s.paragraphs[5].chinese, "丙"); t.eq(s.missing, 0); t.eq(s.translated, 3)
        t.eq(s.paragraphs[4].image_url, "https://img.example/a.png")
        local only_youdao = assert(Render.select(chapter, {mode = "zh", translators = {"youdao", "gpt"}}))
        t.eq(only_youdao.paragraphs[1].source, "gpt")
    end)

    t.test("Render.availableTranslators: only aligned, nonblank text on readable paragraphs counts", function()
        local partial = {paragraphs = {"一段目", "二段目", "", "三段目"}, translations = {
            gpt = {"第一段", "", "", "第三段"}, youdao = {"只有一段"}, sakura = {" ", "\t", "", "\n"}, baidu = {"", "", "空行", ""}}}
        t.eq(table.concat(Render.availableTranslators(partial), ","), "gpt")
        partial.paragraphs[3] = "<图片>https://img.example/a.png"
        t.eq(table.concat(Render.availableTranslators(partial), ","), "gpt")
        t.eq(table.concat(Render.availableTranslators(chapter), ","), "sakura,gpt")
        for _, name in ipairs({"sakura", "gpt", "youdao", "baidu"}) do
            local selected = Render.select(partial, {mode = "zh", translators = {name}})
            t.eq(selected ~= nil, name == "gpt")
        end
    end)

    t.test("Render: a paragraph without translation keeps the original; a chapter without any is refused", function()
        local s = assert(Render.select(chapter, {mode = "zh", translators = {"sakura"}}))
        t.eq(s.missing, 1); t.eq(s.paragraphs[5].chinese, nil)
        local x = Render.xhtml(s, "zh", {})
        t.ok(x:find("保留原文（1 段）", 1, true)); t.ok(x:find("<p>三</p>", 1, true))
        local none = {paragraphs = {"原文"}, translations = {}}
        local _, e = Render.select(none, {mode = "zh", translators = {"sakura"}})
        t.eq(e.code, "NO_CHAPTER_TRANSLATION"); t.eq(e.message, "本话没有所选译源的译文")
        local Language = require("kovelia.domain.language")
        local ja = assert(Language.original("web"))
        t.eq(ja.mode, "ja"); t.eq(#ja.translators, 0)
        t.eq(ja.key, Language.effective({mode = "ja", translators = {"sakura"}}, "web").key, "same key as a saved ja setting")
        t.eq(Language.original("wenku"), nil)
        local orig = assert(Render.select(none, ja))
        t.ok(orig.original_only)
        t.ok(not Render.xhtml(orig, "ja", {}):find("保留原文", 1, true), "no partial notice when reading the original")
    end)

    t.test("Render: bilingual orders, escaping, images and placeholders", function()
        local s = assert(Render.select({paragraphs = {"a<b", "<图片>https://x.example/1.png", "<图片>https://x.example/2.png"},
            translations = {sakura = {"甲&乙", "", ""}}}, {mode = "zh_ja", translators = {"sakura"}}))
        local x, missing = Render.xhtml(s, "zh_ja", {["https://x.example/1.png"] = "images/1.png"})
        t.ok(x:find('<p>甲&amp;乙</p>\n<p class="kvl-ja">a&lt;b</p>', 1, true), x)
        t.ok(x:find('<img src="images/1.png" alt="插图"/>', 1, true)); t.eq(missing, 1)
        local y = Render.xhtml(s, "ja_zh", {})
        t.ok(y:find('<p>a&lt;b</p>\n<p class="kvl-alt">甲&amp;乙</p>', 1, true))
        t.eq(Render.title({title_jp = "J", title_zh = "Z"}, "ja"), "J"); t.eq(Render.title({title_jp = "J"}, "zh"), "J")
    end)

    local function layout(lines, mode, zh)
        local dto = {paragraphs = lines, translations = zh and {sakura = zh} or {}}
        local s = assert(Render.select(dto, {mode = mode or "ja", translators = {"sakura"}}))
        return Render.xhtml(s, mode or "ja", {}), s
    end
    local SP, NB = "\227\128\128", "<p>\194\160</p>"
    local function bare(x) return (x:gsub("<[^>]*>", ""):gsub("\227\128\128", ""):gsub("\194\160", ""):gsub("%s", "")) end
    t.test("Chapter layout: an empty line after every paragraph goes, a longer gap stays as one", function()
        local lines = {"", SP .. "一。", "", SP .. "二。", "", "「三」", SP, SP .. "四。", "", "", "", SP .. SP .. "五。", "", "六。", ""}
        local x = layout(lines)
        t.eq(x, table.concat({"<p>一。</p>", "<p>二。</p>", "<p>「三」</p>", "<p>四。</p>", NB, "<p>五。</p>", "<p>六。</p>"}, "\n"))
        t.eq(bare(x), bare(table.concat(lines)), "only the layout changes")
    end)
    t.test("Chapter layout: rare empty lines are scene breaks, deep indents and pictures stay", function()
        local x = layout{"一", "二", "三", "", "四", "五", "六", SP .. SP .. SP .. SP .. "◇", "七", "<图片>https://x.example/1.png", "", "八"}
        t.ok(x:find("<p>三</p>\n" .. NB .. "\n<p>四</p>", 1, true), x)
        t.ok(x:find('<p class="kvl-raw">' .. SP .. SP .. SP .. SP .. "◇</p>", 1, true), x)
        t.ok(x:find("插图未能下载", 1, true), x)
        t.ok((layout{"一", "", "二"}):find(NB, 1, true), "too short to tell: kept")
    end)
    t.test("Chapter layout: bilingual pairs stay together and an ideographic space is not a missing translation", function()
        local x, s = layout({"あ", SP, "い", "", "う", "", "え", "", "お"}, "zh_ja", {"甲", "", "乙", "", "丙", "", "丁", "", "戊"})
        t.eq(s.missing, 0)
        t.ok(x:find('<p>甲</p>\n<p class="kvl-ja">あ</p>\n<p>乙</p>\n<p class="kvl-ja">い</p>', 1, true), x)
        t.ok(not x:find(NB, 1, true) and not x:find("保留原文", 1, true), x)
    end)
    t.test("Verify: attribute references crossing a block decode intact or fail at the single-reference limit", function()
        local function attribute(value)
            local decoded
            local ok = Verify.walk('<r a="' .. value .. '"/>', function(node) decoded = node.attrs.a end)
            if ok then return decoded end
        end
        local prefix = string.rep("x", 65534)
        t.eq(attribute(prefix .. "&#65;&amp;"), prefix .. "A&")
        t.eq(attribute("&#" .. string.rep("0", 65531) .. "65;"), "A")
        t.ok(not attribute("&#" .. string.rep("0", 65532) .. "65;"), "65537-byte reference rejected")
        t.ok(not attribute(prefix .. "&#" .. string.rep("0", 150000) .. "65;"), "multi-block numeric reference rejected")
    end)

    t.test("Verify: a written EPUB passes; a changed byte, unsafe paths, missing spine and size limits fail", function()
        local good = tmp .. "/good.epub"
        assert(Epub.build{path = good, title = "T", language = "zh-CN", source_url = "https://n.novelia.cc/x", book_id = "b",
            revision = "1", chapters = {{chapter_key = "1", title = "一", xhtml = string.rep("<p>正文</p>", 500)}}})
        local ok = assert(Verify.file(good, "v.epub", "application/epub+zip"))
        t.eq(ok.format, "epub"); t.ok(ok.members >= 6 and ok.expanded_bytes > 5000)
        local data = slurp(good)
        local i = data:find("<p>正文</p>", 1, true)
        write(tmp .. "/crc.epub", data:sub(1, i - 1) .. "X" .. data:sub(i + 1))
        local _, e = Verify.file(tmp .. "/crc.epub", "v.epub"); t.eq(e.code, "INVALID_FILE")
        local base = {{name = "mimetype", data = "application/epub+zip"}, {name = "META-INF/container.xml", data = CONTAINER}, CHAPTER}
        local function with(extra)
            local m = {}
            for _, x in ipairs(base) do m[#m + 1] = x end
            for _, x in ipairs(extra) do m[#m + 1] = x end
            return raw_zip(m)
        end
        write(tmp .. "/ok.epub", with({{name = "c.opf", data = OPF}}))
        t.ok(Verify.file(tmp .. "/ok.epub", "v.epub"))
        write(tmp .. "/trav.epub", with({{name = "c.opf", data = OPF}, {name = "../evil.txt", data = "x"}}))
        _, e = Verify.file(tmp .. "/trav.epub", "v.epub"); t.eq(e.message, "EPUB 包含无效路径或异常文件")
        write(tmp .. "/abs.epub", with({{name = "c.opf", data = OPF}, {name = "/etc/x", data = "x"}}))
        t.ok(not Verify.file(tmp .. "/abs.epub", "v.epub"))
        write(tmp .. "/nospine.epub", with({{name = "c.opf", data = "<package></package>"}}))
        _, e = Verify.file(tmp .. "/nospine.epub", "v.epub"); t.eq(e.message, "EPUB 缺少可读的书籍目录")
        -- Structure the reader needs: a non-empty spine, each itemref naming a manifest item that exists.
        local function opf(manifest, spine)
            return '<package xmlns="http://www.idpf.org/2007/opf"><manifest>' .. manifest .. '</manifest><spine>' .. spine .. '</spine></package>'
        end
        local cases = {
            {opf('<item id="c1" href="c1.xhtml"/>', ''), "empty spine"},
            {opf('<item id="c1" href="c1.xhtml"/>', '<itemref idref="c9"/>'), "itemref without a manifest item"},
            {opf('<item id="c1" href="missing.xhtml"/>', '<itemref idref="c1"/>'), "manifest item without a member"},
            {opf('<item id="c1" href="../c1.xhtml"/>', '<itemref idref="c1"/>'), "href outside the archive"},
            {'<package xmlns="http://www.idpf.org/2007/opf"><manifest><item id="c1" href="c1.xhtml"/></manifest></package><spine><itemref idref="c1"/></spine>', "spine outside the package"},
        }
        for n, c in ipairs(cases) do
            write(tmp .. "/s" .. n .. ".epub", with({{name = "c.opf", data = c[1]}}))
            _, e = Verify.file(tmp .. "/s" .. n .. ".epub", "v.epub")
            t.eq(e and e.message, "EPUB 缺少可读的书籍目录", c[2])
        end
        write(tmp .. "/pct.epub", with({{name = "c.opf", data = opf('<item id="c1" href="./c%31.xhtml#top"/>', '<itemref idref="c1"/>')}}))
        t.ok(Verify.file(tmp .. "/pct.epub", "v.epub"), "relative and percent-encoded hrefs resolve")
        write(tmp .. "/badcrc.epub", with({{name = "c.opf", data = OPF, crc = 12345}}))
        t.ok(not Verify.file(tmp .. "/badcrc.epub", "v.epub"))
        local saved = Verify.MAX_EXPANDED_BYTES
        Verify.MAX_EXPANDED_BYTES = 4000
        _, e = Verify.file(good, "v.epub")
        Verify.MAX_EXPANDED_BYTES = saved
        t.eq(e.message, "EPUB 解压体积超过限制")
        local cancelled
        _, cancelled = Verify.file(good, "v.epub", nil, function() return nil end)
        t.eq(cancelled.code, "CANCELLED")
    end)

    t.test("Verify: elements only in comments do not count; metadata is bounded in total; large members yield", function()
        local base = {{name = "mimetype", data = "application/epub+zip"}}
        local function epub(container, opfs)
            local m = {base[1], {name = "META-INF/container.xml", data = container}, CHAPTER}
            for _, o in ipairs(opfs) do m[#m + 1] = o end
            return raw_zip(m)
        end
        write(tmp .. "/c1.epub", epub("<!-- " .. CONTAINER .. " -->", {{name = "c.opf", data = OPF}}))
        t.ok(not Verify.file(tmp .. "/c1.epub", "v.epub"), "rootfile inside a comment")
        write(tmp .. "/c2.epub", epub(CONTAINER, {{name = "c.opf",
            data = '<package xmlns="http://www.idpf.org/2007/opf"><metadata/><!-- <spine/> --></package>'}}))
        t.ok(not Verify.file(tmp .. "/c2.epub", "v.epub"), "spine inside a comment")
        write(tmp .. "/c3.epub", epub(CONTAINER, {{name = "c.opf", data = '<package xmlns="urn:other"><spine/></package>'}}))
        t.ok(not Verify.file(tmp .. "/c3.epub", "v.epub"), "package outside the OPF namespace")
        write(tmp .. "/c4.epub", epub(CONTAINER, {{name = "c.opf",
            data = '<opf:package xmlns:opf="http://www.idpf.org/2007/opf"><opf:manifest><opf:item id="a" href="c1.xhtml"/>'
                .. '</opf:manifest><opf:spine><opf:itemref idref="a"/></opf:spine></opf:package>'}}))
        t.ok(Verify.file(tmp .. "/c4.epub", "v.epub"), "prefixed OPF elements")
        write(tmp .. "/c5.epub", epub(CONTAINER:gsub("<rootfile ", "<notrootfile "), {{name = "c.opf", data = OPF}}))
        t.ok(not Verify.file(tmp .. "/c5.epub", "v.epub"), "notrootfile is not a rootfile")
        local paths = {}
        for i = 1, 30 do paths[i] = {name = string.rep("d", 200) .. "/" .. i, data = "x"} end
        local saved_paths = Verify.MAX_PATHS_TOTAL
        Verify.MAX_PATHS_TOTAL = 4000
        write(tmp .. "/paths.epub", epub(CONTAINER, {{name = "c.opf", data = OPF}, unpack(paths)}))
        local _, pe = Verify.file(tmp .. "/paths.epub", "v.epub")
        Verify.MAX_PATHS_TOTAL = saved_paths
        t.eq(pe and pe.message, "EPUB 包含无效路径或异常文件", "member path bytes are bounded in total")
        local opfs = {{name = "c.opf", data = OPF}}
        for i = 1, 4 do opfs[#opfs + 1] = {name = "x" .. i .. ".opf", data = string.rep("x", 3000)} end
        write(tmp .. "/meta.epub", epub(CONTAINER, opfs))
        local saved = Verify.MAX_METADATA_TOTAL
        Verify.MAX_METADATA_TOTAL = 8000
        local _, me = Verify.file(tmp .. "/meta.epub", "v.epub")
        Verify.MAX_METADATA_TOTAL = saved
        t.eq(me and me.message, "EPUB 元数据过大")
        write(tmp .. "/big.epub", epub(CONTAINER, {{name = "c.opf", data = OPF}, {name = "big.bin", data = string.rep("b", 2 * 1024 * 1024)}}))
        local yields = 0
        assert(Verify.file(tmp .. "/big.epub", "v.epub", nil, function() yields = yields + 1; return true end))
        t.ok(yields >= 8 + 4, "yields inside a 2 MiB member: " .. yields)
    end)

    t.test("Verify: OPF elements by namespace URI and parent; quoted '>', entities, limits", function()
        local NS = "http://www.idpf.org/2007/opf"
        local members = {["OEBPS/text/c1.xhtml"] = true, ["c&1.xhtml"] = true, ["c1.xhtml"] = true, ["Text/C1.xhtml"] = true}
        local ok = function(xml, path) return Verify.package(xml, path or "c.opf", members) end
        -- Review r6 P1-8: a UTF-8 BOM at the start is allowed (container and OPF); one in the middle or
        -- other text outside the root is not. Namespace URIs are bounded; many attributes sharing a long
        -- URI are checked without copying it per attribute.
        local BOM = "\239\187\191"
        local base = '<?xml version="1.0"?><package xmlns="' .. NS .. '"><manifest><item id="a" href="c1.xhtml"/></manifest>'
            .. '<spine><itemref idref="a"/></spine></package>'
        t.ok(ok(BOM .. base), "OPF with a leading BOM")
        t.ok(not ok(base:gsub("<package", BOM .. "<package", 1)), "a BOM after the XML declaration")
        t.ok(not ok(base .. "x"), "text after the root")
        local BOM_CNS = "urn:oasis:names:tc:opendocument:xmlns:container"
        t.eq(Verify.rootfile(BOM .. '<container xmlns="' .. BOM_CNS .. '"><rootfiles><rootfile full-path="OEBPS/c.opf"/></rootfiles></container>'),
            "OEBPS/c.opf", "container with a leading BOM")
        t.ok(not ok((base:gsub('<package ', '<package xmlns:l="urn:' .. string.rep("u", 5000) .. '" '))), "namespace URI over the limit")
        local uri = "urn:" .. string.rep("u", 4000)
        local many = {}
        for i = 1, 200 do many[#many + 1] = "l:k" .. i .. '="v"' end
        t.ok(ok((base:gsub('<package ', '<package xmlns:l="' .. uri .. '" ' .. table.concat(many, " ") .. " "))),
            "200 attributes in one long namespace")
        local dup = {}
        for i = 1, 3 do dup[#dup + 1] = "l" .. i .. ':k="v"' end
        local decls = {}
        for i = 1, 3 do decls[#decls + 1] = "xmlns:l" .. i .. '="' .. uri .. '"' end
        t.ok(not ok((base:gsub('<package ', '<package ' .. table.concat(decls, " ") .. " " .. table.concat(dup, " ") .. " "))),
            "the same expanded name through three prefixes")
        -- Mixed prefixes bound to the same namespace, OPF in a subdirectory, href with ../.
        t.ok(ok('<opf:package xmlns:opf="' .. NS .. '" xmlns="' .. NS .. '"><manifest><item id="a" href="../text/c1.xhtml"/>'
            .. '</manifest><spine><itemref idref="a"/></spine></opf:package>', "OEBPS/opf/content.opf"), "default and prefix mixed")
        -- A child that rebinds the default namespace is not an OPF element.
        t.ok(not ok('<package xmlns="' .. NS .. '"><manifest><item id="a" href="c1.xhtml"/></manifest>'
            .. '<spine xmlns="urn:other"><itemref idref="a"/></spine></package>'), "spine in another namespace")
        -- An itemref without idref is invalid even beside a valid one.
        t.ok(not ok('<package xmlns="' .. NS .. '"><manifest><item id="a" href="c1.xhtml"/></manifest>'
            .. '<spine><itemref idref="a"/><itemref linear="no"/></spine></package>'), "itemref without idref")
        -- A manifest nested at the wrong level does not count.
        t.ok(not ok('<package xmlns="' .. NS .. '"><metadata><manifest><item id="a" href="c1.xhtml"/></manifest></metadata>'
            .. '<spine><itemref idref="a"/></spine></package>'), "manifest inside metadata")
        -- Quoted '>' inside an attribute value; XML entities and character references in href.
        t.ok(ok('<package xmlns="' .. NS .. '"><manifest><item id="a" title="x > y" href="c&amp;1.xhtml"/></manifest>'
            .. '<spine><itemref idref="a"/></spine></package>'), "quoted > and &amp;")
        t.ok(ok('<package xmlns="' .. NS .. '"><manifest><item id="a" href="c&#x31;.xhtml"/></manifest>'
            .. '<spine><itemref idref="a"/></spine></package>'), "character reference")
        -- Member names keep their case.
        t.ok(ok('<package xmlns="' .. NS .. '"><manifest><item id="a" href="Text/C1.xhtml"/></manifest>'
            .. '<spine><itemref idref="a"/></spine></package>'), "case kept")
        t.ok(not ok('<package xmlns="' .. NS .. '"><manifest><item id="a" href="text/c1.xhtml"/></manifest>'
            .. '<spine><itemref idref="a"/></spine></package>'), "case differs: no member")
        -- Unbalanced end tags, DOCTYPE with an internal subset.
        t.ok(not ok('<package xmlns="' .. NS .. '"><manifest></spine></manifest></package>'), "mismatched end tag")
        t.ok(ok('<!DOCTYPE package [ <!ENTITY x "y"> ]><package xmlns="' .. NS .. '"><manifest><item id="a" href="c1.xhtml"/>'
            .. '</manifest><spine><itemref idref="a"/></spine></package>'), "DOCTYPE with internal subset")
        -- rootfile only as container > rootfiles > rootfile.
        t.eq(Verify.rootfile('<container><rootfile full-path="c.opf"/></container>'), nil)
        t.eq(Verify.rootfile('<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>'
            .. '<rootfile full-path="OEBPS/c.opf"/></rootfiles></container>'), "OEBPS/c.opf")
        -- Depth and element limits.
        t.ok(not ok(string.rep("<a>", 100) .. string.rep("</a>", 100)), "depth bounded")
        local saved = Verify.MAX_ELEMENTS
        Verify.MAX_ELEMENTS = 50
        t.ok(not ok('<package xmlns="' .. NS .. '"><manifest>' .. string.rep('<item id="z" href="c1.xhtml"/>', 60)
            .. '</manifest><spine><itemref idref="z"/></spine></package>'), "element count bounded")
        Verify.MAX_ELEMENTS = saved
        -- Yields while walking many elements; a cancel stops the walk.
        local yields = 0
        Verify.walk("<r>" .. string.rep("<i/>", 10000) .. "</r>", function() end, function() yields = yields + 1; return true end)
        t.ok(yields >= 2, "walk yields: " .. yields)
        local _, ce = Verify.walk("<r>" .. string.rep("<i/>", 10000) .. "</r>", function() end, function() return false end)
        t.eq(ce and ce.code, "CANCELLED")
        -- Well-formedness the reader relies on: one root, a whole container, attributes consumed in order.
        local CNS = "urn:oasis:names:tc:opendocument:xmlns:container"
        t.eq(Verify.rootfile('<container xmlns="' .. CNS .. '"><rootfiles><rootfile full-path="c.opf"/>'), nil, "truncated container")
        t.eq(Verify.rootfile('<container xmlns="urn:other"><rootfiles><rootfile full-path="c.opf"/></rootfiles></container>'), nil,
            "container in another namespace")
        local good = '<package xmlns="' .. NS .. '"><manifest><item id="a" href="c1.xhtml"/></manifest><spine><itemref idref="a"/></spine></package>'
        t.ok(ok(good), "the reference package")
        t.ok(not ok(good .. "<package/>"), "a second root element")
        t.ok(not ok(good:gsub('id="a" href', 'id="a" id="b" href')), "a repeated attribute")
        t.ok(not ok(good:gsub('id="a" href', 'id="a" junk href')), "a malformed attribute")
        t.ok(not ok(good:gsub('id="a" href', 'id="a"href')), "attributes without blank space between")
        t.ok(ok('<!DOCTYPE package [ <!-- a ]> in a comment --> <!ENTITY x "]>"> ]>' .. good), "']>' inside the subset's comment and literal")
        t.ok(not ok('<!DOCTYPE package [ <!ENTITY x "y"> ' .. good), "an unterminated subset")
        t.ok(ok('<書:package xmlns:書="' .. NS .. '"><書:manifest><書:item id="a" href="c1.xhtml"/></書:manifest>'
            .. '<書:spine><書:itemref idref="a"/></書:spine></書:package>'), "a non-ASCII prefix")
        t.ok(not ok('<x:package xmlns="' .. NS .. '"><manifest><item id="a" href="c1.xhtml"/></manifest>'
            .. '<spine><itemref idref="a"/></spine></x:package>'), "an unbound element prefix on valid OPF")
        -- Review r5 P1-7: single-defect variants on the valid baseline.
        t.ok(not ok((good:gsub('<package ', '<package bad:attr="1" '))), "unbound attribute prefix")
        t.ok(not ok((good:gsub('<package ', '<package xmlns:a="urn:x" xmlns:b="urn:x" a:k="1" b:k="2" '))),
            "duplicate expanded attribute name across two prefixes")
        t.ok(ok((good:gsub('<package ', '<package xmlns:a="urn:x" xmlns:b="urn:y" a:k="1" b:k="2" '))),
            "same local attribute name in distinct namespaces")
        t.ok(not ok((good:gsub('id="a"', 'id="a<b"'))), "raw '<' inside attribute value")
        t.ok(not ok("stray text" .. good), "non-whitespace text before root")
        t.ok(not ok(good .. "stray text"), "non-whitespace text after root")
        t.ok(ok("  <!-- ok --> <?pi x?> \n" .. good .. " \n <!-- ok2 --> <?pi2 y?> "),
            "whitespace, comments and PIs around root")
        -- Long malformed attribute name without '=' must fail in linear time (no backtracking blow-up).
        local mal_attr = '<package xmlns="' .. NS .. '" ' .. string.rep("a", 200000) .. '><manifest><item id="a" href="c1.xhtml"/>'
            .. '</manifest><spine><itemref idref="a"/></spine></package>'
        local tm0 = os.clock()
        t.ok(not ok(mal_attr), "long malformed attribute name rejected")
        t.ok(os.clock() - tm0 < 0.2, string.format("malformed long attr rejected in %.3f s", os.clock() - tm0))
        -- Long comment and CDATA yield by scanned bytes.
        local comment_yields = 0
        t.ok(Verify.package("<!-- " .. string.rep("c", 300000) .. " -->" .. good, "c.opf", members,
            function() comment_yields = comment_yields + 1; return true end), "long comment yields")
        t.ok(comment_yields >= 4, "comment byte yields: " .. comment_yields)
        local long_attr = '<package xmlns="' .. NS .. '" a="' .. string.rep("x", 500000) .. '"><manifest><item id="a" href="c1.xhtml"/>'
            .. '</manifest><spine><itemref idref="a"/></spine></package>'
        local t0 = os.clock()
        local scan_yields = 0
        t.ok(Verify.package(long_attr, "c.opf", members, function() scan_yields = scan_yields + 1; return true end), "a long attribute value")
        t.ok(os.clock() - t0 < 0.5 and scan_yields >= 6, "linear in its length and yields by bytes: " .. scan_yields)
        local spaces = string.rep(" ", 300000)
        t.ok(ok(spaces .. good:gsub("</package>", "</package" .. spaces .. ">") .. spaces), "long root whitespace")
        local dense = string.rep("&#x31;", 310000)
        local sample = '<r a="' .. dense .. '"/' .. spaces:sub(1, 30000) .. '>'
        local last, longest, decoded = os.clock(), 0
        local function measure()
            local at = os.clock()
            longest, last = math.max(longest, at - last), at
            return true
        end
        t.ok(Verify.walk(sample, function(node) decoded = node.attrs.a end, measure))
        measure()
        t.ok(decoded == string.rep("1", 310000), "entities spanning scan boundaries")
        t.ok(longest < 0.05, string.format("longest continuous entity scan %.4f s", longest))
        local ticks = 0
        local _, cancelled = Verify.walk(sample, function() error("cancelled during entity decoding") end, function()
            ticks = ticks + 1
            return ticks < 40
        end)
        t.eq(cancelled and cancelled.code, "CANCELLED")
        t.ok(not ok((good:gsub("<package ", '<package ' .. string.rep("n", 1025) .. '="x" '))), "bounded XML names")
        t.ok(not ok((good:gsub('c1.xhtml', 'c1.xhtml#' .. string.rep("x", 13000)))), "bounded href before fragment removal")
        local image = '<item id="image" href="' .. string.rep("x", 12285) .. '.png"/>'
        t.ok(not ok((good:gsub("<manifest>", "<manifest>" .. image))), "unreferenced image href exceeds 12288 bytes")
        t.ok(not ok((good:gsub("<manifest>", "<manifest>" .. image:gsub('"image"', '"a"')))), "overwritten href still rejected")
        -- An OPF near the 2 MiB metadata limit (28000 manifest items): walked within the bounds,
        -- in well under a second, yielding as it goes.
        local items = {}
        for n = 1, 28000 do items[n] = '<item id="i' .. n .. '" href="c1.xhtml" media-type="application/xhtml+xml"/>' end
        local big = '<package xmlns="' .. NS .. '"><manifest>' .. table.concat(items) .. '</manifest><spine><itemref idref="i1"/></spine></package>'
        t.ok(#big > 1.5 * 1024 * 1024 and #big < Verify.MAX_METADATA_BYTES, "near the limit: " .. #big)
        local t1, big_yields = os.clock(), 0
        t.ok(Verify.package(big, "c.opf", members, function() big_yields = big_yields + 1; return true end), "a large OPF")
        t.ok(os.clock() - t1 < 1 and big_yields >= 6, string.format("%.2f s, %d yields", os.clock() - t1, big_yields))
        -- TXT: megabytes of leading blank space are dropped as read, then the first content is judged.
        write(tmp .. "/ws.txt", string.rep(" \n", 2 * 1024 * 1024) .. "第一章 正文开始了，这是一段很长的正文。")
        t.ok(Verify.file(tmp .. "/ws.txt", "卷.txt"), "text after long blank space")
        write(tmp .. "/wsh.txt", string.rep("\n", 3 * 1024 * 1024) .. "<html><head></head><body>x</body></html>")
        t.ok(not Verify.file(tmp .. "/wsh.txt", "卷.txt"), "page after long blank space")
        -- An indented JSON error body, its second character beyond the first read chunk.
        write(tmp .. "/json.txt", "{" .. string.rep(" ", 300 * 1024) .. '"error": "x"}')
        t.ok(not Verify.file(tmp .. "/json.txt", "卷.txt"), "indented JSON object")
        -- Review r5 P2-6: JSON array variants rejected; plain text starting with '["' or '[1]' accepted.
        write(tmp .. "/jarr.txt", "[\n  {\"e\": 1}\n]")
        t.ok(not Verify.file(tmp .. "/jarr.txt", "卷.txt"), "JSON object array")
        write(tmp .. "/jarr_num.txt", "[1, 2, 3]")
        t.ok(not Verify.file(tmp .. "/jarr_num.txt", "卷.txt"), "JSON number array")
        write(tmp .. "/jarr_bool.txt", "[true, false, null]")
        t.ok(not Verify.file(tmp .. "/jarr_bool.txt", "卷.txt"), "JSON bool/null array")
        write(tmp .. "/jarr_nested.txt", "[[1], [2]]")
        t.ok(not Verify.file(tmp .. "/jarr_nested.txt", "卷.txt"), "JSON nested array")
        write(tmp .. "/brk.txt", "[1] 第一章 这是正文的开头部分，后面还有很多内容。")
        t.ok(Verify.file(tmp .. "/brk.txt", "卷.txt"), "a text that starts with a bracket")
        write(tmp .. "/brk_quote.txt", '["台词" 并非 JSON] 第一章 正文开始了。')
        t.ok(Verify.file(tmp .. "/brk_quote.txt", "卷.txt"), 'plain text starting with [" is accepted')
        write(tmp .. "/brk_chunk.txt", "[\n" .. string.rep("正文句子。\n", 40000))
        t.ok(Verify.file(tmp .. "/brk_chunk.txt", "卷.txt"), "cross-chunk plain text starting with '['")
        -- Review r6 P2-6: a JSON body of any size is refused (streamed, not buffered); nesting beyond the
        -- recognizer's depth while still JSON is refused; the same size of plain text is accepted.
        write(tmp .. "/jbig.txt", '{"error": "' .. string.rep("x", 300 * 1024) .. '", "items": [' .. string.rep('"long string",', 20000) .. '0]}')
        t.ok(not Verify.file(tmp .. "/jbig.txt", "卷.txt"), "a JSON object far beyond 64 KiB")
        write(tmp .. "/jdeep.txt", string.rep("[", 80) .. string.rep("]", 80))
        t.ok(not Verify.file(tmp .. "/jdeep.txt", "卷.txt"), "JSON nested beyond the depth limit")
        write(tmp .. "/jbigtext.txt", "[" .. string.rep("第一章 正文开始了。", 30000))
        t.ok(Verify.file(tmp .. "/jbigtext.txt", "卷.txt"), "plain text of the same size starting with '['")
        for _, text in ipairs({'["第一行\n第二行"]', '{"a\tb":"c"}', '{"a":"b\rc"}',
                '["' .. string.rep("x", Verify.YIELD_BYTES - 2) .. '\ntext"]'}) do
            write(tmp .. "/control.txt", text)
            t.ok(Verify.file(tmp .. "/control.txt", "卷.txt"), "raw control is not JSON")
        end
        write(tmp .. "/control.txt", '["第一行\\n第二行"]')
        t.ok(not Verify.file(tmp .. "/control.txt", "卷.txt"), "escaped newline is JSON")
        write(tmp .. "/jtrail.txt", '{"a": 1} 之后是正文')
        t.ok(Verify.file(tmp .. "/jtrail.txt", "卷.txt"), "a JSON-like start followed by text")
    end)

    t.test("Verify: TXT keeps its type; pages, errors, binary and mismatched types are refused", function()
        write(tmp .. "/a.txt", "\239\187\191第一章\n正文\n")
        t.eq(assert(Verify.file(tmp .. "/a.txt", "卷一.txt", "text/plain")).format, "txt")
        write(tmp .. "/b.txt", "  <!DOCTYPE html><html>")
        t.ok(not Verify.file(tmp .. "/b.txt", "卷一.txt"))
        write(tmp .. "/c.txt", '{"error": 1}')
        t.ok(not Verify.file(tmp .. "/c.txt", "卷一.txt"))
        write(tmp .. "/d.txt", "abc\1def")
        t.ok(not Verify.file(tmp .. "/d.txt", "卷一.txt"))
        t.ok(not Verify.file(tmp .. "/a.txt", "卷一.txt", "text/html; charset=utf-8"))
        t.ok(not Verify.file(tmp .. "/a.txt", "卷一.epub"), "a TXT body for an EPUB volume")
        write(tmp .. "/late.txt", string.rep("正文。\n", 2000) .. "\1")
        t.ok(not Verify.file(tmp .. "/late.txt", "卷一.txt"), "a control byte after the first 4096 bytes")
        write(tmp .. "/lead.txt", string.rep(" ", 5000) .. "<!DOCTYPE html><html>")
        t.ok(not Verify.file(tmp .. "/lead.txt", "卷一.txt"), "a page after leading blank space")
        write(tmp .. "/e.txt", "")
        t.ok(not Verify.file(tmp .. "/e.txt", "卷一.txt"))
    end)
end
