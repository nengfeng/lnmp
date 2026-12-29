-- @Disc: Composite matcher (AND/OR/NOT) - Phase 2 implementation
local _M = {}
local matcher = require "matcher.init"
function _M.test(condition, ctx)
    local op = condition.operator
    local sub = condition.conditions
    -- An empty Composite cannot match anything. Returning true here made an
    -- empty AND (or an unknown operator) a match-all condition, so a rule
    -- built from a half-filled template blocked every request.
    if type(sub) ~= "table" or #sub == 0 then return false end
    if op == "AND" then
        for _, m in ipairs(sub) do
            if not matcher.test(m, ctx) then return false end
        end
        return true
    elseif op == "OR" then
        for _, m in ipairs(sub) do
            if matcher.test(m, ctx) then return true end
        end
        return false
    elseif op == "NOT" then
        -- NOT means "none of the conditions match". The old code only
        -- inspected sub[1] and silently ignored any extra conditions.
        for _, m in ipairs(sub) do
            if matcher.test(m, ctx) then return false end
        end
        return true
    end
    -- Unknown / typo'd operator (e.g. "and", "ANDD", nil): fail safe to
    -- "match nothing". A match-all fall-through here turned one misspelled
    -- operator in a block rule into a site-wide 403 (or in a frequency rule,
    -- a global 429 storm). The empty-conditions guard above already handles
    -- the no-conditions case; this covers non-empty conditions with a bad op.
    return false
end
return _M