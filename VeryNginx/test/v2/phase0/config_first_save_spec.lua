-- -*- coding: utf-8 -*-
-- First-save path tests — config.save() must succeed when no config.json
-- exists yet (fresh install / clean CI checkout): a missing current config
-- means nothing to back up, NOT a backup failure. Also pins the inverse:
-- when a config.json DOES exist, save still writes a timestamped backup
-- into configs/backups/ (P0 durable-persistence contract).
--
-- Self-contained: sets up ngx + bit stubs in setup() so they persist
-- through busted's test execution model.

local function setup_ngx()
    if not _G.ngx then _G.ngx = {} end
    local ngx = _G.ngx
    function ngx.log() end
    ngx.ERR = 5
    ngx.WARN = 6
    ngx.time = function() return 1700000000 end
    ngx.md5 = function(s) return "h_" .. tostring(s):sub(1, 8) end
    ngx.crc32_short = function(s)
        local h = 0
        if s then for i = 1, #s do h = (h * 31 + string.byte(s, i)) % 2^32 end end
        return h
    end
    ngx.shared = setmetatable({}, {
        __index = function(_, name)
            ngx._stores = ngx._stores or {}
            ngx._counters = ngx._counters or {}
            if not ngx._stores[name] then
                ngx._stores[name] = {}
                ngx._counters[name] = {}
            end
            local st = ngx._stores[name]
            local cnt = ngx._counters[name]
            return {
                get = function(_, key) return st[key] end,
                set = function(_, key, val) st[key] = val; return true end,
                add = function(_, key, val)
                    if st[key] then return false end
                    st[key] = val; return true
                end,
                incr = function(_, key, delta, init)
                    local current = st[key]
                    if current == nil then
                        current = init or 0
                    else
                        current = tonumber(current) or 0
                    end
                    local new_val = current + delta
                    st[key] = new_val
                    cnt[key] = new_val
                    return new_val
                end,
                delete = function(_, key) st[key] = nil; cnt[key] = nil end,
                expire = function() end,
                get_keys = function() local k={}; for kk in pairs(st) do k[#k+1]=kk end return k end,
            }
        end,
    })
    package.preload["bit"] = function()
        local m = {}
        function m.band(a, b)
            local r, v = 0, 1
            while a > 0 or b > 0 do
                if a % 2 == 1 and b % 2 == 1 then r = r + v end
                a, b = math.floor(a / 2), math.floor(b / 2)
                v = v * 2
            end
            return r
        end
        function m.bor(a, b)
            local r, v = 0, 1
            while a > 0 or b > 0 do
                if a % 2 == 1 or b % 2 == 1 then r = r + v end
                a, b = math.floor(a / 2), math.floor(b / 2)
                v = v * 2
            end
            return r
        end
        function m.bxor(a, b)
            local r, v = 0, 1
            while a > 0 or b > 0 do
                if a % 2 ~= b % 2 then r = r + v end
                a, b = math.floor(a / 2), math.floor(b / 2)
                v = v * 2
            end
            return r
        end
        return m
    end
end

setup_ngx()
local config = require "core.config"

local CFG = "./verynginx/configs/config.json"
local BACKUP_DIR = "./verynginx/configs/backups/"

-- Payload that passes the real validate_config (same shape the whitelist
-- publish spec uses).
local function minimal_cfg()
    return {
        version = "2.0",
        admin = {},
        matcher = {},
        rule = {},
        ip_reputation = {
            enable = false,
            threshold = 25,
            flag_duration = 600,
            window_size = 300,
            slot_size = 60,
            min_requests = 3,
            pending_ttl = 600,
            whitelist = {},
            signals = {},
        },
    }
end

describe("Config first save (no existing config.json)", function()
    local original_bytes

    setup(function()
        -- Preserve whatever runtime config.json is on disk, then remove it
        -- so the tests exercise the absent-file path.
        local f = io.open(CFG, "rb")
        if f then
            original_bytes = f:read("*a")
            f:close()
        end
        os.remove(CFG)
    end)

    teardown(function()
        if original_bytes then
            -- restore the pre-suite file exactly
            local f = assert(io.open(CFG, "wb"))
            f:write(original_bytes)
            f:close()
        end
        -- else: leave the valid config.json the suite's saves produced
    end)

    it("save() succeeds when config.json is absent (nothing to back up)", function()
        local ok, err = config.save(minimal_cfg())
        assert.is_true(ok, "first save without existing config.json: " .. tostring(err))
    end)

    it("creates a loadable config.json after the first save", function()
        local f = io.open(CFG, "rb")
        assert.is_not_nil(f, "config.json should exist after the first save")
        local content = f:read("*a")
        f:close()
        assert.is_true(content and #content > 0, "config.json should be non-empty")
        -- load_from_file returns true on success, false on any failure
        assert.is_true(config.load_from_file(), "reload after first save should succeed")
    end)

    it("still writes a timestamped backup when config.json EXISTS", function()
        local ok, err = config.save(minimal_cfg())
        assert.is_true(ok, "save with existing config.json: " .. tostring(err))
        -- ngx.time is stubbed to 1700000000, so the backup name is deterministic
        local bpath = BACKUP_DIR .. "config.1700000000.json"
        local f = io.open(bpath, "rb")
        assert.is_not_nil(f, "timestamped backup " .. bpath .. " should exist")
        local b = f:read("*a")
        f:close()
        assert.is_true(b and #b > 0, "backup should be non-empty")
    end)
end)
