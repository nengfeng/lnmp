-- -*- coding: utf-8 -*-
-- @Date    : 2026-07-12
-- @Author  : VeryNginx v2
-- @Disc    : Kernel blocking lifecycle facade: restore/persist/bootstrap,
--             process_candidates/reconcile wrappers, bounded dispatch
--             settle/requeue (Design §8.1/§10.1), metrics gauges.
--             Design §10.3 / §10.5 / §11.5.

local _M = {}

local json = require "dkjson"
local config = require "core.config"
local random = require "core.random"
local desired = require "core.kernel_blocking.desired_state"
local sm = require "core.kernel_blocking.state_machine"
local lifecycle = require "core.kernel_blocking.lifecycle"
local readiness = require "core.kernel_blocking.readiness"

local STATE_VERSION = 1
local LEASE_DICT = "vn_locks"
-- Design §10.3: tokenized TTL leases prevent slow-call overlap and dual
-- worker-generation execution after graceful reload.
local PERSIST_LEASE = "kb:lease:persist"
local RECONCILE_LEASE = "kb:lease:reconcile"
local DISPATCH_LEASE = "kb:lease:dispatch"
local BATCH_LEASE = "kb:lease:batch"

local DEFAULT_LEASE_TTL = {
    batch = 30,
    reconcile = 300,  -- 5min: large deployments may need >60s for full reconciliation
    dispatch = 30,
    persist = 30,
}

local function worker_id()
    if ngx.worker and ngx.worker.id then
        return ngx.worker.id() or 0
    end
    return 0
end

local function state_path()
    local root = config.resolve_path()
    if not root:match("/$") then root = root .. "/" end
    return root .. "configs/kernel-blocking-state.json"
end

local function acquire_lease(name, ttl)
    local s = ngx.shared[LEASE_DICT]
    if not s then return true, "no_shared" end
    ttl = ttl or 30
    local token = tostring(ngx.time()) .. ":" .. tostring(worker_id()) .. ":"
        .. random.hex(8)
    local meta = json.encode({
        token = token,
        worker_id = worker_id(),
        acquired_at = ngx.time(),
        ttl = ttl,
        name = name,
    })
    local ok = s:add(name, meta, ttl)
    if ok then return true, token end
    return false, "busy"
end

local function release_lease(name, token)
    local s = ngx.shared[LEASE_DICT]
    if not s or not token or token == "no_shared" then return end
    local raw = s:get(name)
    if not raw then return end
    local ok, meta = pcall(json.decode, raw)
    if ok and type(meta) == "table" and meta.token == token then
        s:delete(name)
    end
end

local function peek_lease(name)
    local s = ngx.shared[LEASE_DICT]
    if not s then
        return { held = false, reason = "no_shared" }
    end
    local raw = s:get(name)
    if not raw then
        return { held = false }
    end
    local ok, meta = pcall(json.decode, raw)
    if ok and type(meta) == "table" then
        return {
            held = true,
            worker_id = meta.worker_id,
            acquired_at = meta.acquired_at,
            ttl = meta.ttl,
            age = meta.acquired_at and (ngx.time() - meta.acquired_at) or nil,
        }
    end
    return { held = true, opaque = true }
end

function _M.lease_status()
    return {
        batch = peek_lease(BATCH_LEASE),
        reconcile = peek_lease(RECONCILE_LEASE),
        dispatch = peek_lease(DISPATCH_LEASE),
        persist = peek_lease(PERSIST_LEASE),
    }
end

