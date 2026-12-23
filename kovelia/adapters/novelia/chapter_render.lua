-- Web-novel chapter -> XHTML body fragment for an effective language profile (ARCHITECTURE 4.2).
-- Paragraph i of every translation lines up with original paragraph i; a translation whose length
-- differs is ignored. Per paragraph the first selected translator with text wins; a paragraph none
-- of them translated keeps the Japanese original. A chapter with no translated paragraph at all is
-- refused (NO_CHAPTER_TRANSLATION) unless the reader chose the original; the source is never switched
-- silently. Illustrations are original paragraphs of the form "<图片>https://...".
local Epub = require("kovelia.core.infra.epub_writer")
local Errors = require("kovelia.core.domain.errors")
local Language = require("kovelia.domain.language")

local Render = {}

function Render.imageUrl(text)
    return type(text) == "string" and text:match("^<图片>(%S+)%s*$") or nil
end

-- Leading ASCII, ideographic (U+3000) and no-break spaces: bytes of their end and how many there were.
local function indent(text)
    local at, n = 1, 0
    while true do
        local c = text:byte(at)
        if c == 0x20 or c and c >= 0x09 and c <= 0x0D then at = at + 1
        elseif text:sub(at, at + 2) == "\227\128\128" then at, n = at + 3, n + 1
        elseif text:sub(at, at + 1) == "\194\160" then at, n = at + 2, n + 1
        else return at, n end
    end
end

local function hasText(line)
    return type(line) == "string" and indent(line) <= #line
end

-- Blank originals and illustrations never contribute translated text to the XHTML.
local function usableLines(chapter, name)
    local lines = chapter.translations and chapter.translations[name]
    if type(lines) ~= "table" or #lines ~= #chapter.paragraphs then return end
    for i, original in ipairs(chapter.paragraphs) do
        if hasText(lines[i]) and hasText(original) and not Render.imageUrl(original) then return lines end
    end
end

function Render.availableTranslators(chapter)
    local names = {}
    for _, name in ipairs(Language.TRANSLATORS) do
        if usableLines(chapter, name) then names[#names + 1] = name end
    end
    return names
end

-- chapter: Models.web_chapter result; profile: {mode, translators}. The original is read only through a
-- profile of mode "ja" (Language.original), never by relaxing a Chinese one.
-- Returns {paragraphs = {{original, chinese, source, image_url}}, missing, translated, original_only}.
function Render.select(chapter, profile)
    if type(chapter) ~= "table" or type(chapter.paragraphs) ~= "table" or #chapter.paragraphs == 0 then
        return nil, Errors.new("EMPTY_CHAPTER", "章节没有可读正文")
    end
    local mode = profile.mode
    local usable = {}
    if mode ~= "ja" then
        for _, name in ipairs(profile.translators or {}) do
            local lines = usableLines(chapter, name)
            if lines then usable[#usable + 1] = {name, lines} end
        end
    end
    local out, missing, translated = {}, 0, 0
    for i, original in ipairs(chapter.paragraphs) do
        if type(original) ~= "string" then return nil, Errors.new("INVALID_CHAPTER", "原文段落格式有误") end
        local image = Render.imageUrl(original)
        local chinese, source
        if not image then
            for _, u in ipairs(usable) do
                local line = u[2][i]
                if hasText(line) then chinese, source = line, u[1]; break end
            end
            if hasText(original) then
                if chinese then translated = translated + 1 else missing = missing + 1 end
            end
        end
        out[i] = {original = original, chinese = chinese, source = source, image_url = image}
    end
    if mode ~= "ja" and translated == 0 then
        return nil, Errors.new("NO_CHAPTER_TRANSLATION", "本话没有所选译源的译文")
    end
    return {paragraphs = out, missing = missing, translated = translated, original_only = translated == 0}
end

-- Many works put an empty line after every single paragraph; on a page that is only lost space. There a
-- lone empty line goes and a longer gap stays as one. Where most paragraphs follow each other directly,
-- an empty line is the author's own scene break. Returns the set of empty paragraphs to keep.
local SPACED = 0.6
function Render.breaks(paragraphs)
    local gaps, spaced, runs, blank, last = 0, 0, {}, 0, nil
    for i, p in ipairs(paragraphs) do
        if not p.image_url and not hasText(p.original) then blank = blank + 1
        else
            if last and not p.image_url and not last.image_url then
                gaps = gaps + 1
                if blank > 0 then spaced = spaced + 1 end
            end
            if last and blank > 0 then runs[#runs + 1] = {at = i - 1, size = blank} end
            last, blank = p, 0
        end
    end
    local single = gaps < 4 or spaced / gaps < SPACED
    local keep = {}
    for _, run in ipairs(runs) do if single or run.size > 1 then keep[run.at] = true end end
    return keep
end

-- images: url -> asset name inside the EPUB (absent: not downloaded). Returns xhtml, missing_images.
-- zh: Chinese (or the original); ja: original; zh_ja: Chinese then original (p.kvl-ja);
-- ja_zh: original then Chinese (p.kvl-alt).
function Render.xhtml(selection, mode, images)
    local out, missing_images = {}, 0
    local function para(text, class)
        -- The style sheet indents. A line pushed further in was placed there on purpose.
        local at, n = indent(text)
        if n <= 2 then text = text:sub(at) else class = class or "kvl-raw" end
        out[#out + 1] = "<p" .. (class and (' class="' .. class .. '"') or "") .. ">" .. Epub.escape(text) .. "</p>"
    end
    if mode ~= "ja" and selection.missing > 0 and not selection.original_only then
        para("部分段落暂无所选译源的译文，保留原文（" .. selection.missing .. " 段）。", "kvl-note")
    end
    local keep = Render.breaks(selection.paragraphs)
    for i, p in ipairs(selection.paragraphs) do
        if p.image_url then
            local name = images and images[p.image_url]
            if name then
                out[#out + 1] = '<p class="kvl-img"><img src="' .. Epub.escape(name) .. '" alt="插图"/></p>'
            else
                missing_images = missing_images + 1
                para("［插图未能下载］", "kvl-note")
            end
        elseif not hasText(p.original) then
            if keep[i] then out[#out + 1] = "<p>\194\160</p>" end
        elseif mode == "ja" or not p.chinese then
            para(p.original)
        elseif mode == "zh" then
            para(p.chinese)
        elseif mode == "zh_ja" then
            para(p.chinese); para(p.original, "kvl-ja")
        else
            para(p.original); para(p.chinese, "kvl-alt")
        end
    end
    return table.concat(out, "\n"), missing_images
end

function Render.title(chapter, mode)
    if mode == "ja" then return chapter.title_jp ~= "" and chapter.title_jp or chapter.title_zh end
    return chapter.title_zh or chapter.title_jp
end

return Render
