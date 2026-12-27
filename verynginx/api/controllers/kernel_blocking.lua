-- -*- coding: utf-8 -*-
-- @Date    : 2026-07-12
-- @Author  : VeryNginx v2
-- @Disc    : Kernel blocking controller (Design §11.5).
--             Exposes status, entries, candidates, and manual operations.

local _M = {}

local json = require "dkjson"
local helpers = require "api.helpers"

-- ---------------------------------------------------------------------------
-- GET /kernel-blocking/status
-- Returns comprehensive status including config, health, counters.
-- ---------------------------------------------------------------------------
local function handle_status()
    local config = require "core.config"
    local kb_cfg = config and config.kernel_ip_blocking
    if not kb_cfg then
        ngx.status = 500
        return json.encode({ ret = "failed", message = "kernel_ip_blocking not configured" })
    end

    local kb = require "core.kernel_blocking.init"
    local data = kb.status()
    return json.encode({ ret = "success", data = data })
end

-- ---------------------------------------------------------------------------
-- GET /kernel-blocking/entries?policy=scanner&cursor=0&page_size=50&ip=10.0.0
-- Paginated list of installed entries from state machine + executor.
-- ---------------------------------------------------------------------------
local function handle_entries()
    local cursor = tonumber(ngx.var.arg_cursor) or 0
    if cursor < 0 then cursor = 0 end
    local page_size = tonumber(ngx.var.arg_page_size) or 50
    page_size = math.max(math.min(page_size, 200), 1)
    local policy_filter = ngx.var.arg_policy
    local ip_filter = ngx.var.arg_ip

    local sm = require "core.kernel_blocking.state_machine"
    local page = sm.list(cursor, page_size, "installed", policy_filter, ip_filter)

    -- Enrich from one executor listing per set/family instead of one full
    -- contains scan per row.
    local executor_mod = require "core.kernel_blocking.executor"
    local exec = executor_mod.get_executor()
    local groups = {}
    for _, e in ipairs(page.entries) do
        if e.list then
            local family = e.family or "ipv4"
            local group_key = e.list .. ":" .. family
            groups[group_key] = groups[group_key] or {
                list = e.list,
                family = family,
                entries = {},
            }
            groups[group_key].entries[#groups[group_key].entries + 1] = e
        else
            e.in_kernel = false
        end
    end

    for _, group in pairs(groups) do
        local present = {}
        local cursor2 = 0
        local list_ok = true
        repeat
            local ok, actual_page = pcall(function()
                return exec.list(group.list, group.family, cursor2)
            end)
            if not ok or type(actual_page) ~= "table" then
                list_ok = false
                break
            end
            for _, actual in ipairs(actual_page.entries or {}) do
                if actual.ip then present[actual.ip] = true end
            end
            cursor2 = actual_page.next_cursor
        until not cursor2
        for _, e in ipairs(group.entries) do
            e.in_kernel = list_ok and present[e.ip] == true
        end
    end

    return json.encode({
        ret = "success",
        data = {
            entries = page.entries,
            next_cursor = page.next_cursor,
        }
    })
end

-- ---------------------------------------------------------------------------
-- GET /kernel-blocking/candidates?state=candidate&cursor=0&page_size=50&ip=10.0.0
-- Paginated list of candidates from state machine.
-- ---------------------------------------------------------------------------
local function handle_candidates()
    local cursor = tonumber(ngx.var.arg_cursor) or 0
    if cursor < 0 then cursor = 0 end
    local page_size = tonumber(ngx.var.arg_page_size) or 50
    page_size = math.max(math.min(page_size, 200), 1)
    local state_filter = ngx.var.arg_state
    local ip_filter = ngx.var.arg_ip
    local policy_filter = ngx.var.arg_policy

    local sm = require "core.kernel_blocking.state_machine"
    local page = sm.list(cursor, page_size, state_filter, policy_filter, ip_filter)

    return json.encode({
        ret = "success",
        data = {
            entries = page.entries,
            next_cursor = page.next_cursor,
        }
    })
end

-- ---------------------------------------------------------------------------
-- POST /kernel-blocking/promote { ip, policy, ttl? }
-- Manually promote an IP to a drop set.
-- ---------------------------------------------------------------------------
local function handle_promote()
    ngx.req.read_body()
    local body = ngx.req.get_body_data()
    if not body or body == "" then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "body required" })
    end
    local ok, req = pcall(json.decode, body)
    if not ok or type(req) ~= "table" then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "invalid JSON" })
    end
    local ip = req.ip
    local policy = req.policy or "scanner"
    -- tonumber(...) or 86400 always yields a number, so only the lower bound
    -- needs checking (0/negative would otherwise produce a permanent entry).
    local ttl = tonumber(req.ttl) or 86400
    ttl = math.floor(ttl)
    if ttl < 1 then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "invalid ttl: must be a positive number of seconds" })
    end
    if not ip or ip == "" then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "ip required" })
    end
    if type(ip) ~= "string" or not helpers.is_valid_ip(ip) then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "invalid IP format" })
    end

    local config = require "core.config"
    local kb_cfg = config and config.kernel_ip_blocking
    local max_ttl = (kb_cfg and kb_cfg.scanner and kb_cfg.scanner.max_ttl) or 86400
    ttl = math.min(ttl, max_ttl)

    local set_name = ({scanner = "scanner_drop", cc = "cc_drop", manual = "manual_drop"})[policy]
    if not set_name then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "invalid policy: " .. policy })
    end

    local family = (type(ip) == "string" and ip:find(":", 1, true)) and "ipv6" or "ipv4"

    -- Independent safety gates for manual promote (Design §16).
    local promotion = require "core.kernel_blocking.promotion"
    if promotion.is_reserved_address then
        local reserved, why = promotion.is_reserved_address(ip, family)
        if reserved then
            ngx.status = 400
            return json.encode({ ret = "failed", message = "reserved_address", reason = why })
        end
    end
    do
        local ir = require "core.ip_reputation"
        if ir.is_whitelisted and ir.is_whitelisted(ip) then
            ngx.status = 403
            return json.encode({ ret = "failed", message = "whitelisted" })
        end
    end
    if promotion.capacity_available then
        local cap_ok = promotion.capacity_available(set_name)
        if not cap_ok then
            ngx.status = 429
            return json.encode({ ret = "failed", message = "capacity_exceeded" })
        end
    end

    local executor_mod = require "core.kernel_blocking.executor"
    local exec = executor_mod.get_executor()
    local sm = require "core.kernel_blocking.state_machine"

    local call_ok, add_ok, add_err = pcall(function()
        return exec.add(set_name, family, ip, ttl)
    end)

    if not call_ok or not add_ok then
        ngx.status = 500
        return json.encode({
            ret = "failed",
            message = tostring(add_err or add_ok or "add_failed"),
        })
    end

    -- Desired-state / state-machine writes can fail (dict full, index-lock
    -- timeout) and roll themselves back per the §12.2 contract. If we ignore
    -- that, the kernel drop exists WITHOUT desired/SM records: the next
    -- reconcile treats it as drift and silently unbans the attacker. Compensate
    -- by removing the kernel entry and report the failure.
    local desired = require "core.kernel_blocking.desired_state"
    local d_ok = desired.set_desired(ip, family, set_name, { reason = "manual_promote" }, ttl, {
        source = "manual",
        policy = policy,
        reason = "manual_promote",
        reconciliation_mode = "manual",
    })

    local sm_ok = sm.upsert(ip, policy, "installed", {
        reason = "manual_promote",
    }, {
        list = set_name,
        family = family,
        installed_at = ngx.time(),
        expires_at = ngx.time() + ttl,
        source = "manual",
        reconciliation_mode = "manual",
    })

    if not d_ok or not sm_ok then
        pcall(function() exec.delete(set_name, family, ip) end)
        ngx.status = 500
        return json.encode({
            ret = "failed",
            message = "promote bookkeeping failed (desired="
                .. tostring(d_ok) .. " sm=" .. tostring(sm_ok) .. "); kernel entry rolled back",
        })
    end

    pcall(function()
        local audit = require "core.audit"
        audit.log("kernel_blocking.promote", policy .. " " .. ip .. " ttl=" .. tostring(ttl))
    end)
    pcall(function()
        local metrics = require "core.metrics"
        metrics.incr("verynginx_kernel_block_promotions_total", 1, {
            list = set_name, result = "manual",
        })
    end)

    return json.encode({
        ret = "success",
        data = { ip = ip, set = set_name, ttl = ttl, family = family }
    })
