-- -*- coding: utf-8 -*-
-- audit P2-28: behaviour pin for core.hmac's availability contract.
--
-- The module binds its backend ONCE at require time (ngx.hmac_sha256 if
-- present, else an FFI fallback, else nil). spec_helper provides a
-- deterministic ngx.hmac_sha256 stub, so the default load is the "available"
-- branch; the "unavailable" branch is exercised by re-requiring the module
-- with the global removed. Real crypto correctness (OpenSSL HMAC) is out of
-- scope here — it is validated in-nginx by the ja4 golden gate and the
-- session/HMAC e2e paths.

local orig_hmac = ngx.hmac_sha256

describe("core.hmac (available backend, from spec_helper stub)", function()
    local hmac

    setup(function()
        package.loaded["core.hmac"] = nil
        ngx.hmac_sha256 = orig_hmac
        hmac = require "core.hmac"
    end)

    teardown(function()
        package.loaded["core.hmac"] = nil
        ngx.hmac_sha256 = orig_hmac
    end)

    it("wraps the backend without altering bytes", function()
        local sig, err = hmac.hmac_sha256("key", "data")
        assert.is_nil(err)
        assert.equal(orig_hmac("key", "data"), sig)
    end)

    it("returns two values (sig, err) with err nil on success", function()
        local sig, err = hmac.hmac_sha256("k", "d")
        assert.is_string(sig)
        assert.is_nil(err)
    end)
end)

describe("core.hmac (unavailable backend: no ngx global, no FFI)", function()
    local hmac

    setup(function()
        package.loaded["core.hmac"] = nil
        ngx.hmac_sha256 = nil
        hmac = require "core.hmac"
    end)

    teardown(function()
        package.loaded["core.hmac"] = nil
        ngx.hmac_sha256 = orig_hmac
    end)

    it("reports the unavailability as a structured error, not a raise", function()
        local sig, err = hmac.hmac_sha256("key", "data")
        assert.is_nil(sig)
        assert.equal("HMAC-SHA256 not available", err)
    end)
end)
