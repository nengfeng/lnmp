local _M = {}

_M.name = "filter"
_M.priority = 100
_M.default_enable = true
_M.critical = true

local config = require "core.config"

-- Throttle for the per-match line below.
--
-- That line fires once per request per matching log-mode rule, with no
-- limiting. It was harmless while error_log ran at crit and nothing below
-- crit was ever written; it is not harmless at warn, which is the level the
-- diagnostics need in order to exist at all. Log-mode rules recorded 5154
-- hits on this host in one day, so raising the level without this would bury
-- the messages the level was raised for — dict_guard's write failures, the
-- forced-eviction warnings, upstream errors behind the 502s.
--
-- Per rule and per worker, one line per interval, with the suppressed count
-- attached so "it is still matching" stays answerable. Rule hits are already
-- counted in metrics and recorded in waf-recent-hits.json, so the line is a
-- visibility aid, not a record of record.
local MATCH_LOG_INTERVAL = 60
local match_log_last = {}
local match_log_skipped = {}
-- Indirected so a test can drive the window without waiting a real minute.
local match_log_now = function() return ngx.now() end

--- Log a log-mode rule match, at most once per rule per interval.
local function log_rule_match(rule_id, rule_name)
    local now = match_log_now()
    local last = match_log_last[rule_id]
    if last and (now - last) < MATCH_LOG_INTERVAL then
        match_log_skipped[rule_id] = (match_log_skipped[rule_id] or 0) + 1
        return
    end
    local skipped = match_log_skipped[rule_id] or 0
    match_log_skipped[rule_id] = nil
    match_log_last[rule_id] = now
    if skipped > 0 then
        ngx.log(ngx.WARN, "waf: rule matched [", rule_id, "] ", rule_name,
            " (", skipped, " more suppressed in the last ",
            MATCH_LOG_INTERVAL, "s)")
    else
        ngx.log(ngx.WARN, "waf: rule matched [", rule_id, "] ", rule_name)
    end
end

--- Test seams: the throttle is the part worth pinning, and both it and its
-- clock are locals. Exposing them lets a test drive the window without standing
-- up the whole request path or waiting. Not used by production code.
_M._test_log_rule_match = log_rule_match

function _M._test_match_log_reset(now_override)
    match_log_last = {}
    match_log_skipped = {}
    if now_override then
        match_log_now = now_override
    end
end

local matcher = require "matcher.init"
local waf_manager = require "waf-rule-manager"
local ip_reputation = require "core.ip_reputation"
local crawler_verify = require "core.crawler_verify"

-- Synthetic rule identity for the DNS-verdict block, so the panel shows these
-- under a name an operator can recognise. It is deliberately NOT in
-- waf-rules.json: there is no matcher to configure, and a rule the UI could
-- disable would silently turn the DNS check off.
local CRAWLER_IDENTITY_RULE_ID = "vn_crawler_identity"
local CRAWLER_IDENTITY_RULE = { id = CRAWLER_IDENTITY_RULE_ID,
                                name = "Crawler Identity — DNS-verified vendor",
                                category = "bot", severity = "low" }
local tls_fingerprint = require "core.tls_fingerprint"
local javascript_verify = require "plugin.browser_verify.javascript_verify"
local metrics = require "core.metrics"
local host_match = require "core.host_match"
local geoip = nil -- lazy loaded in on_access()
local fingerprint_db = nil -- lazy loaded in on_access()
local evidence = nil -- lazy loaded (kernel blocking evidence)

-- Rule cache: avoids JSON-decoding all chunks on every request
local _rule_cache = { version = nil, hard_block = nil, challenge = nil }

