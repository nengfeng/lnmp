-- -*- coding: utf-8 -*-
-- @Date    : 2026-06-25
-- @Author  : VeryNginx v2
-- @Disc    : GeoIP database auto-updater — periodic download + atomic replace

local _M = {}

local geoip = require "core.geoip"
local audit = require "core.audit"
local config = require "core.config"
local random = require "core.random"
local dict_guard = require "core.dict_guard"
local fs = require "core.fs"

local SHARED_DICT = "vn_config"
local LOCK_KEY = "geoip_update_lock"
local ETAG_KEY = "geoip_remote_etag"
local LAST_CHECK_KEY = "geoip_last_check"
local LAST_UPDATE_KEY = "geoip_last_update"
local LAST_SOURCE_KEY = "geoip_last_source"

-- Probe <path> with libmaxminddb directly (MMDB_open + MMDB_strerror).
-- validate_mmdb's tail marker cannot tell a file libmaxminddb can actually
-- parse from a v2ray-format build that passes the marker but fails
-- MMDB_open — and the probe must run BEFORE the download replaces the live
-- database.
-- @return true (openable) | false, err (rejected) | nil (cannot probe here:
--   ffi or the library is unavailable; the reload path remains the authority)
local function probe_mmdb_openable(path)
    local ok, verdict, err = pcall(function()
        local ffi = require "ffi"
        local mmmod = require "resty.maxminddb"
        if not mmmod.MAXMINDDB_CANDIDATES or not mmmod.mmdb_strerror then
            return nil
        end
        local lib
        for _, name in ipairs(mmmod.MAXMINDDB_CANDIDATES) do
            local okl, l = pcall(ffi.load, name)
            if okl and l then
                lib = l
                break
            end
        end
        if not lib then
            return nil
        end
        local mmdb = ffi.new("MMDB_s")
        local rc = lib.MMDB_open(path, 0, mmdb)
        if rc == 0 then
            lib.MMDB_close(mmdb)
            return true
        end
        return false, mmmod.mmdb_strerror(lib, rc)
    end)
    if not ok then
        -- A probe crash (cdef mismatch etc.) must not fail the update; the
        -- reload path stays the authority.
        ngx.log(ngx.WARN, "geoip: mmdb probe unavailable: ", tostring(verdict))
        return nil
    end
    if verdict == true then return true end
    if verdict == false then return false, err end
    return nil
end

-- Ensure a directory exists, creating all parent directories as needed.
-- core.fs tries lfs, then ffi, then mkdir -p, so a host without the LuaJIT
-- lfs binding (only a Lua 5.3 lfs.so) still gets the directory created.
local function ensure_dir(path)
    if not path or path == "" then return end
    fs.mkdir_p(path, 493)  -- 0755
end

-- Community mirrors that host MMDB-compatible files (no API key required)
-- Ordered by speed/accessibility from testing
-- P3TERX provides official MaxMind GeoLite2-City database (full coverage, ~66MB)
-- Loyalsoldier provides community Country database (v2ray routing, ~10MB)
-- GitHub raw URLs are served via Fastly CDN (global edge nodes)
local MIRRORS = {
    "https://raw.githubusercontent.com/P3TERX/GeoLite.mmdb/download/GeoLite2-City.mmdb",
    "https://raw.githubusercontent.com/Loyalsoldier/geoip/release/Country.mmdb",
    "https://github.com/Loyalsoldier/geoip/releases/latest/download/Country.mmdb",
}

-- Validate MMDB file (tail-marker check shared with geoip.reload()).
-- The actual MMDB_open (probe_mmdb_openable) is the authority for format
-- compatibility; this catches HTML/JSON/CDN error pages saved under a
-- .mmdb name. Single source of truth: core/geoip.lua _M.validate_mmdb.
local function validate_mmdb(path)
    return geoip.validate_mmdb(path)
end

-- Follow up to MAX_REDIRECTS Location hops. lua-resty-http's request_uri
-- (vendored 0.17.2) does NOT follow redirects, and GitHub's
-- releases/latest/download endpoints always answer
-- 302 -> github.com/releases/download/... -> release-assets CDN, so the
-- previous plain request_uri call reported "HTTP 302" and every such
-- mirror was treated as dead.
local MAX_REDIRECTS = 5

