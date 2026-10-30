local Shell=require("novelia.ui.shell")
local K=require("novelia.ui.kit")
local Button=require("ui/widget/button")
local Center=require("ui/widget/container/centercontainer")
local Frame=require("ui/widget/container/framecontainer")
local Geom=require("ui/geometry")
local HGroup=require("ui/widget/horizontalgroup")
local Left=require("ui/widget/container/leftcontainer")
local Right=require("ui/widget/container/rightcontainer")
local VGroup=require("ui/widget/verticalgroup")
local Top=require("ui/widget/container/topcontainer")
local Scrollable=require("ui/widget/container/scrollablecontainer")
local Board=Shell:extend{name="novelia_board",no_pager=true}

local function settleLayout(widget)
    for _,child in ipairs(widget) do if type(child)=="table" then settleLayout(child) end end
    if widget.resetLayout then widget:resetLayout() end
end

function Board:renderBody(width,height)
    if self.cropping_widget and self.scroll_state then
        self.scroll_state.scroll_offset=self.scroll_state.reset_scroll and Geom:new{x=0,y=0} or self.cropping_widget:getScrolledOffset()
        self.scroll_state.reset_scroll=nil
    end
    self.cropping_widget=nil; self.scroll_state=nil
    self.visible_books={}
    self.page_actions=nil
    local body=self.renderer(self,width-K.px(36),height-K.px(12))
    -- Renderers measure reserved regions before adding rows; invalidate cached offsets.
    settleLayout(body)
    return Frame:new{padding=0,padding_left=K.px(18),padding_top=K.px(6),margin=0,bordersize=0,body}
end

function Board:scrollContent(content,width,height,state)
    local scroll=Scrollable:new{dimen=Geom:new{w=width,h=height},show_parent=self,content}
    scroll:setScrolledOffset(state.scroll_offset)
    self.cropping_widget=scroll; self.scroll_state=state
    return scroll
end