function _M.restore()
    if worker_id() ~= 0 then return end
    lifecycle.ensure_initialized()
    local path = state_path()
    local f = io.open(path, "r")
    if not f then
        ngx.log(ngx.INFO, "kernel_blocking: no persist file at ", path)
        return
    end
    local data = f:read("*all")
    f:close()
    if not data or data == "" then return end
    local ok, payload = pcall(json.decode, data)
    if not ok or type(payload) ~= "table" then
        ngx.log(ngx.ERR, "kernel_blocking: persist decode failed")
        return
    end
    if payload.version and payload.version ~= STATE_VERSION then
        ngx.log(ngx.WARN, "kernel_blocking: unsupported state version ",
            tostring(payload.version))
        return
    end

    if type(payload.lifecycle) == "table" then
        lifecycle.import_state(payload.lifecycle)
    end

    local now = ngx.time()
    local restored = 0
    for _, e in ipairs(payload.entries or {}) do
        if type(e) == "table" and e.ip and e.list and e.family then
            if e.expires_at and e.expires_at <= now and e.source ~= "manual" then
                goto continue
            end
            local ttl = 0
            if e.expires_at and e.expires_at > now then
                ttl = e.expires_at - now
            end
            local mode = e.reconciliation_mode or (e.source == "manual" and "manual" or "ensure")
            desired.set_desired(e.ip, e.family, e.list, e.evidence or {}, ttl, {
                source = e.source or "automatic",
                policy = e.policy,
                reason = e.reason or "restore",
                reconciliation_mode = mode,
                promotion_count = e.promotion_count,
                ttl_tier = e.ttl_tier,
            })
            local policy = e.policy
            if not policy then
                if e.list == "scanner_drop" then policy = "scanner"
                elseif e.list == "cc_drop" then policy = "cc"
                else policy = "manual" end
            end
            sm.upsert(e.ip, policy, e.state or "installed", e.evidence or {}, {
                list = e.list,
                family = e.family,
                installed_at = e.installed_at,
                expires_at = e.expires_at,
                source = e.source or "automatic",
                reconciliation_mode = mode,
                promotion_count = e.promotion_count,
                ttl_tier = e.ttl_tier,
            })
            restored = restored + 1
            ::continue::
        end
    end
    ngx.log(ngx.INFO, "kernel_blocking: restored ", restored, " desired entries")
end

function _M.persist()
    if worker_id() ~= 0 then return false, "not_worker0" end
    local got, token = acquire_lease(PERSIST_LEASE, DEFAULT_LEASE_TTL.persist)
    if not got then return false, "lease_busy" end

    local ok, err = pcall(function()
        local entries = {}
        local cursor = 0
        repeat
            local page = desired.list_desired(cursor, 500)
            for _, e in ipairs(page.entries or {}) do
                entries[#entries + 1] = {
                    ip = e.ip,
                    family = e.family,
                    list = e.list,
                    expires_at = e.expires_at,
                    source = e.source,
                    policy = e.policy,
                    reason = e.reason,
                    evidence = e.evidence,
                    promotion_count = e.promotion_count,
                    ttl_tier = e.ttl_tier,
                    reconciliation_mode = e.reconciliation_mode or
                        (e.source == "manual" and "manual" or "ensure"),
                }
            end
            cursor = page.next_cursor
        until not cursor

        -- Also capture installed SM entries missing from desired (defensive), plus
        -- dispatch_pending entries whose desired row is written only AFTER a
        -- successful executor add. Without this, a crash between dispatch and
        -- the desired write would lose the intent (the drop would not be
        -- reinstalled after restart, and an already-applied kernel rule would
        -- become an untracked orphan).
        local states = { "installed", "dispatch_pending" }
        for _, st in ipairs(states) do
            cursor = 0
            repeat
                local page = sm.list(cursor, 500, st)
                for _, e in ipairs(page.entries or {}) do
                    if e.list and e.ip then
                        local family = e.family or "ipv4"
                        if not desired.get_desired(e.ip, family, e.list) then
                            entries[#entries + 1] = {
                                ip = e.ip,
                                family = family,
                                list = e.list,
                                expires_at = e.expires_at,
                                source = e.source,
                                policy = e.policy,
                                state = e.state,
                                promotion_count = e.promotion_count,
                                ttl_tier = e.ttl_tier,
                                reconciliation_mode = e.reconciliation_mode or
                                    (e.source == "manual" and "manual" or "ensure"),
                            }
                        end
                    end
                end
                cursor = page.next_cursor
            until not cursor
        end


        local payload = {
            version = STATE_VERSION,
            saved_at = ngx.time(),
            lifecycle = lifecycle.get_state(),
            entries = entries,
        }
        local path = state_path()
        local encoded, enc_err = json.encode(payload, { indent = true })
        if not encoded then
            error("encode failed: " .. tostring(enc_err))
        end
        local fs = require "core.fs"
        local rok, rerr = fs.write_atomic(path, encoded, 416)  -- 0640
        if not rok then
            error("atomic write failed: " .. tostring(rerr))
        end
    end)

    release_lease(PERSIST_LEASE, token)
    if not ok then
        ngx.log(ngx.ERR, "kernel_blocking.persist failed: ", err)
        return false, err
    end
    return true
end

