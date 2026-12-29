-- -*- coding: utf-8 -*-
-- @Date    : 2026-06-24
-- @Author  : VeryNginx v2
-- @Disc    : matcher unit tests (pure Lua, no nginx dependency)

package.path = "verynginx/?.lua;verynginx/lua_script/?.lua;verynginx/lua_script/module/?.lua;" .. package.path

local matcher = require "matcher.init"

describe("Matcher registry", function()
    before_each(function()
        matcher.registry = {}
    end)

    it("registers and tests a simple matcher", function()
        matcher.register("test", function() return true end)
        local ctx = { request = {}, match_cache = {}, match_cache_size = 0, get_body_args = function() end, get_uri_args = function() return {} end, set_data = function() end, get_data = function() end }
        assert.is_true(matcher.test({ test = {} }, ctx))
    end)

    it("returns false for an empty matcher (never match-all)", function()
        -- An empty matcher used to mean "match everything", turning a
        -- half-filled block rule into a global block. Runtime must fail closed.
        local ctx = { request = {}, match_cache = {}, match_cache_size = 0 }
        assert.is_false(matcher.test({}, ctx))
        assert.is_false(matcher.test(nil, ctx))
    end)

    it("does not match when a handler raises", function()
        matcher.register("boom", function() error("handler failed") end)
        local ctx = { request = {}, match_cache = {}, match_cache_size = 0 }
        assert.is_false(matcher.test({ boom = {} }, ctx))
    end)

    it("returns false for unknown condition type", function()
        local ctx = { request = {}, match_cache = {}, match_cache_size = 0 }
        assert.is_false(matcher.test({ unknown_type = {} }, ctx))
    end)

    it("never treats an empty Composite as match-all", function()
        local composite = require "matcher.composite"
        local ctx = { request = {}, match_cache = {}, match_cache_size = 0 }
        for _, op in ipairs({ "AND", "OR", "NOT" }) do
            assert.is_false(composite.test({ operator = op, conditions = {} }, ctx),
                "empty " .. op .. " must not match")
        end
        assert.is_false(composite.test({ operator = "AND" }, ctx))
    end)
end)

describe("URI matcher", function()
    local uri_matcher = require "matcher.uri"

    it("matches exact URI", function()
        local ctx = { request = { uri = "/admin" }, match_cache = {}, match_cache_size = 0 }
        matcher.register("URI", uri_matcher.test)
        assert.is_true(matcher.test({ URI = { operator = "=", value = "/admin" } }, ctx))
        assert.is_false(matcher.test({ URI = { operator = "=", value = "/other" } }, ctx))
    end)

    it("matches regex URI", function()
        local ctx = { request = { uri = "/user/123" }, match_cache = {}, match_cache_size = 0 }
        matcher.register("URI", uri_matcher.test)
        assert.is_true(matcher.test({ URI = { operator = "≈", value = "/user/%d+" } }, ctx))
        assert.is_false(matcher.test({ URI = { operator = "≈", value = "^/admin" } }, ctx))
    end)
end)

describe("IP matcher", function()
    local ip_matcher = require "matcher.ip"

    it("matches exact IP", function()
        local ctx = { request = { remote_addr = "192.168.1.1" }, match_cache = {}, match_cache_size = 0 }
        matcher.register("IP", ip_matcher.test)
        assert.is_true(matcher.test({ IP = { operator = "=", value = "192.168.1.1" } }, ctx))
        assert.is_false(matcher.test({ IP = { operator = "=", value = "10.0.0.1" } }, ctx))
    end)
end)

describe("UserAgent matcher", function()
    local ua_matcher = require "matcher.ua"

    it("matches user agent pattern", function()
        local ctx = { request = { user_agent = "Mozilla/5.0 Chrome/91" }, match_cache = {}, match_cache_size = 0 }
        matcher.register("UserAgent", ua_matcher.test)
        assert.is_true(matcher.test({ UserAgent = { operator = "≈", value = "Chrome" } }, ctx))
        assert.is_false(matcher.test({ UserAgent = { operator = "≈", value = "curl" } }, ctx))
    end)
end)

describe("Host matcher", function()
    local host_matcher = require "matcher.host"

    it("matches host", function()
        local ctx = { request = { host = "example.com" }, match_cache = {}, match_cache_size = 0 }
        matcher.register("Host", host_matcher.test)
        assert.is_true(matcher.test({ Host = { operator = "=", value = "example.com" } }, ctx))
    end)
end)

describe("compare.match", function()
    local compare = require "matcher.compare"

    it("matches exact value with =", function()
        assert.is_true(compare.match("hello", "=", "hello"))
        assert.is_false(compare.match("hello", "=", "world"))
    end)

    it("matches substring with ≈", function()
        assert.is_true(compare.match("hello world", "≈", "world"))
        assert.is_false(compare.match("hello world", "≈", "xyz"))
    end)

    it("matches negative regex with !≈", function()
        assert.is_true(compare.match("hello", "!≈", "xyz"))
        assert.is_false(compare.match("hello", "!≈", "hello"))
    end)

    it("matches everything with *", function()
        assert.is_true(compare.match("anything", "*", nil))
        assert.is_true(compare.match("", "*", "ignored"))
    end)

    it("returns false for unknown operator", function()
        assert.is_false(compare.match("test", "??", "pattern"))
    end)
end)

describe("Composite matcher", function()
    local uri_matcher = require "matcher.uri"

    before_each(function()
        matcher.registry = {}
        matcher.register("URI", uri_matcher.test)
        matcher.register("Composite", require("matcher.composite").test)
    end)

    it("NOT is false when any listed condition matches", function()
        local ctx = { request = { uri = "/evil" }, match_cache = {}, match_cache_size = 0 }
        local def = { Composite = { operator = "NOT", conditions = {
            { URI = { operator = "=", value = "/safe" } },
            { URI = { operator = "=", value = "/evil" } },
        } } }
        assert.is_false(matcher.test(def, ctx),
            "NOT must inspect every condition, not just the first")
    end)

    it("NOT is true when none of the listed conditions match", function()
        local ctx = { request = { uri = "/other" }, match_cache = {}, match_cache_size = 0 }
        local def = { Composite = { operator = "NOT", conditions = {
            { URI = { operator = "=", value = "/safe" } },
            { URI = { operator = "=", value = "/evil" } },
        } } }
        assert.is_true(matcher.test(def, ctx))
    end)
end)

describe("matcher.resolve", function()
    matcher.registry = {}

    it("returns _matcher_def from rule", function()
        local def = { URI = { operator = "=", value = "/test" } }
        assert.are_equal(matcher.resolve({ _matcher_def = def }), def)
    end)

    it("returns inline table when matcher is a table", function()
        local inline = { URI = { operator = "=", value = "/test" } }
        local result = matcher.resolve({ matcher = inline })
        assert.are_equal(result.URI.operator, "=")
    end)

    it("returns nil when rule has no matcher", function()
        assert.is_nil(matcher.resolve({}))
    end)
end)