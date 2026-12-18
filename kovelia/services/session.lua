-- Account session (ARCHITECTURE 5.2, 6.1). Holds the verified Novelia session, keeps the worker's
-- credentials in step with it, and renews the token once per 401.
--
-- The partition is the account key of the signed-in user, or "guest". Signing out returns to
-- "guest", so another person cannot read the previous account's cached pages offline. A session whose
-- renewal failed stays on its account partition, marked expired, until the user signs in again.
-- The session file (token and authentication cookies) lives outside SQLite, owner-only, and is
-- deleted on sign-out; the password is used for one request and never stored.
local Identity = require("kovelia.domain.identity")
local Errors = require("kovelia.core.domain.errors")
local PosixIpc = require("kovelia.core.worker.posix_ipc")

local Session = {}
Session.__index = Session

Session.GUEST = "guest"
Session.RENEW_MARGIN = 60

-- opts: secrets (core Store for the session file), source (DataSource), bus (WorkerBus), clock
function Session.new(opts)
    local self = setmetatable({secrets = opts.secrets, source = opts.source, bus = opts.bus,
        clock = opts.clock or os.time, generation = 1, listeners = {}, waiters = nil}, Session)
    local state = self.secrets:get("session")
    if type(state) == "table" and state.verified == true and Identity.validId(state.uid)
        and type(state.token) == "string" then
        self.state = state
    end
    self:_syncBus()
    return self
end

function Session:accountKey()
    return self.state and Identity.account(self.state.uid) or Session.GUEST
end

function Session:isSignedIn() return self.state ~= nil end
-- While a new sign-in is verified the worker already holds the new token but the partition is still
-- the old one; no request may run in that window.
function Session:isVerifying() return self.verifying == true end
-- Between sending a sign-in and its outcome (authenticating, then verifying): no request may start for
-- either account.
function Session:isTransitioning() return self.authenticating == true or self.verifying == true end
-- Whether the session file could be restricted to its owner (not possible on FAT storage).
function Session:fileProtected() return self.file_protected end
function Session:isExpired() return self.state ~= nil and self.state.expired == true end
function Session:username() return self.state and self.state.username end

