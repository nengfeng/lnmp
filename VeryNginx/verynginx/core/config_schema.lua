-- -*- coding: utf-8 -*-
-- @Date    : 2026-07-12
-- @Author  : VeryNginx v2
-- @Disc    : Recursive config schema walker with type-checking and cross-field validation

local _M = {}

local function deep_copy(t)
    if type(t) ~= "table" then return t end
    local copy = {}
    for k, v in pairs(t) do
        copy[k] = deep_copy(v)
    end
    return copy
end

local function is_array(t)
    if type(t) ~= "table" then return false end
    local count = 0
    local max_idx = 0
    for k, _ in pairs(t) do
        count = count + 1
        if type(k) == "number" and k > max_idx and math.floor(k) == k and k > 0 then
            max_idx = k
        end
    end
    return max_idx == count
end

-- JSON files (and older dashboard builds) sometimes serialize numbers as
-- strings (e.g. kernel_ip_blocking.protected_ports saved as ["80"]). A
-- cleanly-formatted numeric string is coerced instead of hard-failing the
-- whole config load; anything that does not parse is still rejected.
-- Returns the number, or nil when the string is not a clean value.
local function coerce_numeric_string(s, integer_only, path, idx)
    local n = tonumber(s)
    if n == nil then return nil end
    if integer_only and math.floor(n) ~= n then return nil end
    if type(ngx) == "table" and type(ngx.log) == "function" then
        local p = tostring(path or "?")
        if idx then p = p .. "[" .. idx .. "]" end
        ngx.log(ngx.WARN, "config schema: coerced numeric string '", s,
                "' to ", tostring(n), " at ", p)
    end
    return n
end