-- Resolve a Location header value against the URL that produced it.
-- Absolute http(s) URLs pass through; scheme-relative (//host/...),
-- root-relative (/path) and relative references are resolved against the
-- base. Anything we cannot resolve to http/https returns nil — the caller
-- then fails the hop instead of requesting a bogus URL.
-- Exported as _M._resolve_redirect for unit tests.
local function resolve_redirect(base, loc)
    if type(loc) ~= "string" or loc == "" then return nil end
    if loc:match("^https?://") then return loc end
    local scheme, hostport = base:match("^(https?)://([^/]+)")
    if not scheme then return nil end
    if loc:match("^//") then return scheme .. ":" .. loc end
    if loc:match("^/") then return scheme .. "://" .. hostport .. loc end
    local dir = base:gsub("[^/]*$", "")
    return dir .. loc
end
-- Exported as _M._resolve_redirect for unit tests.
_M._resolve_redirect = resolve_redirect

-- Shared HTTP request helper with bounded redirect following. A fresh
-- connection per hop (request_uri handles its own connect/close), so hops
-- may legitimately change host (github.com -> release-assets CDN).
-- @return res, nil, final_url  |  nil, err, last_requested_url
local function request_follow(url, opts)
    opts = opts or {}
    local ok_http, http = pcall(require, "resty.http")
    if not ok_http then
        return nil, "resty.http not available (required for secure download)", url
    end
    local current = url
    for _ = 0, MAX_REDIRECTS do
        local httpc = http.new()
        httpc:set_timeout(opts.timeout_ms or 30000)
        local res, err = httpc:request_uri(current, {
            method = opts.method or "GET",
            ssl_verify = opts.ssl_verify,
            headers = opts.headers,
        })
        if not res then
            return nil, err, current
        end
        local loc = res.headers and (res.headers["Location"] or res.headers["location"])
        if res.status >= 300 and res.status < 400 and loc then
            local nxt = resolve_redirect(current, loc)
            if not nxt then
                return nil, "HTTP " .. res.status .. " with unresolvable Location", current
            end
            current = nxt
        else
            return res, nil, current
        end
    end
    return nil, "too many redirects (> " .. MAX_REDIRECTS .. ")", current
end

-- Download file from URL (resty.http only — curl fallback removed to prevent command injection)
local function download_file(url, dest, timeout)
    -- 60s default (was 30): the City mirror is 50+ MB and a slow link
    -- legitimately needs longer than half a minute.
    timeout = timeout or 60
    -- Ensure parent directory exists
    ensure_dir(dest:match("^(.-)/[^/]+$"))
    -- TLS verification stays ON by default; config.geoip.tls_verify=false is
    -- an explicit operator escape hatch (no CA bundle on the box). Note the
    -- library cannot take a CA path — verification uses the worker process
    -- OpenSSL default store, which install-lnmp.sh wires up by injecting
    -- `env SSL_CERT_FILE=<bundle>;` into nginx.conf.
    local cfg_ok, cfg_mod = pcall(require, "core.config")
    local tls_verify = true
    if cfg_ok and cfg_mod and cfg_mod.geoip and cfg_mod.geoip.tls_verify == false then
        tls_verify = false
    end
    local res, err = request_follow(url, {
        method = "GET",
        ssl_verify = tls_verify,
        headers = { ["User-Agent"] = "VeryNginx-GeoIP-Updater/2.0" },
        timeout_ms = timeout * 1000,
    })
    if not res then return false, "download failed: " .. tostring(err) end
    if res.status ~= 200 then return false, "HTTP " .. res.status end
    -- Unique 0600 temp + chmod 0644 before rename: a crashed/killed download
    -- never leaves a 0666 file behind and concurrent attempts cannot share a
    -- fixed .tmp path.
    local ok, werr = fs.write_atomic(dest, res.body or "", 420)  -- 0644
    if not ok then return false, "cannot write: " .. tostring(werr) end
    return true
end
-- Exported as _M._download_file for unit tests (redirect behaviour).
_M._download_file = download_file

-- Get remote ETag via HEAD request (resty.http only). Follows redirects
-- too: the GitHub release endpoints 302 exactly like the GET path, and the
-- ETag must come from the FINAL response.
local function get_remote_etag(url)
    local cfg_ok, cfg_mod = pcall(require, "core.config")
    local tls_verify = true
    if cfg_ok and cfg_mod and cfg_mod.geoip and cfg_mod.geoip.tls_verify == false then
        tls_verify = false
    end
    local res, err = request_follow(url, {
        method = "HEAD",
        ssl_verify = tls_verify,
        headers = { ["User-Agent"] = "VeryNginx-GeoIP-Updater/2.0" },
        timeout_ms = 10000,
    })
    if not res then return nil, err end
    return res.headers["ETag"] or res.headers["Last-Modified"]
end
-- Exported as _M._get_remote_etag for unit tests.
_M._get_remote_etag = get_remote_etag

-- Acquire update lock. Token = random bytes (NOT ngx.time(): same-second
-- callers were indistinguishable). Stored module-locally so release_lock()
-- can verify ownership before deleting — an expired lock that another worker
-- re-acquired must never be deleted by the stale holder (AGENTS.md §12.2),
-- otherwise two workers download into the same .mmdb concurrently and the
-- database corrupts.
local lock_token = nil

local function acquire_lock(ttl)
    local shared = ngx.shared[SHARED_DICT]
    if not shared then return true end
    local token = random.bytes(8)
    local ok, _ = shared:add(LOCK_KEY, token, ttl or 300)
    if ok then
        lock_token = token
    end
    return ok
end

-- Release update lock (only if we still own it)
local function release_lock()
    local shared = ngx.shared[SHARED_DICT]
    if not shared then
        lock_token = nil
        return
    end
    if lock_token and shared:get(LOCK_KEY) == lock_token then
        shared:delete(LOCK_KEY)
    end
    lock_token = nil
end

-- Get update configuration
local function get_update_config()
    local cfg = config.geoip or {}
    return {
        auto_update = cfg.auto_update ~= false,
        interval_hours = cfg.update_interval_hours or 168,
        update_url = cfg.update_url,
        cdn_url = cfg.cdn_url,
        use_cdn = cfg.use_cdn == true,
        geodb_path = cfg.geodb_path,
    }
end

-- Known-dead legacy default: the npm package ships ONLY the .gz variant, so
-- the bare .mmdb URL has always 404'd. Configs saved while this was the
-- schema default carry it forever (normalize only fills MISSING keys), so
-- filter it instead of letting one dead URL fail the whole update.
local DEAD_URLS = {
    "https://cdn.jsdelivr.net/npm/geolite2-city@latest/GeoLite2-City.mmdb",
}

--- Build the ordered candidate URL list for one update round.
-- Order: MaxMind official (when a license key is set) -> user-configured
-- URLs -> built-in community mirrors ALWAYS appended as the last resort.
-- Before this function existed, a non-empty cdn_url/update_url EXCLUDED the
-- mirrors entirely, so one dead configured URL (e.g. the legacy jsdelivr
-- default, which 404s) failed every update forever.
-- Exported as _M._build_url_list for unit tests.
local function build_url_list(ucfg, license_key)
    local urls = {}
    local seen = {}
    local function add(u)
        if not u or u == "" or seen[u] then return end
        for _, dead in ipairs(DEAD_URLS) do
            if u == dead then return end
        end
        seen[u] = true
        urls[#urls + 1] = u
    end
    -- The MaxMind official endpoint requires the license_key query param.
    -- This yields a genuine MaxMind DB readable by libmaxminddb, unlike the
    -- v2ray-format community mirrors.
    if license_key and license_key ~= "" and license_key ~= "(redacted)" then
        add("https://download.maxmind.com/app/geoip_download"
            .. "?edition_id=geolite2-city"
            .. "&license_key=" .. license_key
            .. "&suffix=mmdb")
    end
    -- cdn_url (a mirror selector in the UI) and update_url (a custom direct
    -- link) both apply whenever set. use_cdn is intentionally NOT consulted:
    -- the dashboard keeps the toggle and the mirror dropdown independent, and
    -- gating here would silently drop a selected mirror when the toggle is
    -- off (the toggle itself remains display-only dead config — see AGENTS).
    add(ucfg.cdn_url)
    add(ucfg.update_url)
    for _, m in ipairs(MIRRORS) do
        add(m)
    end
    return urls
end
_M._build_url_list = build_url_list

-- Check if update is due
local function is_update_due(interval_hours, force)
    if force then return true end
    local shared = ngx.shared[SHARED_DICT]
    if not shared then return true end
    local last_check = tonumber(shared:get(LAST_CHECK_KEY) or 0)
    return (ngx.time() - last_check) >= (interval_hours * 3600)
end

-- Perform update check and download
function _M.check_update(force)
    -- Pre-flight: deps check
    local ok_deps, deps_err = pcall(require, "resty.http")
    if not ok_deps then
        return false, "lua-resty-http not available: " .. tostring(deps_err), 500
    end

    local ucfg = get_update_config()
    if not ucfg.auto_update then return false, "auto_update disabled" end
    if not is_update_due(ucfg.interval_hours, force) then return false, "not due yet" end

    -- Auto-detect fallback: an empty geodb_path (operator never set it in the
    -- dashboard) has nowhere to land the download. Derive the same
    -- prefix/geoip/GeoLite2-City.mmdb that core/init.lua uses at startup.
    -- Use config.resolve_path() (MODULE_ROOT, stable at load time) instead of
    -- debug.getinfo stack-frame matching, which gives the wrong result when
    -- this function is called from another module's context.
    if not ucfg.geodb_path or ucfg.geodb_path == "" then
        local prefix = config.resolve_path()
        ucfg.geodb_path = prefix .. "geoip/GeoLite2-City.mmdb"
        ngx.log(ngx.WARN, "geoip_updater: geodb_path empty, auto-detecting ", ucfg.geodb_path)
    end

    -- Update last check time
    local shared = ngx.shared[SHARED_DICT]
    if shared then dict_guard.set(shared, "geoip.check", LAST_CHECK_KEY, ngx.time()) end

    -- Acquire lock
    if not acquire_lock() then return false, "update already in progress" end

    -- Run update logic, capture all return values
    local results = { pcall(function()
        local geodb_path = ucfg.geodb_path
        local cfg = config.geoip or {}

        -- Ensure parent directory exists
        ensure_dir(geodb_path:match("^(.-)/[^/]+$"))

        -- Candidate list: official (if licensed) -> user-configured ->
        -- community mirrors ALWAYS appended (a dead configured URL must not
        -- exclude them — that bug made every update fail while the legacy
        -- jsdelivr default was in effect).
        local urls = build_url_list(ucfg, cfg.license_key)

        local errs = {}
        local success = false
        local result_msg = ""
        local result_status = 502
        -- Record one mirror's failure. The dashboard used to surface ONLY
        -- the last mirror's error, hiding why the earlier mirrors failed
        -- (their WARN logs never reach a crit-level error_log) — collect
        -- every failure into the final message instead.
        local function fail_mirror(msg)
            errs[#errs + 1] = msg
            ngx.log(ngx.WARN, "geoip: ", msg)
        end
        for i, url in ipairs(urls) do
            -- Check remote ETag
            local remote_etag = get_remote_etag(url)
            if shared and remote_etag then
                local local_etag = shared:get(ETAG_KEY)
                if local_etag and local_etag == remote_etag then
                    result_msg = "already up to date"
                    result_status = 200
                    break
                end
            end

            -- Download to a per-attempt temp file (never a shared fixed name)
            local tmp_path = geodb_path .. ".tmp." .. random.hex(8)
            local dl_ok, dl_err = download_file(url, tmp_path)
            if not dl_ok then
                fail_mirror("mirror " .. i .. " (" .. url .. "): " .. dl_err)
                goto next_mirror
            end

            -- Validate MMDB magic
            local valid, valid_err = validate_mmdb(tmp_path)
            if not valid then
                os.remove(tmp_path)
                fail_mirror("mirror " .. i .. " invalid file: " .. valid_err)
                goto next_mirror
            end

            -- Openability gate: reject files the local libmaxminddb cannot
            -- open BEFORE they replace the live DB (the tail-marker check
            -- passes for v2ray-format builds that MMDB_open then rejects).
            local gate_ok, gate_err = probe_mmdb_openable(tmp_path)
            if gate_ok == false then
                os.remove(tmp_path)
                fail_mirror("mirror " .. i .. " rejected by libmaxminddb: " .. tostring(gate_err))
                goto next_mirror
            end

            -- Atomic replace with rollback: keep the previous DB around so a
            -- reload failure does not leave an unloadable database installed
            -- while the update still reports success (that exact sequence is
            -- how an installed machine ended up with a DB that could not
            -- open at all).
            local prev_path = geodb_path .. ".prev"
            os.remove(prev_path)
            local had_prev = os.rename(geodb_path, prev_path)
            local rename_ok, rename_err = os.rename(tmp_path, geodb_path)
            if not rename_ok then
                os.remove(tmp_path)
                if had_prev then os.rename(prev_path, geodb_path) end
                fail_mirror("rename failed: " .. tostring(rename_err))
                goto next_mirror
            end

            -- Reload GeoIP DB; on failure roll back to the previous file and
            -- report the update as FAILED (it used to report success with an
            -- unloadable DB installed).
            local reload_ok, reload_err = geoip.reload()
            if not reload_ok then
                os.remove(geodb_path)
                if had_prev then
                    os.rename(prev_path, geodb_path)
                    pcall(function() geoip.reload() end)
                end
                fail_mirror("mirror " .. i .. " replaced DB but reload failed (rolled back): "
                    .. tostring(reload_err))
                goto next_mirror
            end
            os.remove(prev_path)

            -- Update tracking
            if shared then
                dict_guard.set(shared, "geoip.update", ETAG_KEY, remote_etag or "")
                dict_guard.set(shared, "geoip.update", LAST_UPDATE_KEY, ngx.time())
                dict_guard.set(shared, "geoip.update", LAST_SOURCE_KEY, url)
            end

            audit.log("geoip_auto_updated", "url=" .. url, "-")
            success = true
            result_msg = "updated successfully from mirror " .. i
            result_status = 200
            do break end -- break must be last statement; wrap in do/end block

            ::next_mirror::
        end

        if success then
            return true, result_msg, result_status
        end
        local why = (#errs > 0) and table.concat(errs, "; ") or "no URLs configured"
        return false, (result_msg ~= "" and result_msg) or ("all mirrors failed: " .. why), result_status
    end) }

    release_lock()

    -- Parse pcall results: { ok, val1, val2, val3, ... }
    local ok = table.remove(results, 1) -- first element is pcall success flag
    if not ok then
        -- pcall caught an error; results[1] is the error message
        return false, tostring(results[1] or "unknown error"), 500
    end
    -- pcall succeeded; results contains the inner function's return values
    local success = results[1]
    local message = results[2]
    local status = results[3]
    return success or false, tostring(message or ""), status or 200
end

-- Get updater status
function _M.get_status()
    local ucfg = get_update_config()
    local shared = ngx.shared[SHARED_DICT] or {}
    local status = {
        auto_update = ucfg.auto_update,
        interval_hours = ucfg.interval_hours,
        use_cdn = ucfg.use_cdn,
        geodb_path = ucfg.geodb_path,
        last_check = tonumber(shared:get(LAST_CHECK_KEY) or 0),
        last_update = tonumber(shared:get(LAST_UPDATE_KEY) or 0),
        last_source = shared:get(LAST_SOURCE_KEY) or "",
        remote_etag = shared:get(ETAG_KEY) or "",
    }
    -- Merge with DB file info (path, available, size, mtime)
    local db_info = geoip.get_status()
    for k, v in pairs(db_info) do status[k] = v end
    return status
end

-- Initialize auto-update timer (worker 0 only)
function _M.init()
    local ucfg = get_update_config()
    if not ucfg.auto_update then return end
    if ngx.worker.id() ~= 0 then return end

    local interval = math.max(ucfg.interval_hours * 3600, 3600)
    local ok, err = ngx.timer.every(interval, function()
        _M.check_update(false)
    end)
    if not ok then
        ngx.log(ngx.ERR, "geoip_updater: failed to start timer: ", err)
    end
end

return _M