end

-- ---------------------------------------------------------------------------
-- POST /kernel-blocking/clear { ip }
-- Manually clear an IP from all drop sets.
-- ---------------------------------------------------------------------------
local function handle_clear()
    ngx.req.read_body()
    local body = ngx.req.get_body_data()
    if not body or body == "" then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "body required" })
    end
    local ok, req = pcall(json.decode, body)
    if not ok or type(req) ~= "table" then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "invalid JSON" })
    end
    local ip = req.ip
    if not ip or ip == "" then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "ip required" })
    end
    if type(ip) ~= "string" or not helpers.is_valid_ip(ip) then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "invalid ip format" })
    end

    local executor_mod = require "core.kernel_blocking.executor"
    local exec = executor_mod.get_executor()
    local sm = require "core.kernel_blocking.state_machine"
    local desired = require "core.kernel_blocking.desired_state"

    -- Try deleting from all 3 drop sets for both families
    local sets = { "scanner_drop", "cc_drop", "manual_drop" }
    local families = { "ipv4", "ipv6" }
    local removed = 0
    for _, set_name in ipairs(sets) do
        for _, family in ipairs(families) do
            local chk_ok, exists = pcall(function()
                return exec.contains(set_name, family, ip)
            end)
            if chk_ok and exists then
                local rm_ok, rm_result = pcall(function()
                    return exec.delete(set_name, family, ip)
                end)
                if rm_ok and rm_result == true then removed = removed + 1 end
            end
        end
    end

    desired.clear_for_ip(ip)

    -- Clear from all policies (scanner, cc, manual)
    for _, policy in ipairs({ "scanner", "cc", "manual" }) do
        sm.transition(ip, policy, "cleared", { cleared_at = ngx.time(), reason = "manual_clear" })
    end

    pcall(function()
        local audit = require "core.audit"
        audit.log("kernel_blocking.clear", ip)
    end)
    pcall(function()
        local metrics = require "core.metrics"
        metrics.incr("verynginx_kernel_block_operations_total", 1, {
            operation = "clear", result = "ok",
        })
    end)

    return json.encode({
        ret = "success",
        data = { ip = ip, removed = removed }
    })
