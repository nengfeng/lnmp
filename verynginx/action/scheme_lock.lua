-- -*- coding: utf-8 -*-
-- @Date    : 2026-06-24
-- @Author  : VeryNginx v2
-- @Disc    : scheme lock action - enforce HTTP/HTTPS scheme

local _M = {}

local config = require "core.config"
local matcher = require "matcher.init"

--- Run scheme lock: if rule matches, redirect to the target scheme.
function _M.run(ctx)
    local rules = config.rule.scheme_lock
    if not rules then
        return
    end

    for _, rule in ipairs(rules) do
        if rule.enable == false then
            goto continue
        end

        local matcher_def = matcher.resolve(rule)
        if not matcher_def then
            goto continue
        end

        if matcher.test(matcher_def, ctx) then
            local target_scheme = rule.scheme
            local current_scheme = ctx.request.scheme

            if target_scheme and target_scheme ~= current_scheme then
                -- Only admin-controlled hosts are trusted for the redirect
                -- target. With none available, redirect relatively so the
                -- browser stays on the current origin (open-redirect safe).
                local safe_host = ctx:get_safe_host()
                local prefix = safe_host and (target_scheme .. "://" .. safe_host) or ""
                local target_url
                local raw = ngx.var.request_uri
                if type(raw) == "string" and raw:sub(1, 1) == "/" then
                    -- Normal relative request line: preserves the original
                    -- (percent-)encoding and already carries the query string.
                    -- Using the normalized ngx.var.uri here would silently
                    -- rewrite %2F etc., changing the user's URL on every
                    -- scheme-lock redirect.
                    target_url = prefix .. raw
                else
                    -- Absolute-form request line (GET http://x/ ...) or empty:
                    -- never trust its host into a Location header. Fall back
                    -- to the normalized URI (nginx resolves absolute-form to
                    -- the bare path), appending the raw query string.
                    target_url = prefix .. ctx.request.uri
                    if ngx.var.query_string and ngx.var.query_string ~= "" then
                        target_url = target_url .. "?" .. ngx.var.query_string
                    end
                end
                ctx.set_action(ctx, "redirect", {
                    url = target_url,
                    code = rule.code or 301
                })
                return
            end
        end
        ::continue::
    end
end

return _M