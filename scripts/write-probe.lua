-- Real-account write verification (BENCHMARK 4). Run by the account owner in their own terminal:
--   scripts/write-probe.sh <web provider/novel> <wenku id> <web folder A> <web folder B> [wenku folder]
-- It records the account's state, asks for confirmation, writes progress, moves a favorite A -> B,
-- removes it, checks that a paused account drops progress, and restores everything it touched, also
-- after a failure. Requests go through the same routes, models and transport as the worker's `api`
-- task, run synchronously. Results (no credentials) are written to docs/capabilities.json.
--
-- Test runs only: KOVELIA_PROBE_ORIGIN (loopback Novelia), KOVELIA_PROBE_USER / KOVELIA_PROBE_PASSWORD
-- and KOVELIA_PROBE_YES=1 replace the prompts.
pcall(require, "setupkoenv")
local root = assert(arg[1], "repository root required")
package.path = root .. "/?.lua;" .. package.path
if not pcall(require, "lfs") then package.loaded.lfs = require("libs/libkoreader-lfs") end
local JsonFast = require("kovelia.core.infra.json_fast")
local Http = require("kovelia.core.infra.http")
local Api = require("kovelia.adapters.novelia.tasks.api")
local Trust = require("kovelia.adapters.novelia.trust")

local web_arg, wenku_id, folder_a, folder_b, wenku_folder = arg[2], arg[3], arg[4], arg[5], arg[6]
local out_path = os.getenv("KOVELIA_PROBE_OUT") or (root .. "/docs/capabilities.json")
-- Only a loopback server may replace the site; the shortcuts that skip prompts exist only for it.
local test_origin = os.getenv("KOVELIA_PROBE_ORIGIN")
if test_origin and not test_origin:match("^http://127%.0%.0%.1:%d+$") then
    io.stderr:write("KOVELIA_PROBE_ORIGIN must be http://127.0.0.1:<port>\n")
    os.exit(2)
end
local function test_env(name) return test_origin and os.getenv(name) or nil end
local provider, novel = (web_arg or ""):match("^([%w]+)/(.+)$")
if not (provider and wenku_id and folder_a and folder_b) then
    io.stderr:write("usage: write-probe.sh <provider/novel> <wenku id> <web folder A> <web folder B> [wenku folder]\n")
    os.exit(2)
end

local function say(fmt, ...) io.stdout:write(string.format(fmt, ...) .. "\n"); io.stdout:flush() end

local function prompt(label, secret)
    io.stdout:write(label); io.stdout:flush()
    if secret then os.execute("stty -echo 2>/dev/null") end
    local line = io.read("*l")
    if secret then os.execute("stty echo 2>/dev/null"); io.stdout:write("\n") end
    return line
end

-- Synchronous worker context: the same Api.run the worker executes, without the bus.
local session = {token = nil, cookies = {}}
local ctx = {options = {test_origin = test_origin}}
function ctx.testMode() return test_origin ~= nil end
function ctx.session() return {token = session.token, cookies = session.cookies} end
function ctx.setCookies(c) session.cookies = c end
function ctx.http(o)
    return Http.new{origins = o.origins, test_mode = test_origin ~= nil, token = session.token, jar = o.jar,
        user_agent = o.user_agent, timeout = o.timeout}
end

local function req(origin, endpoint, params)
    local v, e = Api.run(ctx, {endpoint = endpoint, params = params or {}}, origin)
    if v == nil then error({step = endpoint, code = e and e.code, status = e and e.status}, 0) end
    return v
end
local function api(endpoint, params) return req(Trust.API, endpoint, params) end

local web = {kind = "web", provider_id = provider, novel_id = novel}
local wenku = {kind = "wenku", novel_id = wenku_id}
local function web_detail() return api("web_detail", web) end
local function wenku_detail() return api("wenku_detail", wenku) end

local username = test_env("KOVELIA_PROBE_USER") or prompt("Novelia 用户名：")
local auth = req(Trust.AUTH, "auth_login", {username = username,
    password = test_env("KOVELIA_PROBE_PASSWORD") or prompt("密码（不显示）：", true)})
session.token, session.cookies = auth.token, auth.cookies or {}

-- 1. State before any write.
local folders = api("favored_folders")
local function has(list, id) for _, f in ipairs(list) do if f.id == id then return true end end return false end
assert(has(folders.web, folder_a) and has(folders.web, folder_b) and folder_a ~= folder_b, "收藏夹 A、B 必须是两个不同的网络小说收藏夹")
wenku_folder = wenku_folder or folders.wenku[1].id
assert(has(folders.wenku, wenku_folder), "文库收藏夹不存在")
local before = {paused = api("paused_get").paused, web = web_detail(), wenku = wenku_detail()}
local original = {paused = before.paused, history = before.web.last_read_chapter_id, web_favored = before.web.favored,
    wenku_favored = before.wenku.favored}
say("当前状态：paused=%s，网站历史=%s，网络小说收藏=%s，文库收藏=%s", tostring(original.paused),
    tostring(original.history), tostring(original.web_favored), tostring(original.wenku_favored))
if original.paused then
    say("账号处于暂停记录状态：服务端会静默忽略进度写入，验证没有意义。请先在网站上取消暂停再运行。未执行任何写入。")
    os.exit(3)
