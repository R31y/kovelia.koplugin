-- Stage 4 native verification of the publication tasks on the production worker against the loopback
-- Novelia (spec/helpers/novelia_server.py): `chapter` per profile (missing translations, illustrations
-- scaled or missing), `pack` into EPUBs that EPUBCheck accepts with no error or warning, `cover`, and
-- `wenku_volume` with streamed SHA-256 and the libarchive read-back (P4 on the 63 MiB sample when
-- KOVELIA_P4_SAMPLE is set). Records E6 and worker memory (P6) in KOVELIA_RESULT_FILE.
-- luacheck: globals G_defaults G_reader_settings
require("setupkoenv")
local root = assert(os.getenv("KOVELIA_SOURCE_DIR"))
local evidence = assert(os.getenv("KOVELIA_EVIDENCE_DIR"))
local result_file = os.getenv("KOVELIA_RESULT_FILE")
local p4_sample = os.getenv("KOVELIA_P4_SAMPLE")
local epubcheck = os.getenv("KOVELIA_EPUBCHECK") or "/opt/esjzone-dev/epubcheck-5.2.1/epubcheck.jar"
package.path = root .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(evidence .. "/settings.reader.lua")
local Device = require("device")
require("document/canvascontext"):init(Device)
local UIManager = require("ui/uimanager")
local socket = require("socket")
local http = require("socket.http")
local ltn12 = require("ltn12")
local lfs = require("libs/libkoreader-lfs")
local rapidjson = require("rapidjson")
local Bus = require("kovelia.core.worker.bus")
local Telemetry = require("kovelia.core.infra.telemetry")
local Language = require("kovelia.domain.language")
local CoverCodec = require("kovelia.core.infra.cover_codec")
local Specs = require("kovelia.adapters.novelia.tasks.specs")

local results = {}
local port_file, pid_file = evidence .. "/novelia.port", evidence .. "/novelia.pid"
os.execute(string.format("python3 %q %q >%q 2>&1 & echo $! > %q", root .. "/spec/helpers/novelia_server.py",
    port_file, evidence .. "/novelia.log", pid_file))
local port
for _ = 1, 100 do
    local f = io.open(port_file, "rb")
    if f then port = tonumber(f:read("*a")); f:close() end
    if port then break end
    socket.sleep(0.05)
end
assert(port, "loopback Novelia did not start")
local base = "http://127.0.0.1:" .. port
local function kill_server()
    local f = io.open(pid_file, "rb")
    local pid = f and tonumber(f:read("*a"))
    if f then f:close() end
    if pid then os.execute("kill " .. pid .. " >/dev/null 2>&1") end