function Board:action(text,width,callback,opts)
    opts=opts or {}
    local button=self:_button(text,width,opts.height or K.px(40),callback,
        {size=opts.size or 16,bold=opts.bold,enabled=opts.enabled,align=opts.align})
    button.action_key=opts.key or text
    self.layout[#self.layout+1]={button}
    return button
end

local function borderedAction(view,text,width,callback,opts,primary)
    opts=opts or {}
    local border=K.px(primary and 2 or 1)
    local button=Button:new{text=text,width=width,height=K.px(primary and 48 or 42)-2*border,
        radius=K.px(primary and 24 or 6),bordersize=border,margin=0,padding_h=K.px(6),padding_v=0,
        text_font_size=primary and 18 or 16,text_font_bold=primary,avoid_text_truncation=false,
        enabled=opts.enabled~=false,show_parent=view,callback=function()
            if not view.closed and opts.enabled~=false and callback then callback() end
        end}
    button.action_key=opts.key or text
    view.layout[#view.layout+1]={button}
    return button
end

function Board:primary(text,width,callback,opts) return borderedAction(self,text,width,callback,opts,true) end
function Board:secondary(text,width,callback,opts) return borderedAction(self,text,width,callback,opts,false) end

function Board:statsRow(cells,width)
    local border=K.px(1)
    local row=HGroup:new{align="center"}
    local available=width-math.max(0,#cells-1)*border
    local cell_width=math.floor(available/math.max(1,#cells))
    for i,cell in ipairs(cells) do
        if i>1 then row[#row+1]=K.rule(border,{h=K.px(34)}) end
        local w=i==#cells and available-cell_width*(#cells-1) or cell_width
        local value=cell[1]
        row[#row+1]=Center:new{dimen=Geom:new{w=w,h=K.px(58)-2*border},
            VGroup:new{align="center",K.text(value~=nil and value~="" and tostring(value) or "—",
                {size=18,bold=true,width=w-K.px(8)}),K.text(cell[2],{size=12,color=K.MUTED,width=w-K.px(8)})}}
    end
    return VGroup:new{align="left",K.rule(width),row,K.rule(width)}
end

local function cardHeight()
    return 2*math.ceil(K.face(16).size*1.35)+math.ceil(K.face(13).size*1.35)
        +math.ceil(K.face(12).size*1.35)+2*K.px(3)+2*K.px(10)+2*K.px(1)
end

Board.cardHeight=cardHeight

function Board.cardCapacity(height) return math.max(1,math.floor((height+K.px(8))/(cardHeight()+K.px(8)))) end

function Board:bookCard(book,width,callback,opts)
    opts=opts or {}
    local item=opts.item or book
    local border,pad_x,pad_y=K.px(1),K.px(14),K.px(10)
    local inner=width-2*(pad_x+border)
    local content=VGroup:new{align="left",K.box(book.title,{width=inner,size=16,bold=true,lines=2})}
    local subtitle
    if opts.subtitle then subtitle=opts.subtitle(item)
    elseif book.original_title~=book.title then subtitle=book.original_title end
    if subtitle and subtitle~="" then
        content[#content+1]=K.vspace(K.px(3))
        content[#content+1]=K.box(subtitle,{width=inner,size=13,color=K.MUTED,lines=1})
    end
    local meta=opts.meta and opts.meta(item)
    if meta and meta~="" then
        content[#content+1]=K.vspace(K.px(3))
        content[#content+1]=K.box(meta,{width=inner,size=12,color=K.MUTED,lines=1})
    end
    local tap=K.tap(Frame:new{padding=0,padding_left=pad_x,padding_right=pad_x,padding_top=pad_y,padding_bottom=pad_y,
        margin=0,bordersize=border,radius=K.px(8),color=K.SHADOW,background=K.WHITE,
        Center:new{dimen=Geom:new{w=inner,h=cardHeight()-2*(pad_y+border)},content}},
        function() if not self.closed then callback() end end,
        opts.hold and function() if not self.closed then opts.hold(item) end end or nil)
    tap.book=book; tap.action_key=book.ref.key
    self.layout[#self.layout+1]={tap}
    return tap
end

function Board:cardList(items,width,height,offset,select,opts)
    opts=opts or {}
    local group=VGroup:new{align="left"}
    for i=offset+1,math.min(#items,offset+Board.cardCapacity(height)) do
        local item=items[i]
        local book=opts.book and opts.book(item) or item
        if i>offset+1 then group[#group+1]=K.vspace(K.px(8)) end
        group[#group+1]=self:bookCard(book,width,function() select(item) end,
            {item=item,subtitle=opts.subtitle,meta=opts.meta,hold=opts.hold})
    end
    return Top:new{dimen=Geom:new{w=width,h=height},group}
end

function Board:rightAction(text,width,callback,key)
    local tap=K.tap(Right:new{dimen=Geom:new{w=width,h=K.px(40)},K.text(text,{size=14,width=width})},
        function() if not self.closed then callback() end end)
    tap.action_key=key or text
    self.layout[#self.layout+1]={tap}
    return tap
end

function Board:sectionHeader(text,width,action,label,key)
    local right=action and math.min(math.floor(width/2),K.px(90)) or 0
    local group=HGroup:new{align="center",Left:new{dimen=Geom:new{w=width-right,h=K.px(40)},
        K.text(text,{size=17,bold=true,width=width-right})}}
    if action then group[#group+1]=self:rightAction(label or "更多 ›",right,action,key) end
    return group
end

function Board:listRow(text,width,callback,opts)
    opts=opts or {}
    local height=K.px(50)-K.px(1)
    local trailing=opts.trailing and K.text(opts.trailing,{size=13,color=K.MUTED,width=math.floor(width/3)})
    local right=trailing and trailing:getSize().w+K.px(12) or 0
    local line=HGroup:new{align="center",Left:new{dimen=Geom:new{w=width-right,h=height},
        K.text(text,{size=16,bold=opts.bold,width=width-right,color=opts.enabled==false and K.MUTED or K.BLACK})}}
    if trailing then line[#line+1]=K.hspace(K.px(12)); line[#line+1]=trailing end
    local row=VGroup:new{align="left",line,K.rule(width)}
    if opts.enabled==false then return row end
    local tap=K.tap(row,function() if not self.closed and callback then callback() end end)
    tap.action_key=opts.key or text
    self.layout[#self.layout+1]={tap}
    return tap
end

function Board:groupLabel(text,width)
    return Left:new{dimen=Geom:new{w=width,h=K.px(50)},K.text(text,{size=13,bold=true,color=K.MUTED,width=width})}
end

function Board:searchbar(width,callback,opts)
    opts=opts or {}
    local height,border,padding=K.px(44),K.px(1),K.px(14)
    local button=K.tap(Frame:new{padding=0,padding_left=padding,padding_right=padding,margin=0,
        bordersize=border,radius=math.floor(height/2),color=K.SHADOW,
        Left:new{dimen=Geom:new{w=width-2*(border+padding),h=height-2*border},
            K.text("搜索网络小说、文库小说",{size=16,color=K.MUTED,width=width-2*(border+padding)})}},
        function() if not self.closed then callback() end end)
    button.action_key=opts.key or "search"
    self.layout[#self.layout+1]={button}
    return VGroup:new{align="left",button,K.vspace(K.px(12))}
end

function Board:searchHistoryRow(query,width,search,remove)
    local side,height=K.px(42),K.px(42)
    local keyword=K.tap(Left:new{dimen=Geom:new{w=width-side,h=height},
        K.text(query,{size=16,width=width-side-K.px(12)})},function() if not self.closed then search() end end)
    keyword.action_key="history:"..query
    local delete=self:_button("×",side,height,remove,{size=20})
    delete.action_key="delete-history:"..query
    self.layout[#self.layout+1]={keyword,delete}
    return VGroup:new{align="left",HGroup:new{align="center",keyword,delete},K.rule(width)}
end

-- A fixed checkbox column; selecting a book and expanding it are separate taps.
function Board:downloadSelectionRow(item,width)
    local side,height=K.px(44),K.px(56)
    local check=K.tap(Center:new{dimen=Geom:new{w=side,h=height},K.checkbox(item.checked)},
        function() if not self.closed then item.select() end end)
    check.action_key="select:"..item.key
    local lines=VGroup:new{align="left",K.text(item.title,{size=16,bold=item.expand~=nil,width=width-2*side}),
        K.text(item.subtitle,{size=12,color=K.MUTED,width=width-2*side})}
    local label=K.tap(HGroup:new{align="center",Left:new{dimen=Geom:new{w=width-2*side,h=height},lines},
        Center:new{dimen=Geom:new{w=side,h=height},K.text(item.expand and (item.expanded and "▴" or "▾") or "",{size=18})}},
        function() if not self.closed then (item.expand or item.select)() end end)
    label.action_key=(item.expand and "expand:" or "entry:")..item.key
    self.layout[#self.layout+1]={check,label}
    return VGroup:new{align="left",HGroup:new{align="center",check,label},K.rule(width)}
end

-- Left-aligned settings, with a compact value or numbered selection at the edge.
function Board:settingRow(label,value,width,callback,opts)
    opts=opts or {}
    local height=K.px(opts.height or 56)
    local line=HGroup:new{align="center"}
    local prefix=0
    if opts.selectable then
        local check=K.checkbox(opts.rank,24)
        prefix=check:getSize().w+K.px(14)
        line[#line+1]=check; line[#line+1]=K.hspace(K.px(14))
    end
    local right=K.text(value,{size=14,color=K.MUTED,width=width-prefix-K.px(140)})
    local left=K.text(label,{size=17,width=width-prefix-right:getSize().w-K.px(16)})
    line[#line+1]=left
    line[#line+1]=K.hspace(width-prefix-left:getSize().w-right:getSize().w)
    line[#line+1]=right
    local row=K.tap(Center:new{dimen=Geom:new{w=width,h=height},line},function()
        if not self.closed then callback() end
    end)
    row.action_key=opts.key or label
    row.rank=opts.rank
    self.layout[#self.layout+1]={row}
    return row
end

function Board:sectionTitle(text,width,action,label)
    local group=HGroup:new{align="center"}
    local right=action and K.px(62) or 0
    group[#group+1]=Center:new{dimen=Geom:new{w=width-right,h=K.px(30)},
        K.text(text,{size=17,bold=true,width=width-right})}
    if action then group[#group+1]=self:action(label or "更多 ›",right,action,{height=K.px(30),size=14}) end
    return group
end

function Board:message(text,width,height)
    return Center:new{dimen=Geom:new{w=width,h=math.max(K.px(32),height)},
        K.box(text,{width=width-K.px(16),size=15,color=K.MUTED,align="center",lines=5})}
end

function Board:shelfTabs(width,active,select)
    local group,focus=HGroup:new{align="top"},{}
    local items={{"favorites","收藏"},{"history","历史"},{"downloads","已下载"}}
    local cell=math.floor(width/#items)
    for i,item in ipairs(items) do
        local key=item[1]
        local w=i==#items and width-cell*(#items-1) or cell
        local button=self:_button(item[2],w,K.px(48),function() select(key) end,
            {size=19,bold=key==active})
        button.action_key="shelf:"..key
        button.active=key==active
        focus[#focus+1]=button
        group[#group+1]=VGroup:new{align="left",button,
            K.rule(w,{color=key==active and K.BLACK or K.RULE,h=K.px(2)})}
    end
    self.layout[#self.layout+1]=focus
    return VGroup:new{align="left",group,K.vspace(K.px(16))}
end

function Board:emptyShelf(title,text,width,height,action)
    local content=VGroup:new{align="center",
        K.box(title,{width=width-K.px(30),size=22,bold=true,align="center",lines=2}),
        K.vspace(K.px(16)),
        K.box(text,{width=math.min(width-K.px(32),K.px(350)),size=14,color=K.MUTED,align="center",lines=4})}
    if action then
        content[#content+1]=K.vspace(K.px(20))
        content[#content+1]=self:primary(action.text,math.min(width-K.px(32),K.px(350)),action.callback,action)
    end
    return Center:new{dimen=Geom:new{w=width,h=height},content}
end

function Board:gridCapacity(width,height,opts)
    opts=opts or {}
    local columns=opts.columns or math.max(1,math.floor(width/K.px(160)))
    local rows=opts.rows or math.max(1,math.floor(height/K.px(210)))
    return columns*rows,columns,math.floor(height/rows)
end

-- Covers are the main reading target; captions keep progress and offline status quiet.
function Board:bookGrid(items,width,height,offset,select,opts)
    opts=opts or {}
    local capacity,columns,row_height=self:gridCapacity(width,height,opts)
    local cell_width=math.floor(width/columns)
    local group=VGroup:new{align="left"}
    local row,focus=HGroup:new{align="top"},{}
    for i=offset+1,math.min(#items,offset+capacity) do
        local item=items[i]
        local book=opts.book and opts.book(item) or item
        self.visible_books[#self.visible_books+1]=book
        local title=K.box(book.title,{width=cell_width-K.px(18),size=opts.title_size or 15,
            bold=true,lines=opts.title_lines or 2,fixed=true,align="center"})
        local caption=opts.caption~=false and K.text(opts.caption and opts.caption(item)
            or (book.ref.kind=="web" and "网络小说" or "文库小说"),{width=cell_width-K.px(16),size=11,color=K.MUTED})
        local gap=K.px(opts.rows and 5 or 9)
        local text_height=title:getSize().h+gap+(caption and K.px(4)+caption:getSize().h or 0)
        local cover_h=math.min(K.px(opts.rows and 210 or 142),row_height-text_height-K.px(12),math.floor((cell_width-K.px(24))/0.69))
        local content=VGroup:new{align="center",
            K.cover{width=math.floor(cover_h*0.69),height=cover_h,title=book.title,
                path=self.cover_path and self.cover_path(book),small=opts.rows~=nil},K.vspace(gap),title}
        if caption then content[#content+1]=K.vspace(K.px(4)); content[#content+1]=caption end
        local tap=K.tap(Center:new{dimen=Geom:new{w=cell_width,h=row_height},content},
            function() if not self.closed then select(item) end end,
            opts.hold and function() if not self.closed then opts.hold(item) end end or nil)
        tap.book=book; tap.action_key=book.ref.key
        focus[#focus+1]=tap; row[#row+1]=tap
        if #focus==columns or i==math.min(#items,offset+capacity) then
            group[#group+1]=row; self.layout[#self.layout+1]=focus
            row,focus=HGroup:new{align="top"},{}
        end
    end
    return Top:new{dimen=Geom:new{w=width,h=height},group}
end

function Board:bookRow(book,width,height,callback,caption)
    self.visible_books[#self.visible_books+1]=book
    local cover_h=math.min(K.px(75),height-K.px(10))
    local cover_w=math.floor(cover_h*0.69)
    local content_width=width-cover_w-K.px(16)
    local line=HGroup:new{align="center",K.cover{width=cover_w,height=cover_h,title=book.title,small=true,
        path=self.cover_path and self.cover_path(book)},K.hspace(K.px(14)),
        VGroup:new{align="left",K.box(book.title,{width=content_width,size=17,bold=true,lines=2}),
            K.vspace(K.px(6)),K.text(caption or book.label or (book.ref.kind=="web" and book.ref.provider_id or "文库小说"),
                {width=content_width,size=12,color=K.MUTED})}}
    local child=Frame:new{width=width,height=height,padding=0,margin=0,bordersize=0,
        Center:new{dimen=Geom:new{w=width,h=height},line}}
    local tap=K.tap(child,callback)
    tap.book=book; tap.action_key=book.ref.key
    self.layout[#self.layout+1]={tap}
    return tap
end

function Board:pager(width,label,prev,next_page,primary)
    if primary then self.page_actions={prev=prev,next_page=next_page} end
    if not prev and not next_page and label=="1 / 1" then return K.vspace(K.px(32)) end
    local left=self:_button("‹ 上一页",K.px(88),K.px(32),prev,{size=13,enabled=prev~=nil})
    local right=self:_button("下一页 ›",K.px(88),K.px(32),next_page,{size=13,enabled=next_page~=nil})
    self.layout[#self.layout+1]={left,right}
    return HGroup:new{align="center",left,
        Center:new{dimen=Geom:new{w=width-2*K.px(88),h=K.px(32)},K.text(label,{size=12,color=K.MUTED})},right}
end

function Board:onNextPage()
    if self.cropping_widget then return self.cropping_widget:onScrollPageDown() end
    if not self.page_actions then return Shell.onNextPage(self) end
    if not self.closed and self.page_actions.next_page then self.page_actions.next_page() end
    return true
end

function Board:onPrevPage()
    if self.cropping_widget then return self.cropping_widget:onScrollPageUp() end
    if not self.page_actions then return Shell.onPrevPage(self) end
    if not self.closed and self.page_actions.prev then self.page_actions.prev() end
    return true
end

function Board:chips(width,items,opts)
    opts=opts or {}
    local group=VGroup:new{align="left"}
    local line,focus,used=HGroup:new{},{},0
    local gap=K.px(opts.gap or 10)
    local function flush()
        if #line==0 then return end
        group[#group+1]=line; group[#group+1]=K.vspace(gap)
        self.layout[#self.layout+1]=focus
        line,focus,used=HGroup:new{},{},0
    end
    for _,item in ipairs(items) do
        local chip=K.chip(item.text,item.active,function() if not self.closed then item.callback() end end,14,opts.padding_v)
        local w=chip:getSize().w
        if used>0 and used+gap+w>width then flush() end
        if used>0 then line[#line+1]=K.hspace(gap); used=used+gap end
        chip.action_key=item.key or item.text
        chip.active=item.active
        focus[#focus+1]=chip; line[#line+1]=chip
        used=used+w
    end
    flush()
    return group
end

function Board:filterRow(label,width,items)
    local label_width=K.px(54)
    local text=K.text(label,{size=14,color=K.MUTED,width=label_width})
    return HGroup:new{align="top",
        VGroup:new{align="left",K.vspace(K.px(7)),text},
        -- Reserve a fixed label column, including its trailing space.
        K.hspace(label_width-text:getSize().w),
        self:chips(width-label_width,items,{gap=8,padding_v=5})}
end
return Board