local function split_rules(all_rules)
    local hard_block, challenge = {}, {}
    for _, rule in ipairs(all_rules) do
        if not rule.enable then goto continue end
        -- WAF rules never pass through the config-compile path, so
        -- pre-compute their matcher hot-path data (CRC + sorted conditions,
        -- recursing into Composite) here, once per rule load — otherwise
        -- every request re-does json.encode + crc32 + sort per definition.
        local rule_md = matcher.resolve(rule)
        if rule_md then
            matcher.precompute(rule_md)
            -- Persist the resolved definition on the worker-local rule object
            -- so the per-request matcher.resolve(rule) in evaluate_rules() is
            -- a single table read instead of re-walking config.matcher by name.
            rule._matcher_def = rule_md
        end
        local action = rule.action or "log"
        if action == "block" or action == "accept" then
            table.insert(hard_block, rule)
        elseif action == "challenge" then
            table.insert(challenge, rule)
        elseif action == "log" then
            table.insert(hard_block, rule)
        end
        ::continue::
    end
    table.sort(hard_block, function(a, b)
        -- tonumber guards legacy/corrupt rows: validate_rule rejects a
        -- non-numeric priority on save, but a rule written before that check
        -- must not turn the request path into a 500 on every evaluation.
        local pa, pb = tonumber(a.priority) or 100, tonumber(b.priority) or 100
        if pa ~= pb then return pa < pb end
        -- Deterministic tie-break: Lua's table.sort is unstable, so without
        -- it same-priority rules evaluate in arbitrary order — and which
        -- block rule records the hit (first match returns) became luck.
        return (a.id or "") < (b.id or "")
    end)
    table.sort(challenge, function(a, b)
        local pa, pb = tonumber(a.priority) or 100, tonumber(b.priority) or 100
        if pa ~= pb then return pa < pb end
        return (a.id or "") < (b.id or "")
    end)
    return hard_block, challenge
end
_M._split_rules = split_rules -- exported for unit tests (tie-break order)

-- Synthetic rule id for requests the scanner could not inspect (body over
-- body.max_size, args over max_args, parse failures). Previously each Args
-- condition fail-closed to "match", so whichever Args rule sorted first
-- claimed the hit — usually vn_sqli_0001 — mislabelling large legitimate
-- uploads as SQL injection and, on default installs (factory action=block),
-- 403ing them. One honest synthetic hit replaces that masquerade.
local UNINSPECTABLE_ID = "vn_body_uninspectable"

--- Record a single honest hit for a request whose body/args could not be
-- (fully) inspected, and honour body.on_error. on_error was previously read
-- only to decide whether to LOG the hit, so the advertised "fail_closed"
-- never blocked. Semantics now:
--   fail_closed -> block the request, attributed to vn_body_uninspectable
--                  (NOT a mislabelled sqli/xss rule); mirrors evaluate_rules'
--                  block branch so reputation/kernel-blocking see a normal
--                  block. Applies ONLY to suspicious causes (args overflow,
--                  parse failure) — never to a large body.
--   skip        -> pass silently, no hit.
--   log/match/unset -> record one synthetic hit and pass (observe; default).
-- LARGE-BODY causes (body_too_large / body_truncated — the ProcessPartial
-- prefix was scanned, only the unaffordable tail was skipped) are always
-- observe-only: a >max_size body is legitimate traffic (uploads, imports) and
-- must never be 403'd merely for being large. Per-rule opt-in stays available
-- via each Args condition's on_body_error.
-- Returns true when a hit was recorded (block or observe), false otherwise.
local BODY_SIZE_ERR = { body_too_large = true, body_truncated = true }
function _M._record_uninspectable(ctx)
    local err = ctx.request and (ctx.request._body_error
        or ctx.request._uri_args_error)
    if not err then return false end
    local policy = (config and config.body and config.body.on_error) or "log"
    if policy == "skip" then return false end

    local ip = ctx.request.remote_addr
    local blockable = not BODY_SIZE_ERR[err]
    if policy == "fail_closed" and blockable then
        waf_manager.record_hit(UNINSPECTABLE_ID, ctx, "block")
        -- Only set the decision / fire signals when no rule already decided
        -- this request (avoid double-counting a block a rule already made).
        local already = ctx.has_decision and ctx.has_decision(ctx)
        if not already then
            ip_reputation.record_signal(ip, "waf_block")
            if config.kernel_ip_blocking and config.kernel_ip_blocking.enabled then
                local ok_ev, ev_err = pcall(function()
                    local kb = require "core.kernel_blocking.evidence"
                    kb.record_waf_block_evidence(ip)
                end)
                if not ok_ev then
                    ngx.log(ngx.ERR, "waf: record_waf_block_evidence failed: ",
                        tostring(ev_err))
                end
            end
            ctx.set_action(ctx, "block", { code = 403, response = "forbidden_json" })
        end
        ngx.log(ngx.WARN, "waf: uninspectable request (", tostring(err),
            ") blocked by body.on_error=fail_closed")
        return true
    end
    -- observe: large body under any policy, or log/match/default for other
    -- causes. One honest synthetic hit; the request passes.
    waf_manager.record_hit(UNINSPECTABLE_ID, ctx, "log")
    ngx.log(ngx.WARN, "waf: request not fully inspectable (", tostring(err),
        ") — recorded synthetic hit ", UNINSPECTABLE_ID)
    return true
