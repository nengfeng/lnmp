# V2.3.2 发布说明（2026-12-01）

**P0/P1 安全加固批次 + `kernel_ip_blocking` 严格校验回归热修复 + P2 质量收尾的最终合并发布。**

- **升级方式：替换代码、重启 nginx 即生效，无配置迁移。**
- 逐项升级/修复说明见 `UPGRADE.md → "## 2026-12-01 V2.3.2"`。
- 发布 commit `bf55e0b`，tag `V2.3.2`（不可变 release tag；`tools/upgrade.sh` 的信任锚本版起固定为该 tag）。

## 本版包含（相对 V2.3.1）

### 安全加固（P0/P1）

**配置健壮性（P0）**

- `load_from_file` 失败不再中断 `init_by_lua`：`xpcall` 包裹，失败保留 last-known-good 内存配置。
- `validate_config` 先做类型检查再做跨字段比较，字符串值不再抛出 Lua 比较错误。
- 明文 admin `password` 保存时不再落盘；报告 / GET / export 对 `password`、`password_hash`、`session_secret`、GeoIP 凭据统一脱敏。
- 配置写入原子化：短写检查、`fsync`、`close`、`rename`；备份失败则不发布。
- `upgrade.sh` 的 `session_secret` backfill 移到恢复配置之后，JSON 解析 + 原子 `os.replace`，失败显式退出。

**WAF / matcher / filter（P1）**

- 空 matcher 不再匹配全部，保存时即拒绝。
- matcher handler 调用加 `pcall`，handler 抛错降级为不匹配而非 503。
- 规则加载失败改为 **fail-closed**：`503 + metric`，不再静默放行。
- 硬攻击类目（sqli、xss、rce、lfi、…）永不可被 `rule_signal_weights` 豁免。

**IPC / 爬虫防伪 / MySQL（P1）**

- IPC 客户端 `do_request` 抛异常时锁仍释放（finally 语义）；短读保护；`json.encode` 加 `pcall`。
- 爬虫 `crawler_verify`：数值钳制；resolver 只在真实应答后标记健康；单 resolver 不能单独判 FAKE（≥2 才要求双票）。
- `mysql_monitor`：schema 补齐；表名/库名限定 `[A-Za-z0-9_$]+`；`cnf` 必须绝对路径；暴露 `_M.close()`。

**安装器**

- `install.py` 不再用 `cp -r -f` 覆盖 `configs/config.json` 等 runtime 文件；`session_secret` 原子写；密码哈希改用标准库 PBKDF2-HMAC-SHA256（Py3）。
- `install-lnmp.sh`：`session_secret` backfill 独立为 `ensure_session_secret`，与 admin early-return 解耦；vhost 补丁覆盖全部 HTTP server block（含 include 进来的）。

### 回归热修复（`kernel_ip_blocking` 严格校验 500）

- **数值字符串容错**：`protected_ports: ["80"]` 这类格式干净的数字字符串强制转换为数值，单个坏类型不再硬失败整个配置加载；非法值（`"abc"`、`"80.5"`）仍拒绝。
- **dashboard 写整型**：kernel IP-blocking 表单保存 `protected_ports` 写整型，新配置类型干净。
- **首启 fallback**：首次加载校验/归一化失败时，仅内存使用随发布模板启动，operator 文件保留在盘上待修；空配置存储的 `nil` 索引崩溃（全站点 500）不再发生。

### 新功能

- **dashboard 视觉条件构建器**：所有 matcher JSON 编辑器可视化构建条件，替代手写 JSON。
- **内核封禁一键化**：一键启用（前置满足时直接跳到 enforce）、保护地址/端口一键填充、CC 规则 ID 从频控面板自动填充。
- **CC 热点洪泛规则 + 工厂 bot 规则**：热路径上针对工具 UA 的 CC 与 bot 处置。
- **爬虫源增强**：OpenAI GPTBot 区间源 + `allowed_ai_crawlers` 声明；抓取失败自动回退本地文件（drop-in 目录）。
- **dashboard 性能**：overview 轮询六个请求并行化。

### 修复

- **WAF**：滑动窗口限流；`rate_limit.action` 超限行为生效；`/waf/stats` nil-shared 500；规则 shadowing 与 reputation 缓存卡滞。
- **dashboard**：overview 崩溃、WAF undo、KB 清除、KB token 卡；表单 label 全部关联控件、对话框标 `role=dialog`（可访问性）。
- **安装 / helper**：`.sock` 节点改用 `SocketGroup=`（去掉 root chgrp oneshot）；全新安装不再出现 `helper_unavailable`。
- **内核封禁**：bounded dispatch flush 替代 depth=0 桩；helper 空闲关闭/重启后的自愈。
- **配置保存**：首次保存（尚不存在 `config.json`，如全新安装/干净环境）备份步骤不再误报"备份失败"而拒绝发布；源文件缺失 = 无可备份，真实拷贝失败仍按 P0 契约阻断。

### 质量收尾（P2）

- 新增 8 个 spec（cidr / hmac / password_hash / csrf / action / proxy_pass / api_controllers / matcher_method_referer）；顺手修 4 个潜伏缺陷：`core.cidr` 八位组与掩码守卫、`constant_time_compare` 纯 Lua 化（不再依赖 LuaJIT-only `bit.bor`）、`balancer` 熔断 off-by-one、`bit_compat` 完整性门。
- `vn_scanner_0014` 扫描器 UA 规则 31 向量行为 pin 进 factory battery（与真机 PCRE 双跑一致）。
- CI 新门：`git check-ignore` runtime 忽略门、gofmt / `go mod tidy` no-op、ja4/ja4h 金向量、visual matcher builder、helper E2E（Docker privileged nftables）；`.gitignore` 补齐 5 个漏掉的 runtime 文件。

## 行为变更提示（operator 注意）

1. **空 matcher 保存即拒绝**（原来匹配全部）——存量规则集里如有空 matcher 会被要求修正。
2. **规则加载失败 fail-closed**：返回 `503` 并打点，不再静默放行——依赖"坏规则集=放行"旧行为的站点需要知晓。
3. **硬攻击类目不可豁免**：曾用 `rule_signal_weights` 豁免 sqli/xss 等硬攻击类目的配置将不再生效。
4. **明文 password 保存时不落盘**：只写 hash。
5. 配置并发保护（V2.3.1 引入，本版继续生效）：读配置后若被其他会话修改，保存返回 409，不再静默覆盖。

## 安装与升级

- **全新安装**：`install-lnmp.sh` / `install.py`（OpenResty pin 1.31.8.1）。
- **升级**：`sudo /opt/verynginx/tools/upgrade.sh`。信任锚是**安装时部署的该脚本副本**：本 tag 之后安装的副本 `VN_PINNED_COMMIT` 固定为 `V2.3.2`；旧副本 pin 指向更早 commit 属正常，显式指定目标用 `sudo VN_UPGRADE_COMMIT=<commit> /opt/verynginx/tools/upgrade.sh`。
- 逐条说明：`UPGRADE.md → "## 2026-12-01 V2.3.2"`。

## 质量门

- 本机全绿：busted spec 562 / phase0 662（含 first-save 路径 3 断言）、luacheck 与基线一致、JS 三检查 + matcher builder、install 契约 18+14+9、factory battery 514 PASS、ja4 金向量 6 checks、Go vet/test/gofmt/tidy。
- Docker integration 与 Go `E2E=1`（CAP_NET_ADMIN nftables）由 CI 特权 job 覆盖。
