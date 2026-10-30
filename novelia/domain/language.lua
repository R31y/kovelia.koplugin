local Identity = require("novelia.domain.identity")
local Epub = require("novelia.infra.epub")
local Language = {}
Language.defaults = {mode="zh",translations={"sakura","gpt","youdao","baidu"}}
local supported = {sakura=true,gpt=true,youdao=true,baidu=true}

function Language.profile(value)
    value = type(value)=="table" and value or Language.defaults
    local modes = {zh=true,jp=true,["zh-jp"]=true,["jp-zh"]=true}
    local profile = {mode=modes[value.mode] and value.mode or "zh",translations={}}
    local seen = {}
    for _, name in ipairs(type(value.translations)=="table" and value.translations or Language.defaults.translations) do
        if supported[name] and not seen[name] then profile.translations[#profile.translations+1]=name; seen[name]=true end
    end
    if #profile.translations == 0 then profile.translations = {"sakura","gpt","youdao","baidu"} end
    profile.key = Identity.pack(profile.mode, table.concat(profile.translations, ","), "renderer-1")
    return profile
end

function Language.imageUrl(text)
    -- Verified upstream reader syntax: <图片>https://… . No arbitrary HTML.
    return type(text) == "string" and text:match("^<图片>(.*)$") or nil
end

function Language.select(chapter, profile, allow_original)
    profile = Language.profile(profile)
    if type(chapter.paragraphs) ~= "table" or #chapter.paragraphs == 0 then
        return nil, {code="EMPTY_CHAPTER",message="章节没有可读正文",retryable=false}
    end
    local selected, missing, translated, rejected = {}, 0, 0, {}
    for _, name in ipairs(profile.translations) do
        local lines = chapter[name .. "Paragraphs"]
        if type(lines) == "table" and #lines ~= #chapter.paragraphs then rejected[name] = true end
    end
    for i, original in ipairs(chapter.paragraphs) do
        if type(original) ~= "string" then return nil, {code="INVALID_CHAPTER",message="原文段落格式有误"} end
        local chinese, source
        for _, name in ipairs(profile.translations) do
            local lines = chapter[name .. "Paragraphs"]
            if type(lines) == "table" and not rejected[name] and type(lines[i]) == "string" and lines[i]:match("%S") then
                chinese, source = lines[i], name; break
            end
        end
        local image = Language.imageUrl(original)
        if not image and original:match("%S") then
            if chinese then translated=translated+1 else missing=missing+1 end
        end
        selected[#selected+1] = {original=original,chinese=chinese,source=source,image_url=image}
    end
    if translated == 0 and profile.mode ~= "jp" and not allow_original then
        return nil, {code="NO_TRANSLATION",message="暂无中文译文，可选择阅读日文",retryable=false}
    end
    return {paragraphs=selected,missing=missing,translated=translated,rejected=rejected,profile=profile,
        original_only=translated == 0,complete=missing == 0 or profile.mode == "jp"}
end

function Language.xhtml(selection, images)
    local out, missing_images = {}, 0
    local function para(text, original)
        out[#out+1] = '<p' .. (original and ' class="original"' or '') .. '>' .. Epub.escape(text) .. '</p>'
    end
    if selection.missing > 0 and selection.profile.mode ~= "jp" then
        para("部分段落暂无完整译文，以下保留原文（" .. selection.missing .. " 段）。")
    end
    for _, p in ipairs(selection.paragraphs) do
        if p.image_url then
            local path = images and images[p.image_url]
            if path then out[#out+1]='<p><img src="' .. Epub.escape(path) .. '" alt="插图"/></p>'
            else para("[插图未下载] " .. p.image_url); missing_images=missing_images+1 end
        else
            local mode = selection.profile.mode
            if mode == "jp" then para(p.original)
            elseif mode == "jp-zh" then para(p.original,true); if p.chinese then para(p.chinese) end
            else para(p.chinese or p.original,not p.chinese)
                if mode == "zh-jp" and p.chinese then para(p.original,true) end
            end
        end
    end
    return table.concat(out, "\n"), missing_images
end

return Language
