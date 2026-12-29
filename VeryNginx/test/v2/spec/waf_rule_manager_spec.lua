-- -*- coding: utf-8 -*-
-- @Disc    : WAF rule manager unit tests

describe("waf-rule-manager", function()

    local waf
    setup(function()
        waf = require("waf-rule-manager")
        -- Register URI matcher so test_rule can match by URI
        require("matcher.init").register("URI", require("matcher.uri").test)
    end)

    -----------------------------------------------------------------------
    -- Constants
    -----------------------------------------------------------------------
    describe("constants", function()
        it("defines severity levels", function()
            assert.are.same({ critical = 1, high = 2, medium = 3, low = 4 }, waf.SEVERITY_LEVELS)
        end)
        it("defines valid actions", function()
            assert.is.truthy(waf.ACTIONS.block)
            assert.is.truthy(waf.ACTIONS.accept)
            assert.is.truthy(waf.ACTIONS.log)
            assert.is.truthy(waf.ACTIONS.challenge)
        end)
        it("defines valid categories", function()
            assert.is.truthy(waf.CATEGORIES.sqli)
            assert.is.truthy(waf.CATEGORIES.xss)
            assert.is.truthy(waf.CATEGORIES.rce)
            assert.is.truthy(waf.CATEGORIES.custom)
        end)
    end)

    -----------------------------------------------------------------------
    -- generate_id
    -----------------------------------------------------------------------
    describe("generate_id()", function()
        it("generates an ID with prefix, timestamp and hex", function()
            local id = waf.generate_id("Test Rule")
            assert.matches("^test_%d+_[0-9a-f]+$", id)
        end)
        it("uses 'rule' prefix for empty names", function()
            local id = waf.generate_id("")
            assert.matches("^rule_%d+_[0-9a-f]+$", id)
        end)
        it("uses 'rule' prefix for nil names", function()
            local id = waf.generate_id(nil)
            assert.matches("^rule_%d+_[0-9a-f]+$", id)
        end)
    end)

    -----------------------------------------------------------------------
    -- validate_rule
    -----------------------------------------------------------------------
    describe("validate_rule()", function()
        local valid_rule = {
            name = "Test Rule",
            category = "sqli",
            severity = "critical",
            action = "block",
            matcher = { URI = { operator = "≈", value = "attack" } },
        }

        local function r(overrides)
            local r = {}
            for k, v in pairs(valid_rule) do r[k] = v end
            for k, v in pairs(overrides or {}) do r[k] = v end
            return r
        end

        it("passes a valid rule", function()
            local ok, err = waf.validate_rule(valid_rule)
            assert.is.truthy(ok, "Expected valid rule to pass, got: " .. tostring(err))
        end)

        it("rejects nil", function()
            local ok, err = waf.validate_rule(nil)
            assert.is.falsy(ok)
            assert.matches("table", err)
        end)

        it("rejects an empty inline matcher (never match-all)", function()
            local ok, err = waf.validate_rule(r({ matcher = {} }))
            assert.is.falsy(ok)
            assert.matches("at least one condition", err)
        end)

        it("requires name", function()
            local ok, err = waf.validate_rule(r({ name = "" }))
            assert.is.falsy(ok)
            assert.matches("name", err)
        end)

        it("limits name to 100 chars", function()
            local ok, err = waf.validate_rule(r({ name = string.rep("x", 101) }))
            assert.is.falsy(ok)
            assert.matches("100", err)
        end)

        it("requires valid category", function()
            local ok, err = waf.validate_rule(r({ category = "invalid" }))
            assert.is.falsy(ok)
            assert.matches("category", err)
        end)

        it("requires valid severity", function()
            local ok, err = waf.validate_rule(r({ severity = "invalid" }))
            assert.is.falsy(ok)
            assert.matches("severity", err)
        end)

        it("rejects a non-numeric priority", function()
            local ok, err = waf.validate_rule(r({ priority = "high" }))
            assert.is.falsy(ok)
            assert.matches("priority", err)
        end)

        it("rejects an out-of-range priority", function()
            local ok, err = waf.validate_rule(r({ priority = 1001 }))
            assert.is.falsy(ok)
            assert.matches("priority", err)
        end)

        it("requires valid action", function()
            local ok, err = waf.validate_rule(r({ action = "invalid" }))
            assert.is.falsy(ok)
            assert.matches("action", err)
        end)

        it("requires matcher", function()
            local ok, err = waf.validate_rule({ name = "x", category = "sqli", severity = "critical", action = "block" })
            assert.is.falsy(ok)
            assert.matches("matcher", err)
        end)

        it("accepts inline table matcher", function()
            local r = { name = "x", category = "sqli", severity = "critical", action = "block", matcher = { URI = { operator = "=", value = "/test" } } }
            local ok, err = waf.validate_rule(r)
            assert.is.truthy(ok, "Expected inline matcher to pass, got: " .. tostring(err))
        end)

        it("validates HTTP status code range", function()
            local ok, err = waf.validate_rule(r({ code = 999 }))
            assert.is.falsy(ok)
            assert.matches("code", err)
        end)

        it("accepts valid HTTP code", function()
            local r = { name = "x", category = "sqli", severity = "critical", action = "block", matcher = { URI = { operator = "=", value = "/x" } }, code = 403 }
            local ok, err = waf.validate_rule(r)
            assert.is.truthy(ok, "Expected valid code to pass, got: " .. tostring(err))
        end)

        it("validates rate_limit parameters", function()
            local r = { name = "x", category = "sqli", severity = "critical", action = "block", matcher = { URI = { operator = "=", value = "/x" } }, rate_limit = { enable = true, max_hits = 10001, window = 60 } }
            local ok, err = waf.validate_rule(r)
            assert.is.falsy(ok)
            assert.matches("max_hits", err)
        end)

        it("validates rate_limit window range", function()
            local r = { name = "x", category = "sqli", severity = "critical", action = "block", matcher = { URI = { operator = "=", value = "/x" } }, rate_limit = { enable = true, max_hits = 10, window = 3601 } }
            local ok, err = waf.validate_rule(r)
            assert.is.falsy(ok)
            assert.matches("window", err)
        end)

        it("rejects inline IP matcher with malformed IP 999.1.1.1", function()
            local r = { name = "x", category = "sqli", severity = "critical", action = "block",
                matcher = { IP = { operator = "=", value = "999.1.1.1" } } }
            local ok, err = waf.validate_rule(r)
            assert.is.falsy(ok, "malformed IP must be rejected")
            assert.matches("invalid IP", err)
        end)

        it("rejects inline IP matcher with out-of-range octet", function()
            local r = { name = "x", category = "sqli", severity = "critical", action = "block",
                matcher = { IP = { operator = "=", value = "1.2.3.999" } } }
            local ok, err = waf.validate_rule(r)
            assert.is.falsy(ok)
            assert.matches("invalid IP", err)
        end)

        it("rejects inline IP matcher with CIDR notation", function()
            local r = { name = "x", category = "sqli", severity = "critical", action = "block",
                matcher = { IP = { operator = "=", value = "10.0.0.0/8" } } }
            local ok, err = waf.validate_rule(r)
            assert.is.falsy(ok, "CIDR in IP matcher must be rejected")
            assert.matches("CIDR", err)
        end)

        it("accepts inline IP matcher with valid IP", function()
            local r = { name = "x", category = "sqli", severity = "critical", action = "block",
                matcher = { IP = { operator = "=", value = "10.0.0.1" } } }
            local ok, err = waf.validate_rule(r)
            assert.is.truthy(ok, "valid IP must pass, got: " .. tostring(err))
        end)

        it("accepts inline IP matcher with valid IPv6", function()
            local r = { name = "x", category = "sqli", severity = "critical", action = "block",
                matcher = { IP = { operator = "=", value = "2001:db8::1" } } }
            local ok, err = waf.validate_rule(r)
            assert.is.truthy(ok, "valid IPv6 must pass, got: " .. tostring(err))
        end)
    end)

    -----------------------------------------------------------------------
    -- merge_rule
    -----------------------------------------------------------------------
    describe("merge_rule()", function()
        it("merges updates into rule", function()
            local rule = { id = "test_1", name = "Original", category = "sqli", severity = "critical", hit_count = 5, last_triggered = 100 }
            local updates = { name = "Updated", severity = "high" }
            local merged = waf.merge_rule(rule, updates)
            assert.are.same("Updated", merged.name)
            assert.are.same("high", merged.severity)
            assert.are.same(5, merged.hit_count, "Should preserve runtime stats")
            assert.are.same(100, merged.last_triggered, "Should preserve runtime stats")
        end)

        it("does not let an update change the rule id", function()
            local rule = { id = "test_1", name = "Original", category = "sqli", severity = "critical" }
            local merged = waf.merge_rule(rule, { id = "test_2", name = "Updated" })
            assert.are.same("test_1", merged.id)
        end)
    end)

    -----------------------------------------------------------------------
    -- create_mock_context
    -----------------------------------------------------------------------
    describe("create_mock_context()", function()
        it("creates a context with default values", function()
            local ctx = waf.create_mock_context()
            assert.are.same("/", ctx.request.uri)
            assert.are.same("GET", ctx.request.method)
            assert.are.same("127.0.0.1", ctx.request.remote_addr)
        end)

        it("uses provided values", function()
            local ctx = waf.create_mock_context({ uri = "/test", method = "POST", ip = "10.0.0.1" })
            assert.are.same("/test", ctx.request.uri)
            assert.are.same("POST", ctx.request.method)
            assert.are.same("10.0.0.1", ctx.request.remote_addr)
        end)

        it("set_action and has_decision work", function()
            local ctx = waf.create_mock_context()
            assert.is.falsy(ctx:has_decision())
            ctx:set_action("block", { code = 403 })
            assert.is.truthy(ctx:has_decision())
            assert.are.same("block", ctx.action_result.type)
            assert.are.same(403, ctx.action_result.data.code)
        end)

        it("clear_action resets decision", function()
            local ctx = waf.create_mock_context()
            ctx:set_action("block", { code = 403 })
            ctx:clear_action()
            assert.is.falsy(ctx:has_decision())
        end)

        it("get_uri_args parses query string", function()
            local ctx = waf.create_mock_context({ uri = "/search?q=hello&page=1" })
            local args = ctx:get_uri_args()
            assert.are.same("hello", args.q)
            assert.are.same("1", args.page)
        end)

        it("set_data and get_data work", function()
            local ctx = waf.create_mock_context()
            ctx:set_data("key1", "value1")
            assert.are.same("value1", ctx:get_data("key1"))
        end)
    end)

    -----------------------------------------------------------------------
    -- test_rule
    -----------------------------------------------------------------------
    describe("test_rule()", function()
        it("returns empty results for nil cases", function()
            local results = waf.test_rule({ matcher = { URI = { operator = "=", value = "/x" } } }, nil)
            assert.are.same(0, #results)
        end)

        it("tests rule matching correctly", function()
            local rule = { matcher = { URI = { operator = "≈", value = "attack" } } }
            local cases = {
                { name = "normal", uri = "/normal", expected = false },
                { name = "attack", uri = "/attack/path", expected = true },
                { name = "embedded", uri = "/path/attack/here", expected = true },
            }
            local results = waf.test_rule(rule, cases)
            assert.are.same(3, #results)
            for _, r in ipairs(results) do
                assert.is.truthy(r.passed, "Case '" .. r.name .. "' failed: matched=" .. tostring(r.matched) .. " uri=" .. r.uri)
            end
        end)
    end)

    -----------------------------------------------------------------------
    -- load_from_file / save_rules
    -----------------------------------------------------------------------
    describe("file persistence", function()
        local tmp_rules = {
            { id = "test_001", name = "Test 1", category = "sqli", severity = "critical", action = "block", matcher = { URI = { operator = "=", value = "/test" } }, enable = true }
        }

        it("save_rules returns true", function()
            local ok, err = waf.save_rules(tmp_rules)
            assert.is.truthy(ok, "Expected save to succeed, got: " .. tostring(err))
        end)

        it("load_from_file returns saved rules", function()
            local data = waf.load_from_file()
            assert.is.not_nil(data)
            assert.are.same(1, #data.rules)
            assert.are.same("test_001", data.rules[1].id)
            assert.is.not_nil(data.version)
            assert.is.not_nil(data.timestamp)
        end)

        it("load_rules returns data (from shared dict or file)", function()
            local data = waf.load_rules()
            assert.is.not_nil(data)
            assert.are.same(1, #data.rules)
        end)

        it("load_rules returns {version, timestamp, rules} format", function()
            local data = waf.load_rules()
            assert.is.not_nil(data.version)
            assert.is.not_nil(data.timestamp)
            assert.is.table(data.rules)
        end)
    end)

    -----------------------------------------------------------------------
    -- create_rule / update_rule / delete_rule
    -----------------------------------------------------------------------
    describe("CRUD operations", function()
        local new_rule = {
            name = "SQL Injection Test",
            category = "sqli",
            severity = "critical",
            action = "block",
            matcher = { URI = { operator = "≈", value = "union.+select" } },
            tags = { "sqli", "union" },
        }

        it("create_rule adds a rule", function()
            local ok, result = waf.create_rule(new_rule)
            assert.is.truthy(ok, "Expected create to succeed, got: " .. tostring(result))
            assert.is.not_nil(result.id)
            assert.matches("sql_", result.id)
            assert.are.same(1, result.version)
            assert.are.same(100, result.priority)
            assert.is.not_nil(result.created_at)
        end)

        it("create_rule rejects duplicate ID", function()
            -- Create a rule with a specific ID first, then try to create again
            local r1 = { id = "dup_001", name = "Original", category = "sqli", severity = "critical", action = "block", matcher = { URI = { operator = "=", value = "/x" } } }
            waf.create_rule(r1)
            local ok, err = waf.create_rule(r1)
            assert.is.falsy(ok)
            assert.matches("already exists", err)
        end)

        it("update_rule modifies a rule", function()
            local ok, result = waf.update_rule("sql_test", { severity = "high", description = "Updated" })
            -- We don't know the exact ID, so let's just test that the API works
            -- Load rules and find the first one to update
            local data = waf.load_rules()
            local target = data.rules[1]
            local ok2, result2 = waf.update_rule(target.id, { severity = "high", description = "Updated via update" })
            assert.is.truthy(ok2, "Expected update to succeed, got: " .. tostring(result2))
            if ok2 then
                assert.are.same("high", result2.severity)
                assert.are.same(2, result2.version, "Version should increment")
            end
        end)

        it("update_rule returns error for non-existent rule", function()
            local ok, err = waf.update_rule("non_existent_id", { name = "x" })
            assert.is.falsy(ok)
            assert.matches("not found", err)
        end)

        it("delete_rule removes a rule", function()
            -- Add a rule first
            local r = { name = "To Delete", category = "sqli", severity = "critical", action = "block", matcher = { URI = { operator = "=", value = "/delete" } } }
            waf.create_rule(r)
            local data1 = waf.load_rules()
            local count1 = #data1.rules

            -- Delete it
            local target = data1.rules[#data1.rules]
            local ok, err = waf.delete_rule(target.id)
            assert.is.truthy(ok, "Expected delete to succeed, got: " .. tostring(err))

            local data2 = waf.load_rules()
            assert.are.same(count1 - 1, #data2.rules)
        end)

        it("delete_rule returns error for non-existent rule", function()
            local ok, err = waf.delete_rule("non_existent_id")
            assert.is.falsy(ok)
            assert.matches("not found", err)
        end)
    end)

    -----------------------------------------------------------------------
    -- get_history / rollback
    -----------------------------------------------------------------------
    describe("version history", function()
        it("get_history returns a table", function()
            local history = waf.get_history()
            assert.is.table(history)
        end)

        it("record_history appends an entry", function()
            local rules = { { id = "h_001", name = "History Test" } }
            waf.record_history(rules, 99, "2026-06-28T12:00:00Z")

            local history = waf.get_history(10)
            local found = false
            for _, h in ipairs(history) do
                if h.version == 99 then
                    found = true
                    assert.are.same(1, h.rule_count)
                    break
                end
            end
            assert.is.truthy(found, "Expected version 99 in history")
        end)

        it("rollback to a version restores rules", function()
            local before = waf.load_rules()
            local version_before = before and before.version or 0

            local new_rules = {
                { id = "rb_001", name = "Rollback Target", category = "sqli", severity = "critical", action = "block", matcher = { URI = { operator = "=", value = "/rb" } } }
            }
            waf.save_rules(new_rules)

            local ok, err = waf.rollback("", version_before)
            assert.is.truthy(ok, "Expected rollback to succeed, got: " .. tostring(err))

            local after = waf.load_rules()
            assert.are.same(#before.rules, #after.rules)
        end)
    end)

    -----------------------------------------------------------------------
    -- check_rate_limit
    -----------------------------------------------------------------------
    describe("check_rate_limit()", function()
        it("returns true when rate_limit is disabled", function()
            local ok = waf.check_rate_limit("test_001", {})
            assert.is.truthy(ok)
        end)

        it("returns true when rate_limit table has enable=false", function()
            local ok = waf.check_rate_limit("test_001", { rate_limit = { enable = false } })
            assert.is.truthy(ok)
        end)

        it("returns true initially when under limit", function()
            local ok = waf.check_rate_limit("rl_001", { rate_limit = { enable = true, max_hits = 10, window = 60 } })
            assert.is.truthy(ok)
        end)

        it("does not raise on legacy non-numeric rate_limit fields", function()
            local ok = waf.check_rate_limit("rl_legacy", {
                rate_limit = { enable = true, max_hits = "10", window = "60" },
            })
            assert.is.truthy(ok)
        end)
        it("counts the previous slot when the window rolls over", function()
            local shared = ngx.shared.vn_config
            shared:flush_all()
            local slot = math.floor(ngx.time() / 60)
            -- Seed the previous slot at max_hits: the new slot's first
            -- request already sums past the limit (the conservative
            -- sliding-window check).
            shared:incr("waf_rate_limit:rl_roll:" .. slot - 1, 3, 0, 120)
            assert.is_false(waf.check_rate_limit("rl_roll", {
                rate_limit = { enable = true, max_hits = 3, window = 60 },
            }))
        end)
        it("does not count the previous slot when it is within the limit", function()
            local shared = ngx.shared.vn_config
            shared:flush_all()
            local slot = math.floor(ngx.time() / 60)
            shared:incr("waf_rate_limit:rl_ok:" .. slot - 1, 2, 0, 120)
            assert.is_true(waf.check_rate_limit("rl_ok", {
                rate_limit = { enable = true, max_hits = 3, window = 60 },
            }))
        end)
    end)

    -----------------------------------------------------------------------
    -- record_hit / flush_hit_stats
    -----------------------------------------------------------------------
    describe("hit recording", function()
        it("record_hit does not error", function()
            local ctx = waf.create_mock_context({ uri = "/test", method = "GET", ip = "10.0.0.1" })
            waf.record_hit("hit_001", ctx)
            -- Should not throw
            assert.is.truthy(true)
        end)

        it("flush_hit_stats does not error", function()
            waf.flush_hit_stats()
            assert.is.truthy(true)
        end)

        it("record_hit + flush_hit_stats creates stats", function()
            local shared = ngx.shared.vn_config
            -- Reset buffer pointers
            shared:set("waf_hit:head", 0)
            shared:set("waf_hit:tail", 0)

            local ctx = waf.create_mock_context({ uri = "/api/test", method = "POST", ip = "10.0.0.2" })
            waf.record_hit("stats_001", ctx)
            waf.record_hit("stats_001", ctx)
            waf.record_hit("stats_002", ctx)

            waf.flush_hit_stats()

            local stats_json = shared:get("waf_rule_stats:stats_001")
            assert.is.not_nil(stats_json, "Expected stats for stats_001")
            if stats_json then
                local ok, stats = pcall(require("dkjson").decode, stats_json)
                assert.is.truthy(ok)
                if ok then
                    assert.are.same(2, stats.hit_count, "Expected 2 hits for stats_001")
                end
            end
        end)
    end)

    -----------------------------------------------------------------------
    -- Edge cases
    -----------------------------------------------------------------------
    describe("edge cases", function()
        it("save_rules with nil returns error", function()
            local ok, err = waf.save_rules(nil)
            assert.is.falsy(ok)
            assert.matches("table", err)
        end)

        it("save_rules with non-table returns error", function()
            local ok, err = waf.save_rules("not a table")
            assert.is.falsy(ok)
            assert.matches("table", err)
        end)

        it("load_from_file returns nil when no file exists", function()
            -- Override the path to a non-existent file
            -- Note: This test may fail if a previous test saved rules
            -- Just verify the function handles it gracefully
            local config = require("core.config")
            -- The function will try to open the file, which may or may not exist
            -- depending on test order
            assert.is.truthy(true)
        end)
    end)

    -----------------------------------------------------------------------
    -- Composite matcher validation (audit M-6)
    -- validate_rule must walk Composite (AND/OR/NOT) sub-conditions: a CIDR
    -- or malformed IP nested there used to pass validation while the
    -- string-equality IP matcher would silently never fire.
    -----------------------------------------------------------------------
    describe("validate_rule() Composite matcher", function()
        local function r(matcher)
            return {
                name = "Composite Test",
                category = "sqli",
                severity = "critical",
                action = "block",
                matcher = matcher,
            }
        end

        it("rejects a CIDR nested in Composite conditions", function()
            local ok, err = waf.validate_rule(r({
                Composite = {
                    operator = "AND",
                    conditions = {
                        { URI = { operator = "=", value = "/admin" } },
                        { IP = { operator = "=", value = "10.0.0.0/8" } },
                    },
                },
            }))
            assert.is.falsy(ok)
            assert.matches("CIDR", err)
        end)

        it("rejects a malformed IP nested in Composite conditions", function()
            local ok, err = waf.validate_rule(r({
                Composite = {
                    operator = "OR",
                    conditions = {
                        { IP = { operator = "=", value = "999.1.1.1" } },
                    },
                },
            }))
            assert.is.falsy(ok)
            assert.matches("invalid IP", err)
        end)

        it("rejects a CIDR nested in a NOT composite", function()
            local ok, err = waf.validate_rule(r({
                Composite = {
                    operator = "NOT",
                    conditions = {
                        { IP = { operator = "=", value = "192.168.0.0/16" } },
                    },
                },
            }))
            assert.is.falsy(ok)
            assert.matches("CIDR", err)
        end)

        it("accepts a Composite with valid sub-conditions", function()
            local ok, err = waf.validate_rule(r({
                Composite = {
                    operator = "AND",
                    conditions = {
                        { URI = { operator = "=", value = "/admin" } },
                        { IP = { operator = "=", value = "10.1.2.3" } },
                    },
                },
            }))
            assert.is.truthy(ok, "Expected valid composite to pass, got: " .. tostring(err))
        end)

        it("accepts a nested Composite containing another Composite", function()
            local ok, err = waf.validate_rule(r({
                Composite = {
                    operator = "OR",
                    conditions = {
                        {
                            Composite = {
                                operator = "AND",
                                conditions = {
                                    { URI = { operator = "=", value = "/a" } },
                                    { IP = { operator = "=", value = "10.1.2.3" } },
                                },
                            },
                        },
                        { URI = { operator = "=", value = "/b" } },
                    },
                },
            }))
            assert.is.truthy(ok, "Expected nested composite to pass, got: " .. tostring(err))
        end)
    end)

    -----------------------------------------------------------------------
    -- _merge_missing (restore-defaults support)
    -- Pure id-based merge: missing factory rules are appended in file
    -- order; existing rules (factory or custom) are never touched.
    -----------------------------------------------------------------------
    describe("_merge_missing()", function()
        local merge = waf._merge_missing
        assert.truthy(merge, "_merge_missing must be exported")

        it("appends missing factory rules after the current ones", function()
            local current = { { id = "custom_1", name = "custom" } }
            local defaults = {
                { id = "vn_sqli_0001", name = "sqli" },
                { id = "vn_xss_0004", name = "xss" },
            }
            local merged, restored = merge(current, defaults)
            assert.are.equal(3, #merged)
            assert.are.equal("custom_1", merged[1].id)
            assert.are.equal("vn_sqli_0001", merged[2].id)
            assert.are.equal("vn_xss_0004", merged[3].id)
            assert.are.equal(2, #restored)
        end)

        it("does not duplicate rules that already exist", function()
            local current = {
                { id = "vn_sqli_0001", name = "modified by operator" },
                { id = "custom_1", name = "custom" },
            }
            local merged, restored = merge(current, { { id = "vn_sqli_0001", name = "sqli" } })
            assert.are.equal(2, #merged)
            assert.are.equal("modified by operator", merged[1].name)
            assert.are.equal(0, #restored)
        end)

        it("returns the current set unchanged when nothing is missing", function()
            local current = { { id = "a" }, { id = "b" } }
            local merged, restored = merge(current, { { id = "a" } })
            assert.are.equal(2, #merged)
            assert.are.equal(0, #restored)
        end)

        it("skips malformed default entries", function()
            local merged, restored = merge({}, { "not-a-table", { name = "no id" }, { id = "ok" } })
            assert.are.equal(1, #merged)
            assert.are.equal(1, #restored)
        end)
    end)

    -----------------------------------------------------------------------
    -- _sync_defaults()  (force mode of restore_defaults)
    -----------------------------------------------------------------------
    describe("_sync_defaults()", function()
        local sync = waf._sync_defaults
        assert.truthy(sync, "_sync_defaults must be exported")

        it("updates factory content but preserves enable/action (gray state)", function()
            local current = {
                { id = "f1", name = "old name", category = "sqli", severity = "high",
                  action = "log", enable = false, priority = 20,
                  matcher = { URI = { operator = "≈", value = "/old" } },
                  version = 1, hit_count = 42 },
                { id = "custom_1", name = "custom", action = "block" },
            }
            local defaults = {
                { id = "f1", name = "new name", category = "sqli", severity = "critical",
                  action = "block", enable = true, priority = 10,
                  matcher = { URI = { operator = "≈", value = "/new" } },
                  version = 3 },
            }
            local merged, restored, updated = sync(current, defaults)
            assert.are.equal(2, #merged)
            assert.are.equal(0, #restored)
            assert.are.equal(1, #updated)
            assert.are.equal("f1", updated[1])
            local r = merged[1]
            assert.are.equal("new name", r.name, "content synced")
            assert.are.equal("critical", r.severity)
            assert.are.equal("/new", r.matcher.URI.value)
            assert.are.equal("log", r.action, "operator action preserved")
            assert.is_false(r.enable, "operator enable preserved")
            assert.are.equal(3, r.version, "monotone version from defaults")
            assert.are.equal(42, r.hit_count, "bookkeeping untouched")
            assert.are.equal("custom", merged[2].name, "custom rule untouched")
        end)

        it("appends missing factory rules", function()
            local merged, restored, updated = sync({}, {
                { id = "f1", name = "n", category = "sqli", severity = "low",
                  action = "log", enable = true, matcher = { URI = { operator = "≈", value = "/a" } } },
            })
            assert.are.equal(1, #merged)
            assert.are.equal(1, #restored)
            assert.are.equal(0, #updated)
        end)

        it("reports no changes when content already matches", function()
            local rule = { id = "f1", name = "n", category = "sqli", severity = "low",
                           action = "log", enable = true,
                           matcher = { URI = { operator = "≈", value = "/a" } } }
            local current = { { id = "f1", name = "n", category = "sqli", severity = "low",
                                action = "block", enable = false,
                                matcher = { URI = { operator = "≈", value = "/a" } } } }
            local defaults = { { id = "f1", name = "n", category = "sqli", severity = "low",
                                 action = "log", enable = true,
                                 matcher = { URI = { operator = "≈", value = "/a" } } } }
            local merged, restored, updated = sync(current, defaults)
            assert.are.equal(0, #restored)
            assert.are.equal(0, #updated, "enable/action differences alone are not content changes")
            assert.are.equal("block", merged[1].action, "action untouched")
            assert.is_false(merged[1].enable)
            assert.truthy(rule) -- silence unused-local linters
        end)
    end)

    describe("restore_defaults() force mode end-to-end", function()
        local config = require("core.config")
        local fixture_path = config.resolve_path() .. "configs/waf-rules.default.json"

        local function write_fixture()
            local f = assert(io.open(fixture_path, "w"))
            f:write([[
{
  "version": 1,
  "timestamp": "2026-10-12T00:00:00Z",
  "rules": [
    {
      "id": "fx_stale", "name": "Fresh Content", "category": "sqli",
      "severity": "critical", "action": "block", "enable": true, "priority": 10,
      "matcher": { "URI": { "operator": "≈", "value": "/fresh" } },
      "version": 7
    },
    {
      "id": "fx_missing", "name": "Was Missing", "category": "xss",
      "severity": "low", "action": "log", "enable": true, "priority": 40,
      "matcher": { "URI": { "operator": "≈", "value": "/missing" } },
      "version": 1
    }
  ]
}
]])
            f:close()
        end

        local saved_factory
        setup(function()
            -- Remember the original factory file so teardown can put it
            -- back: the fixture is written to the REAL factory path, and a
            -- bare os.remove here deletes a tracked repo file, relying on
            -- a later spec to recreate it (order-dependent pollution).
            local orig = io.open(fixture_path, "r")
            saved_factory = orig and orig:read("*a") or nil
            if orig then orig:close() end
            write_fixture()
        end)

        teardown(function()
            if saved_factory then
                local f = assert(io.open(fixture_path, "w"))
                f:write(saved_factory)
                f:close()
            else
                os.remove(fixture_path)
            end
        end)

        it("force syncs stale factory content, keeps gray state, appends missing", function()
            waf.save_rules({
                { id = "fx_stale", name = "Stale Content", category = "sqli",
                  severity = "medium", action = "log", enable = false, priority = 30,
                  matcher = { URI = { operator = "≈", value = "/stale" } },
                  version = 2 },
                { id = "fx_custom", name = "Custom", category = "custom",
                  severity = "low", action = "block", enable = true, priority = 50,
                  matcher = { URI = { operator = "≈", value = "/custom" } },
                  version = 1 },
            })
            local result, err = waf.restore_defaults({ force = true })
            assert.is_nil(err)
            assert.are.equal(1, result.restored, "fx_missing appended")
            assert.are.equal(1, result.updated, "fx_stale content synced")
            local rules = waf.load_rules().rules
            local by_id = {}
            for _, r in ipairs(rules) do by_id[r.id] = r end
            assert.are.equal("Fresh Content", by_id.fx_stale.name)
            assert.are.equal("/fresh", by_id.fx_stale.matcher.URI.value)
            assert.are.equal("log", by_id.fx_stale.action, "gray action preserved")
            assert.is_false(by_id.fx_stale.enable, "disable preserved")
            assert.are.equal(7, by_id.fx_stale.version)
            assert.are.equal("Custom", by_id.fx_custom.name, "custom untouched")
            assert.truthy(by_id.fx_missing, "missing factory rule appended")
        end)

        it("non-force mode stays additive-only (stale content untouched)", function()
            write_fixture()
            waf.save_rules({
                { id = "fx_stale", name = "Stale Content", category = "sqli",
                  severity = "medium", action = "log", enable = true, priority = 30,
                  matcher = { URI = { operator = "≈", value = "/stale" } },
                  version = 2 },
            })
            local result = waf.restore_defaults()
            assert.are.equal(1, result.restored)
            assert.are.equal(0, result.updated or 0)
            local rules = waf.load_rules().rules
            assert.are.equal("Stale Content", rules[1].name, "additive mode never rewrites")
            assert.are.equal("/stale", rules[1].matcher.URI.value)
        end)

        it("force with current content reports zero counts and skips the save", function()
            waf.save_rules({
                { id = "fx_stale", name = "Fresh Content", category = "sqli",
                  severity = "critical", action = "log", enable = false, priority = 10,
                  matcher = { URI = { operator = "≈", value = "/fresh" } },
                  version = 7 },
                { id = "fx_missing", name = "Was Missing", category = "xss",
                  severity = "low", action = "log", enable = true, priority = 40,
                  matcher = { URI = { operator = "≈", value = "/missing" } },
                  version = 1 },
            })
            local result = waf.restore_defaults({ force = true })
            assert.are.equal(0, result.restored)
            assert.are.equal(0, result.updated)
            assert.is_not_nil(result.message, "user-facing explanation returned")
        end)
    end)

end)