-- -*- coding: utf-8 -*-
-- @Date    : 2026-06-24
-- @Author  : VeryNginx v2
-- @Disc    : config controller - config get/set, status, metrics, summary, csrf, audit, export/import

local _M = {}

local json = require "dkjson"
local audit = require "core.audit"
local helpers = require "api.helpers"

local function config_conflict_response(message)
    ngx.status = 409
    return json.encode({ ret = "failed", message = message or "config_changed" })
end

--- POST /config - update config
local function handle_set_config()
    -- Rate limit config saves
    local rl = require "api.rate_limit"
    if not rl.allow("config_save:" .. (ngx.var.remote_addr or ""), 30, 60) then
        ngx.status = 429
        return json.encode({ ret = "failed", message = "too many requests" })
    end

    -- Limit request body size to prevent memory exhaustion (DoS)
    local cl = tonumber(ngx.var.content_length) or 0
    if cl > 1048576 then
        ngx.status = 413
        return json.encode({ ret = "failed", message = "request body too large (max 1MB)" })
    end

    ngx.req.read_body()
    local content_type = ngx.var.content_type or ""
    local raw_body = ngx.req.get_body_data()
    if not raw_body or raw_body == "" then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "request body required" })
    end

    local new_config

    -- Support both JSON body and form-encoded + base64
    if content_type:lower():find("application/json", 1, true) then
        -- dkjson raises on malformed JSON: without the pcall a bad body
        -- 500s via the dispatch handler instead of reaching the 400 below.
        local ok, decoded = pcall(json.decode, raw_body)
        if ok then new_config = decoded end
    else
        local args = ngx.req.get_post_args()
        if args and args.config then
            local decoded = ngx.decode_base64(args.config)
            if decoded then
                local unescaped = ngx.unescape_uri(decoded)
                local ok2, parsed = pcall(json.decode, unescaped)
                if ok2 then new_config = parsed end
            end
        end
    end

    if not new_config then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "invalid config" })
    end

    local expected_version = helpers.requested_config_version()
    local ok, err = require("core.config").save(new_config, {
        expected_version = expected_version,
    })
    if not ok then
        if err == "config_changed" then
            return config_conflict_response(err)
        end
        ngx.status = 400
        return json.encode({ ret = "failed", message = err })
    end

    return json.encode({ ret = "success" })
end

--- GET /status - return runtime status
local function handle_get_status()
    local status_info = {
        ret = "success",
        time = ngx.now(),
        connections_active = ngx.var.connections_active,
        connections_reading = ngx.var.connections_reading,
        connections_writing = ngx.var.connections_writing,
        connections_waiting = ngx.var.connections_waiting,
    }
    return json.encode(status_info)
end

--- GET /metrics - return Prometheus metrics
local function handle_get_metrics()
    ngx.header["Content-Type"] = "text/plain; version=0.0.4"
    return require("core.metrics").export_prometheus()
end

--- GET /summary - return request statistics
local function handle_get_summary()
    local args = ngx.req.get_uri_args()
    local stats = require "core.statistics"
    local host = args.host
    if host ~= nil and host ~= "" and not stats.valid_host_param(host) then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "invalid host" })
    end
    return stats.report(args.type or "short", host)
end

--- GET /csrf - return a CSRF token (stored in session for later verification)
local function handle_get_csrf()
    local ctx = ngx.ctx.vn_ctx
    if not ctx then
        ngx.status = 500
        return json.encode({ ret = "failed", message = "no request context" })
    end
    local csrf = require "api.csrf"
    local token = csrf.generate(ctx)
    return json.encode({ ret = "success", csrf_token = token })
end

--- GET /config - sanitize config dump (remove password hashes, session secret)
local function handle_get_config()
    local config_mod = require("core.config")
    local raw = config_mod.report()
    -- Opaque version of the config currently in force. The dashboard sends it
    -- back so a full-config write based on a stale GET is refused instead of
    -- silently reverting a concurrent edit. A header (rather than a field in
    -- the JSON body) keeps the hash out of the config object the editor
    -- round-trips and saves.
    --
    -- The version carrier is the CUSTOM header `X-Config-Hash`, not the
    -- standard `If-Match`: on this nginx (1.30.7) the not-modified
    -- response filter evaluates a specific If-Match value against the
    -- response ETag for 200 answers, and POST /config's success reply
    -- carries no ETag, so even a correct If-Match save would come back
    -- 412 to the client. A custom header is not evaluated by nginx and
    -- reaches the controller intact. `ETag` is set too, for standard
    -- caching semantics, but clients echo `X-Config-Hash`.
    local version = config_mod.current_hash()
    if version and version ~= "" then
        ngx.header["ETag"] = '"' .. version .. '"'
        ngx.header["X-Config-Hash"] = version
        ngx.header["Cache-Control"] = "no-store"
    end
    local ok, decoded = pcall(json.decode, raw)
    if ok and decoded then
        for _, a in ipairs(type(decoded.admin) == "table" and decoded.admin or {}) do
            if type(a) == "table" then
                a.password = nil
                a.password_hash = "(redacted)"
            end
        end
        -- Only emit the sentinel for a field that is actually set: a
        -- round-tripped GET must be byte-stable, so an unset
        -- session_secret stays absent (an unconditional sentinel would
        -- leak the literal "(redacted)" into the next save when the
        -- stored value is empty and backfill is skipped).
        if type(decoded.security) == "table"
                and decoded.security.session_secret ~= nil
                and decoded.security.session_secret ~= "" then
            decoded.security.session_secret = "(redacted)"
        end
        helpers.redact_geoip_credentials(decoded.geoip)
    end
    if ok then
        -- Deterministic response bytes: sorted-key canonical JSON, so the
        -- body no longer shuffles with each save's table parse layout.
        return config_mod.canonical_json(decoded)
    end
    return json.encode({ ret = "failed", message = "config unavailable" })
