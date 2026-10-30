local UIManager=require("ui/uimanager")
local Board=require("novelia.ui.board")
local K=require("novelia.ui.kit")
local VGroup=require("ui/widget/verticalgroup")
local HGroup=require("ui/widget/horizontalgroup")
local Top=require("ui/widget/container/topcontainer")
local Left=require("ui/widget/container/leftcontainer")
local Geom=require("ui/geometry")
local ReaderPort=require("novelia.koreader.reader_port")
local Reading=require("novelia.services.reading")
local Search=require("novelia.services.search")
local Identity=require("novelia.domain.identity")
local Language=require("novelia.domain.language")
local Util=require("novelia.domain.util")
local Screens={}; Screens.__index=Screens
local labels={web="网络小说",wenku="文库小说"}
local mode_names={zh="中文",jp="日文",["zh-jp"]="中日对照",["jp-zh"]="日中对照"}
local mode_hints={zh="显示中文译文；缺译段落保留日文。",jp="显示日文。文库下载请选择中文或对照模式。",
    ["zh-jp"]="逐段对照，中文在前，日文在后。",["jp-zh"]="逐段对照，日文在前，中文在后。"}
local source_names={sakura="Sakura",gpt="GPT",youdao="有道",baidu="百度"}
local tag_names={["ヤンデレ"]="病娇",["ハーレム"]="后宫",["シリアス"]="严肃"}
local discovery_grid={columns=3,rows=3,title_size=12,title_lines=1,caption=false}
local home_grid={columns=3,rows=1,title_size=12,title_lines=1,caption=false}
local shelf_grid={columns=3,rows=2,title_size=12,title_lines=1,caption=false}
-- Indices match the website's list/option.ts, independently for each collection.
local providers={{"kakuyomu","Kakuyomu"},{"syosetu","成为小说家吧"},{"novelup","Novelup"},
    {"hameln","Hameln"},{"pixiv","Pixiv"},{"alphapolis","Alphapolis"}}
local web_filters={{"type","类型",{"全部","连载中","已完结","短篇"}},
    {"level","分级",{"全部","一般向","R18"}},{"translate","翻译",{"全部","GPT","Sakura"}},
    {"sort","排序",{"更新","点击","相关"}}}
local wenku_levels={"全部小说","轻小说","轻文学","文学","非小说","R18男性向","R18女性向"}
local function providerSet(value)
    local result={}
    for id in value:gmatch("[^,]+") do result[id]=true end
    return result
end
local function displayTitle(value)
    local title=value or ""
    return title:sub(-5):lower()==".epub" and title:sub(1,-6) or title:sub(-4):lower()==".txt" and title:sub(1,-5) or title
end
local function providerName(book)
    if book.ref.kind=="wenku" then return labels.wenku end
    for _,provider in ipairs(providers) do if provider[1]==book.ref.provider_id then return provider[2] end end
    return book.ref.provider_id
