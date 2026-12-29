-- -*- coding: utf-8 -*-
-- @Date    : 2026-06-25
-- @Author  : VeryNginx v2
-- @Disc    : GeoIP lookup module (MaxMind DB via lua-resty-maxminddb)

local _M = {}

local config = require "core.config"
local dict_guard = require "core.dict_guard"
local fs = require "core.fs"

-- Load maxminddb module lazily (may not be installed)
local maxminddb
local maxminddb_require_err
do
    local ok, mod = pcall(require, "resty.maxminddb")
    if ok then
        maxminddb = mod
    else
        -- Never swallow this: the module is plain Lua shipped with the tree,
        -- so a failure here means "module not found" (broken deploy), a cdef
        -- conflict, or a syntax error — each needs a DIFFERENT remedy, and
        -- caching the nil forever turned every lookup into an opaque
        -- "maxminddb not installed".
        maxminddb_require_err = tostring(mod)
        ngx.log(ngx.ERR, "geoip: loading resty.maxminddb failed: ", maxminddb_require_err)
    end
end

--- Fetch the resty.maxminddb module, retrying the require when the
--- module-load failed earlier (e.g. before a fix was deployed). The module
--- is plain Lua and always present in a deployed tree, so a failure is
--- environmental and re-probing is cheap.
local function get_maxminddb()
    if maxminddb then return maxminddb end
    -- LuaJIT caches a FAILED require as a sentinel in package.loaded, and
    -- every subsequent require then raises 'loop or previous error' instead
    -- of the original reason. Clear the sentinel so the retry re-runs the
    -- real loader: it either succeeds (transient cause, e.g. a file replaced
    -- mid-deploy) or surfaces the ORIGINAL error again.
    pcall(function() package.loaded["resty.maxminddb"] = nil end)
    local ok, mod = pcall(require, "resty.maxminddb")
    if ok then
        maxminddb = mod
        maxminddb_require_err = nil
        return mod
    end
    maxminddb_require_err = tostring(mod)
    ngx.log(ngx.ERR, "geoip: loading resty.maxminddb failed: ", maxminddb_require_err)
    return nil, maxminddb_require_err
end

local _db = nil
local _geodb_path = nil
-- Negative cache: once a (re)load fails (DB missing/corrupt), do not retry the
-- expensive open + WARN log on every request. The data plane calls lookup()/
-- is_available() per request; without this cooldown a missing 66MB DB means a
-- file open + a WARN per request — a hot-path collapse. After the interval we
-- retry once (e.g. the updater may have fetched the DB in the meantime).
local GEOIP_RETRY_INTERVAL = 60
local _db_failed_at = 0

local function geoip_cooldown_active()
    return _db_failed_at > 0 and (ngx.now() - _db_failed_at) < GEOIP_RETRY_INTERVAL
end

local function geoip_mark_failed()
    _db_failed_at = ngx.now()
end

local function geoip_mark_ok()
    _db_failed_at = 0
end

-- Validate MMDB file.
--
-- A MaxMind DB binary has NO header magic — the file starts directly with
-- the binary search tree. Per the MaxMind-DB spec, the ONLY format marker is
-- the sequence "\xAB\xCD\xEFMaxMind.com" in the metadata section near the END
-- of the file. The last occurrence of that marker must be followed by
-- "MaxMind". This check catches HTML/JSON/CDN error pages saved under a
-- .mmdb name.
--
-- Exported as _M.validate_mmdb for reuse by the updater (before it replaces
-- the live DB with a downloaded candidate).
function _M.validate_mmdb(path)
    local f = io.open(path, "rb")
    if not f then return false, "cannot open file" end
    local size = f:seek("end")
    if size < 1024 then
        f:close()
        return false, "file too small (" .. size .. " bytes)"
    end
    local scan_size = math.min(size, 128 * 1024)
    f:seek("set", size - scan_size)
    local tail = f:read(scan_size)
    f:close()
    if not tail then return false, "cannot read file tail" end
    -- Locate the LAST marker occurrence in the tail (the metadata section
    -- sits at the END of the file; a stray marker-looking byte sequence in
    -- the data section must not shadow it).
    --
    -- The previous implementation looped `repeat ... until idx == nil`,
    -- which exits with idx == nil BY CONSTRUCTION — so this check failed
    -- for EVERY file, and every dashboard GeoIP update died at
    -- "invalid MMDB" no matter how valid the download was (all three
    -- mirrors rejected identically). The last found index MUST live in a
    -- separate variable from the loop condition.
    local last, from = nil, 1
    while true do
        local idx = tail:find("\xAB\xCD\xEF", from, true)
        if not idx then break end
        last = idx
        from = idx + 1
    end
    if not last then
        return false, "invalid MMDB (no \\xAB\\xCD\\xEF marker in the final 128KiB — not a MaxMind DB)"
    end
    return true
