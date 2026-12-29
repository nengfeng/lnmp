-- -*- coding: utf-8 -*-
-- @Disc    : MySQL visibility — the database the site actually runs on
--
-- WHY THIS EXISTS
-- ---------------
-- On 2026-10 the box was taken down by a database problem that the WAF could
-- not see at all. phpBB's session table had grown to 10,219,298 rows / 5.1 GB
-- because its garbage collector had not run since 2024-11, and the "who is
-- online" count had to scan all of it on every page render. MariaDB went to
-- 77% CPU, the fastcgi backlog filled, and 99.4% of inbound requests failed
-- with 499/502 — while the WAF's own panel showed a perfectly healthy site
-- with zero attacks.
--
-- Nothing in the WAF looked at the database. It is the component that was
-- actually overloaded, and it is the component whose state decides whether
-- the site is up.
--
-- WHAT IT READS
-- -------------
-- Connections and load (Threads_connected / Threads_running /
-- Max_used_connections), the slow-query counter, the row count of the tables
-- the operator nominated, and the shape of the queries currently running.
-- The row counts are the part that matters: a table that only ever grows is a
-- leak, and a leak is invisible until it has taken the site down.
--
-- HOW IT CONNECTS
-- ---------------
-- Through lua-resty-mysql over a cosocket, with one connection kept open
-- between collections.
--
-- It used to shell out to the mysql client with io.popen, and that was a poor
-- choice for two reasons. Forking a process inside an nginx worker is not
-- something to do routinely — the workers here are 77-119 MB resident, so
-- every fork pays for copy-on-write — and it made the collector depend on an
-- external binary. It already had: an nginx worker inherits the master's
-- minimal PATH, which does not contain /usr/local/mariadb/bin, so a bare
-- "mysql" resolved to nothing and the collection silently returned empty, which
-- reads exactly like "the monitor found nothing". A dependency that fails
-- quietly is worse than one that fails loudly.
--
-- CREDENTIALS
-- -----------
-- Read from a MySQL defaults-file outside the config and outside the
-- repository, like the one /usr/local/sbin/phpbb-session-gc.php uses. The WAF
-- is a general product; baking one site's database password into the config
-- would be wrong, and the config is served to the panel.
--
-- The monitor is OFF unless config.mysql_monitor.enabled is true, and it
-- needs no privileges beyond reading the status variables and the nominated
-- tables' row counts.

local _M = {}

local dict_guard = require "core.dict_guard"
local json = require "dkjson"

local DEFAULTS = {
    enabled = false,
    -- A MySQL defaults-file: [client] user=... password=... socket=...
    -- The credentials stay in a file the config points at, never in the config
    -- itself, which is served to the panel.
    cnf = "/opt/verynginx/configs/mysql-monitor.cnf",
    -- Tables whose row count is worth watching, as { database = { table, ... } }.
    tables = {},
    -- How many distinct query shapes to report.
    top_queries = 8,
}

local function cfg()
    local ok, config = pcall(require, "core.config")
    if not ok or not config then return DEFAULTS end
    local m = config.mysql_monitor
    if type(m) ~= "table" then return DEFAULTS end
    local top = tonumber(m.top_queries) or DEFAULTS.top_queries
    if top < 1 then top = 1 elseif top > 100 then top = 100 end
    local cnf = type(m.cnf) == "string" and m.cnf ~= "" and m.cnf or DEFAULTS.cnf
    -- Never hand a relative path to io.open: the worker's CWD is not the
    -- install directory, so it would silently read the wrong file (or none).
    if cnf:sub(1, 1) ~= "/" then cnf = DEFAULTS.cnf end
    return {
        enabled = m.enabled == true,
        cnf = cnf,
        tables = type(m.tables) == "table" and m.tables or DEFAULTS.tables,
        top_queries = top,
    }
end

-- Table/database names are identifiers, not free SQL. The config validator
-- enforces this at save time; re-check at runtime so a legacy/hand-edited
-- config cannot inject a clause through information_schema.TABLES.
local function valid_identifier(s)
    return type(s) == "string" and #s >= 1 and #s <= 64
        and s:match("^[%w_$]+$") ~= nil
end