end
local function joined(parts)
    local values={}
    for _,value in ipairs(parts) do if value and value~="" then values[#values+1]=value end end
    return table.concat(values," · ")
end
local function pageLabel(page,total)
    return total and page.." / "..math.max(1,total) or "第 "..page.." 页"
end
local function readable(e) return e and e.code~="CANCELLED" end
local function errorText(e) return e and e.message or "暂时无法加载，请重试" end
local function sizeText(n) return string.format("%.1f MiB",(n or 0)/1024/1024) end
local function compact(n,unit)
    if not n then return nil end
    local number=n>=10000 and string.format("%.1f 万",n/10000) or tostring(n)
    return number..(unit or "")
end
local function relativeTime(timestamp)
    if not timestamp then return nil end
    local seconds=math.max(0,os.time()-timestamp)
    if seconds<60 then return "刚刚" end
    if seconds<3600 then return math.floor(seconds/60).." 分钟前" end
    if seconds<86400 then return math.floor(seconds/3600).." 小时前" end
    if seconds<86400*30 then return math.floor(seconds/86400).." 天前" end
    return os.date("%Y-%m-%d",timestamp)
end

local function webMeta(book)
    local count=book.total
    if book.entries then
        count=0
        for _,entry in ipairs(book.entries) do if entry.id then count=count+1 end end
    end
    local updated=relativeTime(book.updated_at)
    return joined({providerName(book) or "",book.type or "",count and count.." 章" or "",updated and updated.."更新" or ""})
end

function Screens.new(opts)
    return setmetatable({app=opts.app,plugin=opts.plugin,stack={},sequence=0,homes={}},Screens)
end
function Screens:info(text)
    UIManager:show(require("ui/widget/infomessage"):new{text=text,timeout=5})
end

function Screens:input(title,secret,initial,done,opts)
    opts=opts or {}
    local dialog
    dialog=require("ui/widget/inputdialog"):new{title=title,input=initial or "",text_type=secret and "password" or nil,
        allow_newline=false,input_hint=secret and "密码" or opts.hint,buttons={{
            {text="取消",id="close",callback=function() UIManager:close(dialog) end},
            {text=opts.confirm_text or "确定",is_enter_default=true,enabled=opts.enabled~=false,callback=function()
                local value=dialog:getInputText()
                UIManager:close(dialog)
                if value and (value~="" or opts.allow_empty) then done(value) end
            end},
        }}}
    UIManager:show(dialog); dialog:onShowKeyboard()
    return dialog
end

function Screens:choose(title,items)
    local dialog
    local buttons={}
    for _,item in ipairs(items) do
        buttons[#buttons+1]={{text=item.text,callback=function() UIManager:close(dialog); item.callback() end}}
    end
    buttons[#buttons+1]={{text="取消",callback=function() UIManager:close(dialog) end}}
    dialog=require("ui/widget/buttondialog"):new{title=title,buttons=buttons}
    UIManager:show(dialog)
    return dialog
end

function Screens:headerActions(state)
    if state.kind=="mine" then
        local actions={}
        if state.shelf=="downloads" then
            actions[#actions+1]={text="管理",key="manage-downloads",callback=function() self:manageDownloads() end}
        elseif (state.shelf=="favorites" or state.collection=="website_history") and self.app.session.state then
            actions[#actions+1]={text="刷新",key="refresh",enabled=not state.loading,
                callback=function() self:reloadList(state) end}
        end
        actions[#actions+1]={text="设置",key="settings",callback=function() self:settings() end}
        return actions
    end
    if state.kind=="downloads" then
        return {{text="管理",key="manage-downloads",callback=function() self:manageDownloads(state.book) end}}
    end
    if state.kind=="manage_downloads" then
        local all=state.selected_count>0 and state.selected_count==state.total_count
        return {{text=all and "取消全选" or "全选",key="select-all-downloads",enabled=state.total_count>0,callback=function()
            for _,group in ipairs(state.groups) do
                local selected=state.selected[group.book.ref.key]
                for _,entry in ipairs(group.entries) do selected[entry.id]=not all or nil end
            end
            self:updateDownloadSelection(state)
        end}}
    end
    if state.kind=="detail" then return {} end
    if state.kind=="comments" then
        return {{text="刷新",callback=function() self:loadComments(state,state.comment_page,true) end}}
    end
    if state.kind=="search" then
        return {{text="搜索",key="search-filters",callback=function() self:searchInput(state.query,state) end}}
    end
    if state.kind=="search_form" then
        return {}
    end
    if state.kind=="list" then
        return {{text="刷新",key="refresh",enabled=not state.loading,callback=function() self:reloadList(state) end}}
    end
    if state.kind=="home" then return {self:closeAction()} end
    return {}
end

function Screens:closeAction()
    return {text="×",key="close",size=24,callback=function() self:exit() end}
end

-- Opens the host's KOReader menu (file manager or reader), honouring its tap/swipe activation setting.
function Screens:showHostMenu(ges,swipe)
    local menu=self.plugin and self.plugin.ui and self.plugin.ui.menu
    if not menu or not menu.onShowMenu then return false end
    local activation=menu.activation_menu
    if swipe and (activation=="tap" or ges.direction~="south") or not swipe and activation=="swipe" then return false end
    menu:onShowMenu(menu._getTabIndexFromLocation and menu:_getTabIndexFromLocation(ges))
    return true
end

function Screens:exit()
    self.stack={}
    self:back()
end

function Screens:_install(state)
    local old=self.view
    if old then
        if old.cropping_widget and old.scroll_state then old.scroll_state.scroll_offset=old.cropping_widget:getScrolledOffset() end
        if old.selected and self.state then self.state.focus=old.selected end
        self.app.covers:unwatch(old.view_id)
        UIManager:close(old)
    end
    self.sequence=self.sequence+1
    self.state=state
    local root=state.kind=="home" or state.kind=="mine"
    local view=Board:new{title=state.title or "NoveliaReader",caption=state.caption,back=not root,header_field=state.header_field,
        show_menu=function(ges,swipe) return self:showHostMenu(ges,swipe) end,
        selected=state.focus,view_id=tostring(self)..":"..self.sequence,
        nav=root and {active=state.tab or "novels",items={
            {key="novels",text="首页",callback=function() self:home() end},
            {key="mine",text="我的",callback=function() self:mine() end},
        }} or nil,actions=self:headerActions(state),
        cover_path=function(book) return self.app.covers:path(book) end,
        renderer=function(widget,width,height) return self["render_"..state.kind](self,widget,state,width,height) end,
        on_close=function() if self.state==state then self:back(true) end end}
    self.view=view
    UIManager:show(view)
    self:_covers(state)
end

function Screens:show(state,push)
    if push and self.state then self.stack[#self.stack+1]=self.state end
    self:_install(state)
end

function Screens:refresh(state)
    if self.state~=state or not self.view or self.view.closed then return end
    self.view.actions=self:headerActions(state)
    self.view.title=state.title; self.view.caption=state.caption; self.view.header_field=state.header_field
    self.view:refresh(); self:_covers(state)
end

function Screens:_covers(state)
    local view=self.view
    if not view or view.closed then return end
    local visible=view.visible_books or {}
    local ahead,far={},{}
    if state.kind=="list" and state.source=="wenku" and state.page then
        local start=(state.offset or 0)+(state.capacity or 5)+1
        for i=start,math.min(#state.page.items,start+2*(state.capacity or 5)-1) do
            local target=i<start+(state.capacity or 5) and ahead or far
            target[#target+1]=state.page.items[i]
        end
    end
    self.app.covers:queue({visible,ahead,far},view.view_id,function()
        if self.view~=view or self.state~=state or view.closed then return end
        -- Repaint the same data and page without invalidating the cover queue.
        view:refresh()
    end)
end

function Screens:back(already_closed)
    if self.state and self.state.kind=="search" then self.app.pool:cancelGroup("search") end
    local previous=table.remove(self.stack)
    if previous then self:_install(previous)
    else
        if self.view then
            self.app.covers:unwatch(self.view.view_id)
            if not already_closed then UIManager:close(self.view) end
        end
        self.view=nil; self.state=nil
    end
end

function Screens:home()
    self.stack={}
    local partition=self.app.session:partition()
    local state=self.homes[partition] or {kind="home",title="首页",tab="novels",groups={}}
    self.homes[partition]=state
    self:show(state)
    for _,kind in ipairs({"web","wenku"}) do self:loadHome(state,kind) end
end

function Screens:loadHome(state,kind,force)
    self.app:cached("home:"..kind,kind=="web" and "listWeb" or "listWenku",{{page=0,page_size=kind=="web" and 20 or 24,sort=1}},
        function(page,e,meta)
            local g=state.groups[kind] or {}; state.groups[kind]=g
            if page then g.page=page; g.error=nil elseif readable(e) then g.error=e end
            g.stale=meta and meta.stale
            self:refresh(state)
        end,{force=force})
end

function Screens:render_home(view,state,width,height)
    local group=VGroup:new{align="left",view:searchbar(width,function() self:searchInput() end)}
    local room=height-group:getSize().h-2*K.px(40)
    local card_h=Board.cardHeight()
    local web_height=math.min(3*card_h+2*K.px(8),room-K.px(150))
    for _,kind in ipairs({"web","wenku"}) do
        group[#group+1]=view:sectionHeader(labels[kind],width,function() self:list(kind) end,"更多 ›","more:"..kind)
        local g=state.groups[kind] or {}
        local body_height=kind=="web" and web_height or room-web_height
        if g.page and #g.page.items>0 then
            group[#group+1]=kind=="web" and view:cardList(g.page.items,width,body_height,0,function(book) self:detail(book) end,{meta=webMeta})
                or view:bookGrid(g.page.items,width,body_height,0,function(book) self:detail(book) end,home_grid)
        else
            group[#group+1]=self:collectionMessage(view,width,body_height,g.page~=nil,g.error,
                function() self:loadHome(state,kind,true) end,g.page and "暂无作品" or "正在加载…")
        end
    end
    return group
end

function Screens:collectionMessage(view,width,height,loaded,err,retry,text,key)
    if not err then return view:message(text or (loaded and "暂无作品" or "正在加载…"),width,height) end
    return VGroup:new{align="left",view:message(errorText(err),width,height-K.px(42)),
        view:secondary("重试",width,retry,{key=key or errorText(err).." · 重试"})}
end

function Screens:searchField(state)
    state.header_field={text=state.query,hint="搜索"..labels[state.scope],key="query",callback=function()
        self:input("搜索",false,state.query,function(query) state.query=query; self:submitSearch(state) end,
            {hint="搜索",allow_empty=true,confirm_text="搜索",enabled=state.scope~="web" or state.filters.web.providers~=""})
    end}
end

function Screens:searchInput(initial,target)
    target=target or (self.state and self.state.kind=="search" and self.state)
    local previous=target and {query=target.query,scope=target.search.scope,filters=target.search.filters} or self.search_options or {}
    local state={kind="search_form",title="",tab="novels",query=initial or target and target.query or "",target=target,
        scope=target and previous.scope or "web",filters=Util.copy(previous.filters or Search.defaults)}
    self:searchField(state); self:show(state,true)
end

function Screens:submitSearch(state)
    if state.scope=="web" and state.filters.web.providers=="" then return end
    local query=state.query:match("^%s*(.-)%s*$")
    local options={scope=state.scope,filters=Util.copy(state.filters),query=query}
    self.search_options=Util.copy(options)
    if state.target then
        local target=state.target
        self:back()
        target.query=query; target.caption=query~="" and query or "按条件浏览"
        self:rememberSearch(query)
        target.search:submit(query,function() self:refresh(target) end,options)
    else self:search(query,options,true) end
end

function Screens:rememberSearch(query)
    local ok,e=Search.remember(self.app:context().store,query)
    if not ok then self:info(errorText(e)) end
end

function Screens:searchHistory(view,state,width,height)
    local recent=Search.recent(self.app:context().store)
    local group=VGroup:new{align="left",K.text("最近搜索",{size=17,bold=true}),K.vspace(K.px(6))}
    if #recent==0 then group[#group+1]=K.text("暂无搜索记录",{size=14,color=K.MUTED}) end
    for _,query in ipairs(recent) do
        group[#group+1]=view:searchHistoryRow(query,width,function()
            state.query=query; self:submitSearch(state)
        end,function()
            local ok,e=Search.forget(self.app:context().store,query)
            if not ok then self:info(errorText(e)); return end
            self:refresh(state)
        end)
    end
    return view:scrollContent(group,width,height,state)
end

function Screens:searchFilterRow(view,state,width,kind,field,label,names)
    local items={}
    for i,name in ipairs(names) do
        local value=i-1
        items[#items+1]={text=name,key="filter:"..kind..":"..field..":"..value,active=state.filters[kind][field]==value,
            callback=function() state.filters[kind][field]=value; self:refresh(state) end}
    end
    return view:filterRow(label,width,items)
end

function Screens:render_search_form(view,state,width,height)
    local group=VGroup:new{align="left",K.vspace(K.px(8))}
    local scopes={}
    for _,kind in ipairs({"web","wenku"}) do
        scopes[#scopes+1]={text=labels[kind],key="scope:"..kind,active=state.scope==kind,
            callback=function() state.scope=kind; self:searchField(state); self:refresh(state) end}
    end
    group[#group+1]=view:chips(width,scopes,{padding_v=5})
    group[#group+1]=K.vspace(K.px(6))
    if state.scope=="web" then
        local selected=providerSet(state.filters.web.providers)
        local items={}
        for _,provider in ipairs(providers) do
            local id=provider[1]
            items[#items+1]={text=provider[2],key="provider:"..id,active=selected[id]==true,callback=function()
                selected[id]=not selected[id]
                local chosen={}
                for _,p in ipairs(providers) do if selected[p[1]] then chosen[#chosen+1]=p[1] end end
                state.filters.web.providers=table.concat(chosen,","); self:refresh(state)
            end}
        end
        group[#group+1]=view:filterRow("来源",width,items)
        for _,filter in ipairs(web_filters) do
            group[#group+1]=self:searchFilterRow(view,state,width,"web",filter[1],filter[2],filter[3])
        end
        if state.filters.web.providers=="" then
            group[#group+1]=K.box("请至少选择一个来源",{width=width,size=13,color=K.MUTED,lines=1})
        end
    elseif state.scope=="wenku" then
        group[#group+1]=self:searchFilterRow(view,state,width,"wenku","level","分级",wenku_levels)
    end
    group[#group+1]=K.vspace(K.px(8))
    group[#group+1]=view:primary("搜索",width,function() self:submitSearch(state) end,
        {key="submit-search",enabled=state.scope~="web" or state.filters.web.providers~=""})
    group[#group+1]=K.vspace(K.px(16))
    group:resetLayout()
    group[#group+1]=self:searchHistory(view,state,width,math.max(K.px(50),height-group:getSize().h))
    return group
end

function Screens:search(query,options,replace)
    local state={kind="search",title="搜索结果",caption=query~="" and query or "按条件浏览",tab="novels",query=query}
    self:rememberSearch(query)
    state.search=Search.new{page_size={wenku=9},cancel=function() self.app.pool:cancelGroup("search") end,
        request=function(kind,opts,done) self.app:request(kind=="web" and "listWeb" or "listWenku",{opts},done,{group="search",priority=3}) end}
    if options then
        state.search.scope=options.scope; state.search.filters=Util.copy(options.filters or Search.defaults)
    end
    self:show(state,not replace)
    state.search:submit(query,function() self:refresh(state) end,options)
end

local function filterValue(kind,field,filters)
    if kind=="wenku" then return wenku_levels[filters.level+1] end
    if field=="providers" then
        local selected,count,name=providerSet(filters.providers),0
        for _,provider in ipairs(providers) do if selected[provider[1]] then count=count+1; name=provider[2] end end
        return count==#providers and "全部来源" or count==1 and name or count.." 个来源"
    end
    for _,filter in ipairs(web_filters) do
        if filter[1]==field then
            local value=filters[field]
            return field=="sort" and "按"..filter[3][value+1] or value==0 and "全部"..filter[2] or filter[3][value+1]
        end
    end
end

function Screens:applyResultFilters(state,filters)
    if self.state~=state then return end
    local options={scope=state.search.scope,filters=filters,query=state.query}
    self.search_options=Util.copy(options)
    state.search:submit(state.query,function() self:refresh(state) end,options)
end

function Screens:resultFilter(state,field)
    local kind=state.search.scope
    local filters=Util.copy(state.search.filters)
    if field=="providers" then
        local selected=providerSet(filters.web.providers)
        local function value()
            local chosen={}
            for _,provider in ipairs(providers) do if selected[provider[1]] then chosen[#chosen+1]=provider[1] end end
            return table.concat(chosen,",")
        end
        local dialog
        local buttons={}
        for i,provider in ipairs(providers) do
            local id,label=provider[1],provider[2]
            local row=math.ceil(i/2); buttons[row]=buttons[row] or {}
            buttons[row][#buttons[row]+1]={id=id,text=label,align="left",padding_h=K.px(12),
                text_font_size=16,avoid_text_truncation=false,checked_func=function() return selected[id] end,callback=function()
                selected[id]=not selected[id]
                local button=dialog:getButtonById(id)
                -- Keep the button's geometry and the label's left edge fixed.
                button.label_widget:setText(button:getDisplayText())
                UIManager:setDirty(dialog,"ui")
            end}
        end
        buttons[#buttons+1]={{text="取消",callback=function() UIManager:close(dialog) end},
            {id="apply",text="应用",enabled_func=function() return value()~="" end,callback=function()
                filters.web.providers=value()
                if filters.web.providers=="" then return end
                UIManager:close(dialog); self:applyResultFilters(state,filters)
            end}}
        dialog=require("ui/widget/buttondialog"):new{title="来源（可多选）",buttons=buttons}
        UIManager:show(dialog)
        return dialog
    end
    local label,names="分级",wenku_levels
    if kind=="web" then
        for _,filter in ipairs(web_filters) do if filter[1]==field then label,names=filter[2],filter[3]; break end end
    end
    local choices={}
    for i,name in ipairs(names) do
        local value=i-1
        choices[#choices+1]={text=(filters[kind][field]==value and "✓ " or "")..name,callback=function()
            filters[kind][field]=value; self:applyResultFilters(state,filters)
        end}
    end
    return self:choose(label,choices)
end

function Screens:render_search(view,state,width,height)
    local search=state.search
    local group=VGroup:new{align="left"}
    local chips={}
    for _,kind in ipairs({"web","wenku"}) do
        chips[#chips+1]={text=labels[kind],active=search.scope==kind,callback=function() search:setScope(kind) end}
    end
    group[#group+1]=view:chips(width,chips,{padding_v=5})
    local kind=search.scope
    local values=search.filters[kind]
    local filters={}
    for _,field in ipairs(kind=="web" and {"providers","type","level","translate","sort"} or {"level"}) do
        filters[#filters+1]={text=filterValue(kind,field,values).." ▾",key="result-filter:"..field,
            active=values[field]~=Search.defaults[kind][field],callback=function() self:resultFilter(state,field) end}
    end
    group[#group+1]=view:chips(width,filters,{gap=6,padding_v=4})
    local body_height=height-group:getSize().h-K.px(34)
    local g=search[kind]
    local page=g.pages[g.page_index]
    local items=page and page.items or {}
    local capacity=kind=="web" and Board.cardCapacity(body_height) or 9
    if type(search.page_size)=="table" and not search.page_size[kind] then search.page_size[kind]=capacity end
    if #items>0 and g.error then
        group[#group+1]=view:action("此类加载失败 · 重试",width,
            function() search:load(kind,g.failed_page or g.page_index,true) end,{height=K.px(32),size=14})
        body_height=body_height-K.px(32)
        capacity=kind=="web" and Board.cardCapacity(body_height) or 9
    end
    g.capacity=capacity
    if g.want_last and not g.loading then
        g.offset=math.floor(math.max(0,#items-1)/capacity)*capacity; g.want_last=nil
    end
    local offset=math.floor((g.offset or 0)/capacity)*capacity
    g.offset=offset
    if #items>0 then
        group[#group+1]=kind=="web" and view:cardList(items,width,body_height,offset,function(book) self:detail(book) end,{meta=webMeta})
            or view:bookGrid(items,width,body_height,offset,function(book) self:detail(book) end,discovery_grid)
    else
        group[#group+1]=self:collectionMessage(view,width,body_height,not g.loading,g.error,
            function() search:load(kind,g.failed_page or g.page_index,true) end,g.loading and "正在搜索…" or "没有找到作品","此类加载失败 · 重试")
    end
    local function move(step)
        local target=offset+step*capacity
        if target>=0 and target<#items then g.offset=target; self:refresh(state)
        else g.want_last=step<0; search:load(kind,g.page_index+step) end
    end
    local prev=not g.loading and (offset>0 or g.page_index>0) and function() move(-1) end or nil
    local next_page=not g.loading and (offset+capacity<#items or page and page.has_more and not g.stopped)
        and function() move(1) end or nil
    group[#group+1]=view:pager(width,pageLabel((g.loading and g.requested_page or g.page_index)+1,g.page_count),prev,next_page,true)
    return group
end

function Screens:list(kind)
    local state={kind="list",source=kind,title=labels[kind],
        tab="novels",server_page=0,offset=0}
    self:show(state,true); self:loadList(state)
end

function Screens:loadList(state,force)
    state.request_sequence=(state.request_sequence or 0)+1
    local sequence=state.request_sequence
    state.loading=true
    state.pages=state.pages or {}
    local method,args,key,auth
    local opts={page=state.server_page or 0,page_size=assert(state.page_sizes[state.source])}
    if state.collection=="favorites" then
        if not state.folder_id then state.loading=false; self:refresh(state); return end
        method=state.source=="web" and "listWebFavorites" or "listWenkuFavorites"
        args={state.folder_id,opts}; key=Identity.pack("favorites",state.source,state.folder_id,tostring(opts.page_size),tostring(opts.page)); auth=true
    elseif state.collection=="website_history" then
        method="listWebHistory"; args={opts}; key="website-history:"..opts.page_size..":"..opts.page; auth=true
    else method=state.source=="web" and "listWeb" or "listWenku"; args={opts}; key="list:"..state.source..":"..opts.page_size..":"..opts.page end
    self.app:cached(key,method,args,function(page,e)
        if state.request_sequence~=sequence then return end
        state.loading=false
        if page then
            local accepted,err=require("novelia.domain.page").accept(state,page)
            if accepted then
                state.page=page; state.error=nil
                if state.want_last then
                    state.offset=math.floor(math.max(0,#page.items-1)/(state.capacity or 1))*(state.capacity or 1)
                    state.want_last=nil
                end
            else state.error=err end
        elseif readable(e) then state.error=e end
        self:refresh(state)
    end,{auth=auth,force=force})
end

function Screens:reloadList(state)
    if state.collection=="favorites" and not state.folder_id then self:loadFavoriteFolders(state,true)
    else self:loadList(state,true) end
    self:refresh(state)
end

function Screens:render_list(view,state,width,height)
    local group=VGroup:new{align="left"}
    local function reload() self:reloadList(state) end
    if state.collection=="favorites" then
        local chips={}
        for _,kind in ipairs({"web","wenku"}) do
            chips[#chips+1]={text=labels[kind],key="source:"..kind,active=state.source==kind,callback=function()
                state.source=kind; state.server_page=0; state.offset=0; state.page=nil; state.page_count=nil
                state.pages={}; state.fingerprints={}; state.stopped=nil; state.error=nil
                self:refresh(state); self:selectFirstFolder(state)
            end}
        end
        local sources=view:chips(width,chips,{padding_v=5,gap=8})
        local left=sources:getSize().w
        local bar=HGroup:new{align="top",sources}
        if state.folders and #(state.folders[state.source] or {})>0 then
            bar[#bar+1]=K.hspace(K.px(12))
            bar[#bar+1]=view:rightAction((state.folder_title or "选择收藏夹").." ▾",width-left-K.px(12),
                function() self:chooseFolder(state) end,"folder")
        end
        group[#group+1]=Top:new{dimen=Geom:new{w=width,h=K.px(48)},bar}
    elseif state.collection=="website_history" then group[#group+1]=self:historyChips(view,width,"website") end
    local body_height=height-group:getSize().h-K.px(34)
    local grid_options=state.kind=="list" and discovery_grid or shelf_grid
    state.capacity=state.source=="web" and Board.cardCapacity(body_height) or view:gridCapacity(width,body_height,grid_options)
    state.page_sizes=state.page_sizes or {}
    state.page_sizes[state.source]=state.page_sizes[state.source] or state.capacity
    local items=state.page and state.page.items or {}
    if #items>0 and state.error then
        group[#group+1]=view:action(errorText(state.error).." · 重试",width,reload,{height=K.px(32),size=14})
        body_height=body_height-K.px(32)
        state.capacity=state.source=="web" and Board.cardCapacity(body_height) or view:gridCapacity(width,body_height,grid_options)
    end
    -- An error row can shrink the capacity; keep the offset on a page boundary.
    local offset=math.floor((state.offset or 0)/state.capacity)*state.capacity
    state.offset=offset
    if #items>0 then
        local function meta(book)
            if state.collection=="website_history" then
                local when=relativeTime(book.last_read_at)
                return joined({providerName(book) or "",when and "看过 "..when or ""})
            end
            return webMeta(book)
        end
        group[#group+1]=state.source=="web" and view:cardList(items,width,body_height,offset,
            function(book) self:detail(book) end,{meta=meta})
            or view:bookGrid(items,width,body_height,offset,function(book) self:detail(book) end,grid_options)
    elseif state.kind=="mine" and not state.loading and not state.error
        and (state.page or state.collection=="favorites" and state.folders and not state.folder_id) then
        group[#group+1]=view:emptyShelf(state.collection=="favorites" and "还没有收藏" or "还没有网站阅读记录",
            state.collection=="favorites" and "在 Novelia 收藏的作品会显示在这里。" or "网站的网络小说阅读记录会显示在这里。",width,body_height)
    else
        group[#group+1]=self:collectionMessage(view,width,body_height,state.page~=nil and not state.loading,state.error,reload)
    end
    local function move(step)
        local target=offset+step*state.capacity
        if target>=0 and target<#items then state.offset=target; self:refresh(state)
        else
            state.server_page=state.server_page+step; state.offset=0; state.want_last=step<0; state.page=nil
            self:loadList(state); self:refresh(state)
        end
    end
    local prev=(offset>0 or state.server_page>0) and not state.loading and function() move(-1) end or nil
    local next_page=(offset+state.capacity<#items or state.page and state.page.has_more and not state.stopped)
        and not state.loading and function() move(1) end or nil
    group[#group+1]=view:pager(width,pageLabel(state.server_page+1,state.page_count),prev,next_page,true)
    return group
end

function Screens:detail(book)
    local reading=self.app:context().reading
    local saved=reading:book(book.ref)
    local state={kind="detail",title="作品详情",tab=self.state and self.state.tab or "novels",book=saved or book,loading=true}
    self:show(state,true)
    self:loadDetail(state)
end
function Screens:loadDetail(state,force)
    state.detail_sequence=(state.detail_sequence or 0)+1
    local sequence=state.detail_sequence
    state.loading=true; state.error=nil; state.caption=nil
    self:refresh(state)
    self.app:detail(state.book,function(book,e,meta)
        if state.detail_sequence~=sequence then return end
        state.loading=meta and meta.cached and (meta.stale or force) or false
        if book then state.book=book; state.error=nil elseif readable(e) then state.error=e end
        state.caption=state.error and errorText(state.error).."，显示本机缓存" or nil
        self:refresh(state)
    end,force)
end

function Screens:searchAuthor(book,name)
    local filters=Util.copy(Search.defaults)
    self:search(name,{scope=book.ref.kind,filters=filters})
end

function Screens:loadComments(state,page,force)
    state.comment_sequence=(state.comment_sequence or 0)+1
    local sequence=state.comment_sequence
    page=page or state.comment_page or 1
    state.comments_loading=true; state.comment_error=nil; state.requested_comment_page=page
    self:refresh(state)
    local key=Identity.pack("comments",state.book.ref.key,tostring(state.root_id or "roots"),"10",tostring(page))
    self.app:cached(key,"listComments",{state.book.ref,{page=page,page_size=10,root_id=state.root_id}},function(data,e)
        if state.comment_sequence~=sequence then return end
        state.comments_loading=false
        if data then
            state.comment_data=data; state.comment_page=page; state.comment_error=nil
            if state.kind=="comments" then state.reset_scroll=true end
        elseif readable(e) then state.comment_error=e end
        self:refresh(state)
    end,{force=force,group="comments"})
end

function Screens:comments(book,comment)
    local state={kind="comments",title=comment and "回复" or "评论",caption=book.title,tab=self.state and self.state.tab or "novels",
        book=book,root_comment=comment,root_id=comment and comment.id}
    self:show(state,true); self:loadComments(state)
end

function Screens:commentItems(view,state,width)
    local group=VGroup:new{align="left"}
    local function append(item,reply)
        local date=K.text(type(item.createdAt)=="string" and item.createdAt:sub(1,10) or "",{size=12,color=K.MUTED})
        local author_width=width-date:getSize().w-K.px(12)
        local author=K.text(item.authorUsername or "匿名读者",{size=15,bold=true,width=author_width})
        group[#group+1]=K.vspace(K.px(10))
        group[#group+1]=HGroup:new{align="center",
            Left:new{dimen=Geom:new{w=author_width,h=math.max(author:getSize().h,date:getSize().h)},author},
            K.hspace(K.px(12)),date}
        group[#group+1]=K.vspace(K.px(6))
        group[#group+1]=K.box(item.content,{width=width,size=16})
        if reply then
            group[#group+1]=view:action("回复 "..(tonumber(item.replyCount) or 0).." ›",width,
                function() self:comments(state.book,item) end,{size=13,height=K.px(30),key="comment:"..item.id,align="left"})
        end
        group[#group+1]=K.vspace(K.px(8)); group[#group+1]=K.rule(width)
    end
    local data=state.comment_data
    if state.root_comment then
        append(state.root_comment,false)
        group[#group+1]=view:groupLabel("全部回复 · "..(data and (data.total or #data.items) or 0),width)
    end
    if state.comment_error then
        group[#group+1]=self:collectionMessage(view,width,K.px(122),true,state.comment_error,
            function() self:loadComments(state,state.comment_page,true) end,nil,"comments:retry")
    end
    if data then
        for _,item in ipairs(data.items) do append(item,not state.root_id) end
        if #data.items==0 then group[#group+1]=view:message(state.root_id and "暂无回复" or "暂无评论",width,K.px(80)) end
    elseif not state.comment_error then
        group[#group+1]=view:message("正在加载评论…",width,K.px(80))
    end
    return group
end

function Screens:render_comments(view,state,width,height)
    local data=state.comment_data
    local group=self:commentItems(view,state,width-K.px(18))
    local page=state.comment_page or 1
    local prev=page>1 and not state.comments_loading and function() self:loadComments(state,page-1) end or nil
    local next_page=data and data.has_more and not state.comments_loading and function() self:loadComments(state,page+1) end or nil
    return VGroup:new{align="left",view:scrollContent(group,width,height-K.px(42),state),K.vspace(K.px(8)),
        view:pager(width,pageLabel(state.comments_loading and state.requested_comment_page or page,data and data.page_count),prev,next_page)}
end

local function downloadedEntries(reading,book)
    local entries={}
    for _,pub in pairs(reading:index()) do
        if pub.ref.key==book.ref.key and pub.entry_id and reading:exists(pub) then entries[pub.entry_id]=true end
    end
    return entries
end

function Screens:detailMore(state)
    local choices={{text="刷新详情",callback=function() self:loadDetail(state,true) end}}
    if state.book.ref.kind=="web" and self.app.session.state then
        choices[#choices+1]={text="从网站位置打开",callback=function() self:websitePosition(state.book) end}
    end
    self:choose("作品操作",choices)
end

function Screens:summary(book)
    local zh=book.summary_zh or book.summary or ""
    local jp=book.summary_jp or ""
    local text=zh
    if jp~="" and jp~=zh then text=text..(text~="" and "\n\n" or "")..jp end
    UIManager:show(require("ui/widget/textviewer"):new{title=book.title,text=text~="" and text or "暂无简介"})
end

function Screens:render_detail(view,state,width,height)
    local book=state.book
    local wenku=book.ref.kind=="wenku"
    local gap=K.px(18)
    local cover_w=wenku and math.floor(math.min(K.px(150),width*0.32)) or 0
    local meta_width=wenku and width-cover_w-gap or width
    local function link(widget,key,callback)
        local tap=K.tap(widget,function() if not view.closed then callback() end end)
        tap.action_key=key
        view.layout[#view.layout+1]={tap}
        return tap
    end
    view.title_widget=K.box(book.title,{width=meta_width,size=22,bold=true,lines=wenku and 4 or 3})
    local meta=VGroup:new{align="left",view.title_widget}
    if book.original_title and book.original_title~="" and book.original_title~=book.title then
        meta[#meta+1]=K.vspace(K.px(8))
        meta[#meta+1]=K.box(book.original_title,{width=meta_width,size=14,color=K.MUTED,lines=2})
    end
    local authors=book.authors or {}
    if #authors==0 and book.author and book.author~="" then authors={book.author} end
    local author=K.text(#authors>0 and table.concat(authors,"、").." ›" or "作者未标注",{width=meta_width,size=15})
    if #authors>0 then
        author=link(author,"author",function()
            if #authors==1 then self:searchAuthor(book,authors[1]); return end
            local choices={}
            for _,name in ipairs(authors) do
                choices[#choices+1]={text=name,callback=function() self:searchAuthor(book,name) end}
            end
            self:choose("选择作者",choices)
        end)
    end
    meta[#meta+1]=K.vspace(K.px(8)); meta[#meta+1]=author
    if not wenku then
        local provider=book.ref.provider_id
        for _,item in ipairs(providers) do if item[1]==provider then provider=item[2]; break end end
        local info={provider or labels.web}
        if book.visited then info[#info+1]=compact(book.visited,"浏览") end
        if book.points then
            local points=book.points>=1000 and string.format("%.1fk",book.points/1000) or tostring(book.points)
            info[#info+1]=book.ref.provider_id=="kakuyomu" and "★"..points or points.." PT"
        end
        meta[#meta+1]=K.vspace(K.px(8))
        meta[#meta+1]=K.text(table.concat(info," · "),{width=meta_width,size=13,color=K.MUTED})
    end
    local tags,choices={},{}
    if wenku and book.label and book.label~="" then tags[#tags+1]=book.label end
    for _,source in ipairs({book.attentions or {},book.tags or {}}) do
        for _,tag in ipairs(source) do
            local label=tag_names[tag] or tag
            tags[#tags+1]=label
            choices[#choices+1]={text=label,callback=function() self:searchAuthor(book,tag.."$") end}
        end
    end
    if #tags>0 then
        local widget=K.box(table.concat(tags," · ")..(#choices>0 and " ›" or ""),{width=meta_width,size=13,color=K.MUTED,lines=2})
        if #choices>0 then widget=link(widget,"tags",function() self:choose("选择标签",choices) end) end
        meta[#meta+1]=K.vspace(K.px(8)); meta[#meta+1]=widget
    end
    local hero=meta
    view.cover_widget=nil
    if wenku then
        view.visible_books[#view.visible_books+1]=book
        view.cover_widget=K.cover{width=cover_w,height=math.floor(cover_w*1.45),title=book.title,
            path=view.cover_path and view.cover_path(book)}
        hero=HGroup:new{align="top",view.cover_widget,K.hspace(gap),meta}
    end
    local count=0
    for _,entry in ipairs(book.entries or {}) do if entry.id then count=count+1 end end
    local stats=wenku and {{book.entries and #book.entries,"卷"},{compact(book.visited),"浏览"},
        {book.updated_at and os.date("%Y-%m-%d",book.updated_at),"更新"}}
        or {{book.type,"状态"},{book.entries and count or book.total,"章节"},
            {book.total_characters and compact(book.total_characters):gsub(" ",""),"字数"},{relativeTime(book.updated_at),"更新"}}
    view.stats_row=view:statsRow(stats,width)
    local reading=self.app:context().reading
    local progress=reading:progress(book.ref)
    local current=progress and progress.entry_id and Reading.entryById(book,progress.entry_id)
    local retry=not progress and count==0 and not state.loading and state.error~=nil
    local label=progress and (current and "继续阅读 · "..displayTitle(current.title) or "继续阅读")
        or count>0 and "开始阅读" or state.loading and "正在加载…" or retry and "加载失败，点此重试" or "开始阅读"
    view.read_button=view:primary(label,width,function()
        if retry then self:loadDetail(state,true) else self:continueBook(book) end
    end,{key="read",enabled=progress~=nil or count>0 or retry})
    local actions=HGroup:new{align="center"}
    local small=math.floor((width-3*K.px(10))/4)
    local buttons={
        {wenku and "卷目录" or "章节目录","catalog",function() self:catalog(book) end,count>0},
        {"评论","comments",function() self:comments(book) end,true},
        {"已下载","downloaded",function() self:downloads(book) end,next(downloadedEntries(reading,book))~=nil},
        {"更多","more",function() self:detailMore(state) end,true},
    }
    local focus={}
    for i,item in ipairs(buttons) do
        if i>1 then actions[#actions+1]=K.hspace(K.px(10)) end
        local w=i==#buttons and width-3*(small+K.px(10)) or small
        local button=view:secondary(item[1],w,item[3],{key=item[2],enabled=item[4]})
        view.layout[#view.layout]=nil
        focus[#focus+1]=button; actions[#actions+1]=button
    end
    view.layout[#view.layout+1]=focus
    local group=VGroup:new{align="left",K.vspace(K.px(8)),hero,K.vspace(K.px(16)),view.stats_row,
        K.vspace(K.px(16)),view.read_button,K.vspace(K.px(10)),actions,K.vspace(K.px(12)),view:sectionHeader("简介",width)}
    local zh=book.summary_zh or book.summary or ""
    local jp=book.summary_jp or ""
    local summary=zh~="" and zh or jp~="" and jp or "暂无简介"
    local remaining=height-group:getSize().h
    local line_h=math.floor(K.face(16).size*1.3+0.5)
    local function preview(reserve)
        return K.box(summary,{width=width,size=16,line_height=0.3,fixed=true,
            height=math.max(line_h,math.floor((remaining-reserve)/line_h)*line_h)})
    end
    view.summary_widget=preview(0)
    local expand=view.summary_widget.line_with_ellipsis~=nil or jp~=""
    if expand then view.summary_widget:free(); view.summary_widget=preview(K.px(34)) end
    view.summary_truncated=view.summary_widget.line_with_ellipsis~=nil
    group[#group+1]=view.summary_widget
    view.summary_button=nil
    if expand then
        view.summary_button=view:action("展开完整简介 ›",width,function() self:summary(book) end,
            {key="summary",size=14,height=K.px(34),align="left"})
        group[#group+1]=view.summary_button
    end
    return group
end

function Screens:catalog(book)
    if not book.entries then self:info("目录尚未加载，请稍后重试"); return end
    local reading=self.app:context().reading
    local progress=reading:progress(book.ref)
    local state={kind="catalog",title=book.ref.kind=="web" and "章节目录" or "卷目录",caption=book.title,
        tab=self.state and self.state.tab or "novels",book=book,current_id=progress and progress.entry_id,
        downloaded=downloadedEntries(reading,book)}
    for i,entry in ipairs(book.entries) do
        if entry.id and entry.id==state.current_id then state.current_index=i; break end
    end
    self:show(state,true)
end

function Screens:render_catalog(view,state,width,height)
    local group=VGroup:new{align="left"}
    local capacity=math.max(1,math.floor((height-K.px(34))/K.px(50)))
    local entries=state.book.entries or {}
    state.capacity=capacity
    state.offset=math.min(math.floor((state.offset or (state.current_index or 1)-1)/capacity)*capacity,
        math.floor(math.max(0,#entries-1)/capacity)*capacity)
    for i=state.offset+1,math.min(#entries,state.offset+capacity) do
        local entry=entries[i]
        if entry.id then
            local current=entry.id==state.current_id
            group[#group+1]=view:listRow(displayTitle(entry.title),width,function() self:read(state.book,entry) end,
                {key=entry.id,bold=current,trailing=current and "读到这里" or state.downloaded[entry.id] and "已下载" or nil})
        else group[#group+1]=view:groupLabel(displayTitle(entry.title),width) end
    end
    if #entries==0 then group[#group+1]=view:message("暂无可读取的章节或卷",width,K.px(120)) end
    group[#group+1]=K.vspace(math.max(0,height-group:getSize().h-K.px(34)))
    group[#group+1]=view:pager(width,(math.floor(state.offset/capacity)+1).." / "..math.max(1,math.ceil(#entries/capacity)),
        state.offset>0 and function() state.offset=math.max(0,state.offset-capacity); self:refresh(state) end or nil,
        state.offset+capacity<#entries and function() state.offset=state.offset+capacity; self:refresh(state) end or nil,true)
    return group
end

function Screens:mine(shelf,history_source)
    self.stack={}
    self.shelves=self.shelves or {}
    local partition=self.app.session:partition()
    local saved=self.shelves[partition] or {active="favorites",states={}}
    self.shelves[partition]=saved
    shelf=shelf or saved.active
    saved.active=shelf
    local state=saved.states[shelf]
    if not state then
        state={kind="mine",title="我的",tab="mine",shelf=shelf,offset=0,server_page=0,source="web",history_source="local"}
        if shelf=="favorites" then state.collection="favorites" end
        saved.states[shelf]=state
    end
    if shelf=="history" and history_source and state.history_source~=history_source then
        state.request_sequence=(state.request_sequence or 0)+1
        state.history_source=history_source
        state.collection=history_source=="website" and "website_history" or nil
        state.offset=0; state.server_page=0; state.page=nil; state.page_count=nil; state.pages={}; state.fingerprints={}; state.stopped=nil; state.error=nil
    end
    self:show(state)
    if shelf=="favorites" and self.app.session.state and not state.folders then self:loadFavoriteFolders(state)
    elseif shelf=="history" and state.history_source=="website" and self.app.session.state and not state.page then self:loadList(state) end
end

function Screens:render_mine(view,state,width,height)
    local group=VGroup:new{align="left",view:shelfTabs(width,state.shelf,function(shelf) self:mine(shelf) end)}
    local remaining=height-group:getSize().h
    if not self.app.session.state and (state.shelf=="favorites" or state.collection=="website_history") then
        if state.shelf=="history" then
            local chips=self:historyChips(view,width,"website")
            remaining=remaining-chips:getSize().h; group[#group+1]=chips
        end
        group[#group+1]=view:emptyShelf(state.shelf=="favorites" and "登录后查看收藏" or "登录后查看网站历史",
            "本机历史和已下载内容可离线阅读。",width,remaining,
            {text="登录 Novelia",key="login",callback=function() self:login() end})
    else
        local renderer=state.shelf=="downloads" and "render_downloads"
            or state.shelf=="history" and state.history_source=="local" and "render_local_history" or "render_list"
        group[#group+1]=self[renderer](self,view,state,width,remaining)
    end
    return group
end

function Screens:login()
    local from_settings=self.state and self.state.kind=="settings"
    local dialog
    local function submit()
        local fields=dialog:getFields()
        local username,password=fields[1],fields[2]
        if not username or username=="" or not password or password=="" then return end
        UIManager:close(dialog)
        local busy=require("ui/widget/infomessage"):new{text="正在登录…",dismissable=false}
        UIManager:show(busy)
        self.app:login(username,password,function(state,e)
            UIManager:close(busy)
            if state then
                self.homes={}; self.shelves={}; self:mine()
                if from_settings then self:settings() end
            elseif readable(e) then self:info(errorText(e)) end
        end)
    end
    dialog=require("ui/widget/multiinputdialog"):new{title="登录 Novelia",fields={
        {text="",hint="用户名",allow_newline=false},
        {text="",hint="密码",text_type="password",allow_newline=false},
    },buttons={{{text="取消",id="close",callback=function() UIManager:close(dialog) end},
        {text="登录",is_enter_default=true,callback=submit}}},enter_callback=submit}
    UIManager:show(dialog); dialog:onShowKeyboard()
    return dialog
end

function Screens:favorites()
    self:mine("favorites")
end
function Screens:loadFavoriteFolders(state,force)
    state.loading=true
    self.app:cached("favorite-folders","listFavoriteFolders",{},function(folders,e)
        if folders then state.folders=folders; self:selectFirstFolder(state)
        elseif readable(e) then state.loading=false; state.error=e; self:refresh(state) end
    end,{auth=true,force=force})
end
function Screens:selectFirstFolder(state)
    local folders=state.folders and state.folders[state.source] or {}
    local folder=folders[1]
    state.folder_id=folder and folder.id; state.folder_title=folder and folder.title
    state.page=nil; state.page_count=nil; state.error=nil
    self:loadList(state); self:refresh(state)
end
function Screens:chooseFolder(state)
    local folders=state.folders and state.folders[state.source] or {}
    if #folders==0 then self:info("此类没有收藏夹"); return end
    local choices={}
    for _,folder in ipairs(folders) do choices[#choices+1]={text=folder.title,callback=function()
        state.folder_id=folder.id; state.folder_title=folder.title; state.server_page=0; state.offset=0; state.page=nil; state.page_count=nil
        state.pages={}; state.fingerprints={}; state.stopped=nil
        self:loadList(state); self:refresh(state)
    end} end
    self:choose("选择收藏夹",choices)
end

function Screens:historyChips(view,width,active)
    return view:chips(width,{
        {text="本机",key="history:local",active=active=="local",callback=function() self:history("local",true) end},
        {text="网站",key="history:website",active=active=="website",callback=function() self:history("website",true) end},
    },{padding_v=5})
end
function Screens:history(source,replace)
    if self.state and self.state.kind=="mine" then self:mine("history",source); return end
    if source=="website" then
        if not self.app.session.state then self:mine("history","website"); return end
        local state={kind="list",collection="website_history",title="阅读历史",tab="mine",source="web",server_page=0,offset=0}
        self:show(state,not replace); self:loadList(state)
    else self:show({kind="local_history",title="阅读历史",tab="mine",offset=0},not replace) end
end

function Screens:render_local_history(view,state,width,height)
    local reading=self.app:context().reading
    local records=reading.store:get("history/index",{}) or {}
    local items={}
    for _,record in pairs(records) do items[#items+1]=record end
    table.sort(items,function(a,b) return a.updated_at>b.updated_at end)
    local group=VGroup:new{align="left",self:historyChips(view,width,"local")}
    local body_height=height-group:getSize().h-K.px(34)
    local capacity=Board.cardCapacity(body_height)
    state.offset=math.min(state.offset,math.floor(math.max(0,#items-1)/capacity)*capacity)
    local function bookFor(record)
        return reading:book(record.book_ref) or {ref=record.book_ref,title=record.title}
    end
    local function meta(record)
        local book=bookFor(record)
        local progress=reading:progress(book.ref)
        local entry=progress and Reading.entryById(book,progress.entry_id)
        return joined({providerName(book) or "",entry and "读到 "..displayTitle(entry.title) or "",relativeTime(record.updated_at) or ""})
    end
    group[#group+1]=#items>0 and view:cardList(items,width,body_height,state.offset,
        function(record) self:detail(bookFor(record)) end,{book=bookFor,meta=meta})
        or view:emptyShelf("还没有阅读记录","开始阅读一本书，下次从这里继续。",width,body_height)
    group[#group+1]=view:pager(width,pageLabel(math.floor(state.offset/capacity)+1,math.ceil(#items/capacity)),
        state.offset>0 and function() state.offset=math.max(0,state.offset-capacity); self:refresh(state) end or nil,
        state.offset+capacity<#items and function() state.offset=state.offset+capacity; self:refresh(state) end or nil,true)
    return group
end

function Screens:downloads(book)
    if not book then self:mine("downloads"); return end
    self:show({kind="downloads",title=book.ref.kind=="web" and "已下载的章节" or "已下载的卷",caption=book.title,tab="mine",book=book,offset=0},true)
end
function Screens:render_downloads(view,state,width,height)
    local reading=self.app:context().reading
    local groups,items,total={}, {},0
    for _,pub in pairs(reading:index()) do
        if reading:exists(pub) and (not state.book or state.book.ref.key==pub.ref.key) then
            total=total+pub.bytes
            local key=state.book and pub.entry_id or pub.ref.key
            local item=groups[key]
            if not item then item={pub=pub,count=0,bytes=0,entries={}}; groups[key]=item; items[#items+1]=item end
            if not item.entries[pub.entry_id] then item.entries[pub.entry_id]=true; item.count=item.count+1 end
            item.bytes=item.bytes+pub.bytes
            if pub.downloaded_at>item.pub.downloaded_at then item.pub=pub end
        end
    end
    table.sort(items,function(a,b) return a.pub.title..a.pub.entry_title<b.pub.title..b.pub.entry_title end)
    local group=VGroup:new{align="left"}
    if state.kind=="mine" then
        group[#group+1]=K.text(#items.." 部 · "..sizeText(total),{width=width,size=13,color=K.MUTED})
        group[#group+1]=K.vspace(K.px(12))
    end
    local body_height=height-group:getSize().h-K.px(34)
    local capacity=state.kind=="mine" and Board.cardCapacity(body_height) or math.max(1,math.floor(body_height/K.px(50)))
    state.offset=math.min(state.offset,math.floor(math.max(0,#items-1)/capacity)*capacity)
    if state.kind=="mine" then
        local function bookFor(item) return reading:book(item.pub.ref) or {ref=item.pub.ref,title=item.pub.title} end
        group[#group+1]=#items>0 and view:cardList(items,width,body_height,state.offset,function(item) self:detail(bookFor(item)) end,
            {book=bookFor,meta=function(item)
                return joined({providerName(bookFor(item)) or "",item.count..(item.pub.ref.kind=="web" and " 章" or " 卷"),sizeText(item.bytes)})
            end})
            or view:emptyShelf("还没有下载的书","打开章节或文库卷后，会自动保存在这里。",width,body_height)
    else
        local body=VGroup:new{align="left"}
        for i=state.offset+1,math.min(#items,state.offset+capacity) do
            local item=items[i]
            local pub=item.pub
            body[#body+1]=view:listRow(displayTitle(pub.entry_title),width,function()
                self:choose(displayTitle(pub.entry_title),{
                    {text="离线打开",callback=function() reading:pin(pub); ReaderPort.open(pub,{user_initiated=true}) end},
                    {text="删除此章节或卷的下载",callback=function()
                        UIManager:show(require("ui/widget/confirmbox"):new{text="删除此章节或卷的下载文件？本机断点和标注会保留。",ok_text="删除",ok_callback=function()
                            local ok,e=reading:removeEntry(pub.ref,pub.entry_id)
                            if not ok then self:info(errorText(e)) end
                            self:refresh(state)
                        end})
                    end},
                })
            end,{key=pub.entry_title.." · "..sizeText(item.bytes),trailing=sizeText(item.bytes)})
        end
        if #items==0 then body[#body+1]=view:message("暂无下载，打开章节或卷时会保存到本机",width,body_height) end
        group[#group+1]=Top:new{dimen=Geom:new{w=width,h=body_height},body}
    end
    group[#group+1]=view:pager(width,pageLabel(math.floor(state.offset/capacity)+1,math.ceil(#items/capacity)),
        state.offset>0 and function() state.offset=math.max(0,state.offset-capacity); self:refresh(state) end or nil,
        state.offset+capacity<#items and function() state.offset=state.offset+capacity; self:refresh(state) end or nil,true)
    return group
end

function Screens:manageDownloads(book)
    local state={kind="manage_downloads",title="管理已下载",tab="mine",book=book,offset=0,
        reading=self.app:context().reading,selected={},expanded={}}
    if book then state.expanded[book.ref.key]=true end
    self:loadDownloadSelection(state)
    self:show(state,true)
end

function Screens:loadDownloadSelection(state)
    local by_book,groups={},{}
    for _,pub in pairs(state.reading:index()) do
        if state.reading:exists(pub) and (not state.book or pub.ref.key==state.book.ref.key) then
            local group=by_book[pub.ref.key]
            if not group then
                group={book=state.reading:book(pub.ref) or {ref=pub.ref,title=pub.title},entries={},by_id={},bytes=0}
                by_book[pub.ref.key]=group; groups[#groups+1]=group
            end
            local entry=group.by_id[pub.entry_id]
            if not entry then
                entry={id=pub.entry_id,title=pub.entry_title,bytes=0}
                group.by_id[pub.entry_id]=entry; group.entries[#group.entries+1]=entry
            end
            entry.bytes=entry.bytes+pub.bytes; group.bytes=group.bytes+pub.bytes
        end
    end
    table.sort(groups,function(a,b)
        if a.book.title==b.book.title then return a.book.ref.key<b.book.ref.key end
        return a.book.title<b.book.title
    end)
    local selected={}
    for _,group in ipairs(groups) do
        local key=group.book.ref.key
        local rank={}
        for i,entry in ipairs(group.book.entries or {}) do if entry.id then rank[entry.id]=i end end
        table.sort(group.entries,function(a,b)
            local ar,br=rank[a.id] or math.huge,rank[b.id] or math.huge
            if ar~=br then return ar<br end
            if a.title==b.title then return a.id<b.id end
            return a.title<b.title
        end)
        selected[key]={}
        for _,entry in ipairs(group.entries) do
            selected[key][entry.id]=state.selected[key] and state.selected[key][entry.id] or nil
        end
    end
    state.groups=groups; state.selected=selected
    self:updateDownloadSelection(state)
end

function Screens:updateDownloadSelection(state)
    local count,total=0,0
    for _,group in ipairs(state.groups) do
        group.selected_count=0
        for _,entry in ipairs(group.entries) do
            total=total+1
            if state.selected[group.book.ref.key][entry.id] then count=count+1; group.selected_count=group.selected_count+1 end
        end
    end
    state.selected_count=count; state.total_count=total
    self:refresh(state)
end

function Screens:deleteSelectedDownloads(state)
    if state.selected_count==0 then return end
    local selected=Util.copy(state.selected)
    UIManager:show(require("ui/widget/confirmbox"):new{
        text="删除选中的 "..state.selected_count.." 个章节或卷？\n本机阅读进度和标注会保留。",ok_text="删除",cancel_text="取消",
        ok_callback=function()
            if self.state~=state or self.app:context().reading~=state.reading then return end
            self.app.pool:cancelGroup("prefetch")
            local ok,e=state.reading:removeEntries(selected)
            self:loadDownloadSelection(state)
            if not ok then self:info(errorText(e)) end
        end})
end

function Screens:render_manage_downloads(view,state,width,height)
    local rows={}
    for _,group in ipairs(state.groups) do
        rows[#rows+1]={group=group}
        if state.expanded[group.book.ref.key] then
            for _,entry in ipairs(group.entries) do rows[#rows+1]={group=group,entry=entry} end
        end
    end
    local heading=K.text("共 "..state.total_count.." 个章节或卷",{size=14,color=K.MUTED,width=width})
    local group=VGroup:new{align="left",heading,K.vspace(K.px(8))}
    local row_height=K.px(56)+K.px(1)
    local capacity=math.max(1,math.floor((height-group:getSize().h-K.px(86))/row_height))
    state.offset=math.min(state.offset,math.floor(math.max(0,#rows-1)/capacity)*capacity)
    for i=state.offset+1,math.min(#rows,state.offset+capacity) do
        local row=rows[i]
        local book,entry=row.group.book,row.entry
        local key=book.ref.key
        local selected=state.selected[key]
        local item={title=entry and displayTitle(entry.title) or book.title,
            subtitle=entry and sizeText(entry.bytes)
                or #row.group.entries..(book.ref.kind=="web" and " 章" or " 卷").." · "..sizeText(row.group.bytes),
            key=entry and Identity.entry(book.ref,entry.id) or key,
            checked=entry and selected[entry.id]==true or not entry and
                (row.group.selected_count==#row.group.entries or row.group.selected_count>0 and "partial"),
            select=function()
                if entry then selected[entry.id]=not selected[entry.id] or nil
                else
                    local all=row.group.selected_count==#row.group.entries
                    for _,chapter in ipairs(row.group.entries) do selected[chapter.id]=not all or nil end
                end
                self:updateDownloadSelection(state)
            end}
        if not entry then
            item.expanded=state.expanded[key]
            item.expand=function() state.expanded[key]=not state.expanded[key]; self:refresh(state) end
        end
        local indent=entry and K.px(28) or 0
        group[#group+1]=HGroup:new{align="top",K.hspace(indent),view:downloadSelectionRow(item,width-indent)}
    end
    if #rows==0 then group[#group+1]=view:message("暂无已下载的章节或卷",width,K.px(100)) end
    group:resetLayout()
    group[#group+1]=K.vspace(math.max(0,height-group:getSize().h-K.px(86)))
    group[#group+1]=view:pager(width,(math.floor(state.offset/capacity)+1).." / "..math.max(1,math.ceil(#rows/capacity)),
        state.offset>0 and function() state.offset=math.max(0,state.offset-capacity); self:refresh(state) end or nil,
        state.offset+capacity<#rows and function() state.offset=state.offset+capacity; self:refresh(state) end or nil,true)
    group[#group+1]=K.vspace(K.px(6))
    group[#group+1]=view:primary("删除所选（"..state.selected_count.."）",width,
        function() self:deleteSelectedDownloads(state) end,{key="delete-downloads",enabled=state.selected_count>0})
    return group
end

function Screens:settings() self:show({kind="settings",title="设置",tab="mine"},true) end
function Screens:render_settings(view,state,width,_height)
    local preferences=self.app.preferences
    local function change(key,items)
        local choices={}
        for _,item in ipairs(items) do choices[#choices+1]={text=item.text,callback=function()
            preferences[key]=item.value
            if key=="preload" then self.app.pool:cancelGroup("prefetch") end
            self.app:savePreferences(); self:refresh(state)
        end} end
        self:choose("选择设置",choices)
    end
    local group=VGroup:new{align="left",view:groupLabel("账号",width)}
    local session=self.app.session.state
    group[#group+1]=view:settingRow("Novelia 账号",session and ((session.username or "已登录").."  ›") or "登录 Novelia  ›",width,function()
        if not session then self:login(); return end
        self:choose("Novelia 账号",{{text="退出登录",callback=function()
            local ok,e=self.app:logout()
            if not ok then self:info(errorText(e)); return end
            self.homes={}; self.shelves={}; self:mine(); self:settings()
        end}})
    end,{key="account"})
    group[#group+1]=K.rule(width)
    group[#group+1]=view:groupLabel("阅读",width)
    local sources={}
    for _,source in ipairs(preferences.language.translations) do sources[#sources+1]=source_names[source] end
    group[#group+1]=view:settingRow("阅读语言与译源",mode_names[preferences.language.mode].." · "..table.concat(sources,"、").."  ›",
        width,function() self:readingSettings() end)
    group[#group+1]=K.rule(width)
    group[#group+1]=view:settingRow("章节预加载",preferences.preload==0 and "关闭  ›" or "前后各 "..preferences.preload.." 章  ›",width,function()
        local items={}
        for n=0,3 do items[#items+1]={text=n==0 and "关闭预加载" or "前后各 "..n.." 章",value=n} end
        change("preload",items)
    end)
    group[#group+1]=K.rule(width)
    group[#group+1]=view:groupLabel("下载与缓存",width)
    group[#group+1]=view:settingRow("封面并发",preferences.cover_concurrency.."  ›",width,function()
        change("cover_concurrency",{{text="4",value=4},{text="8",value=8},{text="16",value=16}})
    end)
    group[#group+1]=K.rule(width); group[#group+1]=K.vspace(K.px(16))
    group[#group+1]=K.box("列表与详情缓存 12 小时，可手动刷新；本机断点不会同步到网站。",{width=width,size=13,color=K.MUTED,lines=2})
    return group
end

function Screens:readingSettings()
    self:show({kind="reading_settings",title="阅读设置",tab="mine",draft=Language.profile(self.app.preferences.language)},true)
end

function Screens:saveReadingSettings(state)
    if #state.draft.translations==0 then return end
    local previous=self.app.preferences.language
    self.app.preferences.language=Language.profile(state.draft)
    local ok,e=self.app:savePreferences()
    if not ok then self.app.preferences.language=previous; self:info(errorText(e)); return end
    self.app.pool:cancelGroup("prefetch")
    self:back()
end

function Screens:render_reading_settings(view,state,width,height)
    local draft=state.draft
    local group=VGroup:new{align="left",K.vspace(K.px(16)),K.text("阅读语言",{size=17,bold=true}),K.vspace(K.px(12))}
    local modes={}
    for _,mode in ipairs({"zh","zh-jp","jp-zh","jp"}) do
        modes[#modes+1]={text=mode_names[mode],key="mode:"..mode,active=draft.mode==mode,
            callback=function() draft.mode=mode; self:refresh(state) end}
    end
    group[#group+1]=view:chips(width,modes)
    group[#group+1]=K.box(mode_hints[draft.mode],{width=width,size=14,color=K.MUTED,lines=2,fixed=true})
    group[#group+1]=K.vspace(K.px(16))
    group[#group+1]=K.text("译源优先级",{size=17,bold=true})
    group[#group+1]=K.vspace(K.px(8))
    group[#group+1]=K.box("按勾选顺序编号，优先使用 1。\n再次点击取消，重新勾选会排到最后。",{width=width,size=14,color=K.MUTED,lines=2})
    group[#group+1]=K.vspace(K.px(12))
    for _,source in ipairs(Language.defaults.translations) do
        local rank
        for i,selected in ipairs(draft.translations) do if selected==source then rank=i; break end end
        group[#group+1]=view:settingRow(source_names[source],source=="baidu" and "仅网络小说" or "",width,function()
            if rank then table.remove(draft.translations,rank)
            else draft.translations[#draft.translations+1]=source end
            self:refresh(state)
        end,{key="source:"..source,selectable=true,rank=rank})
        group[#group+1]=K.rule(width)
    end
    group[#group+1]=K.vspace(K.px(8))
    local half=math.floor((width-K.px(12))/2)
    group[#group+1]=HGroup:new{align="center",
        view:secondary("清空重选",half,function() draft.translations={}; self:refresh(state) end),K.hspace(K.px(12)),
        view:secondary("恢复默认",width-half-K.px(12),function()
            draft.translations=Language.profile().translations; self:refresh(state)
        end),
    }
    group[#group+1]=K.vspace(K.px(8))
    group[#group+1]=K.box(#draft.translations==0 and "请至少勾选一个译源后保存。" or "缺少译文时按顺序尝试下一个已选译源。",
        {width=width,size=14,color=K.MUTED,lines=2,fixed=true})
    group:resetLayout()
    group[#group+1]=K.vspace(math.max(0,height-group:getSize().h-K.px(50)))
    group[#group+1]=HGroup:new{align="center",
        view:secondary("取消",half,function() self:back() end,{key="cancel"}),K.hspace(K.px(12)),
        view:primary("保存",width-half-K.px(12),function() self:saveReadingSettings(state) end,{key="save",enabled=#draft.translations>0}),
    }
    return group
end

function Screens:continueBook(book)
    local reading=self.app:context().reading
    local resume,e=reading:resolveResume(book,self.app.preferences.language)
    if not resume then self:info(errorText(e)); return end
    if resume.publication then reading:pin(resume.publication); ReaderPort.open(resume.publication,{resume=true,user_initiated=true}); return end
    self:read(book,resume.entry,{profile=resume.profile,resume=true})
end

function Screens:websitePosition(book)
    if not self.app.session.state then self:login(); return end
    self.app:request("getWebDetail",{book.ref},function(detail,e)
        if not detail then if readable(e) then self:info(errorText(e)) end; return end
        local entry=detail.website_chapter_id and require("novelia.services.reading").entryById(detail,detail.website_chapter_id)
        if not entry then self:info("网站没有可验证的章节位置，请从目录选择"); return end
        self:read(detail,entry,{start_at_beginning=true})
    end,{auth=true,priority=2,group="pages"})
end

function Screens:read(book,entry,opts)
    opts=opts or {}
    local reading=self.app:context().reading
    self.app.pool:cancelGroup("prefetch")
    local profile=opts.profile or self.app.preferences.language
    local ready=reading:ready(book,entry,profile)
    local busy,closed
    local function finish()
        if busy and not closed then closed=true; UIManager:close(busy) end
        if opts.on_complete then opts.on_complete() end
    end
    if not ready then
        busy=require("ui/widget/buttondialog"):new{title=book.ref.kind=="web" and "正在准备章节…" or "正在下载整卷…",
            buttons={{{text="取消",callback=function() self.app.pool:cancelGroup("reading"); finish() end}}}}
        UIManager:show(busy)
    end
    reading:obtain(book,entry,profile,function(pub,e)
        finish()
        if pub then
            if pub.integrity.complete==false then self:info("部分译文或插图不可用，已保留原文或明确占位。") end
            ReaderPort.open(pub,opts)
        elseif e and e.code=="NO_TRANSLATION" then
            self:choose("暂无中文译文",{{text="阅读日文",callback=function()
                local original={profile=Language.profile{mode="jp"},start_at_beginning=opts.start_at_beginning,
                    start_at_end=opts.start_at_end,resume=opts.resume}
                self:read(book,entry,original)
            end}})
        elseif readable(e) then self:info(errorText(e)) end
    end,opts)
end
return Screens
