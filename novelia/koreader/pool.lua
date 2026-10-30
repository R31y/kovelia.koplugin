-- Independent fork/pipe jobs. UI polling never waits for another source's result.
-- Children return data only; persistent indexes and sessions belong to the parent.
local Codec = require("novelia.infra.codec")
local Pool = {}; Pool.__index = Pool

local function terminate(job)
    local util,ffi=require("ffi/util"),require("ffi")
    if not util.isSubProcessDone(job.pid) then
        -- A cancel can arrive before the child establishes its process group.
        -- The unreaped child PID cannot be reused between these two signals.
        ffi.C.kill(-job.pid,9)
        ffi.C.kill(job.pid,9)
    end
end

function Pool.new(opts)
    opts = opts or {}
    return setmetatable({queue={},running={},sequence=0,limits={api=2,auth=1,cover=opts.covers or 8,download=1},
        schedule=opts.schedule or function(delay,fn) require("ui/uimanager"):scheduleIn(delay,fn) end,
        unschedule=opts.unschedule or function(fn) require("ui/uimanager"):unschedule(fn) end,
        clock=opts.clock or function() return require("socket").gettime() end,max_ipc=16*1024*1024},Pool)
end

function Pool:submit(task, done, opts)
    opts = opts or {}
    self.sequence = self.sequence + 1
    local job = {id=self.sequence,task=task,done=done,group=opts.group,kind=opts.kind or "api",
        priority=opts.priority or 10,timeout=opts.timeout or 40,cleanup=opts.cleanup,queued_at=self.clock()}
    self.queue[#self.queue+1] = job
    self:_pump()
    return job
end

function Pool:_start(job)
    local util, ffi = require("ffi/util"), require("ffi")
    local pid, fd = util.runInSubProcess(function(_, child_fd)
        local ok, value, err = pcall(job.task)
        if not ok then value=nil; err={code="WORKER_FAILED",message="后台任务失败，请重试",retryable=true} end
        local encoded, bytes = pcall(Codec.encode,{value=value,error=err})
        if not encoded or #bytes > self.max_ipc then
            bytes = Codec.encode{error={code="WORKER_LIMIT",message="后台任务返回的数据超限"}}
        end
        local offset, size = 0, #bytes
        local pointer = ffi.cast("const char*", bytes)
        while offset < size do
            local written = tonumber(ffi.C.write(child_fd,pointer+offset,math.min(65536,size-offset)))
            if written > 0 then offset=offset+written
            elseif written >= 0 or ffi.errno() ~= 4 then break end -- EINTR resumes this pipe write.
        end
        ffi.C.close(child_fd)
    end,true)
    if not pid then
        if job.done then job.done(nil,{code="WORKER_UNAVAILABLE",message="无法启动后台任务"}) end
        return
    end
    job.pid, job.fd, job.chunks, job.bytes, job.started_at = pid, fd, {}, 0, self.clock()
    job.task = nil
    self.running[job.id] = job
end

function Pool:_pump()
    local counts = {}
    for _, job in pairs(self.running) do counts[job.kind]=(counts[job.kind] or 0)+1 end
    table.sort(self.queue,function(a,b) return a.priority < b.priority or a.priority == b.priority and a.id < b.id end)
    local i = 1
    while i <= #self.queue do
        local job = self.queue[i]
        if (counts[job.kind] or 0) < (self.limits[job.kind] or 1) then
            table.remove(self.queue,i)
            counts[job.kind]=(counts[job.kind] or 0)+1
            self:_start(job)
        else i=i+1 end
    end
    if next(self.running) and not self.timer then
        self.timer = function() self.timer=nil; self:_poll() end
        self.schedule(0.04,self.timer)
    end
end

function Pool:_finish(job)
    local ffi = require("ffi")
    if job.fd then ffi.C.close(job.fd); job.fd=nil end
    self.running[job.id] = nil
    local value,err
    if job.cancelled then err=job.cancelled
    else
        local ok, packet = pcall(Codec.decode,table.concat(job.chunks))
        if ok and type(packet) == "table" then value,err=packet.value,packet.error
        else err={code="WORKER_FAILED",message="后台任务未返回完整数据",retryable=true} end
    end
    job.chunks = nil
    if job.cleanup and (job.cancelled or err) then pcall(job.cleanup) end
    if job.done then job.done(value,err) end
end

function Pool:_poll()
    local util, ffi = require("ffi/util"), require("ffi")
    local completed = {}
    for _, job in pairs(self.running) do
        if not job.cancelled and self.clock()-job.started_at > job.timeout then
            job.cancelled={code="TIMEOUT",message="后台任务超时，请重试",retryable=true}
            terminate(job)
        end
        local remaining = util.getNonBlockingReadSize(job.fd) or 0
        local budget = 262144
        while remaining > 0 and budget > 0 do
            local size = math.min(remaining,65536,budget)
            local buffer = ffi.new("char[?]",size)
            local n = tonumber(ffi.C.read(job.fd,buffer,size))
            if n <= 0 then break end
            budget=budget-n; job.bytes=job.bytes+n
            if not job.cancelled then
                if job.bytes > self.max_ipc then
                    job.cancelled={code="WORKER_LIMIT",message="后台数据超过容量限制"}
                    terminate(job)
                else job.chunks[#job.chunks+1]=ffi.string(buffer,n) end
            end
            remaining=util.getNonBlockingReadSize(job.fd) or 0
        end
        if util.isSubProcessDone(job.pid) and (util.getNonBlockingReadSize(job.fd) or 0) == 0 then
            completed[#completed+1]=job
        end
    end
    for _, job in ipairs(completed) do self:_finish(job) end
    self:_pump()
end

function Pool:cancel(job)
    if not job then return end
    for i = #self.queue, 1, -1 do
        if self.queue[i] == job then
            table.remove(self.queue,i)
            if job.cleanup then pcall(job.cleanup) end
            if job.done then job.done(nil,{code="CANCELLED",message="操作已取消"}) end
            return
        end
    end
    if self.running[job.id] and not job.cancelled then
        job.cancelled={code="CANCELLED",message="操作已取消"}
        terminate(job)
    end
end

function Pool:cancelGroup(group)
    local jobs = {}
    for _, job in ipairs(self.queue) do if group == nil or job.group == group then jobs[#jobs+1]=job end end
    for _, job in pairs(self.running) do if group == nil or job.group == group then jobs[#jobs+1]=job end end
    for _, job in ipairs(jobs) do self:cancel(job) end
end

function Pool:reprioritize(group, rank)
    for _, job in ipairs(self.queue) do if job.group == group then job.priority=rank(job) or job.priority end end
    self:_pump()
end

return Pool