end

-- Initialize GeoIP database
function _M.init(geodb_path)
    local mm, mm_err = get_maxminddb()
    if not mm then
        return false, "lua-resty-maxminddb module not loadable: " .. tostring(mm_err)
    end
    _geodb_path = geodb_path
    -- Ensure parent directory exists. core.fs falls back to ffi/shell when
    -- lfs is not available to the worker's LuaJIT (only a Lua 5.3 lfs.so was
    -- installed on some hosts, so the old lfs-only path silently did nothing).
    pcall(function()
        local dir = _geodb_path:match("^(.-)/[^/]+$")
        if dir and dir ~= "" then
            fs.mkdir_p(dir, 493)  -- 0755
        end
    end)
    local ok, result, new_err = pcall(mm.new, mm, _geodb_path)
    if not ok then
        return false, "failed to load GeoIP DB: " .. tostring(result)
    end
    if not result then
        return false, "failed to load GeoIP DB: maxminddb open failed: "
            .. tostring(new_err or "unknown reason")
    end
    _db = result
    ngx.log(ngx.DEBUG, "geoip: loaded DB from ", _geodb_path)
    return true
end

-- Reload GeoIP database (after auto-update)
function _M.reload()
    local mm, mm_err = get_maxminddb()
    if not mm then
        return false, "maxminddb module not loadable: " .. tostring(mm_err)
    end
    local path = (_geodb_path and _geodb_path ~= "" and _geodb_path)
        or (config.geoip and config.geoip.geodb_path and config.geoip.geodb_path ~= "" and config.geoip.geodb_path)
        or ""
    if path == "" then
        geoip_mark_failed()
        return false, "no geodb_path configured"
    end
    -- Cheap sanity check: use the shared validate_mmdb (same logic as the
    -- updater pre-download gate) to catch HTML/JSON error pages saved under
    -- a .mmdb name. The tail-marker check alone is not sufficient to catch
    -- every unloadable format (v2ray builds, etc.) — the actual FFI open
    -- below is the authority; this just gives a clear early error message.
    local valid, valid_err = _M.validate_mmdb(path)
    if not valid then
        geoip_mark_failed()
        return false, valid_err .. " — re-download via POST /geoip/update"
    end
    -- pcall(maxminddb.new, ...) returns (true, nil, <reason>) when the
    -- wrapper's init fails: the third value carries MMDB_strerror + hint +
    -- path. Discarding it reduced every open failure to "returned nil",
    -- which told the operator nothing.
    local ok, result, new_err = pcall(mm.new, mm, path)
    if not ok then
        geoip_mark_failed()
        -- ffi.load failures inside pcall are often masked as a plain string
        -- ("libmaxminddb.so: cannot open shared object file ..."). Detect
        -- the missing-library case and surface the actionable install hint
        -- instead of the raw FFI error, which the operator has no way to
        -- act on from the dashboard alone.
        if tostring(result):find("libmaxminddb", 1, true) then
            return false, "libmaxminddb not loadable — install it "
                .. "(Debian/Ubuntu: apt install libmaxminddb-dev; "
                .. "RHEL/Fedora: dnf install libmaxminddb-devel; "
                .. "or set LD_LIBRARY_PATH to the directory containing the .so) "
                .. "then restart nginx"
        end
        return false, "reload failed: " .. tostring(result)
    end
    if not result then
        geoip_mark_failed()
        return false, "maxminddb open failed: " .. tostring(new_err or "unknown reason")
    end
    _db = result
    _geodb_path = path
    geoip_mark_ok()
    return true
end

-- Get current DB path
function _M.get_geodb_path()
    return _geodb_path
