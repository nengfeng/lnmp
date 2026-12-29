-- -*- coding: utf-8 -*-
-- @Date    : 2026-12-23
-- @Disc    : Per-host rule scoping. A rule's optional `hosts` list limits it
--            to requests whose Host matches an exact hostname or a leading
--            "*.domain" wildcard. No regex / CIDR semantics: validation
--            rejects metacharacters so matching stays predictable.

local _M = {}

local function normalize(pattern)
    pattern = tostring(pattern):lower()
    -- Host header names may include a trailing root dot ("example.com.").
    -- Rules should not depend on whether the client/user wrote it.
    if #pattern > 1 and pattern:sub(-1) == "." then
        pattern = pattern:sub(1, -2)
    end
    if pattern:sub(1, 2) == "*." then
        return "wild", pattern:sub(3)
    end
    return "exact", pattern
end

-- matches(hosts, host) -> boolean
-- Absent/empty hosts means "all hosts".
function _M.matches(hosts, host)
    if type(hosts) ~= "table" or #hosts == 0 then return true end
    local _, host_name = normalize(host or "")
    for _, pattern in ipairs(hosts) do
        local kind, value = normalize(pattern)
        if kind == "exact" then
            if value == host_name then return true end
        elseif value ~= "" and #host_name > #value + 1
            and host_name:sub(-#value) == value
            and host_name:sub(-#value - 1, -#value - 1) == "." then
            -- require the dot before the suffix so *.example.com does NOT
            -- match badexample.com
            return true
        end
    end
    return false
end

-- validate(hosts) -> true | false, err
local function valid_bare_hostname(bare)
    if type(bare) ~= "string" or bare == "" or #bare > 253 then return false end
    -- No empty labels (a..b), leading/trailing dots (a.b.) or leading hyphens.
    if bare:sub(1, 1) == "." or bare:sub(-1) == "." or bare:find("..", 1, true) then
        return false
    end
    for label in bare:gmatch("[^.]+") do
        if #label == 0 or #label > 63 then return false end
        if label:sub(1, 1) == "-" or label:sub(-1) == "-" then return false end
        if not label:match("^[A-Za-z0-9-]+$") then return false end
    end
    return true
end

function _M.validate(hosts)
    if hosts == nil then return true end
    if type(hosts) ~= "table" then
        return false, "hosts must be an array of host patterns"
    end
    local count = 0
    for i, h in ipairs(hosts) do
        if type(h) ~= "string" or h == "" then
            return false, "hosts[" .. i .. "] must be a non-empty string"
        end
        if #h > 253 then
            return false, "hosts[" .. i .. "] is too long (max 253)"
        end
        local bare = h
        if #bare > 1 and bare:sub(-1) == "." then
            bare = bare:sub(1, -2)
        end
        local wild = false
        if bare:sub(1, 2) == "*." then
            wild = true
            bare = bare:sub(3)
            -- Wildcards need at least two labels (no "*.com", "*.").
            if not bare:find(".", 1, true) then
                return false, "hosts[" .. i
                    .. "]: wildcard requires a multi-label domain"
            end
        elseif bare:find("*", 1, true) then
            return false, "hosts[" .. i
                .. "]: only leading *.domain wildcards are allowed"
        end
        if not valid_bare_hostname(bare) then
            return false, "hosts[" .. i
                .. "]: only exact hostnames or *.domain allowed"
        end
        if wild and #bare > 253 then
            return false, "hosts[" .. i .. "] is too long (max 253)"
        end
        count = count + 1
    end
    if count == 0 then
        return false, "hosts must contain at least one pattern"
    end
    return true
end

return _M