function _M.bootstrap()
    if worker_id() ~= 0 then return { skipped = "not_worker0" } end
    local kb = config.kernel_ip_blocking
    if not kb or kb.enabled ~= true then
        return { skipped = "disabled" }
    end

    local executor = require "core.kernel_blocking.executor"
    local scope_binding = require "core.kernel_blocking.scope_binding"
    local exec = executor.get_executor()
    local result = {
        probe = nil, ensure_base = false, allow = false, health = nil,
        scope = scope_binding.status_view(),
    }

    local ok_p, probe = pcall(function() return exec.probe() end)
    result.probe = ok_p and probe or { error = tostring(probe) }

    local ok_h, health = pcall(function() return exec.health() end)
    result.health = ok_h and health or { state = "unreachable" }

    if not ok_h or not health or health.state ~= "ok" then
        scope_binding.invalidate("helper_unavailable")
        return result
    end

    -- Always re-bind scope on bootstrap (Design §8.3.4 / §10.3).
    local call_ok, ensure_ok, ensure_err = pcall(function()
        return exec.ensure_base(kb)
    end)
    if not call_ok then
        ensure_err = ensure_ok
        ensure_ok = false
    end
    result.ensure_base = ensure_ok and true or false
    if not result.ensure_base then
        ngx.log(ngx.WARN, "kernel_blocking bootstrap ensure_base failed: ", tostring(ensure_err))
        scope_binding.invalidate(tostring(ensure_err or "ensure_base_failed"))
        result.scope = scope_binding.status_view()
        return result
    end

    local wlg = require "core.kernel_blocking.whitelist_generation"
    local ok_a, aerr = pcall(function() return wlg.push_allow_snapshot() end)
    result.allow = ok_a
    if not ok_a then
        ngx.log(ngx.WARN, "kernel_blocking bootstrap allow snapshot failed: ", tostring(aerr))
    end
    result.scope = scope_binding.status_view()
    return result
end

function _M.process_candidates(now)
    local got, token = acquire_lease(BATCH_LEASE, DEFAULT_LEASE_TTL.batch)
    if not got then return { skipped = "lease_busy" } end

    local ok, err = pcall(function()
        local promotion = require "core.kernel_blocking.promotion"
        promotion.process_candidates(now or ngx.time())
        -- Dispatch flush is independently leased (Design §10.3).
        _M.flush_dispatch_queue(now)
    end)
    release_lease(BATCH_LEASE, token)
    if not ok then
        ngx.log(ngx.ERR, "kernel_blocking.process_candidates failed: ", err)
        return { error = tostring(err) }
    end
    return { ok = true }
end

-- ---------------------------------------------------------------------------
-- Bounded dispatch settle/requeue pass (Design §8.1, §10.1, §15.1).
--
-- The in-process path installs candidates inline in the promotion evaluator
-- (dispatch_pending -> executor add -> desired_state -> installed). A worker
-- crash or executor failure can leave entries stranded in
-- dispatch_pending/degraded; once evidence cools, the evaluator stops
-- re-touching them, so a dedicated pass is required to keep the dispatch
-- queue bounded (Design §8.1: "控制面 dispatch 队列必须有界").
--
-- This pass performs NO kernel writes: it moves stranded entries to where
-- the proven pipeline settles them.
--   * stale approval (expires_at already in the past) -> expired
--   * security-gate failure (disabled / reserved / whitelisted / family off)
--     -> rejected
--   * otherwise -> candidate, where the evaluator re-decides with fresh
--     evidence, the token bucket and the TTL ladder (Design §10.2)
-- While the helper is down or the protected scope is invalidated, entries
-- are legitimately in retry-wait (Design §10.1: dispatch_pending covers
-- queued / 重试等待 / in-flight); the sweep is skipped so no enforce tokens
-- are burned against a guaranteed failure.
-- ---------------------------------------------------------------------------
local DISPATCH_FLUSH_CAP = 64  -- per-flush mutation cap (Design §8.1/§10.2)

