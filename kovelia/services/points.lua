-- Points of the web novels on screen. Website lists do not carry them, a work's own record does: the
-- cards on screen (then the next screen of the same list) are looked up one by one behind everything
-- the user waits for, and remembered in one row of the page cache. The requests are anonymous, so they
-- do not count as visits on the site. Results are drawn together, not card by card.
local Points = {}
Points.__index = Points
Points.FRESH = 24 * 3600
Points.RETRY = 600
Points.KEEP = 500
Points.PAINT_DELAY = 1
-- The site may fetch a stale work from its source first; covers share the slots.
Points.TIMEOUT = 10
local KEY = "web_points"
-- This site has no points at all.
local WITHOUT = {pixiv = true}

-- opts: store (function -> the account's store), bus, schedule(delay, fn), unschedule(fn), clock, max_in_flight
function Points.new(opts)
    return setmetatable({store = opts.store, bus = opts.bus, timer = opts.schedule, unschedule = opts.unschedule,
        clock = opts.clock or os.time, max_in_flight = math.max(1, math.min(tonumber(opts.max_in_flight) or 2, 4)),
        _views = {}, _jobs = {}, _in_flight = 0, _failed = {}, stats = {requests = 0, writes = 0}}, Points)
end

function Points:_all()
    local store = self.store()
    if store ~= self._store then
        self._store, self._known, self._failed, self._dirty = store, nil, {}, false
    end
    if not self._known then
        local cache = store and store:getCache(KEY)
        self._known = cache and type(cache.value) == "table" and cache.value or {}
    end
    return self._known
end

-- The last known value, however old; nil when there is none.
function Points:get(ref)
    local known = self:_all()[ref.key]
    return known and known.p or nil
end

function Points:_wanted(ref)
    if ref.kind ~= "web" or WITHOUT[ref.provider_id] or self._jobs[ref.key] then return false end
    local now, known, failed = self.clock(), self:_all()[ref.key], self._failed[ref.key]
    if failed and now - failed >= 0 and now - failed < Points.RETRY then return false end
    return not known or now - known.t < 0 or now - known.t > Points.FRESH
end

-- view: {id, refs, shown = how many of them are on screen, alive = function, on_update = function}
function Points:show(view)
    self:_remove(view.id)
    self._views[#self._views + 1] = view
    -- What another list asked for may have arrived since the cards were built.
    view.on_update()
    self:_pump()
end

function Points:_remove(id)
    for i = #self._views, 1, -1 do if self._views[i].id == id then table.remove(self._views, i) end end
end

function Points:drop(id)
    self:_remove(id)
    local top = self:_top()
    if top then top.on_update() else self:_disarm() end
    self:_pump()
end

function Points:_top()
    for i = #self._views, 1, -1 do
        if self._views[i].alive() then return self._views[i] end
        table.remove(self._views, i)
    end
end

function Points:_onScreen(key)
    local view = self:_top()
    for i = 1, view and math.min(view.shown, #view.refs) or 0 do if view.refs[i].key == key then return true end end
    return false
end

function Points:_disarm()
    if self._timer then
        if self.unschedule then self.unschedule(self._timer) end
        self._timer = nil
    end
end

function Points:_paint()
    self:_disarm()
    self._changed = false
    local top = self:_top()
    if top then top.on_update() end
end

function Points:_pump()
    if self._paused then return end
    local view = self:_top()
    if view then
        for _, ref in ipairs(view.refs) do
            if self._in_flight >= self.max_in_flight or self._paused then break end
            if self:_wanted(ref) then self:_submit(ref) end
        end
        if self._changed then
            local waiting = false
            for i = 1, math.min(view.shown, #view.refs) do waiting = waiting or self._jobs[view.refs[i].key] ~= nil end
            if not waiting then self:_paint()
            elseif not self._timer and self.timer then
                local fn
                fn = function() if self._timer == fn then self._timer = nil; self:_paint() end end
                self._timer = fn
                self.timer(Points.PAINT_DELAY, fn)
            end
        end
    end
    if self._in_flight == 0 then self:_save() end
end

function Points:_save()
    if not self._dirty then return end
    local known, order = self:_all(), {}
    if not self._dirty then return end
    self._dirty = false
    for key in pairs(known) do order[#order + 1] = key end
    if #order > Points.KEEP then
        table.sort(order, function(a, b) return known[a].t > known[b].t end)
        for i = Points.KEEP + 1, #order do known[order[i]] = nil end
    end
    self.stats.writes = self.stats.writes + 1
    self._store:putCache(KEY, "points", nil, known, self.clock())
end

function Points:_submit(ref)
    local store, done = self._store, false
    self._jobs[ref.key], self._in_flight = true, self._in_flight + 1
    self.stats.requests = self.stats.requests + 1
    local function finish(value, err)
        if done then return end
        done = true
        self._jobs[ref.key], self._in_flight = nil, self._in_flight - 1
        if self.store() == store then
            local known = self:_all()
            if value then
                local old = known[ref.key]
                known[ref.key] = {p = value.points or false, t = self.clock()}
                self._dirty = true
                if value.points and (not old or old.p ~= value.points) and self:_onScreen(ref.key) then self._changed = true end
            elseif self.bus:isPaused() or self.bus:isNetworkDown() then self._paused = true
            else
                self._failed[ref.key] = self.clock()
                -- Asked to slow down: this list goes without.
                if err and err.code == "RATE_LIMITED" then for _, view in ipairs(self._views) do view.refs = {} end end
            end
        end
        self:_pump()
    end
    -- Collected at the foreground pace; the worker runs it in the cover lane, behind user requests.
    local job, e = self.bus:submit("points", {endpoint = "web_points", timeout = Points.TIMEOUT,
        params = {provider_id = ref.provider_id, novel_id = ref.novel_id}}, {foreground = true}, finish)
    if not job then finish(nil, e) end
end

function Points:pause()
    self._paused = true
    self:_disarm()
end
function Points:resume()
    self._paused = false
    self:_pump()
end

-- The page cache was cleared.
function Points:reset() self._known, self._failed, self._dirty = {}, {}, false end
function Points:inFlight() return self._in_flight end

return Points
