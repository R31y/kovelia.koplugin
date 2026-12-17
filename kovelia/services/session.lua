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

function Session:_changed()
    local key, gen = self:accountKey(), self.generation
    for _, fn in ipairs(self.listeners) do fn(key, gen) end
end

function Session:_reverted()
    local key, gen = self:accountKey(), self.generation
    for _, fn in ipairs(self.listeners) do fn(key, gen, "reverted") end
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
    for _, w in ipairs(waiters or {}) do w(nil, err) end
end

-- done(true) or done(nil, err). The account becomes usable only after an authenticated read with
-- the new token succeeds.
function Session:login(username, password, done)
    self:_bump()
    -- A sign-in still being verified is abandoned: the worker goes back to the current account first.
    if self.verifying then
        self.verifying = false
        self:_syncBus()
    end
    self.authenticating = true
    local gen = self.generation
    self.source.session:login({username = username, password = password}, function(auth, err)
        if gen ~= self.generation then return done(nil, Errors.new("ACCOUNT_CHANGED", "登录已被新的操作取代")) end
        self.authenticating = false
        if not auth then
            self:_reverted()
            return done(nil, err)
        end
        local candidate = {uid = auth.uid, username = username, token = auth.token, expires_at = auth.expires_at,
            cookies = auth.cookies or {}, verified = true}
        local previous = self.state
        self:_bump()
        local verify_gen = self.generation
        self.verifying = true
        self.bus:ensureSession(Identity.account(candidate.uid), verify_gen,
            {token = candidate.token, cookies = candidate.cookies})
        self.source.favorites:folders({}, function(folders, ve)
            if verify_gen ~= self.generation then return done(nil, Errors.new("ACCOUNT_CHANGED", "登录已被新的操作取代")) end
            self.verifying = false
            if not folders then
                self.state = previous
                self:_bump()
                self:_syncBus()
                self:_reverted()
                return done(nil, ve)
            end
            local ok, pe = self:_persist(candidate)
            if not ok then
                self.state = previous
                self:_bump()
                self:_syncBus()
                self:_reverted()
                return done(nil, pe)
            end
            self.state = candidate
            self:_changed()
            done(true)
        end)
    end)
end

function Session:logout()
    self.generation = self.generation + 1
    self.verifying, self.authenticating = false, false
    self.state = nil
    self:_failWaiters(Errors.new("AUTH_REQUIRED", "已退出账号"))
    local ok, e = self.secrets:remove("session")
    self:_syncBus()
    self:_changed()
    if not ok then return nil, e end
    return true
end

-- Renews the token through the authentication cookie. Concurrent callers share one request; the
-- renewed token must belong to the same user.
function Session:refresh(done)
    if not self.state then return done(nil, Errors.new("AUTH_REQUIRED", "请先登录")) end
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
        for _, w in ipairs(waiters) do
            if result then w(true) else w(nil, err) end
        end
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
                    if not ok then return guarded(nil, Errors.new("AUTH_REQUIRED", re and re.message or "登录已过期，请重新登录")) end
                    attempt(true)
                end)
            end
            guarded(v, e)
        end)
    end
    if self.state and (self.state.expires_at or 0) <= self.clock() + Session.RENEW_MARGIN then
        return self:refresh(function(ok, re)
            if not ok then return guarded(nil, Errors.new("AUTH_REQUIRED", re and re.message or "登录已过期，请重新登录")) end
            attempt(true)
        end)
    end
    attempt(false)
end

return Session
