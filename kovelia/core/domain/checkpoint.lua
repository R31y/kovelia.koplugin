-- Local reading-position checkpoints (ARCHITECTURE 5.2). Page turns never write. A stall checkpoint
-- is due once the reader has stayed on a page for `stall` seconds, at least `min_gap` seconds after
-- the previous checkpoint of any kind, and at most `window_max` stall checkpoints fall in any `window`
-- seconds. Event checkpoints (chapter change, suspend, close) are written by the caller whenever the
-- position changed since the last one; they are counted apart and reset the gap.
local Checkpoint = {}
Checkpoint.__index = Checkpoint

Checkpoint.STALL, Checkpoint.MIN_GAP, Checkpoint.WINDOW, Checkpoint.WINDOW_MAX = 30, 120, 600, 5

function Checkpoint.new(opts)
    opts = opts or {}
    return setmetatable({stall = opts.stall or Checkpoint.STALL, min_gap = opts.min_gap or Checkpoint.MIN_GAP,
        window = opts.window or Checkpoint.WINDOW, window_max = opts.window_max or Checkpoint.WINDOW_MAX,
        last_move = nil, last_write = nil, stall_writes = {}, dirty = false,
        counts = {stall = 0, chapter = 0, suspend = 0, close = 0}}, Checkpoint)
end

function Checkpoint:_prune(now)
    local keep = {}
    for _, t in ipairs(self.stall_writes) do if now - t < self.window then keep[#keep + 1] = t end end
    self.stall_writes = keep
end

-- Earliest time a stall checkpoint may be written, or nil when nothing changed.
function Checkpoint:nextDue(now)
    if not self.dirty or not self.last_move then return nil end
    self:_prune(now)
    local due = self.last_move + self.stall
    if self.last_write then due = math.max(due, self.last_write + self.min_gap) end
    if #self.stall_writes >= self.window_max then due = math.max(due, self.stall_writes[1] + self.window) end
    return due
end

-- The position changed at `now`. Returns the time to check again (nextDue).
function Checkpoint:moved(now)
    self.last_move, self.dirty = now, true
    return self:nextDue(now)
end

function Checkpoint:stallDue(now)
    local due = self:nextDue(now)
    return due ~= nil and now >= due
end

function Checkpoint:isDirty() return self.dirty end

-- A checkpoint of `kind` (stall | chapter | suspend | close) was written at `now`.
function Checkpoint:written(now, kind)
    self.last_write, self.dirty = now, false
    if kind == "stall" then self.stall_writes[#self.stall_writes + 1] = now end
    self.counts[kind] = (self.counts[kind] or 0) + 1
end

return Checkpoint
