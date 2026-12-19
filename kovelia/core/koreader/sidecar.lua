local DocSettings = require("docsettings")
local BookList = require("ui/widget/booklist")
local util = require("util")

local Sidecar = {}

-- DocSettings:open deletes unreadable candidates and may silently fall back to a backup.
-- Inspect each candidate without changing it before allowing a destructive retirement.
local function protected(file)
    local f, _, errno = io.open(file, "rb")
    if not f then return errno ~= 2 end
    local text = f:read("*a")
    f:close()
    local data = assert(load(text, "@" .. file, "t", {}))()
    if type(data) ~= "table" or not next(data) then return true end
    for _, field in ipairs({"annotations", "highlight", "bookmarks", "handmade_toc", "handmade_flow_points"}) do
        for _, suffix in ipairs({"", "_paging", "_rolling"}) do
            local entries = data[field .. suffix]
            if entries ~= nil and next(entries) then return true end
        end
    end
    if type(data.book_style_tweak) == "string" and data.book_style_tweak ~= "" then return true end
    local note = data.summary and data.summary.note
    return type(note) == "string" and note ~= ""
end

local function has_user_data(path)
    if DocSettings:findCustomCoverFile(path) or DocSettings:findCustomMetadataFile(path) then return true end
    local name = DocSettings.getSidecarFilename(path)
    for _, location in ipairs({"doc", "dir", "hash"}) do
        if location ~= "hash" or DocSettings.isHashLocationEnabled() then
            local dir = DocSettings:getSidecarDir(path, location) .. "/"
            if protected(dir .. name) or protected(dir .. name .. ".old") then return true end
            if location == "doc" and protected(dir .. path:match("[^/]+$") .. ".lua") then return true end
        end
    end
    local history = DocSettings:getHistoryPath(path)
    return protected(history) or protected(history .. ".old") or protected(path .. ".kpdfview.lua")
end

function Sidecar.isProtected(path)
    local ok, result = pcall(has_user_data, path)
    return not ok or result
end

local function prepare(path)
    local file = DocSettings:findSidecarFile(path)
    if file then
        local previous = DocSettings.openSettingsFile(file)
        assert(next(previous.data), "unreadable existing sidecar")
        if previous:readSetting("partial_md5_checksum") then return end
    end
    local settings = DocSettings:open(path)
    settings:saveSetting("partial_md5_checksum", assert(util.partialMD5(path)))
    assert(settings:flush(), "could not flush sidecar")
end

function Sidecar.prepare(path)
    local ok, err = pcall(prepare, path)
    BookList.resetBookInfoCache(path)
    if not ok then require("logger").warn("Kovelia: cannot prepare sidecar", path, err) end
end

function Sidecar.purge(path)
    local ok, err = pcall(function()
        DocSettings:open(path):purge()
        BookList.resetBookInfoCache(path)
    end)
    if not ok then require("logger").warn("Kovelia: cannot purge sidecar", path, err) end
end

return Sidecar
