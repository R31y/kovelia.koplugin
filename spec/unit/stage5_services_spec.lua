-- Stage 5 projections against production stores, session, bus and data source. The bus stays offline
-- for authenticated operations; all remote pages below are real per-account SQLite cache entries.
local Application = require("kovelia.services.application")
local Bus = require("kovelia.core.worker.bus")
local Source = require("kovelia.adapters.novelia.data_source")
local Store = require("kovelia.core.infra.store")
local Identity = require("kovelia.domain.identity")
local Toc = require("kovelia.domain.toc")
local Language = require("kovelia.domain.language")
local Meta = require("kovelia.domain.novelia_meta")
local Catalog = require("kovelia.services.catalog")
local Hash = require("kovelia.core.infra.hash")
local Messages = require("kovelia.core.ui.messages")
local lfs = require("lfs")
local tmp = (os.getenv("KOVELIA_TEST_TMP") or "/tmp") .. "/stage5-" .. os.time() .. "-" .. math.floor(os.clock() * 1e6)
local seq = 0
local function application(signed_in)
    seq = seq + 1
    local path = tmp .. "/" .. seq
    local bus = Bus.new{plugin_root = arg[1]}
    bus:onNetworkDisconnected()
    if signed_in then
        local secrets = Store.new{root = path .. "/session"}
        assert(secrets:put("session", {verified=true, uid="stage5", token="offline", username="local"}))
    end
    local app = Application.new{data_dir=path, bus=bus, source=Source.new{bus=bus},
        is_offline=function() return bus:isNetworkDown() end}
    return app, assert(app:account())
end
local ref = Identity.book("web", "syosetu", "a")
local raw = {{chapterId="a", createAt=11}, {chapterId="b", createAt=12}, {titleJp="卷"}, {chapterId="c"}, {chapterId="d"}}
local book = {ref=ref, detail={title_zh="中文～副题", title_jp="原題", toc=raw, favored="one"}, toc=Toc.normalize(raw)}
local function checkpoint(store)
    assert(store:recordProgress{book_key=ref.key, kind=ref.kind, provider_id=ref.provider_id, novel_id=ref.novel_id,
        title="出版物", chapter_id="b", position={chapter_id="b"}})
end
local function cached(store, endpoint, params, value)
    assert(store:putCache(Catalog.cacheKey(endpoint, params), endpoint, nil, value))
end
local function result(fn)
    local called, answer, err
    fn(function(value, e) called, answer, err = true, value, e end)
    assert(called, "operation should have completed locally")
    assert(not err, err and err.code)
    return answer
end
local function file(path, bytes)
    local f = assert(io.open(path, "wb")); assert(f:write(bytes)); f:close()
    return path
