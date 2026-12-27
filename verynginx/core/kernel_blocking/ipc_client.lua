-- -*- coding: utf-8 -*-
-- @Date    : 2026-07-12
-- @Author  : VeryNginx v2
-- @Disc    : Kernel blocking IPC client (Protocol v1).
--
-- Connects to the privileged Firewall Helper over a Unix Domain Socket.
-- Uses persistent sequential connections (one in-flight request at a time
-- per connection). Handles framing via ipc_protocol.lua.
--
-- Connection lifecycle:
--   - Connect: 100ms timeout
--   - Read/write: 2s timeout
--   - Idle: 5s timeout then reconnect
--   - Max 100 requests or 30s lifetime per connection, then reconnect

local _M = {}

local proto = require "core.kernel_blocking.ipc_protocol"
local random = require "core.random"
local config = require "core.config"

-- Timeouts (in ms)
local CONNECT_TIMEOUT = 100
local READ_TIMEOUT    = 2000
local WRITE_TIMEOUT   = 2000
-- local IDLE_TIMEOUT = 5000  -- reserved for future idle-purpose logic

-- Connection lifecycle limits. MAX_CONN_LIFETIME MUST stay BELOW the Go
-- helper's connIdleTimeout (30s in helper/main.go): Go closes an idle
-- connection after 30s of inactivity, and this module reuses a cached cosocket
-- across requests. If Lua kept a socket up to 30s old, the first request after
-- an idle gap could hit a socket Go had already closed -> send_error (which
-- surfaced to the panel as helper_unavailable). Reconnecting at 20s guarantees
-- the socket is never older than Go's idle window, so a stale reuse cannot
-- happen; the transparent retry below still covers an unexpected peer restart.
local MAX_REQUESTS_PER_CONN = 100
local MAX_CONN_LIFETIME     = 20  -- seconds; MUST be < helper connIdleTimeout (30)

-- Cosocket keepalive pool. Without releasing the socket to the per-worker
-- pool after every request, lua-nginx-module finalizes (closes) the cosocket
-- when the timer/request context ends, so the module-level cached socket goes
-- dead between invocations. The next timer then fails with
-- "send failed: closed" and scope-bound write ops (ensure_base / reconcile /
-- add) intermittently fail. Releasing to the pool lets a later timer reuse the
-- same connection AND keeps the helper-side per-connection scope session
-- alive. Idle timeout MUST stay below the helper's connIdleTimeout (30s).
local KEEPALIVE_IDLE_MS  = 5000
local KEEPALIVE_POOL_SIZE = 1

-- Socket path (validated to be fixed)
local SOCK_TEMPLATE = "/run/verynginx/firewall-helper.sock"

local socket = nil          -- current connection
local socket_requests = 0   -- requests on current connection
local socket_born = nil     -- ngx.time() when current connection was made

-- Per-worker mutex for serializing socket access (Design §8.3.5).
-- Multiple coroutines (timers, API requests) must not interleave send/receive
-- on the same cosocket. Each worker has its own lock key.
local function request_mutex_key()
    local wid = (ngx and ngx.worker and ngx.worker.id) and ngx.worker.id() or 0
    return "kernel_ip_blocking:ipc_request_lock:" .. wid
end

-- Reconnect backoff state (Design §8.3.1).
-- Exponential backoff with jitter: initial 100ms, max 5s.
local backoff_interval = 0.1   -- current backoff in seconds
local BACKOFF_INITIAL = 0.1
local BACKOFF_MAX = 5.0
local BACKOFF_JITTER = 0.3  -- ±30% jitter
local last_connect_fail = 0   -- ngx.time() of last failed connect

local function get_socket_path()
    local cfg = config.kernel_ip_blocking
    local path = cfg and cfg.helper_socket
    if not path or path == "" then
        return SOCK_TEMPLATE
    end
    -- v1: fixed path, must match template exactly
    if path ~= SOCK_TEMPLATE then
        ngx.log(ngx.ERR, "ipc_client: v1 only supports fixed helper_socket path ",
            SOCK_TEMPLATE, ", got: ", path)
        return nil
    end
    return path