end

-- ---------------------------------------------------------------------------
-- POST /kernel-blocking/pause { paused: true|false }
-- Toggle emergency pause without clearing state.
-- ---------------------------------------------------------------------------
local function handle_pause()
    ngx.req.read_body()
    local body = ngx.req.get_body_data()
    if not body or body == "" then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "body required" })
    end
    local ok, req = pcall(json.decode, body)
    if not ok or type(req) ~= "table" then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "invalid JSON" })
    end
    if type(req.paused) ~= "boolean" then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "paused boolean required" })
    end

    -- Load full config (via report), mutate emergency_pause, save
    -- Mutate under the config save lock (atomic_mutate): the previous
    -- report→edit→save dance re-read a snapshot BEFORE locking, so any
    -- concurrent POST /config / whitelist write between read and save was
    -- silently reverted wholesale (TOCTOU lost update).
    local config_mod = require "core.config"
    local m_ok, m_err = config_mod.atomic_mutate(function(c)
        c.kernel_ip_blocking = c.kernel_ip_blocking or {}
        c.kernel_ip_blocking.emergency_pause = req.paused
        return c
    end)
    if not m_ok then
        ngx.status = 500
        return json.encode({ ret = "failed", message = tostring(m_err) })
    end

    return json.encode({
        ret = "success",
        data = { paused = req.paused }
    })
end

