# VeryNginx v2 — Gotchas & Rules

> 记录项目开发过程中反复遇到的问题和修复方案，避免同一类 bug 重复出现。

## 目录

1. [Lua / OpenResty 坑](#1-lua--openresty-坑)
2. [路由调度](#2-路由调度)
3. [共享字典 (shared dict)](#3-共享字典-shared-dict)
4. [IP 声誉引擎](#4-ip-声誉引擎)
5. [GeoIP](#5-geoip)
6. [配置系统](#6-配置系统)
7. [插件与规则引擎](#7-插件与规则引擎)
8. [前端 Dashboard](#8-前端-dashboard)
9. [测试与 CI](#9-测试与-ci)
10. [安全](#10-安全)
11. [Firewall Helper (Go)](#11-firewall-helper-go)
12. [Kernel Blocking (Lua)](#12-kernel-blocking-lua)
13. [审计修复沉淀（2026-09-06）](#13-审计修复沉淀2026-09-06)

---

## 1. Lua / OpenResty 坑

### 1.1 `pcall` 内不要 `ngx.exit`

`ngx.exit` 在 Lua 层面通过 error 实现，被 `pcall` 捕获后请求不会终止，后续代码继续执行。

**错误**：
```lua
pcall(function()
    ngx.exit(403)  -- 被 pcall 吞掉，请求继续
end)
```

**正确**：通过 `ctx.set_action` 设置响应，由 `rule_engine.apply()` 在 `pcall` 外部处理。

### 1.2 FFI 加载失败要用 `pcall` 保护

`ffi.load("libmaxminddb")` 在库不存在时直接崩溃，必须 `pcall`。

**正确**：
```lua
local ok, result = pcall(maxminddb.new, maxminddb, path)
if not ok then
    return false, "failed: " .. tostring(result)
end
_db = result
```

### 1.3 `lua_package_path` 必须在 `http {}` 上下文

`lua_package_path` / `lua_package_cpath` / `lua_code_cache` **不能在 main 上下文**（server 外部）声明，必须放在 `http {}` 块内。

### 1.4 `ngx.worker.id() == 0` 保护

任何定时器中的持久化操作必须只在 worker 0 执行，防止 N 个 worker 并发写同一文件。

**正确**：
```lua
local function persist_timer()
    if ngx.worker.id() ~= 0 then return end
    -- ... persist
end
```

### 1.5 `io.popen().close()` 返回值不可靠

在 OpenResty/LuaJIT 下，`io.popen().close()` 的 exit code 不可靠，不要用它判断命令执行结果。

**正确**：读取命令 stdout 判断，或使用 `os.execute` + 临时文件。

### 1.6 require 路径解析规则

Lua 模块查找顺序：`lua_package_path` 中列出的路径依次查找。调试时可以用 `package.searchpath("module.name")` 确认文件位置。

### 1.7 FFI `open` 必须用 3 参数形式

LuaJIT FFI 对重载 C 函数按参数个数解析；`open` 同时 cdef `int open(path, flags)` 与 `int open(path, flags, mode)` 时，用 2 参数 `ffi.C.open(dir, 0)` 调用会抛 `wrong number of arguments for function call`。**一律用 3 参数** `ffi.C.open(dir, 0, 0)`（mode 在 flags 不含 O_CREAT 时被忽略），且不要把 `open` 声明成 2 参数重载。

> **血泪**：`core/config.lua` 的 `atomic_write_json`/`fsync_dir` 曾用 2 参数形式，导致 save() 在 rename 成功后、fsync_dir 处抛错——config.json 已落盘但 save() 以异常终止，既返回 500 "internal error"，又**没走到 `release_save_lock`** 把 `config_save_lock` 释放，进而后续所有 `POST /config` 都报 "config save is already running"（级联失败）。修法是统一 3 参数 + 把 save() 整体 `xpcall` 包一层 finally-release。

---

## 2. 路由调度

### 2.1 两阶段匹配（精确优先于参数化）

**经验教训**：单循环路由中，每个路由条目先检查精确匹配再退化到 `:id` 参数化匹配，但 `GET /waf/rules/pending` 会被 `GET /waf/rules/:id` 截获——因为循环遍历到 `:id` 条目时就匹配了，后面的精确路由条目永远不会被执行。

**正确**：使用两阶段匹配。

```lua
-- Pass 1: exact path match（顺序无关）
for _, route in ipairs(routes) do
    if method == route.method and path == route.path then
        return run_route(route)
    end
end

-- Pass 2: parameterized (:id) match
for _, route in ipairs(routes) do
    if method == route.method and route.path:find(":id") then
        -- ... match and run
    end
end
```

### 2.5 速率限制 key 必须用路由模式（`route.path`），而非实际 URI

API 中间件限速 bucket 若用实际请求路径（如 `/waf/rules/123`）构造 key，攻击者可通过改 `:id` 变出无限 bucket 绕过限速。必须用 `route.path`（路由模式 `/waf/rules/:id`）。

**正确**：
```lua
local rl_key = "api:" .. method .. ":" .. route.path .. ":" .. tostring(user)
```
> 认证分支（api/init.lua:87 附近）与非认证分支（按 IP）都如此。`route.path` 由 `_M.register` 存的是模式字符串。

### 2.2 `waf_rule_id` 通过 `ngx.ctx` 传递

参数化路由捕获的值放入 `ngx.ctx.waf_rule_id`，handler 通过它读取。不同 controller 不要共用该值。

### 2.3 Controller 注册契约

每个 controller 暴露 `_M.register(api)`，`api` 是 `api/init.lua` 的 `_M`。Controller 之间不互相依赖。新增 controller 时还必须在 `api/init.lua` 的 `CONTROLLERS` 表中注册。

### 2.4 API 中间件流水线

`run_route()` 按顺序处理所有跨切关注点：

1. **Auth** — `api.auth.middleware(ctx)`，未认证返回 401
2. **Rate limiting** — 认证路由 60 req/60s（按用户），未认证路由 20 req/60s（按 IP）；`/config` POST 额外限制 30 req/60s
3. **Idempotency-Key** — mutating 请求可携带 `Idempotency-Key` header，重复 key 返回 409（1 小时 TTL，基于 `vn_session`）
4. **Security headers** — 自动注入 `X-Content-Type-Options`/`X-Frame-Options`/`X-XSS-Protection`/`Content-Security-Policy`
5. **Response size limit** — 超过 10MB 截断为 413
6. **Audit log** — mutating 请求写入 `core.audit`

> **IP 输入验证统一用 `helpers.is_valid_ip()`**：API 层凡接收用户 IP（reputation score/clear、kernel_blocking promote/clear、frequency 规则 IP matcher）一律先过 `api/helpers.lua` 的统一校验（严格 IPv4 四段 0-255 + IPv6 单 `::`/8 组/4 位十六进制；`::ffff:a.b.c.d` 映射形式按内嵌 v4 校验，前端 `isValidIpLiteral` 同步），不合法返回 400。不要用松散正则（如 `^[%d%.]+$` 会把 `999.1.1.1` 放进索引）。
>
> **IP matcher 不支持 CIDR，校验须拒绝 `/`**：`matcher/ip.lua` 经 `compare.match` 仅做纯字符串相等 (`=`) 或正则 (`≈`)，无 CIDR 语义。`validate_rule_ip_matchers`（frequency.lua）若接受 `10.0.0.0/8` 这类 CIDR，规则会通过校验并持久化，但请求 IP 永远不会等于该字符串 → 限流/WAF 规则静默不触发。故 IP matcher 值含 `/` 时应直接拒绝（而非去前缀后校验通过）。WAF 规则共用此 matcher 路径（filter/init.lua），同为静默失效风险点。

---

## 3. 共享字典 (shared dict)

### 3.1 `get_keys(0)` 有 1024 条软限制

`ngx.shared.DICT:get_keys(0)` 最多返回 1024 个 key，且在大字典下性能差。

**正确**：维护一个独立的索引 key（如 `ip_rep:flagged_index`），只存储需要的 key。

```lua
-- 不要
local keys = shared:get_keys(0)

-- 要
local index_raw = shared:get("ip_rep:flagged_index")
local index = json.decode(index_raw)
for _, ip in ipairs(index) do
    -- ...
end
```

> **metrics dict 也要用索引**：`metrics.lua` 的 Prometheus 指标（尤其 per-rule gauge，每规则 3 个 key）超过 ~1024 个 key 时，`get_keys(1000)` 会丢尾。`metrics` 维护 `__metrics_index`（换行分隔的 key 列表），写路径在稀有「新 key」时才拿 `vn_locks` 的 `metrics:index_lock`（预算 500×2ms，与 kb 对齐；超时记 `ngx.WARN`，否则该指标在索引-only 导出下永久丢失）。`export_prometheus()` **只**以索引为准（不再 `get_keys` 并集兜底——get_keys 大字典性能差且有 1024 上限），并按 `{metrics, metrics_labeled}` 两个字典并集导出。注意 `parse_key`/导出重建 labels 用 `pairs()`，输出标签顺序不确定，测试勿按「第一个标签」断言。
>
> **高基数 per-instance 指标隔离到 `metrics_labeled`**：per-rule（`waf_rule_*`，每规则 3 个 key）与 per-IP（`ip_reputation_score`）属于 churn 频繁、无界增长的标签序列，统一字典会把它们继续挤占 core 计数器。`metrics.lua` 据指标名前缀路由：`^waf_rule_` 或 `==ip_reputation_score` 写入独立 `metrics_labeled`（16m）；其余留在 `metrics`（10m）。两个字典各自维护 `__metrics_index`，导出并集（`emit_dict` 按字典遍历）。`observability._collect_worker_stats` 的 dict 清单与 `in_http_block.conf` 已含 `metrics_labeled`。

### 3.2 用 `incr` 做原子计数器

不要 `get` → `decode` → 修改 → `encode` → `set`，这是非原子的。

**正确**：
```lua
-- 原子递增，不存在则从 0 开始，TTL 覆盖
shared:incr("counter:" .. key, 1, 0, ttl)
```

### 3.3 shared dict 名称硬编码

当前 shared dict 名称：`vn_config`、`vn_locks`、`vn_rate_limit`、`vn_session`、`ip_reputation`、`frequency_limit`、`healthcheck`、`statistics`、`metrics`、`metrics_labeled`、`dns_cache`。新增时要在 `nginx_conf/in_http_block.conf` 的 `lua_shared_dict` 中声明。

### 3.4 高基数指标（metrics_labeled）必须带 TTL + 暴露丢弃计数

`metrics_labeled`（16m）承载无界增长的 per-rule gauge 与 per-IP `ip_reputation_score`。曾有两个静默失效：

- `incr`/`set` 返回 `nil, "no memory"` 被直接丢弃——dict 填满后新标签指标永久丢失，仅重启可愈。现 `core/metrics.lua` 的 `incr`/`observe`/`gauge` 捕获返回值，失败时 `record_drop(name, err)`：把 `vn_metrics_dropped_total`（落在低基数 `metrics` dict）加 1 并以 WARN（30s 限频）记录。该 counter 经 `/metrics` 暴露。
- 标签指标原先 TTL=0（永不过期）。改为 `LABELED_TTL=3600`：不活跃系列自动回收，dict 不再被永久挤满；活跃系列由 observability 采集器在窗口内重写/刷新 TTL 而续命。索引 `_M.index_add` 的 `s:set` 失败也单独告警（避免索引条目静默丢失导致指标不可见）。

> 若观察到 `vn_metrics_dropped_total` 持续上涨，说明 `metrics_labeled` 16m 容量不足或标签基数失控，应扩 dict 或收紧标签维度，而非靠重启缓解。
>
> **其他模块的 dict 写失败走 `core/dict_guard.lua`**（2026-09-06 起）：audit/alerting/ip_reputation/config/geoip/waf_recommender/statistics/geoip_updater 的 set/incr 全部经 `dict_guard.set/incr`（失败 30s 限频 WARN）或自行检查返回值（session.revoke 返回 `false, err`）。
> 曾有 ~25 处调用丢弃返回值：dict 满时审计、告警状态、声誉索引、统计全部静默丢数据。
> 另注意 audit.lua 的环形索引曾写 `(shared:incr(...) - 1)`——incr 失败返回 nil 时这是**算术崩溃**（fail-open 到 500），不是丢数据；凡 incr 参与算术必须先判 nil。

---

## 4. IP 声誉引擎

### 4.1 challenge 通过后 `clear_score` + `record_challenge_pass`

- `clear_score(ip)` — 清空所有信号槽
- `record_challenge_pass(ip)` — 递增连续通过计数，达到阈值后加入自动白名单

### 4.2 自动白名单

阈值与有效期定义在 `core/ip_reputation.lua` 的 `DEFAULTS.auto_whitelist`，`record_challenge_pass()` 读取 `config.ip_reputation.auto_whitelist`（不存在时回退 DEFAULTS）。

> **已修复（2026-12-23）**：`config.lua` 的 schema 现已声明 `ip_reputation.auto_whitelist`（`type=object` + `children`：`enabled`/`threshold`/`ttl`/`max_entries`，均带默认值与范围校验）。`normalize_defaults` 会补齐缺失子字段并验证类型，部分配置不再静默失效。`core/ip_reputation.lua` 的 `DEFAULTS.auto_whitelist` 仍是运行时回退（config 缺整段时）。

| 配置 | 默认 | 说明 |
|------|------|------|
| `threshold` | 3 | 连续通过 challenge 次数 |
| `ttl` | 3600s | 有效期 |
| `max_entries` | 1000 | 最大并发数 |

### 4.3 404 信号只针对 challenge 触发的 IP

不要给无 pending 状态的 IP 累加 404 信号，否则正常用户可能被误判。

### 4.4 信号配置

```lua
signals = {
    waf_challenge = 3,     -- WAF 触发 challenge
    waf_block = 5,         -- WAF 触发 block
    not_found = 1,         -- 404 请求（仅 pending 状态时累加）
    challenge_fail = 5,    -- 未通过 challenge
}
```

### 4.5 CC enforce 自动就绪

`readiness.compute()` 返回 `effective.cc.auto_ready`，当以下条件全部满足时为 `true`：
- 全局 `mode == "enforce"` + `cc.enabled == true` + `rule_ids` 非空
- Frequency migration 完成 + v2 counter namespace cutover
- Helper 健康 + topology = direct
- **但** `cc.enforce_ready` 仍为 `false`

Dashboard 检测到 `auto_ready` 后显示蓝色横幅 + 一键 "Enable CC enforce" 按钮，PATCH `cc.enforce_ready=true`。

### 4.6 Pending 索引热路径无锁快路径

`add_to_pending_index` 对**已存在**的 pending IP（其 per-IP key `ip_rep:pi:<ip>` 存活）直接 `set` 刷新 TTL 即返回，不再拿全局 `ip_rep:index_lock`（RMW + `ngx.sleep(0.001)` 自旋锁，高负载下是热点）。只有「全新 pending IP」才进锁做索引追加；去重由 `json_index_add_unlocked` 仍兜底。快路径安全的前提是不变量：live per-IP key ⇔ live 索引条目（删除/compact 都按 per-IP key 判活）。`remove_from_pending_index` 也一样：per-IP key 已不存在就直接返回，不拿锁（残留列表条目由 compact 清，扫描时读作 dead）。

---

## 5. GeoIP

### 5.1 数据库文件存在 ≠ GeoIP 可用

数据库文件 `.mmdb` 在磁盘上不等于能查询，`lua-resty-maxminddb` 模块必须加载成功。`is_available()` 检查 `_db ~= nil` 而不是文件是否存在。

### 5.2 启动后下载的数据库要自动重载

`lookup()` 和 `is_available()` 中检测到 `_db == nil` 时自动调用 `reload()`。

> **缺失数据库不要每个请求都 open+WARN（热路径塌陷）**：DB 缺失时 `lookup`/`is_available` 原会每次请求 `io.open` 大文件并打 WARN，请求量大时把数据面热路径打爆。`core/geoip.lua` 现用负缓存 `_db_failed_at` + `GEOIP_RETRY_INTERVAL=60`：一次 reload 失败后 60s 内不再尝试 open/日志；`reload()` 成功时清零、失败时置位；updater 下载完直接调 `reload()` 仍可立即生效。

### 5.3 数据源：P3TERX GeoLite2-City

使用官方 MaxMind GeoLite2-City 数据库（~66MB），通过 P3TERX 镜像下载。

### 5.4 GeoIP 自动更新

`core/geoip_updater.lua` 在 `init_worker` 启动定时器，按配置间隔检查并下载最新数据库。CDN 和官方源可切换。

> **cosocket DNS 需要显式 resolver 指令**：OpenResty 的 tcp/udp cosocket（lua-resty-http 下载、webhook 分发）只经 nginx `resolver` 解析域名，没有该指令时一律报 "no resolver defined"。install-lnmp.sh 会探测 `/etc/resolv.conf` 注入 `resolver <ns...> valid=300s ipv6=off;`（跳过 systemd-resolved 存根 127.0.0.53，空则回退 8.8.8.8/1.1.1.1）；已有 resolver 则不动。手写 conf 时漏掉它是 GeoIP 更新/webhook 全挂的头号原因。
>
> **cosocket TLS 校验只认 `lua_ssl_trusted_certificate`**：lua-nginx-module 的 sslhandshake(verify=true) 不读 OpenSSL 默认证书库（env SSL_CERT_FILE 对它无效），没有该指令时出站 https 一律 X509 err 20 "unable to get local issuer certificate"。install-lnmp.sh 注入 `lua_ssl_trusted_certificate <bundle>; lua_ssl_verify_depth 2;`。

---

### 5.5 IP 质量增强（core/ip_quality.lua）

面板 IP 查询的富化模块：ip-api.com 免费端点（45 req/min、仅 http、无 key），解析出 IP 类型（机房/代理/住宅/移动）、ISP/AS、rDNS、区域/时区。缓存键 `ipq:<ip>`（24h）+ 负缓存 `ipq:err:<ip>`（60s，防配额打爆）；保留/内网地址（v4 私网/CGNAT/回环 + v6 ULA/链路本地/::ffff: 映射）**本地判定不外发**；查询入口先过格式检查（缓存 key 注入防线），控制器侧再过 `helpers.is_valid_ip`（§2.4）。面板分两级渲染：本地 MaxMind 结果即时显示，quality 块异步填充、失败降级为灰字。`use_cdn`/镜像选择与本模块无关。

**可选富化源**（geoip 配置，面板密码框）：`abuseipdb_key` → 滥用置信分/举报数/Tor 标记（失败仅降级不失败，WARN 5 分钟限频）；`ipinfo_token` → ip-api 失败（限速/明文 HTTP 被禁）时的 **HTTPS 回退提供方**（免费档无类型标记，ip_type=unknown）。缓存条目带 keys 指纹——**增删 key 自动失效旧缓存**（否则配了 key 后 24h 内仍是无风险分的旧结果）。

---

## 6. 配置系统

### 6.1 Schema 默认值保证 `plugin` 永远是 table

`config.lua` 的 schema 指定了 `plugin = { type = "table", default = {} }`，所以 `config.plugin` 永远是 table，**任何 nil 检查都是死代码**。

### 6.2 Webhook URL 验证

两层防护：
1. `validate_config()` 在保存时拒绝非 `https` 或私有 IP 的 URL
2. `send_webhook()` 在发送前再次验证

### 6.3 Config 热加载

`config.load_from_file()` 在 `init_by_lua` 阶段调用，运行时通过 `config.save()` 写入磁盘并更新 `config_data`。

### 6.4 `config.report()` 返回 JSON 字符串

`report()` 返回 JSON 而非 table。需要 table 时先 `json.decode(config.report())`。

### 6.5 `MODULE_ROOT` 自动检测

`config.lua` 和 `init.lua` 通过 `debug.getinfo(1, "S").source:match("^@(.+)/core/")` 自动检测安装前缀，无需 `VN_PREFIX` 环境变量。模块路径基于此解析。

### 6.6 频率限制规则模板库

`core/frequency_templates.lua` 提供 8 个预置场景模板，用户可通过 Dashboard 一键应用：

| 模板 | 场景 | 默认参数 |
|------|------|---------|
| `login_bruteforce` | 登录爆破防护 | limit=5, window=60s, block, path=/login |
| `api_abuse` | API 滥用 | limit=60, window=60s, block, path=/api/ |
| `crawler` | 爬虫/扫描 | limit=30, window=60s, challenge |
| `global_cc` | 全局 CC 防护 | limit=300, window=60s, challenge |
| `sensitive_api` | 敏感接口 | limit=10, window=60s, block, path=/reset-password |
| `per_user` | 按用户限速 | key=user, limit=100, window=60s |
| `host_based` | 按域名限速 | key=host, limit=120, window=60s |
| `aggressive_block` | 严格拦截 | limit=3, window=60s, code=403 |

- 端点：`GET /frequency/templates`（列表）、`GET /frequency/templates/:id`（预览）、`POST /frequency/templates/:id`（应用）
- `apply(name, overrides?)` 返回 rule table，deep-copy 模板，去重避免重复插入
- Dashboard：模板画廊卡片 → 预览弹窗（可调参数） → Apply → 保存为正式规则

### 6.7 Shared Dict 使用率告警

`core/alerting.lua` 第 5 种告警类型 `shared_dict_high_usage`：

| 配置 | 默认 | 说明 |
|------|------|------|
| `shared_dict_alert_threshold` | 80 | 触发告警的使用率百分比（10-99） |
| 监控范围 | 全部 11 个 dict | vn_config/vn_locks/vn_rate_limit/vn_session/statistics/metrics/metrics_labeled/healthcheck/dns_cache/frequency_limit/ip_reputation |
| cooldown | 2x window | 避免重复告警 |

使用率指标 `shared_dict_usage_pct` 同时通过 Prometheus `/metrics` 暴露（来自 `observability.lua`）。

### 6.8 空 dict 段的 JSON 往返（dkjson 把空表编码为 `[]`）

dkjson 把空 Lua table 编码为 `[]`，除非该表挂了 `__jsontype = "object"` 元表。`config.lua` 的 `mark_dict_sections()` 在 **save 编码前 / load 解码后 / report() 输出前** 对字典型顶层段（`matcher`/`response`/`backend_upstream`/`rule`/`plugin`）的空表打标记：

- 没有它，**首次 GET /config** 就会把 `backend_upstream:{}` 变成 `[]`，POST 保存后永久固化——`config.backend_upstream[name]`、`config.matcher[ref]`（WAF 规则字符串引用校验）等全部静默失效，集成测试的 proxy_pass 用例即因此崩溃。
- 已被写成 `[]` 的旧 config.json 在下次 load 时自动痊愈（空表两种 JSON 形态解码后不可区分，统一按 dict 处理）。
- 新增字典型顶层段时必须同步加进 `DICT_SECTIONS`；list 型段（如 `rule.*` 组本身）不要加——空列表编码为 `[]` 是正确的。

### 6.8 新增 config section

```lua
waf_recommender = { type = "table", default = {
    enabled = true,
    min_hits = 10,           -- 最少命中次数才生成建议
    window_size = 3600,      -- 分析窗口（秒）
    min_patterns = 3,        -- 同 IP 最少不同 URI 模式怀疑为扫描
}}

auto_whitelist = { type = "table", default = {
    enabled = true,
    threshold = 3,           -- 连续通过 challenge 次数
    ttl = 3600,              -- 有效期（秒）
    max_entries = 1000,      -- 最大并发数
}}
```

> **已修复（2026-12-23）**：`config.lua` 的 schema 已声明 `ip_reputation.auto_whitelist`（`enabled`/`threshold`/`ttl`/`max_entries` 均有默认值与范围校验），部分配置会由 `normalize_defaults` 补齐并验证。`core/ip_reputation.lua` 的 `DEFAULTS.auto_whitelist` 仅作整段缺失时的运行时回退。

### 6.9 全量配置保存的乐观并发（X-Config-Hash / ETag）

面板编辑的是**整份配置**：`GET /config` → 改一个字段 → `POST /config`。两个标签页/两个操作者同时这样做时，后保存的一方会静默回滚前一方。现在用请求/响应头闭环：

- `GET /config` 设置 `X-Config-Hash: <config_hash>`（裸哈希）与 `ETag: "<config_hash>"` + `Cache-Control: no-store`，哈希来自 `core.config.current_hash()`（共享字典 `config_hash`，每次 save 更新）。
- 前端 `vn-common.js` 保存哈希（优先读 `X-Config-Hash`，回退 ETag），所有全量 `POST /config` 通过 **`X-Config-Hash`** 回传（`vn-dashboard.js` `loadConfig` 读取，`configSaveHeaders()` 生成）。
- **为什么是自定义头而不是标准 `If-Match`**：本平台的 nginx 1.30.7 内置的 not-modified 响应过滤器（`ngx_http_not_modified_header_filter`）会对 **200 响应**按 RFC 评估请求里的具体 `If-Match` 值与**响应 ETag** 是否匹配——不匹配（或响应没有 ETag）即回 **412**；4xx 响应与 `If-Match: *` 不受影响。致命点：`POST /config` 的成功响应是 200 且**不带 ETag**（只有 `GET /config` 设），于是**即使版本匹配、Lua 里保存成功，客户端也会收到 412**。已对照 nginx 1.30.7 源码 + 最小配置实测核实。`X-Config-Hash` 是 nginx 不评估的自定义头，原样到达控制器；服务端仍**回退接受** `If-Match`（`api.helpers.requested_config_version()`：先 `x-config-hash` 后 `if-match`），兼容不跑该过滤器形态的服务器/环境。
- lua-nginx-module 的 `ngx.req.get_headers()` 默认返回**小写**键名（本机 0.10.32rc8 实测），读请求头必须用小写 `x-config-hash` / `if-match`。
- `core.config.save(config, { expected_version = ... })` 在 save 锁内比对当前哈希，不匹配返回 `false, "config_changed"`；API 层映射为 **409**，前端提示「配置已被其他会话修改，请刷新后重试」。
- `expected_version` 是**可选**的：脚本和旧客户端不发版本头时保持 last-write-wins，不破坏兼容。
- 哈希必须走**响应头**，不要作为字段塞进 `GET /config` 的 JSON body——面板会把整份 JSON 再 POST 回来，未知字段会被 `normalize_defaults` 保留并写进 config.json。
- **版本是内容寻址的规范字节，不是表布局快照**：`save()` 以 **canonical JSON**（`core.config.canonical_json`：字符串键按字节序、数组按序、空 dict 段 `{}`、标量走 dkjson 保证数字/转义字节稳定）写盘，`config_hash = md5(写盘的确切字节)`；`load_from_file` 哈希读到的原始文件字节，两形式天然对齐——**未改动的文件 reload 后版本不变**，**no-op 保存（内容相同）写字节一致的文件、版本保持稳定**。旧 dkjson `pairs()` 序编码是布局相关的（同内容不同解析序 → 不同字节），每次保存都会翻哈希、漂移盘上键序。`GET /config` 与 `/config/export` 正文同为 canonical 字节，面板回环字节稳定。
- `cs.normalize_node` 的「节缺失」路径必须与「节存在」路径走同一个 per-child 合并（val==nil → `{}`），不得 fast-return 陈旧的节级 `default` 表（它滞后于后加的 child 定义，缺 `session_secret`/`crawler_verify`/`shadow` 等子字段）——否则 save 管线对自身输出不幂等，no-op 回环也会改动盘上内容与版本。
- `config_save_lock_ttl` 必须取自**当前生效配置**，不要读未校验的传入 config：`math.max` 遇到字符串/表会在 `validate_config` 之前抛错。
- 新增全量配置写路径时，必须同样带上 `X-Config-Hash`；`atomic_mutate` 自身在锁内读改写，不需要 expected_version。

回归见 `test/v2/phase0/config_optimistic_concurrency_spec.lua`（save 语义 + 控制器 409/回退/GET 头 + 内容寻址/字节稳定 describe）。

---

## 7. 插件与规则引擎

### 7.1 两阶段规则评估

```
阶段一: 执行所有 hard block 规则（SQLi/RCE/路径穿越等）
前置-2: 检查 JS Challenge cookie（如果有效 → 跳过 challenge 规则）
阶段二: 执行 challenge 类规则
```

**原则**：硬 block 规则**总是执行**，cookie 只跳过 challenge 类规则。

### 7.1b 规则缓存版本检查必须用「已提交」版本键

`plugin/filter/init.lua` 的 `get_cached_rules()` 轻量快路径读 `waf_rules_version`（`save_rules` 在 chunk 缓存 + meta **全部写完之后**才设置），而非 `waf_rules_save_version`（`save_rules` 一开头就 `incr`）。若读后者，save 过程中 worker 会拿旧 chunk 重载并缓存到「新版本」下 → 陈旧规则集被永久缓存直到下次 save。用已提交键保证：版本翻新 ⟹ 底层 chunks/meta 一定已一致。

### 7.2 Challenge 作为 terminal action

- `RESULT` 表中包含 `CHALLENGE`
- `TERMINAL_ACTIONS` 包含 `challenge = true`
- 通过 `rule_engine.apply()` 执行，在 `pcall` 外部
- `browser_verify` 同样遵守此契约（2026-09-06 修复）：插件命中且校验失败时**只设**
  `ctx.set_action(ctx, "challenge", { cookie_verify = ... })` 并 return，
  由 `apply` 的 CHALLENGE 分支在 pcall 外调用 `verifier.challenge(ctx)` + `ngx.exit(200)`。
  此前插件直接 `challenge()`（仅 ngx.say）就 return，无 terminal action → 插件链继续，
  proxy_pass 会带着已缓冲的挑战 HTML 转发上游。CHALLENGE 分支现在支持 
  `data.cookie_verify`（优先）、`data.javascript_verify`、默认 js verifier 三层。

### 7.3 JS Challenge Cookie

- **不能**用 `Set-Cookie` header 设置（否则直接设置 cookie 就绕过了 JS 执行验证）
- 通过 JavaScript 执行后由浏览器设置
- Cookie `Max-Age = 600`（与 `pending_ttl` 一致）
- `sign()` 绑定滚动时间槽 `floor(ngx.time()/600)`（IP+UA+mark+seed+slot）：
  纯浏览器端 `Max-Age` 可被原始 header 重放绕过，故服务端校验只认当前槽与前一槽，
  解出后的 cookie 约 600–1200s 后被服务端过期，杜绝长期复用（旧设计「不含 time_slot」
  属弱点，已修复）。`cookie_verify.challenge` 同样改为下发 JS 挑战页（客户端设 cookie），
  不再服务端 `Set-Cookie` + 302——`type:"cookie"` 挑战此前零强度（跟随重定向的脚本 bot 免 JS 通过）。

### 7.4 插件优先级

| 插件 | 优先级 | 说明 |
|------|--------|------|
| filter | 100 | WAF 规则引擎 |
| frequency_limit | 200 | 频率限制 |
| browser_verify | 300 | JS Challenge |
| router | 400 | 管理路径路由 |
| proxy_pass | 500 | 反向代理 |
| static_file | 600 | 静态文件 |
| summary | 900 | 请求统计 |

### 7.5 WAF 规则推荐引擎

`core/waf_recommender.lua` 分析被阻断的流量（来自 `waf_recent_hits:data:` 环形缓冲区），自动识别攻击模式并生成规则建议。

- 分析触发：`POST /waf/recommendations/analyze`（手动）
- URI 归一化：UUID/十六进制/数字 → 占位符，合并同类模式
- 分类：path_traversal / rce / sqli / scanner（基于关键词匹配）
- 存储：建议写入 `vn_config` shared dict（7 天 TTL），通过 INDEX_KEY 索引
- 应用：`apply(id)` 调用 `waf-rule-manager` 创建正式规则并 reload
- Index 更新使用 `shared:add()` spin-lock 保证原子性（TOCTOU-safe），`add()` 内置去重

---

### 7.6 TLS 指纹（tls_fingerprint 采集 + fingerprint_db 持久化）

- **两条死路径（v17 前的结构性缺陷，已修）**：① `ja3.lua` 读 `$ssl_client_j3_hash`，而 LNMP 的 vanilla nginx（`--with-openssl`，无额外模块）根本没有该变量 → 恒 nil；② `plugin/filter/init.lua` 读 `ctx.request.ja3_fingerprint`，但**全仓无人写入**（唯一写入点在命中明细构建里，晚于执法）→ `fingerprint_db.match()` 从未执行。整条执法链（block/challenge/跨 IP 告警）出厂即死
- **采集时机**：`core/tls_fingerprint.hello_phase()` 挂在 `ssl_client_hello_by_lua_block`，来源唯一（`nginx_conf/tls-fingerprint.conf`），指令不可叠加（重复会 `nginx -t` 失败）。握手期是唯一能看见原始 ClientHello 的阶段
- **⚠️ 注入范围：必须覆盖该端口的【每个】SSL server 块（2026-10-14 线上事故）**：lua-nginx-module 把 client-hello 回调按 listen socket 安装——只要同端口上任一 server 定义了该指令，**未定义的其他 server 会在握手阶段被中止**，日志为 `no ssl_client_hello_by_lua* defined in server X`（alert 级），用户侧表现为 Cloudflare **525**，且**不只影响一个域**。早期实现按"WAF 托管（on_access.lua）"筛选注入，一次上线导致同端口的多个非托管 vhost 全部握手失败（回源 525，涉及域名不在此记录）。现在判据是「有 `ssl_certificate` 即注入」，非 WAF server 上该钩子只算指纹、无人读取，无副作用
- **⚠️ 排查陷阱**：本机真实错误日志是 `/data/wwwlogs/error_nginx.log`（`crit` 级别），**不是** `/usr/local/nginx/logs/error.log`；排查线上故障必须先确认真实 error_log 路径，否则会得出"日志里什么都没有"的错误结论
- **失败必须降级**：lua 侧全程 pcall + nil 返回。缺 clienthello getter、缺 vendored 模块、OpenSSL 怪癖 → 无 JA4，退回 JA3 或协商套件串，**绝不影响握手**。**这条约束包含 `require` 本身**——未受保护的 `require` 在 SSL client-hello 回调里抛错时，nginx 记 `callback failed` 并中止握手（525），站点直接不可用；实测：lua_package_path 未覆盖 VeryNginx 树时会掐死每一次握手。nginx 片段因此写成 `local ok, mod = pcall(require, ...); if ok and mod then pcall(mod.hello_phase) end`
- **命名空间**：指纹一律 `kind:value`。JA4（主）/ JA3（旧库）/ `tls:`（协商套件，**显式不可匹配**——它是连接协商结果不是客户端标识，匹配它等于把所有协商到同一套件的正常访客一起封了）。`fingerprint_db.match()` 先按 kind 分空间，再 exact/family
- **section A 位宽**：JA4 = 10、JA4H = 12，family 切片依赖它；改 `resty/ja4*.lua` 的 A 段写法必须同步 `fingerprint_db.family_of()`
- **infer_kind 位数陷阱**（已犯过一次）：JA4 A 段 10 字符、JA4H 12 字符，按 12/16 写正则会让无 `kind` 字段的 JA4 条目被判成 ja3、静默永不命中
- **golden 向量门禁**：`test/v2/ja4_golden.lua`（luajit 跑，busted 的 Lua 5.3 无 FFI）。JA4 对齐 FoxIO 规范 JA4_r 例；JA4H 的 cdef 了 nginx 进程内符号，仓外加载必然失败→ 门禁显式 SKIP（不是静默过），由 nginx 侧验证
- **vendor 加固**：`resty/ja4/utils.lua` 上游用 `ffi.C.EVP_sha256`，静态链接 OpenSSL 的 nginx 不导出该符号 → 加载期崩。已改为 ffi.C → libcrypto.so.* 回退（SHA-256 输出版本无关，混用安全），见 `resty/README.md`
- **存储形态**：条目以 JSON 字符串存入 `config.fingerprints.entries`（schema 保持 `items="string"` 不动）；`decode_entry` 同时兼容手编 config.json 的原生 table，坏数据跳过
- **写入路径**：add/remove 一律走 `config.atomic_mutate`；失败返回 `false,err`，controller 上报 500——绝不允许"内存改了、持久化丢了"的静默半成功
- **跨 worker 收敛**：`ensure_loaded` 比较 `config.local_hash`（纯 Lua 比较，零共享字典读）；另一 worker 保存后 on_rewrite→check_update 刷新本 worker config，哈希错位即自动 reload
- **播种陷阱**：config.entries 为空时 reload 走内置 DEFAULT 分支——首次自定义添加必须把当前工作集（=默认库）连同新条目一起落盘，否则 reload 切到 config 分支后默认指纹集体蒸发
- **remove 语义**：按解码后 hash 过滤；不可解析条目原样保留不销毁；删除不存在项 `removed=false`（前端据此提示"不存在"而非假成功）；清空后回落默认库
- **enable/enabled 键**：list() 返回 `enabled`，add() 规范键是 `enable`（兼容读 enabled）——两端键名错一位，"停用指纹"就永远是 no-op
- **存储键冻结**：命中明细仍写 `ja3_fingerprint`（值带 kind 前缀），新字段 `tls_fingerprint*` 并存——改名会让历史记录与告警统计全部孤儿化
- **JA4H 默认关闭**：`fingerprints.ja4.http_enable=false`。JA4 本体 BSD-3 可自由用；JA4H 属 JA4+（FoxIO License 1.1，patent-pending），随对外分发的产品出货需先过许可
- **导入纪律**：`tools/import_ja4db.py` 从官方 mapping CSV 生成候选条目，**默认 action=log**，且"良性/威胁共享同一 hash"整条跳过——官方库是识别库不是黑名单，批量 block 会误伤 curl/Python/Go

## 8. 前端 Dashboard

### 8.1 Vue 3 SPA (CDN, 无构建，物理分文件)

- `dashboard/index.html` — HTML 模板（含 `#app` in-DOM 模板）
- `dashboard/style.css` — 样式（通过 `/verynginx/static/style.css` 加载）
- `dashboard/theme-init.js` — `<head>` 首屏主题引导（FOUC 修复，见下）
- `dashboard/app.js` — 入口，组装各域模块并 mount Vue
- `dashboard/vn-common.js` — 核心基础设施（store、api、认证、基础状态、shared 注册表）
- `dashboard/vn-dashboard.js` — 概览/状态/统计/连接趋势/登录登出/格式化 helpers
- `dashboard/vn-config.js` — 配置规则/匹配器/导入导出/字典用量/版本/Top Paths
- `dashboard/vn-waf.js` — WAF 规则/统计/历史/时间线/命中详情/推荐/测试
- `dashboard/vn-frequency.js` — 频率限制/模板库/规则 CRUD
- `dashboard/vn-reputation.js` — IP 声誉/白名单
- `dashboard/vn-iploc.js` — GeoIP 查询/配置/自动更新（原 vn-geoip.js：uBlock 等过滤列表默认拦截 URL 含 "geoip" 的脚本，改名规避 ERR_BLOCKED_BY_CLIENT；模块注册键仍为 vngeoip）
- `dashboard/vn-advanced.js` — 指纹/插件/审计
- `dashboard/vn-kb.js` — 内核封禁（entries/candidates/timeline/bucket/diff/promote/reconcile/趋势）
- Vue 3 仅加载本地 vendored 副本 `/verynginx/static/vue.global.prod.js`（带 SRI `sha384-...` + `crossorigin`），**无 CDN 兜底**——页面 CSP `script-src 'self'` 会拦截外部脚本，且 CDN 兜底属冗余供应链攻击面（曾有 `document.write(unpkg)` 兜底，已移除）
- 无构建步骤，纯 `<script src>` / `<link>` 顺序加载
- 模板为 **in-DOM 模板**（Vue 挂载 `#app` 时读 DOM 内容）

**主题 FOUC 修复必须是 CSP 安全的 head 脚本**：`style.css` 用 `[data-theme="dark"]` 选色，首帧前必须在 `<head>` 把 `localStorage.vn_theme` 写回 `<html data-theme>`，否则深色用户每次刷新先闪浅色（且 vn-common 工厂期读到的 `data-theme` 为缺省 → 深色偏好直接丢失）。实现为**外部** `theme-init.js`（渲染阻塞，先于 stylesheet `<link>`），**不是内联脚本**——页面 CSP `script-src 'self'`（无 `'unsafe-inline'`）会静默拦截内联脚本。若未来给根路径 `/` 也加 CSP，内联写法会悄然失效，外部脚本不受影响。

### 8.2 模块架构与 ctx()/view() 注册机制

各模块导出 `createXxxModule(shared)` 工厂函数，接收共享注册表 `shared`。工厂内**解构**所需依赖：

```javascript
window.VN.modules['vnwaf'] = function createvnwafModule(shared) {
    const { ctx, view, api, store, page, showToast, showConfirm } = shared;
    // ...
};
```

模块产出**两种**注册动作（由 `app.js` 注入 `shared.ctx` / `shared.view` 函数）：

| 动作 | 作用域 | 用途 |
|------|--------|------|
| `view('name', value)` | **shared 注册表 + Vue render scope** | 模板实际引用的绑定（423 个） |
| `ctx('name', value)` | 仅 shared 注册表 | 跨模块内部共享，不进 render scope（如 `loadWafData`、`kbBucketHistory`） |

**为什么分两种**：曾经 302 个导出全堆进 `setup()` 返回的 render scope，模板只需 275 个，其余 27 个纯内部值造成全局命名污染与未来碰撞隐患（302/275/27 为当时切分时的数量；现规模已增长到 423 个 view 绑定、跨 9 个模块）。现在 view 集合与模板绑定**严格相等**，由 `test/v2/dashboard_bindings.js`（静态提取模板绑定，零依赖）驱动两个 CI gate 校验：
- `check_bindings.js`：模板引用了但未 `view()` → 报错；`view()` 了但模板未引用 → 报错（死导出）。
- `dashboard_init_check.js`：真实执行 app.js 接线，断言 `setup()` 返回集合 == 模板绑定集合、工厂初始化不抛错、watch 源不为 undefined、无重复 `view()/ctx()`。

**重复 view() 检测**：`view()` 对同名重复注册会记录到 `window.VN._dups` 并 `console.error`，由 gate 断言为空。这样未来两个模块若意外导出同名模板绑定，会在初始化时立刻暴露而非静默覆盖。

**跨模块调用期引用必须走 `shared.X`（late-bound）**：依赖的工厂可能尚未运行（如 `vn-kb` 里调用 `vn-waf` 的 `loadWafData`），**不能**把 `loadWafData` 解构为本地 const（那是初始化时的值，之后工厂覆盖不生效）。统一用 `if (shared.loadWafData) await shared.loadWafData();`。

主入口 `app.js` 顺序初始化（`shared` 含 `ctx`/`view` 函数）：

```javascript
window.VN.modules['vncommon'](shared)      // 提供 api/store/isValidIpLiteral/refreshCsrf 等核心
window.VN.modules['vndashboard'](shared)
window.VN.modules['vnconfig'](shared)
window.VN.modules['vnwaf'](shared)
window.VN.modules['vnfrequency'](shared)
window.VN.modules['vngeoip'](shared)
window.VN.modules['vnreputation'](shared)
window.VN.modules['vnadvanced'](shared)
window.VN.modules['vnkb'](shared)
```

最终 `setup()` 返回 `Object.fromEntries(viewExports)` 供模板使用（仅 view 集合，共 349 个绑定）。

### 8.3 mount API

Dashboard 挂载方式：
```javascript
const app = Vue.createApp({
    setup() { /* ... */ }
}).mount('#app');
```

### 8.3b 轮询生命周期（中央注册表）

**禁止**在模块里 ad-hoc 地 `watch(page)` 里手写 `setInterval/clearInterval`——历史泄漏（status/overview/health 轮询切页残留）就是这么来的。所有自动刷新轮询必须注册进 vn-common 的中央注册表：

```javascript
registerPoll('health', {
    active: () => page.value === 'config' && cfgTab.value === 'upstreams',
    interval: 10000,
    load: loadHealth,
    pages: ['config'],   // 声明式：该 poller 覆盖的页面名，供 refreshBadge 判断
});
```

- 每个 poller 声明 `active()` 谓词；`syncPolls()` 遍历注册表，按谓词 reconcile 每个 poller 的启动/停止（幂等：应跑而未跑则 load 一次 + 起 interval；不应跑而跑着则 clear）。`syncPolls()` 顶部有 `!store.loggedIn` 守卫：未登录时直接 `stopAllPolls()` 返回，杜绝"未来导航改动导致登出态起轮询"。
- 单一 `watch([page, dashTab, cfgTab], syncPolls)` 接管全部切换；登出走 `stopAllPolls()`；登录/首挂载走 `syncPolls()`（此时谓词已由当前 ref 状态决定）。
- 新增轮询 = 加一行 `registerPoll`，无需再碰任何 watch；再也不会出现"新页面忘了清旧 timer"的分支遗漏。
- `registerPoll` 对重名注册会 `console.error` + 记入 `window.VN._dups` 拒绝（由 dashboard_init_check 的 `_dups` 断言覆盖）。
- **声明式 `pages` 字段**：每个 poller 在 spec 中声明 `pages: ['dashboard']` 或 `pages: ['config']`。`syncPolls()` 结束后自动调用 `refreshPollActivePages()`，读取所有活跃 poller 的 `pages` 汇总，徽章仅在声明过的页面显示。登录成功路径也走同一机制，避免首屏闪烁。

### 8.3c 共享基础设施（重构沉淀，全部 ctx/单一实现）

| 设施 | 注册 | 用法 |
|------|------|------|
| `createStaleGuard()` | ctx | 快速切页时旧响应不得覆盖新状态：`const tok=g.mark(); …; if(!g.isCurrent(tok)) return;`。带 loading 标志的 loader 其 `finally` 也须受 isCurrent 保护（否则迟到旧响应提前熄灭新请求的 spinner） |
| `createTableTools(ref)` | ctx | 客户端排序/过滤，每表一个 view 绑定 `t`：`v-model="t.state.filter"`、`v-for="r in t.rows"`、`th @click="t.sortBy('col')"`；仅作用于已加载行。**必须返回 `reactive({...})` 而非普通对象**：模板 ref 解包是浅层的，普通对象里的 computed 不解包 → `v-for="r in t.rows"` 遍历 ref 实例自身，读 `r.id` 即抛错、整棵渲染子树白屏（曾致 WAF 面板整页白屏的回归）。脚本侧相应**直读 `.rows`**（无 `.value`）；行计算内置非对象条目过滤。**键盘 a11y**：所有 sortable `<th>` 自动获得 `tabindex="0"`、`:focus-visible` 焦点环；ArrowLeft/Right 在列间移动焦点，Enter/Space 委托 `@click` handler 排序（tools 来自模板闭包，零映射歧义），无需模块写任何 keydown 逻辑。 |
| `bindModal(modal,{label,onClose,trackInput})` | ctx | Esc 关栈顶 + 打开聚焦首字段 + 关闭还原焦点 + Tab 圈闭；自动跟踪弹窗内 input/change 作脏标记；confirm 类传 `trackInput:false` |
| `showConfirm` | ctx | **队列化**（FIFO），重入不再覆盖未决 resolve；关闭统一走 `closeConfirm` |
| `showToast(msg,type,opts)` | ctx | 分级队列（上限5）：success 2.5s/info 3s/warn 6s/error 常驻手动关；`opts={actionLabel,onAction,duration}` 支持"撤销"按钮；连续重复去重；登出清空 |
| 未保存守卫 | ctx×3 | `registerDirtyGuard(label,isDirty,discard)`（非模态编辑器如 KB 表单/JSON 文本域）+ bindModal 自动跟踪的模态脏标记 → `collectUnsaved()/discardUnsaved()`；navigateTo 与 applyHash(page段变化) 双拦截 + beforeunload 兜底 |
| hash 路由（app.js） | — | `#/page/tab/subtab`；**page 切换 push、tab 切换 replaceState**（防历史栈膨胀）；写回回声经 refs 等值 no-op 防循环；Node gate 无 location 整段跳过 |
| `copyText(text)` | view+ctx | Clipboard API + execCommand 兜底 |
| `runLogoutHooks()` | ctx | doLogout/会话过期(store.loggedIn watcher) 统一触发各模块清理钩子 |
| `registerPoll(name, {active, interval, load, pages})` | ctx | 中央轮询注册表；`pages` 声明式页面列表，驱动徽章显示与登录首屏同步。 |
| `refreshPollActivePages()` | ctx | 按活跃 poller 的 `pages` 重算徽章可见页集合；在 `syncPolls()` 末尾自动调用，保证 timer 状态稳定后执行。 |
| `lastRefreshLabel` + `pollActivePages` | view+ctx | 顶栏刷新徽章。`lastRefreshLabel` 计算"刚刚更新 / 最后更新 N 秒前"；`pollActivePages` 仅在声明了 poller 的页面（dashboard / config）为真，其他页面（waf/kb/advanced 等）不渲染徽章，避免假状态。登录路径在 `syncPolls()` 后显式触发 `refreshPollActivePages()`，解决首屏 page 不变导致 watch 不火的问题。 |
| 命令面板 (Ctrl+K) | view+ctx | `cmdPaletteOpen`、`cmdQuery`、`cmdFiltered`、`cmdIdx`、`cmdSelect`、`CMD_ACTIONS`、`KB_SHORTCUTS`、`openCmdPalette`、`closeCmdPalette`。`CMD_ACTIONS` 定义所有可搜索动作（含快捷键），支持 ↑↓/Enter 选择、Esc 关闭。 |
| 快捷键帮助 (?) | view+ctx | `kbShortcutsOpen`、`KB_SHORTCUTS`（含 `←→` 表头导航、`Enter/Space` 排序）。模板渲染 `cmd-keys` 表格。 |

### 8.3d 健康摘要双层模式（应用层 WAF + 内核封禁）

`healthSummary` computed 读取两个独立模式字段：

- **应用层 WAF**：**没有全局 mode 字段**。`cfg.value.mode` 在 config 中不存在，`vn-dashboard.js` 的 `wafMode = cfg.value.mode || 'enforce'` 因此永远显示"拦截已生效"；实际是否拦截取决于每条规则的 `action`（`block`/`log`/`challenge`/`accept`）。要判断应用层是否"真在拦"，应看 `GET /waf/rules` 中 `action=block` 的规则数，而不是这个 mode。
- **内核封禁**：`kb.effective.global_mode`（`'disabled'` | `'observe'` | `'enforce'`） → `kernelNote`

两层分离显示，避免交叉误导：
- 内核 disabled + 应用层 enforce 时，旧代码曾说"拦截规则已生效"（实际内核未拦截）
- 内核 observe + 应用层 enforce 时，旧代码曾说"观察模式"（实际应用层在拦截）
- `kbState === 'unknown'`（API 未回）时只显示 WAF 模式，避免首屏闪现错误内核文案

### 8.3e WAF 趋势对比（当前小时 vs 上一小时）

`overview.waf_hits` 与 `wafTrend`（prev/curr/pct/dir）在同一周期内采集：
- `wafTrendSpark` SVG（viewBox 0 0 100 100，y=0 为顶）绘制 8 根柱，每柱 15 分钟
- 公式 `5 + (1 - v/max) * 90` 保留 5% 上下 margin，填充锚点 y=95
- 趋势文案显示"上一小时 X 次 → 本小时 Y 次"，dir 为 up/down/flat 决定颜色

### 8.3f 审计日志客户端分页

后端审计环形缓冲区上限 1000 条（`core/audit.lua RING_SIZE`）。前端：
- `AUDIT_LIMIT=1000` 统一常量（`vn-common.js`），与后端对齐
- `AUDIT_PAGE_SIZE=50`，`auditPage` 1-based ref
- `auditPagedRows` computed：在已排序/过滤的 `auditTbl.rows` 上切片
- 翻页按钮仅在 `auditTotalPages > 1` 显示
- 服务端筛选（用户/操作/时间）→ `loadAudit()` → 自动 `auditPage=1`
- 客户端筛选框（`auditTbl.state.filter`）→ watch 重置 `auditPage=1`
- 表格行数固定 50，避免 1000 行全渲染导致的布局抖动

### 8.3g 表格键盘可达性

所有 23 处 `<th class="sortable">`：
- `tabindex="0"` + `data-sort-col="colName"` → 可 Tab 聚焦
- `:focus-visible` 焦点环（CSS 与 hover 同色）
- `ArrowLeft/Right` 在列间循环移动焦点（DOM 顺序）
- `Enter/Space` → `th.click()` 委托模板 `@click="tbl.sortBy(col)"`，tools 来自 Vue 闭包，零映射歧义
- 逻辑集中在 `vn-common.js` 全局 delegated handler，模块零代码

> **教训**：`onLogout(cb)` 是订阅函数——曾误用 `shared.onLogout()` 无参调用当触发器（恒 no-op）。触发必须走 `runLogoutHooks()`。
> **教训**：Vue watch 异步 flush，同步置位/复位的 suppress 标志永远不被观察到（confirmSuppressWatch 死标志案例）；循环防护靠「写回后重入等值 no-op」结构保证。

### 8.4 路由与 WAF Tab

WAF 面板的子页签切换通过 `wafTab` ref 控制。新增 tab 时：
1. 添加 tab 链接 `<a @click="wafTab='xxx'">`
2. 添加 `div v-if="wafTab==='xxx'"` 内容
3. 在 `loadWafData()` 中加入 `if (wafTab.value === 'xxx') await loadXxx()`

---

## 9. 测试与 CI

### 9.1 GitHub Actions

```
lint ──────┐
unit-tests ─┤
helper-tests ─┤→ integration-tests → performance-baseline
helper-e2e（并行，特权容器跑真实 nftables）
```

- `unit-tests` 现含：busted spec（带 helper）→ busted phase0（不带 helper）→ install 三项测试 → factory battery → `node test/v2/matcher_builder_test.js` → `luajit test/v2/ja4_golden.lua`（需 luajit，FFI 门禁）。
- `helper-tests`：`go vet` + `go test -count=1 -v`（单元，自设 `VN_HELPER_SKIP_NFT=1`）+ `gofmt -l` 空 + `go mod tidy` no-op diff + `go mod verify`。
- `helper-e2e`：`TestHelperE2E` 在特权 docker 容器里对真实 nftables 跑（CAP_NET_ADMIN + `/usr/sbin/nft`），与单元 job 隔离——内核模块故障不应挡单元套件。

### 9.2 Docker Compose 启动失败

如果 OpenResty 配置错误导致容器启动失败，CI 目前会自动抓取日志：
```yaml
docker compose up -d --wait || (docker compose logs verynginx 2>&1 && exit 1)
```

### 9.3 测试脚本位置与运行方式

- 单元测试：`test/v2/phase0/*_spec.lua`（_kernel_blocking 相关的 phase0 集成测试）
- 遗留单元测试：`test/v2/spec/*_spec.lua`（_v1 模块，部分已迁移至 phase0）
- 集成测试：`test/v2/test_integration.py`
- Docker Compose：`test/v2/docker-compose.yml`

**运行命令（分两套，勿混用）**：

```bash
# spec 套件：必须带 spec_helper（CI 的 unit-tests job 用这条）
busted --helper=test/v2/spec/spec_helper.lua --lpath='./verynginx/?.lua;./verynginx/lua_script/?.lua;./verynginx/lua_script/module/?.lua' test/v2/spec/

# phase0 套件：必须【不带】--helper（自包含 ngx stub，加载真实模块）
busted --lpath='./verynginx/?.lua;./verynginx/lua_script/?.lua;./verynginx/lua_script/module/?.lua' test/v2/phase0/
```

> **⚠️ 勿用 `--helper=spec_helper.lua` 跑 phase0**：`spec_helper.lua` 注册了
> `package.preload["core.config"]`（进程级拦截 `require "core.config"`），会用一个
> 精简的 config stub 顶替真实模块。phase0 各 spec 是自包含的（自带 `ensure_ngx()`
> stub、加载真实 `core.config`），一旦带 helper 运行，`config.validate_config`、
> `config.save`、`config.atomic_mutate` 等全部命中 stub，导致 config_cross_field、
> config_password_redaction、config_whitelist_publish、frequency_rule_id_migration、
> random 等多文件「集体误报失败」。这些失败是跑错的产物，不是 bug。
> **phase0 spec 用 `package.preload["core.config"]` 注入 fake 后必须在 `after_each` 清理**（preload 与 package.loaded 都置 nil）——preload 是进程级的，不清会毒化后续所有需要真实 core.config 的 spec（webhook_ssrf/config_whitelist_validate 曾集体炸在无关断言上）。
>
> **2026-09-06 起 CI 增跑 phase0**（unit-tests job 第二步，**不带 --helper**、显式 --lpath）；`test/v2/phase0/.busted` 强制 `helper = nil`，从 phase0/ 目录内跑 busted 也不会继承 test/v2/.busted 的 spec_helper。
> **CI 的 Lua 5.3 没有 LuaJIT 的 `bit` 库**：`core/session.lua`、`core/ip_reputation.lua` 一律经 `core/bit_compat.lua`（bit → bit32 → 纯 Lua 回退）取位运算，OpenResty 下就是 LuaJIT bit、零行为差异；顶层裸 `require "bit"` 会让相关 spec 在 CI 整文件崩。
> phase0 中真实存在的唯一历史 bug 曾在 `ipc_spec.lua`：mock socket 用了
> `settimeouts`/`receiveany` 而 `ipc_client.lua` 用的是真实 API
> `settimeout`（单数）/`receive(n)` —— 已修复，mock 现改为字节流 `receive(n)`。
> CI 的 unit-tests job 依序跑 spec（带 helper）与 phase0（不带 helper）两套，外加 install/factory/matcher-builder/ja4 门禁，与 §9.1 一致。

### 9.4 单元测试覆盖（phase0）

| Spec 文件 | 覆盖范围 |
|-----------|----------|
| `config_cross_field_spec.lua` | 配置跨字段验证、enforce 门槛校验 |
| `config_recursive_schema_spec.lua` | 递归 schema 默认值归一化 |
| `config_whitelist_publish_spec.lua` | 白名单 generation 发布路径 |
| `evidence_spec.lua` | scanner/CC 证据采集、slot 边界 |
| `executor_spec.lua` | Nft Executor contract 测试 |
| `frequency_rule_id_migration_spec.lua` | Frequency Rule ID m1 迁移算法 |
| `frequency_templates_spec.lua` | 频率限制规则模板库 |
| `frequency_v2_namespace_spec.lua` | v2 counter namespace 冷切换 |
| `ipc_spec.lua` | IPC Protocol v1 framing/envelope |
| `kernel_blocking_controller_spec.lua` | API 控制器 10 个端点 |
| `lifecycle_readiness_spec.lua` | 生命周期、generation 转换、功能标志就绪检查 |
| `promotion_enforce_spec.lua` | scanner/CC enforce 晋升、require_challenge_fail |
| `promotion_state_machine_spec.lua` | 状态机转换、list/compact |
| `reconcile_chunked_spec.lua` | 分块 reconcile、final_chunk gating |
| `reconciliation_spec.lua` | 全量 reconcile、scope rebind |
| `scope_binding_spec.lua` | Protected Scope Binding、scope_digest |
| `ttl_ladder_spec.lua` | TTL 阶梯续期 |
| `waf_recommender_spec.lua` | WAF 推荐引擎 index 原子性 |
| `whitelist_generation_spec.lua` | 白名单 epoch/sequence 缓存 |
| `bucket_history_diff_spec.lua` | bucket-history / diff 端点 |
| `shared_dict_alert_spec.lua` | shared dict 使用率告警 |
| `fingerprint_persistence_spec.lua` | 指纹持久化（JSON 字符串存储/播种默认库/代际重同步/失败回滚） |

---

## 10. 安全

### 10.1 CSRF

每个用户 session 关联一个 CSRF token，通过 `GET /csrf` 获取，变更请求需在 header 中携带。

### 10.2 密码哈希

- 内置：`PBKDF2-HMAC-SHA256`
- 可选升级：`bcrypt` / `argon2`

### 10.3 Session 管理

- `HMAC-SHA256` 签名
- 服务端可撤销（`session.revoke(token)`）
- 密钥支持轮转

### 10.4 安全头

所有 API 响应包含：
```
X-Content-Type-Options: nosniff
X-Frame-Options: SAMEORIGIN
X-XSS-Protection: 1; mode=block
Content-Security-Policy: default-src 'self'; script-src 'self'; ...
```

### 10.5 速率限制

- 认证路由：60 req/60s（按用户）
- 未认证路由：20 req/60s（按 IP）
- `/config` POST：额外 30 req/60s（可配 `security.rate_limit.config_save`）
- 登录按 IP：30/min（可配 `security.rate_limit.login`，`api/helpers.parse_rate_limit` 解析 "N/m|h|s"；
  配置缺失/不可解析回退硬编码值。2026-09-06 前这两个配置键是死的——schema 声明、default.json 里躺着、
  但没有任何代码读取。接入后 default.json 的 login 已对齐历史行为 "30/m"，升级不会悄悄收紧

### 10.6 幂等性

mutating 请求可携带 `Idempotency-Key` header，重复 key 返回 409（1 小时 TTL，基于 `vn_session`）。

> **只在成功后固化 idempotency key**：`run_route` 先以 `"processing"` 占位去重并发重复请求；handler 成功（非 5xx）才置最终 key，异常/5xx 时 `delete` 释放，允许重试——否则一次 5xx 会烧掉整小时的重试窗口。
>
> **claim 必须原子**：判重 + 占位不能是 `get()`+`set()` 两步（多 worker 同 key 并发可都读到 nil 都执行）。用 `s:add(cache_key, "processing", 3600)` 原子 claim，add 返回 false 者直接 409。
>
> **413 视为释放**：响应 >10MB 截断为 413 属失败。幂等固化逻辑必须放在响应大小检查**之后**，且 `status == 413` 与 5xx 一并 `delete` 释放，否则客户端拿不到完整数据却要在 1 小时内被 409 挡着重试。

### 10.7 响应大小限制

API 响应超过 10MB 截断为 413。

### 10.8 SSRF 防护

所有 webhook URL 必须：
- 以 `https://` 开头
- 不指向私有 IP 段（`127.0.0.0/8`、`10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`、`169.254.0.0/16`）

> **域名 webhook 也要 DNS 解析校验**：仅字面匹配 host 段可被 DNS 重绑定绕过（字面是公网域名、实际解析到内网 IP）。`alerting.lua` 的 `validate_webhook_url` 在 host 为域名时经 `resty.dns.resolver` 解析 A/AAAA，任一解析结果为私有地址即拒绝；解析器不可用时走 best-effort（仅字面检查）。`config.lua` 保存时校验保留字面检查。
>
> **`::ffff:` IPv4-mapped IPv6 会绕过 IPv4 私有段判定**：`https://[::ffff:10.0.0.1]/` 的 host 是 IPv6 字形，若只按 IPv4 pattern（`^10%.` 等）匹配会漏判为公网。`is_private_ip` 需先剥离 `^::ffff:` 前缀、对方括号内是点分十进制时递归走 IPv4 判定。SSRF 校验时此类字形同样视为私有并拒绝。

### 10.9 GeoIP 目录权限

GeoIP 数据库目录**禁止 777**。`install-lnmp.sh` 已设置 755 + chown nginx_user，因此：
- `geoip.lua` 的 `mkdir` 应使用 `-m 755`（非 777）
- `geoip_updater.lua` 的 `ensure_dir` 不应 `chmod 777`
- 下载的 `.mmdb` 文件应 `chmod 644`（owner rw, others r）
- 目录写权限通过 ownership（nginx user）实现，不依赖 world-writable

### 10.10 core/random PRNG 种子

`math.random` **禁止**未播种直接使用（每次进程启动产生相同序列，影响 CSRF token、session ID、密码 salt）。`core/random.lua` 的 `seed_prng()` 在首次 `math.random` 回退前自动播种（熵源：PID + worker_id + ngx.now + os.clock 经 XOR 混合）。即使在 `ngx.random_bytes` 和 `/dev/urandom` 均不可用的极端环境下，也不会产生可预测输出。

### 10.11 WAF per-rule 统计前缀匹配

`observability.lua` 与 `alerting.lua` 收集 per-rule WAF 命中统计时，使用 `STATS_PREFIX = "waf_rule_stats:"`（15 字符）。读写两侧必须用 `k:sub(1, #STATS_PREFIX)` / `k:sub(#STATS_PREFIX + 1)`（或硬编码 15/16），**禁止**写魔数 16/17 —— 此前 observability.lua:86 与 alerting.lua:269 误用 `k:sub(1,16)` 与 `k:sub(17)`，导致 per-rule 统计永远为空、WAF 指标与命中尖峰告警完全失效。

### 10.12 POST /config 的内联 IP matcher 校验

`validate_rule`（config.lua）对 `config.rule.*` 各规则组的内联 `matcher` 表，除 `Args.on_body_error` 外曾不检查 `IP` 条件。`POST /config` / import 走此路径，可写入 `{"IP":{"value":"999.1.1.1"}}` 或 CIDR，规则永不触发（matcher 无比 CIDR 语义）。现已复用 `helpers.is_valid_ip` 校验并拒绝含 `/` 的值（与 frequency.lua / WAF 一致）。

### 10.13 WAF 规则的 IP matcher 校验

`waf-rule-manager.validate_rule` 曾不检查 matcher 的 IP 条件值（只验证 matcher 是 string/table）。`POST /waf/rules` 可写入 `{"IP":{"value":"999.1.1.1"}}` 或 CIDR，规则静默不触发。现已对内联 matcher 和 string 引用 matcher（查 config.matcher）统一校验：拒绝非法 IP 和 CIDR（matcher 引擎仅做字符串相等/无 CIDR 语义），并 **pcall 编译校验全部 ≈/!≈ 的 value**——无效正则曾使 compare.match 走 raise 回退，critical 插件把评估到的请求打成 503 风暴（现 compile 失败一律"不匹配"；最小测试桩无 compile API 时降级 pcall 保护的 find）。

**规则 id 格式约束**：客户端提供的 id 会进入 dict key、管道帧命中记录与换行分隔统计索引，必须匹配 `^[%w_-]+$` 且 ≤64 字符（Lua 模式无 `{n,m}` 量词，长度需单独判断——`^[%w_-]{1,64}$` 会静默不匹配任何输入）。**frequency 规则 id 同受此约束**（2026-09-06 起，`api/controllers/frequency.lua`），此前与 WAF 侧不对称；`api/init.lua` 的 `:id` 路由 capture 也在入口统一校验一次（覆盖全部 18 个消费点），非法 capture 返回 400——dispatch 在 pcall 内，必须用 `set_action` 而非 `ngx.exit`。
**Composite matcher 必须递归校验**：`waf-rule-manager.validate_rule` 经 `validate_matcher_node` 递归遍历 `Composite.conditions`（AND/OR/NOT，任意嵌套），对每个 IP 条件做 CIDR/格式校验、对每个 ≈/!≈ 做编译校验。只查顶层 key 会漏掉 `{Composite={conditions=[{IP={value="10.0.0.0/8"}}]}}` → 规则持久化但 matcher 字符串相等引擎永不命中。

> **IPv6 CIDR 白名单拒收（契约变更）**：`is_whitelisted()` 只做数值化 v4 数学 + 精确字符串相等，v6 CIDR 从不可能匹配——validate_whitelist_entry 现拒绝一切含 `/` 的 IPv6 条目（裸 v6 / mapped 裸地址仍收）。旧测试"接受干净 v6 CIDR"已随契约更新为拒绝；前端 `isValidIpLiteral(ip,true)` 同步收紧。

### 10.14 空 session_secret fail-closed

Lua 中 `""` 为真值——`if not secret` 拦不住空串，HMAC("") 可离线伪造 admin 会话。现：
- `api/auth.lua` 两处守卫改为 `not secret or #secret < 16` → 拒签/拒验（fail-closed，日志有明确指引）
- `validate_config` 对显式设置的 <16 密钥返回硬错误（`""` 默认值仍可启动——installer 会生成真钥，但 auth 在其上永不通过）
- `javascript_verify.sign` 种子选择加长度守卫，空串不再顶掉随机 `_fallback_seed`
- **所有 `config.security.*` 读取点必须 nil 安全**：load_from_file 校验失败时运行态可能是缺 `security` 键的回退表——cookie_verify/javascript_verify 的 `_get_seed()` 在 require 期执行，裸索引曾把校验失败升级成 init_by_lua 整体崩溃；auth 中间件同查 session_ttl

> **「installer 会生成真钥」曾经只对一半的安装路径成立**（2026-11-16 修复）：`install-lnmp.sh` 会生成 `session_secret`，`install.py` 不会——而 `config.default.json` **刻意不带**该键（它是每台机器独有的 HMAC 密钥，模板带了就把同一把密钥发给所有安装），于是 install.py 装出的面板该字段取 schema 默认值（`""`），被上面那条 fail-closed 守卫全盘拒掉，**任何人都登不进去**。Dockerfile 走的正是 install.py。现两条安装路径都生成，且 `tools/upgrade.sh` 也补齐（升级不覆盖 `configs/` 用户数据，老机器升级后仍缺）。契约：
> - **出厂模板永不携带密钥**；生成是安装期的责任。
> - **已存在非空值时绝不覆盖**（重装/升级不得作废在线会话）。
> - 改这两条路径时，`test/v2/install_session_secret_test.py` 是门禁（已进 CI），它直接调用 `install.py` 的 `ensure_session_secret()` 并抽取 `upgrade.sh` 里内嵌的片段跑真实 config——**不要把逻辑复制进测试**，会漂移。
> - install.py 是 **Python 3 only**（脚本内 `open(..., encoding=)` 即 py3 语义），故 `ensure_session_secret` 逻辑**不依赖 `json`/`secrets` 模块**（`secrets` 是 3.6+），改为文本注入 + `os.urandom`。

### 10.15 base_uri '/' 边界

管理路径判定三处（api/init.lua 路由入口、filter.on_access 放行、plugin.classify_request）必须为**精确相等或后随 `/`**。裸前缀曾让 `/verynginxconfig` 同时获得：整个 WAF 免疫 + admin 插件豁免 + API 路由别名——外部按 `^/verynginx/` 配置的反代 ACL 全部漏风。

> **base_uri 不是自由配置项：改它会把自己锁在门外**（2026-11-16 修复）。管理路径由**三方**共同决定：安装时写进 nginx 的 `location /verynginx/static/` 与 `location /verynginx/`（`nginx_conf/in_server_block.conf`，只在 reload 时重读）、Lua 路由匹配（`api/init.lua`）、以及面板自身的 API 前缀（前端硬编码 `/verynginx`，118 处）。只改 `config.json` 里的 `base_uri` 而不同步 nginx，**面板页面与全部静态资源一起 404**、API 也 404——实测确认过，只能 SSH 改 `config.json` + reload nginx 才能恢复，即一次"保存成功"的配置修改把管理员锁在自己面板外面。
> - 现行契约：**配置保存拒绝 `base_uri` 变更**（`core/config.lua` 的 `save()`，在 `normalize_defaults` 之后比较——原始提交值可能是 nil，比较原始值会把"提交里省略了该键"误判成变更，而 `normalize_defaults` 会把它补成 schema 默认值 `/verynginx`，在自定义 base_uri 的部署上那确实是真变更）。
> - 字段仍留在 schema 里：已有部署可以用自定义 base_uri（安装期或手工设定），只是不允许从面板改。面板「系统」页对它的说明写明了原因。
> - 改这条时同步更新 readme / readme_zh / docs/USAGE_zh.md——这三处曾宣传"`base_uri` 可自定义"并建议用它规避扫描器探测，而那个建议缺了"必须同步 nginx"的前提，照做即锁死。
> - 真要支持运行时可变的 base_uri，需要的是：nginx 侧改为正则/通配 location、前端改为从 `location.pathname` 派生前缀、index.html 的资源引用改为相对路径——三者缺一即坏。**不要单独改其中一处。**

### 10.16 `/metrics` 已收回鉴权

payload 含 per-IP 声誉标签/规则命中率/容量指标，属侦察情报。现 `auth_required=true`；Prometheus 抓取需带会话凭证或经内部通道转发（readme 监控条目已同步注明）。

---

## 11. Firewall Helper (Go)

### 11.1 概述

Go 实现的特权 Helper 进程，监听 Unix Domain Socket (`/run/verynginx/firewall-helper.sock`)，接收 VeryNginx worker 发来的 Protocol v1 帧并转换为 nftables 操作。

### 11.2 架构

```
VeryNginx worker (Lua)
    ↓ Unix socket (Protocol v1: 4-byte BE length + JSON)
helper/main.go
    ↓ exec.Command("/usr/sbin/nft", "-f", "-")
nftables (Linux kernelnetfilter)
```

### 11.3 关键设计

| 项目 | 说明 |
|------|------|
| 语言 | Go 1.21+，静态二进制无运行时依赖 |
| 权限 | 仅需 `CAP_NET_ADMIN`，不需要 root |
| Socket | systemd socket-activated |
| 故障安全 | nft 执行失败返回 `{ok:false, error}`，不 panic |
| 原子性 | nft `-f -` 整批写入（单个事务） |
| In-memory state | 同时在内存中维护，用于 health/list 快速响应 |

### 11.4 文件结构

```
helper/
├── go.mod
├── main.go              ← 全部逻辑 (~450 行)
├── main_test.go         ← e2e 测试 (需 E2E=1 + CAP_NET_ADMIN)
├── firewall-helper.socket  ← systemd socket unit (创建 /run/verynginx + .sock，SocketGroup= 设属组)
└── firewall-helper.service ← systemd service unit
```

### 11.5 部署

```bash
# 构建
cd helper && go build -o firewall-helper .

# 安装二进制（先停 socket+service，避免 ETXTBSY）
systemctl stop firewall-helper.socket firewall-helper.service
cp firewall-helper /usr/local/bin/

# systemd units（两个）
cp firewall-helper.{socket,service} /etc/systemd/system/

# 关键：helper service 必须带 Environment=VN_HELPER_ALLOWED_UIDS=<nginx worker uid>
# （install-lnmp.sh 自动检测 nginx.conf 的 user= 并填入；手工部署需自己加）。
# 原因：peer 认证（peer_linux.go）只放行同 uid / root / VN_HELPER_ALLOWED_UIDS；
# 只把 worker 加进 verynginx 组（0660 文件系统层）不够——缺这个变量面板会显示
# helper_unavailable。systemd 的 Environment= 可在 drop-in 里加：
#   /etc/systemd/system/firewall-helper.service.d/allowed-uids.conf:
#     [Service]
#     Environment=VN_HELPER_ALLOWED_UIDS=1001   # www / nginx worker 的 uid

systemctl daemon-reload
systemctl enable --now firewall-helper.socket
# service 在首次连接时自动启动 (socket-activated)
```

**三个易踩的坑（都曾导致面板 `helper_unavailable`，务必确认）：**
1. **service 单元里绝不能写 `RuntimeDirectory=verynginx`**：socket 单元拥有 `/run/verynginx` + `.sock`；service 每次（重）启动都会被 systemd 清空该目录、unlink 掉 socket 文件，使内核 listener 路径不可达。安装器与模板均已移除。
2. **peer 认证必须显式放行 nginx worker uid**：见上文 `VN_HELPER_ALLOWED_UIDS`（只加组不够）。
3. **socket 单元必须用 `SocketGroup=verynginx`（不是 `Group=`）**：`Group=` 是进程凭据指令，在 `[Socket]` 里被忽略，导致 `.sock` 每次重绑都建成 `root:root 660`，nginx worker（verynginx 组成员）连不上 → 面板 `helper_unavailable`。用 `SocketGroup=` 则绑定时节点即为 `root:verynginx 660`，无需任何 chgrp oneshot。（曾在 v257 上实测：`Group=` 时节点 `root:root`，换成 `SocketGroup=` 后立即 `root:verynginx`。）另外此 systemd 也**忽略 `+ExecStartPre`**，不要用它做 chgrp。

部署后自检：`stat -c '%U:%G %a' /run/verynginx/firewall-helper.sock` 应为 `root verynginx 660`；以 nginx worker 用户直连 socket 做 `health` 应返回 `state=ok`；面板 `/verynginx/kernel-blocking/status` 的 `data.health.state` 应为 `ok`。

### 11.6 测试

CI 的 `helper-tests` job 跑 `go vet` + `go test -count=1 -v ./...`（不带 E2E；各测试自设 `VN_HELPER_SKIP_NFT=1`），外加 `gofmt -l` 必须为空、`go mod tidy` no-op diff（模块无外部依赖，出现 require() 即供应链红旗）、`go mod verify`。`helper-e2e` job 在特权容器里对真实 nftables 跑 `TestHelperE2E`（CAP_NET_ADMIN + `/usr/sbin/nft`），与单元 job 隔离。注意 `FlushOwned("all"/"detach")` 分支必须检查 skip 环境变量（与 "auto" 分支一致），否则无 nft 的机器（任何非 Linux 开发机/CI）上该测试必挂。
```bash
# 单元 + e2e (需要 CAP_NET_ADMIN)
cd helper && E2E=1 go test -v

# Lua client → Go Helper → nftables 全链路
bash test/v2/phase0/test_go_helper_e2e.sh
```

### 11.7 协议兼容性

- Protocol v1 帧: 4-byte big-endian length + JSON envelope
- 9 种操作: probe, health, ensure_base, add, delete, list, replace_allow_snapshot, reconcile, flush_owned
- 环境变量 `VN_HELPER_SOCKET` 可覆盖 socket 路径（用于测试）

### 11.8 reconcile 必须镜像 Add 的独立防御

`Add` 在写 nft 前会执行三道独立防御：`isReservedOrSpecialIP`（拒环回/组播/未指定/**私有段**/ULA 等）、`isAllowCoveredLocked`（拒 allow 覆盖的 drop）、容量与 DROP 速率限制。`reconcileFull` / `reconcileChunked` 是批量路径，**同样必须执行这些检查**，否则：

- 绕过 reserved-IP 检查 → 可能把 `127.0.0.1` 等地址打入 drop 集合（H2）。
- **漏 IPv4 私有段（10.x/172.16.x/192.168.x）和 IPv6 ULA（fc/fd）→ 这些地址本应被拦截；修复后 `isReservedOrSpecialIP` 显式检查这些范围，与 Lua 侧 `promotion.lua:38-66` 对齐。**
- 绕过 allow-cover 检查 → allow 保护的 IP 仍被 drop。
- 不更新 `b.allowEntries` → 后续 `Add` 的 `isAllowCoveredLocked` 因 map 陈旧而失效（H1）。

实现要点：
- 遍历 snapshot 时，`Set == "allow"` 的条目累加到局部 `batchAllow` map，并在写状态后同步 `b.allowEntries[ip] = true`。
- drop 条目：reserved 或 `allowCoveredLocked(ip, batchAllow)` 命中则跳过（计入 `failed`），不进入 nft 命令也不写 `b.state`。
- `batchAllow` 让同 snapshot 内先出现的 allow 能保护后出现的 drop（chunked 模式下跨 chunk 的保护由已提交的 `b.allowEntries` 覆盖）。

> 回归测试见 `helper/reconcile_guards_test.go`（无需 E2E，直接构造 `NFTBackend` + `VN_HELPER_SKIP_NFT=1`）。

### 11.8b ipc_client 不可达必须区别于真实降级

`ipc_client.request_safe` 失败时是 fail-open（返回兜底 `result`）。原先 `health` 兜底返回 `state="degraded"`，导致 helper 进程挂掉 / 套接字不可达 与 helper 存活但自身 degraded **无法区分**——健康判定形同虚设。现 `request_safe` 在兜底响应里带回真实 `error`（connect_failed/read_timeout/...），`executor_ipc.health()` 检测到 `resp.error` 时返回 `state="unreachable"` + `ipc_error`，dashboard 据此区分「helper 挂了」与「helper 降级」。`kb.status()` 透传 `health.state`。

- **`delete` / `flush_owned` / `replace_allow_snapshot` 同样必须过 `checkDropBinding`**：这三者改的是"封禁面"（删 drop / 清全部 / 刷新 allow），此前 dispatch 注释写"always allowed"且跳过 scope 校验——导致一个未 `ensure_base` 的连接即可缩小甚至一键关停内核封禁（`replace_allow_snapshot` 写入 `0.0.0.0/0` 这类 allow，因 allow 先于 drop 求值而放行全部流量）。现三者在 dispatch 都先 `checkDropBinding(sess,nil)`；Lua 侧 `executor_ipc.lua` 的 `_M.delete`/`replace_allow_snapshot`/`flush_owned` 也先 `ensure_drop_scope()`（与 `add`/`reconcile` 一致）。**allow 快照另有最小前缀限制**：`validate.go` 的 `validateAllowPrefix` 拒 `<= /8`(v4) 与 `<= /64`(v6) 的 CIDR（即 `0.0.0.0/0`、`::/0` 均被拒），防止"allow 一切"。**边界是闭的（`<=`）**——曾用 `<` 导致恰好 /8、/64 被放行，guard_test 固化过这个错误行为，已随契约更新。**Lua 侧白名单同门槛**：`ip_reputation.validate_whitelist_entry` 对 v4 CIDR 同样拒 `bits <= 8`（validateBatch 是一票否决整批，Lua 侧不拦会让一个 /8 白名单条目炸掉整个 replace_allow_snapshot 同步）。回归测试见 `helper/guard_test.go` 与 `regression_fixes_spec.lua`。

- **`FlushOwned("auto")` 必须只删 scanner_drop + cc_drop**：`FlushOwned` 的 else 分支（scope="auto"）曾遍历全部 `b.owned` 并清空，连带删除 `manual_drop` 和 `allow`（白名单）条目，且重置全部 ownership。现用 `auto_sets` 过滤，仅移除自动集合，保留手动封禁和白名单，与 mock 执行器一致。回归测试见 `helper/flush_owned_scope_test.go`。

### 11.9 连接必须设 deadline（防慢客户端 goroutine 泄漏）

`handleConnection` 的 read/write 循环若无 deadline，慢客户端（slow-loris）或断网未关的 socket 会永久阻塞其 goroutine；堆积的 stuck reader 还会拖慢等待 backend mutex 的合法 worker。

- 每请求顶部刷新 `conn.SetDeadline(time.Now().Add(connIdleTimeout))`（默认 30s）。
- 超时后 `readFrame` 返回 `i/o timeout`，连接关闭、goroutine 退出。
- `connIdleTimeout` 为 package-level `var`（非 const），测试可覆盖为短值验证。

> 回归测试见 `helper/conn_deadline_test.go`（覆盖 `connIdleTimeout` 至 300ms，验证停滞连接在超时后被关闭）。

### 12.1 模块文件结构

```
verynginx/core/kernel_blocking/
├── init.lua               ← 主入口：status/persist/restore/diff/bucket-history
├── promotion.lua          ← Scanner/CC Promotion Policy
├── state_machine.lua      ← 候选/期望状态生命周期（10 态）
├── desired_state.lua      ← 期望状态持久化（基于 generation）
├── token_bucket.lua       ← 自动晋升令牌桶（microunits 精度）
├── whitelist_generation.lua ← 白名单 epoch/sequence 缓存
├── evidence.lua           ← scanner/CC 证据采集
├── readiness.lua          ← 功能标志/引用完整性检查
├── lifecycle.lua          ← worker 0 调度器 wiring
├── reconciliation.lua     ← 分块 reconcile 调度
├── snapshot.lua           ← snapshot 分块（chunked reconcile）
├── scope_binding.lua      ← Protected Scope Binding
├── ttl_ladder.lua         ← TTL 阶梯式续期
├── executor_contract.lua  ← Executor 接口契约
├── executor_ipc.lua       ← IPC Executor 包装（含 rebind）
├── executor_mock.lua      ← Mock Executor（测试用）
├── executor.lua           ← Executor 工厂
├── ipc_client.lua         ← Unix Socket 客户端（含 backoff）
├── ipc_protocol.lua       ← Protocol v1 编解码
└── ip_encoding.lua        ← IPv6 规范化（RFC 5952）
```

### 12.2 关键经验教训

- **Add 操作必须 3 阶段提交**：先 nft 成功 → 再更新 in-memory state。之前先更新内存再执行 nft，失败后状态漂移。- **candidate/desired 索引追加必须在 index 锁内做 RMW**：`state_machine.upsert` 曾直接在锁外 get→decode→append→set `INDEX_KEY`，多 worker 并发首插同一复合键会重复追加（配合 `INDEX_TTL` 看似收敛，实际索引无界增长）。现经 `index_add_under_lock`（锁 `kb:candidate_index_lock` 于 vn_locks）原子追加。
- **索引锁超时不得静默失败**：`desired_state.index_add` / `state_machine.index_add_under_lock` 曾 `retries>100 直接 return`，条目已写而索引未记 → reconcile 无法发现（悬空条目）。现改为：更宽松预算（500×2ms）+ 超时记 `ngx.ERR` 并返回 false；调用方 `set_desired`/`upsert` 收到 false 后**回滚已写条目并上抛错误**，绝不留下有条目无索引的记录（悬空对 reconcile 永远不可见）。
- **候选索引满时 index_add_under_lock 必须返回 false**：`state_machine.index_add_under_lock` 在 `#idx >= MAX_CANDIDATES`（10000）时不追加索引但仍 `return true`，upsert 认为成功不回滚 → `kb:candidate:*` 有数据而索引无此项（悬空候选，reconcile 永远发现不了）。现满时返回 false 触发回滚，与锁超时处理一致。
- **`remove` 的 index 删除必须持锁**：`state_machine.remove` 曾直接 `s:get(INDEX)` → filter → `s:set(INDEX)` 不持锁，与持锁的 `index_add_under_lock` 并发时，后者新追加的索引条目会被 `remove` 的陈旧 `index_write` 覆盖 → 新条目成孤儿（有数据无索引）。现经 `index_remove_under_lock` 持锁删除。
- **`compact_index` 定期清理候选索引**：candidate index 只追加不删除，必须每 300 秒扫描并移除过期条目。
- **索引锁必须带 token 校验释放**：`desired_state.index_add/index_remove/compact_index_if_due` 与 `state_machine.index_add_under_lock/compact_index` 均用 `random.bytes(8)` token 做 `l:add`，释放前 `l:get == token` 才 `delete`。不要用 worker id 直接 `l:delete`——锁 TTL 超时被他人抢走后，旧持有者的 unlock 会误删他人锁。
- **desired index 的 compact 需在 count 路径也触发**：`index_write` 用 TTL 0（永不过期，条目本身可能无限 TTL，index 必须活得更久），死条目只能靠 compact 清理；`count_desired`/`count_by_list` 与 `list_desired` 一样要先 `compact_index_if_due()`，否则长期只调 count 时 index 残留死条目。
- **`clear_auto` 的 index 读改写必须持锁**：`clear_auto` 曾直接 `index_read` → 循环 → `index_write` 不持锁，与持锁的 `set_desired`/`index_add` 并发时，后者新追加的索引条目会被 `clear_auto` 的 `index_write(kept)` 覆盖 → 新条目成孤儿（有数据无索引，reconcile 永远不可见）。现用 `index_lock`/`index_unlock` 包裹整个读改写，与其他索引操作串行。
- **`is_private_ip` 的 IPv6 链路本地范围判定**：link-local 是 `fe80::/10`，前 10 位固定为 `1111111010`，即第 3 个 hex 字符为 `8/9/a/b`、第 4 个字符可为任意 hex。曾误用 `^fe[89ab]:`（要求第 4 字符为 `:`），导致 `fe80::1` 漏判。现为 `^fe[89ab][0-9a-f]:`。
- **config 白名单保存层必须校验条目格式**：`ip_reputation.whitelist` schema 仅 `items="string"`，`POST /config` / import 不校验条目格式——"999.1.1.1" 可持久化，导致 is_whitelisted/promote 闸门永不匹配（与 API 层 reputation.lua 的 validate_whitelist_entry 不对称）。现 validate_config 遍历条目调用 validate_whitelist_entry，非法条目拒绝保存。
- **webhook URL 的 IPv6 括号字面量必须剥离后校验**：`https://[::1]/hook` 的 host 提取后经 `host:match("^([^:]+)")` 会截成 `[`，绕过私网检查（SSRF）。须先识别 `^[...]` 括号字面量，提取内部 IPv6 地址直接用 `is_private_ip` 判定。`alerting.lua` 已修复并导出 `_M.validate_webhook_url`；`config.lua` 的保存层校验现已改为委托调用该函数（lazy require 避循环依赖），消除双实现漂移——此前 config 内联版本漏判 `[fe80::1]`（旧正则 `^fe[89ab]:`）和 `[::ffff:10.0.0.1]`（无 mapped 处理）。
- **API promote 需独立安全检查**：controller `handle_promote()` 自身做 IP 格式/保留地址/白名单/capacity 校验，不能依赖 executor。
- **内部跳转会重跑 server 级 rewrite 阶段，`set` 指令重新执行、把请求变量全部重置**：`ngx.exec()` 丢 `ngx.ctx`（守卫标记、决策全丢）只是第一层；实测生产又证明第二层——vhost 里 server 级 `set $vn_in_exec '';` 等 `set` 指令在**任何**内部跳转（`ngx.exec`、index 模块 `/`→`/index.php`、try_files 回退）后会**重新执行**，把变量重置回默认值。所以**请求变量做不了跨跳转守卫**：第二遍读回的全是默认值（DIAG 实测标记两遍都为空），第一遍设的值被冲掉。正确手段：`$request_id` 跨跳转稳定、不受 `set` 影响，用它做 key 存 **worker 级 Lua 模块表**（`core/phase_guard.lua`，log 阶段 `drop()` 防泄漏）——nginx 变量和 `ngx.ctx` 都活不过跳转，模块状态可以。
  - **重入守卫要按"每个客户端请求流水线只跑一遍"设计，不要只盯 proxy exec**：生产 `rule.proxy_pass` 为空（exec 路径根本没启用），翻倍实际来自 index 模块的内部跳转（`GET /`→`/index.php`，bbs vhost）。守卫只覆盖 exec 路径时实测仍然每请求 +2。`phase_guard.mark_run()` 在首遍流水线跑完后标记，任何来源的内部跳转第二遍都跳过计数插件（frequency/statistics/ip_reputation），但照跑 `rule_engine.apply`（proxy 路径需重设被 `set` 重置的 `$vn_proxy_*` 目标变量、且不再 exec）。实测：limit=50 首个 429 从第 26 次（翻倍）回到第 **51** 次。代价：面板/限频计数较修前约减半，属修正确而非行为变更。
- **目录式模块要按 `core.<dir>.init` 引用，`pcall(require, ...)` 会把解析失败藏起来**：生产 `lua_package_path` 只有 `/opt/verynginx/?.lua`，**没有 `?/init.lua`**，所以 `require "core.frequency"`（目录 `core/frequency/init.lua`）在生产必然找不到；而 `pcall` 包住之后没有任何报错，`readiness.compute()` 只能拿到 `ok_freq=false`，`migration.status` 永远是 `unknown`、`counter_namespace` 永远是 `v1`——**链路上没有一处会说话**。全量扫一遍 `require` 字面量确认解析失败的项目模块（当时只有这一个）。凡是"可选依赖"用 `pcall` 包住的地方，都要单独确认它不是**必需**模块。
- **CC require_challenge_fail 阻止了大部分 NAT 误封**：同一 IP 必须同时满足 `min_violation_windows` 且存在 challenge_fail 证据。
- **close_socket 只在 had_socket 时 invalidate scope binding**：首次建连前 close 不应 invalidate，避免不必要的 rebind。
- **evidence slot 索引可能为负**：`slot - i` 在跨窗口边界时可能为负，必须 break 而非继续。
- **mock 的 reconcile 闭包陷阱**：`idx[key]` 必须在 `add()` 之前捕获（`key_in_idx = idx[key]`），否则 add 会修改 idx 导致判定错误。
- **mock `flush_owned` 区分 scope**：`auto` 只删 scanner_drop + cc_drop，`all`/`detach` 才包含 manual_drop。
- **mock `reconcile` expires_at→ttl 转换**：使用 `math.max(expires_at - now, 1)`，不允许负 TTL。
- **dispatch_pending 也必须持久化**：promotion 在 `dispatch_pending` 时**尚未**写 desired（desired 在 executor.add 成功后写）。dispatch 窗口内崩溃，SM 条目既不持久化（persist 原本只滤 `installed`）、也不在 desired → 重启后丢失封禁意图，且 kernel 若已下发则成孤儿。修复：dispatch_pending upsert 带上 `expires_at = plan.expires_at`，persist 防御性扫描从单一 `installed` 状态扩展为 `{installed, dispatch_pending}` 两趟。
- **错误消息串接要逐字段校验**：Go 端三级 Path 未取其值就拼 message 属于明显错误，但更广的教训是——在打印/校验前应先用 `strings.Contains` 等字段级检查，勿先拼字符串再误判“正常”。（被误报告为缺陷，实为历史遗留，#6/#11/#19 为真缺陷。）
- **修复引入新调用时警惕 `_M.` 前缀**：528ab67 给 `clear_ip` 补 `clear_score(ip)` 调用时写成裸全局调用（定义是 `_M.clear_score`，无局部声明）→ `clear_ip` 必抛 `attempt to call a nil value`，admin 清除端点 100% 响 500，且从提交信息完全看不出异常。Lua 里 `_M.foo` 与 `foo` 是两个名字，补调用前 grep 局部声明。
- **promote 记账失败必须补偿**：exec.add 成功后再写 desired/SM，两者任一失败（dict 满/索引锁超时，其自身按 §12.2 契约回滚记录）→ 若忽略即产生 actual-without-desired drift，下一轮 reconcile 会静默解封刚手工封禁的 IP。现补偿 exec.delete 并 500。
- **pause 走 atomic_mutate**：report→edit→save 的读发生在拿锁之前，并发 POST /config 会被整份陈旧快照回滚（B4 同款 TOCTOU）。
- **list 分页大小可配置，reconcile 用大页**：Go `List` 支持 payload 可选 `page_size`（默认 100，上限 4096，1 MiB 帧预算内 ~256KB JSON）；`executor_ipc.list` 透传该参数。`reconciliation.collect_actual` 用 `kb_cfg.reconcile_list_page_size`（默认 1000）——100k 条目从 1000+ 次 IPC 降到 ~100 次。mock 执行器默认 1000 与 Go 默认不一致，属预期（各自用各自默认）。schema 已声明 `reconcile_list_page_size`/`reconcile_chunk_size`（`kernel_ip_blocking` 是 `reject_unknown=true`，不声明会拒配）。
- **IPC cosocket 必须 `setkeepalive` 入池，否则跨 timer 必死**：`ipc_client` 曾把 cosocket 缓存在模块级并跨 timer 复用。lua-nginx-module 在 timer/request 上下文结束时会 finalize（关闭）未入池的 cosocket，于是下一次 timer 的 `send` 报 `closed`，`ensure_base`/`reconcile`/`add` 等写操作间歇失败，日志刷 `send failed after 0/120 bytes: closed`。现每次请求结束 `setkeepalive(5000ms, 1)`，下次 `connect` 自动复用；`getreusedtimes()==0`（新建连接）时才 `on_ipc_disconnect()` 失效 scope binding。keepalive idle 必须小于 helper 的 `connIdleTimeout`(30s)。
- **`status()` 在 timer 上下文不能直接读 `ngx.var`**：`update_metrics()` 从 reconcile timer 调 `status()`，而 `status()` 读 `ngx.var.server_addr/port`；timer 下访问抛 `API disabled in the current context`，被 `pcall` 吞成 WARN，导致 `verynginx_kernel_block_*` 指标永不更新。现用 `pcall` 包裹取值，无请求上下文时返回空 host。

### 12.3 API 控制器端点

| 方法 | 路径 | 说明 |
|------|------|------|
| GET | `/kernel-blocking/status` | 配置/模式/健康/统计/桶状态 |
| GET | `/kernel-blocking/entries` | 分页查询期望+实际条目 |
| GET | `/kernel-blocking/candidates` | 分页查询候选 |
| POST | `/kernel-blocking/promote` | 手动封禁 |
| POST | `/kernel-blocking/clear` | 手动解除 |
| POST | `/kernel-blocking/pause` | 紧急暂停 |
| POST | `/kernel-blocking/flush-auto` | 清理自动集合 |
| POST | `/kernel-blocking/reconcile` | 手动触发同步 |
| GET | `/kernel-blocking/bucket-history` | 令牌桶余额历史 |
| GET | `/kernel-blocking/diff` | 期望 vs 实际差异 |

### 12.4 Docker 构建

Dockerfile 必须安装 Go 1.21+（官方 tar.gz），不能依赖 Debian Bullseye 的 `golang-go` 包（Go 1.15）。`//go:build` 语法要求 Go 1.17+，且 `go.mod` 声明 `go 1.21`。

---

## 附录：模块文件结构
verynginx/
├── AGENTS.md                ← 本文档 — 开发经验与约束
├── Dockerfile               ← 生产镜像 (debian:bookworm-slim + install.py)
├── install-lnmp.sh          ← 一键安装脚本 (LNMP 环境)
├── verynginx/
│   ├── on_rewrite.lua       ← 请求重写阶段处理
│   ├── on_access.lua        ← 请求访问阶段处理
│   ├── on_log.lua           ← 请求日志阶段处理
│   ├── waf-rule-manager.lua ← WAF 规则引擎 (CRUD/版本/测试)
│   ├── api/
│   │   ├── init.lua         ← 路由调度 + 中间件
│   │   ├── helpers.lua      ← 共享工具函数
│   │   ├── controllers/
│   │   │   ├── auth.lua     ← 登录/登出
│   │   │   ├── config.lua   ← 配置/状态/审计
│   │   │   ├── waf_rules.lua ← WAF 规则 CRUD
│   │   │   ├── waf_stats.lua ← WAF 统计/命中/时间线
│   │   │   ├── waf_recommender.lua ← 规则推荐
│   │   │   ├── reputation.lua ← IP 声誉
│   │   │   ├── geoip.lua    ← GeoIP 查询/配置
│   │   │   ├── fingerprint.lua ← TLS 指纹
│   │   │   ├── frequency.lua ← 频率限制 + 模板库
│   │   │   └── plugins.lua  ← 插件管理/上游健康
│   │   ├── auth.lua         ← 认证 middleware
│   │   ├── csrf.lua
│   │   └── rate_limit.lua
│   ├── core/
│   │   ├── init.lua, config.lua, plugin.lua, rule_engine.lua
│   │   ├── ip_reputation.lua, statistics.lua, session.lua
│   │   ├── geoip.lua, geoip_updater.lua, alerting.lua
│   │   ├── ja3.lua, fingerprint_db.lua
│   │   ├── metrics.lua, observability.lua
│   │   ├── audit.lua, context.lua, hmac.lua
│   │   ├── password_hash.lua, random.lua
│   │   ├── waf_recommender.lua
│   │   └── frequency_templates.lua
│   ├── core/kernel_blocking/ ← 内核层 IP 封禁 (§12)
│   ├── plugin/
│   │   ├── filter/          ← WAF + IP 声誉 + GeoIP
│   │   ├── browser_verify/  ← JS Challenge + Cookie
│   │   ├── frequency_limit/
│   │   ├── proxy_pass/
│   │   ├── router/
│   │   ├── static_file/
│   │   └── summary/
│   ├── dashboard/index.html ← Vue 3 SPA
│   ├── nginx_conf/
│   │   ├── in_http_block.conf ← shared dict, lua_package_path
│   │   ├── in_external.conf   ← upstream, main context
│   │   └── in_server_block.conf
│   ├── configs/
│   │   ├── config.default.json ← 默认配置模板
│   │   └── config.json         ← 运行时配置 (CI 生成)
│   └── resty/
│       └── maxminddb.lua    ← vendored lua-resty-maxminddb
└── helper/
    ├── go.mod
    ├── main.go              ← Protocol v1 server + nftables executor
    ├── main_test.go         ← e2e 测试 (E2E=1)
    ├── firewall-helper.socket ← systemd socket activation
    └── firewall-helper.service ← systemd service unit

test/
└── v2/
    ├── spec/            ← 单元测试 (busted)
    ├── phase0/          ← Kernel blocking 集成测试
    ├── test_integration.py ← 集成测试 (Python/curl)
    └── docker-compose.yml  ← CI 测试环境
```

---

## 13. 审计修复沉淀（2026-09-06）

本轮对 2026-09-05 审计报告（AUDIT_REPORT.md）的全部 35 项发现逐条修复，除下述条目外各修复详见对应 commit。**方法教训**：

- **判定仓库 blob 字节必须用 `git cat-file blob`**：`git show HEAD:file` 在 Windows（core.autocrlf=true）会经 smudge 转换输出，把 LF blob 显示成 CRLF——H-4（SRI 白屏）的两次误判都栽在这里。实测结论：dashboard 五个 JS 的 blob 均为纯 LF、与 SRI pin 逐字节吻合；工作区的 CRLF 是 .gitattributes 生效前的陈旧检出，`rm + git checkout --` 强制重建即可。**"工作区字节" ≠ "仓库字节" ≠ "部署字节"**，三者只有 install.py 复制链路会一一对应，其余都要先辨明。
- **修复提交自带回归**：528ab67（clear_ip 调 clear_score）引入裸全局调用必崩——修复者最容易在新调用的命名上翻车。
- **`ngx.exec` 防环与代理目标必须用请求变量，不能依赖 `ngx.ctx`**（2026-09-06 运行时实证）：容器运行时中 `ngx.exec` 触发的内部重定向会带着**全新状态**重跑 rewrite/access（`ngx.ctx._vn_redirected` 守卫不生效、`ngx.ctx.vn_proxy_target` 丢失）——proxy_pass 规则反复重匹配导致 nginx 以 `internal redirection cycle` 500。现行契约：`$vn_in_exec` 变量在 exec 前置位（in_server_block.conf 声明），`rule_engine.apply` 的 PROXY 分支见该标记直接 return；代理目标经 `$vn_proxy_host/port/scheme/sni` 变量传给 `@vn_proxy` 的 balancer（balancer 只读变量）。任何"跨 exec 传递状态"的新代码一律走请求变量。
- **挑战类动作的完整契约**见 §7.2；**supply-chain**：install.py 校验 OpenResty tarball sha256（`openresty_pkg_sha256`，`VN_SKIP_CHECKSUM=1` 逃生）、Dockerfile 校验 Go tarball（go.dev 官方 JSON 的值）、tools/upgrade.sh 固定 `VN_PINNED_COMMIT`（每次发布更新；`VN_UPGRADE_COMMIT` 可覆盖。发布时写不可变 release tag 名，如 `V2.3.2`；自引用 SHA 无法在单次提交中写出）。upgrade.sh 曾整文件 CRLF（Linux 下 `
` 会让 bash 逐行报错），已归一化 LF。
- **upgrade.sh 必须重建 helper**：helper 是独立编译的宿主二进制（`/usr/local/bin/firewall-helper`），§11 的修复（reconcile 守卫/conn deadline/flush 范围/allow-prefix）全在其中——只覆盖 `verynginx/` 树的升级会让已装机器的 Lua 与 helper 版本脱节。upgrade.sh Step 4c 现在会在 helper 已安装的机器上重建换装（ETXTBSY 先停单元 + tmp+rename、systemd 单元差异部署 + daemon-reload、二进制无变化跳过重启）；无 Go 时大声警告并给出手动命令。新机器不被自动安装 helper（升级脚本不做安装器的事）。
- **metrics 索引 TTL 契约**（b390669 + 后续修复）：labeled（TTL=3600）索引条目随数据 TTL prune；**core（TTL=0）永不 prune**（数据永不过期却按 INDEX_TTL 剪索引，会让低频 core 系列周期性从 /metrics 消失，直到下次写入）。`emit_dict` 对 data 已消失的索引条目跳过导出，core 索引常驻是有界且安全的。
- **分隔符拼接的记录格式：每个字段都要转义，且不能有字段含分隔符**（2026-11-16 修复 `core/audit.lua`）：审计记录是 `ts|user|action|detail`，按位置解析。旧代码只转义了 detail，user（POST /login 原样记录提交的用户名）与 action（拒绝路径原样记录 HTTP method）都未转义——`evil|login_success` 会被解析成"user=evil, action=login_success"，即**未认证攻击者可以伪造一条成功登录的审计记录**（面板的 action 前缀过滤同样被绕过）。现契约：
  - **写入侧**：所有字段经 `escape_field()` 统一转义 `|` 与控制字符，并按字段长度封顶（user 64 / action 64 / detail 256）——审计环在 2m 的 `vn_config` 里，与会话吊销黑名单、CSRF token 共用字典，无上限的字段会被 LRU 挤掉那些数据。
  - **读取侧**：按**字段个数**判别新旧格式，而不是靠正则。当前格式恰好 4 段；旧格式 5 段（末段是 gsub 的替换计数——旧代码在表构造器里内联调用 gsub，而 gsub 返回两个值，位于构造器末位时会全部展开，于是计数被当成第五段拼进每条记录，detail 也因此多出一个 `|0` 尾巴）。旧记录的 user 字段可能含 `|`，故**从尾部反推**取位（末段=计数、倒数第二=detail、倒数第三=action、其余=user），注入的管道号归到 user 而不会顶掉 action。
  - **教训一**：表构造器末位上的多返回值函数会展开成多个元素（`gsub` → 字符串+计数）。要单值必须先赋值给局部变量。
  - **教训二**：任何"位置解析"的序列化格式，分隔符必须在**所有**字段上转义——只转义你以为"用户不会碰"的那个字段，等于没转义。审计、CSV、命令行参数拼接同理。
- **审计环是易失的**：审计记录在 `vn_config` 共享字典里，重启即清空（设计如此：只保留最近 1000 条）。排查"面板上没有记录"时先确认进程是否重启过，不要误判为写路径故障。
- **验证脚本绝不能对生产路径调用会落盘的函数**（2026-11-16 实测事故）：`core/config.lua` 的 `MODULE_ROOT` 由**模块文件自身路径**推导（`debug.getinfo`），所以 `package.path` 指向 `/opt/verynginx` 时 `require "core.config"` 拿到的就是**生产那份**——用它做 `config.save()` 验证会直接覆写 `/opt/verynginx/configs/config.json`（admin、session_secret、rule 全部清空）。正确做法：
  - 只读验证（解析、转义、格式化）可以加载生产模块，但**不得调用任何写盘函数**（`config.save` / `config.atomic_mutate` / `config.rollback`）。
  - 需要写盘验证时，把 `core/`（及依赖）**复制到临时目录**再加载——`MODULE_ROOT` 随之指向临时目录，配置读写的都是副本。
  - 事故处置：`core/config.lua` 的 `make_backup()` 会在每次保存前把旧配置写进 `configs/backups/config.<ts>.json`，**那是唯一的恢复来源**；恢复后要 `chown`/`chmod` 回**web 属主** + `640`（`configs/` 的权限契约：目录 `750`、文件 `640`；属主按安装器而定——`install.py` 烘焙为 `nginx:nginx`，`install-lnmp.sh` 用检测到的 web 用户，LNMP 主机常见 `www:www`）。
  - 教训：**"用真实模块做真实验证"是对的，但"真实模块"必须指向隔离副本**——真实 ≠ 生产。

