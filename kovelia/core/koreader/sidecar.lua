local DocSettings = require("docsettings")
local BookList = require("ui/widget/booklist")
local util = require("util")

local Sidecar = {}

-- DocSettings:open deletes unreadable candidates and may silently fall back to a backup.
-- Inspect each candidate without changing it before allowing a destructive retirement.
local function read_candidate(file)
    local f, err, errno = io.open(file, "rb")
    if not f and errno == 2 then return end
    assert(f, err)
    local text = f:read("*a")
    f:close()
    local data = assert(load(text, "@" .. file, "t", {}))()
    assert(type(data) == "table" and next(data), "invalid sidecar: " .. file)
    return data
end

local function protected(file)
    local data = read_candidate(file)
    if not data then return false end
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

local function visit_candidates(path, visit)
    local name = DocSettings.getSidecarFilename(path)
    for _, location in ipairs({"doc", "dir", "hash"}) do
        if location ~= "hash" or DocSettings.isHashLocationEnabled() then
            local dir = DocSettings:getSidecarDir(path, location) .. "/"
            if visit(dir .. name, location) or visit(dir .. name .. ".old", location) then return true end
            if location == "doc" and visit(dir .. path:match("[^/]+$") .. ".lua") then return true end
        end
    end
    local history = DocSettings:getHistoryPath(path)
    return visit(history) or visit(history .. ".old") or visit(path .. ".kpdfview.lua")
end

local function has_user_data(path)
    if DocSettings:findCustomCoverFile(path) or DocSettings:findCustomMetadataFile(path) then return true end
    return visit_candidates(path, protected)
end

function Sidecar.isProtected(path)
    local ok, result = pcall(has_user_data, path)
    return not ok or result
end

local function prepare(path, meta)
    local file = DocSettings:findSidecarFile(path)
    local primary, other
    visit_candidates(path, function(candidate)
        local data = read_candidate(candidate)
        if not data then return end
        if candidate == file then primary = data else other = true end
    end)
    if file and not primary then primary = assert(read_candidate(file), "unreadable existing sidecar") end
    if primary and primary.partial_md5_checksum and primary.doc_props then return end
    if not primary and other then error("non-primary sidecar candidate exists") end
    local settings = DocSettings:open(path)
    if settings:hasNot("partial_md5_checksum") then
        settings:saveSetting("partial_md5_checksum", assert(util.partialMD5(path)))
    end
    -- The hash metadata viewer indexes doc_props even before a book has been opened.
    if settings:hasNot("doc_props") then
        settings:saveSetting("doc_props", {title = meta.title or "", authors = meta.author or "", language = meta.language or "und"})
        settings:saveSetting("kovelia_placeholder", true)
    end
    assert(settings:flush(), "could not flush sidecar")
end

function Sidecar.prepare(path, meta)
    local ok, err = pcall(prepare, path, meta)
    BookList.resetBookInfoCache(path)
    if not ok then require("logger").warn("Kovelia: cannot prepare sidecar", path, err) end
end

-- doc_path is only the last writer. Even a marked placeholder can acquire state in FileManager.
local function unused_hash(data)
    for key in pairs(data) do
        if key ~= "partial_md5_checksum" and key ~= "doc_path" and key ~= "doc_props" and key ~= "kovelia_placeholder" then
            return false
        end
    end
    return data.partial_md5_checksum ~= nil
end

function Sidecar.purge(path)
    local ok, err = pcall(function()
        visit_candidates(path, function(file, location)
            -- Hash metadata follows content, not the path being retired.
            local data = read_candidate(file)
            if data and (location ~= "hash" or unused_hash(data)) then
                assert(os.remove(file))
                if location then DocSettings.removeSidecarDir(DocSettings:getSidecarDir(path, location)) end
            end
        end)
        DocSettings.setIsHashLocationEnabled(nil)
    end)
    BookList.resetBookInfoCache(path)
    if not ok then require("logger").warn("Kovelia: cannot purge sidecar", path, err) end
end

return Sidecar
