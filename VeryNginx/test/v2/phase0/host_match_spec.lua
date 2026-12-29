-- -*- coding: utf-8 -*-
-- core.host_match: per-host rule scoping (exact + *.domain).

local hm = require "core.host_match"

describe("core.host_match", function()
    it("applies to all hosts when the list is absent/empty", function()
        assert.is_true(hm.matches(nil, "a.example.com"))
        assert.is_true(hm.matches({}, "a.example.com"))
    end)

    it("matches exact hosts case-insensitively", function()
        assert.is_true(hm.matches({ "Example.COM" }, "example.com"))
        assert.is_false(hm.matches({ "example.com" }, "a.example.com"))
    end)

    it("matches *.domain subdomains but not the apex or a bare suffix", function()
        local hosts = { "*.example.com" }
        assert.is_true(hm.matches(hosts, "a.example.com"))
        assert.is_true(hm.matches(hosts, "a.b.example.com"))
        assert.is_false(hm.matches(hosts, "example.com"))
        assert.is_false(hm.matches(hosts, "badexample.com"))
    end)

    it("validate accepts exact and wildcard patterns", function()
        local ok, err = hm.validate({ "example.com", "*.example.com" })
        assert.is_true(ok, tostring(err))
    end)

    it("normalizes trailing root dots on both patterns and request hosts", function()
        assert.is_true(hm.matches({ "example.com" }, "example.com."))
        assert.is_true(hm.matches({ "example.com." }, "example.com"))
        assert.is_true(hm.matches({ "*.example.com" }, "a.example.com."))
        assert.is_true(hm.matches({ "*.example.com." }, "a.example.com"))
        assert.is_false(hm.matches({ "*.example.com" }, "a.example.com.."))
        assert.is_true(hm.validate({ "example.com.", "*.example.com." }))
    end)

    it("validate rejects malformed host labels and wildcard shapes", function()
        assert.is_false(hm.validate({ "a..com" }))
        assert.is_false(hm.validate({ ".example.com" }))
        assert.is_false(hm.validate({ "-bad.example.com" }))
        assert.is_false(hm.validate({ "bad-.example.com" }))
        assert.is_false(hm.validate({ "exa_mple.com" }))
        assert.is_false(hm.validate({ "*.*.example.com" }))
        assert.is_false(hm.validate({ "*.com" }))
        assert.is_false(hm.validate({ "a." .. string.rep("b", 64) .. ".com" }))
    end)

    it("validate rejects non-array, empty, regex and over-long patterns", function()
        assert.is_false(hm.validate("example.com"))
        assert.is_false(hm.validate({}))
        assert.is_false(hm.validate({ "" }))
        assert.is_false(hm.validate({ "a.*.com" }))
        assert.is_false(hm.validate({ string.rep("a", 254) }))
    end)
end)
