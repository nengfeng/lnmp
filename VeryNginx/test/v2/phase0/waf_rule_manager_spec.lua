-- -*- coding: utf-8 -*-
-- Real waf-rule-manager behavior: sentinel/empty-hosts merge parity with the
-- controller, validation guards, and the shared-dict one-shot drift log under
-- OpenResty's real add() return convention (nil, "exists").

package.path = "verynginx/?.lua;verynginx/lua_script/?.lua;" .. package.path

local function make_ngx()
    local logs = {}
    local shared_store = {}
    local shared_impl = {
        get = function(_, k) return shared_store[k] end,
        set = function(_, k, v) shared_store[k] = v; return true end,
        add = function(_, k, v)
            if shared_store[k] ~= nil then return nil, "exists" end
            shared_store[k] = v
            return true
        end,
        delete = function(_, k) shared_store[k] = nil end,
        incr = function(_, k, n, init)
            local cur = tonumber(shared_store[k]) or init or 0
            shared_store[k] = cur + n
            return shared_store[k]
        end,
        flush_all = function() for k in pairs(shared_store) do shared_store[k] = nil end end,
    }
    _G.ngx = {
        WARN = 6, ERR = 5, INFO = 7,
        log = function(_, ...)
            local parts = {}
            for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
            logs[#logs + 1] = table.concat(parts)
        end,
        time = function() return 1700000000 end,
        now = function() return 1700000000 end,
        md5 = function() return "hash" end,
        worker = { id = function() return 0 end, pid = function() return 1 end },
        shared = setmetatable({}, {
            __index = function(t, name)
                if name == "vn_config" then return shared_impl end
                if not t[name] then t[name] = shared_impl end
                return t[name]
            end,
        }),
    }
    return logs, shared_store
end

describe("waf-rule-manager real implementation", function()
    local wm, logs, orig
    local orig_load_from_file, orig_drift_report

    setup(function()
        logs = make_ngx()
        orig = {}
        for _, k in ipairs({ "core.config", "matcher.init", "waf-rule-manager" }) do
            orig[k] = package.loaded[k]
        end
        package.loaded["core.config"] = {
            matcher = {},
            response = {},
            resolve_path = function() return "/tmp/opencode/vn-wm-spec/" end,
        }
        package.loaded["matcher.init"] = { resolve = function(_, r) return r end }
        package.loaded["waf-rule-manager"] = nil
        wm = require "waf-rule-manager"
        orig_load_from_file = wm.load_from_file
        orig_drift_report = wm._factory_drift_report
    end)

    after_each(function()
        if wm then
            wm.load_from_file = orig_load_from_file
            wm._factory_drift_report = orig_drift_report
        end
    end)

    teardown(function()
        for k, v in pairs(orig) do package.loaded[k] = v end
    end)

    local function valid_rule(extra)
        local rule = {
            id = "r1", name = "SQLi", category = "sqli", severity = "high",
            action = "block",
            matcher = { URI = { operator = "≈", value = "union" } },
        }
        for k, v in pairs(extra or {}) do rule[k] = v end
        return rule
    end

    it("merge_rule applies the sentinel only to deletable fields", function()
        local merged, err = wm.merge_rule(valid_rule({ description = "old" }),
            { description = "__vn_delete__" })
        assert.truthy(merged, tostring(err))
        assert.is_nil(merged.description)

        local bad, berr = wm.merge_rule(valid_rule(), { name = "__vn_delete__" })
        assert.is_nil(bad)
        assert.match("field cannot be deleted: name", berr)
    end)

    it("merge_rule clears hosts when given an empty hosts array", function()
        local merged, err = wm.merge_rule(valid_rule({ hosts = { "example.com" } }),
            { hosts = {} })
        assert.truthy(merged, tostring(err))
        assert.is_nil(merged.hosts)
    end)

    it("validate_rule accepts empty hosts, rejects malformed hosts and sentinel values", function()
        local ok, err = wm.validate_rule(valid_rule({ hosts = {} }))
        assert.is_true(ok, tostring(err))

        ok, err = wm.validate_rule(valid_rule({ hosts = { "a..b" } }))
        assert.is_false(ok)
        assert.match("hosts", err)

        ok, err = wm.validate_rule(valid_rule({ description = "__vn_delete__" }))
        assert.is_false(ok)
        assert.match("delete sentinel", err)
    end)

    it("a version-conflicting save does not consume the shared version counter", function()
        -- Claiming the next version before the optimistic-concurrency check
        -- made every retry conflict forever ("expected N but found N+1").
        ngx.shared.vn_config:flush_all()
        ngx.shared.vn_config:set("waf_rules_save_version", 7)
        local ok, err = wm._save_rules_unlocked({}, "update", 6)
        assert.is_false(ok)
        assert.match("version conflict", err)
        assert.are.equal(7, ngx.shared.vn_config:get("waf_rules_save_version"))
    end)

    it("load_rules logs factory drift once across calls when shared:add returns nil,'exists'", function()
        -- real module stores are absent; load_from_file is overridden so no
        -- disk files are touched.
        ngx.shared.vn_config:flush_all()
        wm.load_from_file = function()
            return { version = 1, timestamp = "t", rules = { valid_rule() } }
        end
        wm._factory_drift_report = function()
            return { drift = { { id = "r1", kind = "action" } } }
        end
        for _ = 1, 3 do wm.load_rules() end
        local count = 0
        for _, line in ipairs(logs) do
            if line:find("rules differ from factory defaults", 1, true) then
                count = count + 1
            end
        end
        assert.are.equal(1, count)
    end)
end)