local function flush_dispatch_sweep(now)
    local depth = sm.count("dispatch_pending") + sm.count("degraded")
    local kb = config.kernel_ip_blocking
    if not kb or kb.enabled ~= true then
        return { ok = true, depth = depth, skipped = "disabled" }
    end

    -- Fail-open guard: helper unreachable or scope invalidated -> the stuck
    -- entries are retry-wait, not failures; bootstrap + reconcile heal them
    -- on recovery.
    local executor = require "core.kernel_blocking.executor"
    local exec = executor.get_executor()
    local ok_h, health = pcall(function() return exec.health() end)
    if not ok_h or not health or health.state ~= "ok" then
        return { ok = true, depth = depth, skipped = "helper_unavailable" }
    end
    local ok_sb, sb = pcall(require, "core.kernel_blocking.scope_binding")
    if ok_sb and sb and sb.drop_writes_allowed then
        local writes_ok, why = sb.drop_writes_allowed()
        if not writes_ok then
            return { ok = true, depth = depth, skipped = "scope_invalid",
                     reason = why }
        end
    end

    local promotion = require "core.kernel_blocking.promotion"
    local mutated, requeued, settled, cap_hit = 0, 0, 0, false
    -- Auto dispatch policies only: manual entries enter the state machine as
    -- "installed" (API path) and are never stranded in dispatch_pending/
    -- degraded; the evaluator pipeline owns scanner/cc retry semantics.
    for _, pol in ipairs({ "scanner", "cc" }) do
        for _, state in ipairs({ "dispatch_pending", "degraded" }) do
            sm.iterate_all(function(e)
                if mutated >= DISPATCH_FLUSH_CAP then
                    cap_hit = true
                    return
                end
                local ip, policy = e.ip, e.policy
                if not ip or not policy then return end
                local family = e.family or promotion.detect_family(ip)
                local ev = e.evidence or {}
                mutated = mutated + 1

                -- The approval outlived its own TTL: never install it; the
                -- reconciliation diff removes any kernel orphan (no desired
                -- row was written, or it already expired and was pruned).
                if e.expires_at and e.expires_at <= now then
                    ev.result = "dispatch_stale"
                    sm.upsert(ip, policy, "expired", ev, {
                        list = e.list,
                        family = family,
                    })
                    settled = settled + 1
                    return
                end

                local gate_ok, gate_reason = promotion.passes_security_gate(ip, family)
                if not gate_ok then
                    sm.upsert(ip, policy, "rejected", { reason = gate_reason }, {
                        list = e.list,
                        family = family,
                    })
                    settled = settled + 1
                    return
                end

                -- Hand back to the evaluator pipeline (Design §10.2): bounded
                -- retry of an approved-but-undelivered dispatch. If evidence
                -- cooled, the evaluator settles the entry instead of
                -- re-promoting it.
                ev.result = (state == "degraded") and "degraded_requeued"
                    or "dispatch_requeued"
                sm.upsert(ip, policy, "candidate", ev, {
                    list = e.list,
                    family = family,
                })
                requeued = requeued + 1
            end, pol, state)
        end
    end
    if cap_hit then
        ngx.log(ngx.WARN, "kernel_blocking.flush_dispatch_queue: per-flush cap ",
            DISPATCH_FLUSH_CAP, " reached; remaining stuck entries deferred to next cycle")
    end
    return {
        ok = true,
        depth = depth,
        requeued = requeued,
        settled = settled,
    }
end

function _M.flush_dispatch_queue(now)
    local got, token = acquire_lease(DISPATCH_LEASE, DEFAULT_LEASE_TTL.dispatch)
    if not got then return { skipped = "lease_busy" } end
    now = now or ngx.time()

    local ok, result = pcall(function()
        return flush_dispatch_sweep(now)
    end)
    release_lease(DISPATCH_LEASE, token)
    if not ok then
        ngx.log(ngx.ERR, "kernel_blocking.flush_dispatch_queue failed: ", result)
        return { error = tostring(result) }
    end
    return result
end

function _M.reconcile(now)
    local got, token = acquire_lease(RECONCILE_LEASE, DEFAULT_LEASE_TTL.reconcile)
    if not got then return { skipped = "lease_busy" } end
    local recon = require "core.kernel_blocking.reconciliation"
    local ok, result = pcall(function()
        return recon.reconcile(now or ngx.time())
    end)
    release_lease(RECONCILE_LEASE, token)
    if not ok then
        ngx.log(ngx.ERR, "kernel_blocking.reconcile failed: ", result)
        return { error = tostring(result) }
    end
    -- Cache compact last-reconcile summary for dashboard.
    local ok_cache, err_cache = pcall(function()
        local s = ngx.shared[LEASE_DICT]
        if s and type(result) == "table" then
            s:set("kb:last_reconcile", json.encode({
                at = ngx.time(),
                dry_run = result.dry_run,
                to_add = #(result.to_add or {}),
                to_update = #(result.to_update or {}),
                to_remove = #(result.to_remove or {}),
                applied_add = result.applied_add or 0,
                applied_remove = result.applied_remove or 0,
                failed = result.failed or 0,
                skipped_preserve = result.skipped_preserve or 0,
                health = result.health,
                skipped = result.skipped,
            }), 86400)
        end
    end)
    if not ok_cache then
        ngx.log(ngx.WARN, "kernel_blocking: last_reconcile cache failed: ", tostring(err_cache))
    end
    local ok_metrics, err_metrics = pcall(_M.update_metrics, result)
    if not ok_metrics then
        ngx.log(ngx.WARN, "kernel_blocking: update_metrics failed: ", tostring(err_metrics))
    end
    return result