end

-- ---------------------------------------------------------------------------
-- Close current connection (if any).
-- ---------------------------------------------------------------------------
local function close_socket()
    local had_socket = socket ~= nil
    if socket then
        local ok_close, err_close = pcall(function() socket:close() end)
        if not ok_close then
            ngx.log(ngx.WARN, "kernel_blocking: socket:close failed: ", tostring(err_close))
        end
        socket = nil
    end
    socket_requests = 0
    socket_born = nil
    -- Design §8.3.4: only real disconnects invalidate scope binding.
    if had_socket then
        local ok_disc, err_disc = pcall(function()
            local sb = require "core.kernel_blocking.scope_binding"
            sb.on_ipc_disconnect()
        end)
        if not ok_disc then
            ngx.log(ngx.WARN, "kernel_blocking: on_ipc_disconnect failed: ", tostring(err_disc))
        end
    end
    -- Reset backoff on explicit close (not a failure).
    -- This is called only on successful disconnect or explicit shutdown.
    backoff_interval = BACKOFF_INITIAL
    last_connect_fail = 0
end

-- Close socket without resetting backoff state (used for reconnect).
local function close_socket_no_backoff()
    local had_socket = socket ~= nil
    if socket then
        local ok_close, err_close = pcall(function() socket:close() end)
        if not ok_close then
            ngx.log(ngx.WARN, "kernel_blocking: socket:close failed: ", tostring(err_close))
        end
        socket = nil
    end
    -- Design §8.3.4: only real disconnects invalidate scope binding.
    if had_socket then
        local ok_disc, err_disc = pcall(function()
            local sb = require "core.kernel_blocking.scope_binding"
            sb.on_ipc_disconnect()
        end)
        if not ok_disc then
            ngx.log(ngx.WARN, "kernel_blocking: on_ipc_disconnect failed: ", tostring(err_disc))
        end
    end
end

-- Release the current connection to the per-worker cosocket pool.
-- The helper-side connection (and its per-connection scope session) stays
-- alive, so scope binding is NOT invalidated. nginx owns the socket after
-- this; `socket` must not be touched again.
local function release_socket()
    local s = socket
    if not s then return end
    socket = nil
    socket_requests = 0
    socket_born = nil
    local call_ok, ka_ok, ka_err = pcall(function()
        return s:setkeepalive(KEEPALIVE_IDLE_MS, KEEPALIVE_POOL_SIZE)
    end)
    if not call_ok or not ka_ok then
        -- e.g. "connection in dubious state": do not leak a half-read socket.
        ngx.log(ngx.DEBUG, "ipc_client: setkeepalive failed, closing: ",
            tostring(ka_err))
        pcall(function() s:close() end)
    end
end

-- Acquire per-worker mutex for IPC request serialization.
-- Uses vn_locks shared dict with atomic add for TTL-based lock.
-- Token-based ownership prevents releasing stolen locks (AGENTS.md §12.2).
-- @return true if acquired, false if timeout (fail-closed)
local function acquire_request_lock()
    if not ngx.shared then return false end
    local locks = ngx.shared.vn_locks
    if not locks then return false end
    local deadline = ngx.time() + 5  -- 5s max wait
    local token = random.hex(8)      -- ownership token
    while ngx.time() < deadline do
        -- Acquire the lock with a TTL that exceeds the worst-case hold time,
        -- so a second coroutine in this worker can never steal the socket
        -- while the first is still using it. Worst-case hold = BACKOFF_MAX
        -- (5s, a backoff sleep happens inside the lock before reconnect) +
        -- WRITE_TIMEOUT (2s) + READ_TIMEOUT (2s) = 9s. A 15s TTL keeps the
        -- lock owned for the whole hold; the older 5s TTL expired mid-hold
        -- and let two coroutines interleave on one cosocket.
        local ok, err = locks:add(request_mutex_key(), token, 15)
        if ok then return token end
        if err ~= "exists" then
            ngx.log(ngx.ERR, "ipc_client: lock add error: ", tostring(err))
            return false
        end
        ngx.sleep(0.01)  -- yield 10ms
    end
    ngx.log(ngx.WARN, "ipc_client: request lock timeout, failing closed")
    return false  -- fail-closed: caller must handle