end

-- Check if GeoIP is available (DB loaded in memory)
-- @param force boolean|nil: bypass the 60s negative cache and force a real
--   reload attempt. The lookup controller passes force=true on its first
--   probe so the operator gets the real cause, not "retry in 49s".
-- @return ok boolean, err string|nil: reason when ok==false
function _M.is_available(force)
    if _db ~= nil then
        return true
    end
    -- Negative cache: if a recent (re)load failed, skip the per-request file
    -- open + WARN storm until the cooldown elapses — unless force.
    if not force and geoip_cooldown_active() then
        return false, "cooldown active after recent load failure (retrying in "
            .. tostring(math.max(0, math.floor(GEOIP_RETRY_INTERVAL - (ngx.now() - _db_failed_at)))) .. "s)"
    end
    -- Try reload if DB file was downloaded after startup
    local path = (_geodb_path and _geodb_path ~= "" and _geodb_path)
        or (config.geoip and config.geoip.geodb_path and config.geoip.geodb_path ~= "" and config.geoip.geodb_path)
        or ""
    if path == "" then
        ngx.log(ngx.WARN, "geoip: is_available() — no geodb_path configured")
        geoip_mark_failed()
        return false, "no geodb_path configured (set geoip.geodb_path or run the updater)"
    end
    local f = io.open(path, "rb")
    if not f then
        ngx.log(ngx.WARN, "geoip: is_available() — DB file not found at ", path)
        geoip_mark_failed()
        return false, "DB file not found at " .. path
    end
    f:close()
    ngx.log(ngx.WARN, "geoip: is_available() — DB file found, attempting reload from ", path)
    local ok, err = _M.reload()
    if ok then
        ngx.log(ngx.WARN, "geoip: is_available() — reload successful")
        return true
    end
    ngx.log(ngx.WARN, "geoip: is_available() — reload failed: ", tostring(err))
    return false, "reload failed from " .. path .. ": " .. tostring(err)
end

--- Lookup GeoIP data for an IP address.
-- @param ip string: IPv4 or IPv6 address
-- @return table|nil: { country_code, country_name, city_name, continent, latitude, longitude, asn }
function _M.lookup(ip)
    if not ip then return nil end
    -- Auto-reload if database was downloaded after startup (e.g. by updater).
    -- Respect the negative cache so a missing/corrupt DB doesn't trigger a file
    -- open + error log on every request (hot-path collapse).
    if not _db then
        if geoip_cooldown_active() then return nil end
        local ok = _M.reload()
        if not ok then return nil end
    end
    local ok, result = pcall(_db.lookup, _db, ip)
    if not ok or not result then return nil end

    local geo = {}

    -- Country
    if result.country then
        if result.country.iso_code then
            geo.country_code = result.country.iso_code
        end
        if result.country.names and result.country.names.en then
            geo.country_name = result.country.names.en
        end
    end

    -- City
    if result.city and result.city.names and result.city.names.en then
        geo.city_name = result.city.names.en
    end

    -- Continent
    if result.continent and result.continent.code then
        geo.continent = result.continent.code
    end

    -- Location
    if result.location then
        if result.location.latitude then geo.latitude = result.location.latitude end
        if result.location.longitude then geo.longitude = result.location.longitude end
    end

    -- ASN (if using GeoLite2-ASN or GeoIP2-ISP)
    if result.autonomous_system_number then
        geo.asn = result.autonomous_system_number
    end
    if result.autonomous_system_organization then
        geo.asn_org = result.autonomous_system_organization
    end

    -- Registered country (for geo-proxies)
    if result.registered_country and result.registered_country.iso_code then
        geo.registered_country = result.registered_country.iso_code
    end

    return geo
end

--- Get country code for an IP (fast lookup).
-- @param ip string
-- @return string|nil: ISO country code (e.g. "CN", "US")
function _M.country(ip)
    local geo = _M.lookup(ip)
    return geo and geo.country_code
end

--- Check if an IP belongs to a country.
-- @param ip string
-- @param country_code string: ISO 3166-1 alpha-2 (e.g. "CN")
-- @return boolean
function _M.is_country(ip, country_code)
    if not country_code then return false end
    local cc = _M.country(ip)
    return cc and cc:upper() == country_code:upper()