end
_M.UNINSPECTABLE_ID = UNINSPECTABLE_ID

local function evaluate_rules(rules, ctx, ip)
    for _, rule in ipairs(rules) do
        if rule.enable == false then goto continue end
        -- Per-host scoping: absent/empty hosts applies to every host.
        if not host_match.matches(rule.hosts, ctx.request and ctx.request.host) then
            goto continue
        end

        local matcher_def = matcher.resolve(rule)
        if not matcher_def then goto continue end

        local matched = matcher.test(matcher_def, ctx)
        if not matched then goto continue end

        -- Rate limit: once max_hits is exceeded in the current window,
        -- rate_limit.action applies (validated as "log"/"block" by
        -- validate_rule; the UI default is "log" = record on exceed, let
        -- the request through).
        local rate_limited = not waf_manager.check_rate_limit(rule.id, rule)

        local action = rule.action or "log"

        -- Verified-crawler exemption. Checked BEFORE the hit is recorded so a
        -- skipped rule leaves no trace in the rule statistics either — a
        -- crawler that is let through should not look like a rule that
        -- matched, and the panel's per-rule hit counts stay meaningful.
        --
        -- Two independent routes to "let it through":
        --   1. the source IP is inside a range the vendor publishes
        --   2. the User-Agent claims a vendor we verify by DNS, and that
        --      check has not yet condemned it
        -- Route 2's verdict is decided OFF the request path (a timer), so
        -- the first contact is always allowed and the result lands in the
        -- cache for everyone after it. That ordering is deliberate: a DNS
        -- outage must never start blocking a real crawler, and a first
        -- request costing a scraper one page is not worth a wrong 403.
        --
        -- Attack categories are exempt from neither route: a crawler
        -- fetching a URL carrying an injection is still an injection.
        local exempt = ip_reputation.is_crawler_exempt(rule, ip)
        if not exempt and ctx.get_data and ctx.get_data(ctx, "crawler:verified_claim") then
            -- 【前置-3.5】already cleared this request's identity by DNS, or
            -- left it undecided — and "undecided" is not a reason to block.
            -- Soft-category rules must not second-guess that; attack
            -- categories still run, since a crawler carrying an injection
            -- payload is still an injection. is_soft_category() re-checks the
            -- weight value and refuses every hard attack category, so a
            -- malformed `rule_signal_weights` entry cannot exempt SQLi/XSS.
            if ip_reputation.is_soft_category(rule) then
                exempt = true
            end
        end
        if not exempt and crawler_verify.is_enabled() then
            local claimed = crawler_verify.claimed_vendor(ctx.request.user_agent)
            if claimed then
                local verdict = crawler_verify.verdict(ip)
                if verdict ~= crawler_verify.VERDICT_FAKE then
                    -- verified, or not yet decided: let it through and make
                    -- sure a verdict is on its way.
                    if not verdict then
                        crawler_verify.schedule(ip, claimed)
                    end
                    exempt = true
                end
                -- verdict == fake: fall through to the normal block path.
            end
        end
        if exempt then
            goto continue
        end

        if rate_limited then
            local rate_action = (rule.rate_limit and rule.rate_limit.action) or "log"
            -- Record the exceed as a rule hit even when it is allowed
            -- (action "log"): previously the counter was incremented but
            -- nothing was written, so the exceed was invisible in the
            -- panel and hit history.
            waf_manager.record_hit(rule.id, ctx, rate_action)
            if rate_action == "block" then
                ip_reputation.record_signal(ip, "waf_block", rule)
                if config.kernel_ip_blocking and config.kernel_ip_blocking.enabled then
                    if not evidence then evidence = require "core.kernel_blocking.evidence" end
                    evidence.record_waf_block_evidence(ip)
                end
                ctx.set_action(ctx, "block", { code = rule.code or 403, response = rule.response })
                return true
            end
            goto continue
        end

        waf_manager.record_hit(rule.id, ctx, action)

        if action == "accept" then
            ip_reputation.clear_pending(ip)
            ctx.set_action(ctx, "accept")
            return true
        elseif action == "block" then
            ip_reputation.record_signal(ip, "waf_block", rule)
            if config.kernel_ip_blocking and config.kernel_ip_blocking.enabled then
                if not evidence then evidence = require "core.kernel_blocking.evidence" end
                evidence.record_waf_block_evidence(ip)
            end
            ctx.set_action(ctx, "block", { code = rule.code or 403, response = rule.response })
            return true
        elseif action == "challenge" then
            ip_reputation.record_signal(ip, "waf_challenge", rule)
            if ngx.ctx.is_flagged then
                ctx.set_action(ctx, "block", { code = 403, response = rule.response })
                return true
            end
            ip_reputation.set_pending(ip)
            -- Track which rule triggered the challenge (set-like, avoids string concat)
            local pending_key = "ip_rep:pending_rules:" .. ip .. ":" .. rule.id
            local added, add_err = ngx.shared.ip_reputation:add(pending_key, "1", 600)
            if not added and add_err and add_err ~= "exists" then
                ngx.log(ngx.WARN, "waf: could not record pending challenge rule: ",
                    tostring(add_err))
            end
            -- Increment challenge served counter
            metrics.incr("ip_reputation_challenge_served_total", 1, {})
            ctx.set_action(ctx, "challenge", {
                javascript_verify = javascript_verify
            })
            ctx.set_data(ctx, "reputation:challenge_response", true)
            return true
        elseif action == "log" then
            log_rule_match(rule.id, rule.name)
        end

        ::continue::
    end
    return false
