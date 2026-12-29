-- -*- coding: utf-8 -*-
-- @Date    : 2026-06-28
-- @Author  : VeryNginx v2
-- @Disc    : WAF rule manager - CRUD, validation, caching, stats, rate limiting
--
-- Provides a hot-reloadable rule management system for VeryNginx v2.
-- Rules are stored in:
--   Layer 1: shared dict (chunked, for runtime reads)
--   Layer 2: JSON file (persistent, for durability)

local _M = {}
local cjson_ok = pcall(require, "cjson")
local json = cjson_ok and require("cjson") or require("dkjson")
local config = require("core.config")
local matcher = require("matcher.init")
local fs = require("core.fs")
local host_match = require("core.host_match")

-- cjson.encode takes exactly 1 arg; dkjson accepts {indent=true} as 2nd arg
local function jencode(data, opts)
    if opts and not cjson_ok then
        return json.encode(data, opts)
    end
    return json.encode(data)
end


-- ---------------------------------------------------------------------------
-- Shared dict key prefixes
-- ---------------------------------------------------------------------------
local CACHE_PREFIX  = "waf_rules:chunk:"
local META_KEY      = "waf_rules:meta"
local VERSION_KEY   = "waf_rules_version"
local STATS_PREFIX  = "waf_rule_stats:"
local STATS_INDEX_KEY = "waf_rule_stats:index"
local RATE_PREFIX   = "waf_rate_limit:"
local HIT_PREFIX    = "waf_hit:"
-- Hit-sampling fairness: per-rule cap of sampled hits per flush cycle.
-- A hot rule (e.g. a log rule matching a high-traffic login path) must not
-- monopolize the 5000-slot shared buffer and evict every other rule's
-- samples; per-day stats counters are unaffected (counted before the cap).
local HIT_FLUSH_INTERVAL = 30              -- must match the timer.every below
local HIT_CAP_PER_RULE_PER_CYCLE = 200

-- Chunk size: each chunk stores at most this many rules to stay under the
-- 1 MB shared-dict value-size limit.  100 rules × ~8KB/rule = ~800 KB.
local CHUNK_SIZE = 100

-- ---------------------------------------------------------------------------
-- Utility: chunk / unchunk
-- ---------------------------------------------------------------------------

local function chunk_rules(rules)
    local chunks = {}
    for i, rule in ipairs(rules) do
        local idx = math.ceil(i / CHUNK_SIZE)
        if not chunks[idx] then
            chunks[idx] = { rules = {}, count = 0 }
        end
        table.insert(chunks[idx].rules, rule)
        chunks[idx].count = chunks[idx].count + 1
    end
    return chunks
end