-- ---------------------------------------------------------------------------
-- POST /kernel-blocking/flush-auto
-- Flush all auto-owned entries (scanner_drop + cc_drop).
-- ---------------------------------------------------------------------------
local function handle_flush_auto()
    local executor_mod = require "core.kernel_blocking.executor"
    local exec = executor_mod.get_executor()
    local desired = require "core.kernel_blocking.desired_state"
    local sm = require "core.kernel_blocking.state_machine"

    -- Record the intent to clear BEFORE touching the kernel. If the kernel
    -- flush below fails or the process dies in between, the desired/state
    -- stores already say "cleared", so the next reconcile's to_remove
    -- (kernel entries not present in desired) finishes the job. The brief
    -- window where desired is cleared but the kernel still blocks is a
    -- fail-safe over-block, not a fail-open. The OLD order (flush kernel
    -- first, clear desired second) let a crash in that window be undone by a
    -- reconcile that still saw the entries as desired and re-added them.
    desired.clear_auto()
    for _, policy in ipairs({ "scanner", "cc" }) do
        local cursor = 0
        repeat
            local page = sm.list(cursor, 500, "installed", policy)
            for _, e in ipairs(page.entries or {}) do
                sm.transition(e.ip, policy, "cleared", {
                    cleared_at = ngx.time(),
                    reason = "flush_auto",
                })
            end
            cursor = page.next_cursor or 0
        until not page.next_cursor or cursor == 0
    end

    local ok, flush_ok, flush_result, flush_err = pcall(function()
        return exec.flush_owned("auto")
    end)

    if not ok or not flush_ok then
        -- desired is already cleared, so reconcile will remove the kernel
        -- entries even though the explicit flush failed. Surface the failure
        -- honestly rather than pretending success.
        ngx.status = 500
        return json.encode({
            ret = "failed",
            message = "desired state cleared; kernel flush failed (reconcile will finish it): "
                .. tostring(flush_err or flush_result)
        })
    end

    return json.encode({
        ret = "success",
        data = { removed = (flush_result and flush_result.removed) or 0 }
    })
end

-- ---------------------------------------------------------------------------
-- POST /kernel-blocking/reconcile
-- Manually trigger a reconciliation round.
-- ---------------------------------------------------------------------------
local function handle_reconcile()
    local kb = require "core.kernel_blocking.init"
    local result = kb.reconcile(ngx.time())
    pcall(function()
        local audit = require "core.audit"
        audit.log("kernel_blocking.reconcile", "manual")
    end)
    return json.encode({ ret = "success", data = result })
end

-- ---------------------------------------------------------------------------
-- GET /kernel-blocking/bucket-history
-- Returns sampled token balance history for trend chart (Design §12.2).
-- ---------------------------------------------------------------------------
local function handle_bucket_history()
    local kb = require "core.kernel_blocking.init"
    local history = kb.get_bucket_history()
    return json.encode({ ret = "success", data = { samples = history } })
end

-- ---------------------------------------------------------------------------
-- GET /kernel-blocking/diff
-- Returns desired-vs-actual drift for diff visualization (Design §12.2).
-- ---------------------------------------------------------------------------
local function handle_diff()
    local kb = require "core.kernel_blocking.init"
    local diff, err = kb.get_diff()
    if not diff then
        ngx.status = 502
        return json.encode({ ret = "failed", message = tostring(err or "kernel list failed") })
    end
    return json.encode({ ret = "success", data = diff })
end

-- ---------------------------------------------------------------------------
-- Route registration
-- ---------------------------------------------------------------------------
function _M.register(api)
    api.register("GET", "/kernel-blocking/status", handle_status)
    api.register("GET", "/kernel-blocking/entries", handle_entries)
    api.register("GET", "/kernel-blocking/candidates", handle_candidates)
    api.register("POST", "/kernel-blocking/promote", handle_promote)
    api.register("POST", "/kernel-blocking/clear", handle_clear)
    api.register("POST", "/kernel-blocking/pause", handle_pause)
    api.register("POST", "/kernel-blocking/flush-auto", handle_flush_auto)
    api.register("POST", "/kernel-blocking/reconcile", handle_reconcile)
    api.register("GET", "/kernel-blocking/bucket-history", handle_bucket_history)
    api.register("GET", "/kernel-blocking/diff", handle_diff)
end

return _M
