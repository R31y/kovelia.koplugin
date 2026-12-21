-- Reading language settings and the effective profile derived from them (ARCHITECTURE 4.2).
-- Settings are what the user saved; the effective profile is what a given work can actually
-- deliver, and every persisted key (cache, publication family, prefetch) is built from it.
local Hash = require("kovelia.core.infra.hash")
local Errors = require("kovelia.core.domain.errors")

local Language = {}

Language.MODES = {"zh", "zh_ja", "ja_zh", "ja"}
Language.TRANSLATORS = {"sakura", "gpt", "youdao", "baidu"}
-- Matches the site default; baidu is opt-in and web-only.
Language.DEFAULT = {mode = "zh", translators = {"sakura", "gpt", "youdao"}}
-- Bumped whenever chapter XHTML rendering changes, so old renditions get new keys.
Language.RENDERER = 1
Language.KEY_VERSION = "p1"

local PROTOCOL_MODE = {zh = "zh", ja = "jp", zh_ja = "zh-jp", ja_zh = "jp-zh"}
local KINDS = {web = true, wenku = true}
local valid_mode, valid_translator = {}, {}
for _, m in ipairs(Language.MODES) do valid_mode[m] = true end
for _, t in ipairs(Language.TRANSLATORS) do valid_translator[t] = true end

local function ordered_unique(list)
    local out, seen = {}, {}
    for _, name in ipairs(type(list) == "table" and list or {}) do
        if valid_translator[name] and not seen[name] then
            out[#out + 1] = name
            seen[name] = true
        end
    end
    return out
end

-- Strict check used when the user saves: an empty selection is refused, never silently defaulted.
function Language.validate(settings)
    if type(settings) ~= "table" or not valid_mode[settings.mode] then
        return nil, Errors.new("INVALID_LANGUAGE", "未知的阅读语言")
    end
    if #ordered_unique(settings.translators) == 0 then
        return nil, Errors.new("EMPTY_TRANSLATORS", "至少选择一个译源")
    end
    return true
end

-- Lenient read of stored settings: anything unusable falls back to the default as a whole.
function Language.settings(stored)
    if not Language.validate(stored) then
        return {mode = Language.DEFAULT.mode, translators = ordered_unique(Language.DEFAULT.translators)}
    end
    return {mode = stored.mode, translators = ordered_unique(stored.translators)}
end

function Language.key(kind, mode, translators, renderer)
    local canonical = table.concat({Language.KEY_VERSION, kind, mode, table.concat(translators, ","),
        "r" .. tostring(renderer)}, "\n")
    return Language.KEY_VERSION .. ":" .. Hash.sha256(canonical):sub(1, 16)
end

-- available: set of translators that have text for this work (nil = not known yet, keep all).
-- Returns the effective profile, or nil plus an error the UI shows as is.
function Language.effective(settings, kind, available)
    assert(KINDS[kind], "Unknown novel kind")
    settings = Language.settings(settings)
    local mode = settings.mode
    if kind == "wenku" and mode == "ja" then
        return nil, Errors.new("WENKU_JA_UNSUPPORTED", "文库不提供日文原文下载")
    end
    local translators = {}
    if mode ~= "ja" then
        local wanted = settings.translators
        if kind == "wenku" then
            local kept = {}
            for _, name in ipairs(wanted) do if name ~= "baidu" then kept[#kept + 1] = name end end
            if #kept == 0 then return nil, Errors.new("WENKU_BAIDU_ONLY", "文库不支持百度译文") end
            wanted = kept
        end
        for _, name in ipairs(wanted) do
            if available == nil or available[name] then translators[#translators + 1] = name end
        end
        if #translators == 0 then
            return nil, Errors.new(kind == "wenku" and "NO_VOLUME_TRANSLATION" or "NO_SELECTED_TRANSLATION",
                kind == "wenku" and "该卷暂无所选译源的译文" or "本作暂无所选译源的译文")
        end
    end
    return {
        kind = kind,
        mode = mode,
        translators = translators,
        renderer = Language.RENDERER,
        protocol_mode = PROTOCOL_MODE[mode],
        key = Language.key(kind, mode, translators, Language.RENDERER),
    }
end

-- The Japanese original of a web work as its own profile, whatever the saved settings are (the reader
-- chose it for one chapter without a translation). Wenku volumes have no Japanese download.
function Language.original(kind)
    if kind == "wenku" then return nil, Errors.new("WENKU_JA_UNSUPPORTED", "文库不提供日文原文下载") end
    assert(KINDS[kind], "Unknown novel kind")
    return {kind = kind, mode = "ja", translators = {}, renderer = Language.RENDERER, protocol_mode = PROTOCOL_MODE.ja,
        key = Language.key(kind, "ja", {}, Language.RENDERER)}
end

-- The profile a stored key was built from (keys are one-way hashes; every mode and ordered selection of
-- translators of this renderer is tried, about 130 hashes). nil for a key of another renderer or kind.
function Language.fromKey(kind, key)
    if not KINDS[kind] or type(key) ~= "string" then return nil end
    local function profile(mode, translators)
        return {kind = kind, mode = mode, translators = translators, renderer = Language.RENDERER,
            protocol_mode = PROTOCOL_MODE[mode], key = Language.key(kind, mode, translators, Language.RENDERER)}
    end
    if Language.key(kind, "ja", {}, Language.RENDERER) == key then return profile("ja", {}) end
    local found
    local function walk(prefix, used)
        if found then return end
        if #prefix > 0 then
            for _, mode in ipairs(Language.MODES) do
                if mode ~= "ja" and Language.key(kind, mode, prefix, Language.RENDERER) == key then
                    found = profile(mode, {unpack(prefix)})
                    return
                end
            end
        end
        for _, name in ipairs(Language.TRANSLATORS) do
            if not used[name] then
                used[name] = true
                prefix[#prefix + 1] = name
                walk(prefix, used)
                prefix[#prefix] = nil
                used[name] = nil
            end
        end
    end
    walk({}, {})
    return found
end

-- Set of translators with at least one translated chapter, from web list/detail counters.
function Language.availableFromCounts(dto)
    local out = {}
    for _, name in ipairs(Language.TRANSLATORS) do
        if type(dto) == "table" and type(dto[name]) == "number" and dto[name] > 0 then out[name] = true end
    end
    return out
end

-- A missing chapter can be retried under another first translator with coverage in this work.
function Language.alternatives(counts, settings)
    local available = Language.availableFromCounts(counts)
    local out = {}
    for _, name in ipairs(Language.TRANSLATORS) do
        if available[name] and name ~= settings.translators[1] then out[#out + 1] = name end
    end
    return out
end

return Language
