-- -*- coding: utf-8 -*-
-- @Date    : 2026-11-30
-- @Author  : VeryNginx v2
-- @Disc    : config_schema.normalize_node numeric-string coercion
--
-- Regression: the dashboard kernel-IP-blocking form serializes
-- protected_ports as strings ("80"), while the schema declares
-- items = "integer". After the P0 hardening made validate_config run
-- the schema walker on kernel_ip_blocking, a single ["80"] hard-failed
-- the whole config load and 500'd every request (empty config store).
-- The walker now coerces cleanly-formatted numeric strings instead of
-- rejecting them; genuinely malformed values still fail.

package.path = "verynginx/?.lua;verynginx/lua_script/?.lua;verynginx/lua_script/module/?.lua;" .. package.path

local cs = require "core.config_schema"

local function node_kb_ports()
    -- mirrors the real kernel_ip_blocking.protected_ports declaration
    return { type = "array", default = {}, items = "integer", unique_items = true }
end

describe("config_schema.normalize_node numeric-string coercion", function()
    it("coerces string array items to integers (protected_ports = [\"80\"])", function()
        local r = cs.normalize_node(node_kb_ports(), { "80", "443" },
            { path = "kernel_ip_blocking.protected_ports" })
        assert.are.same(0, #r.errors, table.concat(r.errors, "; "))
        assert.equals(80, r.value[1])
        assert.equals(443, r.value[2])
        assert.are.same("number", type(r.value[1]))
    end)

    it("accepts already-integer array items unchanged", function()
        local r = cs.normalize_node(node_kb_ports(), { 80, 443 },
            { path = "kernel_ip_blocking.protected_ports" })
        assert.are.same(0, #r.errors, table.concat(r.errors, "; "))
        assert.are.same({ 80, 443 }, r.value)
    end)

    it("rejects non-numeric string items", function()
        local r = cs.normalize_node(node_kb_ports(), { "abc" },
            { path = "kernel_ip_blocking.protected_ports" })
        assert.is_true(#r.errors >= 1)
        assert.truthy(r.errors[1]:find("expected integer"))
    end)

    it("rejects fractional string items on integer fields", function()
        local r = cs.normalize_node(node_kb_ports(), { "80.5" },
            { path = "kernel_ip_blocking.protected_ports" })
        assert.is_true(#r.errors >= 1)
    end)

    it("coerces leaf integer fields from numeric strings", function()
        local leaf = { type = "integer", default = 30, min = 5, max = 3600 }
        local r = cs.normalize_node(leaf, "300", { path = "kernel_ip_blocking.cc.ttl" })
        assert.are.same(0, #r.errors, table.concat(r.errors, "; "))
        assert.equals(300, r.value)
    end)

    it("still enforces min/max after coercion", function()
        local leaf = { type = "integer", default = 30, min = 5, max = 3600 }
        local r = cs.normalize_node(leaf, "1", { path = "x" })
        assert.equals(5, r.value)          -- clamped to min
        assert.is_true(#r.errors >= 1)     -- clamping is still reported
    end)

    it("coerces leaf number fields (float strings allowed)", function()
        local leaf = { type = "number", default = 0.5 }
        local r = cs.normalize_node(leaf, "1.5", { path = "x" })
        assert.are.same(0, #r.errors, table.concat(r.errors, "; "))
        assert.equals(1.5, r.value)
    end)

    it("rejects garbage strings on leaf numeric fields", function()
        local leaf = { type = "integer", default = 30, min = 5, max = 3600 }
        local r = cs.normalize_node(leaf, "fast", { path = "x" })
        assert.equals(30, r.value)          -- reset to default
        assert.truthy(r.errors[1]:find("expected number"))
    end)

    it("coerced values pass duplicate detection after normalization", function()
        -- "80" and 80 are the same logical value; unique_items must see
        -- both as 80 so the pair is rejected rather than slipping through
        local r = cs.normalize_node(node_kb_ports(), { "80", 80 },
            { path = "kernel_ip_blocking.protected_ports" })
        assert.is_true(#r.errors >= 1, "duplicate 80 must be reported")
        assert.truthy(r.errors[1]:find("duplicate"))
    end)
end)