end

local function load_fallback_rules()
    local ok, fallback = pcall(require, "plugin.filter.rules")
    if not ok or type(fallback) ~= "table" or type(fallback.load_rules) ~= "function" then
        return nil
    end
    local ok_load, fb = pcall(fallback.load_rules)
    if not ok_load or type(fb) ~= "table" or #fb == 0 then
        return nil
    end
    return split_rules(fb)
end

local function get_cached_rules()
    local shared = ngx.shared.vn_config
    if not shared then
        local rules_obj = waf_manager.load_rules()
        local rules = rules_obj and rules_obj.rules
        if type(rules) ~= "table" or #rules == 0 then
            local h, c = load_fallback_rules()
            if not h then return nil, nil, "rules_unavailable" end
            return h, c
        end
        return split_rules(rules)
    end
    -- Lightweight version fast-path: read the *committed* version key
    -- (waf_rules_version), which save_rules only sets AFTER the chunked cache
    -- and meta are fully written. Checking the pre-incremented
    -- waf_rules_save_version (bumped at the START of a save) would let a
    -- worker reload the still-old chunks and cache them under the new version,
    -- leaving a stale rule set cached until the next save.
    local version_raw = shared:get("waf_rules_version")
    if version_raw and tonumber(version_raw) == _rule_cache.version then
        return _rule_cache.hard_block, _rule_cache.challenge
    end
    local rules_obj = waf_manager.load_rules()
    if not rules_obj or not rules_obj.rules or #rules_obj.rules == 0 then
        local h, c = load_fallback_rules()
        if not h then return nil, nil, "rules_unavailable" end
        _rule_cache.version = version_raw and tonumber(version_raw) or 0
        _rule_cache.hard_block, _rule_cache.challenge = h, c
        return h, c
    end
    local h, c = split_rules(rules_obj.rules)
    _rule_cache.version = version_raw and tonumber(version_raw) or 0
    _rule_cache.hard_block, _rule_cache.challenge = h, c
    return h, c
end

