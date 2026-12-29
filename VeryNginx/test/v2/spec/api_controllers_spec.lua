-- -*- coding: utf-8 -*-
-- audit P2-28: behaviour pin for the three top-level API controllers that
-- never had a direct spec (all eleven api/controllers/* do, in phase0).
-- They are thin passthroughs, so the pin is the passthrough contract:
--   * status:  payload shape (JSON) + the runtime connection counters
--   * metrics: prometheus content type + sample pass-through
--   * summary: period forwarded (host never), bucket mapping, empty-dict
--              form, and cross-host URI aggregation via the real
--              core.statistics.report().

package.loaded["api.status_controller"] = nil
package.loaded["api.metrics_controller"] = nil
package.loaded["api.summary_controller"] = nil

local dkjson = require "dkjson"
local status_c = require "api.status_controller"
local metrics_c = require "api.metrics_controller"
local summary_c = require "api.summary_controller"
local metrics = require "core.metrics"

local CONN_KEYS = { "connections_active", "connections_reading",
                    "connections_writing", "connections_waiting" }

describe("api.status_controller.status", function()
    local saved = {}

    setup(function()
        for _, k in ipairs(CONN_KEYS) do saved[k] = ngx.var[k] end
    end)
    teardown(function()
        for _, k in ipairs(CONN_KEYS) do ngx.var[k] = saved[k] end
    end)

    it("returns encoded JSON with the runtime shape", function()
        ngx.var.connections_active = 7
        ngx.var.connections_reading = 1
        ngx.var.connections_writing = 2
        ngx.var.connections_waiting = 3
        local ok, info = pcall(dkjson.decode, status_c.status())
        assert.is_true(ok)
        assert.equal("success", info.ret)
        assert.is_number(info.time)
        assert.equal(7, info.connections_active)
        assert.equal(1, info.connections_reading)
        assert.equal(2, info.connections_writing)
        assert.equal(3, info.connections_waiting)
        assert.equal("2.0", info.config_version)
    end)

    it("leaves unset connection counters out of the payload (JSON null)", function()
        for _, k in ipairs(CONN_KEYS) do ngx.var[k] = nil end
        local ok, info = pcall(dkjson.decode, status_c.status())
        assert.is_true(ok)
        assert.is_nil(info.connections_active)
        -- the non-var fields survive regardless
        assert.equal("success", info.ret)
    end)
end)

describe("api.metrics_controller.export", function()
    setup(function()
        ngx.shared.metrics:flush_all()
        ngx.shared.vn_locks:flush_all()
    end)
    teardown(function()
        ngx.shared.metrics:flush_all()
        ngx.shared.vn_locks:flush_all()
        ngx.header["Content-Type"] = nil
    end)

    it("sets the prometheus content type and an empty body when nothing recorded", function()
        assert.equal("", metrics_c.export())
        assert.equal("text/plain; version=0.0.4", ngx.header["Content-Type"])
    end)

    it("passes recorded samples through verbatim (unique name: the worker-local\nindex cache makes a re-write after a flush skip the index entry)", function()
        metrics.incr("vn_api_spec_counter", 5)
        local body = metrics_c.export()
        assert.truthy(body:find("vn_api_spec_counter 5", 1, true))
        assert.truthy(body:find("# TYPE vn_api_spec_counter", 1, true))
    end)
end)

describe("api.summary_controller.report", function()
    local stat

    setup(function()
        stat = ngx.shared.statistics
        stat:flush_all()
    end)
    teardown(function()
        stat:flush_all()
    end)

    -- seed the dict in the exact layout core.statistics.report() reads:
    --   hosts:<bucket>            -> JSON array of hosts
    --   index:<bucket>:<host>    -> JSON array of uris
    --   <bucket>:<host>:<uri>:count / :bytes / :time / :status_<code>
    local function seed(bucket, host, uri, count, bytes, time, code, code_count)
        local hosts = dkjson.decode(stat:get("hosts:" .. bucket) or "[]")
        local has = false
        for _, h in ipairs(hosts) do
            if h == host then has = true end
        end
        if not has then
            table.insert(hosts, host)
            stat:set("hosts:" .. bucket, dkjson.encode(hosts))
        end
        local index = dkjson.decode(stat:get("index:" .. bucket .. ":" .. host) or "[]")
        local uhas = false
        for _, u in ipairs(index) do
            if u == uri then uhas = true end
        end
        if not uhas then
            table.insert(index, uri)
            stat:set("index:" .. bucket .. ":" .. host, dkjson.encode(index))
        end
        local key = bucket .. ":" .. host .. ":" .. uri
        stat:set(key .. ":count", count)
        stat:set(key .. ":bytes", bytes)
        stat:set(key .. ":time", time)
        if code then
            stat:set(key .. ":status_" .. code, code_count)
        end
    end

    it("forwards only the period to core.statistics.report, never a host", function()
        local captured
        local saved_loaded = package.loaded["core.statistics"]
        package.loaded["core.statistics"] = {
            report = function(period, host)
                captured = { period = period, host = host }
                return "sentinel"
            end,
        }
        package.loaded["api.summary_controller"] = nil
        local fresh = require "api.summary_controller"
        assert.equal("sentinel", fresh.report("medium"))
        assert.equal("medium", captured.period)
        assert.is_nil(captured.host)
        -- restore the real module (AGENTS: preload/loaded fakes must not
        -- poison later specs); a re-require of the controller would pick
        -- up whatever core.statistics is loaded next.
        package.loaded["api.summary_controller"] = nil
        package.loaded["core.statistics"] = saved_loaded
    end)

    it("reports an empty array when the statistics dict has no traffic", function()
        -- core.statistics.report encodes an empty report table; dkjson
        -- renders an empty table as an array, not an object.
        assert.equal("[]", summary_c.report("short"))
    end)

    it("maps period to buckets, aggregates one URI across hosts, rounds time to ms", function()
        seed("1m", "ex.com", "/a", 2, 100, 0.5, "200", 2)
        seed("1m", "ex.org", "/a", 1, 50, 0.25)
        seed("all", "ex.com", "/a", 9, 900, 1)
        seed("5m", "ex.com", "/a", 4, 40, 0.1)

        local r1m = dkjson.decode(summary_c.report("short"))
        -- 2 + 1 summed across hosts (the report must aggregate, not
        -- overwrite, when the same URI is seen under multiple hosts)
        assert.equal(3, r1m["/a"].count)
        assert.equal(150, r1m["/a"].bytes)
        -- 0.75s total -> millisecond rounding is a no-op here, but pin it
        assert.equal(0.75, r1m["/a"].time)
        assert.equal(2, r1m["/a"].status["200"])

        local rall = dkjson.decode(summary_c.report("long"))
        assert.equal(9, rall["/a"].count)

        local r5m = dkjson.decode(summary_c.report("medium"))
        assert.equal(4, r5m["/a"].count)

        -- an unknown period must not 404 the shape: it falls back to the
        -- 1m bucket like the nil/short case
        assert.equal(3, dkjson.decode(summary_c.report("bogus"))["/a"].count)
    end)
end)