end

--- GET /config/export - download config.json (sanitized: no password hashes, no session secret)
local function handle_export_config()
    local path = require("core.config").resolve_path() .. "configs/config.json"
    local f = io.open(path, "r")
    if not f then
        ngx.status = 500
        return json.encode({ ret = "failed", message = "config file not found" })
    end
    local content = f:read("*all")
    f:close()
    local ok, decoded = pcall(json.decode, content)
    if ok and decoded then
        for _, a in ipairs(type(decoded.admin) == "table" and decoded.admin or {}) do
            if type(a) == "table" then
                a.password = nil
                a.password_hash = "(redacted)"
            end
        end
        -- Only emit the sentinel for a field that is actually set: a
        -- round-tripped GET must be byte-stable, so an unset
        -- session_secret stays absent (an unconditional sentinel would
        -- leak the literal "(redacted)" into the next save when the
        -- stored value is empty and backfill is skipped).
        if type(decoded.security) == "table"
                and decoded.security.session_secret ~= nil
                and decoded.security.session_secret ~= "" then
            decoded.security.session_secret = "(redacted)"
        end
        helpers.redact_geoip_credentials(decoded.geoip)
    end
    if ok then
        content = require("core.config").canonical_json(decoded)
    else
        ngx.status = 500
        content = json.encode({ ret = "failed", message = "invalid config JSON; nothing exported" })
    end
    ngx.header["content-type"] = "application/json; charset=utf-8"
    ngx.header["content-disposition"] = 'attachment; filename="config.json"'
    return content
end

--- POST /config/import - upload config.json
local function handle_import_config()
    local cl = tonumber(ngx.var.content_length) or 0
    if cl > 1048576 then
        ngx.status = 413
        return json.encode({ ret = "failed", message = "request body too large" })
    end
    ngx.req.read_body()
    local raw = ngx.req.get_body_data()
    if not raw or raw == "" then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "body required" })
    end
    local ok, parsed = pcall(json.decode, raw)
    if not ok then
        ngx.status = 400
        return json.encode({ ret = "failed", message = "invalid json" })
    end
    local expected_version = helpers.requested_config_version()
    local ok2, err = require("core.config").save(parsed, {
        expected_version = expected_version,
    })
    if not ok2 then
        if err == "config_changed" then
            return config_conflict_response(err)
        end
        ngx.status = 400
        return json.encode({ ret = "failed", message = tostring(err) })
    end
    return json.encode({ ret = "success" })
end

--- GET /audit - recent audit log entries
local function handle_get_audit()
    local limit = tonumber(ngx.var.arg_limit) or 200
    if limit > 1000 then limit = 1000 end
    local user_filter = ngx.var.arg_user
    local action_filter = ngx.var.arg_action
    local action_prefix = ngx.var.arg_action_prefix
    -- Whitelist: only alphanumeric, underscore, dot allowed for prefix
    if action_prefix and action_prefix ~= "" then
        if not action_prefix:match("^[a-zA-Z0-9_%.]+$") then
            ngx.status = 400
            return json.encode({ ret = "failed", message = "invalid action_prefix" })
        end
    end
    local since_ts = tonumber(ngx.var.arg_since)
    local until_ts = tonumber(ngx.var.arg_until)
    local entries = audit.get_filtered(user_filter, action_filter, action_prefix, since_ts, until_ts, limit)
    return json.encode({ ret = "success", data = entries })
end

local function handle_get_version()
    local ver = require "core.version"
    return json.encode({ ret = "success", data = { version = ver.get(), commit = ver.commit() } })
end

--- GET /dicts - shared-dict occupancy and what is in them
--
-- Separate from /metrics on purpose. That gauge is collected once a minute by
-- worker 0 and has been observed reporting two mutually exclusive states
-- eleven minutes apart — one of which claimed vn_config was empty while the
-- rules were demonstrably running. Reading capacity() and free_space() here,
-- per request, gives a figure that cannot go stale between collections, and
-- the namespace sample answers the question a watermark cannot: not "how
-- full" but "full of what".
local function handle_get_dicts()
    local diag = require "core.dict_diag"
    local args = ngx.req.get_uri_args()
    local out = { ret = "success", data = diag.snapshot_all() }
    -- ?probe=1 adds the write test. Separate from the default because it
    -- writes: a snapshot is free to serve, a probe is not.
    if args.probe == "1" then
        out.probe = diag.probe_all()
    end
    return json.encode(out)
end

function _M.register(api)
    api.register("GET", "/config", handle_get_config, true)
    api.register("POST", "/config", handle_set_config, true)
    api.register("GET", "/status", handle_get_status, true)
    -- auth ON: the payload carries per-IP reputation labels, rule hit rates
    -- and capacity figures — recon material an unauthenticated peer can mine.
    api.register("GET", "/metrics", handle_get_metrics, true)
    api.register("GET", "/summary", handle_get_summary, true)
    api.register("GET", "/csrf", handle_get_csrf, true)
    api.register("GET", "/audit", handle_get_audit, true)
    api.register("GET", "/config/export", handle_export_config, true)
    api.register("POST", "/config/import", handle_import_config, true)
    api.register("GET", "/version", handle_get_version, true)
    api.register("GET", "/dicts", handle_get_dicts, true)
end

return _M