end

local function release_request_lock(token)
    if not ngx.shared then return end
    local locks = ngx.shared.vn_locks
    if not locks then return end
    if not token then return end
    -- Only release if we still own it (token matches)
    local current = locks:get(request_mutex_key())
    if current == token then
        locks:delete(request_mutex_key())
    end
end

-- ---------------------------------------------------------------------------
-- Open a fresh connection.
-- @return ok, error
-- ---------------------------------------------------------------------------
local function open_socket()
    close_socket_no_backoff()
    local path = get_socket_path()
    if not path then
        return false, "invalid_socket_path"
    end
    local sock = ngx.socket.tcp()
    if not sock then
        return false, "socket_create_failed"
    end
    socket = sock
    socket:settimeouts(CONNECT_TIMEOUT, WRITE_TIMEOUT, READ_TIMEOUT)
    local ok, cerr = socket:connect("unix:" .. path)
    if not ok then
        socket:close()
        socket = nil
        ngx.log(ngx.WARN, "ipc_client: connect failed: ", cerr)
        return false, "connect_failed"
    end
    socket_born = ngx.time()
    socket_requests = 0
    -- A connection fetched from the cosocket pool keeps the helper-side
    -- per-connection scope session; a brand-new connection does not. Invalidate
    -- the cached binding on a fresh connect so the executor re-runs ensure_base.
    local ok_rt, reused = pcall(function() return socket:getreusedtimes() or 0 end)
    if not ok_rt or reused == 0 then
        local ok_disc, err_disc = pcall(function()
            local sb = require "core.kernel_blocking.scope_binding"
            sb.on_ipc_disconnect()
        end)
        if not ok_disc then
            ngx.log(ngx.WARN, "kernel_blocking: on_ipc_disconnect failed: ",
                tostring(err_disc))
        end
    end
    return true, nil
end

-- ---------------------------------------------------------------------------
-- Ensure connection is alive, open new one if needed.
-- Design §8.3.1: exponential backoff with jitter on reconnect.
-- ---------------------------------------------------------------------------
local function ensure_connected()
    if socket then
        -- Check lifecycle limits
        socket_requests = socket_requests + 1
        if socket_requests > MAX_REQUESTS_PER_CONN then
            ngx.log(ngx.DEBUG, "ipc_client: reconnect after ",
                MAX_REQUESTS_PER_CONN, " requests")
            close_socket_no_backoff()
        elseif socket_born and (ngx.time() - socket_born) > MAX_CONN_LIFETIME then
            ngx.log(ngx.DEBUG, "ipc_client: reconnect after ",
                MAX_CONN_LIFETIME, "s lifetime")
            close_socket_no_backoff()
        end
    end
    if not socket then
        -- Enforce backoff before reconnect attempt.
        if last_connect_fail > 0 then
            local elapsed = ngx.time() - last_connect_fail
            if elapsed < backoff_interval then
                local sleep_time = backoff_interval - elapsed
                ngx.sleep(sleep_time)
            end
        end
        last_connect_fail = ngx.time()
        local ok, err = open_socket()
        if not ok then
            -- Increase backoff for next attempt (exponential with jitter).
            backoff_interval = math.min(backoff_interval * 2, BACKOFF_MAX)
            local jitter = 1.0 + (BACKOFF_JITTER * (math.random() * 2 - 1))
            backoff_interval = math.min(backoff_interval * jitter, BACKOFF_MAX)
            return false, err
        end
        -- Success: reset backoff.
        backoff_interval = BACKOFF_INITIAL
        last_connect_fail = 0
    end
    return true, nil
end

