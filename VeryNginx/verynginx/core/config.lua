-- -*- coding: utf-8 -*-
-- @Date    : 2026-06-24
-- @Author  : VeryNginx v2
-- @Disc    : config management - load/save/hot-reload/rollback/validate

local _M = {}
local json = require "dkjson"
local dict_guard = require "core.dict_guard"
local random = require "core.random"
local helpers = require "api.helpers"
local cidr = require "core.cidr"
local fs = require "core.fs"

-- URL constants to keep schema lines short
local GEOIP_UPDATE_URL = "https://download.maxmind.com/app/geoip_download"
local GEOIP_CDN_URL = "https://cdn.jsdelivr.net/npm/geolite2-city@latest/GeoLite2-City.mmdb"

-- ---------------------------------------------------------------------------
-- Schema definition
-- ---------------------------------------------------------------------------
local cs = require "core.config_schema"

-- Bottom-up: define leaf schema nodes first, then compose into parents.
local function leaf(t)
    return t
end

_M.schema = {
    version = "2.0",
    fields = {
        base_uri = leaf({ type = "string", default = "/verynginx" }),
        dashboard_host = leaf({ type = "string", default = "" }),
        cookie_prefix = leaf({ type = "string", default = "verynginx" }),
        admin = leaf({ type = "table", default = {} }),
        matcher = leaf({ type = "table", default = {} }),
        rule = leaf({ type = "table", default = {} }),
        -- Optional database visibility. Off unless enabled, and the credentials
        -- live in a file the config points at rather than in the config
        -- itself, which is served to the panel.
        mysql_monitor = {
            type = "object",
            default = { enabled = false, cnf = "/opt/verynginx/configs/mysql-monitor.cnf",
                        tables = {}, top_queries = 8 },
            children = {
                enabled = leaf({ type = "boolean", default = false }),
                cnf = leaf({ type = "string", default = "/opt/verynginx/configs/mysql-monitor.cnf" }),
                top_queries = leaf({ type = "integer", default = 8, min = 1, max = 100 }),
                -- Dynamic database -> array of table names map. Shape is
                -- checked in validate_config because keys are user data.
                tables = leaf({ type = "object", default = {}, preserve_unknown = true }),
            },
            preserve_unknown = true,
        },
        backend_upstream = leaf({ type = "table", default = {} }),
        response = leaf({ type = "table", default = {} }),
        plugin = leaf({
            type = "object",
            default = {},
        }),
        -- security: top-level preserve; recursive-merge children
        security = {
            type = "object",
            default = { session_ttl = 28800, csrf = true, rate_limit = { login = "30/m", config_save = "30/m" } },
            children = {
                session_ttl = leaf({ type = "integer", default = 28800, min = 60, max = 86400 * 30 }),
                session_secret = leaf({ type = "string", default = "", min_len = 16 }),
                csrf = leaf({ type = "boolean", default = true }),
                rate_limit = {
                    type = "object",
                    default = { login = "30/m", config_save = "30/m" },
                    children = {
                        login = leaf({ type = "string", default = "30/m" }),
                        config_save = leaf({ type = "string", default = "30/m" }),
                    },
                },
            },
            preserve_unknown = true,
        },
        statistics = leaf({ type = "table", default = {} }),
        observability = leaf({ type = "table", default = {} }),
        body = {
            type = "object",
            default = { max_size = 1048576, max_args = 1000, max_field = 1048576,
                        on_error = "log", scan_exempt = {} },
            children = {
                max_size = leaf({ type = "integer", default = 1048576, min = 1024, max = 104857600 }),
                max_args = leaf({ type = "integer", default = 1000, min = 1, max = 10000 }),
                -- Per-field budget, decoupled from max_size (ModSecurity's
                -- SecMultipartFieldSizeLimit analog): a single form field may
                -- be large while the total scan budget stays bounded, or vice
                -- versa. Defaults to max_size's value but is tuned separately.
                max_field = leaf({ type = "integer", default = 1048576, min = 1024, max = 104857600 }),
                on_error = leaf({ type = "string", default = "log",
                    enum = { "log", "match", "skip", "fail_closed" } }),
                -- URI prefixes whose request BODY is not scanned (ModSecurity
                -- rule-exclusion analog): phpMyAdmin imports carry huge SQL
                -- form fields that are both costly to scan and injection-
                -- shaped, so they are excluded rather than size-rejected or
                -- mis-signatured. Query args on these paths are still scanned.
                scan_exempt = leaf({ type = "table", default = {} }),
            },
            preserve_unknown = true,
        },
        -- URI query-string arg cap. OpenResty's get_uri_args silently drops
        -- pairs beyond the limit; we cap high and fail-closed on overflow.
        uri = {
            type = "object",
            default = { max_args = 1000 },
            children = {
                max_args = leaf({ type = "integer", default = 1000, min = 1, max = 10000 }),
            },
            preserve_unknown = true,
        },
        -- Request header cap. OpenResty's get_headers silently drops headers
        -- beyond the limit; cap high (nginx header buffers bound the real
        -- ceiling) and fail-closed on overflow.
        headers = {
            type = "object",
            default = { max_count = 1000 },
            children = {
                max_count = leaf({ type = "integer", default = 1000, min = 1, max = 10000 }),
            },
            preserve_unknown = true,
        },
        proxy = {
            type = "object",
            default = { health_check_interval = 5 },
            children = {
                health_check_interval = leaf({ type = "integer", default = 5, min = 1, max = 300 }),
            },
            preserve_unknown = true,
        },
        config_save_lock_ttl = leaf({ type = "integer", default = 60, min = 5, max = 300 }),
        alerting = {
            type = "object",
            default = {
                enabled = false,
                webhook_url = "",
                hit_spike_multiplier = 3.0,
                hit_spike_min_hits = 10,
                fp_pass_rate_threshold = 0.3,
                fp_min_challenges = 5,
                unknown_pattern_min_hits = 5,
                ja3_cross_ip_threshold = 5,
                shared_dict_alert_threshold = 80,
                window_seconds = 360,
                nameservers = {},  -- empty = auto from /etc/resolv.conf
            },
            children = {
                enabled           = leaf({ type = "boolean", default = false }),
                -- Empty means "no webhook configured", which is the DEFAULTS value and what
                -- alerting.send_webhook returns on. The pattern still rejects a
                -- configured-but-invalid URL; the empty default is admitted by
                -- config_schema, which does not hold a declared default to its
                -- own pattern.
                webhook_url       = leaf({ type = "string", default = "", pattern = "^https://" }),
                hit_spike_multiplier = leaf({ type = "number", default = 3.0, min = 1.0, max = 100.0 }),
                hit_spike_min_hits   = leaf({ type = "integer", default = 10, min = 1, max = 10000 }),
                fp_pass_rate_threshold = leaf({ type = "number", default = 0.3, min = 0.0, max = 1.0 }),
                fp_min_challenges    = leaf({ type = "integer", default = 5, min = 1, max = 1000 }),
                unknown_pattern_min_hits = leaf({ type = "integer", default = 5, min = 1, max = 1000 }),
                ja3_cross_ip_threshold   = leaf({ type = "integer", default = 5, min = 2, max = 1000 }),
                shared_dict_alert_threshold = leaf({ type = "integer", default = 80, min = 10, max = 99 }),
                window_seconds      = leaf({ type = "integer", default = 360, min = 60, max = 86400 }),
                nameservers = leaf({ type = "array", default = {}, items = "string", unique_items = true }),
            },
            preserve_unknown = true,
        },
        waf_rules = leaf({ type = "table", default = {} }),
        geoip = {
            type = "object",
            default = {
                enable = false,
                geodb_path = "",
                whitelist = {},
                blocklist = {},
                block_continents = {},
                auto_update = true,
                update_interval_hours = 168,
                license_key = "",
                update_url = "",
                -- Legacy default pointed at a jsdelivr URL that has always
                -- 404'd (the npm package only ships the .gz). New installs
                -- leave both URLs empty and use the built-in mirrors; saved
                -- configs carrying the dead URL are filtered at update time.
                cdn_url = "",
                use_cdn = false,
                tls_verify = true,
            },
            children = {
                enable              = leaf({ type = "boolean", default = false }),
                geodb_path          = leaf({ type = "string", default = "" }),
                whitelist           = leaf({ type = "array", default = {}, items = "string" }),
                blocklist           = leaf({ type = "array", default = {}, items = "string" }),
                block_continents    = leaf({ type = "array", default = {}, items = "string" }),
                auto_update         = leaf({ type = "boolean", default = true }),
                update_interval_hours = leaf({ type = "integer", default = 168, min = 1, max = 720 }),
                license_key         = leaf({ type = "string", default = "" }),
                -- Optional IP-quality enrichment keys (core/ip_quality.lua):
                -- plain storage, password-masked in the dashboard; no key =
                -- the related source is skipped (graceful degradation).
                abuseipdb_key       = leaf({ type = "string", default = "" }),
                ipinfo_token        = leaf({ type = "string", default = "" }),
                -- Defaults are EMPTY: the legacy GEOIP_CDN_URL (jsdelivr)
                -- has always 404'd (the npm package only ships the .gz), and
                -- a filled cdn_url used to exclude the working mirrors from
                -- the candidate list. New installs use the built-in mirrors;
                -- the constants survive only in the benign-host allowlist.
                update_url          = leaf({ type = "string", default = "" }),
                cdn_url             = leaf({ type = "string", default = "" }),
                use_cdn             = leaf({ type = "boolean", default = false }),
                tls_verify          = leaf({ type = "boolean", default = true }),
            },
            preserve_unknown = true,
        },
        fingerprints = {
            type = "object",
            default = {
                enable = true,
                auto_block_scanners = true,
                entries = {},
                ja4 = { enable = true, http_enable = false },
            },
            children = {
                enable              = leaf({ type = "boolean", default = true }),
                auto_block_scanners = leaf({ type = "boolean", default = true }),
                entries             = leaf({ type = "array", default = {}, items = "string" }),
                -- TLS client fingerprinting. ja4.enable: compute JA4 in the
                -- ssl_client_hello phase (requires the nginx conf hook in
                -- nginx_conf/in_http_block.conf). http_enable: also compute
                -- JA4H per request — it is part of "JA4+" under FoxIO License
                -- 1.1 (JA4 itself is BSD-3), so it ships OFF pending a
                -- licensing decision for redistributed builds.
                ja4 = {
                    type = "object",
                    default = { enable = true, http_enable = false },
                    children = {
                        enable      = leaf({ type = "boolean", default = true }),
                        http_enable = leaf({ type = "boolean", default = false }),
                    },
                    preserve_unknown = true,
                },
            },
            preserve_unknown = true,
        },
        waf_recommender = {
            type = "object",
            default = { enabled = true, min_hits = 10, window_size = 3600, min_patterns = 3 },
            children = {
                enabled     = leaf({ type = "boolean", default = true }),
                min_hits    = leaf({ type = "integer", default = 10, min = 1, max = 10000 }),
                window_size = leaf({ type = "integer", default = 3600, min = 60, max = 86400 }),
                min_patterns = leaf({ type = "integer", default = 3, min = 1, max = 1000 }),
            },
            preserve_unknown = true,
        },
        ip_reputation = {
            type = "object",
            default = {
                enable = true,
                threshold = 25,
                flag_duration = 600,
                window_size = 300,
                slot_size = 60,
                min_requests = 3,
                pending_ttl = 600,
                whitelist = {},
                -- category -> points charged for a block hit of that category.
                -- Categories not listed keep signals.waf_block. bot is soft:
                -- ccbot / claudebot / dataforseo are ordinary crawlers, and
                -- five of their requests inside the window used to flag a
                -- search engine for the full flag duration.
                rule_signal_weights = {
                    bot = 1,
                },
                -- IPv4 ranges (or bare addresses) of verified search-engine /
                -- AI crawlers. Checked ONLY for the soft categories above, so
                -- an attack rule still blocks a crawler carrying an injection.
                -- Ships EMPTY on purpose: the authoritative lists are
                -- published per-vendor and change without notice, so they are
                -- fetched with tools/fetch_crawler_ips.py rather than frozen
                -- into the defaults where they would rot unnoticed.
                crawler_ip_whitelist = {},
                signals = {
                    waf_challenge = 3,
                    waf_block = 5,
                    not_found = 1,
                    challenge_fail = 5,
                },
                auto_whitelist = {
                    enabled = true,
                    threshold = 3,
                    ttl = 3600,
                    max_entries = 1000,
                },
            },
            children = {
                enable          = leaf({ type = "boolean", default = true }),
                threshold       = leaf({ type = "integer", default = 25, min = 1, max = 10000 }),
                flag_duration   = leaf({ type = "integer", default = 600, min = 60, max = 604800 }),
                window_size     = leaf({ type = "integer", default = 300, min = 60, max = 86400 }),
                slot_size       = leaf({ type = "integer", default = 60, min = 1, max = 3600 }),
                min_requests    = leaf({ type = "integer", default = 3, min = 1, max = 1000 }),
                pending_ttl     = leaf({ type = "integer", default = 600, min = 60, max = 86400 }),
                whitelist       = leaf({ type = "array", default = {}, items = "string" }),
                crawler_ip_whitelist = leaf({ type = "array", default = {}, items = "string" }),
                -- Per-vendor overrides for the panel's fetch button. Reachability
                -- is a property of where this server is: from inside China,
                -- developers.google.com and www.bing.com commonly cannot be
                -- reached at all, and retrying never helps. A `mirror` redirects
                -- the fetch to a reachable copy while the vendor's official URL
                -- stays in the record as the source of truth. Entries overlay
                -- the built-in source list by `key`:
                --
                --   [ { "key": "google",
                --       "mirror": "https://<境内可达镜像>/common-crawlers.json" } ]
                --
                -- `url` wins over `mirror` when both are given.
                crawler_sources = leaf({ type = "array", default = {}, items = "table" }),
                -- AI crawler UA patterns that may CLAIM an identity. A claim
                -- alone NEVER grants access: it only triggers the DNS check
                -- in core/crawler_verify (PTR in `domains` + forward confirm).
                -- Entries: { key, ua_pattern, domains = {...} }. Ships EMPTY —
                -- adding a UA without verifying its domains would let a
                -- forged UA be treated as a real crawler.
                allowed_ai_crawlers = leaf({ type = "array", default = {}, items = "table" }),
                -- Drop-in directory for deployments that cannot reach the vendor
                -- URLs (typical inside China). On refresh, each vendor is tried
                -- over HTTP first; if that fails, <crawler_import_dir>/<basename
                -- of the vendor URL> is read instead — so the file you download
                -- keeps its original name (common-crawlers.json, bingbot.json,
                -- applebot.json, duckduckbot.json). Empty = fallback disabled.
                -- Must be an absolute path under the install directory so a
                -- config edit cannot turn the panel into a file-read oracle.
                -- install-lnmp.sh creates <install>/crawler-import/ and its
                -- path is the natural value here; files keep the vendor's URL
                -- basename (common-crawlers.json, bingbot.json, ...).
                crawler_import_dir = leaf({ type = "string", default = "" }),
                crawler_ip_verified = leaf({ type = "array", default = {}, items = "string" }),
                -- DNS identity check for vendors that publish no IP list
                -- (Baiduspider). Deliberately a LIST of resolvers rather than
                -- a fixed pair: this server is outside China where 8.8.8.8 and
                -- 1.1.1.1 answer in ~20ms, but a deployment inside China will
                -- not reach them at all. Reachability is re-probed at runtime,
                -- so the same config works from either side.
                crawler_verify = {
                    type = "object",
                    default = {
                        enabled = false,
                        resolvers = { "8.8.8.8", "1.1.1.1", "223.5.5.5", "119.29.29.29" },
                        min_agreement = 2,
                        timeout_ms = 1200,
                        verify_ttl_pass = 86400,
                        verify_ttl_fail = 3600,
                        rate_limit_per_minute = 60,
                        vendors = {
                            baidu = {
                                enabled = true,
                                ua_pattern = "(?i)baiduspider",
                                domains = { "crawl.baidu.com", "baidu.com", "baidu.jp" },
                                require_forward_confirm = true,
                            },
                        },
                    },
                    children = {
                        enabled = leaf({ type = "boolean", default = false }),
                        resolvers = leaf({ type = "array", default = {
                            "8.8.8.8", "1.1.1.1", "223.5.5.5", "119.29.29.29" },
                            items = "string", max = 16 }),
                        min_agreement = leaf({ type = "integer", default = 2, min = 1, max = 16 }),
                        timeout_ms = leaf({ type = "integer", default = 1200, min = 100, max = 10000 }),
                        verify_ttl_pass = leaf({ type = "integer", default = 86400, min = 0, max = 604800 }),
                        verify_ttl_fail = leaf({ type = "integer", default = 3600, min = 0, max = 604800 }),
                        rate_limit_per_minute = leaf({ type = "integer", default = 60, min = 0, max = 100000 }),
                        -- Dynamic vendor map; its shape is checked in
                        -- validate_config (key / ua_pattern / domains types).
                        vendors = leaf({ type = "object", default = {}, preserve_unknown = true }),
                    },
                    preserve_unknown = true,
                },
                rule_signal_weights = {
                    type = "object",
                    default = { bot = 1 },
                    preserve_unknown = true,
                },
                signals = {
                    type = "object",
                    default = {
                        waf_challenge = 3,
                        waf_block = 5,
                        not_found = 1,
                        challenge_fail = 5,
                    },
                    children = {
                        waf_challenge = leaf({ type = "integer", default = 3, min = 1, max = 100 }),
                        waf_block     = leaf({ type = "integer", default = 5, min = 1, max = 100 }),
                        not_found     = leaf({ type = "integer", default = 1, min = 1, max = 100 }),
                        challenge_fail = leaf({ type = "integer", default = 5, min = 1, max = 100 }),
                    },
                    preserve_unknown = true,
                },
                auto_whitelist = {
                    type = "object",
                    default = {
                        enabled = true,
                        threshold = 3,
                        ttl = 3600,
                        max_entries = 1000,
                    },
                    children = {
                        enabled     = leaf({ type = "boolean", default = true }),
                        threshold   = leaf({ type = "integer", default = 3, min = 1, max = 100 }),
                        ttl         = leaf({ type = "integer", default = 3600, min = 60, max = 604800 }),
                        max_entries = leaf({ type = "integer", default = 1000, min = 1, max = 100000 }),
                    },
                },
            },
            preserve_unknown = true,
        },
        -- ---------------------------------------------------------
        -- kernel_ip_blocking: strictly validated; unknowns rejected
        -- ---------------------------------------------------------
        kernel_ip_blocking = {
            type = "object",
            default = {
                enabled = false,
                mode = "observe",
                topology = "unknown",
                fail_policy = "open",
                helper_socket = "/run/verynginx/firewall-helper.sock",
                scope = "web",
                protected_addresses = {},
                protected_ports = {},
                batch_interval = 1,
                reconcile_interval = 30,
                max_entries = { scanner = 100000, cc = 50000, manual = 10000 },
                scanner = {
                    enabled = true,
                    require_flagged = true,
                    min_hard_blocks = 3,
                    max_ttl = 86400,
                },
                cc = {
                    enabled = true,
                    enforce_ready = false,
                    rule_ids = {},
                    ttl = 300,
                    max_ttl = 1800,
                    min_violation_windows = 3,
                    require_challenge_fail = true,
                },
                ipv4 = { enabled = true },
                ipv6 = { enabled = false, prefix_aggregation = false },
                promotion_rate_limit = {
                    limit = 1000,
                    interval = 60,
                    burst = 1000,
                },
                canary = { enabled = false, scanner_ttl = 60, cc_ttl = 30 },
                emergency_pause = false,
            },
            reject_unknown = true,
            children = {
                enabled = leaf({ type = "boolean", default = false }),
                mode = leaf({ type = "string", default = "observe", enum = { "observe", "enforce" } }),
                topology = leaf({ type = "string", default = "unknown", enum = { "unknown", "direct", "proxied" } }),
                fail_policy = leaf({ type = "string", default = "open", enum = { "open" } }),
                helper_socket = leaf({
                    type = "string",
                    default = "/run/verynginx/firewall-helper.sock",
                    pattern = "^/run/verynginx/firewall%-helper%.sock$",
                }),
                scope = leaf({ type = "string", default = "web", enum = { "web" } }),
                shadow = leaf({ type = "boolean", default = false }),
                protected_addresses = leaf({ type = "array", default = {}, items = "string" }),
                protected_ports = leaf({ type = "array", default = {}, items = "integer", unique_items = true }),
                batch_interval = leaf({ type = "integer", default = 1, min = 1, max = 60 }),
                reconcile_interval = leaf({ type = "integer", default = 30, min = 5, max = 3600 }),
                reconcile_chunk_size = leaf({ type = "integer", default = 500, min = 50, max = 10000 }),
                reconcile_list_page_size = leaf({ type = "integer", default = 1000, min = 100, max = 4096 }),
                max_entries = {
                    type = "object",
                    default = { scanner = 100000, cc = 50000, manual = 10000 },
                    children = {
                        scanner = leaf({ type = "integer", default = 100000, min = 1, max = 1000000 }),
                        cc      = leaf({ type = "integer", default = 50000, min = 1, max = 1000000 }),
                        manual  = leaf({ type = "integer", default = 10000, min = 1, max = 1000000 }),
                    },
                },
                scanner = {
                    type = "object",
                    default = { enabled = true, require_flagged = true, min_hard_blocks = 3, max_ttl = 86400 },
                    children = {
                        enabled = leaf({ type = "boolean", default = true }),
                        require_flagged = leaf({ type = "boolean", default = true }),
                        min_hard_blocks = leaf({ type = "integer", default = 3, min = 1, max = 100 }),
                        max_ttl = leaf({ type = "integer", default = 86400, min = 60, max = 604800 }),
                    },
                },
                cc = {
                    type = "object",
                    default = {
                        enabled = true,
                        enforce_ready = false,
                        rule_ids = {},
                        ttl = 300,
                        max_ttl = 1800,
                        min_violation_windows = 3,
                        require_challenge_fail = true,
                    },
                    children = {
                        enabled              = leaf({ type = "boolean", default = true }),
                        enforce_ready        = leaf({ type = "boolean", default = false }),
                        rule_ids = leaf({ type = "array", default = {},
                                            items = "string", unique_items = true }),
                        ttl                  = leaf({ type = "integer", default = 300, min = 60, max = 3600 }),
                        max_ttl              = leaf({ type = "integer", default = 1800, min = 300, max = 604800 }),
                        min_violation_windows = leaf({ type = "integer", default = 3, min = 1, max = 4 }),
                        require_challenge_fail = leaf({ type = "boolean", default = true }),
                    },
                },
                ipv4 = {
                    type = "object",
                    default = { enabled = true },
                    children = {
                        enabled = leaf({ type = "boolean", default = true }),
                    },
                },
                ipv6 = {
                    type = "object",
                    default = { enabled = false, prefix_aggregation = false },
                    children = {
                        enabled = leaf({ type = "boolean", default = false }),
                        prefix_aggregation = leaf({ type = "boolean", default = false }),
                    },
                },
                promotion_rate_limit = {
                    type = "object",
                    default = { limit = 1000, interval = 60, burst = 1000 },
                    children = {
                        limit    = leaf({type = "integer", default = 1000, min = 1, max = 100000}),
                        interval = leaf({type = "integer", default = 60, min = 1, max = 3600}),
                        burst    = leaf({type = "integer", default = 1000, min = 1, max = 100000}),
                    },
                },
                canary = {
                    type = "object",
                    default = { enabled = false, scanner_ttl = 60, cc_ttl = 30 },
                    children = {
                        enabled     = leaf({type = "boolean", default = false }),
                        scanner_ttl = leaf({type = "integer", default = 60, min = 10, max = 600}),
                        cc_ttl      = leaf({type = "integer", default = 30, min = 10, max = 600}),
                    },
                },
                emergency_pause = leaf({ type = "boolean", default = false }),
            },
        },
    }
}

