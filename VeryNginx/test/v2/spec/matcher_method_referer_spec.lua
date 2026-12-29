-- -*- coding: utf-8 -*-
-- audit P2-28: dedicated behaviour pins for the two matcher leaves that
-- matcher_spec never covered: method and referer. Both are thin wrappers
-- over matcher.compare — the interesting contract is which ctx field they
-- read and how nil referer degrades to "".

local method = require "matcher.method"
local referer = require "matcher.referer"

describe("matcher.method", function()
    it("matches an exact method with =", function()
        local ctx = { request = { method = "POST" } }
        assert.is_true(method.test({ operator = "=", value = "POST" }, ctx))
        assert.is_false(method.test({ operator = "=", value = "GET" }, ctx))
    end)

    it("= is strict equality (no case folding in compare.match)", function()
        local ctx = { request = { method = "POST" } }
        assert.is_false(method.test({ operator = "=", value = "post" }, ctx))
        assert.is_false(method.test({ operator = "=", value = nil }, ctx))
    end)

    it("wildcard operator matches any method", function()
        local ctx = { request = { method = "PATCH" } }
        assert.is_true(method.test({ operator = "*", value = "whatever" }, ctx))
    end)

    it("regex operator works on the method string", function()
        local ctx = { request = { method = "POST" } }
        assert.is_true(method.test({ operator = "≈", value = "^P.*$" }, ctx))
        assert.is_false(method.test({ operator = "≈", value = "^G.*$" }, ctx))
        assert.is_true(method.test({ operator = "!≈", value = "^G.*$" }, ctx))
    end)

    it("unknown operator never matches", function()
        local ctx = { request = { method = "GET" } }
        assert.is_false(method.test({ operator = "~", value = "GET" }, ctx))
    end)
end)

describe("matcher.referer", function()
    it("matches an exact referer with =", function()
        local ctx = { request = { referer = "https://example.com/page" } }
        assert.is_true(referer.test({ operator = "=", value = "https://example.com/page" }, ctx))
        assert.is_false(referer.test({ operator = "=", value = "https://evil.com" }, ctx))
    end)

    it("regex operator matches substring patterns", function()
        local ctx = { request = { referer = "https://example.com/page?x=1" } }
        assert.is_true(referer.test({ operator = "≈", value = "example%.com" }, ctx))
        assert.is_false(referer.test({ operator = "≈", value = "example%.org" }, ctx))
    end)

    it("nil referer degrades to empty string: = against '' matches, non-empty never does", function()
        local ctx = { request = {} }
        assert.is_true(referer.test({ operator = "=", value = "" }, ctx))
        assert.is_false(referer.test({ operator = "=", value = "https://any" }, ctx))
        assert.is_false(referer.test({ operator = "≈", value = "x" }, ctx))
        assert.is_true(referer.test({ operator = "!≈", value = "x" }, ctx))
    end)

    it("wildcard matches even when referer is absent", function()
        local ctx = { request = {} }
        assert.is_true(referer.test({ operator = "*", value = "anything" }, ctx))
    end)
end)
