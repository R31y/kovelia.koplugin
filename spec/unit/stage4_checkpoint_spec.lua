-- Stage 4: checkpoint policy (ARCHITECTURE 5.2) on the P3 timelines.
local Checkpoint = require("kovelia.core.domain.checkpoint")

-- Page turns every `step` seconds from `first` to `last`; returns stall checkpoint times.
local function run(step, first, last, opts)
    local c, writes, due = Checkpoint.new(opts), {}, nil
    local turns = {}
    for t = first, last, step do turns[#turns + 1] = t end
    local ti = 1
    for now = 0, 600 do
        if turns[ti] == now then due = c:moved(now); ti = ti + 1 end
        if due and now >= due then
            if c:stallDue(now) then c:written(now, "stall"); writes[#writes + 1] = now; due = nil
            else due = c:nextDue(now) end
        end
    end
    return writes, c
end

return function(t)
    t.test("Checkpoint: fast reading (a page every 10 s) writes no stall checkpoint", function()
        local writes, c = run(10, 10, 590)
        t.eq(#writes, 0); t.ok(c:isDirty())
    end)
    t.test("Checkpoint: slow reading (a page every 60 s) waits 30 s, keeps 120 s apart, at most 5 per 10 min", function()
        local writes = run(60, 60, 540)
        t.eq(table.concat(writes, ","), "90,210,330,450,570")
        local dense = run(150, 150, 450, {min_gap = 10})
        t.eq(table.concat(dense, ","), "180,330,480")
        local capped = run(40, 40, 600, {min_gap = 1, stall = 30})
        t.eq(#capped, 5)
    end)
    t.test("Checkpoint: an event checkpoint resets the gap and the dirty flag; counts are kept by kind", function()
        local c = Checkpoint.new()
        t.eq(c:nextDue(0), nil)
        t.eq(c:moved(10), 40)
        c:written(20, "chapter")
        t.ok(not c:isDirty()); t.eq(c:nextDue(30), nil)
        t.eq(c:moved(30), 140)
        t.ok(not c:stallDue(100)); t.ok(c:stallDue(140))
        c:written(140, "stall"); c:written(150, "suspend")
        t.eq(c.counts.chapter, 1); t.eq(c.counts.stall, 1); t.eq(c.counts.suspend, 1)
    end)
end
