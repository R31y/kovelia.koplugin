local Http=require("novelia.infra.http")
local Jar=require("novelia.infra.cookiejar")
local Client=require("novelia.adapters.novelia.client")
local Identity=require("novelia.domain.identity")
local Models=require("novelia.adapters.novelia.models")
local Codec=require("novelia.infra.codec")
return function(t)
    t.test("Bilingual detail metadata keeps character counts and latest readable chapter date",function()
        local book=Models.web({providerId="kakuyomu",novelId="detail",titleZh="中文标题",titleJp="日本語の題名",
            authors={{name="恒例行事"},{name="另一作者"}},type="连载中",total=42,totalCharacters=1388000,visited=63000,points=7800,
            introductionZh="中文简介",introductionJp="日本語の紹介",keywords={"病娇","勘違い"},attentions={"暴力描写"},
            toc={{titleJp="目录标题",createAt=999999},{chapterId="first",titleJp="一",createAt=100},{chapterId="last",titleJp="二",createAt=200}}})
        t.eq(book.title,"中文标题"); t.eq(book.original_title,"日本語の題名")
        t.eq(book.authors[1],"恒例行事"); t.eq(book.authors[2],"另一作者")
        t.eq(book.total_characters,1388000); t.eq(book.total,42); t.eq(book.visited,63000)
        t.eq(book.points,7800); t.eq(book.updated_at,200)
        t.eq(book.summary_zh,"中文简介"); t.eq(book.summary_jp,"日本語の紹介")
        t.eq(book.tags[2],"勘違い"); t.eq(book.attentions[1],"暴力描写")
        local wenku=Models.wenku({id="detail",title="原題",titleZh="中文文库",authors={"作者"},keywords={"奇幻"},introduction="简介",visited=30})
        t.eq(wenku.original_title,"原題"); t.eq(wenku.tags[1],"奇幻"); t.eq(wenku.points,nil)
    end)
    t.test("Official forum pagination, subject encoding and credential boundary",function()
        local captured
        local http=Http.new{transport=function(o)
            captured=o
            return {status=200,headers={},body=Codec.encode{total=7,items={
                {id=1,status=0,content="可见评论",authorUsername="读者"},
                {id=2,status=1,content="hidden body",replies={items={{content="nested hidden body"}}}},
                {id=3,status=0,content="blocked body",authorBlocked=true}}}}
        end}
        http.jar:set("refresh=synthetic; Domain=.novelia.cc; Path=/; Secure", "auth.novelia.cc","/",10)
        local client=Client.new{http=http,token="synthetic"}
        local ref=Identity.book("web","日本語 / id","kakuyomu")
        local data=assert(client:listComments(ref,{page=2,page_size=3}))
        t.ok(captured.url:find("https://forum.novelia.cc/api/v1/external/comment/novel/web-kakuyomu-",1,true))
        t.ok(captured.url:find("%%2F")); t.ok(captured.url:find("page=2&page_size=3",1,true))
        t.eq(captured.headers.Authorization,"Bearer synthetic"); t.eq(captured.headers.Cookie,nil)
        t.eq(data.page_count,3); t.eq(data.has_more,true); t.eq(data.items[1].content,"可见评论")
        t.eq(data.items[2].content,"该评论已隐藏"); t.eq(data.items[2].replies,nil); t.eq(data.items[3].content,"[屏蔽]")
        assert(client:listComments(Identity.book("wenku","wenku-id"),{root_id=123,page=1}))
        t.ok(captured.url:find("wenku-wenku-id/123/reply?page=1",1,true))
        local _,e=client:listComments(ref,{root_id="../x"}); t.eq(e.code,"INVALID_COMMENT")
        t.eq(pcall(Http.new,{forum_origin="https://forum.novelia.cc.evil.invalid"}),false)
    end)
    t.test("Authentication cookie cannot leak to novel or asset domains",function()
        local jar=Jar.new()
        jar:set("refresh=synthetic; Domain=.novelia.cc; Path=/api/v1/auth; Secure; Max-Age=100", "auth.novelia.cc","/api/v1/auth/login",10)
        t.eq(jar:header("auth.novelia.cc","/api/v1/auth/refresh",true,20),"refresh=synthetic")
        t.eq(jar:header("n.novelia.cc","/api/v1/auth/refresh",true,20),"")
        t.eq(jar:header("auth.novelia.cc","/api/v1/auth-other",true,20),"")
        t.eq(jar:header("auth.novelia.cc","/api/v1/auth/refresh",false,20),"")
        t.eq(jar:header("auth.novelia.cc","/api/v1/auth/refresh",true,111),"")
    end)
    t.test("Cookie Max-Age wins and hostile cookie domains are ignored",function()
        local jar=Jar.new()
        jar:set("r=x; Domain=cc; Path=/", "auth.novelia.cc","/api/login",10)
        t.eq(#jar.cookies,0)
        jar:set("r=x; Max-Age=5; Expires=Wed, 01 Jan 2040 00:00:00 GMT; Secure", "auth.novelia.cc","/api/login",10)
        t.eq(jar.cookies[1].expires,15)
    end)
    t.test("Web search carries all providers and relevance sort",function()
        local captured
        local client=Client.new{http=Http.new{transport=function(o) captured=o; return {status=200,body='{"items":[],"pageNumber":0}',headers={}} end}}
        t.ok(client:listWeb{query="魔法",page=0})
        t.ok(captured.url:find("provider=kakuyomu%%2Csyosetu")); t.ok(captured.url:find("sort=2",1,true))
        t.ok(captured.url:find("%%E9%%AD%%94%%E6%%B3%%95"))
        client:listWenku{query="魔法"}; t.eq(captured.url:find("sort=",1,true),nil)
        client:listWebFavorites("folder-with-space ",{})
        t.ok(captured.url:find("sort=update",1,true)); t.ok(captured.url:find("folder%-with%-space%%20"))
    end)
    t.test("Wenku redirects keep bearer only on original API origin",function()
        local count=0
        local http=Http.new{transport=function(o)
            count=count+1
            if count==1 then t.eq(o.headers.Authorization,"Bearer synthetic"); return {status=302,headers={location="/files-temp/wenku/a.epub"}} end
            t.eq(o.headers.Authorization,nil); t.eq(o.headers.Cookie,nil)
            return {status=200,body="file",headers={}}
        end}
        t.ok(http:request{path="/api/wenku/n/file/a",token="synthetic"})
        t.eq(count,2)
    end)
    t.test("All website search filter values reach the correct API query",function()
        local url
        local client=Client.new{http=Http.new{transport=function(o) url=o.url; return {status=200,body='{"items":[],"pageNumber":0}',headers={}} end}}
        for _,field in ipairs({{"type",3},{"level",2},{"translate",2},{"sort",2}}) do
            for value=0,field[2] do
                local opts={query="作者 / 日本語",providers="hameln,pixiv",[field[1]]=value}
                assert(client:listWeb(opts))
                t.ok(url:find(field[1].."="..value,1,true)); t.ok(url:find("provider=hameln%2Cpixiv",1,true))
            end
        end
        for level=0,6 do
            assert(client:listWenku{query="",level=level})
            t.ok(url:find("level="..level,1,true)); t.eq(url:find("provider=",1,true),nil)
            t.eq(url:find("sort=",1,true),nil); t.eq(url:find("translate=",1,true),nil)
        end
    end)
    t.test("Off-origin redirects and redirect lookalikes are rejected",function()
        for _,location in ipairs({"https://evil.invalid/a","https://n.novelia.cc.evil.invalid/a","//evil.invalid/a"}) do
            local http=Http.new{transport=function() return {status=302,headers={location=location}} end}
            local value,e=http:request{path="/api/wenku/n/file/a"}
            t.eq(value,nil); t.eq(e.code,"REDIRECT_REJECTED")
        end
    end)
    t.test("HTTP 404 is not treated as expired session and 429 supplies delay",function()
        local status=404
        local http=Http.new{transport=function() return {status=status,headers={["retry-after"]="125"}} end}
        local _,e=http:request{path="/api/user/favored-web/id"}; t.eq(e.code,"NOT_FOUND")
        status=429; _,e=http:request{path="/api/novel"}; t.eq(e.retry_after,125)
    end)
    t.test("Wenku URL keeps repeated translation priorities and exact file identity",function()
        local value=assert(Client.new{}:resolveWenkuDownload(Identity.book("wenku","id"),"巻 1.epub"))
        t.ok(value.path:find("%%E5%%B7%%BB%%201.epub"))
        t.ok(value.path:find("translations=sakura&translations=gpt&translations=youdao",1,true))
        t.eq(value.path:find("translations=baidu",1,true),nil)
    end)
    t.test("TLS host checking and public image address validation",function()
        t.ok(Http.hostnameMatches("n.novelia.cc",{"*.novelia.cc"}))
        t.eq(Http.hostnameMatches("x.n.novelia.cc",{"*.novelia.cc"}),false)
        for _,ip in ipairs({"127.0.0.1","10.1.2.3","192.168.1.1","169.254.169.254","100.64.0.1","::1","::ffff:127.0.0.1"}) do t.eq(Http.isPublicAddress(ip),false) end
        t.ok(Http.isPublicAddress("8.8.8.8"))
    end)
end
