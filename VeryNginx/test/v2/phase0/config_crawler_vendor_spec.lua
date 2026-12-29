-- -*- coding: utf-8 -*-
-- crawler_verify.vendors strict field validation (typo guard).

package.path = "verynginx/?.lua;verynginx/lua_script/?.lua;" .. package.path

local function ensure_ngx()
    if not _G.ngx then _G.ngx = {} end
    local ngx = _G.ngx
    function ngx.log() end
    ngx.WARN = 6; ngx.ERR = 5
    ngx.time = function() return 1700000000 end
    ngx.md5 = function(s) return "x" end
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
                    st[key] = val; return true end,
                delete = function(_, key) st[key] = nil end,
                expire = function(_, key, ttl) end,
            }
        end,
    })
end
ensure_ngx()

local config = require "core.config"

local function base_config(crawler_verify)
    return {
        version = "2.0",
        admin = {},
        matcher = {},
        rule = {},
        ip_reputation = { crawler_verify = crawler_verify },
    }
end

describe("crawler_verify.vendors strict schema", function()
    before_each(function()
        ensure_ngx()
        config.save({ version = "2.0", admin = {}, matcher = {}, rule = {} })
    end)

    it("accepts known vendor fields", function()
        local ok, err = config.validate_config(base_config({
            enabled = true,
            vendors = {
                baidu = {
                    enabled = true,
                    ua_pattern = "baiduspider",
                    domains = { "baidu.com" },
                    require_forward_confirm = true,
                },
            },
        }))
        assert.is_true(ok, tostring(err))
    end)

    it("rejects an unknown vendor field (typo guard)", function()
        local ok, err = config.validate_config(base_config({
            enabled = true,
            vendors = {
                baidu = {
                    enabled = true,
                    require_forward = true,  -- typo: missing _confirm
                },
            },
        }))
        assert.is_false(ok)
        assert.truthy(tostring(err):find("unknown field", 1, true),
            "expected unknown-field error, got: " .. tostring(err))
    end)
end)
