-- -*- coding: utf-8 -*-
-- @Date    : 2026-06-24
-- @Author  : VeryNginx v2
-- @Disc    : proxy pass plugin - route matched requests to healthy upstream nodes

local _M = {}

_M.name = "proxy_pass"
_M.priority = 500
_M.default_enable = true
_M.critical = true

local config = require "core.config"
local matcher = require "matcher.init"
local balancer = require "plugin.proxy_pass.balancer"
local health_check = require "plugin.proxy_pass.health_check"
local dns_cache = require "plugin.proxy_pass.dns_cache"

local function is_ip(host)
    if not host then
        return false
    end
    -- IPv4 dotted quad.
    if host:match("^%d+%.%d+%.%d+%.%d+$") then
        return true
    end
    -- IPv6 literal (bare or [bracketed]). Treating any string that contains a
    -- ':' and only hex digits / '.' / ':' as an IP prevents a pointless
    -- A-record lookup that would 502 an IPv6-only upstream.
    local bare = host:match("^%[(.+)%]$") or host
    if bare:find(":") and bare:match("^[%dA-Fa-f.:]+$") then
        return true
    end
    return false
end

local rr_idx = {}

local function resolve_host(host)
    if is_ip(host) then
        return host, nil
    end
    local dns_conf = (config and config.proxy and config.proxy.dns) or {}
    local answers, err = dns_cache.resolve(host, "A", dns_conf)
    if not answers or #answers == 0 then
        return nil, err or "dns resolution failed"
    end
    local addrs = dns_cache.extract_addresses(answers)
    if #addrs == 0 then
        return nil, "no A records found"
    end

    -- Per-worker round-robin: avoids cross-worker shared dict contention.
    -- Each worker maintains its own counter; lazy-sync to shared dict for visibility.
    rr_idx[host] = (rr_idx[host] or 0) + 1
    local idx = rr_idx[host]
    -- Sync to shared dict periodically (every 16 requests) so other workers can
    -- approximate total distribution for monitoring/reporting purposes.
    if idx % 16 == 0 then
        local shared = ngx.shared.vn_rate_limit
        if shared then
            shared:set("rr_idx:w:" .. tostring(ngx.worker.id()) .. ":" .. host, idx, 86400)
        end
    end
    return addrs[(idx % #addrs) + 1], nil
end

function _M.on_access(ctx)
    local rules = config.rule.proxy_pass
    if not rules then
        return
    end

    for _, rule in ipairs(rules) do
        if rule.enable == false then
            goto continue
        end

        local matcher_def = matcher.resolve(rule)
        if not matcher_def then
            goto continue
        end

        if matcher.test(matcher_def, ctx) then
            local upstream = config.backend_upstream[rule.upstream]
            if not upstream then
                ngx.log(ngx.ERR, "proxy_pass: upstream '", rule.upstream, "' not found")
                -- Inline TABLE, not a string: response.resolve treats a string
                -- as a template NAME, so the literal message never reached the
                -- client (every upstream failure read "response template not found").
                ctx.set_action(ctx, "block", { code = 503,
                    response = { body = "Upstream not found: " .. tostring(rule.upstream) } })
                return
            end

            local node = balancer.select_healthy(upstream, rule.upstream)
            if not node then
                ngx.log(ngx.WARN, "proxy_pass: no healthy node in upstream '", rule.upstream, "'")
                -- node is nil here (selection failed); surface the most
                -- recent probe error across the upstream's nodes instead.
                local probe_err
                for _, nd in ipairs(upstream.nodes or {}) do
                    probe_err = health_check.last_error(rule.upstream, nd)
                    if probe_err then break end
                end
                ctx.set_action(ctx, "block", { code = 503,
                    response = { body = "No healthy upstream: " .. tostring(rule.upstream)
                        .. (probe_err and (" (last probe error: " .. tostring(probe_err) .. ")") or "") } })
                return
            end

            -- Resolve hostname to IP (with caching) unless already an IP
            local resolved, err = resolve_host(node.host)
            if not resolved then
                ngx.log(ngx.ERR, "proxy_pass: DNS resolution failed for '", node.host, "': ", err)
                -- Inline table, not a string: response.resolve treats a string
                -- as a template NAME (a miss reads "response template not
                -- found" to the client). Match the sibling failures above.
                ctx.set_action(ctx, "block", { code = 502,
                    response = { body = "Upstream DNS resolution failed: " .. tostring(node.host) } })
                return
            end

            ctx.set_data(ctx, "proxy:target", node.host .. ":" .. (node.port or "80"))
            ctx.set_action(ctx, "proxy", {
                scheme = node.scheme or "http",
                host = resolved,
                port = node.port or "80",
                proxy_host = rule.proxy_host or node.host,
                sni = rule.sni or node.sni or node.host,
                websocket = rule.websocket == true,
                -- Identity of the chosen node, carried to the log phase so the
                -- passive circuit breaker (balancer.report_success/failure)
                -- can key on the exact upstream + node that was dialed.
                upstream = rule.upstream,
                node_host = node.host,
                node_port = node.port,
            })
            return
        end
        ::continue::
    end
end

-- ---------------------------------------------------------------------------
-- Log phase: report the outcome to the passive circuit breaker.
--
-- select_healthy() consults _is_circuit_open() (a node opened by
-- balancer.report_failure after 3 consecutive failures is skipped for 30s),
-- but nothing in the live pipeline ever called report_success/report_failure
-- — the breaker could only be driven by the spec battery and never opened in
-- production. on_log closes that gap: it reads the upstream + node that the
-- balancer actually dialed (carried in request vars, which survive the
-- @vn_proxy internal redirect, unlike ngx.ctx) plus the upstream outcome,
-- and reports success/failure so the breaker arms itself from real traffic.
-- ---------------------------------------------------------------------------
function _M.on_log()
    local upstream = ngx.var.vn_proxy_upstream
    if not upstream or upstream == "" then
        return  -- not a dynamic-proxy request (blocked / non-proxy)
    end
    local node_ref = ngx.var.vn_proxy_node
    if not node_ref or node_ref == "" then
        return
    end
    local host, port = node_ref:match("^(.*):(.+)$")
    if not host or host == "" then
        return
    end
    local node = { host = host, port = port }

    -- $upstream_status is space-separated across retries; the last entry is
    -- the one that produced the response. Empty means the connect itself
    -- failed (no HTTP status) — count that as a failure too.
    local status = ngx.var.upstream_status
    local last
    if status and status ~= "" then
        for s in status:gmatch("%S+") do last = s end
    end
    local ok
    if last then
        ok = tonumber(last) and tonumber(last) < 400
    else
        ok = false
    end

    if ok then
        balancer.report_success(upstream, node)
    else
        balancer.report_failure(upstream, node)
    end
end

return _M