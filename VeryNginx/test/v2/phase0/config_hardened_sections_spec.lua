-- -*- coding: utf-8 -*-
-- Save-time validation for the hardened sections: rule_signal_weights,
-- mysql_monitor identifiers and crawler_verify vendor shapes. These run
-- against the real core.config (phase0), unlike the stubbed spec suite.

package.path = "verynginx/?.lua;verynginx/lua_script/?.lua;" .. package.path

local function ensure_ngx()
    if not _G.ngx then _G.ngx = {} end
    local ngx = _G.ngx
    function ngx.log() end
    ngx.WARN = 6; ngx.ERR = 5
    ngx.time = function() return 1700000000 end
    ngx.now = function() return 1700000000 end
    ngx.md5 = function(s) return tostring(#s) end
    ngx.shared = setmetatable({}, {
        __index = function(_, name)
            ngx._stores = ngx._stores or {}
            if not ngx._stores[name] then ngx._stores[name] = {} end
            local st = ngx._stores[name]
            return {
                get = function(_, key) return st[key] end,
                set = function(_, key, val) st[key] = val; return true end,
                add = function(_, key, val)
                    if st[key] then return false end
                    st[key] = val; return true
                end,
                delete = function(_, key) st[key] = nil end,
                incr = function(_, key, delta, init)
                    st[key] = (st[key] or init or 0) + delta
                    return st[key]
                end,
                expire = function() end,
            }
        end,
    })
end
ensure_ngx()

local config = require "core.config"

local function cfg(extra)
    local c = { version = "2.0", admin = {}, matcher = {}, rule = {} }
    for k, v in pairs(extra or {}) do c[k] = v end
    return c
end

describe("config hardened sections", function()

    it("rejects a hard attack category in rule_signal_weights", function()
        local ok, err = config.validate_config(cfg({
            ip_reputation = { rule_signal_weights = { sqli = 1 } },
        }))
        assert.is_false(ok)
        assert.is_truthy(tostring(err):find("hard attack category", 1, true))
    end)

    it("rejects a non-numeric or below-one weight", function()
        local ok1 = config.validate_config(cfg({
            ip_reputation = { rule_signal_weights = { bot = "x" } },
        }))
        assert.is_false(ok1)
        local ok2 = config.validate_config(cfg({
            ip_reputation = { rule_signal_weights = { bot = 0 } },
        }))
        assert.is_false(ok2)
    end)

    it("accepts the default soft bot weight", function()
        local ok, err = config.validate_config(cfg({
            ip_reputation = { rule_signal_weights = { bot = 1 } },
        }))
        assert.is_true(ok, tostring(err))
    end)

    it("rejects an invalid mysql_monitor table identifier", function()
        local ok, err = config.validate_config(cfg({
            mysql_monitor = { tables = { db = { "x'; DROP TABLE t; --" } } },
        }))
        assert.is_false(ok)
        assert.is_truthy(tostring(err):find("valid table identifier", 1, true))
    end)

    it("rejects a malformed crawler vendor", function()
        local ok, err = config.validate_config(cfg({
            ip_reputation = {
                crawler_verify = {
                    vendors = { bad = { ua_pattern = "x", domains = "not-a-list" } },
                },
            },
        }))
        assert.is_false(ok)
        assert.is_truthy(tostring(err):find("domains must be an array", 1, true))
    end)

    it("accepts a well-formed crawler vendor", function()
        local ok, err = config.validate_config(cfg({
            ip_reputation = {
                crawler_verify = {
                    enabled = true,
                    resolvers = { "8.8.8.8" },
                    vendors = {
                        baidu = {
                            enabled = true,
                            ua_pattern = "(?i)baiduspider",
                            domains = { "baidu.com" },
                            require_forward_confirm = true,
                        },
                    },
                },
            },
        }))
        assert.is_true(ok, tostring(err))
    end)
end)