function _M.on_access(ctx)
    local ip = ctx.request.remote_addr

    -- 【前置-1】管理路径放行 (exact or "/"-bounded suffix; see api/init.lua)
    local base_uri = (config and config.base_uri) or "/verynginx"
    local uri0 = ctx.request.uri
    if uri0 == base_uri or (uri0:find(base_uri, 1, true) == 1 and uri0:sub(#base_uri + 1, #base_uri + 1) == "/") then
        return
    end

    -- 【前置-0】请求计数 + UA 采集
    ip_reputation.increment_req(ip)
    ip_reputation.record_ua(ip, ctx.request.user_agent or "")

    -- 【前置-1.5】静态 IP 白名单 → 直接放行
    if ip_reputation.is_whitelisted(ip) then
        return
    end

    -- 【前置-1.6】GeoIP 检查（如果在数据库中）
    if not geoip then geoip = require "core.geoip" end
    if geoip.is_available() then
        local geo = geoip.cached_lookup(ip)  -- single FFI call, cached in ngx.ctx
        local blocked = geoip.check_block(ip, geo)
        if blocked then
            ip_reputation.record_signal(ip, "geoip_block")
            ctx.set_action(ctx, "block", { code = 403, response = "forbidden_json" })
            return
        end
        -- Track country for stats (reuses cached geo data)
        geoip.track(ip, ngx.shared.vn_config, geo)
    end

    -- 【前置-1.7】TLS 指纹检查
    -- ctx.request.ja3_fingerprint used to be READ here but never WRITTEN by
    -- anyone (the only producer ran later, inside hit-detail building), so
    -- this whole block was dead code. The fingerprint now comes from
    -- core.tls_fingerprint, which computes JA4 once per handshake (or falls
    -- back to the legacy JA3 module / negotiated-cipher string) and caches the
    -- record per request. We publish it on ctx.request under the historical
    -- key so hit details and alerting keep reading one identical value.
    if not fingerprint_db then fingerprint_db = require "core.fingerprint_db" end
    if ctx.request.ja3_fingerprint == nil then
        local rec = tls_fingerprint.get()
        if rec then
            ctx.request.ja3_fingerprint = rec.value
            ctx.request.tls_fingerprint = rec
        end
    end
    local ja3 = ctx.request.ja3_fingerprint
    if ja3 then
        local match = fingerprint_db.match(ctx.request.tls_fingerprint or ja3)
        if match then
            local fp_cfg = config and config.fingerprints
            if match.action == "block"
                    and (type(fp_cfg) ~= "table" or fp_cfg.auto_block_scanners ~= false) then
                ip_reputation.record_signal(ip, "fingerprint_block")
                ctx.set_action(ctx, "block", { code = 403, response = "forbidden_json" })
                return
            elseif match.action == "challenge" then
                ip_reputation.record_signal(ip, "fingerprint_challenge")
            end
            ctx.set_data(ctx, "fingerprint:match", match)
        end
    end

    -- 【前置-3.5】DNS 身份裁决 ——
    --
    -- For vendors configured under ip_reputation.crawler_verify (Baiduspider
    -- publishes no IP list, so its identity can only be checked by reverse +
    -- forward DNS), the DNS verdict is the authority — not the rule set.
    --
    -- This has to run independently of the rules, because no factory rule
    -- matches these User-Agents: vn_bot_0016/0017 cover ccbot / claudebot /
    -- dataforseo and nothing else, so a request claiming Baiduspider matches
    -- no rule at all and the impersonators this exists to catch sail straight
    -- through. Tying the check to rule matching would have made the whole
    -- feature dead code that only fires for vendors a rule already blocks.
    --
    -- Three outcomes, and only the third one is a 403:
    --   verified  a real crawler — let through, uncounted
    --   unknown   first contact, or our DNS did not answer — let through, and
    --             make sure a verdict is on its way. NEVER block here: a DNS
    --             outage must not start 403ing a search engine.
    --   fake      DNS answered and the answer was "not you" — blocked, and
    --             scored at the soft category weight so a lone impersonator
    --             never reaches the flag threshold by itself.
    if crawler_verify.is_enabled() then
        local claimed = crawler_verify.claimed_vendor(ctx.request.user_agent)
        if claimed then
            local verdict = crawler_verify.verdict(ip)
            if verdict == crawler_verify.VERDICT_FAKE then
                waf_manager.record_hit(CRAWLER_IDENTITY_RULE_ID, ctx, "block")
                ip_reputation.record_signal(ip, "waf_block", CRAWLER_IDENTITY_RULE)
                ctx.set_data(ctx, "crawler:identity", "fake:" .. claimed)
                ctx.set_action(ctx, "block", { code = 403, response = "forbidden_json" })
                return true
            end
            if not verdict then
                crawler_verify.schedule(ip, claimed)
            end
            -- Verified or undecided: this request is treated as a verified
            -- crawler by the soft-category rules below, so a bot rule cannot
            -- block a crawler we have no evidence against.
            ctx.set_data(ctx, "crawler:identity", verdict or "pending")
            ctx.set_data(ctx, "crawler:verified_claim", true)
        end
    end

    -- 【前置-3】IP 已被标记为扫描器 → 直接封禁
    ngx.ctx.is_flagged = ip_reputation.is_flagged(ip)
    if ngx.ctx.is_flagged then
        ctx.set_action(ctx, "block", { code = 403, response = "forbidden_json" })
        return
    end

    -- 加载规则并按类型分组（带版本号缓存）
    local hard_block_rules, challenge_rules, rules_err = get_cached_rules()
    if not hard_block_rules then
        -- "No rules" and "rules could not be loaded" are different states.
        -- Silently returning here made a corrupt/evicted cache a fail-open
        -- bypass of the entire WAF. There is no safe rule set to evaluate, so
        -- fail closed and make the failure visible.
        ngx.log(ngx.ERR, "waf: no rule set available (", tostring(rules_err),
            "); failing closed")
        metrics.incr("waf_rules_unavailable_total", 1, {})
        ctx.set_action(ctx, "block", { code = 503, response = "forbidden_json" })
        return
    end

    -- 【阶段一】始终执行硬 block 规则
    local decided = evaluate_rules(hard_block_rules, ctx, ip)

    -- 【阶段一后】无法检测请求的诚实归因：Args 条件的懒读已在上面触发，
    -- 若 body/args 解析失败或超限，按 body.on_error 处理——fail_closed 阻断
    -- 该请求（诚实归因到 vn_body_uninspectable），否则记录一条合成命中（P1-4）。
    _M._record_uninspectable(ctx)
    if decided or (ctx.has_decision and ctx.has_decision(ctx)) then
        return
    end

    -- 【前置-2】检查 JS 验证 cookie
    -- 仅跳过 challenge 类规则，硬 block 规则已在阶段一处理完毕
    local cookie_verified = javascript_verify.check(ctx)
    if cookie_verified then
        ip_reputation.clear_score(ip)
        ip_reputation.record_challenge_pass(ip)
        -- Record challenge pass for rules that issued this challenge
        local ctx_ip = ctx.request.remote_addr
        local s = ngx.shared.vn_config
        for _, r in ipairs(challenge_rules) do
            local pk = "ip_rep:pending_rules:" .. ctx_ip .. ":" .. r.id
            if ngx.shared.ip_reputation:get(pk) then
                -- Per-DAY key: the analytics pass-rate divides this by the
                -- per-day challenge counter — both must share a window or
                -- the rate drifts toward zero as lifetime totals grow.
                local pday = os.date("!%Y%m%d")
                s:incr("waf_rule_stats:" .. tostring(r.id) .. ":cpass:" .. pday, 1, 0, 172800)
                ngx.shared.ip_reputation:delete(pk)
            end
        end
        ctx.set_data(ctx, "reputation:challenge_passed", true)
        return
    end

    -- 【检查 pending 状态】仅当无有效 cookie 时才有意义
    if ip_reputation.has_pending(ip) then
        ip_reputation.record_signal(ip, "challenge_fail")
        ip_reputation.clear_pending(ip)
        if config.kernel_ip_blocking and config.kernel_ip_blocking.enabled then
            local ok_ev, ev_err = pcall(function()
                local kb_evidence = require "core.kernel_blocking.evidence"
                kb_evidence.record_challenge_fail_evidence(ip)
            end)
            if not ok_ev then
                ngx.log(ngx.ERR, "waf: record_challenge_fail_evidence failed: ",
                    tostring(ev_err))
            end
        end
    end

    -- 【阶段二】无有效 cookie 时，执行 challenge 类规则
    evaluate_rules(challenge_rules, ctx, ip)
end

return _M