-- ---------------------------------------------------------------------------
-- Recursively normalize a config subtable against a schema node
-- ---------------------------------------------------------------------------
-- schema_node: { default=..., children={...}, enum={...}, min=I, max=I,
--                type="auto"|"string"|"number"|"boolean"|"array"|"object" }
-- raw_value: what user provided (may be nil or partial)
-- opts: { path="...", reject_unknown=false, strict_type=false }
--
-- Returns: { value=<table>, errors={...} }
function _M.normalize_node(schema_node, raw_value, opts)
    opts = opts or {}
    local errors = {}

    if schema_node == nil then
        return { value = raw_value, errors = {} }
    end

    local function add_err(msg)
        local p = opts.path and (opts.path .. ": ") or ""
        errors[#errors + 1] = p .. msg
    end

    -- If no children defined, this is a leaf field
    if not schema_node.children then
        local default = schema_node.default
        local val = raw_value

        if val == nil then
            val = deep_copy(default)
        end

        -- Type validation
        if val ~= nil then
            local decl_type = schema_node.type
            if decl_type == nil or decl_type == "auto" then
                -- infer from default
                if default ~= nil then
                    decl_type = type(default)
                    if decl_type == "table" then
                        decl_type = is_array(default) and "array" or "object"
                    end
                end
            end

            if decl_type == "string" then
                if type(val) ~= "string" then
                    add_err("expected string, got " .. type(val))
                    val = deep_copy(default)
                end
                if schema_node.enum then
                    local found = false
                    for _, ev in ipairs(schema_node.enum) do
                        if ev == val then found = true; break end
                    end
                    if not found then
                        add_err("invalid enum value '" .. tostring(val) .. "'")
                        val = deep_copy(default)
                    end
                end
                -- The declared default (notably session_secret="") is valid
                -- by definition; only explicit non-default values are checked.
                local is_default = schema_node.default ~= nil
                    and type(schema_node.default) == "string"
                    and val == schema_node.default
                if schema_node.min_len and not is_default and #val < schema_node.min_len then
                    add_err("string too short (min_len=" .. schema_node.min_len .. ")")
                    val = deep_copy(default)
                end
                if schema_node.max_len and #val > schema_node.max_len then
                    add_err("string too long (max_len=" .. schema_node.max_len .. ")")
                    val = deep_copy(default)
                end
                -- A declared default is valid by definition: it is the value the schema itself
                -- substitutes when a key is absent, so rejecting it would make
                -- "unset" permanently illegal. alerting.webhook_url had
                -- default = "" alongside pattern = "^https://", and every config
                -- save logged a warning about its own default. Note that Lua
                -- patterns have no alternation, so widening the pattern instead
                -- would not work: "|" is a literal there, not an or.
                --
                -- This skips only an exact match against the default; a value the
                -- operator set to something else is still checked.
                if schema_node.pattern and not is_default
                    and not val:match(schema_node.pattern) then
                    add_err("string does not match pattern '" .. schema_node.pattern .. "'")
                    val = deep_copy(default)
                end
            elseif decl_type == "number" or decl_type == "integer" then
                if type(val) == "string" then
                    local coerced = coerce_numeric_string(
                        val, decl_type == "integer", opts.path)
                    if coerced then val = coerced end
                end
                if type(val) ~= "number" then
                    add_err("expected number, got " .. type(val))
                    val = deep_copy(default)
                else
                    if decl_type == "integer" and math.floor(val) ~= val then
                        add_err("expected integer, got float")
                        val = math.floor(val)
                    end
                    if schema_node.min and val < schema_node.min then
                        add_err("value " .. tostring(val) .. " below min=" .. tostring(schema_node.min))
                        val = schema_node.min
                    end
                    if schema_node.max and val > schema_node.max then
                        add_err("value " .. tostring(val) .. " above max=" .. tostring(schema_node.max))
                        val = schema_node.max
                    end
                end
            elseif decl_type == "boolean" then
                if type(val) ~= "boolean" then
                    add_err("expected boolean, got " .. type(val))
                    val = deep_copy(default)
                end
            elseif decl_type == "array" then
                if type(val) ~= "table" or not is_array(val) then
                    add_err("expected array, got " .. type(val))
                    val = deep_copy(default)
                else
                    -- validate min/max element count
                    local n = #val
                    if schema_node.min and n < schema_node.min then
                        add_err("array too short (min=" .. schema_node.min .. ")")
                    end
                    if schema_node.max and n > schema_node.max then
                        add_err("array too long (max=" .. schema_node.max .. ")")
                    end
                    -- validate each element type if item_schema given
                    if schema_node.items then
                        local item_type = schema_node.items
                        for i, elem in ipairs(val) do
                            if item_type == "string" and type(elem) ~= "string" then
                                add_err("array[" .. i .. "]: expected string, got " .. type(elem))
                            elseif item_type == "integer" then
                                if type(elem) == "string" then
                                    local coerced = coerce_numeric_string(
                                        elem, true, opts.path, i)
                                    if coerced then
                                        val[i] = coerced
                                    else
                                        add_err("array[" .. i
                                                .. "]: expected integer, got string '" .. elem .. "'")
                                    end
                                elseif type(elem) ~= "number" or math.floor(elem) ~= elem then
                                    add_err("array[" .. i .. "]: expected integer, got " .. type(elem))
                                end
                            end
                        end
                    end
                    -- validate uniqueness if unique_items = true
                    if schema_node.unique_items then
                        local seen = {}
                        for i, elem in ipairs(val) do
                            local key = tostring(elem)
                            if seen[key] then
                                add_err("array[" .. i .. "]: duplicate value '" .. key .. "'")
                            end
                            seen[key] = true
                        end
                    end
                end
            elseif decl_type == "object" or decl_type == "table" then
                if type(val) ~= "table" then
                    add_err("expected table, got " .. type(val))
                    val = deep_copy(default)
                end
            end
        end

        return { value = val, errors = errors }
    end

    -- Has children: recursive merge
    local default = schema_node.default or {}
    local val = raw_value

    if val == nil then
        -- Merge over an empty table instead of returning the captured
        -- section default: that default table is partial (it predates
        -- children added later, e.g. security lacks session_secret,
        -- ip_reputation lacks crawler_verify, kernel_ip_blocking lacks
        -- shadow/reconcile_*). Returning it raw made "section absent"
        -- yield a leaner config than "section present" (whose per-child
        -- pass below adds every child that declares a default), so the
        -- save pipeline was not idempotent on its own output: a GET ->
        -- no-op POST -> GET round trip shuffled the on-disk bytes and
        -- therefore the version hash even though nothing had changed.
        val = {}
    end

    if type(val) ~= "table" then
        add_err("expected table, got " .. type(val))
        return { value = deep_copy(default), errors = errors }
    end

    -- Check unknown fields first (before merge) so they get flagged
    local reject_unknown = opts.reject_unknown
    if schema_node.reject_unknown ~= nil then
        reject_unknown = schema_node.reject_unknown
    end

    local unknowns = {}
    for key, _ in pairs(val) do
        if schema_node.children[key] == nil then
            unknowns[#unknowns + 1] = key
        end
    end

    if reject_unknown and #unknowns > 0 then
        table.sort(unknowns)
        add_err("unknown field(s): " .. table.concat(unknowns, ", "))
    end

    -- Recursively merge each child
    local merged = deep_copy(default)
    for key, child_schema in pairs(schema_node.children) do
        local child_val = val[key]
        if child_val ~= nil or child_schema.default ~= nil then
            local child_result = _M.normalize_node(
                child_schema,
                child_val,
                {
                    path = (opts.path and (opts.path .. "." .. key)) or key,
                    reject_unknown = reject_unknown
                }
            )
            merged[key] = child_result.value
            for _, e in ipairs(child_result.errors) do
                errors[#errors + 1] = e
            end
        end
    end

    -- Also preserve any user fields not in schema (unless reject_unknown is set)
    if not reject_unknown and schema_node.preserve_unknown ~= false then
        for key, uv in pairs(val) do
            if schema_node.children[key] == nil then
                merged[key] = deep_copy(uv)
            end
        end
    end

    return { value = merged, errors = errors }
end

return _M