-- ---------------------------------------------------------------------------
-- Send a request and read the response.
-- @param operation string
-- @param source string
-- @param payload table
-- @return response_envelope table, error string|nil
-- ---------------------------------------------------------------------------
function _M.request(operation, source, payload)
    -- Serialize all IPC requests per worker to prevent socket interleaving.
    local lock_token = acquire_request_lock()
    if not lock_token then
        _M.record_error("lock_timeout", operation)
        return nil, "lock_timeout"
    end
    local ok_result, err_result
    local function do_request()
        local ok, err = ensure_connected()
        if not ok then
            _M.record_error(err, operation)
            return nil, err
        end

        local request_id = random.hex(16)
        local framed, encode_err = proto.encode_request(request_id, operation, source, payload)
        if not framed then
            close_socket_no_backoff()  -- invalid request framing = protocol error
            _M.record_error(encode_err, operation)
            return nil, encode_err or "encoding_error"
        end

        -- Send. ngx cosocket send() may report a partial write; sending only
        -- the first slice would desynchronise the length-prefixed stream and
        -- the next read would see garbage.
        local sent = 0
        while sent < #framed do
            local bytes, send_err, partial = socket:send(framed:sub(sent + 1))
            if bytes then
                sent = sent + bytes
            elseif partial and partial > 0 then
                sent = sent + partial
            else
                close_socket_no_backoff()
                _M.record_error("send_error", operation)
                ngx.log(ngx.WARN, "ipc_client: send failed after ", sent, "/",
                    #framed, " bytes: ", tostring(send_err))
                return nil, "send_error"
            end
        end

        -- Read response via event-driven receive (2-phase: length prefix then payload)
        socket:settimeout(READ_TIMEOUT)
        local len_data, recv_err = socket:receive(4)
        if not len_data then
            close_socket_no_backoff()
            if recv_err == "timeout" then
                _M.record_error("read_timeout", operation)
                return nil, "read_timeout"
            end
            _M.record_error(recv_err or "closed", operation)
            return nil, recv_err or "closed"
        end
        if #len_data ~= 4 then
            close_socket_no_backoff()
            _M.record_error("short_read", operation)
            return nil, "short_read"
        end
        local b1, b2, b3, b4 = len_data:byte(1, 4)
        local payload_len = (b1 * 16777216) + (b2 * 65536) + (b3 * 256) + b4
        if payload_len == 0 or payload_len > proto.max_frame_bytes() then
            close_socket_no_backoff()
            _M.record_error("frame_too_large", operation)
            return nil, "frame_too_large"
        end
        local body, recv_err2 = socket:receive(payload_len)
        if not body then
            close_socket_no_backoff()
            _M.record_error(recv_err2 or "closed", operation)
            return nil, recv_err2 or "closed"
        end
        if #body ~= payload_len then
            close_socket_no_backoff()
            _M.record_error("short_read", operation)
            return nil, "short_read"
        end
        local envelope, dec_err = proto.decode_response(body)
        if not envelope then
            close_socket_no_backoff()
            _M.record_error(dec_err or "decode_error", operation)
            return nil, dec_err or "decode_error"
        end
        if envelope.request_id ~= request_id then
            close_socket_no_backoff()
            return nil, "idempotency_conflict"
        end
        if envelope.ok then
            release_socket()
            return envelope, nil
        else
            local ecode = envelope.error
            if type(ecode) == "table" then
                ecode = ecode.code or ecode.message or "unknown_error"
            elseif type(ecode) ~= "string" or ecode == "" then
                ecode = "unknown_error"
            end
            release_socket()
            return nil, ecode
        end
    end
    -- Transparent one-time retry on a stale cached connection.
    -- The Go helper closes idle connections after connIdleTimeout (30s), but
    -- this module reuses a cached cosocket across requests. The first request
    -- after an idle gap therefore hits a half-closed socket: ngx.cosocket:send
    -- returns nil ("send_error"), or the response read returns "closed".
    -- Surfacing that as a failed health() makes the panel show
    -- helper_unavailable even though the helper is healthy and the very next
    -- request would succeed. Retry once on a fresh socket + fresh request_id;
    -- the id is regenerated per attempt so the helper's replay guard is fine.
    -- We do NOT retry protocol/validation errors (duplicate_request_id,
    -- frame_too_large, decode_error, ...) — those are not connection failures.
    -- Importantly, only retry operations that do NOT require a scope-bound
    -- session (health/probe/list). Write ops (add/delete/reconcile/...) go
    -- through the executor's ensure_drop_scope before dispatch, and a retry on
    -- a fresh connection there could race scope re-establishment; let those
    -- surface the error to the fail-safe caller instead.
    local try = 0
    local RETRYABLE = { send_error = true, closed = true, read_timeout = true }
    local SCOPE_FREE = { health = true, probe = true, list = true }
    local may_retry = SCOPE_FREE[operation] == true
    while true do
        try = try + 1
        -- pcall is the finally block: an exception inside do_request (a
        -- cosocket method raising, a bad payload, a bug) must not leak the
        -- per-worker request lock, which would stall every later IPC call in
        -- this worker for the lock TTL and then fail closed.
        local call_ok, r1, r2 = pcall(do_request)
        if call_ok then
            ok_result, err_result = r1, r2
        else
            close_socket_no_backoff()
            _M.record_error("request_exception", operation)
            ok_result, err_result = nil, "request_exception"
            ngx.log(ngx.ERR, "ipc_client: '", operation, "' raised: ", tostring(r1))
        end
        if ok_result or not may_retry or not RETRYABLE[err_result] or try >= 2 then break end
        -- A failed send/read already closed the socket via close_socket_no_backoff,
        -- which invalidated scope binding; ensure_connected() on the retry will
        -- reconnect and the executor re-establishes scope before drop writes.
        ngx.log(ngx.DEBUG, "ipc_client: retrying '", operation,
            "' after connection error '", tostring(err_result), "'")
    end
    release_request_lock(lock_token)
    return ok_result, err_result
end

-- ---------------------------------------------------------------------------
-- Close connection (called from exit hooks).
-- ---------------------------------------------------------------------------
function _M.close()
    close_socket()
end

-- ---------------------------------------------------------------------------
-- All-in-one: send a request, auto-fail-open on error, return
-- a normalized result for use by callers who can't tolerate errors.
-- Operations that fail return a result consistent with the executor
-- contract default (e.g., false for contains, {} for list).
-- ---------------------------------------------------------------------------
function _M.request_safe(operation, source, payload)
    local resp, err = _M.request(operation, source, payload)
    if not resp then
        ngx.log(ngx.WARN, "ipc_client: request '", operation, "' failed (fail-open): ",
            tostring(err))
        -- Return operation-appropriate defaults, but carry the real ipc error
        -- so callers (notably health) can distinguish a dead/unreachable
        -- helper from a live-but-degraded one instead of swallowing it.
        if operation == "contains" then
            return { ok = true, result = { contains = false }, error = err }
        elseif operation == "list" then
            return { ok = true, result = { entries = {}, next_cursor = nil }, error = err }
        elseif operation == "probe" then
            return { ok = true, result = { protocol_min = 1, protocol_max = 1 }, error = err }
        elseif operation == "health" then
            return { ok = true, result = { state = "degraded" }, error = err }
        else
            return { ok = true, result = {}, error = err }
        end
    end
    return resp
end

-- ---------------------------------------------------------------------------
-- IPC error statistics (for status API).
-- Tracks recent error codes with timestamps.
-- ---------------------------------------------------------------------------
local ipc_errors = {}  -- circular buffer of { code, time, op }
local IPC_ERROR_MAX = 50

function _M.record_error(code, op)
    ipc_errors[#ipc_errors + 1] = {
        code = code or "unknown",
        time = ngx.time(),
        op = op or "unknown",
    }
    if #ipc_errors > IPC_ERROR_MAX then
        table.remove(ipc_errors, 1)
    end
end

function _M.error_stats()
    local recent = {}
    for _, e in ipairs(ipc_errors) do
        recent[#recent + 1] = e
    end
    return recent
end

function _M.stats()
    return {
        socket_active = socket ~= nil,
        socket_requests = socket_requests,
        socket_age = socket_born and (ngx.time() - socket_born) or nil,
        backoff_interval = backoff_interval,
        recent_errors = _M.error_stats(),
    }
end

return _M