-- ---------------------------------------------------------------------------
-- Deep-table copy (no ref sharing)
-- ---------------------------------------------------------------------------
local function deep_copy(t, depth)
    depth = depth or 0
    if depth > 100 then
        return {}
    end
    if type(t) ~= "table" then
        return t
    end
    local copy = {}
    for k, v in pairs(t) do
        copy[k] = deep_copy(v, depth + 1)
    end
    return copy
end

-- ---------------------------------------------------------------------------
-- Runtime config store (immutable via read-only metatable at end of file)
-- ---------------------------------------------------------------------------
_M.local_hash = nil
-- attempted_hash is per-worker bookkeeping: the last remote config hash this
-- worker tried to load. It is a module LOCAL, not a field on _M, because the
-- module table is read-only from the moment its metatable is installed (see
-- the bottom of this file) and only `local_hash` is exempted there. Writing
-- _M.attempted_hash at runtime therefore hit the read-only guard and raised
-- "config is readonly, use config.save()" — inside check_update(), which
-- on_rewrite.lua calls on 1 request in 100 with no pcall around it. The
-- effect: after any dashboard config save, every worker whose hash was stale
-- aborted 1-in-100 requests with a 500, and because the assignment itself
-- threw, attempted_hash was never recorded, so the reload never succeeded and
-- the worker stayed on the old config until the next nginx reload. The
-- dashboard's own edits did not take effect on the serving workers.
local attempted_hash = nil

