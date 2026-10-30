require("setupkoenv")
local root=assert(arg[1])
package.path=root.."/?.lua;"..package.path
local Codec=require("novelia.infra.codec")
local Http=require("novelia.infra.http")
local Auth=require("novelia.adapters.novelia.auth")
local Client=require("novelia.adapters.novelia.client")
local credentials=Codec.decode(io.read("*a"))
local report={scope="read-only real account",date=os.date("!%Y-%m-%dT%H:%M:%SZ")}
local function checked(name,value,e)
    report[name]=value~=nil
    if value==nil then report.error=e and e.code or "INVALID_RESPONSE"; print(Codec.encode(report)); os.exit(1) end
    return value
end
local http=Http.new{}
local session=checked("login",Auth.login(http,credentials.username,credentials.password))
credentials=nil
local client=Client.new{http=http,token=session.token}
local folders=checked("folders",client:listFavoriteFolders())
if folders.web[1] then checked("web_favorites",client:listWebFavorites(folders.web[1].id,{page=0,page_size=1})) end
if folders.wenku[1] then checked("wenku_favorites",client:listWenkuFavorites(folders.wenku[1].id,{page=0,page_size=1})) end
local history=checked("history",client:listWebHistory{page=0,page_size=1})
checked("history_paused",client:getHistoryPaused())
if history.items[1] then
    local detail=checked("authenticated_detail",client:getWebDetail(history.items[1].ref))
    report.website_chapter_field_present=detail.website_chapter_id~=nil
end
checked("refresh",Auth.refreshSession(http,session))
print(Codec.encode(report))