end
local function ctl(op)
    local body = rapidjson.encode(op)
    local ok, code = http.request{url = base .. "/__ctl", method = "POST", source = ltn12.source.string(body),
        headers = {["Content-Type"] = "application/json", ["Content-Length"] = tostring(#body)}, sink = ltn12.sink.null()}
    assert(ok and code == 200, "control " .. tostring(op.op))
end

local function wait_until(pred, timeout, what)
    local deadline = Telemetry.monotonicNow() + (timeout or 15)
    while not pred() do
        assert(Telemetry.monotonicNow() < deadline, "timed out: " .. tostring(what))
        coroutine.yield()
    end
end

local out_dir = evidence .. "/out"
lfs.mkdir(out_dir)
local function copy(src, dst)
    local i = assert(io.open(src, "rb")); local o = assert(io.open(dst, "wb"))
    while true do local c = i:read(262144); if not c then break end; o:write(c) end
    i:close(); o:close()
    return dst
end
local function slurp(path) local f = assert(io.open(path, "rb")); local d = f:read("*a"); f:close(); return d end

local bus
-- Runs one job; keep(value) runs inside the callback, while the staged files still exist.
local function job(op, payload, keep)
    local done, value, err, keep_ok, keep_err = false, nil, nil, true, nil
    local t0 = Telemetry.monotonicNow()
    bus:submit(op, payload, nil, function(v, e)
        if v and keep then keep_ok, keep_err = pcall(keep, v) end
        done, value, err = true, v, e
    end)
    wait_until(function() return done end, 120, op)
    assert(keep_ok, "keep failed: " .. tostring(keep_err))
    return value, err, Telemetry.monotonicNow() - t0
end

-- RSS includes shared library code mapped by the first image or archive task; Anonymous is the heap.
local function worker_mem(pid)
    local f = io.open("/proc/" .. pid .. "/status", "rb")
    if not f then return {} end
    local s = f:read("*a"); f:close()
    local out = {rss_kib = tonumber(s:match("VmRSS:%s*(%d+)")), hwm_kib = tonumber(s:match("VmHWM:%s*(%d+)"))}
    local r = io.open("/proc/" .. pid .. "/smaps_rollup", "rb")
    if r then
        local t = r:read("*a"); r:close()
        out.pss_kib = tonumber(t:match("\nPss:%s*(%d+)"))
        out.anon_kib = tonumber(t:match("\nAnonymous:%s*(%d+)"))
        out.file_rss_kib = out.rss_kib and out.anon_kib and out.rss_kib - out.anon_kib or nil
    end
    return out
end

-- Memory of the worker alive now (a recycled worker is replaced by the ping).
local function live_mem()
    local v
    bus:submit("ping", {}, nil, function(r) v = r end)
    local deadline = Telemetry.monotonicNow() + 15
    while not v do
        assert(Telemetry.monotonicNow() < deadline, "ping")
        coroutine.yield()
    end
    local m = worker_mem(v.pid)
    m.pid = v.pid
    return m
end

-- Review r6 P1-12: the worker after one kind of heavy task, settled (2 s without work): which worker it
-- is, RSS split into heap (Anonymous) and file-backed pages (shared libraries mapped by the first image
-- or archive task), and its peak. The heap is back within 2 MiB of idle in place, or the worker was
-- replaced; RSS beyond that is file-backed and reported as such.
local p6_stages, starts = {}, {}
local function begin_stage(label)
    starts[label] = live_mem().pid
end

local function settled(label, idle)
    local t = Telemetry.monotonicNow() + 2
    while Telemetry.monotonicNow() < t do coroutine.yield() end
    local m = live_mem()
    local start = assert(starts[label])
    m.label, m.start_pid, m.end_pid = label, start, m.pid
    m.recycled = m.start_pid ~= m.end_pid
    assert(m.start_pid == start and m.recycled == (start ~= m.pid), "stage ping identities: " .. label)
    m.rss_delta_kib = m.rss_kib - idle.rss_kib
    m.anon_delta_kib = m.anon_kib - idle.anon_kib
    m.file_delta_kib = m.file_rss_kib - idle.file_rss_kib
    assert(m.recycled or m.anon_delta_kib <= 2048, string.format("%s: heap back within 2 MiB of idle in place: +%d KiB", label, m.anon_delta_kib))
    p6_stages[#p6_stages + 1] = m
    return m
end

-- Kept chapter: the fragment and its illustrations copied out of staging, in pack's input shape.
local function keeper(name)
    local kept = {}
    return kept, function(v)
        kept.value = v
        kept.chapter = {chapter_key = v.chapter_id, title = v.title, content_revision = v.content_revision,
            path = copy(v.xhtml_path, out_dir .. "/" .. name .. ".xhtml")}
        kept.assets = {}
        for i, a in ipairs(v.assets) do
            kept.assets[i] = {name = a.name, media_type = a.media_type, content_revision = a.content_revision,
                path = copy(a.path, out_dir .. "/" .. name .. "-" .. i .. "." .. a.name:match("%.(%w+)$")), width = a.width,
                height = a.height}
        end
    end
end

local function check_epub(path)
    local status = os.execute(string.format("java -jar %q --failonwarnings %q > %q 2>&1", epubcheck, path, path .. ".check.txt"))
    return status == 0 or status == true, slurp(path .. ".check.txt")
end

local function pack(name, chapters, assets, language)
    local kept
    local v, e, dt = job("pack", {title = "测试网络小说 " .. name, author = "作者", book_id = "web:hameln:100", revision = name,
        language = language or "zh-CN", source_url = "https://n.novelia.cc/novel/hameln/100", chapters = chapters,
        assets = assets}, function(r) kept = copy(r.path, out_dir .. "/" .. name .. ".epub") end)
    assert(v, "pack " .. name .. ": " .. tostring(e and e.code) .. " " .. tostring(e and e.message))
    return kept, v, dt
end

local scenario = function()
    -- Staging on a Linux filesystem, as on the device: the evidence directory may be a Windows mount.
    local staging = (os.getenv("KOVELIA_DATA_TMP") or "/tmp") .. "/kovelia-publish-" .. os.time() .. "-" .. math.random(1e6)
    lfs.mkdir(staging)
    bus = Bus.new{plugin_root = root, staging_dir = staging, idle_timeout_s = 5,
        bootstrap_module = "spec.helpers.stage4_bootstrap", task_lanes = Specs.lanes(),
        worker_options = {test_origin = base}, config = {test_mode = true}}
    -- Every worker that exits reports its peak (VmHWM) in its bye; all of them count for P6.
    local byes = {}
    rawset(bus, "_settleFrame", function(self, msg, ...)
        if msg.kind == "bye" then byes[#byes + 1] = {epoch = msg.epoch, payload = msg.payload} end
        return Bus._settleFrame(self, msg, ...)
    end)
    local pong
    bus:submit("ping", {}, nil, function(v) pong = v end)
    wait_until(function() return pong end, 15, "worker")
    results.worker_idle = worker_mem(pong.pid)
    local zh = assert(Language.effective({mode = "zh", translators = {"sakura", "gpt"}}, "web"))
    local zh_ja = assert(Language.effective({mode = "zh_ja", translators = {"sakura"}}, "web"))
    local gpt = assert(Language.effective({mode = "zh", translators = {"gpt", "youdao"}}, "web"))
    local ref = {provider_id = "hameln", novel_id = "100"}
    local function chapter(id, profile, extra)
        local p = {provider_id = ref.provider_id, novel_id = ref.novel_id, chapter_id = id, profile = profile,
            max_w = 600, max_h = 800}
        for k, v in pairs(extra or {}) do p[k] = v end
        return p
    end

    -- 1. Profiles: zh, bilingual, missing paragraphs, a chapter without translation.
    local c1, k1 = keeper("c1")
    assert(job("chapter", chapter("1", zh), k1))
    local x1 = slurp(c1.chapter.path)
    assert(x1:find("<p>第1话正文 1 &amp; &lt;tag&gt;</p>", 1, true) and not x1:find("第1話の本文", 1, true), "zh text")
    assert(c1.value.title == "第1话" and c1.value.complete and c1.value.next_id == "2" and #c1.value.assets == 0)
    local c2, k2 = keeper("c2")
    assert(job("chapter", chapter("2", zh_ja), k2))
    local x2 = slurp(c2.chapter.path)
    assert(x2:find('<p>第2话正文 1 &amp; &lt;tag&gt;</p>\n<p class="kvl-ja">第2話の本文 1 &amp; &lt;tag&gt;</p>', 1, true), "bilingual")
    local cp, kp = keeper("partial")
    assert(job("chapter", chapter("partial", gpt), kp))
    local xp = slurp(cp.chapter.path)
    assert(cp.value.missing_paragraphs == 1 and xp:find("保留原文（1 段）", 1, true) and xp:find("<p>二段目</p>", 1, true)
        and xp:find("<p>第一段</p>", 1, true) and not xp:find("只有一段", 1, true), "partial translation")
    local _, nt = job("chapter", chapter("untranslated", zh))
    assert(nt and nt.code == "NO_CHAPTER_TRANSLATION" and nt.message == "本话没有所选译源的译文", "no silent source switch")
    local co, ko = keeper("original")
    local original = assert(Language.original("web"))
    assert(job("chapter", chapter("untranslated", original), ko))
    assert(co.value.original_only and co.value.profile_key == original.key and slurp(co.chapter.path):find("<p>原文だけ</p>", 1, true))
    print("PASS chapter: zh, bilingual, partial translation keeps originals, no translation refused, original on request")

    -- 2. E6: ten illustrations, one larger than the screen (scaled), one missing (placeholder).
    local ci, ki = keeper("img10")
    begin_stage("images")
    local _, _, e6 = job("chapter", chapter("img10", zh), ki)
    results.e6_chapter_10_images_ms = e6 * 1000
    local iv = ci.value
    assert(#iv.assets == 11 and iv.missing_images == 1 and not iv.complete, "11 illustrations, 1 missing")
    local big
    for _, a in ipairs(ci.assets) do if a.width > 320 then big = a end end
    assert(big and big.width <= 600 and big.height <= 800 and big.media_type == "image/png", "large illustration scaled")
    assert(slurp(big.path):sub(1, 8) == "\137PNG\r\n\26\n")
    assert(slurp(ci.chapter.path):find("［插图未能下载］", 1, true))
    results.worker_after_images = settled("images", results.worker_idle)
    print(string.format("PASS chapter: 10 illustrations + 1 scaled to %dx%d + 1 placeholder in %.0f ms (E6)", big.width, big.height, e6 * 1000))

    -- Force a real idle exit between stages, never credited to the next task.
    bus._idle_timeout_s = 60
    wait_until(function() return not bus:_probeRunning() end, 12, "inter-stage idle exit")

    -- 2b. Chapter near the 64 MiB total illustration budget (P1-10 / P1-11): 5 distinct valid PNGs of
    -- ~13 MiB each (~65 MiB total); first 4 fit (~52 MiB kept), 5th exceeds the remaining budget and
    -- becomes a placeholder. Included in P6 VmHWM accounting.
    do
        local Zlib = require("kovelia.core.infra.zlib_stream")
        local function u32be(n)
            return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
                math.floor(n / 256) % 256, n % 256)
        end
        local function png_chunk(tag, body)
            return u32be(#body) .. tag .. body .. u32be(Zlib.crc32(0, tag .. body))
        end
        local base_png = slurp(ci.assets[1].path)
        local iend_pos = assert(base_png:find("IEND", 1, true)) - 4
        local head_part, tail_part = base_png:sub(1, iend_pos - 1), base_png:sub(iend_pos)
        local pad_body = string.rep("P", 13 * 1024 * 1024)
        local budget_paths = {}
        for i = 1, 5 do
            local p = staging .. "-budget" .. i .. ".png"
            local chunk = png_chunk("tEXt", "kvl" .. i .. "\0" .. pad_body)
            local f = assert(io.open(p, "wb")); f:write(head_part, chunk, tail_part); f:close()
            ctl{op = "image_file", name = "budget" .. i .. ".png", path = p}
            budget_paths[i] = p
        end
        local cb, kb = keeper("cb")
        begin_stage("imgbudget")
        assert(starts.imgbudget ~= results.worker_after_images.end_pid, "inter-stage worker change")
        local cbv, cbe = job("chapter", chapter("imgbudget", zh), kb)
        assert(cbv, "imgbudget chapter failed: " .. tostring(cbe and cbe.code) .. " " .. tostring(cbe and cbe.message))
        local kept_bytes = 0
        for _, a in ipairs(cb.value.assets) do kept_bytes = kept_bytes + a.bytes end
        assert(#cb.assets == 4 and cb.value.missing_images == 1 and not cb.value.complete,
            string.format("4 kept under 64 MiB budget, 1 placeholder (got %d assets, %d missing)", #cb.assets, cb.value.missing_images))
        assert(kept_bytes > 50 * 1024 * 1024 and kept_bytes <= 64 * 1024 * 1024, "kept bytes near 64 MiB: " .. kept_bytes)
        assert(slurp(cb.chapter.path):find("［插图未能下载］", 1, true), "5th image turned into placeholder")
        for _, p in ipairs(budget_paths) do os.remove(p) end
        results.chapter_image_budget = {kept_assets = #cb.assets, missing_images = cb.value.missing_images, kept_bytes = kept_bytes}
        results.worker_after_imgbudget = settled("imgbudget", results.worker_idle)
        print(string.format("PASS chapter budget: %d assets (%.1f MiB) kept under 64 MiB cap, 5th rejected to placeholder",
            #cb.assets, kept_bytes / 1048576))
    end

    -- 3. pack: single chapter, three-chapter bilingual with illustrations; EPUBCheck, no error or warning.
    begin_stage("pack")
    local single = pack("single", {c1.chapter}, {})
    local assets = {}
    for _, a in ipairs(ci.assets) do assets[#assets + 1] = a end
    local multi, mv, pack_s = pack("multi", {c2.chapter, cp.chapter, ci.chapter}, assets)
    assert(#mv.anchors == 3 and mv.anchors[3].chapter_key == "img10" and #mv.sha256 == 64)
    local ja = pack("ja", {co.chapter}, {}, "ja")
    results.pack_three_chapters_ms = pack_s * 1000
    results.worker_after_pack = settled("pack", results.worker_idle)
    -- A fragment changed after it was staged is refused while copying.
    local tampered = {chapter_key = "x", title = "x", path = copy(c1.chapter.path, out_dir .. "/t.xhtml"),
        content_revision = c1.chapter.content_revision}
    local tf = assert(io.open(tampered.path, "ab")); tf:write("<p>!</p>"); tf:close()
    begin_stage("pack_failed")
    local _, te = job("pack", {title = "t", book_id = "b", revision = "t", language = "zh-CN", source_url = "https://n.novelia.cc/x",
        chapters = {tampered}})
    assert(te and te.code == "EPUB_BUILD_FAILED", "changed fragment refused")
    settled("pack_failed", results.worker_idle)
    local checks = {}
    for _, path in ipairs({single, multi, ja}) do
        local ok, report = check_epub(path)
        assert(ok, "EPUBCheck " .. path .. "\n" .. report)
        checks[#checks + 1] = path:match("[^/]+$")
    end
    results.epubcheck = checks
    print("PASS pack: single, bilingual with 11 illustrations, Japanese; EPUBCheck 0 errors / 0 warnings; changed fragment refused")

    -- 3b. Production-manifest 128- and 256-chapter packs with real Epub.digest/fileDigest revisions
    -- (enforcing copy verification in epub_writer), unique + deduplicated shared assets, read back via
    -- Verify.epub + libarchive OPF/member verification. Counted in P6 VmHWM.
    do
        local Epub = require("kovelia.core.infra.epub_writer")
        local Verify = require("kovelia.adapters.novelia.wenku_verify")
        local ffi = require("ffi")
        require("ffi/libarchive_h")
        local lib = ffi.loadlib("archive", "13")
        local function inspect_epub(epub_path)
            local ar, en = lib.archive_read_new(), lib.archive_entry_new()
            lib.archive_read_support_format_all(ar)
            lib.archive_read_support_filter_all(ar)
            assert(lib.archive_read_open_filename(ar, epub_path, 262144) == 0)
            local images, opf_xml, members, pages = 0, nil, {}, {}
            local buf = ffi.new("char[65536]")
            while lib.archive_read_next_header2(ar, en) == 0 do
                local name = ffi.string(lib.archive_entry_pathname(en))
                members[name] = true
                if name:match("^OEBPS/images/") then images = images + 1 end
                if name:match("%.opf$") or name:match("%.xhtml$") then
                    local chunks = {}
                    while true do
                        local n = tonumber(lib.archive_read_data(ar, buf, 65536))
                        if n <= 0 then break end
                        chunks[#chunks + 1] = ffi.string(buf, n)
                    end
                    if name:match("%.opf$") then opf_xml = table.concat(chunks) else pages[name] = table.concat(chunks) end
                end
            end
            lib.archive_read_close(ar); lib.archive_free(ar); lib.archive_entry_free(en)
            local spine_count = 0
            Verify.walk(assert(opf_xml), function(e) if e.name == "itemref" then spine_count = spine_count + 1 end end)
            -- Review r6 P1-10: every illustration a chapter refers to resolves to a member of the archive.
            local refs = 0
            for page, xhtml in pairs(pages) do
                local dir = page:match("^(.*)/[^/]*$") or ""
                for src in xhtml:gmatch('<img[^>]-src="([^"]+)"') do
                    local parts = {}
                    for part in (dir .. "/" .. src):gmatch("[^/]+") do
                        if part == ".." then parts[#parts] = nil elseif part ~= "." then parts[#parts + 1] = part end
                    end
                    local member = table.concat(parts, "/")
                    assert(members[member], page .. " refers to a missing member: " .. src)
                    refs = refs + 1
                end
            end
            return spine_count, images, refs
        end
        local base_png = slurp(ci.assets[1].path)
        local iend_pos = assert(base_png:find("IEND", 1, true)) - 4
        local head_part, tail_part = base_png:sub(1, iend_pos - 1), base_png:sub(iend_pos)
        local Zlib = require("kovelia.core.infra.zlib_stream")
        local function make_png(tag, dest)
            local body = tag .. "\0payload"
            local t = "tEXt"
            local len_b = string.char(0, 0, math.floor(#body / 256) % 256, #body % 256)
            local crc = Zlib.crc32(0, t .. body)
            local crc_b = string.char(math.floor(crc / 16777216) % 256, math.floor(crc / 65536) % 256,
                math.floor(crc / 256) % 256, crc % 256)
            local f = assert(io.open(dest, "wb")); f:write(head_part, len_b, t, body, crc_b, tail_part); f:close()
            return assert(Epub.fileDigest(dest))
        end
        local pack_root = out_dir .. "/mpack"
        os.execute("mkdir -p '" .. pack_root .. "/content'")
        local AccountDB = require("kovelia.services.storage.account_db")
        local Hash = require("kovelia.core.infra.hash")
        local library = require("kovelia.services.library").new{}
        local store = require("kovelia.core.infra.sql_store").new{root = staging .. "-pack", methods = AccountDB.STORE_METHODS,
            generation_methods = AccountDB.GENERATION_METHODS,
            open = function() return AccountDB.open(staging .. "-pack/account.sqlite3", {account_key = "publish"}) end}
        assert(library:_mkdir(store.root))
        local reading = require("kovelia.services.reading").new{bus = bus, library = library, account = function() return store end}
        local book = {ref = require("kovelia.domain.identity").book("web", "hameln", "100"), detail = {}}
        local function stage_asset(a)
            local path = copy(pack_root .. "/" .. a.path, store.root .. "/" .. a.path:match("[^/]+$"))
            local bytes = slurp(path)
            return {path = path, name = a.name, sha256 = Hash.sha256(bytes), bytes = #bytes,
                content_revision = a.content_revision, media_type = a.media_type}
        end
        -- 16 shared assets + up to 128 unique assets (valid PNGs with real fileDigest revisions).
        local shared = {}
        for s = 1, 16 do
            local rel = "content/shared-" .. s .. ".png"
            local rev = make_png("sh" .. s, pack_root .. "/" .. rel)
            shared[s] = {name = "images/shared-" .. s .. ".png", path = rel, media_type = "image/png", content_revision = rev}
        end
        local unique = {}
        for u = 1, 128 do
            local rel = "content/uniq-" .. u .. ".png"
            local rev = make_png("un" .. u, pack_root .. "/" .. rel)
            unique[u] = {name = "images/uniq-" .. u .. ".png", path = rel, media_type = "image/png", content_revision = rev}
        end
        results.manifest_packs = {}
        for _, spec in ipairs({{n = 128, uniq = 64}, {n = 256, uniq = 128}}) do
            local fragments = {}
            for i = 1, spec.n do
                local sh = shared[((i - 1) % 16) + 1]
                local img_tags = '<img src="' .. sh.name .. '" alt=""/>'
                local chapter_assets = {stage_asset(sh)}
                if i <= spec.uniq then
                    local un = unique[i]
                    img_tags = img_tags .. '<img src="' .. un.name .. '" alt=""/>'
                    chapter_assets[2] = stage_asset(un)
                end
                local xhtml = "<p>第" .. i .. "话正文。</p>" .. img_tags
                local rel = "content/ch-" .. spec.n .. "-" .. i .. ".xhtml"
                local f = assert(io.open(pack_root .. "/" .. rel, "wb")); f:write(xhtml); f:close()
                fragments[i] = assert(library:commitFragment(store, book.ref.key, {
                    xhtml_path = pack_root .. "/" .. rel, xhtml_sha256 = Hash.sha256(xhtml), bytes = #xhtml,
                    chapter_id = "c" .. i, title = "第" .. i .. "话", profile_key = zh.key, complete = true,
                    content_revision = Epub.digest(xhtml), assets = chapter_assets}))
            end
            if spec.n == 128 then begin_stage("pack_256") end
            local pv, pe, done
            local start = Telemetry.monotonicNow()
            reading:pack(assert(reading:context()), book, zh, fragments, {kind = "volume", family_key = "big" .. spec.n,
                title = "大卷" .. spec.n, pinned = true}, function(value, err) pv, pe, done = value, err, true end)
            assert(library.pins[fragments[1].path] and library.pins[fragments[1].assets[1].path], "production manifest holds files")
            wait_until(function() return done end, 60, "production manifest pack")
            local dt = Telemetry.monotonicNow() - start
            assert(pv and not next(library.pins), "manifest pack " .. spec.n .. ": " .. tostring(pe and pe.code))
            local epub_path = copy(pv.path, out_dir .. "/manifest-" .. spec.n .. ".epub")
            assert(Verify.epub(epub_path), "Verify.epub passes on manifest " .. spec.n)
            local spine_n, img_n, refs = inspect_epub(epub_path)
            local want_imgs = 16 + spec.uniq
            assert(spine_n == spec.n and img_n == want_imgs and refs == spec.n + spec.uniq,
                string.format("manifest %d: spine=%d images=%d refs=%d (want %d, %d, %d)", spec.n, spine_n, img_n, refs, spec.n,
                    want_imgs, spec.n + spec.uniq))
            local checked = false
            if spec.n == 128 then
                local ok_check, report = check_epub(epub_path)
                assert(ok_check, "EPUBCheck on the 128-chapter book: " .. tostring(report))
                checks[#checks + 1] = epub_path:match("[^/]+$")
                checked = true
            end
            results.manifest_packs[tostring(spec.n)] = {chapters = spine_n, images = img_n, image_refs = refs, ms = dt * 1000,
                bytes = pv.bytes, epubcheck = checked}
        end
        store:close()
        os.execute("rm -rf '" .. store.root .. "'")
        results.worker_after_pack_256 = settled("pack_256", results.worker_idle)
        print(string.format("PASS manifest packs: 128 ch (80 imgs, %.0f ms) & 256 ch (144 imgs, %.0f ms) verified via libarchive",
            results.manifest_packs["128"].ms, results.manifest_packs["256"].ms))
    end

    -- 4. cover.
    local cover
    begin_stage("cover")
    assert(job("cover", {url = base .. "/img/big.png", max_w = 300, max_h = 450}, function(v)
        local bb = assert(CoverCodec.decode(v, slurp(v.path)))
        cover = {w = bb:getWidth(), h = bb:getHeight()}
        bb:free()
    end))
    assert(cover.w <= 300 and cover.h <= 450 and cover.h > cover.w)
    local _, ce = job("cover", {url = "http://10.0.0.1/x.png"})
    assert(ce and ce.code ~= nil, "a non-public cover address is refused")
    settled("cover", results.worker_idle)
    -- Progressive JPEGs (real files, KOReader's TurboJPEG): one just under the coefficient budget is
    -- decoded by the worker (its peak counts in P6 below); one over it is refused from its header.
    local tj = require("ffi").loadlib("turbojpeg", "0.5.0", "turbojpeg", "0.4.0", "turbojpeg", "0.3.0", "turbojpeg")
    require("ffi/turbojpeg_h")
    local ffi = require("ffi")
    local function progressive(name, w, h, subsamp)
        local src = ffi.new("unsigned char[?]", w * h * 3)
        for i = 0, w * h * 3 - 1, 7 do src[i] = (i * 31) % 251 end
        local handle = tj.tj3Init(tj.TJINIT_COMPRESS)
        tj.tj3Set(handle, tj.TJPARAM_SUBSAMP, subsamp)
        tj.tj3Set(handle, tj.TJPARAM_QUALITY, 80)
        tj.tj3Set(handle, tj.TJPARAM_PROGRESSIVE, 1)
        local out, size = ffi.new("unsigned char*[1]"), ffi.new("size_t[1]")
        assert(tj.tj3Compress8(handle, src, w, w * 3, h, tj.TJPF_RGB, out, size) == 0, "progressive JPEG encoded")
        local path = staging .. "-" .. name
        local f = assert(io.open(path, "wb")); f:write(ffi.string(out[0], size[0])); f:close()
        tj.tj3Free(out[0]); tj.tj3Destroy(handle)
        ctl{op = "image_file", name = name, path = path}
        return path
    end
    local near = progressive("near.jpg", 2880, 2880, tj.TJSAMP_420)
    local _, _, near_info = require("kovelia.core.infra.image_probe").dimensions(slurp(near), "image/jpeg")
    assert(near_info.progressive and near_info.coef_bytes <= 24 * 1024 * 1024, "the near-limit file is within the budget")
    begin_stage("progressive")
    assert(job("cover", {url = base .. "/img/near.jpg", max_w = 300, max_h = 450}), "a progressive JPEG near the budget")
    results.worker_after_progressive = settled("progressive", results.worker_idle)
    progressive("over.jpg", 3000, 3000, tj.TJSAMP_444)
    begin_stage("cover_over")
    local _, oe = job("cover", {url = base .. "/img/over.jpg", max_w = 300, max_h = 450})
    assert(oe and oe.code == "COVER_TOO_LARGE", "a progressive JPEG over the budget is refused: " .. tostring(oe and oe.code))
    settled("cover_over", results.worker_idle)
    print("PASS cover: decoded, scaled and compressed; private address refused; progressive JPEG budget")

    -- 5. wenku_volume: verified EPUB and TXT, bad files never returned.
    local wzh = assert(Language.effective({mode = "zh", translators = {"sakura", "baidu"}}, "wenku"))
    local wid = "64a0000000000000000000a1"
    local function volume(vol, profile)
        local staged_left
        local v, e, dt = job("wenku_volume", {novel_id = wid, volume_id = vol, profile = profile or wzh}, function(r)
            staged_left = lfs.attributes(r.path, "mode")
        end)
        return v, e, staged_left, dt
    end
    begin_stage("volumes")
    local ev, _, left = volume("第一卷.epub")
    assert(ev and ev.format == "epub" and ev.members == 7 and left == "file" and ev.filename == "zh.Ys.第一卷.epub")
    local tv = assert(volume("第二卷.txt"))
    assert(tv.format == "txt")
    local _, bad = volume("tampered.epub")
    assert(bad and bad.code == "INVALID_FILE", "CRC damage refused")
    local _, page = volume("html.epub")
    assert(page and page.code == "INVALID_FILE")
    local _, jp = volume("x.epub", {protocol_mode = "jp", translators = {}, key = "k"})
    assert(jp and jp.code == "INVALID_REQUEST")
    local left_over = 0
    for name in lfs.dir(staging) do if name ~= "." and name ~= ".." then left_over = left_over + 1 end end
    results.worker_after_volumes = settled("volumes", results.worker_idle)
    print("PASS wenku_volume: EPUB and TXT verified, CRC damage and web pages refused, ja refused")

    -- 6. P4 on the 63 MiB sample.
    local prepared_pid
    if p4_sample then
        ctl{op = "volume_file", volume = "p4.epub", path = p4_sample}
        -- An idle exit during parent-side preparation must not count as a final-stage recycle.
        wait_until(function() return not bus:_probeRunning() end, 75, "P4 preparation idle exit")
        local p = io.popen("sha256sum " .. string.format("%q", p4_sample)); local want = p:read("*a"):match("^(%x+)"); p:close()
        -- The parent's part: the staged file moved into an account and registered (one transaction).
        local SqlStore = require("kovelia.core.infra.sql_store")
        local AccountDB = require("kovelia.services.storage.account_db")
        local Library = require("kovelia.services.library")
        -- Three full downloads + commits: the gates use the medians of three, and every round's
        -- timings are retained verbatim so no field mixes round 1 with the median of 3.
        local p4_runs, sha_runs, verify_runs, dl_runs, commit_runs, total_runs = {}, {}, {}, {}, {}, {}
        local last_v, reference_runs = nil, {}
        for run_i = 1, 3 do
            local acct_root = staging .. "-p4-account-" .. run_i
            os.execute("rm -rf '" .. acct_root .. "' && mkdir -p '" .. acct_root .. "'")
            local acct = SqlStore.new{root = acct_root, methods = AccountDB.STORE_METHODS,
                generation_methods = AccountDB.GENERATION_METHODS,
                open = function() return AccountDB.open(acct_root .. "/account.sqlite3", {account_key = "p4"}) end}
            if run_i == 1 then
                prepared_pid = live_mem().pid
                assert(prepared_pid ~= results.worker_after_volumes.end_pid, "worker changed during P4 preparation")
                begin_stage("final")
            end
            local commit_s
            local rv, re, rtotal = job("wenku_volume", {novel_id = wid, volume_id = "p4.epub", profile = wzh, p4_control = true}, function(r)
                local c0 = Telemetry.monotonicNow()
                assert(Library.new{}:commitPublication(acct, {book_key = "wenku:p4", kind = "wenku", family_key = "p4.epub",
                    profile_key = wzh.key, title = "P4", chapters = {}, pinned = true, format = "epub"}, r.path, r.sha256, r.bytes))
                commit_s = Telemetry.monotonicNow() - c0
            end)
            acct:close()
            os.execute("rm -rf '" .. acct_root .. "'")
            assert(rv, "P4 download round " .. run_i .. ": " .. tostring(re and re.code))
            assert(rv.sha256 == want, "streamed SHA-256 matches round " .. run_i)
            assert(rv.control_sha256 == want, "same sample for the P4 control")
            reference_runs[run_i] = rv.libcrypto_sha256_ms
            rtotal = rtotal - rv.control_s
            last_v = rv
            p4_runs[run_i] = {libcrypto_sha256_ms = rv.libcrypto_sha256_ms, download_ms = rv.download_s * 1000, sha256_ms = rv.sha256_s * 1000,
                verify_ms = rv.verify_s * 1000, verify_read_bytes = rv.verify_read_bytes,
                parent_commit_ms = commit_s * 1000, total_ms = rtotal * 1000}
            sha_runs[run_i], verify_runs[run_i] = rv.sha256_s * 1000, rv.verify_s * 1000
            dl_runs[run_i], commit_runs[run_i], total_runs[run_i] = rv.download_s * 1000, commit_s * 1000, rtotal * 1000
        end
        local function med3(t) local c = {t[1], t[2], t[3]}; table.sort(c); return c[2] end
        local sha_med, verify_med, dl_med, commit_med, total_med = med3(sha_runs), med3(verify_runs),
            med3(dl_runs), med3(commit_runs), med3(total_runs)
        local read_runs = {}
        for i, r in ipairs(p4_runs) do read_runs[i] = r.verify_read_bytes end
        -- rchar of the worker during the read-back pass (the volume plus the worker's own small reads).
        local read_med = med3(read_runs)
        results.p4 = {bytes = last_v.bytes, download_and_stream_sha256_ms = dl_med, verify_ms = verify_med,
            verify_read_bytes = read_med, verify_read_bytes_runs = read_runs, verify_read_bytes_source = "rchar", parent_commit_ms = commit_med, total_ms = total_med,
            libcrypto_sha256_ms = med3(reference_runs), libcrypto_sha256_runs_ms = reference_runs,
            stream_sha256_ms = sha_med, v01_sha256_ms = 558, v01_sha256_speedup = 558 / sha_med, runs = 3, per_run = p4_runs,
            stream_sha256_runs_ms = sha_runs, verify_runs_ms = verify_runs,
            members = last_v.members, expanded_bytes = last_v.expanded_bytes}
        -- BENCHMARK P4: the check after the download (v0.1: libarchive 22 ms + Lua SHA-256 558 ms on this
        -- sample, 591 ms) at least 10x faster. SHA-256 runs inside the download stream (it has no time of
        -- its own); the read-back pass's bytes are measured in the worker (rchar).
        results.p4.v01_after_download_ms = 591
        local reference_ms = results.p4.libcrypto_sha256_ms
        assert(sha_med > 0 and sha_med <= 1.15 * reference_ms,
            string.format("P4 SHA-256 %.1f ms vs libcrypto %.1f ms", sha_med, reference_ms))
        assert(read_med and read_med > 0, "read-back bytes measured")
        assert(verify_med * 10 <= 591, string.format("P4 after-download check %.1f ms", verify_med))
        print(string.format("PASS P4: %.2f MiB, download med %.0f ms (SHA-256 in the stream med %.1f ms vs libcrypto %.1f ms), read-back verify med %.0f ms (%.1f MiB read), parent commit med %.1f ms",
            last_v.bytes / 1048576, dl_med, sha_med, reference_ms, verify_med, read_med / 1048576, commit_med))
    else
        begin_stage("final")
    end

    results.worker_settled = settled("final", results.worker_idle)
    if prepared_pid then
        local final = results.worker_settled
        assert(final.start_pid == prepared_pid and final.recycled == (prepared_pid ~= final.end_pid), "final starts after P4 preparation")
    end
    local again
    bus:submit("ping", {}, nil, function(v) again = v end)
    wait_until(function() return again end, 15, "ping")
    local bye = bus:lastBye()
    results.worker_recycled = results.worker_settled.recycled and bye and bye.reason or nil
    results.worker_settle_mode = results.worker_recycled and ("recycled:" .. results.worker_recycled) or "same_worker"
    results.worker_final = worker_mem(again.pid)
    local rss_back = results.worker_final.rss_kib - results.worker_idle.rss_kib
    local heap_back = results.worker_final.anon_kib - results.worker_idle.anon_kib
    results.worker_rss_delta_kib = rss_back
    results.worker_anon_delta_kib = heap_back
    -- Peak over every worker of the run: the ones that exited (their bye) and the one alive now.
    local peak = assert(results.worker_final.hwm_kib, "peak of the live worker")
    -- Every worker of the run is accounted for: each earlier epoch by its bye, the live one by /proc.
    local live_epoch = rawget(bus, "_epoch")
    local by_epoch = {}
    for _, b in ipairs(byes) do by_epoch[b.epoch] = b.payload end
    for e = 1, live_epoch - 1 do assert(by_epoch[e], "worker epoch " .. e .. " left no bye with its peak") end
    results.worker_epochs = live_epoch
    results.worker_byes = {}
    for i, entry in ipairs(byes) do
        local b = entry.payload
        assert(b.hwm_kb, "bye " .. i .. " (" .. tostring(b.reason) .. ") reports its peak")
        peak = math.max(peak, b.hwm_kb)
        results.worker_byes[i] = {reason = b.reason, hwm_kib = b.hwm_kb}
    end
    results.worker_peak_hwm_kib = peak
    results.p6_stages = p6_stages
    assert(peak <= 64 * 1024, "task peak <= 64 MiB")
    print(string.format("PASS P6: idle RSS %d KiB (anon %d), task peak %d KiB, afterwards RSS +%d KiB / anon +%d KiB (%s)",
        results.worker_idle.rss_kib, results.worker_idle.anon_kib, peak, rss_back, heap_back, results.worker_settle_mode))
    bus:shutdown()
end

local co = coroutine.create(scenario)
local finished, failure = false, nil
local function tick()
    local ok, e = coroutine.resume(co)
    if not ok then
        local message = type(e) == "table" and ("error " .. tostring(e.code) .. ": " .. tostring(e.message)) or tostring(e)
        failure = debug.traceback(co, message) or message
    end
    if not ok or coroutine.status(co) == "dead" then
        finished = true
        UIManager:quit(0)
        return
    end
    UIManager:scheduleIn(0.02, tick)
end
UIManager:show(require("ui/widget/container/widgetcontainer"):new{dimen = Device.screen:getSize():copy()})
UIManager:scheduleIn(0.05, tick)
UIManager:run()
kill_server()
if bus then pcall(bus.shutdown, bus) end
if result_file then
    local f = assert(io.open(result_file, "w")); f:write(rapidjson.encode(results)); f:close()
end
assert(finished and not failure, failure or "scenario did not finish")
print("PASS publish: all Stage 4 task checks")
os.exit(0)
