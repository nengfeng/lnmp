-- -*- coding: utf-8 -*-
-- @Date    : 2026-06-24
-- @Author  : VeryNginx v2
-- @Disc    : load balancer - select healthy node (access phase) + set_current_peer (balancer phase)

local _M = {}

local health_check = require "plugin.proxy_pass.health_check"

local function _rr_key(upstream_name)
    return "rr_index:" .. tostring(upstream_name)
end

-- ---------------------------------------------------------------------------
-- Circuit breaker: passive consecutive-failure tracking
-- ---------------------------------------------------------------------------

local function _circuit_breaker_key(upstream_name, node)
    return "cb:" .. upstream_name .. ":" .. node.host .. ":" .. tostring(node.port)
end

--- Report a successful request (reset consecutive failure counter).
function _M.report_success(upstream_name, node)
    local shared = ngx.shared.healthcheck
    if not shared then
        return
    end
    local key = _circuit_breaker_key(upstream_name, node)
    shared:delete(key .. ":fails")
end

--- Report a failed request. After 3 consecutive failures, open the circuit for 30s.
function _M.report_failure(upstream_name, node)
    local shared = ngx.shared.healthcheck
    if not shared then
        return
    end
    local key = _circuit_breaker_key(upstream_name, node)
    local fails = shared:incr(key .. ":fails", 1, 0)
    if fails and fails >= 3 then
        shared:set(key, "open", 30)
        shared:delete(key .. ":fails")
        ngx.log(ngx.WARN, "balancer: circuit opened for ", node.host, ":", tostring(node.port),
            " in upstream '", upstream_name, "'")
    end
end

--- Check if the circuit is open for a node (skip during selection).
function _M._is_circuit_open(upstream_name, node)
    local shared = ngx.shared.healthcheck
    if not shared then
        return false
    end
    local key = _circuit_breaker_key(upstream_name, node)
    return shared:get(key) == "open"
end

--- Select a healthy node from the upstream.
-- Called from proxy_pass plugin during access phase.
-- @param upstream table: upstream config from backend_upstream
-- @param upstream_name string: name of the upstream (for shared dict keys)
-- @return table|nil: { scheme, host, port, weight } or nil if no healthy nodes
function _M.select_healthy(upstream, upstream_name)
    if not upstream or not upstream.nodes then
        return nil
    end

    local healthy_nodes = {}
    local circuit_open_nodes = {}
    for _, node in ipairs(upstream.nodes) do
        if health_check.is_healthy(upstream_name, node) then
            if _M._is_circuit_open(upstream_name, node) then
                table.insert(circuit_open_nodes, node)
            else
                table.insert(healthy_nodes, node)
            end
        end
    end

    -- Fallback: use circuit-open nodes if all healthy nodes are breaker-open
    if #healthy_nodes == 0 and #circuit_open_nodes > 0 then
        ngx.log(ngx.WARN, "balancer: all healthy nodes for '", upstream_name, "' are circuit-open, retrying")
        healthy_nodes = circuit_open_nodes
    end

    if #healthy_nodes == 0 then
        return nil
    end

    local method = upstream.method or "round_robin"

    if method == "ip_hash" then
        return _M._ip_hash(healthy_nodes, upstream)
    elseif method == "weighted_random" then
        return _M._weighted_random(healthy_nodes)
    else
        return _M._round_robin(healthy_nodes, upstream, upstream_name)
    end
end

-- ---------------------------------------------------------------------------
-- Load balancing algorithms
-- ---------------------------------------------------------------------------

function _M._round_robin(nodes, upstream, upstream_name)
    local shared = ngx.shared.healthcheck
    local key = _rr_key(upstream_name)
    local idx
    if shared then
        idx = shared:incr(key, 1, 0)
        if idx > #nodes then
            shared:set(key, 1)
            idx = 1
        end
    else
        upstream._rr_index = (upstream._rr_index or 0) + 1
        if upstream._rr_index > #nodes then
            upstream._rr_index = 1
        end
        idx = upstream._rr_index
    end
    return nodes[idx]
end

function _M._ip_hash(nodes, _)
    local client_ip = ngx.var.remote_addr or "127.0.0.1"
    local hash = ngx.crc32_short(client_ip)
    local index = (hash % #nodes) + 1
    return nodes[index]
end

function _M._weighted_random(nodes)
    local total_weight = 0
    for _, node in ipairs(nodes) do
        total_weight = total_weight + (node.weight or 1)
    end
    local r = math.random(1, total_weight)
    local sum = 0
    for _, node in ipairs(nodes) do
        sum = sum + (node.weight or 1)
        if r <= sum then
            return node
        end
    end
    return nodes[#nodes]
end

-- ---------------------------------------------------------------------------
-- balancer_by_lua phase: read pre-selected target and set peer
-- ---------------------------------------------------------------------------
function _M.run()
    -- The target travels in REQUEST VARIABLES set by rule_engine before
    -- ngx.exec — variables survive internal redirects unconditionally,
    -- unlike ngx.ctx (observed lost across exec in the container runtime).
    -- $vn_proxy_peer is the resolved IP to dial; $vn_proxy_host (the Host
    -- header / SNI name) is a DIFFERENT variable and is not read here.
    local peer = ngx.var.vn_proxy_peer
    if not peer or peer == "" then
        -- No target resolved (a non-proxy request reached @vn_proxy, or the
        -- DNS-failure path should have already blocked). Fail closed with 502
        -- instead of falling through to the upstream's 0.0.0.1 dummy server,
        -- which surfaces as a raw nginx 500.
        ngx.log(ngx.WARN, "balancer: no vn_proxy_peer; failing closed")
        return ngx.exit(502)
    end
    local port = tonumber(ngx.var.vn_proxy_port) or 80

    local ngx_balancer = require "ngx.balancer"
    local ok, err = ngx_balancer.set_current_peer(peer, port)
    if not ok then
        ngx.log(ngx.ERR, "balancer: set_current_peer failed: ", err)
        return ngx.exit(502)
    end

    -- NOTE: no ngx.req.set_header here — ngx.req.* is DISABLED in the
    -- balancer_by_lua context and throws "API disabled", turning every
    -- proxied request into a raw nginx 500. The Host header is already
    -- set by @vn_proxy's proxy_set_header Host $vn_proxy_host; the
    -- variable is assigned before ngx.exec fires.
end

return _M