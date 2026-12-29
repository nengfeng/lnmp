-- -*- coding: utf-8 -*-
-- audit P2-28: behaviour pin for plugin.proxy_pass. The rule-routing path
-- (on_access + nginx $vn_proxy_* vars) is covered by the integration/e2e
-- battery; this spec pins the selection layer: circuit breaker, healthy
-- selection, the balancing algorithms, and the DNS cache pure functions.

package.loaded["plugin.proxy_pass.health_check"] = nil
package.loaded["plugin.proxy_pass.balancer"] = nil
package.loaded["plugin.proxy_pass.dns_cache"] = nil

local balancer = require "plugin.proxy_pass.balancer"
local health_check = require "plugin.proxy_pass.health_check"
local dns_cache = require "plugin.proxy_pass.dns_cache"

local function nodes(n)
    local t = {}
    for i = 1, n do
        t[i] = { host = "10.0.0." .. i, port = 8080 + i - 1, weight = 1 }
    end
    return t
end

describe("proxy_pass circuit breaker (passive)", function()
    setup(function()
        ngx.shared.healthcheck:flush_all()
    end)

    it("is healthy by default (no state key)", function()
        assert.is_true(health_check.is_healthy("ups", nodes(1)[1]))
    end)

    it("3 consecutive failures open the circuit; success resets the counter only", function()
        local node = nodes(1)[1]
        for _ = 1, 2 do
            balancer.report_failure("ups", node)
        end
        assert.is_false(balancer._is_circuit_open("ups", node))
        balancer.report_failure("ups", node)
        assert.is_true(balancer._is_circuit_open("ups", node))
        local state_key = "cb:ups:" .. node.host .. ":" .. node.port
        -- success clears the failure counter (next failure sequence must
        -- start over) but NOT the open state: the circuit re-arms after
        -- its 30s TTL (half-open window), in production via dict expiry.
        balancer.report_success("ups", node)
        assert.is_true(balancer._is_circuit_open("ups", node))
        assert.is_nil(ngx.shared.healthcheck:get(state_key .. ":fails"))
        -- simulate the 30s TTL elapsing: state expires, counter is clean,
        -- a fresh failure sequence must take 3 failures to re-open.
        ngx.shared.healthcheck:delete(state_key)
        assert.is_false(balancer._is_circuit_open("ups", node))
        balancer.report_failure("ups", node)
        balancer.report_failure("ups", node)
        assert.is_false(balancer._is_circuit_open("ups", node))
    end)

    it("is a no-op when the healthcheck dict is missing", function()
        -- spec_helper's ngx.shared metatable auto-creates dicts on read, so
        -- "missing" is simulated by disabling __index for the duration.
        local mt = getmetatable(ngx.shared)
        local old_index = mt.__index
        mt.__index = nil
        local node = nodes(1)[1]
        balancer.report_failure("ups", node)
        balancer.report_success("ups", node)
        assert.is_false(balancer._is_circuit_open("ups", node))
        mt.__index = old_index
    end)
end)

describe("proxy_pass select_healthy", function()
    setup(function()
        ngx.shared.healthcheck:flush_all()
    end)

    it("returns nil for a missing upstream or empty node list", function()
        assert.is_nil(balancer.select_healthy(nil, "ups"))
        assert.is_nil(balancer.select_healthy({ nodes = {} }, "ups"))
    end)

    it("prefers the non-broken healthy node over the circuit-open one", function()
        local a, b = nodes(2)[1], nodes(2)[2]
        balancer.report_failure("ups", a)
        balancer.report_failure("ups", a)
        balancer.report_failure("ups", a) -- a is circuit-open
        local picked = balancer.select_healthy({ nodes = { a, b },
                                                 method = "round_robin" }, "ups")
        assert.is_equal(b, picked)
    end)

    it("falls back to circuit-open nodes when ALL healthy ones are broken", function()
        local a, b = nodes(2)[1], nodes(2)[2]
        for _ = 1, 3 do
            balancer.report_failure("ups", a)
            balancer.report_failure("ups", b)
        end
        local picked = balancer.select_healthy({ nodes = { a, b },
                                                 method = "round_robin" }, "ups")
        assert.is_not_nil(picked, "all-broken fallback must still return a node")
    end)

    it("returns nil when a node is marked unhealthy by health checks", function()
        local node = nodes(1)[1]
        ngx.shared.healthcheck:set(
            "hc:ups:" .. node.host .. ":" .. node.port .. ":state",
            "unhealthy", 300)
        assert.is_nil(balancer.select_healthy({ nodes = { node } }, "ups"))
    end)
end)

describe("proxy_pass balancing algorithms", function()
    setup(function()
        ngx.shared.healthcheck:flush_all()
    end)

    it("round_robin cycles across nodes and wraps around", function()
        local shared = ngx.shared.healthcheck
        shared:delete("rr_index:ups")
        local up = { nodes = nodes(3) }
        local seen = {}
        for _ = 1, 6 do
            local n = balancer.select_healthy(up, "ups")
            seen[n.host] = true
        end
        assert.is_true(seen["10.0.0.1"] and seen["10.0.0.2"]
                       and seen["10.0.0.3"])
    end)

    it("ip_hash is deterministic for the same client and stable index", function()
        ngx.var.remote_addr = "203.0.113.7"
        local up = { nodes = nodes(4), method = "ip_hash" }
        local first = balancer.select_healthy(up, "ups")
        for _ = 1, 5 do
            assert.is_equal(first, balancer.select_healthy(up, "ups"))
        end
    end)

    it("weighted_random only returns listed nodes (boundary-safe draw)", function()
        local up = { nodes = {
            { host = "1.1.1.1", port = 1, weight = 3 },
            { host = "2.2.2.2", port = 1, weight = 1 },
        }, method = "weighted_random" }
        local seen = {}
        for _ = 1, 400 do
            local n = balancer.select_healthy(up, "ups")
            assert.is_not_nil(n)
            seen[n.host] = true
        end
        -- 400 draws on weights 3:1: both nodes appearing is a near-certainty
        assert.is_true(seen["1.1.1.1"], "weight-3 node never picked")
        assert.is_true(seen["2.2.2.2"], "weight-1 node never picked")
    end)
end)

describe("proxy_pass dns_cache pure functions", function()
    it("cache_key lowercases the host and defaults to A records", function()
        assert.equal("dns:example.com:A", dns_cache.cache_key("EXAMPLE.com"))
        assert.equal("dns:example.com:AAAA",
                     dns_cache.cache_key("example.com", "AAAA"))
    end)

    it("extract_addresses pulls .address fields and skips non-address answers", function()
        local answers = {
            { address = "1.2.3.4" },
            { address = "5.6.7.8" },
            { name = "cname", typ = "CNAME" },
            nil,
        }
        assert.same({ "1.2.3.4", "5.6.7.8" },
                       dns_cache.extract_addresses(answers))
        assert.same({}, dns_cache.extract_addresses(nil))
        assert.same({}, dns_cache.extract_addresses({}))
    end)

    it("effective_ttl clamps into the configured min/max window", function()
        local conf = { min_ttl = 10, max_ttl = 120 }
        assert.equal(10, dns_cache.effective_ttl(
            { { ttl = 3 } }, conf))            -- below floor -> floor
        assert.equal(120, dns_cache.effective_ttl(
            { { ttl = 9999 } }, conf))          -- above ceiling -> ceiling
        assert.equal(60, dns_cache.effective_ttl(
            { { ttl = 60 } }, conf))            -- in range -> unchanged
        assert.equal(30, dns_cache.effective_ttl(nil, {}))
    end)
end)
