-- -*- coding: utf-8 -*-
-- core.cidr behaviour pin (audit P2-28):
-- parse_ipv4 / ip_in_cidr / match_any — the shared implementation behind the
-- crawler range list and ip_reputation's allow-list path. Malformed entries
-- must degrade to "no match" (never raise on the request path); IPv4-only.

local cidr = require "core.cidr"

describe("core.cidr.parse_ipv4", function()
    it("parses a valid IPv4 to its 32-bit value", function()
        assert.are.equal(0x7f000001, cidr.parse_ipv4("127.0.0.1"))
        assert.are.equal(0x0a000001, cidr.parse_ipv4("10.0.0.1"))
        assert.are.equal(0xffffffff, cidr.parse_ipv4("255.255.255.255"))
        assert.are.equal(0, cidr.parse_ipv4("0.0.0.0"))
    end)

    it("rejects malformed / non-IPv4 input with nil", function()
        -- out-of-range octets: 127.0.0.256 numerically aliases into
        -- 127.0.1.0/24 (an allow-list hole), so it must be rejected, not
        -- reinterpreted.
        assert.is_nil(cidr.parse_ipv4("127.0.0.256"))
        assert.is_nil(cidr.parse_ipv4("256.0.0.1"))
        assert.is_nil(cidr.parse_ipv4("1.2.3"))
        assert.is_nil(cidr.parse_ipv4("1.2.3.4/24"))
        assert.is_nil(cidr.parse_ipv4("ab.cd.ef.gh"))
        assert.is_nil(cidr.parse_ipv4(""))
        assert.is_nil(cidr.parse_ipv4("1.2.3.4.5"))
        assert.is_nil(cidr.parse_ipv4("::1"))
    end)
end)

describe("core.cidr.ip_in_cidr", function()
    it("matches exact address as /32", function()
        assert.is_true(cidr.ip_in_cidr("10.0.0.1", "10.0.0.1"))
        assert.is_true(cidr.ip_in_cidr("8.8.8.8", "8.8.8.8/32"))
    end)

    it("matches in-range addresses", function()
        assert.is_true(cidr.ip_in_cidr("10.1.2.3", "10.0.0.0/8"))
        assert.is_true(cidr.ip_in_cidr("192.168.1.99", "192.168.1.0/24"))
        assert.is_true(cidr.ip_in_cidr("172.16.0.1", "172.16.0.0/12"))
        assert.is_true(cidr.ip_in_cidr("1.2.3.4", "0.0.0.0/0"))
    end)

    it("rejects out-of-range addresses", function()
        assert.is_false(cidr.ip_in_cidr("11.0.0.1", "10.0.0.0/8"))
        assert.is_false(cidr.ip_in_cidr("192.168.2.1", "192.168.1.0/24"))
        assert.is_false(cidr.ip_in_cidr("172.32.0.1", "172.16.0.0/12"))
        assert.is_false(cidr.ip_in_cidr("255.255.255.255", "192.168.1.0/24"))
    end)

    it("degrades to false (no raise) for malformed input", function()
        assert.is_false(cidr.ip_in_cidr("not-an-ip", "10.0.0.0/8"))
        assert.is_false(cidr.ip_in_cidr("10.0.0.1", "not-a-cidr"))
        assert.is_false(cidr.ip_in_cidr("10.0.0.1", "10.0.0.0/33"))
        assert.is_false(cidr.ip_in_cidr("10.0.0.1", "10.0.0.1/8x"))
        assert.is_false(cidr.ip_in_cidr("10.0.0.1", ""))
    end)
end)

describe("core.cidr.match_any", function()
    local list = { "10.1.2.3", "192.168.0.0/16", "172.16.5.5" }

    it("returns false when the list is not a table", function()
        assert.is_false(cidr.match_any("10.1.2.3", nil))
        assert.is_false(cidr.match_any("10.1.2.3", "10.1.2.3"))
    end)

    it("returns false for an unparseable IP even with a valid list", function()
        assert.is_false(cidr.match_any("999.1.1.1", list))
        assert.is_false(cidr.match_any("::1", list))
    end)

    it("matches a bare-IP entry and a CIDR entry", function()
        assert.is_true(cidr.match_any("10.1.2.3", list))
        assert.is_true(cidr.match_any("192.168.42.7", list))
    end)

    it("skips malformed list entries instead of raising", function()
        assert.is_true(cidr.match_any("172.16.5.5", { "garbage", "172.16.5.5" }))
        assert.is_true(cidr.match_any("172.16.5.5", { 42, "172.16.5.5" }))
    end)

    it("returns false when nothing matches", function()
        assert.is_false(cidr.match_any("8.8.8.8", list))
        assert.is_false(cidr.match_any("10.1.2.3", {}))
    end)
end)