--- Test seam: substitute the shared dict check_update() reads.
-- Not used by production code. Kept in a module LOCAL for the same reason
-- attempted_hash is: the module table is read-only once its metatable is
-- installed, and writing a field on it from a test would hit that guard —
-- the very failure this file documents.
local test_shared = nil
function _M._test_set_shared(shared)
    test_shared = shared
end

-- Forward declaration: atomic_write_json is defined further below but is
-- referenced inside load_from_file, which appears earlier.
-- A `local function` is not visible before its declaration, so declare the
-- binding here and assign it at the definition site.
local atomic_write_json

local config_data = {}

local function set_config_store(new_data)
    config_data = new_data
end

-- Determine module root at load time from file path
local MODULE_ROOT = (debug.getinfo(1, "S").source or ""):match("^@(.+/)core/config%.lua$")
    or "/opt/verynginx/"

-- ---------------------------------------------------------------------------
-- Path helpers
-- ---------------------------------------------------------------------------
function _M.resolve_path()
    return MODULE_ROOT
end

local function home_path()
    local p = _M.resolve_path()
    if p:match("/$") then
        return p
    end
    return p .. "/"
end

-- ---------------------------------------------------------------------------
-- Config file paths
-- ---------------------------------------------------------------------------
local function config_json_path()
    return home_path() .. "configs/config.json"
end

local function config_default_json_path()
    return home_path() .. "configs/config.default.json"
end