end
local chapters = {}
for _, entry in ipairs(before.web.toc) do
    if type(entry.chapterId) == "string" then chapters[#chapters + 1] = entry.chapterId end
end
assert(#chapters >= 2, "测试作品至少需要两个章节")
local x = chapters[1] ~= original.history and chapters[1] or chapters[2]
local y = x == chapters[1] and chapters[2] or chapters[1]

say("\n将写入：")
say("  网络小说 %s/%s：阅读历史改为章节 %s，再在暂停状态下尝试写入 %s；收藏移入 %s → %s → 取消", provider, novel, x, y, folder_a, folder_b)
say("  文库 %s：收藏移入 %s → 取消", wenku_id, wenku_folder)
say("  账号级「暂停记录」会打开约数十秒，期间该账号在所有设备上的阅读都不会写入网站历史。")
say("  结束或出错时恢复：paused=%s，网站历史=%s，收藏=%s / %s", tostring(original.paused), tostring(original.history),
    tostring(original.web_favored), tostring(original.wenku_favored))
if test_env("KOVELIA_PROBE_YES") ~= "1" and prompt("输入 yes 继续：") ~= "yes" then
    say("已取消，未执行任何写入。")
    os.exit(4)
end

local steps = {}
local function step(name, fn)
    local ok, e = pcall(fn)
    steps[#steps + 1] = {step = name, ok = ok, error = not ok and (type(e) == "table" and e or {code = "SCRIPT_ERROR"}) or nil}
    say("%s %s", ok and "PASS" or "FAIL", name)
    if not ok then say("  %s", tostring(type(e) == "table" and (e.message or e.code) or e)) end
    if not ok then error(e, 0) end
end
local function expect(cond, message) if not cond then error({message = message}, 0) end end

-- 8. Restore whatever was changed; returns the items that could not be restored.
local function restore()
    local failed = {}
    local function try(name, fn)
        local ok, e = pcall(fn)
        if not ok then failed[#failed + 1] = name .. "：" .. tostring(type(e) == "table" and (e.message or e.code) or e) end
    end
    try("paused", function()
        api("paused_set", {paused = original.paused})
        expect(api("paused_get").paused == original.paused, "paused 未恢复")
    end)
    try("网站历史", function()
        if original.history then
            api("history_put", {provider_id = provider, novel_id = novel, chapter_id = original.history})
        else
            api("history_delete", web)
        end
        expect(web_detail().last_read_chapter_id == original.history, "网站历史未恢复")
    end)
    try("网络小说收藏", function()
        if original.web_favored then
            api("favorite_put", {kind = "web", provider_id = provider, novel_id = novel, folder_id = original.web_favored})
        else
            api("favorite_delete", web)
        end
        expect(web_detail().favored == original.web_favored, "网络小说收藏未恢复")
    end)
    try("文库收藏", function()
        if original.wenku_favored then
            api("favorite_put", {kind = "wenku", novel_id = wenku_id, folder_id = original.wenku_favored})
        else
            api("favorite_delete", wenku)
        end
        expect(wenku_detail().favored == original.wenku_favored, "文库收藏未恢复")
    end)
    return failed
end

local progress_ok, favorite_ok = false, false
local ok_run, run_err = pcall(function()
    step("2-3 写入进度并读回", function()
        api("history_put", {provider_id = provider, novel_id = novel, chapter_id = x})
        expect(web_detail().last_read_chapter_id == x, "读回的网站进度不是刚写入的章节")
    end)
    step("4 加入收藏夹 A", function()
        api("favorite_put", {kind = "web", provider_id = provider, novel_id = novel, folder_id = folder_a})
        expect(web_detail().favored == folder_a, "作品不在收藏夹 A")
    end)
    step("5 移动到收藏夹 B", function()
        api("favorite_put", {kind = "web", provider_id = provider, novel_id = novel, folder_id = folder_b})
        expect(web_detail().favored == folder_b, "作品没有移到收藏夹 B")
        local in_a = api("favored_web_list", {folder_id = folder_a, page_size = 100})
        for _, item in ipairs(in_a.items) do expect(item.novel_id ~= novel or item.provider_id ~= provider, "移动后作品仍在 A") end
    end)
    step("6 取消收藏", function()
        api("favorite_delete", {kind = "web", provider_id = provider, novel_id = novel, folder_id = folder_b})
        expect(web_detail().favored == nil, "取消收藏后仍显示已收藏")
    end)
    step("4-6 文库收藏写入与取消", function()
        api("favorite_put", {kind = "wenku", novel_id = wenku_id, folder_id = wenku_folder})
        expect(wenku_detail().favored == wenku_folder, "文库作品不在所选收藏夹")
        api("favorite_delete", wenku)
        expect(wenku_detail().favored == nil, "文库取消收藏后仍显示已收藏")
    end)
    favorite_ok = true
    step("7 暂停记录时写入不生效", function()
        api("paused_set", {paused = true})
        expect(api("paused_get").paused == true, "无法打开暂停记录")
        api("history_put", {provider_id = provider, novel_id = novel, chapter_id = y})
        expect(web_detail().last_read_chapter_id == x, "暂停记录时写入仍然生效")
    end)
    progress_ok = true
end)
local unrestored = restore()
say("恢复：%s", #unrestored == 0 and "全部完成" or ("以下项目需要手动处理：" .. table.concat(unrestored, "；")))

local function verdict(ok) return ok and #unrestored == 0 and "verified" or "unverified" end
local report = {
    generated_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    origin = test_origin and "loopback" or "https://n.novelia.cc",
    progress_write = verdict(progress_ok),
    favorite_write = verdict(favorite_ok),
    works = {web = provider .. "/" .. novel, wenku = wenku_id},
    steps = steps,
    restored = #unrestored == 0,
    unrestored = unrestored,
    error = not ok_run and (type(run_err) == "table" and run_err or {code = "SCRIPT_ERROR"}) or nil,
}
local f = assert(io.open(out_path, "wb"))
f:write(assert(JsonFast.encode(report)))
f:close()
say("结果已写入 %s：progress_write=%s，favorite_write=%s", out_path, report.progress_write, report.favorite_write)
os.exit((ok_run and #unrestored == 0) and 0 or 1)
