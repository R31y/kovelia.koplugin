-- Grid images (ARCHITECTURE 9, UX_SPEC 3): wenku covers and rendered title pages, kept as BB8+ZSTD
-- blocks in GlobalDB (one 32 MiB least-recently-used budget) and in a memory LRU of compressed blocks
-- (PW 2 MiB, Scribe 6 MiB). Showing an image decompresses a fresh BB8 (about 0.1 ms) owned by the
-- widget. Page turns never write: use is recorded in memory and written in one batch right before
-- the next eviction.
-- Covers are fetched, decoded, scaled and compressed by the worker (`cover`, cover lane); only the
-- visible view's missing covers are requested, its first tier first. A view that is covered or gone
-- stops being served; suspend and loss of network pause the queue (the bus cancels the cover lane).
-- Follows ESJReader v2 services/covers.lua (e42622f); Novelia lists carry the cover URL, so there is
-- no cover-URL lookup, and 429 uses the bus's per-scope rate limit deadline.
local CoverCodec = require("kovelia.core.infra.cover_codec")
local Hash = require("kovelia.core.infra.hash")

local Covers = {}
Covers.__index = Covers
Covers.MAX_ATTEMPTS = 3
Covers.COVER = CoverCodec.VARIANT
Covers.TITLE = "title"

local PAUSE = {SUSPENDED = true, NETWORK_OFFLINE = true, CANCELLED = true}
local MAX_TIMER = 300
-- Wait before the next attempt at a cover that failed (seconds, by failures so far).
Covers.RETRY_DELAY = {5, 30}

local function monotonic()
    local ok, Telemetry = pcall(require, "kovelia.core.infra.telemetry")
    return ok and Telemetry.monotonicNow() or os.time()
end

-- opts: store (function -> GlobalDB store), bus, schedule(delay, fn), unschedule(fn), clock (wall,
-- for the stored use time), monotonic, memory_budget, disk_budget, max_in_flight, key_of (URL -> key;
-- default CoverCodec.key, which accepts public HTTPS URLs only)
function Covers.new(opts)
    return setmetatable({store = opts.store, bus = opts.bus, timer = opts.schedule, unschedule = opts.unschedule,
        clock = opts.clock or os.time, mono = opts.monotonic or monotonic, key_of = opts.key_of or CoverCodec.key,
        disk_budget = opts.disk_budget or 32 * 1024 * 1024, memory_budget = opts.memory_budget or 2 * 1024 * 1024,
        max_in_flight = math.max(1, math.min(tonumber(opts.max_in_flight) or 2, 8)),
        _known = {}, _mem = {}, _mem_bytes = 0, _mem_seq = 0, _touched = {}, _corrupt = {},
        _jobs = {}, _in_flight = 0, _failed = {}, _retry_at = {}, _views = {}, _target = nil,
        stats = {decodes = 0, disk_reads = 0, fetched = 0, decode_attempts = 0, decode_successes = 0}}, Covers)
end

function Covers:coverKey(url) return type(url) == "string" and self.key_of(url) or nil end

function Covers:_knownKeys(variant)
    if self._known[variant] then return self._known[variant] end
    local store = self.store()
    local known = store and store:listCoverKeys(variant)
    if known then self._known[variant] = known end
    return known
end

function Covers:has(key, variant)
    local known = key and self:_knownKeys(variant or Covers.COVER)
    return known ~= nil and known[key] == true
end

local function mem_id(key, variant) return variant .. "\0" .. key end