end
local function publish(app, store, id, pinned)
    local profile = assert(app.reading:profile(book))
    local bytes = "publication " .. id
    return assert(app.library:commitPublication(store, {book_key=ref.key, kind="chapter", family_key=id,
        profile_key=profile.key, title="出版物 " .. id, chapters={{chapter_id=id}}, pinned=pinned},
        file(tmp .. "/staged", bytes), Hash.sha256(bytes), #bytes))
end
local function fragment(app, store, id, profile_key, translators)
    local bytes = "<p>" .. id .. "</p>"
    return assert(app.library:commitFragment(store, ref.key, {chapter_id=id, profile_key=profile_key, translators=translators,
        xhtml_sha256=Hash.sha256(bytes), content_revision=Hash.sha256(bytes), xhtml_path=file(tmp .. "/fragment", bytes),
        bytes=#bytes, assets={}, complete=true}))
end

return function(t)
    t.test("NoveliaMeta: source, level, ranking and title data are independent from publication metadata", function()
        t.eq(#Meta.providers, 6)
        for _, id in ipairs(Meta.providers) do t.eq(Meta.sources[id].id, id); t.ok(Meta.sources[id].mark) end
        t.eq(Meta.filters.web.defaults.level, 1); t.eq(Meta.filters.web.search_sort, 2)
        t.eq(Meta.filters.wenku.level[6], "R18女性向"); t.eq(Meta.ranks[1].page_base, 1); t.ok(Meta.ranks[2].single_page)
        t.eq(Meta.workTitle(book), "中文～副题"); t.eq(Meta.workTitle{title_jp="原題", title="其他"}, "原題")
        t.eq(Meta.publicationTitle{title="出版物", title_zh="中文"}, "出版物")
        t.eq(Toc.ordinalOf(book.toc.state, "c"), 3); t.eq(Toc.ordinalOf(book.toc, "absent"), nil)
        t.eq(Toc.volumeChapters(book.toc, book.toc.volumes[2].key)[2], "d")
        t.eq(Messages.text{code="AUTH_REQUIRED"}, "需要登录 Novelia"); t.eq(Messages.text("NETWORK_OFFLINE"), "当前离线，已显示缓存内容")
        t.ok(Messages.retryable{code="TIMEOUT"}); t.eq(Messages.age(0, 3600), "1 小时前"); t.eq(Messages.offline(), "离线 · 显示缓存内容")
    end)

    t.test("Application: typed UI preferences, atomic setPrefs, diagnostics, page and variant cache cleanup", function()
        local app, store = application()
        t.ok(app:isOffline() and not app:canWrite("progress_write")); t.eq(app:capabilities().favorite_write, "verified")
        t.eq(app:uiPref("prefetch_count"), 1); t.eq(app:uiPref("grid_density"), "standard"); t.eq(next(app:uiPref("search_filters")), nil)
        for _, pair in ipairs({{"grid_density", "huge"}, {"prefetch_count", 3}, {"prefetch_count", false}, {"other", 1},
            {"search_filters", {web={level=3}}}, {"search_filters", {wenku={sort=1}}}, {"search_filters", {unknown={}}}}) do
            local ok, e = app:setUiPref(unpack(pair)); t.ok(not ok); t.eq(e.code, "INVALID_REQUEST")
        end
        assert(app:setUiPref("search_filters", {web={providers={"hameln"}, type=2}, wenku={level=3}}))
        t.eq(app:uiPref("search_filters").web.providers[1], "hameln")
        assert(app.global:setPrefs{grid_density="comfortable", prefetch_count=2})
        t.eq(app:uiPref("grid_density"), "comfortable"); t.eq(app:uiPref("prefetch_count"), 2)
        t.ok(not app.global:setPrefs{grid_density="compact", bad=function() end}); t.eq(app:uiPref("grid_density"), "comfortable")
        local snapshot = app:diagnostics()
        t.ok(snapshot.version and snapshot.data_dir == app.data_dir and snapshot.offline and snapshot.paused and not snapshot.bus.running)
        snapshot.capabilities.rank_providers[1] = "other"; t.eq(app:capabilities().rank_providers[1], "syosetu")
        cached(store, "list", {}, {items={}})
        local f = assert(io.open("resources/koreader.png", "rb"))
        local packed = assert(require("kovelia.core.infra.cover_codec").encode(f:read("*a"), "image/png")); f:close()
        for _, v in ipairs({"title", "grid"}) do assert(app.covers:put(v, v, packed)) end
        local usage = assert(app:storageUsage()); t.eq(usage.cover_bytes, #packed.bytes * 2); t.ok(usage.page_cache_bytes > 0)
        assert(app.covers:clear("grid")); t.eq(app.covers:image("grid", "grid"), nil); t.eq(app.global:getCoverBlob("grid", "grid"), nil)
        assert(app.covers:image("title", "title")):free()
        assert(app:clearStorage("page_cache")); assert(app:clearStorage("covers"))
        t.eq(app.covers:image("title", "title"), nil); t.eq(app:storageUsage().page_cache_bytes, 0); t.eq(app:storageUsage().cover_bytes, 0)
        app:close()
    end)

    t.test("Application.setLanguageSettings: ordered subsets, default restoration and prefetch demotion", function()
        local app, store = application()
        local initial = assert(app.reading:profile(book))
        t.eq(table.concat(initial.translators, ","), "sakura,gpt,youdao")
        local function change(names)
            local candidate = assert(app:resolveLanguageChange{translators=names})
            assert(app:setLanguageSettings(candidate))
            local profile = assert(app.reading:profile(book))
            t.eq(table.concat(app.global:getPref("language").translators, ","), table.concat(names, ","))
            t.eq(table.concat(profile.translators, ","), table.concat(names, ","))
            return profile.key
        end
        local previous = publish(app, store, "a", false)
        local pinned = publish(app, store, "b", true)
        t.ok(store:getPublication(previous.pub_id).accessed_at > 0)
        t.ok(change({"sakura", "gpt", "youdao", "baidu"}) ~= initial.key)
        t.eq(store:getPublication(previous.pub_id).accessed_at, 0)
        t.ok(store:getPublication(pinned.pub_id).accessed_at > 0)
        local with_baidu = publish(app, store, "c", false)
        t.eq(change({"sakura", "gpt", "youdao"}), initial.key)
        t.eq(store:getPublication(with_baidu.pub_id).accessed_at, 0)
        change({"gpt"})
        local only = publish(app, store, "d", false)
        local invalid, e = app:resolveLanguageChange{translators={}}
        t.eq(invalid, nil); t.eq(e.code, "EMPTY_TRANSLATORS")
        t.eq(table.concat(app:languageSettings().translators, ","), "gpt")
        t.ok(store:getPublication(only.pub_id).accessed_at > 0)
        t.eq(change(Language.DEFAULT.translators), initial.key)
        t.eq(store:getPublication(only.pub_id).accessed_at, 0)
        app:close()
    end)

    t.test("Catalog/Search: decoration lookups never write grouping state and removal respects search scope", function()
        local app, store = application()
        local c = app.catalog
        t.eq(c:cachedDetail(ref), nil); t.eq(c:commentCount(ref), nil); t.eq(c:folderName("web", "one"), nil)
        cached(store, "web_detail", {provider_id="syosetu", novel_id="a"}, book.detail)
        local d = c:cachedDetail(ref); t.eq(d.favored, "one"); t.eq(#d.toc.chapters, 4); t.eq(store:getTocState(ref.key), nil)
        cached(store, "wenku_detail", {novel_id="w"}, {volumes={{volume_id="1"}}})
        t.eq(c:cachedDetail(Identity.book("wenku", nil, "w")).volumes_count, 1)
        cached(store, "comments", {kind="web", provider_id="syosetu", novel_id="a", page=0}, {total=19})
        cached(store, "folders", {}, {web={{id="one", title="最爱"}}})
        t.eq(c:commentCount(ref), 19); t.eq(c:folderName("web", "one"), "最爱"); t.eq(#c:rankSources(), 2)
        for _, kind in ipairs({"wenku", "web"}) do
            cached(store, kind .. "_list", {query="搜索"}, {items={kind}})
            result(function(cb) app.search:search(kind, " 搜索 ", {}, cb, {cache_only=true, probe=true}) end)
            t.eq(#app.search:history(kind), 0)
            local page = result(function(cb) app.search:search(kind, " 搜索 ", {}, cb, {cache_only=true}) end)
            t.eq(page.items[1], kind)
        end
        assert(app.search:removeHistory("web", "搜索")); t.eq(#app.search:history("web"), 0); t.eq(#app.search:history("wenku"), 1)
        t.ok(not app.bus:isRunning()); app:close()
    end)

    t.test("Catalog: clear and logout discard pending list totals", function()
        local app, store = application(true)
        local params = {provider_id=ref.provider_id, novel_id=ref.novel_id}
        local page = {items={{kind="web", provider_id=ref.provider_id, novel_id=ref.novel_id, total=6}}}
        local function seed()
            cached(store, "web_detail", params, book.detail)
            cached(store, "history", {page=0}, page)
            result(function(cb) app.catalog:history({}, cb, {cache_only=true}) end)
            assert(app.catalog:needsRefresh(book), "pending total")
        end
        seed(); assert(app:clearStorage("page_cache"))
        assert(not app.catalog:needsRefresh(book), "cleared count survived")
        seed(); assert(app.session:logout())
        assert(not app.catalog:needsRefresh(book), "count leaked into guest")
        t.ok(not app.bus:isRunning()); app:close()
    end)

    t.test("History: only a site catalog can reduce the chapter count seen by the reader", function()
        local app, store = application()
        local function seen(total, from_site)
            assert(app.history:markSeen(ref.key, total, from_site))
            return store:getSeen(ref.key)
        end
        t.eq(seen(7), 7)
        assert(seen(10) == 10, "cached count did not increase")
        t.eq(seen(12, true), 12)
        assert(seen(10) == 12, "cached count decreased")
        assert(seen(10, true) == 10, "site deletion ignored")
        t.eq(seen(0, true), 0)
        app:close()
    end)

    t.test("History: merged/site/local, website-only entries, seen totals and update ordering are account scoped", function()
        local app, store = application(true)
        checkpoint(store); assert(store:putTocState(ref.key, book.toc.state))
        cached(store, "web_detail", {provider_id="syosetu", novel_id="a"}, book.detail)
        local other = Identity.book("web", "hameln", "b")
        local site = {kind="web", provider_id="hameln", novel_id="b", title_jp="新作", total=8, updated_at=50, last_read_at=os.time()+60}
        cached(store, "history", {page=0}, {items={site, {kind="web", provider_id="syosetu", novel_id="a"}}})
        cached(store, "folders", {}, {web={{id="one"}}})
        cached(store, "favorites", {page=0, kind="web", folder_id="one", sort="update"}, {items={site}})
        local function listing(mode) return result(function(cb) app.history:readingList(mode, {cache_only=true}, cb) end) end
        local merged = listing("merged"); t.eq(#merged, 2); t.ok(merged[1].site_only); t.eq(merged[2].ordinal, 2)
        t.eq(listing("local")[1].title, "中文～副题"); t.eq(#listing("site"), 2)
        t.eq(store:getSeen(ref.key), nil); assert(app.history:markSeen(ref.key, 1)); assert(app.history:markSeen(other.key, 5))
        t.eq(store:getSeen(ref.key), 1); t.eq(store:listSeen()[other.key], 5)
        local function updates()
            return result(function(cb)
                app.history:followUpdates({cache_only=true}, function(items, err, meta)
                    t.ok(meta.fetched_at and not meta.stale)
                    cb(items, err)
                end)
            end)
        end
        local fresh = updates(); t.eq(#fresh, 2); t.eq(fresh[1].ref.key, other.key); t.eq(fresh[2].new_k, 3)
        assert(app.history:markSeen(ref.key, 4)); t.eq(#updates(), 1)
        assert(app.session:logout()); t.eq(#listing("site"), 0); t.eq(app:account():getSeen(ref.key), nil)
        checkpoint(app:account()); t.eq(#listing("site"), 1); app:close()
    end)

    t.test("History.followUpdates: site-only pages, three-source merge, partial failures and guest mode", function()
        local app, store = application(true)
        checkpoint(store)
        local toc = {{chapterId="a"}, {chapterId="b"}}
        for i = 3, 10 do toc[i] = {chapterId=tostring(i)} end
        cached(store, "web_detail", {provider_id="syosetu", novel_id="a"}, {toc=toc, sync_at=5})
        assert(store:putTocState(ref.key, Toc.normalize(toc).state))
        assert(app.sync:recordReading(ref, "10", {}, "连载", {intent=false}))
        local function item(id, total, updated)
            local work = Identity.book("web", "syosetu", id)
            assert(app.history:markSeen(work.key, 10))
            return {kind="web", provider_id="syosetu", novel_id=id, total=total, updated_at=updated, title_jp=id}
        end
        cached(store, "history", {page=0}, {items={item("first", 12, 30), item("a", 12, 40)}, has_more=true})
        cached(store, "history", {page=1}, {items={item("second", 12, 20)}})
        cached(store, "folders", {}, {web={{id="one"}}})
        cached(store, "favorites", {page=0, kind="web", folder_id="one", sort="update"}, {items={item("a", 10, 15)}})
        local function updates(stale)
            return result(function(cb)
                app.history:followUpdates({cache_only=true}, function(items, err, meta)
                    t.eq(not not meta.stale, stale)
                    if stale then t.eq(meta.error.code, "NOT_CACHED") end
                    cb(items, err)
                end)
            end)
        end
        local function check_total(entry)
            t.eq(entry.total, 12); t.eq(entry.ordinal, 10); t.eq(entry.ratio, 10/12)
        end
        for _, mode in ipairs({"site", "merged"}) do
            local history = result(function(cb) app.history:readingList(mode, {cache_only=true}, cb) end)
            t.eq(history[1].ref.key, ref.key); check_total(history[1])
        end
        check_total(app.history:projectProgress({item("a", 12, 40)})[1])
        local list = updates(false)
        t.eq(#list, 3); t.eq(list[1].ref.key, ref.key); t.eq(list[1].updated_at, 40)
        t.eq(list[1].ordinal, 10); t.eq(list[1].progress.chapter_id, "10")
        t.eq(list[2].novel_id, "first"); t.eq(list[3].novel_id, "second")
        for _, entry in ipairs(list) do t.eq(entry.new_k, 2) end
        assert(store:invalidateCache{kinds={"history"}})
        cached(store, "favorites", {page=0, kind="web", folder_id="one", sort="update"}, {items={item("a", 13, 15)}})
        t.eq(updates(true)[1].new_k, 3)
        assert(app.session:logout()); store = app:account()
        checkpoint(store); assert(store:putTocState(ref.key, book.toc.state)); assert(app.history:markSeen(ref.key, 2))
        t.eq(updates(false)[1].new_k, 2); t.ok(not app.bus:isRunning()); app:close()
    end)

    t.test("Reading: complete fragments, pinned coverage, gaps, cross-profile translators, ranges and prefetch count", function()
        local app, store = application()
        local profile = assert(app.reading:profile(book))
        fragment(app, store, "a", profile.key, {"sakura", "gpt"})
        fragment(app, store, "a", "ja", {"gpt", "youdao"})
        fragment(app, store, "c", profile.key, {})
        fragment(app, store, "d", "ja", nil)
        t.eq(store:getFragment(ref.key, "a", profile.key).translators[1], "sakura")
        t.eq(store:fragmentStats(ref.key, profile.key).a.translators[2], "gpt")
        local summary = assert(app.reading:offlineSummary(store, book, profile))
        t.eq(summary.readable, 2); t.eq(summary.contiguous_to, 1); t.eq(summary.total, 4)
        t.eq(#summary.translators_by_chapter.a, 3); t.eq(#summary.translators_by_chapter.c, 0); t.eq(summary.translators_by_chapter.d, nil)
        local b, c = publish(app, store, "b", true), publish(app, store, "c", false)
        checkpoint(store)
        t.eq(store:progressOfBooks({ref.key, "missing"})[ref.key].chapter_id, "b")
        t.eq(app.reading:offlineSummary(store, book, profile).contiguous_to, 3)
        local function selection(kind, opts) return app.reading:chapterSelection(store, book, profile, kind, opts) end
        local ids, downloaded = selection("volume", {volume_key=book.toc.volumes[1].key})
        t.eq(table.concat(ids), "ab"); t.ok(downloaded.b and not downloaded.c)
        t.eq(table.concat((selection("next_n", {n=2}))), "bc"); t.eq(table.concat((selection("unread"))), "cd")
        for n = 0, 2 do
            assert(app:setUiPref("prefetch_count", n))
            local pub = result(function(cb) app.reading:prefetchNext(book, "a", cb) end)
            t.eq(pub and pub.path, n == 2 and c.path or n == 1 and b.path or nil)
        end
        fragment(app, store, "b", profile.key, {"sakura"})
        local plan = app.download:planSummary(book, {"a", "b", "c"}, profile)
        t.eq(plan.selected, 3); t.eq(plan.skipped_downloaded, 1); t.eq(plan.to_download, 2); t.eq(#plan.slices, 1); t.ok(plan.packaging_desc)
        app:close()
    end)

    t.test("Reading.offlineBook: minimal catalog, persisted grouping, pinned priority and protected archives", function()
        local app, store = application()
        local a = publish(app, store, "a", true)
        local b = publish(app, store, "b", true)
        assert(store:archivePublication(b.pub_id))
        local minimal = assert(app.reading:offlineBook(store, ref))
        t.eq(#minimal.toc.chapters, 2); t.eq(minimal.downloads.b.pub_id, b.pub_id)
        t.eq(minimal.first_downloaded, "a"); t.eq(minimal.fixed_profile.key, a.profile_key)
        assert(store:putTocState(ref.key, book.toc.state))
        assert(app.download:enqueue(book, {kind="volume", family_key=book.toc.volumes[1].key, title="序", chapter_ids={"a", "b"}}))
        local local_book = assert(app.reading:offlineBook(store, ref))
        t.eq(#local_book.toc.chapters, 4); t.eq(#local_book.toc.volumes, 2)
        t.eq(local_book.toc.volumes[1].key, book.toc.volumes[1].key); t.eq(local_book.detail.title_zh, book.detail.title_zh)
        t.eq(#local_book.downloaded_ordinals, 2); t.eq(store:getSeen(ref.key), nil)
        local pub = result(function(cb) app.reading:openChapter(local_book, "b", {downloaded=true}, cb) end)
        t.eq(pub.pub_id, b.pub_id); assert(os.remove(b.path))
        app.reading:openChapter(local_book, "b", {downloaded=true}, function(missing, err)
            t.ok(not missing); t.eq(err.code, "NOT_CACHED")
        end)
        t.ok(not app.bus:isRunning()); app:close()
    end)

    t.test("AccountDB.resumeCoverage: match chapter and profile or exact archived revision, without disk checks", function()
        local app, store = application()
        checkpoint(store)
        local pub = publish(app, store, "b", true)
        local target = {id="b", profile_key=pub.profile_key}
        local function covered() return store:resumeCoverage({[ref.key]=target})[ref.key] end
        t.ok(covered()); target.id = "a"; t.ok(not covered()); target.id = "b"
        target.profile_key = "other"; t.ok(not covered())
        target.profile_key = pub.profile_key; assert(store:archivePublication(pub.pub_id)); t.ok(not covered())
        target.position = {pub_id=pub.pub_id, revision="other"}; t.ok(not covered())
        target.position.revision = pub.revision; assert(os.remove(pub.path)); t.eq(covered(), pub.profile_key)
        assert(app:setLanguageSettings{mode="zh_ja", translators={"sakura"}})
        local other = publish(app, store, "b", true)
        target.profile_key = other.profile_key
        t.eq(covered(), pub.profile_key)
        target.position = nil; t.eq(covered(), other.profile_key)
        app:close()
    end)

    t.test("Reading.offlinePublication: checkpoint coverage, missing files and strict effective-profile fallback", function()
        local app, store = application()
        local zh = app:languageSettings()
        local original = publish(app, store, "a", false)
        local position = {pub_id=original.pub_id, revision=original.revision}
        assert(app:setLanguageSettings{mode="zh_ja", translators={"sakura"}})
        local another = publish(app, store, "a", true)
        local function resume(id, pos) return app.reading:offlinePublication(store, book, id, pos) end
        t.eq(resume("a", position).pub_id, original.pub_id)
        t.eq(resume("a", {pub_id="missing"}).pub_id, another.pub_id)
        local wrong, e = resume("b", position); t.ok(not wrong); t.eq(e.code, "NOT_CACHED")
        assert(os.remove(original.path)); t.eq(resume("a", position).pub_id, another.pub_id)
        assert(app:setLanguageSettings(zh))
        wrong, e = resume("a", position); t.ok(not wrong); t.eq(e.code, "NOT_CACHED")
        local wk = {ref=Identity.book("wenku", nil, "w"), detail={volumes={{volume_id="v", counts={sakura=1}}}}}
        local profile = assert(app.reading:profile(wk, "v"))
        local volume = assert(app.library:commitPublication(store, {book_key=wk.ref.key, kind="wenku", family_key="v",
            profile_key=profile.key, title="v", chapters={}, pinned=true}, file(tmp .. "/staged", "v"), Hash.sha256("v"), 1))
        t.eq(app.reading:offlinePublication(store, wk, "v", {pub_id=another.pub_id}).pub_id, volume.pub_id)
        assert(app:setLanguageSettings{mode="zh_ja", translators={"sakura"}})
        wrong, e = app.reading:offlinePublication(store, wk, "v"); t.ok(not wrong); t.eq(e.code, "NOT_CACHED")
        t.eq(app.reading:offlinePublication(store, wk, "v", {pub_id=volume.pub_id}).pub_id, volume.pub_id)
        app:close()
    end)

    t.test("Reading.resumeProfile: recover wenku counts from this work's jobs when the exact revision is gone", function()
        local app, store = application()
        local wk = {ref=Identity.book("wenku", nil, "saved"), detail={title_zh="文库",
            volumes={{volume_id="v", counts={sakura=10, gpt=0, youdao=10}}}}}
        local job = assert(app.download:enqueue(wk, {kind="wenku", volume_id="v"}))
        local key = job.spec.profile.key
        t.eq(table.concat(job.spec.profile.translators, ","), "sakura,youdao")
        local other = {ref=Identity.book("wenku", nil, "other"), detail={volumes={{volume_id="v", counts={gpt=10}}}}}
        assert(app.download:enqueue(other, {kind="wenku", volume_id="v"}))
        local pub = assert(app.library:commitPublication(store, {book_key=wk.ref.key, kind="wenku", family_key="v",
            profile_key=key, title="v", chapters={}, pinned=true}, file(tmp .. "/staged", "v"), Hash.sha256("v"), 1))
        local pos = {pub_id="removed", volume_id="v"}
        assert(app.sync:recordReading(wk.ref, nil, pos, "文库"))
        local reconstructed = assert(app.reading:offlineBook(store, wk.ref))
        t.eq(reconstructed.detail.volumes[1].counts.gpt, 0)
        local function item() return result(function(cb) app.history:readingList("local", {}, cb) end)[1] end
        t.ok(item().resume_covered); t.eq(item().resume_profile_key, key)
        local bare = {ref=wk.ref, detail={}}
        t.eq(app.reading:offlinePublication(store, bare, "v", pos).pub_id, pub.pub_id)
        assert(app:setLanguageSettings{mode="zh", translators={"sakura"}})
        t.ok(not item().resume_covered)
        local missing, e = app.reading:offlinePublication(store, reconstructed, "v", pos)
        t.ok(not missing); t.eq(e.code, "NOT_CACHED"); t.ok(not app.bus:isRunning())
        app:close()
    end)

    t.test("Download.planSummary and Library.commitPublication: incomplete text retries and unique pinned coverage survives", function()
        local app, store = application()
        local profile = assert(app.reading:profile(book))
        local function revision(first, last)
            local chapters = {}
            for i = first, last do chapters[#chapters+1] = {chapter_id=tostring(i)} end
            local data = first .. "-" .. last
            return assert(app.library:commitPublication(store, {book_key=ref.key, kind="volume", family_key="V#1",
                profile_key=profile.key, title=data, chapters=chapters, pinned=true},
                file(tmp .. "/staged", data), Hash.sha256(data), #data))
        end
        local initial = revision(1, 20)
        local f = fragment(app, store, "1", profile.key, {"sakura"})
        f.complete = false; assert(store:putFragment(f))
        fragment(app, store, "2", profile.key, {"sakura"})
        local plan = assert(app.download:planSummary(book, {"1", "2", "21"}, profile, true))
        t.eq(plan.skipped_downloaded, 1); t.eq(plan.to_download, 2)
        assert(store:deleteFragment(ref.key, "1", profile.key))
        for n = 21, 22 do
            revision(2, n)
            local old = assert(store:getPublication(initial.pub_id), "unique chapter 1 retired")
            t.ok(old.pinned and not old.archived and app.library:exists(old.path))
        end
        t.eq(#store:listPublications(ref.key), 3)
        revision(1, 22)
        t.eq(#store:listPublications(ref.key), 2); t.ok(not app.library:exists(initial.path))
        app:close()
    end)

    t.test("Download: growing volumes keep one job and budget full coverage; range removal is family scoped", function()
        local app, store = application()
        local queue, profile = app.download, assert(app.reading:profile(book))
        queue.limits.max_chapters = 8
        local ids, first = {}, nil
        for n = 1, 22 do
            ids[n] = tostring(n)
            if n >= 20 then
                local plan = assert(queue:planSummary(book, ids, profile, true))
                t.eq(plan.to_download, n == 20 and n or 1); t.ok(plan.packaging_desc:find("3 册"))
                local job = assert(queue:enqueue(book, {kind="volume", family_key="V", chapter_ids=ids}))
                first = first or job.job_id
                t.eq(job.job_id, first); t.eq(#store:listJobs(), 1); t.eq(store:getJob(first).progress.total, n)
                for i = n == 20 and 1 or n, n do
                    publish(app, store, tostring(i), true)
                    fragment(app, store, tostring(i), profile.key, {"sakura"})
                end
            end
        end
        t.eq(queue:planSummary(book, ids, profile, true).to_download, 0)
        local function range(id)
            local job = assert(queue:enqueue(book, {kind="range", chapter_ids={id}}))
            local pub = assert(app.library:commitPublication(store, {book_key=ref.key, kind="range",
                family_key=job.spec.family_key .. "#1", profile_key=profile.key, title=id, chapters={{chapter_id=id}}, pinned=true},
                file(tmp .. "/staged", id), Hash.sha256(id), #id))
            return job, pub
        end
        local a, pa = range("a")
        local b, pb = range("b")
        t.ok(a.spec.family_key ~= b.spec.family_key and a.spec.family_key ~= "V")
        t.eq(queue:removeJob(a.job_id, {remove_files=true}).deleted, 1)
        t.ok(not store:getPublication(pa.pub_id) and app.library:exists(pb.path) and store:getJob(b.job_id))
        t.eq(#store:listPublications(ref.key), 23)
        app:close()
    end)

    t.test("Download.enqueue: a range cannot reuse another selection's family or read outside its own selection", function()
        local app, store = application()
        local queue = app.download
        local a = assert(queue:enqueue(book, {kind="range", family_key="F", chapter_ids={"a", "b"}}))
        local subset = {kind="range", family_key="F", chapter_ids={"b"}}
        local b = assert(queue:enqueue(book, subset))
        t.ok(a.job_id ~= b.job_id and a.spec.family_key ~= b.spec.family_key)
        t.eq(queue:enqueue(book, subset).job_id, b.job_id); t.eq(#store:listJobs(ref.key), 2)
        local pub = assert(app.library:commitPublication(store, {book_key=ref.key, kind="range", family_key="F#1",
            profile_key=a.spec.profile.key, title="range", chapters={{chapter_id="a"}, {chapter_id="b"}}, pinned=true},
            file(tmp .. "/staged", "ab"), Hash.sha256("ab"), 2))
        -- Even a legacy family with a broader publication must respect the selected target.
        local scope = queue.scopeOf(b)
        scope.family_key = "F"
        local local_book = assert(app.reading:offlineBook(store, ref, scope))
        t.eq(local_book.first_downloaded, "b"); t.eq(local_book.downloads.a, nil)
        t.eq(queue:removeJob(b.job_id, {remove_files=true}).deleted, 0); t.ok(app.library:exists(pub.path))
        app:close()
    end)

    t.test("Library/Download: retire pinned files, preserve annotated archives and progress, reclaim prefetch and orphans", function()
        local app, store = application()
        local a, b, c = publish(app, store, "a", true), publish(app, store, "b", true), publish(app, store, "c", false)
        local sidecar = a.path:gsub("%.epub$", ".sdr"); assert(lfs.mkdir(sidecar))
        local notes = file(sidecar .. "/metadata.epub.lua", "return {annotations={{text='keep'}}}")
        local status = app.history:bookStatus(store, ref.key)
        t.ok(status.downloaded and status.unread and not status.has_progress and not status.file_missing)
        checkpoint(store)
        local preview = app.library:removalPreview(store, ref.key)
        t.eq(preview.protected_count, 1); t.eq(preview.archive[1].path, a.path); t.eq(preview.delete[1].path, b.path)
        t.eq(preview.total_bytes, a.bytes+b.bytes); t.eq(preview.keep_sidecar[1], a.path)
        local summary = store:storageSummary(); t.eq(summary.by_book[ref.key].file_count, 3); t.eq(summary.by_book[ref.key].pinned_count, 2)
        t.eq(summary.prefetch_bytes, c.bytes); t.eq(summary.downloaded_bytes, a.bytes+b.bytes)
        local job = assert(app.download:enqueue(book, {kind="range", chapter_ids={"a", "b"}}))
        t.eq(app.download:viewJobs()[1].display_state, "offline_paused")
        local ok, e = app.download:removeJob(job.job_id, {account="other", remove_files=true}); t.ok(not ok); t.eq(e.code, "ACCOUNT_CHANGED")
        local removed = assert(app.download:removeJob(job.job_id, {account=job.account, remove_files=true}))
        t.eq(removed.deleted, 0); t.eq(removed.archived, 0); t.eq(#store:listJobs(), 0)
        removed = assert(app.library:removeBookDownloads(store, ref.key))
        t.eq(removed.deleted, 1); t.eq(removed.archived, 1)
        t.ok(lfs.attributes(notes) and lfs.attributes(a.path) and not lfs.attributes(b.path))
        t.eq(#store:listPublications(ref.key), 1); t.eq(#store:listPublications(ref.key, nil, {include_archived=true}), 2)
        t.eq(store:listArchivedPublications(ref.key)[1].path, a.path)
        status = app.history:bookStatus(store, ref.key)
        t.ok(not status.downloaded and status.has_progress and status.has_protected_archive and status.archived_count == 1)
        t.eq(status.progress.chapter_id, "b"); t.eq(app:storageUsage().archived_bytes, a.bytes)
        local orphan = fragment(app, store, "loose", "ja", {})
        t.eq(app:clearStorage("prefetch"), 1); t.ok(not lfs.attributes(c.path) and not lfs.attributes(orphan.path))
        publish(app, store, "d", true); t.eq(app:clearStorage("downloads").deleted, 1); t.ok(store:getProgress(ref.key))
        local counts = assert(store:storageSummary()).by_book[ref.key]
        t.eq(counts.archived_count, 1); t.eq(counts.pinned_count, 0)
        assert(os.remove(a.path)); t.ok(app.history:bookStatus(store, ref.key).file_missing)
        app:close()
    end)

    t.test("Download.enqueue: wenku downloads and forced updates use one job per volume and profile", function()
        local app, store = application()
        local work = {ref=Identity.book("wenku", nil, "w"), detail={volumes={{volume_id="one"}, {volume_id="two"}}}}
        local function enqueue(volume, refresh, family)
            return assert(app.download:enqueue(work, {kind="wenku", volume_id=volume, family_key=family, refresh=refresh}))
        end
        local first, other = enqueue("one"), enqueue("two")
        t.eq(first.spec.family_key, "one"); t.eq(other.spec.family_key, "two")
        for _, family in ipairs({"one", "legacy"}) do
            first.state = "done"; assert(store:saveJob(first))
            local update = enqueue("one", true, family)
            t.eq(update.job_id, first.job_id); t.ok(update.spec.refresh); t.eq(#store:listJobs(), 2)
            t.eq(store:getJob(other.job_id).spec.volume_id, "two")
        end
        assert(app:setLanguageSettings{mode="zh", translators={"youdao"}})
        t.ok(enqueue("one").job_id ~= first.job_id); t.eq(#store:listJobs(), 3)
        app:close()
    end)

    t.test("Download: queued, paused, retry delay, running and terminal display states", function()
        local app, store = application()
        local job = assert(app.download:enqueue(book, {kind="range", chapter_ids={"d"}}))
        app.bus:onNetworkConnected()
        local function state() return app.download:viewJobs()[1].display_state end
        t.eq(state(), "queued"); app.download:pause(); t.eq(state(), "paused")
        local changed = 0
        local unsubscribe = app:onDownloadChange(function() changed = changed + 1 end)
        assert(app.download:setJobPaused(job, true)); unsubscribe()
        app.download:resume(); t.eq(state(), "paused"); t.ok(store:getJob(job.job_id).progress.paused)
        app.download:pause(); assert(app.download:setJobPaused(job, false)); t.eq(changed, 1)
        t.ok(not store:getJob(job.job_id).progress.paused)
        assert(app.download:removeJob(job.job_id)); app.download:resume()
        job.progress.retry_at = os.time() + 300; assert(store:saveJob(job)); t.eq(state(), "retry_wait")
        t.eq(app.download:viewJobs()[1].retry_at, job.progress.retry_at)
        job.progress.retry_at = nil
        for _, s in ipairs({"running", "partial", "done", "failed"}) do job.state = s; assert(store:saveJob(job)); t.eq(state(), s) end
        app:close()
    end)

    t.test("Sync.resolveUseLocal: only the displayed site chapter can become the baseline for a local intent", function()
        local app, store = application(true)
        checkpoint(store)
        assert(store:setBaseline(ref.key, "a")); assert(store:setConflict(ref.key, "3", "b"))
        local id, err = app.sync:resolveUseLocal(ref, "2")
        t.eq(id, nil); t.eq(err.code, "NO_CONFLICT")
        t.eq(store:getSyncState(ref.key).baseline_chapter, "a"); t.eq(app.sync:conflict(ref).site_chapter, "3")
        t.eq(store:getIntent("progress", ref.key), nil)
        id = assert(app.sync:resolveUseLocal(ref, "3"))
        t.eq(store:getSyncState(ref.key).baseline_chapter, "3"); t.eq(app.sync:conflict(ref), nil)
        local intent = assert(store:getIntent("progress", ref.key))
        t.eq(intent.intent_id, id); t.eq(intent.payload.chapter_id, "b")
        app:close()
    end)

    t.test("Sync: only the verified site chapter can settle a conflict; baseline failure rolls back intent removal", function()
        local app, store = application(true)
        local id = assert(store:enqueueIntent("progress", ref.key, {chapter_id="b"}))
        assert(store:setBaseline(ref.key, "a")); assert(store:setConflict(ref.key, "c", "b"))
        t.ok(not app.sync:resolveUseSite(ref, "d"))
        local db = store:repository().db
        assert(db:run("CREATE TRIGGER fail_base BEFORE UPDATE ON sync_state BEGIN SELECT RAISE(ABORT, 'blocked'); END"))
        t.ok(not app.sync:resolveUseSite(ref, "c"))
        t.eq(store:getSyncState(ref.key).baseline_chapter, "a"); t.eq(app.sync:conflict(ref).site_chapter, "c")
        t.eq(store:getIntent("progress", ref.key).intent_id, id)
        assert(db:run("DROP TRIGGER fail_base"))
        t.eq(app.sync:resolveUseSite(ref, "c"), "c"); t.eq(store:getSyncState(ref.key).baseline_chapter, "c")
        t.eq(store:getIntent("progress", ref.key), nil); app:close()
    end)

    t.test("Sync: outbox groups and detached conflicts, offline retry preserves readback and stale drops fail", function()
        local app, store = application(true)
        checkpoint(store); t.ok(app:canWrite("progress_write"))
        local id = assert(store:enqueueIntent("favorite", ref.key, {folder_id="one"}))
        assert(store:settleIntent("favorite", ref.key, id, {state="failed", error={code="FOLDER_MISSING"}}))
        assert(store:setConflict(ref.key, "a", "b"))
        local view = assert(app.sync:outboxView()); t.eq(#view.failed, 1); t.eq(#view.conflicts, 1)
        t.eq(view.failed[1].error.code, "FOLDER_MISSING"); t.eq(view.conflicts[1].title, "出版物")
        assert(app.sync:retryIntent("favorite", ref.key)); t.eq(app.sync:outboxView().pending[1].intent_id, id)
        assert(store:settleIntent("favorite", ref.key, id, {state="retry_wait", retry_at=os.time()+500, readback=true}))
        assert(app.sync:retryIntent("favorite", ref.key)); local row = store:getIntent("favorite", ref.key)
        t.ok(row.readback and not row.retry_at and row.state == "pending" and not app.bus:isRunning())
        t.ok(not app.sync:dropIntent("favorite", ref.key, id+1)); assert(app.sync:dropIntent("favorite", ref.key, id))
        t.eq(#store:listOutbox(), 0); app:close()
    end)
end
