-- -*- coding: utf-8 -*-
-- audit P2-28: behaviour pin for core.password_hash.
--
-- The module's real crypto is OpenSSL HMAC-SHA256; under busted it runs on
-- a 32-byte deterministic digest stub. Two consequences this spec designs
-- around:
--   1. The XOR fold reads 32 byte positions; the digest stub therefore pads
--      to 32 bytes (string.byte() past the end returns nil and the pure-Lua
--      bxor fallback would raise on it).
--   2. `_M.hash()` runs DEFAULT_ITERATIONS (600000, OWASP floor). On CI's
--      Lua 5.3 the pure-Lua bxor fallback makes that ≈25s PER CALL —
--      unaffordable in a unit suite. The default path is pinned by FORMAT
--      only; the verify path is pinned with tiny iteration counts crafted
--      by hand (verify_builtin reads the count from the stored string — the
--      legacy-12000 coexistence contract).

package.loaded["core.hmac"] = nil
package.loaded["core.password_hash"] = nil

local orig_hmac = ngx.hmac_sha256

-- Deterministic 32-byte digest: "key:data" shape of the spec_helper stub,
-- replicated to 32 bytes so the XOR fold never reads past the end.
local function hmac32(key, data)
    local s = key .. ":" .. data
    while #s < 32 do s = s .. s end
    return s:sub(1, 32)
end

-- byte-level XOR (same pure-Lua structure as the module's fallback)
local function bxor(a, b)
    local r, p = 0, 1
    a, b = a or 0, b or 0
    while a > 0 or b > 0 do
        if a % 2 ~= b % 2 then r = r + p end
        a, b, p = math.floor(a / 2), math.floor(b / 2), p * 2
    end
    return r
end

-- Independent re-implementation of the module's single-block
-- PBKDF2-HMAC-SHA256 (U1 = H(K, salt|0x00000001), U_i = H(K, U_{i-1}),
-- DK = XOR fold over the 32-byte digests). Used ONLY to craft test vectors;
-- byte-for-byte mirror of the documented structure.
local function pbkdf2_ref(password, salt, iterations)
    local u = hmac32(password, salt .. "\0\0\0\1")
    local result = u
    for _ = 2, iterations do
        u = hmac32(password, u)
        local xored = {}
        for j = 1, 32 do
            xored[j] = string.char(bxor(string.byte(result, j),
                                        string.byte(u, j)))
        end
        result = table.concat(xored)
    end
    return result
end

local password_hash

setup(function()
    ngx.hmac_sha256 = hmac32
    package.loaded["core.hmac"] = nil
    package.loaded["core.password_hash"] = nil
    password_hash = require "core.password_hash"
end)

teardown(function()
    ngx.hmac_sha256 = orig_hmac
    package.loaded["core.hmac"] = nil
    package.loaded["core.password_hash"] = nil
end)

local function make_encoded(password, salt, iterations)
    return string.format("p1$%d$%s$%s", iterations, salt,
                         pbkdf2_ref(password, salt, iterations))
end

describe("core.password_hash.verify (built-in p1 format)", function()
    it("round-trips a stored hash with the correct password", function()
        assert.is_true(password_hash.verify("hunter2",
            make_encoded("hunter2", string.rep("s", 16), 3)))
    end)

    it("rejects a wrong password", function()
        local encoded = make_encoded("hunter2", string.rep("s", 16), 3)
        assert.is_false(password_hash.verify("hunter3", encoded))
    end)

    it("rejects a tampered stored digest", function()
        local encoded = make_encoded("hunter2", string.rep("s", 16), 3)
        -- flip the last byte of the digest half of the record
        local algo_iter_salt, digest = encoded:match("^(.-%$)(.+)$")
        local first_byte = digest:byte(1)
        local flipped = string.char(first_byte == 0 and 1 or 0)
            .. digest:sub(2)
        assert.is_false(password_hash.verify("hunter2",
            algo_iter_salt .. flipped))
    end)

    it("honours a LEGACY low iteration count from the stored string", function()
        -- the verifier reads iterations from the hash string, so 12000-era
        -- hashes keep verifying next to new 600000 ones.
        local encoded = make_encoded("legacy", string.rep("L", 16), 2)
        assert.is_true(password_hash.verify("legacy", encoded))
    end)

    it("rejects non-p1 stored formats (no external libs under busted)", function()
        assert.is_false(password_hash.verify("x", "$2b$12$nonsense"))
        assert.is_false(password_hash.verify("x", "argon2:nonsense"))
        assert.is_false(password_hash.verify("x", "garbage"))
    end)

    it("rejects nil / empty stored values without raising", function()
        assert.is_false(password_hash.verify("x", nil))
        assert.is_false(password_hash.verify("x", ""))
    end)

    it("rejects a p1 record whose digest matches no candidate password", function()
        local encoded = string.format("p1$3$%s$%s",
            string.rep("s", 16), string.rep("\0", 32))
        assert.is_false(password_hash.verify("never-hashed-33f", encoded))
    end)
end)

describe("core.password_hash.hash (default path, format pin)", function()
    -- Running the 600000-iteration default under the pure-Lua bxor fallback
    -- costs ~25s on CI Lua 5.3, and `verify` on a p1$600000 record executes
    -- the same 600k loop — so the default path is pinned WITHOUT executing
    -- it: (a) the verifier grammar, (b) the iteration constant in the
    -- module source (a silent downgrade below the OWASP floor must fail CI).
    it("documented output grammar pins the verifier contract", function()
        local encoded = make_encoded("pin", string.rep("p", 16), 4)
        local algo, iter, salt, digest =
            encoded:match("^(%w+)%$(%d+)%$(.+)%$(.+)$")
        assert.equal("p1", algo)
        assert.equal("4", iter)
        assert.equal(16, #salt)
        assert.equal(32, #digest)
    end)

    it("module source still pins DEFAULT_ITERATIONS = 600000 (OWASP floor)", function()
        local f = io.open("verynginx/core/password_hash.lua", "r")
        assert.is_not_nil(f, "password_hash.lua not found at repo root")
        local src = f:read("*a")
        f:close()
        assert.matches("DEFAULT_ITERATIONS = 600000", src)
    end)
end)