end

function _M.status(_)
    -- Sample bucket history for trend chart (throttled internally).
    _M.sample_bucket_history()
    local token_bucket = require "core.kernel_blocking.token_bucket"
    local enforce_status = token_bucket.enforce_status()
    local observe_status = token_bucket.observe_status()
    local kb = config.kernel_ip_blocking or {}
    local executor = require "core.kernel_blocking.executor"
    local exec = executor.get_executor()
    local health_ok, health = pcall(function() return exec.health() end)
    if not health_ok then
        health = { state = "unreachable", error = tostring(health) }
    end

    local sm_summary = sm.summarize()
    local by_state = sm_summary.by_state
    local installed_by_policy = sm_summary.by_state_policy.installed or {}
    local installed = by_state.installed or 0
    local active_auto = sm_summary.active_auto_installed or 0

    local matrix = readiness.compute({
        health = health,
        active_auto_entries = active_auto,
        lifecycle = lifecycle.get_state(),
    })

    local wlg = require "core.kernel_blocking.whitelist_generation"
    local epoch, seq = wlg.get_generation()

    local last_reconcile = nil
    local locks = ngx.shared.vn_locks
    if locks then
        local raw = locks:get("kb:last_reconcile")
        if raw then
            local ok, t = pcall(json.decode, raw)
            if ok and type(t) == "table" then last_reconcile = t end
        end
    end

    -- Enrich configured with scope fields for dashboard.
    matrix.configured.protected_addresses = kb.protected_addresses or {}
    matrix.configured.protected_ports = kb.protected_ports or {}
    matrix.configured.helper_socket = kb.helper_socket
    matrix.configured.batch_interval = kb.batch_interval
    matrix.configured.reconcile_interval = kb.reconcile_interval
    matrix.configured.promotion_rate_limit = kb.promotion_rate_limit

    -- Address the panel/API was addressed to (the local interface the
    -- connection came in on — typically the machine's public IP when the
    -- panel is reached from outside). Wildcards are reported as "".
    -- ngx.var is disabled in timer context (update_metrics calls status() from
    -- the reconcile timer); indexing it there raises "API disabled in the
    -- current context" and would lose every kernel_block metrics gauge. Guard
    -- with pcall and report empty host fields when there is no request.
    local host_ip, host_port = "", 0
    local ok_var, server_addr, server_port = pcall(function()
        return ngx.var.server_addr, ngx.var.server_port
    end)
    if ok_var then
        host_ip = server_addr or ""
        if host_ip == "0.0.0.0" or host_ip == "::" or host_ip == "*" then
            host_ip = ""
        end
        host_port = tonumber(server_port) or 0
    end
    return {
        host_ip = host_ip,
        host_port = host_port,
        configured = matrix.configured,
        effective = matrix.effective,
        health = health,
        helper_instance_id = health and (health.instance_id or health.helper_instance_id) or nil,
        migration = matrix.migration,
        cc_rules = matrix.cc_rules,
        lifecycle = matrix.lifecycle,
        whitelist_generation = {
            control_plane = { epoch = epoch, sequence = seq },
            helper_installed = health and health.allow_generation or nil,
        },
        promotion_bucket = {
            enforce = {
                tokens_available = enforce_status.tokens or 0,
                tokens_microunits = enforce_status.tokens_microunits or 0,
                limit = enforce_status.limit or 0,
                interval = enforce_status.interval or 0,
                burst = enforce_status.burst or 0,
                last_refill_ms = enforce_status.last_refill_ms or 0,
            },
            observe = {
                tokens_available = observe_status.tokens or 0,
                tokens_microunits = observe_status.tokens_microunits or 0,
                limit = observe_status.limit or 0,
                interval = observe_status.interval or 0,
                burst = observe_status.burst or 0,
                last_refill_ms = observe_status.last_refill_ms or 0,
            },
            rate_limited_recent = by_state.rate_limited or 0,
        },
        counters = {
            candidates = math.max(sm_summary.total - installed, 0),
            installed = installed,
            installed_scanner = installed_by_policy.scanner or 0,
            installed_cc = installed_by_policy.cc or 0,
            installed_manual = installed_by_policy.manual or 0,
            rejected = by_state.rejected or 0,
            degraded = by_state.degraded or 0,
            rate_limited = by_state.rate_limited or 0,
            paused = by_state.scope_validation_pending or 0,
            desired = desired.count_desired(),
            active_auto_while_disabled = (kb.enabled ~= true) and active_auto or 0,
            drift = last_reconcile and (
                (last_reconcile.to_add or 0) + (last_reconcile.to_remove or 0)
            ) or 0,
        },
        last_reconcile = last_reconcile,
        dispatch_queue = {
            -- Design §15.1: report the real stuck-queue depth, not a constant.
            depth = (by_state.dispatch_pending or 0) + (by_state.degraded or 0),
            dispatch_pending = by_state.dispatch_pending or 0,
            degraded = by_state.degraded or 0,
        },
        scheduler_leases = _M.lease_status(),
        ipc = (function()
            local ok, client = pcall(require, "core.kernel_blocking.ipc_client")
            if ok and client and client.stats then return client.stats() end
            return nil
        end)(),
        scope_binding = (function()
            local ok, sb = pcall(require, "core.kernel_blocking.scope_binding")
            if ok and sb then return sb.status_view() end
            return { validated = false, reason = "module_missing" }
        end)(),
    }
