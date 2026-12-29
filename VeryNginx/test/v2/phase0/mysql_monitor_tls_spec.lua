-- -*- coding: utf-8 -*-
-- mysql_monitor: connect-option mapping, including TLS.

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

local mm = require "core.mysql_monitor"

describe("mysql_monitor connect options", function()
    it("uses a Unix socket without TLS", function()
        local opts = mm._build_connect_opts({ user = "u", password = "p", socket = "/tmp/mysql.sock" })
        assert.are.equal("/tmp/mysql.sock", opts.path)
        assert.is_nil(opts.ssl)
    end)

    it("defaults to localhost plaintext TCP", function()
        local opts = mm._build_connect_opts({ user = "u", password = "p" })
        assert.are.equal("127.0.0.1", opts.host)
        assert.are.equal(3306, opts.port)
        assert.is_nil(opts.ssl)
    end)

    it("maps ssl=1 to TLS with chain verification", function()
        local opts = mm._build_connect_opts({ user = "u", password = "p", host = "db.example.com", ssl = "1" })
        assert.is_true(opts.ssl)
        assert.is_true(opts.ssl_verify)
    end)

    it("maps ssl_mode=REQUIRED to TLS without verification", function()
        local opts = mm._build_connect_opts({ user = "u", password = "p", ssl_mode = "REQUIRED" })
        assert.is_true(opts.ssl)
        assert.is_false(opts.ssl_verify)
    end)

    it("maps ssl_mode=VERIFY_CA to TLS with verification", function()
        local opts = mm._build_connect_opts({ user = "u", password = "p", ssl_mode = "VERIFY_CA" })
        assert.is_true(opts.ssl)
        assert.is_true(opts.ssl_verify)
    end)

    it("honours ssl_verify=0 even with ssl=1", function()
        local opts = mm._build_connect_opts({ user = "u", password = "p", ssl = "1", ssl_verify = "0" })
        assert.is_true(opts.ssl)
        assert.is_false(opts.ssl_verify)
    end)

    it("ssl_mode=DISABLED wins over ssl=1", function()
        local opts = mm._build_connect_opts({
            user = "u", password = "p", host = "db.example.com",
            ssl = "1", ssl_mode = "DISABLED",
        })
        assert.is_nil(opts.ssl)
        assert.is_nil(opts.ssl_verify)
    end)

    it("never downgrades explicit VERIFY_CA / VERIFY_IDENTITY via ssl_verify=0", function()
        for _, mode in ipairs({ "VERIFY_CA", "VERIFY_IDENTITY" }) do
            local opts = mm._build_connect_opts({
                user = "u", password = "p", host = "db.example.com",
                ssl_mode = mode, ssl_verify = "0",
            })
            assert.is_true(opts.ssl)
            assert.is_true(opts.ssl_verify, mode .. " must keep verification")
        end
    end)

    it("maps VERIFY_IDENTITY to server_name hostname verification", function()
        local opts = mm._build_connect_opts({
            user = "u", password = "p", host = "db.example.com",
            ssl_mode = "VERIFY_IDENTITY",
        })
        assert.is_true(opts.ssl)
        assert.is_true(opts.ssl_verify)
        assert.are.equal("db.example.com", opts.ssl_server_name)
    end)

    it("VERIFY_CA does not request hostname verification", function()
        local opts = mm._build_connect_opts({
            user = "u", password = "p", host = "db.example.com",
            ssl_mode = "VERIFY_CA",
        })
        assert.is_true(opts.ssl_verify)
        assert.is_nil(opts.ssl_server_name)
    end)

    it("accepts hyphenated MySQL option-file keys", function()
        os.execute("mkdir -p /tmp/opencode")
        local path = "/tmp/opencode/mysql-monitor-" .. tostring(os.time())
            .. "-" .. tostring(math.random(1000000)) .. ".cnf"
        local f = assert(io.open(path, "w"))
        f:write("[client]\nuser=monitor\npassword=p\nhost=db.example.com\n"
            .. "ssl-mode=VERIFY_IDENTITY\nssl-verify=0\n")
        f:close()
        local creds, err = mm._read_credentials(path)
        os.remove(path)
        assert.truthy(creds, tostring(err))
        assert.are.equal("VERIFY_IDENTITY", creds.ssl_mode)
        assert.are.equal("0", creds.ssl_verify)
        local opts = mm._build_connect_opts(creds)
        assert.is_true(opts.ssl)
        assert.is_true(opts.ssl_verify)
        assert.are.equal("db.example.com", opts.ssl_server_name)
    end)

    it("resty.mysql passes ssl_server_name to sslhandshake", function()
        local f = assert(io.open("verynginx/resty/mysql.lua", "r"))
        local body = f:read("*a")
        f:close()
        assert.truthy(body:find(
            "sock:sslhandshake(false, self.ssl_server_name, self.ssl_verify)",
            1, true))
        assert.truthy(body:find("self.ssl_server_name = opts.ssl_server_name",
            1, true))
    end)
end)