local function unchunk_rules(chunks)
    local rules = {}
    local keys = {}
    for k in pairs(chunks) do
        keys[#keys + 1] = tonumber(k)
    end
    table.sort(keys)
    for _, k in ipairs(keys) do
        local chunk = chunks[tostring(k)]
        for _, rule in ipairs(chunk.rules) do
            rules[#rules + 1] = rule
        end
    end
    return rules
end

--- Drop corrupt entries from a decoded rules array.
-- A hand-edited/imported rules file can contain [null] holes; cjson decodes
-- those to cjson.null (lightuserdata), which is NOT nil — ipairs keeps going
-- and the sentinel flows into the API response ("r.id" crash on the dashboard)
-- AND into per-request rule evaluation. Only real tables survive here.
function _M.sanitize_rule_list(rules)
    if type(rules) ~= "table" then return {} end
    local out, dropped = {}, 0
    for _, r in ipairs(rules) do
        if type(r) == "table" then
            out[#out + 1] = r
        else
            dropped = dropped + 1
        end
    end
    if dropped > 0 then
        pcall(function()
            ngx.log(ngx.WARN, "waf-rule-manager: dropped ", dropped,
                " corrupt (non-table) rule entries")
        end)
    end
    return out
end

-- ---------------------------------------------------------------------------
-- Utility: deep copy (recursive, depth limit = 100)
-- ---------------------------------------------------------------------------
local function deep_copy(t, depth)
    depth = depth or 0
    if depth > 100 then return {} end
    if type(t) ~= "table" then return t end
    local copy = {}
    for k, v in pairs(t) do
        copy[k] = deep_copy(v, depth + 1)
    end
    return copy
end

-- ---------------------------------------------------------------------------
-- K: WAF rules key constants
-- ---------------------------------------------------------------------------
_M.SEVERITY_LEVELS = { critical = 1, high = 2, medium = 3, low = 4 }
_M.ACTIONS         = { block = true, accept = true, log = true, challenge = true }
_M.CATEGORIES      = {
    sqli = true, xss = true, rce = true, lfi = true, rfi = true,
    path_traversal = true, scanner = true, bot = true, brute = true,
    spam = true, ssrf = true, crlf = true, deserialization = true,
    custom = true
}

-- ---------------------------------------------------------------------------
-- Writable storage directory (resolved lazily, cached, fallback to /tmp)
-- Uses a shared-dict key so all workers agree on the same path.
-- ---------------------------------------------------------------------------
local _writable_base
local WRIATBLE_DIR_KEY = "waf_rules:writable_dir"

-- Recursive mkdir via lfs -- the Lua tree must not shell out (the audit
-- removed every os.execute; these interpolated paths were the last shell
-- surface in this module).
local function mkdir_recursive(path)
    if not path or path == "" then return end
    -- core.fs creates only the missing components and sets mode on those
    -- alone, so an existing ancestor (e.g. a 0700 data root) is never
    -- widened, and lfs/ffi/shell fallbacks all report real failures.
    local p = path:gsub("/+$", "")
    if p == "" then p = "/" end
    local ok, err = fs.mkdir_p(p, 493)  -- 0755 for newly created dirs
    if not ok then
        ngx.log(ngx.WARN, "waf-rule-manager: mkdir ", p, " failed: ",
            tostring(err or "unknown"))
    end
end

local function ensure_writable_dir()
    if _writable_base then return _writable_base end

    -- Check if another worker already resolved the path
    local shared = ngx.shared.vn_config
    if shared then
        local cached = shared:get(WRIATBLE_DIR_KEY)
        if cached and cached ~= "" then
            _writable_base = cached
            mkdir_recursive(cached)
            return _writable_base
        end
    end

    local primary = config.resolve_path() .. "configs/"
    mkdir_recursive(primary)
    local probe_path = primary .. ".waf_write_test"
    local probe_ok = fs.write_atomic(probe_path, "", 384)
    if probe_ok then
        os.remove(probe_path)
        _writable_base = primary
    else
        -- primary is not writable (e.g. CI runner where /opt/verynginx is
        -- absent or read-only): fall back to /tmp, but verify the fallback
        -- directory actually materialized before committing to it.
        local fallback = "/tmp/verynginx/configs/"
        mkdir_recursive(fallback)
        local fb_probe_path = fallback .. ".waf_write_test"
        if fs.write_atomic(fb_probe_path, "", 384) then
            os.remove(fb_probe_path)
            _writable_base = fallback
        else
            -- last resort: reuse primary even if the probe failed, so the
            -- caller surfaces a real path rather than a phantom /tmp dir
            -- that makes every subsequent io.open raise "No such file".
            ngx.log(ngx.ERR, "waf-rule-manager: configs dir not writable "
                .. "(primary=", primary, " fallback=", fallback, ")")
            _writable_base = primary
        end
    end

    if shared then
        shared:add(WRIATBLE_DIR_KEY, _writable_base)
    end
    return _writable_base
end

local function rules_path()
    return ensure_writable_dir() .. "waf-rules.json"
end

--- Locate the shipped factory rule set (deployed with the verynginx tree).
local function default_rules_path()
    return ensure_writable_dir() .. "waf-rules.default.json"
end

local function history_path()
    return ensure_writable_dir() .. "waf-rules-history.json"
end

local function backup_prefix()
    return ensure_writable_dir() .. "waf-rules-backup-"
end

-- ---------------------------------------------------------------------------
-- load_rules  — load from shared dict chunks, fallback to file
-- ---------------------------------------------------------------------------
-- Returns { version, timestamp, rules = [...] } or nil.
-- One-shot guard for the factory-drift WARN (disk loads only). Shared across
-- workers via vn_config so a 4-worker nginx logs this once, not once per
-- worker. Falls back to a module flag when the shared dict is unavailable.
local _drift_logged = false
local DRIFT_WARN_KEY = "waf_rules:drift_warned"

local function mark_drift_logged(shared)
    if shared then
        -- OpenResty ngx.shared.DICT:add returns true on success, or
        -- nil + "exists"/"no memory". Test stubs may return false instead,
        -- so only an explicit truthy result means "we won the one-shot".
        local added = shared:add(DRIFT_WARN_KEY, 1, 0)
        if not added then return false end
        return true
    end
    if _drift_logged then return false end
    _drift_logged = true
    return true
end

function _M.load_rules()
    local shared = ngx.shared.vn_config
    if shared then
        local meta_json = shared:get(META_KEY)
        if meta_json then
            local ok, meta = pcall(json.decode, meta_json)
            if ok and meta and meta.chunk_count and meta.chunk_count > 0 then
                local chunks = {}
                local complete = true
                for i = 1, meta.chunk_count do
                    local chunk_json = shared:get(CACHE_PREFIX .. i)
                    if chunk_json then
                        local ok2, chunk = pcall(json.decode, chunk_json)
                        if ok2 and chunk then
                            chunks[tostring(i)] = chunk
                        else
                            complete = false
                        end
                    else
                        complete = false
                    end
                end
                -- Only trust the cached rules if every chunk is present and
                -- decodable. A missing/a corrupt chunk otherwise yields a
                -- silently truncated rule set.
                if complete and next(chunks) then
                    return {
                        version   = meta.version,
                        timestamp = meta.timestamp,
                        rules     = _M.sanitize_rule_list(unchunk_rules(chunks))
                    }
                end
                if not complete then
                    ngx.log(ngx.WARN, "waf-rule-manager: cached rules incomplete "
                        .. "(expected ", tostring(meta.chunk_count), " chunks), "
                        .. "falling back to disk")
                end
            end
        end
    end
    -- File fallback (fresh boot / cache evicted): the file carries the last
    -- saved version, but the shared save-counter starts at 0 after a full
    -- restart. Without seeding it here, the FIRST version-checked save
    -- compares the file version against 0 and conflicts forever ("expected
    -- N but found 0" — reload cannot help, the fallback never writes the
    -- counter). Seed only forward, never lower an existing counter.
    local rules_obj = _M.load_from_file()
    if rules_obj and rules_obj.version and shared then
        local cur = tonumber(shared:get("waf_rules_save_version")) or 0
        if rules_obj.version > cur then
            shared:set("waf_rules_save_version", rules_obj.version)
        end
    end
    -- P0-2 visibility: rules just came off disk (boot / version change) —
    -- surface factory drift once per worker. Upgrades keep the runtime file
    -- as-is and force-sync never touches action, so factory fixes can
    -- silently never arrive; make the divergence reviewable instead.
    if rules_obj and mark_drift_logged(shared) then
        pcall(function()
            local report = _M._factory_drift_report(rules_obj)
            if report and #report.drift > 0 then
                local parts, shown = {}, math.min(#report.drift, 8)
                for i = 1, shown do
                    parts[#parts + 1] = report.drift[i].id
                        .. "(" .. report.drift[i].kind .. ")"
                end
                if #report.drift > shown then
                    parts[#parts + 1] = "..."
                end
                ngx.log(ngx.WARN, "waf-rule-manager: ", #report.drift,
                    " rules differ from factory defaults: ",
                    table.concat(parts, ", "),
                    " — inspect via GET /waf/rules/factory-drift, sync via",
                    " POST /waf/rules/restore-defaults {\"force\":true}")
            end
        end)
    end
    return rules_obj
end

-- ---------------------------------------------------------------------------
-- load_from_file  — load rules from JSON file
-- ---------------------------------------------------------------------------
-- Returns { version, timestamp, rules = [...] } or nil.
function _M.load_from_file()
    local path = rules_path()
    local f = io.open(path, "r")
    if not f then
        -- Runtime rules file missing (botched upgrade / manual delete): the
        -- shipped factory set is a far better fail-over than the legacy
        -- 6-rule hardcoded fallback in plugin/filter/rules.lua (URI-only,
        -- pre-v10 patterns that miss args-based attacks). The next save
        -- persists the factory set as the runtime rules.
        local dpath = default_rules_path()
        local df = io.open(dpath, "r")
        if df then
            f = df
            pcall(ngx.log, ngx.WARN, "waf-rule-manager: rules file not found at ",
                path, " — falling back to factory defaults at ", dpath)
        end
    end
    if not f then
        ngx.log(ngx.WARN, "waf-rule-manager: rules file not found at ", path)
        return nil
    end
    local content = f:read("*all")
    f:close()
    if not content or content == "" then return nil end
    local ok, data = pcall(json.decode, content)
    if not ok or not data then
        -- Corrupt runtime file: fall back to the shipped factory set rather
        -- than silently serving no rules. A truncated write / manual edit must
        -- not turn the WAF off.
        ngx.log(ngx.ERR, "waf-rule-manager: rules file corrupt at ", path,
            " — falling back to factory defaults")
        local dpath = default_rules_path()
        local df = io.open(dpath, "r")
        if df then
            content = df:read("*all")
            df:close()
            ok, data = pcall(json.decode, content)
        end
    end
    if not ok or not data then return nil end
    if type(data) == "table" and data.rules then
        return {
            version   = data.version or 1,
            timestamp = data.timestamp,
            rules     = _M.sanitize_rule_list(data.rules)
        }
    end
    -- Legacy bare array format
    if type(data) == "table" then
        return { version = 1, timestamp = nil, rules = data }
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- save_rules  — atomic file write + chunk cache update + backup + history
-- ---------------------------------------------------------------------------
function _M.save_rules(rules, action, expected_version)
    if type(rules) ~= "table" then
        return false, "rules must be a table"
    end

    -- Serialize the whole multi-step save (backup → file rename → chunk
    -- writes → meta → version bump) across workers. Without this, two
    -- interleaved saves could commit meta from one version over chunks of
    -- another — load_rules then serves a hybrid rule set cached against the
    -- newest version marker. Token-checked so an expired lock can't be
    -- released by its previous owner.
    local locks = ngx.shared.vn_locks
    local lock_key = "waf_rules_save_lock"
    local lock_token = require("core.random").hex(8)
    local locked = false
    if locks then
        for _ = 1, 500 do
            if locks:add(lock_key, lock_token, 30) then locked = true; break end
            ngx.sleep(0.002)
        end
        if not locked then
            return false, "waf rules save lock busy"
        end
    end

    local ok, r1, r2 = pcall(_M._save_rules_unlocked, rules, action, expected_version)

    if locked and locks then
        -- release only if we still own it (TTL may have expired and been
        -- taken over — in that case the new owner is mid-save; our data is
        -- already fully written by the pcall above either way)
        if locks:get(lock_key) == lock_token then
            locks:delete(lock_key)
        end
    end
    -- pcall error OR the unlocked body's own (false, err) returns
    if not ok then
        return false, tostring(r1)
    end
    if r1 == false then
        return false, tostring(r2 or "save failed")
    end
    return true
end

function _M._save_rules_unlocked(rules, action, expected_version)
    local shared = ngx.shared.vn_config
    local current_version
    local previous_version
    if shared then
        -- Check optimistic concurrency BEFORE claiming the next version.
        -- Claiming first made a rejected or failed save burn a version number,
        -- so the shared counter drifted ahead of the last committed revision
        -- and every retry conflicted ("expected N but found N+1") until reload.
        previous_version = tonumber(shared:get("waf_rules_save_version")) or 0
        if expected_version ~= nil and previous_version ~= expected_version then
            return false, "rule version conflict: expected " .. tostring(expected_version)
                .. " but found " .. tostring(previous_version) .. " (reload and retry)"
        end
        current_version = shared:incr("waf_rules_save_version", 1, 0)
        if not current_version then
            return false, "shared dict unavailable for rules version"
        end
    else
        current_version = 1
    end

    -- Give the version back if the save fails before it commits.
    local function rollback_version()
        if shared then
            shared:set("waf_rules_save_version", previous_version)
        end
    end

    local timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ")
    local data = {
        version   = current_version,
        timestamp = timestamp,
        rules     = rules
    }

    -- 1. Backup old file
    local path = rules_path()
    local old_f = io.open(path, "r")
    if old_f then
        local old_data = old_f:read("*all")
        old_f:close()
        if old_data and #old_data > 0 then
            local bk_path = backup_prefix() .. string.format("%.0f", ngx.now() * 1000) .. ".json"
            local bok, berr = fs.write_atomic(bk_path, old_data, 416)  -- 0640
            if not bok then
                ngx.log(ngx.WARN, "waf-rule-manager: backup write failed: ",
                    tostring(berr))
            end
        end
    end

    -- 2. Prune old backups (keep newest 10)
    local function prune_backups()
        local dir = ensure_writable_dir()
        local backups = {}
        local ok, lfs = pcall(require, "lfs")
        if ok then
            -- lfs.dir returns a C iterator whose state lives in a userdata;
            -- wrapping the lfs.dir CALL in pcall detaches that state, so the
            -- returned function yields nil and the for-iterator raises
            -- "directory metatable expected, got nil". Pre-check the dir
            -- instead, and pcall the loop body itself.
            if lfs.attributes(dir, "mode") ~= "directory" then
                ngx.log(ngx.WARN, "waf-rule-manager: backup prune skipped, ",
                    dir, " not a directory")
                return
            end
            local ok_dir, err_dir = pcall(function()
                for f in lfs.dir(dir) do
                    if f:match("^waf%-rules%-backup%-") then
                        backups[#backups + 1] = dir .. f
                    end
                end
            end)
            if not ok_dir then
                ngx.log(ngx.WARN, "waf-rule-manager: backup prune skipped: ",
                    tostring(err_dir))
                return
            end
        else
            local fh = io.popen('ls -1t "' .. dir .. '"waf-rules-backup-* 2>/dev/null', "r")
            if not fh then return end
            for line in fh:lines() do
                backups[#backups + 1] = line
            end
            fh:close()
        end
        table.sort(backups, function(a, b) return a > b end)
        for i = 11, #backups do
            os.remove(backups[i])
        end
    end
    prune_backups()

    -- 3. Atomic write (unique 0600 temp, mode applied before rename)
    local encoded, err = jencode(data, { indent = true })
    if not encoded then
        rollback_version()
        return false, "json encode failed: " .. tostring(err)
    end
    local wrote, werr = fs.write_atomic(path, encoded, 416)  -- 0640
    if not wrote then
        rollback_version()
        return false, "atomic write failed: " .. tostring(werr)
    end

    -- 4. Update shared dict chunks
    if shared then
        local old_meta_json = shared:get(META_KEY)
        local old_chunk_count = 0
        if old_meta_json then
            local ok2, old_meta = pcall(json.decode, old_meta_json)
            if ok2 and old_meta then
                old_chunk_count = old_meta.chunk_count or 0
            end
        end

        local chunks = chunk_rules(rules)
        for idx, chunk in pairs(chunks) do
            shared:set(CACHE_PREFIX .. idx, json.encode(chunk))
        end

        -- Clean up stale chunk keys
        if old_chunk_count > #chunks then
            for i = #chunks + 1, old_chunk_count do
                shared:delete(CACHE_PREFIX .. i)
            end
        end

        local meta = {
            version     = current_version,
            timestamp   = timestamp,
            chunk_count = #chunks,
            rule_count  = #rules,
            updated_at  = ngx.time()
        }
        shared:set(META_KEY, json.encode(meta))
        shared:set(VERSION_KEY, tostring(current_version))
    end

    -- 5. Record history (best effort: the rules are already committed, so a
    -- history failure must not report the save as failed)
    local hok, herr = pcall(_M.record_history, rules, current_version, timestamp, action)
    if not hok then
        ngx.log(ngx.WARN, "waf-rule-manager: history record failed: ", tostring(herr))
    end

    return true
end

--- _save_rules_through_config — save rules via approval flow (used by confirm endpoint)
function _M._save_rules_through_config(rules, expected_version)
    return _M.save_rules(rules, "confirm_pending", expected_version)
end

-- ---------------------------------------------------------------------------
-- record_history  — append a snapshot to the history file
-- ---------------------------------------------------------------------------
function _M.record_history(rules, version, timestamp, action)
    -- Read existing history
    local path = history_path()
    local history = {}
    local f = io.open(path, "r")
    if f then
        local content = f:read("*all")
        f:close()
        if content and #content > 0 then
            local ok, existing = pcall(json.decode, content)
            if ok and type(existing) == "table" then
                history = existing
            end
        end
    end

    -- Append this version
    history[#history + 1] = {
        version   = version,
        timestamp = timestamp,
        action    = action or "update",
        rule_count = #rules,
        rule_data = deep_copy(rules)
    }

    -- Keep newest 100 entries
    if #history > 100 then
        local recent = {}
        for i = #history - 99, #history do
            recent[#recent + 1] = history[i]
        end
        history = recent
    end

    -- Write atomically
    local encoded = jencode(history, { indent = true })
    if encoded then
        local ok, err = fs.write_atomic(path, encoded, 416)  -- 0640
        if not ok then
            ngx.log(ngx.WARN, "waf-rule-manager: history write failed: ",
                tostring(err))
        end
    end
end

-- ---------------------------------------------------------------------------
-- get_history  — return recent history entries
-- ---------------------------------------------------------------------------
function _M.get_history(limit)
    local path = history_path()
    local f = io.open(path, "r")
    if not f then return {} end
    local content = f:read("*all")
    f:close()
    if not content or #content == 0 then return {} end
    local ok, history = pcall(json.decode, content)
    if not ok or type(history) ~= "table" then return {} end
    if limit and #history > limit then
        local recent = {}
        for i = #history - limit + 1, #history do
            recent[#recent + 1] = history[i]
        end
        return recent
    end
    return history
end

-- ---------------------------------------------------------------------------
-- generate_id  — create a unique rule ID
-- ---------------------------------------------------------------------------
function _M.generate_id(name)
    local prefix = (name or "rule"):lower():match("^(%w+)") or "rule"
    if #prefix == 0 then prefix = "rule" end
    local ts = ngx.time()
    local random_hex = require("core.random").hex(4)
    return string.format("%s_%d_%s", prefix, ts, random_hex)
end

-- ---------------------------------------------------------------------------
-- merge_rule  — merge updates into rule, preserving runtime stats
-- ---------------------------------------------------------------------------
local DELETE_SENTINEL = "__vn_delete__"
local DELETABLE_FIELDS = {
    description = true,
    tags = true,
    code = true,
    rate_limit = true,
    hosts = true,
}

--- Apply an update field with the same sentinel/empty-hosts semantics as the
--- controller (direct PUT and staged confirm must not diverge).
-- Returns ok, err.
function _M.apply_update_field(merged, k, v)
    if v == DELETE_SENTINEL then
        if not DELETABLE_FIELDS[k] then
            return false, "field cannot be deleted: " .. tostring(k)
        end
        merged[k] = nil
        return true
    end
    if k == "hosts" and type(v) == "table" and #v == 0 then
        merged[k] = nil
        return true
    end
    merged[k] = v
    return true
end

function _M.merge_rule(rule, updates)
    local merged = {}
    for k, v in pairs(rule) do
        merged[k] = v
    end
    for k, v in pairs(updates) do
        -- id is the rule's identity (dict keys, stats attribution, pending
        -- index). Letting an update change it can create duplicate ids and
        -- orphan the old rule's runtime state.
        if k ~= "id" and k ~= "hit_count" and k ~= "last_triggered" and k ~= "last_matched_uri" then
            local ok, err = _M.apply_update_field(merged, k, v)
            if not ok then return nil, err end
        end
    end
    -- Restore runtime stats from original
    merged.hit_count        = rule.hit_count
    merged.last_triggered   = rule.last_triggered
    merged.last_matched_uri = rule.last_matched_uri
    return merged
end

-- ---------------------------------------------------------------------------
-- validate_rule  — comprehensive field validation
-- ---------------------------------------------------------------------------
function _M.validate_rule(rule)
    if type(rule) ~= "table" then
        return false, "rule must be a table"
    end
    -- Client-supplied ids flow into dict keys, pipe-framed hit records and the
    -- newline-delimited stats index: constrain to safe charset/length or a
    -- "|" in an id corrupts stats attribution and "\n" forges index entries.
    if rule.id ~= nil then
        -- (Lua patterns have no {n,m} quantifier — check length separately)
        if type(rule.id) ~= "string" or #rule.id == 0 or #rule.id > 64
            or not rule.id:match("^[%w_-]+$") then
            return false, "id must be 1-64 chars of [A-Za-z0-9_-]"
        end
    end
    if not rule.name or type(rule.name) ~= "string" or #rule.name == 0 then
        return false, "name is required"
    end
    if #rule.name > 100 then
        return false, "name must be at most 100 characters"
    end
    if not rule.category or not _M.CATEGORIES[rule.category] then
        return false, "invalid category: " .. tostring(rule.category)
    end
    if not rule.severity or not _M.SEVERITY_LEVELS[rule.severity] then
        return false, "invalid severity: " .. tostring(rule.severity)
    end
    if rule.priority ~= nil then
        -- split_rules() sorts with `priority or 100`. A string/table priority
        -- makes that comparator raise (or order lexicographically) on every
        -- request, turning one malformed rule into a 500 storm.
        if type(rule.priority) ~= "number" or rule.priority ~= rule.priority
            or rule.priority < 0 or rule.priority > 1000 then
            return false, "priority must be a number between 0 and 1000"
        end
    end
    if not rule.action or not _M.ACTIONS[rule.action] then
        return false, "invalid action: " .. tostring(rule.action)
    end
    -- Never persist the delete sentinel as a literal field value.
    for k, v in pairs(rule) do
        if v == DELETE_SENTINEL then
            return false, "delete sentinel is not allowed in stored rule field: "
                .. tostring(k)
        end
    end
    -- `enable` must be a real boolean when present. A JSON "false" that arrives
    -- as the string "false" is a Lua truthy value, so create_rule's
    -- `rule.enable ~= false` would keep a would-be-disabled rule enabled, and
    -- the per-request filter's `rule.enable == false` gate would never trip.
    if rule.enable ~= nil and type(rule.enable) ~= "boolean" then
        return false, "enable must be a boolean (true/false)"
    end
    -- Optional per-host scoping (exact hostnames / "*.domain" wildcards).
    -- An explicit empty list means "all hosts" and is accepted everywhere.
    local hosts = rule.hosts
    if type(hosts) == "table" and #hosts == 0 then hosts = nil end
    local hok, herr = host_match.validate(hosts)
    if not hok then return false, herr end
    if rule.matcher == nil then
        return false, "matcher is required"
    end
    if type(rule.matcher) == "string" then
        -- Reference to a named matcher in config
        local cfg = require("core.config")
        if not cfg.matcher or not cfg.matcher[rule.matcher] then
            return false, "matcher '" .. rule.matcher .. "' not found in config.matcher"
        end
    elseif type(rule.matcher) ~= "table" then
        return false, "matcher must be a string reference or inline table"
    end
    -- An empty matcher used to mean "match all" at runtime, turning a
    -- half-filled block rule into a global block. Require at least one real
    -- condition (underscore-prefixed fields are compile-time metadata).
    do
        local effective = rule.matcher
        if type(effective) == "string" then
            local cfg = require("core.config")
            effective = cfg.matcher and cfg.matcher[effective]
        end
        if type(effective) == "table" then
            local has_condition = false
            for k in pairs(effective) do
                if type(k) == "string" and k:sub(1, 1) ~= "_" then
                    has_condition = true
                    break
                end
            end
            if not has_condition then
                return false, "matcher must contain at least one condition"
            end
        end
    end
    -- Validate IP matcher values: the matcher engine (matcher/ip.lua) only does
    -- plain string equality ("=") or regex ("≈") — it has no CIDR support. A
    -- value like "10.0.0.0/8" would validate as an IP here (once stripped) but
    -- silently never match any request. Reject malformed IPs and any CIDR.
    -- Check both inline matchers and string-referenced matchers (config.matcher).
    do
        local helpers = require "api.helpers"
        local function check_ip_condition(cond)
            if type(cond) == "table" and type(cond.value) == "string" and cond.value ~= "" then
                local addr = cond.value
                if addr:find("/") then
                    return false, "IP matcher does not support CIDR notation: " .. addr
                end
                if not helpers.is_valid_ip(addr) then
                    return false, "invalid IP in matcher: " .. addr
                end
            end
            return true
        end
        local matcher_def = rule.matcher
        if type(matcher_def) == "string" then
            local cfg = require("core.config")
            matcher_def = cfg.matcher and cfg.matcher[matcher_def]
        end
        -- Walk the matcher tree: top-level fields AND Composite (AND/OR/NOT)
        -- sub-conditions. The previous check only inspected top-level keys, so
        -- {Composite={operator="AND", conditions=[{IP={value="10.0.0.0/8"}}]}}
        -- sailed through validation while matcher/ip.lua's string-equality
        -- engine would never match it — a silently dead rule (§10.13).
        local function validate_matcher_node(node, path)
            if type(node) ~= "table" then
                return true
            end
            for cond_key, cond in pairs(node) do
                if cond_key == "Composite" and type(cond) == "table" then
                    local subs = cond.conditions
                    local has_subs = type(subs) == "table" and #subs > 0
                    -- A composite that actually has conditions must name a
                    -- known operator. An unknown/typo'd one ("and", "ANDD",
                    -- nil) now fails to "no match" at runtime, but we catch it
                    -- at save time so it is not a silent dead rule. An empty
                    -- composite (no conditions) is a harmless no-match and is
                    -- left allowed.
                    if has_subs
                        and (cond.operator ~= "AND" and cond.operator ~= "OR"
                            and cond.operator ~= "NOT") then
                        return false, "Composite operator must be AND, OR or NOT"
                            .. " (got " .. tostring(cond.operator) .. ")"
                    end
                    if type(subs) == "table" then
                        for i, sub in ipairs(subs) do
                            local ok, err = validate_matcher_node(sub, path .. ".Composite[" .. i .. "]")
                            if not ok then
                                return false, err
                            end
                        end
                    end
                elseif type(cond) == "table" then
                    if cond_key == "IP" then
                        local ip_ok, ip_err = check_ip_condition(cond)
                        if not ip_ok then
                            return false, ip_err
                        end
                    end
                    -- Compile-check every regex matcher value ("≈"/"!≈"). An
                    -- invalid pattern stored here used to turn each evaluated
                    -- request into a 503 (compare.match's compile failure path).
                    -- Skipped where ngx.re.compile is absent (minimal rigs).
                    local op = cond.operator
                    if type(ngx.re) == "table" and type(ngx.re.compile) == "function"
                        and (op == "≈" or op == "!≈")
                        and type(cond.value) == "string" and cond.value ~= "" then
                        local cok, cres = pcall(ngx.re.compile, cond.value, "isjo")
                        if not cok or not cres then
                            return false, "invalid regex in matcher." .. path .. "."
                                .. tostring(cond_key) .. ": " .. tostring(cond.value)
                        end
                    end
                end
            end
            return true
        end
        local matcher_ok, matcher_err = validate_matcher_node(matcher_def, "")
        if not matcher_ok then
            return false, matcher_err
        end
    end
    if rule.code ~= nil then
        if type(rule.code) ~= "number" or rule.code < 200 or rule.code > 599 then
            return false, "code must be a valid HTTP status code (200-599)"
        end
    end
    if rule.response and type(rule.response) == "string" then
        local cfg = require("core.config")
        if not cfg.response or not cfg.response[rule.response] then
            return false, "response template '" .. rule.response .. "' not found"
        end
    end
    if rule.rate_limit and rule.rate_limit.enable then
        local max_hits = rule.rate_limit.max_hits
        local window  = rule.rate_limit.window
        if type(max_hits) ~= "number" or max_hits < 1 or max_hits > 10000 then
            return false, "rate_limit.max_hits must be between 1 and 10000"
        end
        if type(window) ~= "number" or window < 1 or window > 3600 then
            return false, "rate_limit.window must be between 1 and 3600 seconds"
        end
        if rule.rate_limit.action and rule.rate_limit.action ~= "log" and rule.rate_limit.action ~= "block" then
            return false, "rate_limit.action must be 'log' or 'block'"
        end
    end
    return true
end

-- ---------------------------------------------------------------------------
-- create_rule  — create a new rule with auto-generated ID and metadata
-- ---------------------------------------------------------------------------
function _M.create_rule(rule)
    local ok, err = _M.validate_rule(rule)
    if not ok then return false, err end

    local id = rule.id or _M.generate_id(rule.name)

    -- Check for duplicate ID
    local rules_obj = _M.load_rules()
    local rules = (rules_obj and rules_obj.rules) or {}
    for _, r in ipairs(rules) do
        if r.id == id then
            return false, "rule id already exists: " .. id
        end
    end

    local now = os.date("!%Y-%m-%dT%H:%M:%SZ")
    local new_rule = deep_copy(rule)
    if type(new_rule.hosts) == "table" and #new_rule.hosts == 0 then
        new_rule.hosts = nil
    end
    new_rule.id           = id
    new_rule.enable       = (rule.enable ~= false)
    new_rule.priority     = rule.priority or 100
    new_rule.created_at   = now
    new_rule.updated_at   = now
    new_rule.created_by   = "admin"
    new_rule.version      = 1
    new_rule.hit_count    = 0

    rules[#rules + 1] = new_rule
    local save_ok, save_err = _M.save_rules(rules, "create", rules_obj and rules_obj.version)
    if not save_ok then return false, save_err end
    return true, new_rule
end

-- ---------------------------------------------------------------------------
-- update_rule  — update an existing rule
-- ---------------------------------------------------------------------------
function _M.update_rule(rule_id, updates)
    local rules_obj = _M.load_rules()
    local rules = (rules_obj and rules_obj.rules) or {}
    for i, r in ipairs(rules) do
        if r.id == rule_id then
            updates.updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ")
            updates.version    = (r.version or 1) + 1

            local merged, merge_err = _M.merge_rule(r, updates)
            if not merged then return false, merge_err end
            local ok_v, err_v = _M.validate_rule(merged)
            if not ok_v then return false, err_v end
            rules[i] = merged
            local save_ok, save_err = _M.save_rules(rules, "update", rules_obj and rules_obj.version)
            if not save_ok then return false, save_err end
            return true, merged
        end
    end
    return false, "rule not found: " .. rule_id
end

-- ---------------------------------------------------------------------------
-- delete_rule  — delete a rule
-- ---------------------------------------------------------------------------
--- Locate the shipped factory rule set (deployed with the verynginx tree).
-- (moved next to rules_path() above so load_from_file's factory fail-over
-- can see it; the local must be declared before its first use.)
-- (function definition moved up; see rules_path section)

--- Pure merge: append factory rules whose id is missing from the current
--- set. Existing rules (factory or custom, modified or not) are untouched;
--- default-file order is preserved for the appended tail.
--- Exported as _M._merge_missing for unit tests.
local function merge_missing(current, defaults)
    local by_id = {}
    for _, r in ipairs(current) do
        if type(r) == "table" and r.id then by_id[r.id] = true end
    end
    local merged = current
    local restored_ids = {}
    for _, dr in ipairs(defaults) do
        if type(dr) == "table" and dr.id and not by_id[dr.id] then
            by_id[dr.id] = true
            merged[#merged + 1] = deep_copy(dr)
            restored_ids[#restored_ids + 1] = dr.id
        end
    end
    return merged, restored_ids
end
_M._merge_missing = merge_missing

-- Fields treated as *factory content* by force-sync: everything a factory
-- rule owns except the operator's behavioral choices (enable, action,
-- code, response) and history/bookkeeping fields (version, timestamps,
-- hit_count, ...). Preserving enable/action means a gray-release action
-- state survives the sync.
local _SYNC_FIELDS = { "name", "description", "category", "severity",
                       "priority", "matcher", "tags" }

local function deep_equal(a, b)
    if a == b then return true end
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    for k, v in pairs(a) do
        if not deep_equal(v, b[k]) then return false end
    end
    for k in pairs(b) do
        if a[k] == nil then return false end
    end
    return true
end
_M._deep_equal = deep_equal

--- Read the shipped factory defaults file (shared by the drift report and
-- accept-factory-actions). Returns the decoded file object or nil + err.
local function read_factory_file()
    local f = io.open(default_rules_path(), "r")
    if not f then
        return nil, "factory defaults not found: " .. default_rules_path()
    end
    local raw = f:read("*all")
    f:close()
    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= "table" or type(decoded.rules) ~= "table" then
        return nil, "factory defaults unreadable"
    end
    return decoded
end

--- Compare a loaded rule set against the shipped factory defaults.
-- kind: "content" (matcher differs), "action" (operator override vs the
-- factory action), "missing" (factory rule absent from the runtime set).
-- Custom rules (ids not in the factory file) are intentional and not
-- reported. P0-2 context: upgrades keep the runtime file as-is and
-- force-sync preserves action by design, so a factory fix can silently
-- never reach an install — this makes the drift visible.
-- factory_rules (optional) skips the file read for unit tests.
-- Returns { drift = {...}, checked = N } or nil + err.
function _M._factory_drift_report(rules_obj, factory_rules)
    local defaults = factory_rules
    if not defaults then
        local decoded, derr = read_factory_file()
        if not decoded then return nil, derr end
        defaults = decoded
    end
    if type(defaults.rules) ~= "table" then
        return nil, "factory defaults malformed"
    end
    local by_id = {}
    for _, r in ipairs((rules_obj and rules_obj.rules) or {}) do
        if type(r) == "table" and r.id then by_id[r.id] = r end
    end
    local drift = {}
    for _, fr in ipairs(defaults.rules) do
        if type(fr) == "table" and fr.id then
            local rt = by_id[fr.id]
            if not rt then
                drift[#drift + 1] = { id = fr.id, kind = "missing",
                                      factory_action = fr.action }
            else
                if not deep_equal(rt.matcher, fr.matcher) then
                    drift[#drift + 1] = { id = fr.id, kind = "content",
                                          runtime_action = rt.action,
                                          factory_action = fr.action }
                end
                if rt.action ~= fr.action then
                    drift[#drift + 1] = { id = fr.id, kind = "action",
                                          runtime_action = rt.action,
                                          factory_action = fr.action }
                end
            end
        end
    end
    return { drift = drift, checked = #(defaults.rules or {}) }
end

--- Public drift check (API): load the runtime set, compare to factory.
function _M.factory_drift()
    local rules_obj = _M.load_rules()
    if not rules_obj or not rules_obj.rules then
        return nil, "no runtime rules loaded"
    end
    return _M._factory_drift_report(rules_obj)
end

--- Force-sync merge: existing rules get their factory *content* refreshed
--- from the defaults while the operator's enable/action (plus code and
--- response) choices are preserved. Missing factory rules are appended;
--- custom rules (ids absent from defaults) are untouched. Rules whose
--- content already matches are left alone (no version churn).
--- Exported as _M._sync_defaults for unit tests.
local function sync_defaults(current, defaults)
    local by_id = {}
    for _, r in ipairs(current) do
        if type(r) == "table" and r.id then by_id[r.id] = r end
    end
    local merged = current
    local restored_ids, updated_ids = {}, {}
    for _, dr in ipairs(defaults) do
        local cur = by_id[dr.id]
        if not cur then
            by_id[dr.id] = dr.id
            merged[#merged + 1] = deep_copy(dr)
            restored_ids[#restored_ids + 1] = dr.id
        else
            local changed = false
            for _, f in ipairs(_SYNC_FIELDS) do
                if not deep_equal(cur[f], dr[f]) then
                    cur[f] = deep_copy(dr[f])
                    changed = true
                end
            end
            if changed then
                -- monotone version: never lower a version the operator has
                -- already advanced past via dashboard edits
                cur.version = math.max(tonumber(cur.version) or 0,
                                        tonumber(dr.version) or 0)
                updated_ids[#updated_ids + 1] = dr.id
            end
        end
    end
    return merged, restored_ids, updated_ids
end
_M._sync_defaults = sync_defaults

-- ---------------------------------------------------------------------------
-- accept-factory-actions — the drift banner's explicit per-id escape hatch.
--
-- force-sync deliberately never touches `action` (gray-release states must
-- survive upgrades), which also means a STALE operator action — e.g. a
-- v9-era `block` that the factory has since demoted to `log` because it
-- false-kills — can never be repaired automatically. The drift report
-- cannot tell "intentional gray" from "stale": only the operator can.
-- This flips `action` alone for explicitly listed ids; content, enable,
-- code and response stay untouched.

--- Pure merge core (exported for unit tests): set the runtime action of
-- each listed id to the factory action. Ids that are unknown, not factory
-- rules, or already matching are reported as skipped (with the reason).
-- Repeated ids are processed once. Returns current (mutated in place),
-- accepted ids, skipped reason strings.
local function accept_actions(current, defaults, ids)
    local dby, cby = {}, {}
    for _, dr in ipairs(defaults) do
        if type(dr) == "table" and dr.id then dby[dr.id] = dr end
    end
    for _, cr in ipairs(current) do
        if type(cr) == "table" and cr.id then cby[cr.id] = cr end
    end
    local accepted, skipped, seen = {}, {}, {}
    for _, id in ipairs(ids) do
        if type(id) ~= "string" or #id == 0 or #id > 64 then
            skipped[#skipped + 1] = "(bad id)"
        elseif not seen[id] then
            seen[id] = true
            local cur, fac = cby[id], dby[id]
            if not cur then
                skipped[#skipped + 1] = id .. " (not found)"
            elseif not fac then
                skipped[#skipped + 1] = id .. " (not a factory rule)"
            elseif cur.action == fac.action then
                skipped[#skipped + 1] = id .. " (action already matches factory)"
            else
                cur.action = fac.action
                -- monotone, same rule as sync_defaults: never lower a
                -- version the operator has already advanced past.
                cur.version = math.max(tonumber(cur.version) or 0,
                                       tonumber(fac.version) or 0)
                accepted[#accepted + 1] = id
            end
        end
    end
    return current, accepted, skipped
end
_M._accept_actions = accept_actions

--- Public entry (API): accept factory actions for the given ids.
-- @return result { accepted, skipped, present } or nil + err
function _M.accept_factory_actions(ids)
    if type(ids) ~= "table" or #ids == 0 then
        return nil, "ids required"
    end
    if #ids > 200 then
        return nil, "too many ids (max 200)"
    end
    local defaults, derr = read_factory_file()
    if not defaults then return nil, derr end
    local rules_obj = _M.load_rules()
    if not rules_obj or not rules_obj.rules then
        return nil, "no runtime rules loaded"
    end
    local merged, accepted, skipped =
        accept_actions(rules_obj.rules, defaults.rules, ids)
    local result = { accepted = accepted, skipped = skipped,
                     present = #rules_obj.rules }
    if #accepted == 0 then
        -- Nothing actually flipped: do not bump the version or write a
        -- history entry (same no-op contract as restore_defaults).
        result.message = "没有可接受的出厂动作差异"
        return result
    end
    local ok, err = _M.save_rules(merged, "accept_factory_actions",
                                  rules_obj.version)
    if not ok then
        return nil, "save failed: " .. tostring(err)
    end
    return result
end

--- Restore factory rules from configs/waf-rules.default.json by id.
--- Default mode is additive only: rules already present (whatever their
--- current content) and custom rules are never touched, so a misbehaving
--- default file cannot overwrite operator work.
--- opts.force = true additionally syncs existing rules' factory *content*
--- (name/matcher/severity/...) to the defaults while preserving the
--- operator's enable/action choices — this is how upgrades deliver factory
--- fixes to installations that already carry an older copy of a rule.
-- @return result table or nil + err
function _M.restore_defaults(opts)
    opts = opts or {}
    local force = opts.force == true
    local f = io.open(default_rules_path(), "r")
    if not f then
        return nil, "default rules file not found: " .. default_rules_path()
    end
    local content = f:read("*all")
    f:close()
    local ok, data = pcall(json.decode, content)
    if not ok or type(data) ~= "table" or type(data.rules) ~= "table" or #data.rules == 0 then
        return nil, "default rules file invalid"
    end

    -- Validate candidates up front; an invalid factory rule is reported as
    -- skipped instead of aborting the whole restore. Entries that lack an
    -- id cannot be matched additively — count them in skipped too so the
    -- dashboard's "skipped N" number reflects every junk entry, not just
    -- the malformed ones that happen to carry an id.
    local valid_defaults, skipped = {}, {}
    for _, dr in ipairs(data.rules) do
        if type(dr) == "table" and dr.id then
            local okv, verr = _M.validate_rule(dr)
            if okv then
                valid_defaults[#valid_defaults + 1] = dr
            else
                skipped[#skipped + 1] = dr.id .. " (" .. tostring(verr) .. ")"
            end
        else
            skipped[#skipped + 1] = "(no id)"
        end
    end

    local rules_obj = _M.load_rules()
    local current = (rules_obj and rules_obj.rules) or {}
    local merged, restored_ids, updated_ids
    if force then
        merged, restored_ids, updated_ids = sync_defaults(current, valid_defaults)
    else
        merged, restored_ids = merge_missing(current, valid_defaults)
        updated_ids = {}
    end

    local result = {
        restored = #restored_ids,
        restored_ids = restored_ids,
        updated = #updated_ids,
        updated_ids = updated_ids,
        present = #current,
        skipped = skipped,
    }
    if #restored_ids == 0 and #updated_ids == 0 then
        -- Nothing missing and nothing stale: do not bump the version or
        -- write a history entry.
        result.message = force and "所有出厂规则内容均为最新"
            or "没有缺失的出厂规则"
        return result
    end

    local save_ok, save_err = _M.save_rules(merged,
        force and "sync_defaults" or "restore_defaults",
        rules_obj and rules_obj.version)
    if not save_ok then
        return nil, "save failed: " .. tostring(save_err)
    end
    return result
end

function _M.delete_rule(rule_id)
    local rules_obj = _M.load_rules()
    local rules = (rules_obj and rules_obj.rules) or {}
    for i, r in ipairs(rules) do
        if r.id == rule_id then
            table.remove(rules, i)
            return _M.save_rules(rules, "delete", rules_obj and rules_obj.version)
        end
    end
    return false, "rule not found: " .. rule_id
end

-- ---------------------------------------------------------------------------
-- create_mock_context  — create a fake request context for rule testing
-- ---------------------------------------------------------------------------
--- Minimal percent-decoder for the rule tester. Production
--- ngx.req.get_uri_args decodes names and values; without this the tester
--- reported "?q=%3Cscript%3E" as non-matching while production blocks it —
--- a debugging trap (E-4).
local function url_unquote(s)
    if not s then return "" end
    if not s:find("%", 1, true) and not s:find("+", 1, true) then return s end
    s = s:gsub("+", " ")
    return (s:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end))
end

--- Mock of ngx.req.get_uri_args for the rule tester: percent-decodes both
--- names and values, and mirrors production's repeated-key list semantics
--- (production returns a list per key; args.lua iterates it).
function _M._mock_uri_args(uri)
    local args = {}
    local qs = uri and uri:match("%?(.*)")
    if not qs then return args end
    for pair in qs:gmatch("([^&]+)") do
        local eq = pair:find("=", 1, true)
        local k, v
        if eq then
            k, v = url_unquote(pair:sub(1, eq - 1)), url_unquote(pair:sub(eq + 1))
        else
            k, v = url_unquote(pair), ""
        end
        local cur = args[k]
        if cur == nil then
            args[k] = v
        elseif type(cur) == "table" then
            cur[#cur + 1] = v
        else
            args[k] = { cur, v }
        end
    end
    return args
end

function _M.create_mock_context(case)
    case = case or {}
    local ctx = {
        request = {
            uri          = case.uri or "/",
            method       = case.method or "GET",
            remote_addr  = case.ip or "127.0.0.1",
            host         = case.host or "localhost",
            user_agent   = case.ua or "Mozilla/5.0",
            referer      = case.referer or "",
            scheme       = "http",
            _body_args   = nil,
            _body_read   = false,
            _body_error  = nil,
        },
        action_result    = nil,
        data             = {},
        match_cache      = {},
        match_cache_size = 0,
    }

    function ctx:get_uri_args()
        return _M._mock_uri_args(self.request.uri)
    end

    function ctx:get_body_args()
        return self.request._body_args or {}
    end

    function ctx:set_action(action, action_data)
        self.action_result = { type = action, data = action_data }
    end

    function ctx:has_decision()
        return self.action_result ~= nil
    end

    function ctx:clear_action()
        self.action_result = nil
    end

    function ctx:set_data(k, v)
        self.data[k] = v
    end

    function ctx:get_data(k)
        return self.data[k]
    end

    return ctx
end

-- ---------------------------------------------------------------------------
-- test_rule  — test a rule against a set of test cases
-- ---------------------------------------------------------------------------
function _M.test_rule(rule, test_cases)
    local results = {}
    if type(test_cases) ~= "table" then return results end
    if not rule or not rule.matcher then
        for _, case in ipairs(test_cases) do
            results[#results + 1] = {
                name    = case.name,
                uri     = case.uri,
                matched = false,
                passed  = false
            }
        end
        return results
    end
    for _, case in ipairs(test_cases) do
        local ctx = _M.create_mock_context(case)
        local matched = matcher.test(rule.matcher, ctx)
        results[#results + 1] = {
            name    = case.name,
            uri     = case.uri,
            matched = matched,
            passed  = (matched == case.expected)
        }
    end
    return results
end

-- ---------------------------------------------------------------------------
-- check_rate_limit  — sliding-window rate limit via shared dict incr
-- ---------------------------------------------------------------------------
function _M.check_rate_limit(rule_id, rule)
    if not rule.rate_limit or not rule.rate_limit.enable then
        return true
    end
    local shared = ngx.shared.vn_config
    if not shared then return true end

    -- tonumber guards legacy/corrupt rows: validate_rule rejects non-numeric
    -- values on save, but a rule written before that check must not make the
    -- per-request limiter raise.
    local window = tonumber(rule.rate_limit.window) or 60
    local max_hits = tonumber(rule.rate_limit.max_hits) or 10
    local slot = math.floor(ngx.time() / window)
    local key = RATE_PREFIX .. rule_id .. ":" .. tostring(slot)
    local count = shared:incr(key, 1, 0, window * 2)
    if not count then
        -- incr failure indicates the key was created with TTL but
        -- immediately expired in a race — treat as not limited
        return true
    end
    -- Sliding-window approximation: with the old pure fixed slot, a burst
    -- of 2×max_hits is possible at the slot boundary. The length-W window
    -- ending anywhere in the current slot fully covers the current slot
    -- plus (at most) the tail of the previous one, so adding the previous
    -- slot's count is a conservative approximation of a sliding window.
    local prev = tonumber(shared:get(RATE_PREFIX .. rule_id .. ":" .. tostring(slot - 1)) or 0) or 0
    if count + prev > max_hits then
        return false
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Capture request detail once per request, cache in ngx.ctx for reuse.
-- ---------------------------------------------------------------------------
local function capture_request_detail()
    if ngx.ctx and ngx.ctx._waf_req_detail then
        return ngx.ctx._waf_req_detail
    end
    local detail = {
        headers = {},
        body_snippet = "",
    }
    -- Capture headers
    local headers = ngx.req.get_headers()
    for k, v in pairs(headers) do
        if type(v) == "string" and #v < 500 then
            detail.headers[k] = v
        end
    end
    -- Capture body snippet (first 1KB)
    pcall(function()
        ngx.req.read_body()
        local body = ngx.req.get_body_data()
        if body and #body > 0 then
            detail.body_snippet = body:sub(1, 1024)
        end
    end)
    -- Capture the TLS/HTTP fingerprint (JA4 > JA3 > negotiated-cipher fallback).
    -- ja3_fingerprint stays the storage key — renaming it would orphan every
    -- existing hit record and alert statistic; the VALUE now carries its kind
    -- prefix ("ja4:…"), and tls_fingerprint/tls_fingerprint_kind are added
    -- alongside for new readers.
    pcall(function()
        local tls_mod = require "core.tls_fingerprint"
        local rec = tls_mod.get()
        if rec then
            detail.ja3_fingerprint = rec.value
            detail.tls_fingerprint = rec.value
            detail.tls_fingerprint_kind = rec.kind
            if rec.family then detail.tls_fingerprint_family = rec.family end
        end
    end)
    if ngx.ctx then
        ngx.ctx._waf_req_detail = detail
    end
    return detail
end

-- ---------------------------------------------------------------------------
-- record_hit  — push a hit event into the async buffer (O(1), non-blocking)
-- ---------------------------------------------------------------------------
function _M.record_hit(rule_id, ctx, action)
    local shared = ngx.shared.vn_config
    local hit_action = action or "log"

    -- Independent per-day counters first, before any sampling drop: they
    -- power "today's hits" and must stay exact even when the sample buffer
    -- is full or the per-rule cap below has been reached. (Previously they
    -- were incremented only after the buffer guard, so a single hot rule
    -- filling the buffer silently froze *every* rule's stats.)
    pcall(function()
        local day = os.date("!%Y%m%d")
        shared:incr("waf_rule_stats:" .. tostring(rule_id) .. ":today:" .. day, 1, 0, 172800)
        if hit_action == "challenge" then
            -- Per-day challenge count: numerator of the analytics pass-rate
            -- (:cpass:) is also per-day; a lifetime denominator made the rate
            -- decay toward 0% over time.
            shared:incr("waf_rule_stats:" .. tostring(rule_id) .. ":chal:" .. day, 1, 0, 172800)
        end
    end)

    -- Per-rule sampling cap per flush cycle: a rule matching a high-traffic
    -- path (e.g. a log rule on /login) records at most
    -- HIT_CAP_PER_RULE_PER_CYCLE samples per cycle, leaving buffer slots
    -- for every other rule instead of evicting their samples.
    local cap_key = HIT_PREFIX .. "cap:" .. tostring(rule_id)
        .. ":" .. tostring(math.floor(ngx.time() / HIT_FLUSH_INTERVAL))
    local capn = shared:incr(cap_key, 1, 0, HIT_FLUSH_INTERVAL * 2)
    if capn and capn > HIT_CAP_PER_RULE_PER_CYCLE then
        return
    end

    -- Drop remaining sample if buffer is too large (prevents unbounded
    -- growth when flush cannot keep pace, e.g. burst >5000 hits per 30s
    -- cycle)
    local head = tonumber(shared:get(HIT_PREFIX .. "head") or 0)
    local tail = tonumber(shared:get(HIT_PREFIX .. "tail") or 0)
    if tail - head >= 5000 then
        return
    end

    local hit_data = table.concat({
        rule_id,
        hit_action,
        tostring(ngx.time()),
        ctx.request.uri or "",
        ctx.request.remote_addr or "",
        ctx.request.method or "GET"
    }, "|")

    local idx = shared:incr(HIT_PREFIX .. "tail", 1, 0)
    if not idx then
        return
    end
    -- TTL: a consumer racing this write can advance head past the slot,
    -- leaving it unconsumed forever — let strays self-expire instead of
    -- leaking vn_config under sustained load.
    shared:set(HIT_PREFIX .. tostring(idx), hit_data, 600)

    -- Ring buffer for recent hits display (keep last 100)
    local ring_idx = (shared:incr("waf_recent_hits:idx", 1, 0) - 1) % 100 + 1

    -- Build detail reusing cached request-level data (headers/body/ja3)
    local req_detail = capture_request_detail()
    local detail = {
        rule_id = rule_id,
        action = hit_action,
        timestamp = ngx.time(),
        uri = ctx.request.uri or "",
        ip = ctx.request.remote_addr or "",
        method = ctx.request.method or "GET",
        user_agent = ctx.request.user_agent or "",
        query_string = ngx.var.query_string or "",
        headers = req_detail.headers,
        body_snippet = req_detail.body_snippet,
        ja3_fingerprint = req_detail.ja3_fingerprint,
        -- kind/family are derived fields, not storage keys: the dashboard
        -- reads them off the detail, and the alert correlator still groups on
        -- the prefixed ja3_fingerprint value.
        tls_fingerprint = req_detail.tls_fingerprint,
        tls_fingerprint_kind = req_detail.tls_fingerprint_kind,
        tls_fingerprint_family = req_detail.tls_fingerprint_family,
    }
    shared:set("waf_recent_hits:data:" .. ring_idx, json.encode(detail))
end

-- ---------------------------------------------------------------------------
-- get_recent_hits  — read the ring buffer of recent WAF hits
-- ---------------------------------------------------------------------------
function _M.get_recent_hits(limit)
    local shared = ngx.shared.vn_config
    if not shared then return {} end
    local tail = tonumber(shared:get("waf_recent_hits:idx") or 0)
    if not tail or tail == 0 then return {} end
    limit = limit or 50
    if limit > 100 then limit = 100 end
    local hits = {}
    for i = 0, limit - 1 do
        local idx = ((tail - 1 - i) % 100) + 1
        local data = shared:get("waf_recent_hits:data:" .. idx)
        if not data then break end
        local ok, detail = pcall(json.decode, data)
        if ok and detail then
            hits[#hits + 1] = {
                rule_id = detail.rule_id or "",
                time = detail.timestamp or 0,
                uri = detail.uri or "",
                ip = detail.ip or "",
                method = detail.method or "GET",
                ring_idx = idx,
            }
        end
    end
    return hits
end

-- ---------------------------------------------------------------------------
-- persist_recent_hits  — write the ring buffer to disk so it survives
--                        nginx restart.  Called by ngx.timer.every.
-- ---------------------------------------------------------------------------
function _M.persist_recent_hits()
    local shared = ngx.shared.vn_config
    if not shared then return end
    local entries = {}
    for ri = 1, 100 do
        local data = shared:get("waf_recent_hits:data:" .. ri)
        if data then entries[#entries + 1] = data end
    end
    if #entries == 0 then return end
    local path = ensure_writable_dir() .. "waf-recent-hits.json"
    local encoded, err = json.encode(entries)
    if not encoded then
        ngx.log(ngx.WARN, "waf-rule-manager: persist encode failed: ", tostring(err))
        return
    end
    local ok, werr = fs.write_atomic(path, encoded, 416)  -- 0640
    if not ok then
        ngx.log(ngx.WARN, "waf-rule-manager: recent-hits write failed: ",
            tostring(werr))
    end
end

-- ---------------------------------------------------------------------------
-- restore_recent_hits  — re-populate the ring buffer from disk after a
--                        restart.  Only the first worker actually loads.
-- ---------------------------------------------------------------------------
function _M.restore_recent_hits()
    local shared = ngx.shared.vn_config
    if not shared then return end

    -- Only restore once across all workers
    if not shared:add("waf_recent_hits:restored", 1) then return end

    local path = ensure_writable_dir() .. "waf-recent-hits.json"
    local f = io.open(path, "r")
    if not f then return end
    local content = f:read("*all")
    f:close()
    if not content or content == "" then return end
    local ok, entries = pcall(json.decode, content)
    if not ok or type(entries) ~= "table" then return end

    for _, data in ipairs(entries) do
        local ring_idx = (shared:incr("waf_recent_hits:idx", 1, 0) - 1) % 100 + 1
        shared:set("waf_recent_hits:data:" .. ring_idx, data)
    end
end

-- ---------------------------------------------------------------------------
-- flush_hit_stats  — consume the hit buffer and aggregate into persistent
--                    rule stats.  Called by ngx.timer.every.
-- ---------------------------------------------------------------------------
function _M.flush_hit_stats()
    local shared = ngx.shared.vn_config
    if not shared then return end

    local head = tonumber(shared:get(HIT_PREFIX .. "head") or 0)
    local tail = tonumber(shared:get(HIT_PREFIX .. "tail") or 0)
    if not tail or head >= tail then return end

    local max_process = math.min(tail - head, 5000)

    local stats_agg = {}
    for i = 1, max_process do
        local key = HIT_PREFIX .. tostring(head + i)
        local hit_data = shared:get(key)
        if hit_data then
            shared:delete(key)
            -- Format: rule_id|action|timestamp|uri|ip|method
            local rule_id, action, ts_str, rest = hit_data:match(
                "^([^|]*)|([^|]*)|([^|]*)|(.*)$")
            -- Parse uri from rest (URI may contain | so greedy from right)
            local uri = rest and rest:match("^(.-)|[^|]*|[^|]*$") or rest
            if rule_id and #rule_id > 0 then
                local ts = tonumber(ts_str)
                if not stats_agg[rule_id] then
                    stats_agg[rule_id] = { hit_count = 0, block_count = 0, challenge_count = 0,
                        last_triggered = 0, last_matched_uri = "" }
                end
                local agg = stats_agg[rule_id]
                agg.hit_count = agg.hit_count + 1
                if action == "block" then agg.block_count = (agg.block_count or 0) + 1 end
                if action == "challenge" then agg.challenge_count = (agg.challenge_count or 0) + 1 end
                if ts and ts > agg.last_triggered then
                    agg.last_triggered = ts
                    agg.last_matched_uri = uri or ""
                end
            end
        end
    end

    -- Advance head pointer
    shared:set(HIT_PREFIX .. "head", head + max_process)

    -- Merge aggregated stats into persistent stats
    for rule_id, agg in pairs(stats_agg) do
        local stats_key = STATS_PREFIX .. rule_id
        local existing_json = shared:get(stats_key)
        local existing = {}
        if existing_json then
            local ok, decoded = pcall(json.decode, existing_json)
            if ok and type(decoded) == "table" then
                existing = decoded
            end
        end

        -- Accumulate
        agg.hit_count = (existing.hit_count or 0) + agg.hit_count
        agg.block_count = (existing.block_count or 0) + (agg.block_count or 0)
        agg.challenge_count = (existing.challenge_count or 0) + (agg.challenge_count or 0)
        if agg.last_triggered < (existing.last_triggered or 0) then
            agg.last_triggered   = existing.last_triggered
            agg.last_matched_uri = existing.last_matched_uri or ""
        end

        shared:set(stats_key, json.encode(agg))
        -- Maintain index of rule stat keys for fast iteration (atomic with lock)
        local locks = ngx.shared.vn_locks
        if locks then
            local STATS_INDEX_LOCK_KEY = "waf_rule_stats:index_lock"
            local STATS_INDEX_LOCK_TTL = 5
            local STATS_INDEX_LOCK_SLEEP = 0.002
            local STATS_INDEX_LOCK_MAX_RETRIES = 500
            local token = require("core.random").bytes(8)
            local retries = 0
            while not locks:add(STATS_INDEX_LOCK_KEY, token, STATS_INDEX_LOCK_TTL) do
                retries = retries + 1
                if retries > STATS_INDEX_LOCK_MAX_RETRIES then
                    ngx.log(ngx.WARN, "waf-rule-manager: index lock unavailable after ",
                        STATS_INDEX_LOCK_MAX_RETRIES, " retries; index may miss key: ",
                        rule_id)
                    goto index_done
                end
                ngx.sleep(STATS_INDEX_LOCK_SLEEP)
            end
            -- Re-check under lock
            local idx_raw = shared:get(STATS_INDEX_KEY) or ""
            if not idx_raw:find("\n" .. rule_id .. "\n", 1, true) then
                shared:set(STATS_INDEX_KEY, idx_raw .. rule_id .. "\n", 0)
            end
            if locks:get(STATS_INDEX_LOCK_KEY) == token then
                locks:delete(STATS_INDEX_LOCK_KEY)
            end
            ::index_done::
        end
    end
end

-- ---------------------------------------------------------------------------
-- init_worker  — restore hits from disk, set up periodic timers
-- ---------------------------------------------------------------------------
function _M.init_worker()
    _M.restore_recent_hits()
    _M.restore_rule_stats()

    -- Only worker 0 runs periodic timers to avoid double counting / head races
    if ngx.worker.id() ~= 0 then return end

    local ok, err = ngx.timer.every(30, function()
        _M.flush_hit_stats()
        _M.persist_recent_hits()
        _M.persist_rule_stats()
    end)
    if not ok then
        ngx.log(ngx.ERR, "waf-rule-manager: failed to create timer: ", tostring(err))
    end
end

-- ---------------------------------------------------------------------------
-- persist_rule_stats  — save per-rule stats to disk so total/today hits
--                       survive nginx restart.  Called by ngx.timer.every.
-- Uses STATS_INDEX_KEY to avoid get_keys(0) 1024-key ceiling.
-- ---------------------------------------------------------------------------
function _M.persist_rule_stats()
    local shared = ngx.shared.vn_config
    if not shared then return end

    local idx_raw = shared:get(STATS_INDEX_KEY)
    if not idx_raw then return end

    local stats = {}
    local day = os.date("!%Y%m%d")
    for rule_id in idx_raw:gmatch("([^\n]+)") do
        if rule_id ~= "" then
            local raw = shared:get(STATS_PREFIX .. rule_id)
            if raw then
                local ok, decoded = pcall(json.decode, raw)
                if ok and type(decoded) == "table" then
                    -- The per-day counter (waf_rule_stats:<id>:today:<utcday>)
                    -- lives ONLY in the restart-reset vn_config dict, while
                    -- the lifetime blob above is persisted. Without
                    -- carrying today's count through, a full restart makes
                    -- "今日命中" silently 0 while "总命中" stays high.
                    local today_val = shared:get(STATS_PREFIX .. rule_id .. ":today:" .. day)
                    if today_val then
                        decoded.today_utc_day = day
                        decoded.today_hits = tonumber(today_val) or 0
                    end
                    stats[rule_id] = decoded
                end
            end
        end
    end
    if next(stats) == nil then return end

    local path = ensure_writable_dir() .. "waf-rule-stats.json"
    local encoded, err = json.encode(stats)
    if not encoded then
        ngx.log(ngx.WARN, "waf-rule-manager: stats persist encode failed: ", tostring(err))
        return
    end
    local ok, werr = fs.write_atomic(path, encoded, 416)  -- 0640
    if not ok then
        ngx.log(ngx.WARN, "waf-rule-manager: stats write failed: ",
            tostring(werr))
    end
end

-- ---------------------------------------------------------------------------
-- restore_rule_stats  — re-populate per-rule stats from disk after restart.
--                        Only the first worker actually loads.
-- ---------------------------------------------------------------------------
function _M.restore_rule_stats()
    local shared = ngx.shared.vn_config
    if not shared then return end

    -- Only restore once across all workers
    if not shared:add("waf_rule_stats:restored", 1) then return end

    local path = ensure_writable_dir() .. "waf-rule-stats.json"
    local f = io.open(path, "r")
    if not f then return end
    local content = f:read("*all")
    f:close()
    if not content or content == "" then return end
    local ok, stats = pcall(json.decode, content)
    if not ok or type(stats) ~= "table" then return end

    local count = 0
    local idx_parts = {}
    local day = os.date("!%Y%m%d")
    for rule_id, data in pairs(stats) do
        shared:set(STATS_PREFIX .. rule_id, json.encode(data))
        -- Restore today's daily counter when the persisted snapshot is for
        -- the current UTC day (see persist_rule_stats).
        if data.today_utc_day and data.today_utc_day == day and data.today_hits then
            shared:set(STATS_PREFIX .. rule_id .. ":today:" .. day, tostring(data.today_hits), 0)
        end
        idx_parts[#idx_parts + 1] = rule_id
        count = count + 1
    end
    if #idx_parts > 0 then
        shared:set(STATS_INDEX_KEY, table.concat(idx_parts, "\n") .. "\n", 0)
    end
    ngx.log(ngx.NOTICE, "waf-rule-manager: restored stats for ", count, " rules")
end

-- ---------------------------------------------------------------------------
-- rollback  -- restore rules from a previous version in history
-- ---------------------------------------------------------------------------
function _M.rollback(rule_id, target_version)
    local history = _M.get_history(100)
    for _, record in ipairs(history) do
        if record.version == target_version then
            if not record.rule_data then
                return false, "version " .. tostring(target_version) .. " has no rule data"
            end
            local rules = record.rule_data
            -- If rule_id is provided, verify it exists in the restored set
            if rule_id and #rule_id > 0 then
                local found = false
                for _, r in ipairs(rules) do
                    if r.id == rule_id then
                        found = true
                        break
                    end
                end
                if not found then
                    return false, "rule not found in version: " .. tostring(target_version)
                end
            end
            return _M.save_rules(rules, "rollback")
        end
    end
    return false, "version not found in history"
end

-- ---------------------------------------------------------------------------
-- reload  — force reload rules from file into shared dict
-- ---------------------------------------------------------------------------
function _M.reload()
    local rules_obj = _M.load_from_file()
    if not rules_obj then
        return false, "no rules file found"
    end
    return _M.save_rules(rules_obj.rules, "reload")
end

return _M