end

-- Bucket history for trend chart (Design §12.2).
-- Stores sampled token balance in a circular buffer in vn_locks.
local BUCKET_HISTORY_KEY = "kb:bucket_history"
local BUCKET_HISTORY_MAX = 288  -- 24h at 5min intervals

function _M.sample_bucket_history()
    -- Observation only — sample from worker 0 (§1.4). The 5-minute throttle
    -- key is a first-writer-wins race, not a lock; N workers would otherwise
    -- stampede it on every interval boundary and interleave partial writes.
    if worker_id() ~= 0 then return end
    local locks = ngx.shared.vn_locks
    if not locks then return end
    -- Throttle: at most one sample per 5 minutes.
    local last_raw = locks:get(BUCKET_HISTORY_KEY .. ":last")
    local now = ngx.time()
    if last_raw and (now - tonumber(last_raw) or 0) < 300 then return end
    locks:set(BUCKET_HISTORY_KEY .. ":last", tostring(now), 600)

    local tb = require "core.kernel_blocking.token_bucket"
    local est = tb.enforce_status()
    local ost = tb.observe_status()
    local sample = {
        t = now,
        enforce_tokens = est.tokens or 0,
        observe_tokens = ost.tokens or 0,
    }
    local raw = locks:get(BUCKET_HISTORY_KEY)
    local history = {}
    if raw then
        local ok, t = pcall(json.decode, raw)
        if ok and type(t) == "table" then history = t end
    end
    -- Circular buffer: use write-head index to avoid O(n) table.remove
    local head_key = BUCKET_HISTORY_KEY .. ":head"
    local head = tonumber(locks:get(head_key) or 0) or 0
    head = (head % BUCKET_HISTORY_MAX) + 1
    history[head] = sample
    locks:set(head_key, tostring(head), 0)
    locks:set(BUCKET_HISTORY_KEY, json.encode(history), 0)
end

function _M.get_bucket_history()
    local locks = ngx.shared.vn_locks
    if not locks then return {} end
    local raw = locks:get(BUCKET_HISTORY_KEY)
    if not raw then return {} end
    local ok, t = pcall(json.decode, raw)
    if not ok or type(t) ~= "table" then return {} end
    local n = #t
    if n == 0 then return t end
    -- The buffer is written through a circular head index whose STORED value
    -- is the LAST slot written — i.e. it holds the NEWEST sample. From the
    -- first wrap on, the raw array order (newest, oldest, ...) no longer
    -- matches chronological order until the buffer is overwritten a second
    -- time. Rotate so callers always see oldest-first: the sample AFTER the
    -- newest slot (wrapping) is the oldest. Read-only path — no dict writes.
    local head = tonumber(locks:get(BUCKET_HISTORY_KEY .. ":head") or 0) or 0
    local off = head % n
    if off == 0 then return t end
    local out = {}
    for i = 1, n do
        out[i] = t[(((i - 1 + off) % n) + 1)]
    end
    return out