end

--- Get config for GeoIP blocking/allowing.
function _M.get_config()
    return config.geoip or {}
end

--- Uppercase a config list once, cached by the source table identity. Config
--- reloads replace the list objects, so the cache invalidates naturally on a
--- config change without an explicit version. Avoids re-uppercasing every
--- whitelist/blocklist/continent entry on every request in check_block().
local upper_lists = setmetatable({}, { __mode = "k" })
local function upper_list(list)
    if not list then return nil end
    local cached = upper_lists[list]
    if not cached then
        cached = {}
        for i, v in ipairs(list) do cached[i] = tostring(v):upper() end
        upper_lists[list] = cached
    end
    return cached
end

--- Cached lookup: returns cached geo data from ngx.ctx or calls lookup().
-- Eliminates duplicate FFI calls when both check_block and track are used.
function _M.cached_lookup(ip)
    if ngx.ctx and ngx.ctx._geoip_data then
        return ngx.ctx._geoip_data
    end
    local geo = _M.lookup(ip)
    if ngx.ctx then
        ngx.ctx._geoip_data = geo
    end
    return geo
end

--- Check if an IP should be blocked by GeoIP rules.
-- @param ip string
-- @param geo table|nil: precomputed lookup result (optional)
-- @return boolean, string: blocked, reason
function _M.check_block(ip, geo)
    local cfg = _M.get_config()
    if not cfg.enable then return false end

    geo = geo or _M.lookup(ip)
    if not geo or not geo.country_code then return false end

    local cc = geo.country_code:upper()

    -- Whitelist takes priority
    local whitelist = upper_list(cfg.whitelist)
    if whitelist then
        for _, c in ipairs(whitelist) do
            if c == cc then return false end
        end
    end

    -- Blocklist
    local blocklist = upper_list(cfg.blocklist)
    if blocklist then
        for _, c in ipairs(blocklist) do
            if c == cc then
                return true, "geoip:blocklist:" .. cc
            end
        end
    end

    -- Block by continent
    if cfg.block_continents and geo.continent then
        local cont_upper = geo.continent:upper()
        local conts = upper_list(cfg.block_continents)
        for _, cont in ipairs(conts) do
            if cont == cont_upper then
                return true, "geoip:block_continent:" .. geo.continent
            end
        end
    end

    return false
end

--- Get stats for dashboard (country hit counts).
-- @param shared ngx.shared dict to read IP->country cache from
-- @return table: { country_code -> count }
function _M.get_stats(shared_dict)
    if not shared_dict then return {} end
    local stats = {}
    local keys = shared_dict:get_keys(1000)
    for _, k in ipairs(keys) do
        if k:sub(1, 9) == "geo_ip:cc:" then
            local cc = k:sub(10)
            local count = shared_dict:get(k) or 0
            if count > 0 then
                stats[cc] = count
            end
        end
    end
    return stats
end

--- Track an IP's country in shared dict for stats.
-- @param ip string
-- @param shared_dict ngx.shared dict
-- @param geo table|nil: precomputed lookup result (optional)
function _M.track(ip, shared_dict, geo)
    if not shared_dict or not ip then return end
    local cc
    if geo then
        cc = geo.country_code
    else
        cc = _M.country(ip)
    end
    if cc then
        local key = "geo_ip:cc:" .. cc
        local ok_incr, err_incr = shared_dict:incr(key, 1, 0, 86400)
        if not ok_incr then
            dict_guard.write_failed("geoip.cc", "incr", err_incr)
        end
    end
end

--- Get DB file info for status display.
-- @return table: { path, size, mtime, available }
function _M.get_status()
    -- Prefer in-memory path, fall back to configured path
    local path = _geodb_path or (config.geoip and config.geoip.geodb_path) or ""
    local info = { path = path, available = false, size = 0, mtime = 0 }
    if path ~= "" then
        local f = io.open(path, "rb")
        if f then
            info.available = true
            info.size = f:seek("end")
            f:close()
            pcall(function()
                local lfs = require "lfs"
                local attr = lfs.attributes(path)
                if attr then info.mtime = attr.modification end
            end)
        end
    end
    -- Also expose whether maxminddb module is available
    info.module_available = maxminddb ~= nil
    return info
end

return _M