-- ---------------------------------------------------------------------------
-- Credentials
-- ---------------------------------------------------------------------------
--
-- Read from the MySQL defaults-file rather than from the config. Two reasons:
-- the config is served to the panel, and a password in it would be handed to
-- anyone who can open the dashboard.
--
-- The file is parsed here rather than handed to a client binary, because the
-- point of moving off the CLI is to stop depending on an external binary:
-- an nginx worker inherits the master's minimal PATH, which does not contain
-- /usr/local/mariadb/bin, and a bare "mysql" there resolves to nothing — the
-- collection silently returned empty, which reads exactly like "the monitor
-- found nothing".
local function read_credentials(path)
    local creds = {}
    local f = io.open(path, "r")
    if not f then return nil, "credentials file not readable: " .. path end
    local in_client = false
    for line in f:lines() do
        line = line:gsub("^%s+", ""):gsub("%s+$", "")
        -- MySQL option files treat # and ; as comment introducers at the
        -- START of a line only. Stripping from the first '#' anywhere would
        -- truncate a password such as "abc#def" into "abc".
        if line:sub(1, 1) == "#" or line:sub(1, 1) == ";" then
            line = ""
        end
        if line:match("^%[.*%]$") then
            -- A section header: only [client] holds what we need.
            in_client = (line == "[client]")
        elseif in_client and line ~= "" then
            local k, v = line:match("^([^=]+)=(.*)$")
            if k then
                k = k:gsub("^%s+", ""):gsub("%s+$", "")
                v = v:gsub("^%s+", ""):gsub("%s+$", "")
                -- MySQL option files treat '-' and '_' interchangeably in
                -- option names: ssl-mode / ssl_verify / ssl-mode=VERIFY_CA
                -- must all reach the same normalized key.
                creds[(k:lower():gsub("%-", "_"))] = v
            end
        end
    end
    f:close()
    if not creds.user then return nil, "no user in " .. path end
    return creds
end
_M._read_credentials = read_credentials

-- ---------------------------------------------------------------------------
-- Connection
-- ---------------------------------------------------------------------------
--
-- A single connection, kept open between collections. The collector runs on
-- worker 0's timer, so only that worker holds one. A cosocket that goes stale
-- (server closed it) is detected by the query failing, which drops the
-- connection so the next collection reconnects.
local conn = nil

local function drop_conn()
    if conn then
        pcall(function() conn:close() end)
        conn = nil
    end
end

local function is_local_mysql_host(host)
    if host == "localhost" or host == "::1" then return true end
    if host:match("^127%.") or host:match("^10%.")
        or host:match("^192%.168%.") then
        return true
    end
    local second = tonumber(host:match("^172%.(%d+)%."))
    if second and second >= 16 and second <= 31 then return true end
    return false
end

-- Map MySQL defaults-file credentials to lua-resty-mysql connect options.
-- Exported as _M._build_connect_opts for unit tests.
local function build_connect_opts(creds)
    local opts = {
        user = creds.user,
        password = creds.password,
    }
    if creds.socket and creds.socket ~= "" then
        opts.path = creds.socket
        return opts
    end
    opts.host = creds.host or "127.0.0.1"
    opts.port = tonumber(creds.port) or 3306

    local ssl_mode = (creds.ssl_mode or ""):upper()
    local ssl_flag = (creds.ssl or ""):lower()
    local explicitly_disabled = ssl_mode == "DISABLED"
    local want_ssl = ssl_flag == "1"
        or ssl_flag == "true"
        or ssl_mode == "REQUIRED"
        or ssl_mode == "VERIFY_CA"
        or ssl_mode == "VERIFY_IDENTITY"
    if explicitly_disabled then
        -- ssl-mode=DISABLED wins over a leftover ssl=1 flag.
        want_ssl = false
    end
    if want_ssl then
        opts.ssl = true
        -- REQUIRED encrypts without verification (MySQL semantics); the
        -- VERIFY_* modes and a bare ssl=1 verify the chain. An explicit
        -- VERIFY_CA/VERIFY_IDENTITY is never silently downgraded by
        -- ssl_verify=0; that switch only affects the bare ssl=1 path.
        local verify = true
        if ssl_mode == "REQUIRED" then
            verify = false
        elseif ssl_mode == "VERIFY_CA" or ssl_mode == "VERIFY_IDENTITY" then
            verify = true
        elseif creds.ssl_verify == "0" or creds.ssl_verify == "false" then
            verify = false
        end
        opts.ssl_verify = verify
        if ssl_mode == "VERIFY_IDENTITY" then
            -- OpenResty validates the certificate hostname only when
            -- sslhandshake receives server_name alongside ssl_verify=true.
            if type(opts.host) ~= "string" or opts.host == "" then
                return nil, "ssl_mode=VERIFY_IDENTITY requires a host"
            end
            opts.ssl_server_name = opts.host
        end
    elseif not explicitly_disabled and not is_local_mysql_host(opts.host) then
        -- lua-resty-mysql does support TLS; refuse to stay silent about a
        -- plaintext connection to a remote server.
        ngx.log(ngx.WARN, "mysql_monitor: connecting to ", opts.host,
            " over plaintext TCP; set ssl=1 and ssl_mode=REQUIRED in the cnf,",
            " or use a Unix socket")
    end
    return opts