function Covers:_remember(key, variant, meta, bytes)
    local id = mem_id(key, variant)
    local old = self._mem[id]
    if old then self._mem_bytes = self._mem_bytes - old.size end
    self._mem_seq = self._mem_seq + 1
    self._mem[id] = {key = key, variant = variant, meta = meta, bytes = bytes, size = #bytes, seq = self._mem_seq}
    self._mem_bytes = self._mem_bytes + #bytes
    while self._mem_bytes > self.memory_budget do
        local oldest, seq
        for k, item in pairs(self._mem) do
            if k ~= id and (not seq or item.seq < seq) then oldest, seq = k, item.seq end
        end
        if not oldest then break end
        self._mem_bytes = self._mem_bytes - self._mem[oldest].size
        self._mem[oldest] = nil
    end
end

function Covers:_forget(key, variant)
    local id = mem_id(key, variant)
    local item = self._mem[id]
    if item then self._mem_bytes = self._mem_bytes - item.size; self._mem[id] = nil end
    if self._known[variant] then self._known[variant][key] = nil end
end

-- A fresh BB8 owned by the caller, or nil. Memory first; the disk is read once per block.
function Covers:image(key, variant)
    variant = variant or Covers.COVER
    if not self:has(key, variant) then return nil end
    local id = mem_id(key, variant)
    local item = self._mem[id]
    if item then
        self._mem_seq = self._mem_seq + 1
        item.seq = self._mem_seq
    else
        local store = self.store()
        if not store then return nil end
        local meta, me = store:getCoverBlob(key, variant)
        if me then return nil end
        self.stats.disk_reads = self.stats.disk_reads + 1
        if type(meta) ~= "table" or type(meta.bytes) ~= "string" then self:_forget(key, variant); return nil end
        local bytes = meta.bytes
        meta.bytes = nil
        self:_remember(key, variant, meta, bytes)
        item = self._mem[id]
    end
    self._touched[key] = variant
    local bb, de = CoverCodec.decode(item.meta, item.bytes)
    self.stats.decodes = self.stats.decodes + 1
    if not bb and de and de.corrupt then
        self:_forget(key, variant)
        self._corrupt[key] = variant
    end
    return bb
end

-- Stores a compressed block and keeps the disk within budget; `pinned` keys are never evicted.
function Covers:put(key, variant, encoded, pinned)
    local store = self.store()
    if not store then return nil end
    local ok, e = store:putCoverBlob({cover_key = key, variant = variant, w = encoded.w, h = encoded.h,
        bb_type = encoded.bb_type, stride = encoded.stride, decoded_bytes = encoded.decoded_bytes,
        last_used_at = self.clock()}, encoded.bytes)
    if not ok then return nil, e end
    local known = self:_knownKeys(variant)
    if known then known[key] = true end
    self:_remember(key, variant, {w = encoded.w, h = encoded.h, bb_type = encoded.bb_type, stride = encoded.stride,
        decoded_bytes = encoded.decoded_bytes}, encoded.bytes)
    self._corrupt[key] = nil
    for bad, v in pairs(self._corrupt) do
        if store:deleteCoverBlob(bad, v) then self._corrupt[bad] = nil end
    end
    if next(self._touched) and store:touchCoverBlobs(self._touched, self.clock()) then self._touched = {} end
    -- The visible view's first tier is never evicted, whoever stores a block (covers, title pages).
    local protect = self:_pinned()
    protect[key] = true
    for k in pairs(pinned or {}) do protect[k] = true end
    local evicted, removed = store:evictCoversToBudget(self.disk_budget, protect)
    if evicted then
        for k, v in pairs(removed or {}) do self:_forget(k, v) end
    end
    return true
end

-- A worker receipt: the staged block must match its size and digest; the file is removed regardless.
function Covers:commit(receipt, pinned)
    if type(receipt) ~= "table" or type(receipt.path) ~= "string" then return nil end
    local f = io.open(receipt.path, "rb")
    local bytes = f and f:read(math.max(0, tonumber(receipt.zstd_bytes) or 0) + 1)
    if f then f:close() end
    os.remove(receipt.path)
    if not bytes or #bytes ~= receipt.zstd_bytes or Hash.sha256(bytes) ~= receipt.sha256 then return nil end
    return self:put(receipt.cover_key, Covers.COVER, {w = receipt.w, h = receipt.h, bb_type = receipt.bb_type,
        stride = receipt.stride, decoded_bytes = receipt.decoded_bytes, bytes = bytes}, pinned)
end

-- Views -------------------------------------------------------------------------------------------
-- view: {id, books = {{id, cover_url}}, priorities = {[id] = tier}, on_update = function(ids),
-- alive = function() -> bool, depth = function() -> number (0: covered)}

local function alive(view) return view and (not view.alive or view.alive()) end
local function visible(view) return alive(view) and (not view.depth or view.depth() > 0) end

function Covers:schedule(view)
    if not self.bus or self._disabled then return end
    self._seq = (self._seq or 0) + 1
    view.seq = self._seq
    view.priorities = view.priorities or {}
    self._views[view.id] = view
    self._stopped = false
    self:_pump()
end

function Covers:drop(view_id)
    self._views[view_id] = nil
    if self._target and self._target.id == view_id then self._target = nil end
    -- A wait that belonged to the dropped view goes; what remains decides the next one.
    self:_disarm()
    self:_pump()
end

function Covers:_top()
    local best, best_depth
    for id, view in pairs(self._views) do
        if not alive(view) then
            self._views[id] = nil
        else
            local d = view.depth and view.depth() or 1
            if d > 0 and (not best or d > best_depth or (d == best_depth and view.seq > best.seq)) then best, best_depth = view, d end
        end
    end
    return best
end

function Covers:_repaint(view, only_key)
    if not (visible(view) and view.on_update) then return end
    local ids
    for _, book in ipairs(view.books or {}) do
        local key = self:coverKey(book.cover_url)
        if key and self:has(key) and (not only_key or key == only_key) then ids = ids or {}; ids[book.id] = true end
    end
    if ids then view.on_update(ids) end
end

-- One timer; an earlier deadline replaces a later one.
function Covers:_arm(delay, fn)
    local due = self.mono() + delay
    if self._timer_cb then
        if (self._timer_due or math.huge) <= due + 0.001 then return end
        self:_disarm()
    end
    self._timer_due = due
    local cb
    cb = function()
        if self._timer_cb ~= cb then return end
        self._timer_cb = nil
        if not self._stopped then fn() end
    end
    self._timer_cb = cb
    if self.timer then self.timer(delay, cb) end
end

function Covers:_disarm()
    local cb = self._timer_cb
    self._timer_cb, self._timer_due = nil, nil
    if cb and self.unschedule then pcall(self.unschedule, cb) end
end

function Covers:_pinned()
    local pinned, view = {}, self._target
    for _, book in ipairs(view and view.books or {}) do
        local key = (view.priorities[book.id] or 1) == 1 and self:coverKey(book.cover_url)
        if key then pinned[key] = true end
    end
    return pinned
end

function Covers:_pump()
    if self._stopped or self._disabled then return end
    local view = self:_top()
    if view ~= self._target then
        self._failed, self._retry_at = {}, {}
        self._target = view
        if view then self:_repaint(view) end
    end
    if self._paused then return end
    local now = self.mono()
    if not view then return self:_disarm() end
    local known = self:_knownKeys(Covers.COVER)
    if not known then return end
    local function wanted(book)
        local url = book.cover_url
        local key = self:coverKey(url)
        return key and not known[key] and not self._jobs[key] and (self._failed[key] or 0) < Covers.MAX_ATTEMPTS
            and (self._retry_at[key] or 0) <= now and key or nil
    end
    local tier, next_retry
    for _, book in ipairs(view.books or {}) do
        local key = self:coverKey(book.cover_url)
        if key and (self._jobs[key] or wanted(book)) then tier = math.min(tier or math.huge, view.priorities[book.id] or 1) end
        local at = key and not known[key] and (self._failed[key] or 0) < Covers.MAX_ATTEMPTS and self._retry_at[key]
        if at and at > now then next_retry = math.min(next_retry or math.huge, at) end
    end
    if not tier then
        if next_retry then return self:_arm(math.min(math.max(1, next_retry - now), MAX_TIMER), function() self:_pump() end) end
        return self:_disarm()
    end
    local left = (self._rate_until or 0) - self.mono()
    if left > 0 then return self:_arm(math.min(math.max(1, left), MAX_TIMER), function() self:_pump() end) end
    for _, book in ipairs(view.books or {}) do
        if self._in_flight >= self.max_in_flight or self._paused or self._target ~= view then break end
        local key = (view.priorities[book.id] or 1) == tier and wanted(book)
        if key then self:_submit(key, book.cover_url) end
    end
end

function Covers:_fail(key)
    local n = (self._failed[key] or 0) + 1
    self._failed[key] = n
    self._retry_at[key] = self.mono() + (Covers.RETRY_DELAY[n] or Covers.RETRY_DELAY[#Covers.RETRY_DELAY])
end

function Covers:_submit(key, url)
    self._jobs[key] = true
    self._in_flight = self._in_flight + 1
    local done = false
    local function finish(res, err)
        if done then return end
        done = true
        self._jobs[key] = nil
        self._in_flight = math.max(0, self._in_flight - 1)
        local receipt = res or err or {}
        self.stats.decode_attempts = self.stats.decode_attempts + (receipt.decode_attempts or 0)
        self.stats.decode_successes = self.stats.decode_successes + (receipt.decode_successes or 0)
        local committed
        if not res then
            local code = err and err.code
            if PAUSE[code] and (self.bus:isPaused() or self.bus:isNetworkDown()) then
                -- Suspended or offline: wait for resume(). A failed connection while online is a failure.
                self._paused = true
            elseif err and (err.status == 429 or code == "RATE_LIMITED") then
                self._rate_until = math.max(self._rate_until or 0, tonumber(err.retry_until) or (self.mono() + 60))
            else
                self:_fail(key)
            end
        elseif self:commit(res, self:_pinned()) then
            committed = true
            self.stats.fetched = self.stats.fetched + 1
        else
            self:_fail(key)
        end
        if committed then self:_repaint(self._target, key) end
        self:_pump()
    end
    -- Only covers of the page on screen are asked for: they are waited for, so their results are collected
    -- at the foreground pace. The worker still fetches them in the cover lane.
    local job, e = self.bus:submit("cover", {url = url, max_w = CoverCodec.MAX_W, max_h = CoverCodec.MAX_H}, {foreground = true}, finish)
    if not job then finish(nil, e) end
end

-- A host fullscreen window can close without going through Screens. An unchanged target
-- needs no stack walk or timer. Defer a newly exposed view until the host finishes painting.
function Covers:onPaint(id)
    local view = self._views[id]
    if not view or self._target == view or self._stopped or self._disabled or not alive(view) then return end
    self:_arm(0, function() self:_pump() end)
end

-- A view became visible again (a window above it closed).
function Covers:wake()
    self:_pump()
end

-- Suspend or offline: the bus cancels the cover lane; nothing is submitted until resume().
function Covers:pause()
    self._paused = true
    self:_disarm()
end

function Covers:resume()
    if self._stopped then return end
    self._paused = false
    self._rate_until = math.min(self._rate_until or 0, self.mono() + MAX_TIMER)
    self:_pump()
end

function Covers:setEnabled(on)
    self._disabled = not on
    if not on then self._views, self._target = {}, nil; self:_disarm() end
end

function Covers:clear(variant)
    local ok, e = self.store():clearCoverBlobs(variant)
    if not ok then return nil, e end
    for _, item in pairs(self._mem) do
        if not variant or variant == item.variant then self:_forget(item.key, item.variant) end
    end
    if variant then self._known[variant] = nil else self._known = {} end
    for _, map in ipairs({self._touched, self._corrupt}) do
        for key, v in pairs(map) do if not variant or v == variant then map[key] = nil end end
    end
    return true
end

function Covers:inFlight() return self._in_flight end

function Covers:stop()
    self._views, self._target, self._stopped = {}, nil, true
    self:_disarm()
end

return Covers