-- ---------------------------------------------------------------------------
-- Normalize defaults: recursively walk schema fields with type/shape checks
-- Keeps backward compatibility with old-style flat schema entries.
-- ---------------------------------------------------------------------------
local function normalize_defaults(config, schema, opts)
    opts = opts or {}
    local result = deep_copy(config)
    local seen_keys = {}
    local all_errors = {}

    for name, field in pairs(schema.fields) do
        seen_keys[name] = true
        local raw_val = result[name]
        -- Route all fields through normalize_node for type/shape checking
        local child_result = cs.normalize_node(field, raw_val, {
            path = name,
            reject_unknown = opts.reject_unknown,
        })
        result[name] = child_result.value
        for _, err in ipairs(child_result.errors or {}) do
            all_errors[#all_errors + 1] = name .. ": " .. err
        end
    end

    if #all_errors > 0 then
        ngx.log(ngx.WARN, "config normalize: " .. table.concat(all_errors, "; "))
    end

    -- Preserve any extra top-level fields not in schema (backward compat)
    -- Callers can opt-in to strict rejection via opts.reject_unknown_top
    if not opts.reject_unknown_top then
        for k, v in pairs(config) do
            if not seen_keys[k] then
                result[k] = deep_copy(v)
            end
        end
    end

    if not result.version then
        result.version = schema.version
    end
    return result, all_errors
end

-- ---------------------------------------------------------------------------
-- Expand the JSON-string matcher alias into a real `matcher` table.
--
-- The frequency editor (and the template library it draws from) stores the
-- matcher as `matcherJson`, a JSON *string*. Nothing downstream ever read it:
-- compile_runtime_snapshot() only resolves `rule.matcher`, validate_rule() only
-- validates `rule.matcher`, and matcher.resolve() only looks at `_matcher_def`
-- / `rule.matcher`. A rule carrying just `matcherJson` therefore resolved to
-- nil and the frequency plugin skipped it — silently, with no log — so every
-- rule created from a template matched nothing, forever.
--
-- This runs BEFORE validate_config() on purpose: validate_rule() is what
-- rejects malformed IPs and CIDR in frequency matchers, so expanding after
-- validation would let those constraints be bypassed by hiding the matcher in
-- the string field.
--
-- An explicit `matcher` always wins; a matcherJson that fails to decode is
-- left in place so the operator can see and fix it (and the plugin warns).
-- ---------------------------------------------------------------------------
local function expand_matcher_json(config)
    local groups = config and config.rule
    if type(groups) ~= "table" then
        return
    end
    for _, rules in pairs(groups) do
        if type(rules) == "table" then
            for _, rule in ipairs(rules) do
                if type(rule) == "table" and rule.matcher == nil
                   and type(rule.matcherJson) == "string"
                   and rule.matcherJson ~= "" then
                    local ok, decoded = pcall(json.decode, rule.matcherJson)
                    if ok and type(decoded) == "table" then
                        rule.matcher = decoded
                    end
                end
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Validate a single rule for reference integrity
-- ---------------------------------------------------------------------------
local _ok_action, _action_init = pcall(require, "action.init")

local function validate_rule(rule, rule_idx, rule_group, config)
    -- Check action is known — but only when the rule names one.
    --
    -- Every group under config.rule is a PLUGIN rule group (browser_verify,
    -- static_file, proxy_pass, redirect, scheme_lock, uri_rewrite,
    -- frequency_limit). WAF rules live in config.waf_rules and are validated
    -- by waf-rule-manager, which does require an action.
    --
    -- No plugin group reads rule.action. Each plugin sets its own action at
    -- run time through ctx.set_action(), and the only consumer of rule.action
    -- in the rule engine — rule_engine.execute() — has no callers at all.
    -- The plugins use their own field names instead: proxy_host/upstream for
    -- proxy_pass, root/path/expires for static_file, replace_re/to_uri for
    -- uri_rewrite.
    --
    -- Requiring an action here therefore made it impossible to configure a
    -- rule in any of those groups: a static_file or proxy_pass rule was
    -- rejected with "unknown action 'nil'". It only ever passed for
    -- frequency_limit, whose rules carry an action:"block" that nothing reads.
    --
    -- A rule that DOES name an action must still name a valid one, so a typo
    -- is still caught.
    if rule.action ~= nil and rule.action ~= ""
        and _ok_action and _action_init then
        local handler = _action_init.get and _action_init.get(rule.action)
        if not handler then
            return false, string.format("rule.%s[%d]: unknown action '%s'", rule_group, rule_idx, tostring(rule.action))
        end
    end

    -- Check matcher reference exists
    if rule.matcher then
        if type(rule.matcher) == "string" then
            if not config.matcher or not config.matcher[rule.matcher] then
                return false, string.format("rule.%s[%d]: matcher '%s' not found in config.matcher",
                    rule_group, rule_idx, rule.matcher)
            end
            -- Validate IP conditions in referenced matcher (same rules as inline)
            local ref = config.matcher[rule.matcher]
            if type(ref.IP) == "table" and type(ref.IP.value) == "string"
                    and ref.IP.value ~= "" then
                local addr = ref.IP.value
                if addr:find("/") then
                    return false, string.format(
                        "rule.%s[%d]: referenced matcher '%s' IP does not support CIDR: %q",
                        rule_group, rule_idx, rule.matcher, addr)
                end
                if not helpers.is_valid_ip(addr) then
                    return false, string.format(
                        "rule.%s[%d]: referenced matcher '%s' has invalid IP: %q",
                        rule_group, rule_idx, rule.matcher, addr)
                end
            end
    elseif type(rule.matcher) == "table" then
            -- inline matcher: check on_body_error values in Args conditions
            for cond_type, cond in pairs(rule.matcher) do
                if cond_type == "Args" and cond.on_body_error then
                    if cond.on_body_error ~= "match" and cond.on_body_error ~= "skip"
                            and cond.on_body_error ~= "fail_closed" then
                        return false, string.format(
                            "rule.%s[%d]: on_body_error must be 'match', 'skip', or 'fail_closed', got '%s'",
                            rule_group, rule_idx, tostring(cond.on_body_error))
                    end
                end
            end
            -- Inline IP matcher values must be well-formed and never carry CIDR
            -- (the matcher engine only does string equality / regex — a CIDR value
            -- would silently never match). Same rule as the frequency controller.
            if type(rule.matcher.IP) == "table" and type(rule.matcher.IP.value) == "string"
                    and rule.matcher.IP.value ~= "" then
                local addr = rule.matcher.IP.value
                if addr:find("/") then
                    return false, string.format(
                        "rule.%s[%d]: IP matcher does not support CIDR notation: %q",
                        rule_group, rule_idx, addr)
                end
                if not helpers.is_valid_ip(addr) then
                    return false, string.format(
                        "rule.%s[%d]: invalid IP in matcher: %q",
                        rule_group, rule_idx, addr)
                end
            end
        end
    end

    -- Check response template reference exists
    if rule.response and type(rule.response) == "string" then
        if not config.response or not config.response[rule.response] then
            return false, string.format("rule.%s[%d]: response template '%s' not found in config.response",
                rule_group, rule_idx, rule.response)
        end
    end

    -- Check upstream reference for proxy_pass rules
    if rule.action == "proxy" then
        if not rule.upstream then
            return false, string.format("rule.%s[%d]: proxy action requires 'upstream' field", rule_group, rule_idx)
        end
        local upstream = config.backend_upstream[rule.upstream]
        if not upstream then
            return false, string.format("rule.%s[%d]: upstream '%s' not found in config.backend_upstream",
                rule_group, rule_idx, rule.upstream)
        end
        -- validate upstream has required fields
        if not upstream.nodes or #upstream.nodes == 0 then
            return false, string.format("rule.%s[%d]: upstream '%s' must have at least one node",
                rule_group, rule_idx, rule.upstream)
        end
        if not upstream.health_check then
            return false, string.format("rule.%s[%d]: upstream '%s' must declare health_check",
                rule_group, rule_idx, rule.upstream)
        end
        if not upstream.tls then
            return false, string.format("rule.%s[%d]: upstream '%s' must declare tls config",
                rule_group, rule_idx, rule.upstream)
        end
        if not upstream.timeout then
            return false, string.format("rule.%s[%d]: upstream '%s' must declare timeout config",
                rule_group, rule_idx, rule.upstream)
        end
    end

    -- Check response action has a response reference
    if rule.action == "response" and not rule.response then
        return false, string.format("rule.%s[%d]: response action requires 'response' field", rule_group, rule_idx)
    end

    return true
end

-- ---------------------------------------------------------------------------
-- Validate all rules in a rule group
-- ---------------------------------------------------------------------------
local function validate_rule_group(rules, group_name, config)
    if not rules or type(rules) ~= "table" then
        return true
    end
    local idx = 0
    for _, rule in ipairs(rules) do
        idx = idx + 1
        local ok, err = validate_rule(rule, idx, group_name, config)
        if not ok then
            return false, err
        end
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Compile runtime snapshot: resolve references, pre-compile regex
-- ---------------------------------------------------------------------------
local function compile_runtime_snapshot(compiled)
    -- Mutate the already-normalized config in-place (it's a fresh copy from
    -- normalize_defaults). No need for a second deep_copy.

    -- Pre-resolve matcher references: convert string names to matcher defs
    if compiled.matcher and compiled.rule then
        for _, rules in pairs(compiled.rule) do
            if type(rules) == "table" then
                for _, rule in ipairs(rules) do
                    if type(rule.matcher) == "string" and compiled.matcher[rule.matcher] then
                        rule._matcher_def = compiled.matcher[rule.matcher]
                    elseif type(rule.matcher) == "table" then
                        rule._matcher_def = rule.matcher
                    end
                end
            end
        end
    end

    -- Pre-compute matcher hot-path data (cache CRC + condition order,
    -- recursing into Composite sub-definitions) so the request path skips
    -- json.encode + crc32 + table allocation + sort entirely.
    local matcher_mod = require "matcher.init"
    for _, rules in pairs(compiled.rule or {}) do
        if type(rules) == "table" then
            for _, rule in ipairs(rules) do
                if rule._matcher_def then
                    matcher_mod.precompute(rule._matcher_def)
                end
            end
        end
    end

    return compiled
end

-- ---------------------------------------------------------------------------
-- Validate config schema, reference integrity, and security constraints
-- ---------------------------------------------------------------------------
local function validate_config(config)
    if type(config) ~= "table" then
        return false, "config must be a table"
    end
    if config.version and config.version ~= _M.schema.version then
        return false, "unexpected config version: " .. tostring(config.version)
    end

    -- Admin security check: structural type checks come before any indexing;
    -- plaintext admin passwords are never valid runtime configuration.
    if config.admin ~= nil and type(config.admin) ~= "table" then
        return false, "admin must be a table"
    end
    if type(config.admin) == "table" then
        for i, a in ipairs(config.admin) do
            if type(a) ~= "table" then
                return false, string.format("admin[%d] must be a table", i)
            end
            if a.password ~= nil then
                return false, string.format("admin[%d]: plaintext password is not allowed; use password_hash", i)
            end
            if type(a.password_hash) ~= "string" or a.password_hash == "" or a.password_hash == "(redacted)" then
                return false, string.format("admin[%d]: a real string password_hash is required", i)
            end
        end
    end

    -- session_secret: hard-reject explicitly-set short secrets (< 16 chars).
    -- Empty string stays bootable (installer generates the real one) but auth
    -- fails closed on it (api/auth.lua), so it can never sign sessions.
    if config.security and config.security.session_secret ~= nil then
        local ss = config.security.session_secret
        if type(ss) ~= "string" then
            return false, "security.session_secret must be a string"
        end
        if ss == "(redacted)" then
            return false, "security.session_secret redaction sentinel must be restored, never persisted"
        end
        if ss ~= "" and #ss < 16 then
            return false, "security.session_secret must be >= 16 chars (got " .. #ss .. ")"
        end
    end

    -- on_body_error global default validation
    if config.body and config.body.on_error then
        local oe = config.body.on_error
        if oe ~= "log" and oe ~= "match" and oe ~= "skip" and oe ~= "fail_closed" then
            return false, "body.on_error must be 'log', 'match', 'skip', or 'fail_closed'"
        end
    end

    -- body.scan_exempt: array of absolute URI prefixes (path-boundary
    -- matched, case-insensitive — see core/context._body_scan_exempt).
    if config.body and config.body.scan_exempt ~= nil then
        local se = config.body.scan_exempt
        if type(se) ~= "table" then
            return false, "body.scan_exempt must be an array of URI prefixes"
        end
        for i, p in ipairs(se) do
            if type(p) ~= "string" or p == "" or p:sub(1, 1) ~= "/" then
                return false, string.format(
                    "body.scan_exempt[%d] must be a string starting with '/'", i)
            end
        end
    end

    -- Named matcher definitions. A rule that references a matcher is checked
    -- at rule-save time, but the matcher itself can be edited later; an
    -- invalid regex or IP value would then silently turn every referencing
    -- rule into a dead rule. Validate the definition at config-save time too.
    if type(config.matcher) == "table" then
        local function validate_matcher_def(name, def, path)
            if type(def) ~= "table" then
                return false, string.format("matcher.%s must be a table", path)
            end
            for cond_key, cond in pairs(def) do
                if cond_key == "Composite" and type(cond) == "table" then
                    local subs = cond.conditions
                    if type(subs) ~= "table" then
                        return false, string.format("matcher.%s.Composite.conditions must be an array", path)
                    end
                    local op = cond.operator
                    if op ~= "AND" and op ~= "OR" and op ~= "NOT" then
                        return false, string.format("matcher.%s.Composite.operator must be AND/OR/NOT", path)
                    end
                    for i, sub in ipairs(subs) do
                        local ok, err = validate_matcher_def(name, sub,
                            path .. ".Composite[" .. i .. "]")
                        if not ok then return false, err end
                    end
                elseif type(cond) == "table" then
                    if cond_key == "IP" and type(cond.value) == "string" and cond.value ~= "" then
                        local addr = cond.value
                        if addr:find("/") then
                            return false, string.format(
                                "matcher.%s.IP does not support CIDR notation: %q", path, addr)
                        end
                        if not helpers.is_valid_ip(addr) then
                            return false, string.format(
                                "matcher.%s.IP is invalid: %q", path, addr)
                        end
                    end
                    local op = cond.operator
                    if type(ngx.re) == "table" and type(ngx.re.compile) == "function"
                        and (op == "≈" or op == "!≈")
                        and type(cond.value) == "string" and cond.value ~= "" then
                        local cok, cres = pcall(ngx.re.compile, cond.value, "isjo")
                        if not cok or not cres then
                            return false, string.format(
                                "matcher.%s.%s has invalid regex: %q",
                                path, tostring(cond_key), cond.value)
                        end
                    end
                end
            end
            return true
        end
        for name, def in pairs(config.matcher) do
            local ok, err = validate_matcher_def(tostring(name), def, tostring(name))
            if not ok then return false, err end
        end
    end

    -- Rule group reference integrity
    if config.rule then
        for group_name, rules in pairs(config.rule) do
            if type(rules) == "table" then
                local ok, err = validate_rule_group(rules, group_name, config)
                if not ok then
                    return false, err
                end
            end
        end
    end

    -- ------------------------------------------------------------------
    -- ip_reputation.rule_signal_weights: only known categories, numeric >= 1.
    -- A nil/0/string weight must not silently exempt an attack category at
    -- request time (see ip_reputation.is_soft_category).
    -- ------------------------------------------------------------------
    if config.ip_reputation ~= nil and type(config.ip_reputation) ~= "table" then
        return false, "ip_reputation must be a table"
    end
    if type(config.ip_reputation) == "table" then
        local rsw = config.ip_reputation.rule_signal_weights
        if rsw ~= nil then
            if type(rsw) ~= "table" then
                return false, "ip_reputation.rule_signal_weights must be a table"
            end
            local ok_wm, wm = pcall(require, "waf-rule-manager")
            local known = ok_wm and type(wm) == "table" and wm.CATEGORIES or nil
            for cat, weight in pairs(rsw) do
                if type(cat) ~= "string" or cat == "" then
                    return false, "ip_reputation.rule_signal_weights keys must be non-empty strings"
                end
                if known and not known[cat] then
                    return false, "ip_reputation.rule_signal_weights has unknown category '" .. cat .. "'"
                end
                local ok_ir, ir = pcall(require, "core.ip_reputation")
                if ok_ir and ir.is_hard_attack_category
                        and ir.is_hard_attack_category(cat) then
                    return false, "ip_reputation.rule_signal_weights cannot exempt "
                        .. "hard attack category '" .. cat .. "'"
                end
                if type(weight) ~= "number" or weight ~= weight or weight < 1 or weight > 100 then
                    return false, "ip_reputation.rule_signal_weights['" .. cat
                        .. "'] must be a number between 1 and 100"
                end
            end
        end

        -- ------------------------------------------------------------------
        -- crawler_verify / allowed_ai_crawlers: dynamic vendor maps and UA
        -- claims must have a usable shape. Runtime assumes domains is a list
        -- and ua_pattern a string; reject the malformed shape at save time.
        -- ------------------------------------------------------------------
        local function validate_vendor_map(map, path)
            if map == nil then return true end
            if type(map) ~= "table" then
                return false, path .. " must be a table"
            end
            for key, v in pairs(map) do
                if type(key) ~= "string" or key == "" then
                    return false, path .. " keys must be non-empty strings"
                end
                if type(v) ~= "table" then
                    return false, path .. "." .. key .. " must be a table"
                end
                -- Reject unknown fields instead of silently preserving them:
                -- a typo such as require_forward_confirm -> require_forward
                -- would otherwise look configured but never take effect.
                local allowed_vendor_keys = {
                    enabled = true,
                    ua_pattern = true,
                    domains = true,
                    require_forward_confirm = true,
                }
                for k in pairs(v) do
                    if not allowed_vendor_keys[k] then
                        return false, path .. "." .. key
                            .. " has unknown field: " .. tostring(k)
                    end
                end
                if v.enabled ~= nil and type(v.enabled) ~= "boolean" then
                    return false, path .. "." .. key .. ".enabled must be a boolean"
                end
                if v.ua_pattern ~= nil and (type(v.ua_pattern) ~= "string" or v.ua_pattern == "") then
                    return false, path .. "." .. key .. ".ua_pattern must be a non-empty string"
                end
                if v.domains ~= nil then
                    if type(v.domains) ~= "table" then
                        return false, path .. "." .. key .. ".domains must be an array"
                    end
                    for i, d in ipairs(v.domains) do
                        if type(d) ~= "string" or d == "" then
                            return false, path .. "." .. key .. ".domains[" .. i
                                .. "] must be a non-empty string"
                        end
                    end
                end
                if v.require_forward_confirm ~= nil
                        and type(v.require_forward_confirm) ~= "boolean" then
                    return false, path .. "." .. key
                        .. ".require_forward_confirm must be a boolean"
                end
            end
            return true
        end

        local cv = config.ip_reputation.crawler_verify
        if cv ~= nil then
            if type(cv) ~= "table" then
                return false, "ip_reputation.crawler_verify must be a table"
            end
            if cv.enabled ~= nil and type(cv.enabled) ~= "boolean" then
                return false, "ip_reputation.crawler_verify.enabled must be a boolean"
            end
            if cv.resolvers ~= nil then
                if type(cv.resolvers) ~= "table" then
                    return false, "ip_reputation.crawler_verify.resolvers must be an array"
                end
                for i, ns in ipairs(cv.resolvers) do
                    if type(ns) ~= "string" or not helpers.is_valid_ip(ns) then
                        return false, "ip_reputation.crawler_verify.resolvers[" .. i
                            .. "] must be a valid IP address"
                    end
                end
            end
            for _, field in ipairs({ "min_agreement", "timeout_ms", "verify_ttl_pass",
                    "verify_ttl_fail", "rate_limit_per_minute" }) do
                local v = cv[field]
                if v ~= nil and type(v) ~= "number" then
                    return false, "ip_reputation.crawler_verify." .. field .. " must be numeric"
                end
            end
            local ok_v, verr = validate_vendor_map(cv.vendors,
                "ip_reputation.crawler_verify.vendors")
            if not ok_v then return false, verr end
        end

        local ai = config.ip_reputation.allowed_ai_crawlers
        if ai ~= nil then
            if type(ai) ~= "table" then
                return false, "ip_reputation.allowed_ai_crawlers must be an array"
            end
            local map = {}
            for i, item in ipairs(ai) do
                if type(item) ~= "table" then
                    return false, "ip_reputation.allowed_ai_crawlers[" .. i .. "] must be a table"
                end
                if type(item.key) ~= "string" or item.key == "" then
                    return false, "ip_reputation.allowed_ai_crawlers[" .. i
                        .. "].key must be a non-empty string"
                end
                if map[item.key] then
                    return false, "ip_reputation.allowed_ai_crawlers has duplicate key '"
                        .. item.key .. "'"
                end
                map[item.key] = true
                if type(item.ua_pattern) ~= "string" or item.ua_pattern == "" then
                    return false, "ip_reputation.allowed_ai_crawlers[" .. i
                        .. "].ua_pattern must be a non-empty string"
                end
                if type(item.domains) ~= "table" then
                    return false, "ip_reputation.allowed_ai_crawlers[" .. i
                        .. "].domains must be an array"
                end
                for j, d in ipairs(item.domains) do
                    if type(d) ~= "string" or d == "" then
                        return false, "ip_reputation.allowed_ai_crawlers[" .. i
                            .. "].domains[" .. j .. "] must be a non-empty string"
                    end
                end
                if item.enabled ~= nil and type(item.enabled) ~= "boolean" then
                    return false, "ip_reputation.allowed_ai_crawlers[" .. i
                        .. "].enabled must be a boolean"
                end
                if item.require_forward_confirm ~= nil
                        and type(item.require_forward_confirm) ~= "boolean" then
                    return false, "ip_reputation.allowed_ai_crawlers[" .. i
                        .. "].require_forward_confirm must be a boolean"
                end
            end
        end
    end

    -- ------------------------------------------------------------------
    -- mysql_monitor: opt-in, so the section may be absent; when present its
    -- shape must be strict. Table names are identifiers, not free SQL: they
    -- are validated here instead of being quoted with Lua's %q (which is not
    -- MySQL escaping and changes meaning under ANSI_QUOTES/NO_BACKSLASH_ESCAPES).
    -- ------------------------------------------------------------------
    local mm = config.mysql_monitor
    if mm ~= nil then
        if type(mm) ~= "table" then
            return false, "mysql_monitor must be a table"
        end
        if mm.enabled ~= nil and type(mm.enabled) ~= "boolean" then
            return false, "mysql_monitor.enabled must be a boolean"
        end
        if mm.cnf ~= nil then
            if type(mm.cnf) ~= "string" or mm.cnf == "" or mm.cnf:sub(1, 1) ~= "/" then
                return false, "mysql_monitor.cnf must be an absolute path"
            end
            if mm.cnf:find("[\r\n%z]") then
                return false, "mysql_monitor.cnf contains invalid characters"
            end
        end
        if mm.top_queries ~= nil
                and (type(mm.top_queries) ~= "number" or math.floor(mm.top_queries) ~= mm.top_queries) then
            return false, "mysql_monitor.top_queries must be an integer"
        end
        if mm.tables ~= nil then
            if type(mm.tables) ~= "table" then
                return false, "mysql_monitor.tables must be a table"
            end
            local function valid_identifier(s)
                return type(s) == "string" and #s >= 1 and #s <= 64
                    and s:match("^[%w_$]+$") ~= nil
            end
            for db, list in pairs(mm.tables) do
                if not valid_identifier(db) then
                    return false, "mysql_monitor.tables has invalid database name: "
                        .. tostring(db)
                end
                if type(list) ~= "table" then
                    return false, "mysql_monitor.tables['" .. db .. "'] must be an array"
                end
                for i, t in ipairs(list) do
                    if not valid_identifier(t) then
                        return false, "mysql_monitor.tables['" .. db .. "'][" .. i
                            .. "] is not a valid table identifier"
                    end
                end
            end
        end
    end

    -- ------------------------------------------------------------------
    -- kernel_ip_blocking: cross-field validation (Design §11.3)
    -- ------------------------------------------------------------------
    local kb = config.kernel_ip_blocking
    if kb ~= nil and type(kb) ~= "table" then
        return false, "kernel_ip_blocking must be a table"
    end
    if type(kb) == "table" then
        -- Normalize and type-check before ANY cross-field comparison. In
        -- particular, a string interval/TTL must never reach Lua's `<`.
        local kb_result = cs.normalize_node(_M.schema.fields.kernel_ip_blocking, kb, {
            path = "kernel_ip_blocking",
            reject_unknown = true,
        })
        if #kb_result.errors > 0 then
            return false, table.concat(kb_result.errors, "; ")
        end
        kb = kb_result.value

        -- interval consistency
        if kb.reconcile_interval and kb.batch_interval then
            if kb.reconcile_interval < kb.batch_interval then
                return false, string.format(
                    "kernel_ip_blocking.reconcile_interval (%d) must be >= batch_interval (%d)",
                    kb.reconcile_interval, kb.batch_interval)
            end
        end

        -- TTL hierarchy
        if kb.cc then
            if kb.cc.max_ttl and kb.cc.ttl and kb.cc.max_ttl < kb.cc.ttl then
                return false, string.format(
                    "kernel_ip_blocking.cc.max_ttl (%d) must be >= cc.ttl (%d)",
                    kb.cc.max_ttl, kb.cc.ttl)
            end
            -- CC requires at least one rule_id to be actionable in enforce mode
            if kb.cc.enabled == true and kb.mode == "enforce" then
                local rule_ids = kb.cc.rule_ids
                if not rule_ids or #rule_ids == 0 then
                    return false, "kernel_ip_blocking.cc.enabled requires non-empty cc.rule_ids in enforce mode"
                end
            end
        end
        if kb.scanner then
            local flag_dur = 600
            if config.ip_reputation ~= nil and type(config.ip_reputation) ~= "table" then
                return false, "ip_reputation must be a table"
            end
            if type(config.ip_reputation) == "table" then
                local raw_flag_dur = config.ip_reputation.flag_duration
                if raw_flag_dur ~= nil then
                    local numeric_flag_dur = tonumber(raw_flag_dur)
                    if not numeric_flag_dur then
                        return false, "ip_reputation.flag_duration must be numeric"
                    end
                    flag_dur = numeric_flag_dur
                end
            end
            if kb.scanner.max_ttl and kb.scanner.max_ttl < flag_dur then
                return false, string.format(
                    "kernel_ip_blocking.scanner.max_ttl (%d) must be >= ip_reputation.flag_duration (%d)",
                    kb.scanner.max_ttl, flag_dur)
            end
        end

        -- enforce-mode gates
        local _enabled = kb.enabled
        local _mode = kb.mode
        if _enabled == true and _mode == "enforce" then
            if kb.topology ~= "direct" then
                return false, "kernel_ip_blocking: enforce mode requires topology='direct'"
            end
            if not kb.protected_addresses or #kb.protected_addresses == 0 then
                return false, "kernel_ip_blocking: enforce mode requires non-empty protected_addresses"
            end
            if not kb.protected_ports or #kb.protected_ports == 0 then
                return false, "kernel_ip_blocking: enforce mode requires non-empty protected_ports"
            end
            if kb.fail_policy ~= "open" then
                return false, "kernel_ip_blocking: v1 only supports fail_policy='open'"
            end
            if kb.scope ~= "web" then
                return false, "kernel_ip_blocking: v1 only supports scope='web'"
            end
            -- at least one address family must be enabled
            local v4 = kb.ipv4 and kb.ipv4.enabled
            local v6 = kb.ipv6 and kb.ipv6.enabled
            if not v4 and not v6 then
                return false, "kernel_ip_blocking: enforce mode requires at least one enabled address family"
            end
            -- ipv6.enabled=true with only IPv4 protected_addresses builds an
            -- empty ip6 drop chain: the knob looks on but blocks nothing.
            if v6 then
                local has_v6_addr = false
                for _, a in ipairs(kb.protected_addresses or {}) do
                    if type(a) == "string" and a:find(":", 1, true) then
                        has_v6_addr = true
                        break
                    end
                end
                if not has_v6_addr then
                    return false, "kernel_ip_blocking: ipv6.enabled requires at least one IPv6 "
                        .. "protected_address (otherwise the ip6 drop chain has no target)"
                end
            end
        end

        -- cc.ttl range check (design §11.2)
        if kb.cc and kb.cc.ttl then
            if kb.cc.ttl < 60 or kb.cc.ttl > 3600 then
                return false, "kernel_ip_blocking.cc.ttl must be between 60 and 3600"
            end
        end

        -- enforce_ready is only meaningful when cc.enabled=true (not an error, but warn-log)
        -- cc.enabled && enforce_ready=false is CC observe-only — valid per design §11.5

        -- IPv6 safety knobs
        if kb.ipv6 and kb.ipv6.prefix_aggregation ~= false then
            return false, "kernel_ip_blocking.ipv6.prefix_aggregation must be false in v1"
        end
    end

    -- Alerting webhook URL validation (prevent SSRF). Delegate to the single
    -- source of truth (alerting.validate_webhook_url) so the save-time check
    -- cannot drift from the send-time check. Lazy require to avoid a circular
    -- dependency (alerting -> config); by the time validate_config() runs both
    -- modules are fully loaded.
    if config.alerting and config.alerting.webhook_url and config.alerting.webhook_url ~= "" then
        local alerting = require "core.alerting"
        -- Domain-shaped webhook hosts get a live DNS re-verification. When the
        -- save is triggered by a controller that only touched an UNRELATED
        -- section (geoip, frequency, waf rules, ...), skipping the probe is
        -- safe: the URL was already verified when it was first saved, and a
        -- fresh probe here only adds fail-closed denial risk when nameserver
        -- reachability is unstable. The send-time guard (send_webhook) still
        -- re-checks with DNS on every dispatch.
        local ok, err = alerting.validate_webhook_url(config.alerting.webhook_url)
        if not ok then
            return false, "alerting.webhook_url " .. tostring(err)
        end
    end

    -- GeoIP custom mirror URLs: same SSRF gate as webhooks. The built-in
    -- defaults are exempt (public endpoints, avoids a DNS probe on every
    -- save); any operator-customized URL gets the full check.
    --
    -- A live DNS probe (resty.dns.resolver) is only triggered when the geoip
    -- section itself actually changed on this save. If the current on-disk
    -- value equals the incoming value, the URL was already verified the
    -- first time it was stored — re-running the resolver now adds fail-closed
    -- denial risk (nameserver unreachable, restricted network) without any
    -- new SSRF surface.
    do
        local geoip_cfg = config.geoip
        if type(geoip_cfg) == "table" then
            local defaults = {
                update_url = "https://download.maxmind.com/app/geoip_download",
                cdn_url = "https://cdn.jsdelivr.net/npm/geolite2-city@latest/GeoLite2-City.mmdb",
            }
            -- The previous on-disk values for these two fields, so we can
            -- detect "unchanged" and skip the probe.
            local prev_cfg = config_data and config_data.geoip
            local prev = {}
            for _, f in ipairs({ "update_url", "cdn_url" }) do
                prev[f] = prev_cfg and prev_cfg[f]
            end

            for _, field in ipairs({ "update_url", "cdn_url" }) do
                local v = geoip_cfg[field]
                local changed = (v ~= prev[field])
                if type(v) == "string" and v ~= "" and v ~= defaults[field] then
                    -- Reuse the EXACT default-constants so a cosmetic
                    -- difference (trailing slash, case, query string) does not
                    -- trigger a live DNS probe + fail-closed denial on a
                    -- harmless mirror change.
                    if v == GEOIP_UPDATE_URL or v == GEOIP_CDN_URL
                            or v:find("jsdelivr%.net", 1, true)
                            or v:find("P3TERX/GeoLite", 1, true)
                            or v:find("Loyalsoldier/geoip", 1, true)
                            or v:find("download%.maxmind%.com", 1, true) then
                        -- Known-benign public mirror: literal-host check only.
                        local host = v:match("^https://([^/]+)")
                        if not host or host:find(":", 1, true) then
                            return false, "geoip." .. field .. " must be a plain https host[:port]"
                        end
                    elseif changed then
                        -- Only re-probe when the value actually changed on this
                        -- save. Unchanged URLs were verified when first stored.
                        local alerting = require "core.alerting"
                        local ok, err = alerting.validate_webhook_url(v)
                        if not ok then
                            return false, "geoip." .. field .. " " .. tostring(err)
                        end
                    end
                end
            end
            -- geodb_path: reject shell metacharacters to prevent injection in
            -- os.execute() calls (geoip.lua uses lfs.mkdir now, but validate
            -- here for defense-in-depth and future-proofing).
            local path = geoip_cfg.geodb_path
            if type(path) == "string" and path ~= "" then
                if path:match('[;&|`$()<>]') then
                    return false, "geoip.geodb_path contains invalid characters"
                end
            end
        end
    end

    -- Whitelist entry format validation. The schema only checks items="string",
    -- so malformed entries like "999.1.1.1" would pass and persist — silently
    -- defeating the is_whitelisted/promote gate (the API layer validates via
    -- validate_whitelist_entry, but POST /config and import bypass that).
    if config.ip_reputation and config.ip_reputation.whitelist then
        local ir = require "core.ip_reputation"
        for i, entry in ipairs(config.ip_reputation.whitelist) do
            if not ir.validate_whitelist_entry(entry) then
                return false, string.format("ip_reputation.whitelist[%d]: " ..
                    "invalid IP or CIDR %q", i, tostring(entry))
            end
        end
    end

    -- Crawler exemption lists and fetch sources.
    --
    -- cidr.match_any() (used by is_crawler_exempt) only understands IPv4
    -- math. A malformed entry is a silent dead rule; a too-broad CIDR is a
    -- silent exemption for the whole range. Reject both at save time.
    if type(config.ip_reputation) == "table" then
        local ip_rep = config.ip_reputation

        local function validate_crawler_ip(entry, allow_cidr)
            if type(entry) ~= "string" or entry == "" then
                return false, "must be a non-empty string"
            end
            if entry:find(":", 1, true) then
                if allow_cidr then
                    return false, "IPv6 is not supported in this list"
                end
                return helpers.is_valid_ip(entry)
            end
            local pos = entry:find("/")
            if not pos then
                return helpers.is_valid_ip(entry)
            end
            if not allow_cidr then
                return false, "CIDR is not allowed in this list"
            end
            local subnet = entry:sub(1, pos - 1)
            local bits = tonumber(entry:sub(pos + 1))
            if not bits or bits < 1 or bits > 32 then
                return false, "invalid IPv4 CIDR"
            end
            -- Mirror the allow-list floor: a /8-or-broader crawler exemption
            -- would neutralise the soft-category rules for a whole provider
            -- allocation.
            if bits <= 8 then
                return false, "CIDR prefix too broad (must be > /8)"
            end
            if not cidr.parse_ipv4(subnet) then
                return false, "invalid IPv4 CIDR"
            end
            return true
        end

        if type(ip_rep.crawler_ip_whitelist) == "table" then
            for i, entry in ipairs(ip_rep.crawler_ip_whitelist) do
                local ok, err = validate_crawler_ip(entry, true)
                if not ok then
                    return false, string.format(
                        "ip_reputation.crawler_ip_whitelist[%d]: %s", i, tostring(err))
                end
            end
        end
        if type(ip_rep.crawler_ip_verified) == "table" then
            for i, entry in ipairs(ip_rep.crawler_ip_verified) do
                local ok, err = validate_crawler_ip(entry, false)
                if not ok then
                    return false, string.format(
                        "ip_reputation.crawler_ip_verified[%d]: %s", i, tostring(err))
                end
            end
        end

        -- crawler_import_dir is a read path for the fetch fallback. Constrain
        -- it to an absolute directory under the VeryNginx install root so a
        -- config edit cannot make the panel read arbitrary host files.
        local import_dir = ip_rep.crawler_import_dir
        if type(import_dir) == "string" and import_dir ~= "" then
            if import_dir:sub(1, 1) ~= "/" or import_dir:find("%.%.") then
                return false, "ip_reputation.crawler_import_dir must be an absolute path with no '..'"
            end
            local root = home_path():sub(1, -2) -- strip trailing '/'
            -- Production MODULE_ROOT is absolute (/opt/verynginx/). Test rigs
            -- load via a relative lpath ("verynginx/"), so resolve it against
            -- cwd here instead of skipping the check entirely.
            if root:sub(1, 1) ~= "/" then
                local cwd = os.getenv("PWD") or ""
                root = (cwd ~= "" and cwd .. "/" or "") .. root:gsub("^%./", "")
            end
            if root:sub(1, 1) == "/"
                and import_dir ~= root
                and import_dir:sub(1, #root + 1) ~= root .. "/" then
                return false, "ip_reputation.crawler_import_dir must be under " .. root
            end
        end

        -- allowed_ai_crawlers: each entry must carry a safe key, a compilable
        -- UA regex and at least one PTR domain. Without domains the DNS check
        -- can never verify the claim, and a claim that cannot be verified
        -- must not be accepted (it would let a forged UA through).
        if type(ip_rep.allowed_ai_crawlers) == "table" then
            if #ip_rep.allowed_ai_crawlers > 32 then
                return false, "ip_reputation.allowed_ai_crawlers: too many entries (max 32)"
            end
            for i, entry in ipairs(ip_rep.allowed_ai_crawlers) do
                if type(entry) ~= "table" then
                    return false, string.format("ip_reputation.allowed_ai_crawlers[%d]: must be a table", i)
                end
                if type(entry.key) ~= "string" or not entry.key:match("^[%w_-]+$") or #entry.key > 32 then
                    return false, string.format("ip_reputation.allowed_ai_crawlers[%d].key: invalid", i)
                end
                if type(entry.ua_pattern) ~= "string" or #entry.ua_pattern == 0 or #entry.ua_pattern > 500 then
                    return false, string.format("ip_reputation.allowed_ai_crawlers[%d].ua_pattern: invalid", i)
                end
                -- Validate the regex when the compile API exists. Minimal
                -- test rigs without it degrade (like matcher/compare.lua)
                -- rather than rejecting every config wholesale.
                if ngx.re and type(ngx.re.compile) == "function" then
                    local compiled, cerr = pcall(ngx.re.compile, entry.ua_pattern, "isjo")
                    if not compiled or not cerr then
                        return false, string.format("ip_reputation.allowed_ai_crawlers[%d].ua_pattern: bad regex: %s",
                            i, tostring(cerr))
                    end
                end
                if type(entry.domains) ~= "table" or #entry.domains == 0 then
                    return false, string.format(
                        "ip_reputation.allowed_ai_crawlers[%d].domains: at least one PTR domain required", i)
                end
                for j, d in ipairs(entry.domains) do
                    if type(d) ~= "string" or d == "" or #d > 253
                        or d:find("[/\\]") or d:find("%s") then
                        return false, string.format(
                            "ip_reputation.allowed_ai_crawlers[%d].domains[%d]: invalid domain", i, j)
                    end
                end
            end
        end

        -- crawler_sources URLs are fetched server-side. Apply the same HTTPS +
        -- non-private-host gate as webhooks/GeoIP mirrors so a config edit
        -- cannot turn the panel into an SSRF launcher.
        if type(ip_rep.crawler_sources) == "table" then
            local alerting = require "core.alerting"
            for i, src in ipairs(ip_rep.crawler_sources) do
                if type(src) ~= "table" then
                    return false, string.format(
                        "ip_reputation.crawler_sources[%d]: must be a table", i)
                end
                for _, field in ipairs({ "url", "mirror" }) do
                    local v = src[field]
                    if type(v) == "string" and v ~= "" then
                        local sok, serr = alerting.validate_webhook_url(v)
                        if not sok then
                            return false, string.format(
                                "ip_reputation.crawler_sources[%d].%s: %s",
                                i, field, tostring(serr))
                        end
                    end
                end
            end
        end
    end

    return true
end

-- ---------------------------------------------------------------------------
-- Hot-reload check: compare shared dict hash, zero file I/O on miss
-- ---------------------------------------------------------------------------
function _M.check_update()
    local shared = test_shared or ngx.shared.vn_config
    if not shared then
        return
    end
    local remote_hash = shared:get("config_hash")
    if remote_hash and remote_hash ~= _M.local_hash and remote_hash ~= attempted_hash then
        -- Only attempt a given remote hash once: if load_from_file fails
        -- (e.g. corrupt config.json that we deliberately keep serving the
        -- previous in-memory config for), we must not loop re-reading it on
        -- every sampled request — that would be an I/O storm. A held save
        -- lock is NOT such a failure — it is a transient "save in flight",
        -- so the attempt must stay retryable: burning attempted_hash here
        -- would permanently skip this hash on this worker and leave it
        -- serving stale config until the NEXT save bumps the hash.
        if shared:get("config_save_lock") then
            return
        end
        attempted_hash = remote_hash
        _M.load_from_file()
    end
end

-- dkjson RAISES on malformed JSON instead of returning nil. Every decode of
-- on-disk state must go through this wrapper: a corrupt config.json is handled
-- by the fallback paths in load_from_file (retain previous in-memory config /
-- shipped defaults / schema defaults), never by killing init_by_lua.
local function decode_json(data)
    local ok, result = pcall(json.decode, data)
    if not ok then
        return nil
    end
    return result
end

-- Shipped defaults for the boot-time fallback: decode
-- configs/config.default.json; when it is missing or invalid, use pure
-- schema defaults (an empty table lets normalize_defaults fill in every
-- field). The operator's on-disk file is intentionally left untouched so
-- it remains recoverable — same policy as the corrupt-file boot path.
local function load_shipped_defaults()
    local default_path = config_default_json_path()
    local f = io.open(default_path, "r")
    if f then
        local d = f:read("*all")
        f:close()
        local t = decode_json(d)
        if type(t) == "table" then
            return t
        end
    end
    return {}
end

-- Empty Lua tables are ambiguous in JSON: dkjson encodes them as `[]`, so a
-- single GET/POST /config round-trip turns every empty dict-shaped section
-- into an array — after which dict lookups (config.backend_upstream[name],
-- config.matcher[ref], config.backend_upstream[rule.upstream] in validation)
-- silently stop working and downstream writers see the wrong shape. Tag the
-- known dict-shaped sections so they encode as {} (dkjson __jsontype) and so
-- files previously corrupted to [] heal on the next load.
local DICT_SECTIONS = { matcher = true, response = true, backend_upstream = true, rule = true, plugin = true }
local OBJECT_META = { __jsontype = "object" }

local function mark_dict_sections(cfg)
    if type(cfg) ~= "table" then
        return cfg
    end
    for name in pairs(DICT_SECTIONS) do
        local t = cfg[name]
        if type(t) == "table" and next(t) == nil and getmetatable(t) == nil then
            setmetatable(t, OBJECT_META)
        end
    end
    return cfg
end

-- ---------------------------------------------------------------------------
-- Canonical JSON serialization: the version carrier and the on-disk write
-- ---------------------------------------------------------------------------
--
-- dkjson encodes tables in pairs() order, which follows the table's internal
-- hash layout: two decodes of the SAME document yield different byte
-- sequences. The legacy save path encoded that parse layout, so every save
-- re-shuffled the on-disk key order and re-rolled the version hash even
-- when the content did not change, and versions were not comparable across
-- a reload. The canonical writer removes the layout dependency: string keys
-- are emitted sorted (byte-wise), arrays in order, and leaves through
-- dkjson so number formatting and string escaping stay byte-identical to
-- the legacy output. Empty tables render as [] except dict-shaped sections,
-- which keep the legacy OBJECT_META / DICT_SECTIONS {} rendering.
local INDENT_UNIT = "  "

local function canonical_value(value, pad, key)
    local t = type(value)
    if t ~= "table" then
        if value == nil then
            return "null"
        end
        return json.encode(value)
    end
    local meta = getmetatable(value)
    if next(value) == nil then
        if (meta and meta.__jsontype == "object") or (key and DICT_SECTIONS[key]) then
            return "{}"
        end
        return "[]"
    end
    local pretty = pad ~= nil
    local child_pad = pretty and pad .. INDENT_UNIT or nil
    -- JSON array: a pure 1..n numeric sequence (what dkjson decodes [] into)
    local count, max_key, is_array = 0, 0, true
    for k in pairs(value) do
        count = count + 1
        if type(k) == "number" then
            if k > max_key then max_key = k end
        else
            is_array = false
        end
    end
    if is_array and max_key == count then
        local parts = {}
        for i = 1, max_key do
            parts[i] = canonical_value(value[i], child_pad)
        end
        if pretty then
            -- legacy on-disk layout: "[" sits on the key line, the first
            -- element inline after it, further elements one per line at the
            -- child indent, "]" right after the last element.
            local body = parts[1]
            for i = 2, max_key do
                body = body .. ",\n" .. child_pad .. parts[i]
            end
            return "[" .. body .. "]"
        end
        return "[" .. table.concat(parts, ",") .. "]"
    end
    -- object: keys sorted byte-wise so the byte stream depends only on the
    -- content, not on the table's parse layout.
    local keys = {}
    for k in pairs(value) do
        keys[#keys + 1] = type(k) == "string" and k or tostring(k)
    end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do
        parts[#parts + 1] = (pretty and child_pad or "") .. json.encode(k) .. ":"
            .. canonical_value(value[k], child_pad, k)
    end
    if pretty then
        return "{\n" .. table.concat(parts, ",\n") .. "\n" .. pad .. "}"
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

-- Public: canonical_json(value) -> compact deterministic bytes (the form
-- hashed into the version); canonical_json(value, true) -> the 2-space
-- pretty form written to configs/config.json.
function _M.canonical_json(value, pretty)
    return canonical_value(value, pretty and "" or nil, nil)
end

-- ---------------------------------------------------------------------------
-- Load config from file
-- ---------------------------------------------------------------------------
local function load_from_file_unprotected()
    local path = config_json_path()
    local file = io.open(path, "r")
    if not file then
        ngx.log(ngx.WARN, "config file not found at ", path, ", using defaults")
        return false
    end

    local data = file:read("*all")
    file:close()

    local config = decode_json(data)
    local file_corrupt = (config == nil)
    if config then
        mark_dict_sections(config)
    end

    if not config then
        ngx.log(ngx.ERR, "config.json decode error at ", path,
                " — will NOT overwrite. Retaining previous config if already loaded.")
        if _M.local_hash then
            -- A good config is already in memory: keep serving it and leave
            -- the broken file untouched so the operator can repair it. This
            -- also prevents an every-100-request reload storm: local_hash and
            -- the shared config_hash stay equal, so check_update() no-ops.
            return false
        end
        -- Boot with a corrupt file and no prior good config: fall back to the
        -- shipped defaults IN-MEMORY ONLY. We deliberately do not clobber the
        -- operator's file, so it remains recoverable. file_corrupt stays true
        -- so the apply path below skips any on-disk writes / shared-hash set.
        local default_path = config_default_json_path()
        local default_file = io.open(default_path, "r")
        if default_file then
            local default_data = default_file:read("*all")
            default_file:close()
            config = decode_json(default_data)
        end
        if not config then
            ngx.log(ngx.ERR, "config.json and config.default.json both invalid, using schema defaults")
            return false
        end
        ngx.log(ngx.WARN, "config.json corrupt; serving shipped defaults in-memory (file left untouched)")
    end

    -- Auto-generate password_hash for admin entries with empty hash.
    -- Also recovers from the redacted sentinel "(redacted)" left by a prior
    -- bug (pre-bfffa3d) where GET /config redacted the hash and the Dashboard
    -- saved it back — the original hash is unrecoverable, so generate a new one.
    local auto_generated = false
    if type(config.admin) == "table" then
        local pw_mod = require "core.password_hash"
        for _, a in ipairs(config.admin) do
            if type(a) ~= "table" then
                return false
            end
            if a.password ~= nil then auto_generated = true end
            a.password = nil
            if not a.password_hash or a.password_hash == "" or a.password_hash == "(redacted)" then
                local pw = random.hex(12)
                a.password_hash = pw_mod.hash(pw)
                ngx.log(ngx.WARN, "config: generated admin password for '", a.user, "' (check config.json)")
                auto_generated = true
            end
        end
    elseif config.admin ~= nil then
        return false
    end
    if auto_generated then
        local shared = ngx.shared.vn_config
        local lock_key = "config_auto_save_lock"
        local lock_token = random.bytes(16)
        local lock_ttl = 30

        local got_lock = false
        local do_write = true
        if shared then
            got_lock = shared:add(lock_key, lock_token, lock_ttl)
            if got_lock then
                -- Re-check: another worker may have persisted the file while we computed
                local re_f = io.open(path, "r")
                if re_f then
                    local re_data = re_f:read("*all")
                    re_f:close()
                    local re_config = decode_json(re_data)
                    if type(re_config.admin) == "table" then
                        for _, a in ipairs(re_config.admin) do
                            if type(a) ~= "table" then goto next_admin end
                            if a.password_hash and a.password_hash ~= "" then
                                do_write = false
                                data = re_data
                                break
                            end
                            ::next_admin::
                        end
                    end
                end
            end
        end

        if do_write and not file_corrupt then
            mark_dict_sections(config)
            local encoded = json.encode(config, { indent = true })
            if atomic_write_json(path, encoded) then
                data = encoded
            end
        elseif not got_lock then
            -- Lost the lock race: re-read the persisted file so our in-memory
            -- password_hash matches what was actually written to disk.
            local re_f = io.open(path, "r")
            if re_f then
                local re_data = re_f:read("*all")
                re_f:close()
                local re_config = decode_json(re_data)
                if type(re_config.admin) == "table" then
                    for _, a in ipairs(re_config.admin) do
                        if type(a) ~= "table" then goto next_admin end
                        for _, ca in ipairs(config.admin) do
                            if type(ca) ~= "table" then goto next_ca end
                            if ca.user == a.user and a.password_hash and a.password_hash ~= "" then
                                ca.password_hash = a.password_hash
                            end
                            ::next_ca::
                        end
                        ::next_admin::
                    end
                end
            end
        end

        if shared and shared:get(lock_key) == lock_token then
            shared:delete(lock_key)
        end
    end

    expand_matcher_json(config)
    local ok, err_or_normalized = validate_config(config)
    if not ok then
        if _M.local_hash ~= nil then
            -- Subsequent reload: retain the last-known-good in-memory
            -- config and leave the file untouched for repair.
            ngx.log(ngx.ERR, "config validation failed: ", err_or_normalized,
                    " — retaining last-known-good config")
            return false
        end
        -- First load in this process: there is no last-known-good to
        -- retain, and an empty config store would nil-index-crash every
        -- action (500 on all requests). Boot with the shipped defaults
        -- in-memory only — same policy as the corrupt-file boot; the
        -- operator's file stays on disk for repair.
        ngx.log(ngx.ERR, "config validation failed: ", err_or_normalized,
                " — no last-known-good config; booting with shipped defaults in-memory (file left untouched)")
        config = load_shipped_defaults()
        expand_matcher_json(config)
    end

    local normalized, normalize_errors = normalize_defaults(config, _M.schema)
    if #normalize_errors > 0 then
        if _M.local_hash ~= nil then
            -- Subsequent reload: retain the last-known-good in-memory
            -- config and leave the file untouched for repair.
            ngx.log(ngx.ERR, "config normalization failed: ",
                    table.concat(normalize_errors, "; "),
                    " — retaining last-known-good config")
            return false
        end
        -- First load, no last-known-good: boot with pure schema defaults
        -- in-memory only so the service keeps serving (auth fails closed).
        ngx.log(ngx.ERR, "config normalization failed: ",
                table.concat(normalize_errors, "; "),
                " — no last-known-good config; booting with pure schema defaults in-memory (file left untouched)")
        local pure_defaults, pure_errors = normalize_defaults({}, _M.schema)
        if #pure_errors > 0 then
            -- The schema's own defaults must never fail normalization;
            -- reaching here is a schema bug. Stay down and say so.
            ngx.log(ngx.ERR, "schema defaults failed normalization: ",
                    table.concat(pure_errors, "; "))
            return false
        end
        normalized = pure_defaults
    end
    local compiled = compile_runtime_snapshot(normalized)
    set_config_store(compiled)
    _M.local_hash = ngx.md5(data)

    -- Note: on the boot-corruption fallback path (file_corrupt == true, no
    -- prior good config) we still publish the in-memory default hash so every
    -- worker converges on the same hash and check_update() stays stable. The
    -- corrupt on-disk file is intentionally NOT overwritten (kept for repair).
    local shared = ngx.shared.vn_config
    if shared then
        dict_guard.set(shared, "config.hash", "config_hash", _M.local_hash)
    end

    return true
end

-- Invalid user configuration must not abort init_by_lua. Nothing is published
-- until the complete normalized snapshot is ready, so a failure retains the
-- previous last-known-good in-memory configuration.
function _M.load_from_file()
    local ok, result = xpcall(load_from_file_unprotected, debug.traceback)
    if not ok then
        ngx.log(ngx.ERR, "config loading failed; retaining previous config: ", tostring(result))
        return false
    end
    return result
end

-- ---------------------------------------------------------------------------
-- Durable atomic JSON write: unique 0600 tmp + fsync + mode + rename + dir
-- fsync (shared implementation in core.fs).
-- The previous tmp+rename (no fsync) left the rename target's data in the page
-- cache; a crash between write and rename could truncate config.json, which on
-- next boot decodes to nil and (historically) overwrote all rules with defaults.
-- fsync makes the persisted config survive a power loss.
-- ---------------------------------------------------------------------------
atomic_write_json = function(final_path, encoded)
    -- Unique O_EXCL 0600 temp (never a reused fixed .tmp that could carry an
    -- old 0666 mode), final 0640 applied before rename, fsync file + dir.
    return fs.write_atomic(final_path, encoded, 416, {
        fsync = true,
        dir_sync = true,
    })
end

local function prune_backups(keep_count)
    local backup_dir = home_path() .. "configs/backups/"
    local files = {}
    local ok, lfs = pcall(require, "lfs")
    if ok then
        for f in lfs.dir(backup_dir) do
            if f:match("^config%.") then
                table.insert(files, f)
            end
        end
    else
        -- No lfs → no directory listing. The previous io.popen("ls -1t ...")
        -- fallback was a shell-injection surface keyed on the install prefix
        -- and silently misbehaved on exotic paths. Skipping the prune only
        -- means backups accumulate until a lfs-capable run prunes them.
        ngx.log(ngx.WARN, "config: lfs unavailable, skipping backup prune (backups may accumulate)")
        return
    end
    -- Epoch-second timestamps are fixed-width until 2286, so lexical order
    -- equals numeric order; newest (largest) first.
    table.sort(files, function(a, b) return a > b end)
    for i = keep_count + 1, #files do
        os.remove(backup_dir .. files[i])
    end
end

local function make_backup(final_path)
    local timestamp = math.floor(ngx and ngx.time() or os.time())
    local backup_dir = home_path() .. "configs/backups/"
    local backup_path = backup_dir .. "config." .. timestamp .. ".json"
    local mok, merr = fs.mkdir_p(backup_dir, 493)  -- 0755 for new dirs only
    if not mok then return nil, merr end
    -- A missing current config is NOT a backup failure: there is simply
    -- nothing to back up yet (first save on a fresh install, or a clean
    -- CI checkout). Only a real copy error blocks the publish.
    local probe = io.open(final_path, "rb")
    if not probe then
        return true, "no existing config to back up"
    end
    local data, read_err = probe:read("*all")
    probe:close()
    if data == nil then return nil, read_err or "backup read failed" end
    local copied, copy_err = fs.write_atomic(backup_path, data, 416)  -- 0640
    if not copied then return nil, copy_err end
    prune_backups(10)
    return backup_path
end


-- ---------------------------------------------------------------------------
-- Lock helpers (token-based, with refresh)
-- ---------------------------------------------------------------------------
local function refresh_save_lock(lock_key, lock_token, lock_ttl)
    local shared = ngx.shared.vn_config
    if not shared then
        return
    end
    if shared:get(lock_key) == lock_token then
        shared:expire(lock_key, lock_ttl)
    end
end

local function release_save_lock(lock_key, lock_token)
    local shared = ngx.shared.vn_config
    if not shared then
        return
    end
    if shared:get(lock_key) == lock_token then
        shared:delete(lock_key)
    end
end

-- ---------------------------------------------------------------------------
-- Save config: validate + backup + atomic write + activate
-- ---------------------------------------------------------------------------
function _M.save(config, opts)
    local shared = test_shared or ngx.shared.vn_config
    local lock_key = "config_save_lock"
    -- Use the CURRENT effective config for the lock TTL, not the incoming
    -- (unvalidated) payload. A malformed value here would raise in math.max
    -- before validate_config() ever ran; and a save that changes the TTL
    -- should not change how long its own lock is held.
    local lock_ttl = tonumber(config_data and config_data.config_save_lock_ttl) or 60
    lock_ttl = math.min(math.max(lock_ttl, 5), 300)
    local skip_lock = opts and opts._skip_lock
    local lock_token

    if shared and not skip_lock then
        lock_token = random.bytes(16)
        local locked = shared:add(lock_key, lock_token, lock_ttl)
        if not locked then
            return false, "config save is already running"
        end
    end

    -- Run the save body inside a protected call so a thrown Lua error (e.g. an
    -- unexpected FFI/IO failure) can never leave config_save_lock held. Early
    -- `return false, msg` results propagate normally and are re-emitted.
    local function do_save()
    -- Optimistic concurrency control.
    --
    -- The dashboard edits the WHOLE config: GET /config, change one field,
    -- POST the result back. Two tabs (or two operators) doing that at once
    -- used to end with the later save silently reverting the earlier one —
    -- no error, no warning, the operator's change just gone.
    --
    -- The check runs INSIDE the save lock: the version is read from the
    -- shared dict, which every save updates, so holding the lock makes
    -- read-compare-write atomic against other savers.
    --
    -- `expected_version` is optional on purpose: scripts and older clients
    -- that do not send the config version header (X-Config-Hash, or If-Match
    -- on servers that pass it through) keep working — last write wins, as
    -- before. Only a client that says which version it read can be told it
    -- is stale.
    local expected = opts and opts.expected_version
    if expected and expected ~= "" then
        local current = (shared and shared:get("config_hash")) or _M.local_hash
        if current and current ~= expected then
            return false, "config_changed"
        end
    end
    -- Preserve real password_hash when incoming value is the redacted
    -- sentinel "(redacted)" returned by GET /config.  Without this, saving
    -- any config change from the dashboard would overwrite the real hash
    -- and lock out all admins.
    if type(config.admin) == "table" then
        for _, a in ipairs(config.admin) do
            if type(a) ~= "table" then return false, "admin entries must be tables" end
            if a.password_hash == "(redacted)" and type(config_data.admin) == "table" then
                for _, ca in ipairs(config_data.admin) do
                    if type(ca) ~= "table" then goto next_saved_admin end
                    if ca.user == a.user and ca.password_hash
                            and ca.password_hash ~= "(redacted)" then
                        a.password_hash = ca.password_hash
                        break
                    end
                    ::next_saved_admin::
                end
            end
        end
    end

    -- Preserve real session_secret when incoming value is the redacted
    -- sentinel "(redacted)" returned by GET /config.  Without this, saving
    -- any config change from the dashboard would overwrite the real secret
    -- with the literal string "(redacted)", invalidating all sessions and
    -- allowing session forgery with the known constant key.
    if config.security and config.security.session_secret == "(redacted)"
            and config_data.security and config_data.security.session_secret
            and config_data.security.session_secret ~= "(redacted)" then
        config.security.session_secret = config_data.security.session_secret
    end

    -- Preserve real GeoIP credentials when the incoming value is the
    -- "(redacted)" sentinel returned by GET /config, GET /config/export or
    -- GET /geoip/config — same contract as password_hash/session_secret.
    -- All three keys share the loop: a new credential added to the schema
    -- must be added to the list or a dashboard save would silently clear it.
    if type(config.geoip) == "table" then
        for _, k in ipairs({ "license_key", "abuseipdb_key", "ipinfo_token" }) do
            if config.geoip[k] == "(redacted)" then
                local cur = config_data.geoip and config_data.geoip[k]
                if type(cur) == "string" and cur ~= "(redacted)" then
                    config.geoip[k] = cur
                else
                    config.geoip[k] = ""
                end
            end
        end
    end

    -- Password complexity check before auto-hashing.
    if type(config.admin) == "table" then
        for _, a in ipairs(config.admin) do
            if type(a.password) == "string" and #a.password > 0 then
                if #a.password < 8 then
                    release_save_lock(lock_key, lock_token)
                    return false, "admin password must be at least 8 characters"
                end
                if not a.password:find("[A-Z]") then
                    release_save_lock(lock_key, lock_token)
                    return false, "admin password must contain at least one uppercase letter"
                end
                if not a.password:find("[a-z]") then
                    release_save_lock(lock_key, lock_token)
                    return false, "admin password must contain at least one lowercase letter"
                end
                if not a.password:find("[0-9]") then
                    release_save_lock(lock_key, lock_token)
                    return false, "admin password must contain at least one digit"
                end
                if not a.password:find("[^A-Za-z0-9]") then
                    release_save_lock(lock_key, lock_token)
                    return false, "admin password must contain at least one special character"
                end
            end
        end
    end

    -- Hash plaintext passwords in admin entries before validation.
    -- Returns (ok, err_msg) so pcall + inner check both surface errors.
    local ok_hash, hash_ok, hash_err = pcall(function()
        local password_hash_mod = require "core.password_hash"
        if not password_hash_mod or not password_hash_mod.hash then
            return false, "password_hash module unavailable"
        end
        if type(config.admin) == "table" then
            for i, a in ipairs(config.admin) do
                if type(a) ~= "table" then return false, string.format("admin[%d] must be a table", i) end
                local plaintext = a.password
                if type(plaintext) == "string" and #plaintext > 0 then
                    local hashed = password_hash_mod.hash(plaintext)
                    if not hashed or hashed == "" then
                        return false, string.format("admin[%d]: password hash() returned nil", i)
                    end
                    a.password_hash = hashed
                end
                -- no plaintext admin password is persisted or retained
                a.password = nil
            end
        end
        return true, nil
    end)
    if not ok_hash or not hash_ok then
        release_save_lock(lock_key, lock_token)
        -- hash_err (inner return) or ok_hash itself (pcall error message)
        local msg = hash_err or (not ok_hash and tostring(hash_ok)) or "admin password hashing failed"
        return false, msg
    end

    -- validate (after expanding the matcherJson alias so the frequency
    -- matcher constraints below actually see those matchers)
    expand_matcher_json(config)
    local ok, err_or_normalized = validate_config(config)
    if not ok then
        release_save_lock(lock_key, lock_token)
        return false, err_or_normalized
    end

    local normalized, normalize_errors = normalize_defaults(config, _M.schema)
    if #normalize_errors > 0 then
        release_save_lock(lock_key, lock_token)
        return false, table.concat(normalize_errors, "; ")
    end

    -- base_uri is not a free-form setting: it is the management path that
    -- THREE layers must agree on — the nginx location block that serves the
    -- dashboard (/verynginx/static/ and /verynginx/), the Lua route matcher
    -- (api/init.lua), and the dashboard's own API calls. The nginx block is
    -- written at install time and only changes on reload, and the dashboard
    -- hard-codes the prefix, so changing base_uri alone produces a panel
    -- that cannot load its own assets or call its own API — verified by
    -- measurement: with base_uri changed, the dashboard page AND every
    -- static asset return 404, and only an SSH edit of config.json plus an
    -- nginx reload brings it back.
    --
    -- Rather than let a configuration save lock the operator out of their
    -- own panel, refuse the change here and say what it would take. The
    -- field stays in the schema (existing deployments may legitimately run
    -- a custom base_uri, set at install time or by hand) — only a CHANGE
    -- through this path is rejected.
    --
    -- The comparison runs on the NORMALIZED config: normalize_defaults
    -- fills an absent base_uri with the schema default ("/verynginx"), so
    -- comparing the raw submitted value would mistake a config that simply
    -- omitted the key for a change request on a deployment running a
    -- custom base_uri.
    local new_base = normalized.base_uri
    local cur_base = config_data and config_data.base_uri
    if new_base ~= nil and cur_base ~= nil and new_base ~= cur_base then
        release_save_lock(lock_key, lock_token)
        return false, "base_uri 不能通过配置修改（当前 " .. tostring(cur_base) ..
            "）：它同时决定 nginx 的管理路径 location 与面板自身的 API 前缀，" ..
            "只改配置会让面板的页面与静态资源全部 404。若确需更换，请手工编辑 " ..
            "configs/config.json 并同步修改 nginx 配置中的 location 后重载 nginx。"
    end

    local compiled = compile_runtime_snapshot(normalized)

    -- encode and hash: the on-disk bytes are the canonical form (sorted
    -- keys, deterministic layout) and the version is the md5 of exactly
    -- those bytes. load_from_file() hashes the raw file bytes it reads, so
    -- a reload of an untouched file re-publishes the same version, and a
    -- no-op save writes identical bytes and keeps the version stable.
    mark_dict_sections(normalized)
    local ok_enc, encoded = pcall(function()
        return _M.canonical_json(normalized, true)
    end)
    if not ok_enc then
        release_save_lock(lock_key, lock_token)
        return false, "encode failed: " .. tostring(encoded)
    end
    local new_hash = ngx.md5(encoded)

    -- prepare file paths
    local final_path = config_json_path()
    local backed_up, backup_err = make_backup(final_path)
    if not backed_up then
        release_save_lock(lock_key, lock_token)
        return false, "backup failed: " .. tostring(backup_err)
    end
    refresh_save_lock(lock_key, lock_token, lock_ttl)

    -- Durable atomic write: tmp + fsync + rename + dir fsync. Without the
    -- fsync a crash mid-write can leave config.json truncated, which on the
    -- next boot decodes to nil and (pre-fix) wiped every rule via the default
    -- fallback overwrite.
    local ok_write = atomic_write_json(final_path, encoded)
    if not ok_write then
        release_save_lock(lock_key, lock_token)
        return false, "atomic write to " .. final_path .. " failed"
    end

    -- capture previous config for lifecycle transition hooks
    local previous = deep_copy(config_data)

    -- activate
    set_config_store(compiled)
    _M.local_hash = new_hash
    if shared then
        dict_guard.set(shared, "config.hash", "config_backup_latest", final_path .. ".bak")
        dict_guard.set(shared, "config.hash", "config_hash", new_hash)
    end

    -- Post-activation: kernel blocking lifecycle transitions (Design §10.5).
    -- Must be called while holding the save lock to prevent generation bump race
    -- when concurrent workers POST /config (B14).
    pcall(function()
        local life = require "core.kernel_blocking.lifecycle"
        life.on_config_activated(previous, compiled)
    end)

        release_save_lock(lock_key, lock_token)

        return true
    end

    local ok, r1, r2 = xpcall(do_save, debug.traceback)
    -- Final safety net: release the lock in every case. On a clean early return
    -- do_save already released it (no-op here); on a thrown error this is the
    -- only thing that prevents the lock from staying held until TTL expiry.
    if shared and lock_token then
        release_save_lock(lock_key, lock_token)
    end
    if not ok then
        return false, "config save failed: " .. tostring(r1)
    end
    if r1 == false then
        return false, r2
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Atomic mutate: read-modify-save under the config_save lock.
-- Prevents lost updates when concurrent workers modify the same field
-- (e.g. whitelist add/remove races, B4).
-- @param mutator function(cfg) -> modified_cfg | (nil, error)
-- @return ok, error?
-- ---------------------------------------------------------------------------
function _M.atomic_mutate(mutator)
    local shared = ngx.shared.vn_config
    local lock_key = "config_save_lock"
    local lock_ttl = 60
    local lock_token = random.bytes(16)

    if shared then
        local locked = shared:add(lock_key, lock_token, lock_ttl)
        if not locked then
            return false, "config save is already running"
        end
    end

    -- Read current config from the runtime store inside the lock.
    -- (Reading from runtime — not disk — avoids file path issues in
    -- test environments; the lock ensures serialization so worker B
    -- always sees worker A's saved changes.)
    local current = deep_copy(config_data)
    if not current then
        release_save_lock(lock_key, lock_token)
        return false, "no active config"
    end

    -- Apply mutation
    local ok, modified, merr = pcall(mutator, current)
    if not ok then
        release_save_lock(lock_key, lock_token)
        return false, "mutator error: " .. tostring(modified)
    end
    if modified == nil then
        -- merr is the error from mutator
        release_save_lock(lock_key, lock_token)
        return false, tostring(merr or "mutator returned nil")
    end

    -- Save (skip lock acquisition — we already hold it)
    local save_ok, save_err = _M.save(modified, { _skip_lock = true })
    if not save_ok then
        release_save_lock(lock_key, lock_token)
        return false, tostring(save_err)
    end
    release_save_lock(lock_key, lock_token)
    return true
end
function _M.rollback(backup_path)
    local file, err = io.open(backup_path, "r")
    if not file then
        return false, "backup not found: " .. tostring(err)
    end
    local data = file:read("*all")
    file:close()
    local config = decode_json(data)
    if not config then
        return false, "backup decode failed"
    end
    return _M.save(config)
end

-- ---------------------------------------------------------------------------
-- Report current config as JSON string
-- ---------------------------------------------------------------------------
function _M.report()
    mark_dict_sections(config_data)
    local safe = deep_copy(config_data)
    if type(safe.admin) == "table" then
        for _, a in ipairs(safe.admin) do
            if type(a) == "table" then
                a.password = nil
                a.password_hash = "(redacted)"
            end
        end
    end
    if type(safe.security) == "table" and safe.security.session_secret ~= nil
            and safe.security.session_secret ~= "" then
        safe.security.session_secret = "(redacted)"
    end
    if type(safe.geoip) == "table" then
        for _, k in ipairs({ "license_key", "abuseipdb_key", "ipinfo_token" }) do
            if safe.geoip[k] ~= nil and safe.geoip[k] ~= "" then safe.geoip[k] = "(redacted)" end
        end
    end
    local ok, encoded = pcall(json.encode, safe)
    if not ok then return nil, tostring(encoded) end
    return encoded
end

-- Hash of the config currently in force.
--
-- Named current_hash() rather than version() on purpose: `config.version`
-- is the schema version field (read by crawler_ranges.lua), and defining
-- _M.version() would shadow it through the module table.
--
-- The hash is written to the shared dict on every save, so it is the one
-- value every worker agrees on (a worker's own local_hash can lag behind a
-- save made by another worker until check_update() runs). GET /config
-- publishes it in the X-Config-Hash response header (and, for standard
-- caching, a quoted ETag); full-config writers echo it back in the
-- X-Config-Hash request header so a stale write can be refused instead of
-- silently overwriting a concurrent edit.
--
-- X-Config-Hash, not the standard If-Match, is the primary carrier: on
-- this nginx (1.30.7) the not-modified response filter evaluates a
-- specific If-Match value against the RESPONSE ETag for 200 answers, and
-- a matching save's 200 reply carries no ETag (only GET /config sets
-- one), so the filter turns it into a 412 before the client learns the
-- save succeeded. If-Match is still accepted as a fallback for servers
-- whose responses do not pass through that filter in these shapes.
function _M.current_hash()
    local shared = test_shared or ngx.shared.vn_config
    local v = shared and shared:get("config_hash")
    return v or _M.local_hash or ""
end

-- Exposed for testing (not part of public API). Structural errors are a
-- validation result, never a Lua exception for callers on a request path.
function _M.validate_config(config)
    local ok, result, err = xpcall(function()
        return validate_config(config)
    end, debug.traceback)
    if not ok then
        return false, tostring(result)
    end
    return result, err
end

-- Exposed for testing: the matcherJson alias expansion that runs ahead of
-- validation on both the load and the atomic_mutate path.
function _M.expand_matcher_json(config)
    return expand_matcher_json(config)
end

-- Make config read-only (except for local_hash which is mutated at runtime)
setmetatable(_M, {
    __index = function(_, k)
        if k == "local_hash" then
            return rawget(_M, "local_hash")
        end
        return config_data[k]
    end,
    __newindex = function(t, k, v)
        if k == "local_hash" then
            rawset(t, k, v)
            return
        end
        error("config is readonly, use config.save()")
    end,
    __pairs = function()
        return pairs(config_data)
    end,
})

return _M