-- fn(account_key, generation, reason) after every account change (sign-in, sign-out, another account;
-- reason nil) and after a sign-in that failed and left the previous account current (reason
-- "reverted": the account is the same, but work started before the attempt is void).
function Session:onChange(fn)
    self.listeners[#self.listeners + 1] = fn
end

function Session:_credentials()
    if not self.state then return {} end
    return {token = self.state.token, cookies = self.state.cookies or {}}
end

function Session:_syncBus()
    self.bus:ensureSession(self:accountKey(), self.generation, self:_credentials())
end

function Session:_persist(state)
    local ok, e = self.secrets:put("session", state)
    if not ok then return nil, e end
    local path = self.secrets:path("session")
    local protected = PosixIpc.restrictToOwner(path)
    PosixIpc.restrictToOwner(path .. ".bak")
    -- Kindle user storage is FAT and cannot express owner-only modes: sign-in proceeds there and the
    -- outcome is reported instead of failing.
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then lfs = require("lfs") end
    self.file_protected = protected == true and lfs.attributes(path, "permissions") == "rw-------"
    return true
end

-- Callbacks run one by one: one that fails does not keep the others (or the state change) from running.
local function each(list, ...)
    for _, fn in ipairs(list or {}) do
        local ok, e = pcall(fn, ...)
        if not ok then io.stderr:write("kovelia: session callback failed: ", tostring(e), "\n") end
    end
end

function Session:_changed()
    each(self.listeners, self:accountKey(), self.generation)
end

function Session:_reverted()
    each(self.listeners, self:accountKey(), self.generation, "reverted")
end

-- A new generation: renewals waiting under the previous one are settled now (their requests' answers
-- are dropped by the generation check), never left waiting.
function Session:_bump()
    self.generation = self.generation + 1
    self:_failWaiters(Errors.new("ACCOUNT_CHANGED", "账号已切换"))
end

function Session:_failWaiters(err)
    local waiters = self.waiters
    self.waiters = nil
    each(waiters, nil, err)
end

-- Every sign-in and sign-out is one transaction with its own number, taken before anything that can run
-- other code (settling renewal waiters, moving the worker, settling the worker's jobs): a callback run
-- there may sign out or sign in again, and the transaction it replaced stops at its next step (no
-- request, no flag, no state, nothing persisted).
local function changed_by_other() return Errors.new("ACCOUNT_CHANGED", "登录已被新的操作取代") end

-- done(true) or done(nil, err). The account becomes usable only after an authenticated read with
-- the new token succeeds.
-- The phase flag is set before every generation change: callbacks settled by it (renewal waiters) see
-- the sign-in in progress and start nothing.
function Session:login(username, password, done)
    self.auth_seq = (self.auth_seq or 0) + 1
    local op = self.auth_seq
    local function mine() return self.auth_seq == op end
    local replacing = self.authenticating or self.verifying
    self.authenticating = true
    self.verifying = false
    self:_bump()
    if not mine() then return done(nil, changed_by_other()) end
    -- A sign-in still in progress is abandoned: the worker goes back to the current account under a new
    -- generation, so cookies an authentication of the abandoned one installed are replaced and its late
    -- answer cannot install any.
    if replacing then
        self:_syncBus()
        if not mine() then return done(nil, changed_by_other()) end
    end
    local gen = self.generation
    self.source.session:login({username = username, password = password}, function(auth, err)
        if gen ~= self.generation or not mine() then return done(nil, changed_by_other()) end
        if not auth then
            -- Back to the current account's credentials (a cookie the attempt left is dropped).
            self:_bump()
            if not mine() then return done(nil, changed_by_other()) end
            self:_syncBus()
            if not mine() then return done(nil, changed_by_other()) end
            self.authenticating = false
            self:_reverted()
            return done(nil, err)
        end
        local candidate = {uid = auth.uid, username = username, token = auth.token, expires_at = auth.expires_at,
            cookies = auth.cookies or {}, verified = true}
        local previous = self.state
        self.verifying, self.authenticating = true, false
        self:_bump()
        if not mine() then return done(nil, changed_by_other()) end
        local verify_gen = self.generation
        self.bus:ensureSession(Identity.account(candidate.uid), verify_gen,
            {token = candidate.token, cookies = candidate.cookies})
        if not mine() then return done(nil, changed_by_other()) end
        self.source.favorites:folders({}, function(folders, ve)
            if verify_gen ~= self.generation or not mine() then return done(nil, changed_by_other()) end
            local ok, fe = folders ~= nil, ve
            if ok then ok, fe = self:_persist(candidate) end
            if not ok then
                -- Still verifying while the worker goes back: nothing starts under either account.
                self.state = previous
                self:_bump()
                if not mine() then return done(nil, changed_by_other()) end
                self:_syncBus()
                if not mine() then return done(nil, changed_by_other()) end
                self.verifying = false
                self:_reverted()
                return done(nil, fe)
            end
            self.verifying = false
            self.state = candidate
            self:_changed()
            done(true)
        end)
    end)
end

-- The sign-out is complete (file removed, worker moved, account changed) before any waiter runs: a
-- waiter that signs in again starts after it. Detach old waiters up front so a re-entrant login
-- triggered inside _syncBus() cannot wake them before _changed() switches the partition.
function Session:logout()
    self.auth_seq = (self.auth_seq or 0) + 1
    local op = self.auth_seq
    self.generation = self.generation + 1
    self.verifying, self.authenticating = false, false
    self.state = nil
    local old_waiters = self.waiters
    self.waiters = nil
    local ok, e = self.secrets:remove("session")
    self:_syncBus()
    -- Even if a re-entrant callback inside _syncBus() started a new login, the account partition
    -- must reflect the sign-out before notifying the detached waiters.
    if self.auth_seq == op or not self.state then
        self:_changed()
    end
    each(old_waiters, nil, Errors.new("AUTH_REQUIRED", "已退出账号"))
    if not ok then return nil, e end
    return true
end

-- Renews the token through the authentication cookie. Concurrent callers share one request; the
-- renewed token must belong to the same user.
function Session:refresh(done)
    if not self.state then return done(nil, Errors.new("AUTH_REQUIRED", "请先登录")) end
    if self:isTransitioning() then return done(nil, Errors.new("ACCOUNT_CHANGED", "正在登录，请稍候")) end
    if self.waiters then self.waiters[#self.waiters + 1] = done; return end
    self.waiters = {done}
    local gen, uid = self.generation, self.state.uid
    self.source.session:refresh({}, function(auth, err)
        if gen ~= self.generation or not self.state then return end
        local result
        if auth and auth.uid ~= uid then
            err = Errors.new("ACCOUNT_CHANGED", "续期返回了其他账号，已拒绝使用")
        elseif auth then
            local renewed = {}
            for k, v in pairs(self.state) do renewed[k] = v end
            renewed.token, renewed.expires_at, renewed.expired = auth.token, auth.expires_at, nil
            renewed.cookies = auth.cookies or renewed.cookies
            local ok, pe = self:_persist(renewed)
            if ok then
                self.state = renewed
                self.bus:updateCredentials(self:_credentials())
                result = true
            else
                err = pe
            end
        end
        if not result and err and (err.code == "AUTH_REQUIRED" or err.code == "FORBIDDEN"
            or err.code == "ACCOUNT_CHANGED" or err.code == "INVALID_RESPONSE") then
            self.state.expired = true
            self:_persist(self.state)
        end
        local waiters = self.waiters
        self.waiters = nil
        if result then each(waiters, true) else each(waiters, nil, err) end
    end)
end

-- Runs a credentialed request fn(cb) with renewal: before a token about to expire, and once after a
-- 401. A failed renewal reports AUTH_REQUIRED so callers keep their work for after the next sign-in.
function Session:call(fn, done)
    local gen = self.generation
    local function guarded(v, e)
        if gen ~= self.generation then return done(nil, Errors.new("ACCOUNT_CHANGED", "账号已切换")) end
        done(v, e)
    end
    if self:isTransitioning() then return done(nil, Errors.new("ACCOUNT_CHANGED", "正在登录，请稍候")) end
    if self.state and self.state.expired then
        return done(nil, Errors.new("AUTH_REQUIRED", "登录已过期，请重新登录"))
    end
    local function attempt(renewed)
        fn(function(v, e)
            if v == nil and e and e.code == "AUTH_REQUIRED" and self.state and not renewed and gen == self.generation then
                return self:refresh(function(ok, re)
                    if gen ~= self.generation or self:isTransitioning() then return guarded(nil, Errors.new("ACCOUNT_CHANGED", "账号已切换")) end
                    if not ok then return guarded(nil, Errors.new("AUTH_REQUIRED", re and re.message or "登录已过期，请重新登录")) end
                    attempt(true)
                end)
            end
            guarded(v, e)
        end)
    end
    if self.state and (self.state.expires_at or 0) <= self.clock() + Session.RENEW_MARGIN then
        return self:refresh(function(ok, re)
            if gen ~= self.generation or self:isTransitioning() then return guarded(nil, Errors.new("ACCOUNT_CHANGED", "账号已切换")) end
            if not ok then return guarded(nil, Errors.new("AUTH_REQUIRED", re and re.message or "登录已过期，请重新登录")) end
            attempt(true)
        end)
    end
    attempt(false)
end

return Session