end
_M._build_connect_opts = build_connect_opts

local function get_conn()
    if conn then return conn end
    local ok, mysql = pcall(require, "resty.mysql")
    if not ok then
        return nil, "lua-resty-mysql is not available: " .. tostring(mysql)
    end
    local c = cfg()
    local creds, cerr = read_credentials(c.cnf)
    if not creds then return nil, cerr end
    local m = mysql:new()
    m:set_timeout(2000)
    local opts, oerr = build_connect_opts(creds)
    if not opts then return nil, "invalid TLS options: " .. tostring(oerr) end
    local cok, cerr2 = m:connect(opts)
    if not cok then
        return nil, "connect failed: " .. tostring(cerr2)
    end
    conn = m
    return conn
end

--- Run a query and return its rows.
--
-- The rows are HASHES keyed by column name, not arrays: lua-resty-mysql only
-- produces arrays when compact_arrays is set, and the default is off. The
-- first version of this iterated the row with #row, which is 0 for a hash, so
-- every value came back empty and the collector reported zeroes without
-- reporting an error. The queries below therefore alias their columns and
-- the callers read them by name.
local function query(sql)
    local c = cfg()
    if not c.enabled then return nil end
    local m, err = get_conn()
    if not m then return nil, err end
    local ok_call, res, qerr = pcall(m.query, m, sql)
    if not ok_call then
        -- A cosocket error can be raised rather than returned. Drop the
        -- connection so the next collection starts clean and surface the
        -- real reason instead of losing it in the timer's outer pcall.
        drop_conn()
        return nil, tostring(res)
    end
    if not res then
        -- A stale or broken connection: drop it so the next attempt makes a
        -- new one.
        drop_conn()
        return nil, qerr
    end
    return res
end

--- Read one column of a row by name, tolerating a NULL.
local function field(row, name)
    local v = row[name]
    if v == nil or v == ngx.null then return nil end
    return v
end

--- Normalise a query into a shape: literals become ?, so the same statement
--- from many callers counts once.
local function normalize_sql(sql)
    if not sql then return "" end
    local s = sql:gsub("%d+", "?"):gsub("'[^']*'", "?"):gsub("%s+", " ")
    if #s > 160 then s = s:sub(1, 160) end
    return s
end

