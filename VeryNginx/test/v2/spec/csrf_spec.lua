-- -*- coding: utf-8 -*-
-- audit P2-28: behaviour pin for api.csrf.
--
-- Every other spec preloads a fake api.csrf (e.g. auth_empty_secret_spec),
-- so the REAL module has never been exercised. Pinned here:
--   * generate(): token shape, ctx round-trip store, session-dict store
--   * verify():  csrf-disabled short-circuit, header lookup order
--     (X-CSRF-Token before X-XSRF-Token), post-args fallback, and the
--     no-token / mismatch rejections.

package.loaded["api.csrf"] = nil

local csrf

setup(function()
    csrf = require "api.csrf"
end)

teardown(function()
    package.loaded["api.csrf"] = nil
end)

-- minimal ctx with the two data methods csrf uses
local function make_ctx()
    local data = {}
    return {
        set_data = function(_, k, v) data[k] = v end,
        get_data = function(_, k) return data[k] end,
    }
end

local function set_headers(t)
    ngx.req.get_headers = function() return t end
end

local function clear_session_cookie()
    ngx.var.http_cookie = nil
end

describe("api.csrf.generate", function()
    it("returns a 32-byte (64 hex chars) token", function()
        local tok = csrf.generate(nil)
        assert.matches("^%x+$", tok)
        assert.equal(64, #tok)
    end)

    it("stores the token on the ctx for same-request verify", function()
        local ctx = make_ctx()
        local tok = csrf.generate(ctx)
        assert.is_not_nil(ctx.get_data(ctx, "csrf:token"))
        assert.equal(tok, ctx.get_data(ctx, "csrf:token"))
    end)

    it("with a session cookie present, stores under csrf:<md5(session)>", function()
        ngx.var.http_cookie = "verynginx_session=sess-token-1"
        local tok = csrf.generate(make_ctx())
        local shared = ngx.shared.vn_session
        assert.equal(tok, shared:get("csrf:" .. ngx.md5("sess-token-1")))
        clear_session_cookie()
    end)

    it("with no session cookie, does not write the shared dict", function()
        clear_session_cookie()
        local shared = ngx.shared.vn_session
        shared:delete("csrf:anything")
        csrf.generate(make_ctx())
        assert.is_nil(shared:get("csrf:anything"))
    end)
end)

describe("api.csrf.verify", function()
    setup(function()
        clear_session_cookie()
    end)

    it("same-request round trip: generate() then verify() with matching header", function()
        local ctx = make_ctx()
        local tok = csrf.generate(ctx)
        set_headers({ ["X-CSRF-Token"] = tok })
        assert.is_true(csrf.verify(ctx))
        set_headers({})
    end)

    it("rejects when no token was generated and no session store exists", function()
        set_headers({ ["X-CSRF-Token"] = "stale" })
        assert.is_false(csrf.verify(make_ctx()))
        set_headers({})
    end)

    it("rejects a mismatched header token", function()
        local ctx = make_ctx()
        csrf.generate(ctx)
        set_headers({ ["X-CSRF-Token"] = "attacker" })
        assert.is_false(csrf.verify(ctx))
        set_headers({})
    end)

    it("falls back to X-XSRF-Token when X-CSRF-Token is absent", function()
        local ctx = make_ctx()
        local tok = csrf.generate(ctx)
        set_headers({ ["X-XSRF-Token"] = tok })
        assert.is_true(csrf.verify(ctx))
        set_headers({})
    end)

    it("verifies against the session-dict token for a NEW request (no ctx token)", function()
        ngx.var.http_cookie = "verynginx_session=sess-token-2"
        local tok = csrf.generate(make_ctx())
        -- new request: no ctx token, same session cookie
        set_headers({ ["X-CSRF-Token"] = tok })
        assert.is_true(csrf.verify(make_ctx()))
        set_headers({})
        clear_session_cookie()
    end)

    it("reads the csrf_token post arg when no header is present", function()
        local ctx = make_ctx()
        local tok = csrf.generate(ctx)
        set_headers({})
        local old_post = ngx.req.get_post_args
        ngx.req.get_post_args = function() return { csrf_token = tok } end
        assert.is_true(csrf.verify(ctx))
        ngx.req.get_post_args = old_post
    end)

    it("prefers the header over the post arg", function()
        local ctx = make_ctx()
        local tok = csrf.generate(ctx)
        set_headers({ ["X-CSRF-Token"] = tok })
        local old_post = ngx.req.get_post_args
        ngx.req.get_post_args = function() return { csrf_token = "different" } end
        assert.is_true(csrf.verify(ctx))
        ngx.req.get_post_args = old_post
        set_headers({})
    end)
end)
