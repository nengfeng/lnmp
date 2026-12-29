-- -*- coding: utf-8 -*-
-- audit P2-28: behaviour pin for the action layer (registry + redirect +
-- rewrite runners). rule_engine_challenge / plugin_terminal_actions cover
-- the engine side; the action modules themselves had no direct spec.

package.loaded["action.init"] = nil
package.loaded["action.redirect"] = nil
package.loaded["action.response"] = nil
package.loaded["action.rewrite"] = nil
package.loaded["action.scheme_lock"] = nil

local action = require "action.init"
local redirect = require "action.redirect"
local rewrite_mod = require "action.rewrite"
local response = require "action.response"
local matcher_mod = require "matcher.init"

-- Matcher condition handlers are registered by core/init.lua at worker
-- startup; register just the one this spec exercises.
setup(function()
    matcher_mod.register("Method", require "matcher.method".test)
end)
local matcher_mod = require "matcher.init"

-- the matcher registry is a process-global; register the Method handler
-- (normally done by core/init.lua) so redirect/rewrite rules below resolve.
setup(function()
    matcher_mod.register("Method", require "matcher.method".test)
end)

describe("action registry", function()
    it("exposes the built-in handlers", function()
        for _, name in ipairs({ "accept", "block", "redirect",
                                "rewrite", "response", "proxy", "static" }) do
            assert.is_function(action.get(name), "missing handler: " .. name)
        end
    end)

    it("block carries the rule's code (default 403) and response payload", function()
        local h = action.get("block")
        assert.equal(403, h({ code = nil }).data.code)
        assert.equal(418, h({ code = 418 }).data.code)
        assert.is_equal("boom", h({ response = "boom" }).data.response)
    end)

    it("redirect defaults to 302 when the rule sets no code", function()
        local h = action.get("redirect")
        local r = h({ to_uri = "/login" })
        assert.equal("/login", r.data.url)
        assert.equal(302, r.data.code)
        assert.equal(301, h({ to_uri = "/x", code = 301 }).data.code)
    end)

    it("rewrites carry the target uri; proxy/static are no-data stubs", function()
        assert.is_equal("/t", action.get("rewrite")({ to_uri = "/t" }).data.uri)
        assert.is_equal("proxy", action.get("proxy")({}, {}).type)
        assert.is_equal("static", action.get("static")({}, {}).type)
    end)

    it("custom registration is addressable via get() and the metatable", function()
        action.register("_spec_probe", function() return { type = "probe" } end)
        assert.is_function(action.get("_spec_probe"))
        assert.is_equal("probe", action["_spec_probe"]({}, {}).type)
    end)
end)

describe("action.response.resolve", function()
    it("resolves an inline response table with defaults filled in", function()
        local r = response.resolve({ code = 451, body = "custom" })
        assert.equal(451, r.code)
        assert.equal("text/plain", r.content_type)
        assert.equal("custom", r.body)
        local r2 = response.resolve({})
        assert.is_nil(r2.code)
        assert.equal("", r2.body)
    end)

    it("falls back to a plain 403 for non-string/non-table input", function()
        local r = response.resolve(nil)
        assert.equal(403, r.code)
        assert.equal("Forbidden", r.body)
        assert.equal(403, response.resolve(42).code)
    end)

    it("unknown template names degrade to a 500, not a silent pass", function()
        local r = response.resolve("definitely_not_a_template")
        assert.equal(500, r.code)
        assert.is_not_nil(r.body)
    end)
end)

describe("action.redirect.run", function()
    -- spec_helper's fake config has no rule.redirect / rule.uri_rewrite:
    -- the nil-config path is the first guard; the matching path is pinned
    -- by swapping a rule in on the cached config instance and restoring it
    -- after each test (process-level require cache; a fresh fake_cfg() call
    -- is NOT the instance the action modules already captured).
    local function swap_rule(key, rules)
        local cfg = require "core.config"
        local old = cfg.rule[key]
        cfg.rule[key] = rules
        return function()
            if old == nil then cfg.rule[key] = nil else cfg.rule[key] = old end
        end
    end

    it("no-ops when config.rule.redirect is absent", function()
        local actions = {}
        local ctx = {
            request = { method = "GET", uri = "/" },
            set_action = function(_, name, data)
                actions[#actions + 1] = { name = name, data = data }
            end,
        }
        redirect.run(ctx)
        assert.equal(0, #actions)
    end)

    it("issues a redirect for the first matching rule, stopping the loop", function()
        local restore = swap_rule("redirect", {
            { matcher = { Method = { operator = "=", value = "GET" } }, to_uri = "/a" },
            { matcher = { Method = { operator = "=", value = "GET" } }, to_uri = "/b",
                      code = 301 },
        })
        local actions = {}
        local ctx = {
            request = { method = "GET" },
            set_action = function(_, name, data)
                actions[#actions + 1] = { name = name, data = data }
            end,
        }
        redirect.run(ctx)
        restore()
        assert.equal(1, #actions)
        assert.equal("redirect", actions[1].name)
        assert.equal("/a", actions[1].data.url)
        assert.equal(302, actions[1].data.code)
    end)

    it("skips disabled rules, redirects on the next matching rule", function()
        local restore = swap_rule("redirect", {
            { matcher = { Method = { operator = "=", value = "GET" } },
              to_uri = "/off", enable = false },
            { matcher = { Method = { operator = "=", value = "GET" } },
              to_uri = "/on" },
        })
        local actions = {}
        local ctx = {
            request = { method = "GET" },
            set_action = function(_, name, data)
                actions[#actions + 1] = { name = name, data = data }
            end,
        }
        redirect.run(ctx)
        restore()
        assert.equal(1, #actions)
        assert.equal("/on", actions[1].data.url)
    end)
end)

describe("action.rewrite.run", function()
    local function swap_rule(key, rules)
        local cfg = require "core.config"
        local old = cfg.rule[key]
        cfg.rule[key] = rules
        return function()
            if old == nil then cfg.rule[key] = nil else cfg.rule[key] = old end
        end
    end

    it("no-ops when config.rule.uri_rewrite is absent", function()
        local actions = {}
        local ctx = {
            request = { uri = "/x" },
            set_action = function(_, n, d) actions[#actions + 1] = { n, d } end,
        }
        rewrite_mod.run(ctx)
        assert.equal(0, #actions)
    end)

    it("static rewrite sets the target uri on a match", function()
        local restore = swap_rule("uri_rewrite", {
            { matcher = { Method = { operator = "=", value = "POST" } },
              to_uri = "/static" },
        })
        local actions = {}
        local ctx = {
            request = { uri = "/old", method = "POST" },
            set_action = function(_, n, d) actions[#actions + 1] = { n, d } end,
        }
        rewrite_mod.run(ctx)
        restore()
        assert.equal(1, #actions)
        assert.equal("rewrite", actions[1][1])
        assert.equal("/static", actions[1][2].uri)
    end)
end)