--- One collection pass.
-- @return table|nil
function _M.collect()
    local c = cfg()
    if not c.enabled then return nil end

    local status = {}
    local rows = query(
        "SELECT VARIABLE_NAME AS var_name, VARIABLE_VALUE AS var_value " ..
        "FROM information_schema.GLOBAL_STATUS WHERE VARIABLE_NAME IN " ..
        "('Threads_connected','Threads_running','Max_used_connections'," ..
        "'Slow_queries','Questions','Uptime','Aborted_connects')")
    if not rows then return nil, "status query failed: " .. tostring(rows) end
    for _, row in ipairs(rows) do
        local k = field(row, "var_name")
        local v = field(row, "var_value")
        if k and v then
            status[string.lower(k)] = tonumber(v) or v
        end
    end

    -- Row counts of the nominated tables. information_schema.TABLES is
    -- approximate for InnoDB (it is the last estimate), which is fine for
    -- spotting a table that is growing without bound.
    --
    -- The previous reading is compared here, while both are in hand. A table
    -- that only ever grows is a leak, and the incident's session table went
    -- from 70,957 to 10,219,298 rows over two years without anyone seeing it,
    -- because nothing compared one reading with the next.
    -- The statistics dict, not a dedicated one: a new shared-memory zone is
    -- created by the master, so it would need a full nginx restart to exist,
    -- and that on a live box means clearing the rate-limit counters, the
    -- reputation data and the statistics all at once. Twelve extra keys in a
    -- dictionary that is 9% full cost nothing measurable.
    local shared = ngx.shared.statistics
    local tables = {}
    for db, list in pairs(c.tables) do
        if valid_identifier(db) and type(list) == "table" then
            tables[db] = {}
            for _, t in ipairs(list) do
                if not valid_identifier(t) then
                    ngx.log(ngx.WARN, "mysql_monitor: skipping invalid table identifier in ",
                        tostring(db))
                    goto next_table
                end
                -- Identifiers are validated to [A-Za-z0-9_$], so a plain
                -- single-quoted literal is safe regardless of sql_mode (no
                -- quote/backslash can appear in the value).
                local r = query(string.format(
                    "SELECT TABLE_ROWS AS row_est, " ..
                    "ROUND((DATA_LENGTH+INDEX_LENGTH)/1048576,1) AS size_mb " ..
                    "FROM information_schema.TABLES WHERE TABLE_SCHEMA='%s' AND TABLE_NAME='%s'",
                    db, t))
                if r and r[1] then
                    local rows_est = tonumber(field(r[1], "row_est")) or 0
                    local mb = tonumber(field(r[1], "size_mb")) or 0
                    local prev, prev_ts = 0, 0
                    if shared then
                        prev = tonumber(shared:get("mysql:rows:" .. db .. ":" .. t) or 0) or 0
                        prev_ts = tonumber(shared:get("mysql:rows_ts:" .. db .. ":" .. t) or 0) or 0
                    end
                    tables[db][t] = {
                        rows = rows_est,
                        mb = mb,
                        previous_rows = prev,
                        growth = rows_est - prev,
                        window_s = (prev_ts > 0) and (ngx.now() - prev_ts) or nil,
                    }
                    if shared then
                        dict_guard.set(shared, "live.mysql", "mysql:rows:" .. db .. ":" .. t, rows_est)
                        dict_guard.set(shared, "live.mysql", "mysql:rows_ts:" .. db .. ":" .. t, ngx.now())
                    end
                end
                ::next_table::
            end
        end
    end

    -- The queries running right now, by shape. This is where the cost of an
    -- incident shows up: during the outage, twelve copies of the same
    -- COUNT(DISTINCT ...) were running at once, each holding a table scan.
    local running = {}
    local proc = query(
        "SELECT INFO AS q, TIME AS t FROM information_schema.PROCESSLIST " ..
        "WHERE COMMAND <> 'Sleep' AND INFO IS NOT NULL ORDER BY TIME DESC LIMIT 50")
    if proc then
        local counts = {}
        for _, row in ipairs(proc) do
            local info = field(row, "q")
            local t = field(row, "t")
            if info and info ~= "" then
                local shape = normalize_sql(info)
                counts[shape] = (counts[shape] or 0) + 1
                if t and (tonumber(t) or 0) >= 1 then
                    running[#running + 1] = { shape = shape, seconds = tonumber(t) }
                end
            end
        end
        local top = {}
        for shape, n in pairs(counts) do
            top[#top + 1] = { shape = shape, concurrent = n }
        end
        table.sort(top, function(a, b) return a.concurrent > b.concurrent end)
        for i = #top, c.top_queries + 1, -1 do top[i] = nil end
        running = top
    end

    local out = {
        collected_at = ngx.now(),
        status = status,
        tables = tables,
        running = running,
    }
    -- Keep the reading so the panel can read it without the collector running
    -- on every poll: a collection spawns a mysql client, and a panel poll
    -- every few seconds would spawn one every few seconds.
    local ok, encoded = pcall(json.encode, out)
    if ok then
        dict_guard.set(ngx.shared.statistics, "live.mysql", "mysql:last", encoded)
    end
    return out
end

--- Close the cached connection (called from exit hooks / tests).
function _M.close()
    drop_conn()
end

--- The last collected reading, or nil if the monitor is off.
function _M.last()
    local shared = ngx.shared.statistics
    if not shared then return nil end
    local raw = shared:get("mysql:last")
    if not raw then return nil end
    local ok, decoded = pcall(json.decode, raw)
    if not ok then return nil end
    return decoded
end

return _M