end

-- Drift diff: desired vs actual (Design §12.2).
function _M.get_diff()
    local desired_map = {}
    local actual = {}
    local cursor = 0
    repeat
        local page = desired.list_desired(cursor, 500)
        for _, e in ipairs(page.entries or {}) do
            local key = (e.list or "") .. ":" .. (e.family or "ipv4") .. ":" .. (e.ip or "")
            desired_map[key] = e
        end
        cursor = page.next_cursor
    until not cursor

    local exec = require("core.kernel_blocking.executor").get_executor()
    local list_fn = exec.list_strict or exec.list
    local DROP_LISTS = { "scanner_drop", "cc_drop", "manual_drop" }
    local FAMILIES = { "ipv4", "ipv6" }
    for _, list in ipairs(DROP_LISTS) do
        for _, family in ipairs(FAMILIES) do
            local c2 = 0
            repeat
                local page, lerr = list_fn(list, family, c2)
                if not page then
                    -- Never present a partial/empty view as truth: the dashboard
                    -- would show every desired entry as missing.
                    return nil, lerr or "kernel list failed"
                end
                for _, e in ipairs(page.entries or {}) do
                    local key = list .. ":" .. family .. ":" .. (e.ip or "")
                    actual[key] = { list = list, family = family, ip = e.ip, ttl = e.TTL }
                end
                c2 = page.next_cursor
            until not c2
        end
    end

    local missing_in_kernel = {}  -- desired but not in kernel
    local orphan_in_kernel = {}   -- in kernel but not desired
    for key, d in pairs(desired_map) do
        if not actual[key] then
            missing_in_kernel[#missing_in_kernel + 1] = {
                ip = d.ip, list = d.list, family = d.family,
                expires_at = d.expires_at, source = d.source,
            }
        end
    end
    for key, a in pairs(actual) do
        if not desired_map[key] then
            orphan_in_kernel[#orphan_in_kernel + 1] = {
                ip = a.ip, list = a.list, family = a.family,
            }
        end
    end

    return {
        missing_in_kernel = missing_in_kernel,
        orphan_in_kernel = orphan_in_kernel,
        desired_count = desired.count_desired(),
        actual_count = (function()
            local n = 0
            for _ in pairs(actual) do n = n + 1 end
            return n
        end)(),
    }
end

function _M.update_metrics(reconcile_result)
    local metrics = require "core.metrics"
    -- Compute the gauges directly instead of going through status(): status()
    -- performs an IPC health() round-trip, readiness.compute() and a bucket
    -- history sample, none of which belong in a metrics update that runs after
    -- every reconcile.
    local sm_summary = sm.summarize()
    local by_state = sm_summary.by_state
    local installed = by_state.installed or 0
    local candidates = math.max((sm_summary.total or 0) - installed, 0)
    local token_bucket = require "core.kernel_blocking.token_bucket"
    local enforce_status = token_bucket.enforce_status() or {}
    metrics.gauge("verynginx_kernel_block_candidates", candidates)
    metrics.gauge("verynginx_kernel_block_installed", installed)
    metrics.gauge("verynginx_kernel_block_desired", desired.count_desired())
    metrics.gauge("verynginx_kernel_block_promotion_tokens",
        enforce_status.tokens or 0)
    metrics.gauge("verynginx_kernel_block_degraded", by_state.degraded or 0)
    if reconcile_result and not reconcile_result.skipped then
        metrics.gauge("verynginx_kernel_block_reconcile_drift",
            #(reconcile_result.to_add or {}) + #(reconcile_result.to_remove or {}))
        if reconcile_result.applied_add then
            metrics.incr("verynginx_kernel_block_operations_total",
                reconcile_result.applied_add, { operation = "add", result = "ok" })
        end
        if reconcile_result.applied_remove then
            metrics.incr("verynginx_kernel_block_operations_total",
                reconcile_result.applied_remove, { operation = "delete", result = "ok" })
        end
        if reconcile_result.failed and reconcile_result.failed > 0 then
            metrics.incr("verynginx_kernel_block_operations_total",
                reconcile_result.failed, { operation = "reconcile", result = "failed" })
        end
    end
end

return _M
