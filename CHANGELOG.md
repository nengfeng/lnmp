# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Entries are curated, not exhaustive: releases group the changes that affect a
user or a contributor, and leave pure release-housekeeping (`chore(release):`,
checksum records, version bumps) out. Where a release carried a large volume of
fixes, they are grouped by area rather than listed one by one.

## [Unreleased]

- **VeryNginx 钩子校验的花括号解析改为引号/转义感知**：`server_blocks` 此前逐字符统计 `{`/`}`，`location ~ "^}{x"` 这类引号内花括号会提前截断 server 块（后续钩子被判缺失、误拒合法配置）或吞并后续块；现在扫描跳过引号与转义内的花括号（nginx 要求正则量词必须加引号，该场景真实存在）。新增「引号内花括号」离线用例（旧解析器实测误拒、新解析器通过）。
- **下载校验原语补齐 sha1 支持并抽出 PGP 验证核心**：`dv_hash`/`dv_hash_is_valid` 增加 sha1（40 位 hex），`download_sources.sh` 的 sha256/sha1/md5 摘要计算统一走 `dv_hash`，摘要提取后先经 `dv_hash_is_valid` 校验格式（单行垃圾校验文件现在报「格式不合法」而非令人困惑的 mismatch）；新增 `dv_gpg_verify`（gpg rc 原样透传 + 失败时把 gpg 末 3 行诊断留在 `_DV_GPG_DIAG` 供调用方按各自日志约定输出），`check_download.sh` 的 `verify_pgp_signature` 与 `download_sources.sh` 的 asc 分支共用该核心，两处逐字重复的「rc 分支 + 诊断打印」收敛为一处；`download_file` 中两处相同的「包与校验和同源加速器」拒绝条件收敛为 `_ds_accelerator_dupe_refusal`。行为等价，`test_download_core` 补 dv 原语用例（sha1/格式校验/gpg 三态）。
- **VeryNginx 钩子校验的花括号解析改为引号/转义感知**：`server_blocks` 此前逐字符统计 `{`/`}`，`location ~ "^}{x"` 这类引号内花括号会提前截断 server 块（后续钩子被判缺失、误拒合法配置）或吞并后续块；现在扫描跳过引号与转义内的花括号（nginx 要求正则量词必须加引号，该场景真实存在）。新增「引号内花括号」离线用例（旧解析器实测误拒、新解析器通过）。
- **发布流水线补齐 draft 创建失败的 tag 清理**：`gh release create` 失败此前无任何清理，留下孤立 tag（指向含未推送 manifest 提交的本地 commit），普通重跑会在推 tag 处被拒。现在创建失败时删除远端 tag 后退出；rebuild 失败路径继续保留新 tag——rebuild 重试开始时硬性要求该 tag 存在以删除重建，此处删掉反而卡死重试。
- **自升级 options.conf 合并拒绝硬性 grep 失败**：合并循环此前用 `|| true` 吞掉 `grep -v` 的全部非零退出码——rc=1（键不存在）可忽略，但 rc≥2（暂存文件读取/IO 错误）也会被吞，可能把空的临时文件提升为新 `options.conf` 丢掉 release 默认配置。现在仅接受 0/1，rc≥2 视为 merge_failed 在替换前中止并回滚提示；新增注入 grep rc=2 的离线用例，护栏补对应 token。
- **VeryNginx 卸载在 reload 失败时中止并保留前缀**：`_verynginx_apply_cleaned_config` 此前在 `svc_reload`/`nginx -s reload` 失败时只打印 warning 仍返回 0，卸载流程会继续 `rm -rf` 前缀，而旧 worker 仍引用即将删除的 Lua 文件；现在 reload 失败返回非零，`uninstall_verynginx` 保留前缀并提示手动 reload 后重试（与回滚路径的 keep-prefix 行为一致）。新增 reload 失败保留前缀的离线用例。
- **下载校验模块加载与自升级下载失败返回码加固**：`_upgrade_fetch_manifest`/`_upgrade_download_asset` 显式保留 `dv_github_fetch` 非零返回码，发布包下载失败回到 `could not download the release package` 分支而非误报 SHA256 mismatch；`include/download-verify.sh` 补上真正生效的 `_DOWNLOAD_VERIFY_SH_LOADED` 幂等守卫（重复 source 不再清空 `_DV_FETCH_SOURCE`），模块缺失时明确报错并在 `Upgrade_Script` 入口安全拒绝升级。补充 tarball 下载失败与重复 source 离线用例。
- **静态护栏 #27 覆盖 VeryNginx Python 调用接线与语法**：由仅 grep `_verynginx_py_dir` 变量名改为逐一核对 5 个调用脚本路径实际出现在 `verynginx.sh` 中，并对 5 个新抽出的 `verynginx_*.py` 一并执行 `ast.parse` 语法检查。

### 修复

- **VeryNginx 内嵌 Python 抽为独立模块**：`include/verynginx.sh` 中 5 个 `python3 -` heredoc（admin 哈希探测、server 块粒度钩子验证、Firewall Helper enforce 需求判定、vhost 钩子模板渲染、nginx 配置文件枚举）抽为独立的 `include/verynginx_{admin_hash,verify_hooks,helper_required,render_hooks,list_configs}.py`，参数契约与退出码逐字保留；`verynginx.sh` 由 1581 行降至约 1370 行，Python 逻辑可单独 lint 与测试。静态护栏第 27 项补充 5 个新 .py 的存在性检查。

- **离线测试单体拆分为按域套件**：`tools/test_offline.sh`（约 1700 行）拆为 `tools/offline/` 下 7 个独立套件（download/deps/services/php/db/web/meta）加共享的 `_lib.sh`（stub 环境）与 `_units.sh`（web/php/db 单元加载），`test_offline.sh` 退化为聚合器（逐套件子进程执行，任一失败即非零）。断言内容逐字保留、执行顺序近似保真；每个套件可本机单独运行，无需等 CI 才能定位失败。静态护栏中 5 处「测试覆盖」引用同步指向套件目录。

- **抽取共享的下载→校验→原子落盘原语**：新增自包含的 `include/download-verify.sh`（`dv_hash`/`dv_hash_is_valid`/`dv_verify_file`/`dv_fetch`/`dv_github_fetch`/`dv_atomic_replace`），把此前分散在 `upgrade_script.sh`（自升级两份加速器回退逻辑）、`upgrade.sh` 的 `Upgrade_Cacert`、`update_cacert.sh` 各自手写的「来源追踪、哈希格式校验、摘要比对、原子替换」收敛到一处，行为逐项保持等价（含 direct/accelerator 差异化超时）；自升级的同源加速器包+哈希自证拒绝、错误消息与退出码不变。`update_cacert.sh` 现强制依赖该模块（缺失即报错退出）。

- **自升级覆盖原子化与信号中断回滚**：`include/upgrade_script.sh` 改为同目录临时文件 `cp -a` + `mv -f` 原子替换覆盖（不再截断运行中 inode），文件级备份覆盖所有目标文件；`EXIT` trap 与 `HUP`/`INT`/`TERM` 信号处理共用统一回滚函数（回滚期间忽略后续信号，回滚失败保留现场告警），覆盖失败或收到信号中断都会删除新增文件、从备份恢复旧文件与旧校验 pin，避免重跑误判“已是最新”。`options.conf` 合并改为当前 shell 读取并在暂存与覆盖后均保持 `0600` 权限。新增模拟 SIGTERM 中断回滚后重跑成功的离线用例。

- **自升级拒绝同源加速器包+哈希自证**：记录 SHA256/MD5 清单与发布包的下载来源（直连或 `GITHUB_ACCELERATOR_URL`），当发布包经加速器下载而所选校验清单也来自同一加速器时，优先回退使用直连来源的另一项哈希校验；无独立直连哈希可用时拒绝升级并保持文件不变（防止加速器同时伪造包与哈希）。

- **发布流水线串行化并消除 latest 资产/清单错位窗口**：`release.yml` 增加 `concurrency`（`cancel-in-progress: false`），调整发布顺序为：推 tag → 创建 draft Release（draft 不会成为 latest）→ `gh release download` 回读核对上传资产 SHA256 → 推 `main` 的 md5/sha256 清单 → `gh release edit --draft=false --latest` 公开。`rebuild=true` 要求远端 tag 已存在，删除旧 Release/tag 失败即中止不再 `|| true` 吞错，且重建非当前 latest 的旧版本时用 `--latest=false` 不抢占最新标识；推 `main` 失败会清理已暂存的 draft Release。

- **`health_check.sh` 修复 PostgreSQL `active(exited)` 假运行**：APT 的 `postgresql.service` 是 `RemainAfterExit=yes` 的 oneshot 元单元，集群停止后 `systemctl is-active` 仍可能成功；现在 PostgreSQL 除 `svc_is_active` 外还要求 `pgrep -x postgres` 存在才判定运行中，避免误报健康、漏做 `--fix` 拉起。补充对应离线断言。

- **`component_version` 修正 MariaDB 与 PGDG psql 版本提取**：MariaDB 的 `mysql -V`（`mysql Ver 15.1 Distrib 10.11.6-MariaDB, ...`）改取 `Distrib` 后字段并去尾逗号；`psql --version` 改取 `(PostgreSQL)` 后字段，不再误取 Debian 尾段或 `15.1`。`tools/test_options.sh` 补充两类 mock 断言。

- **`update_versions.sh` lua-resty-core 组统一使用 `ver_lt_rc`**：core 与 lua-nginx-module 映射版本比较统一走支持 rc 语义的 `ver_lt_rc`，避免 `0.10.32` 与 `0.10.32rc4` 等 rc 边界比较错误；静态护栏第 32 项与 `test_version_utils.sh` 同步锁定。

- **VeryNginx 安装/回滚/卸载状态一致性加固**：安装回滚在 `nginx -t` 通过后重新 `_verynginx_reload_nginx`（上游安装中途已 reload，避免运行中 worker 仍用失败配置却删掉前缀）；仅当回滚成功才清理前缀，且 `prefix_created=n` 时只删除本次新增的 prefix 文件；回滚 helper 状态时若快照中 runtime_dir 已存在则保留活跃 socket inode 不做 `rm+cp`。`install_verynginx` 的“已安装”短路条件改为 `verynginx_is_installed && verynginx_is_enabled`（半装/未激活自动重装修复）。`uninstall_verynginx` 与 `uninstall.sh` 入口支持清理“仅残留 nginx 钩子但文件缺失”的残留；清理 nginx.conf 后立即 `nginx -t` + reload（前缀尚在）再删文件，`_verynginx_keep_configs` 部分失败自动回移 configs。

- **VeryNginx vhost 钩子验证改为按 server 块粒度**：`_verynginx_verify_vhost_hooks` 用 Python 解析每个 `server {}` 块（去注释后匹配大括号），凡引用任一 VN 钩子的 server 块必须同时具备 rewrite/access/log 三个钩子，且至少存在一个完整块（此前跨文件累加标志会漏判 A 站缺一半、B 站缺另一半）。`vhost.sh` 的 `Add_Vhost` 在 VN 钩子渲染失败时改为 `return 1` 拒绝创建无 WAF 保护的站点（与 TLS 片段失败一致）。

- **修复旧密码字符导致 `upgrade.sh` 启动即退出**：`validate_options` 不再拒绝 `options.conf` 中已有的 `dbrootpwd`/`dbpostgrespwd` 含 `+`、`|`、`&` 的配置（该限制仅适用于安装/改密时输入的新密码），避免历史/手工配置在进入升级菜单或执行 `--script` 自升级前被拦截，也与 `upgrade_script.sh` 保留此类值的合并逻辑一致。新增回归断言与静态护栏第 31 项检查。

- **拆分 MySQL/MariaDB 配置模板模块**：将 `include/db-common.sh` 的 my.cnf 配置/调优模板函数（`config_my_cnf_scenario`、`config_my_cnf_memory`、`generate_my_cnf` 及别名）拆到 `include/mysql-config.sh` 并由 `include/db-common.sh` source（主文件约 1184 → 727 行）；静态护栏第 16 项补充模块接线检查。

- **拆分 vhost 共享 helper 模块**：将 `vhost.sh` 中的 `web_engine_supports_ssl_conf_command`、`nginx_supports_http2_on`、`cleanup_vhost_artifacts`、`_ssl_install_cert`、`_vhost_common_locations`、`_vhost_replace_marker_block`、`_vhost_apply_https_redirect`、`_vhost_test_and_reload`、`_vhost_print_summary` 抽到 `include/vhost-common.sh` 并由 `vhost.sh` source（主文件约 1170 行降至约 1000 行）；`tools/test_vhost.sh` 改为直接 source 新模块，静态护栏第 24 项同步更新。

- **拆分反向代理渲染模块**：将 `include/reverse_proxy.sh` 的配置渲染 helper（`rp_proxy_set_lines`/`rp_ca_bundle_path`/`rp_render_proxy_location`/`rp_render_server80`/`rp_render_rewrite_sets`/`rp_render_server443`/`rp_render_conf`）拆分到 `include/reverse_proxy-render.sh` 并由前者 source，主文件由 1600+ 行降至约 1230 行；静态护栏第 26 项补充渲染模块接线与函数检查。

- **组件目录扩展版本探测并接入 `upgrade.sh`/`health_check.sh`**：`include/components.sh` 新增 `component_version`（统一 nginx/tengine/openresty、PHP、MySQL/MariaDB、PostgreSQL、Redis、Memcached 的版本命令解析）；`upgrade.sh` 的 `show_versions` 与 `health_check.sh` 的版本检查改为通过组件目录获取，不再各自硬编码命令；`tools/test_options.sh` 新增版本解析断言并更新静态护栏第 31 项接线检查。

- **测试脚手架抽公共库**：新增 `tools/test_lib.sh` 统一 `ok`/`ko`/`test_summary` 断言与汇总输出，新增的离线测试套件（`test_prepare_release.sh`、`test_update_checksums.sh`、`test_options.sh`、`test_upgrade_script.sh`、`test_cacert_update.sh`、`test_version_utils.sh`）改为引用公共库，后续新增套件无需复制断言样板。

- **`update_versions.sh` 简单抓取项表格化**：将 OpenResty、MySQL 9.7/26.10/8.4/8.0、curl、freetype、libmemcached、nghttp2、libzip、phpMyAdmin、Pure-FTPd 的重复 `check_latest` 调用收敛为 `SIMPLE_VERSION_CHECKS` 声明表（label|version_var|url|regex）+ 统一循环，新增同类组件只需加一行；动态 URL/自定义解析（OpenSSL、Node.js、JSON API、Lua 组等）保留原逻辑。

- **`update_versions.sh` 版本比较逻辑抽出为共享模块并补测试**：新增 `include/version-utils.sh`（`version_lt`/`classify_update`/`ver_lt_rc`），`update_versions.sh` 改为 source 该模块；新增 `tools/test_version_utils.sh` 覆盖补丁/大版本/回滚/降级与 rc 排序边界，并纳入 `tools/test_offline.sh` 与静态护栏第 32 项（[HARD]）。

- **组件元数据目录与 `options.conf` 前置校验**：新增 `include/components.sh` 声明式组件目录（目录变量/二进制/服务/标签/类型及解析 helper），`health_check.sh` 的服务检查改为遍历目录，不再重复硬编码 web/PHP/MySQL/PostgreSQL/Redis/Memcached 分支；新增 `include/options-validate.sh` 的 `validate_options()` 并在 `install.sh`、`upgrade.sh` 启动早期调用，统一校验安装/数据目录（绝对路径、无 `..`/非法字符）、运行用户/时区、分配器/场景、过期天数/备份阈值、密码禁用字符、备份目标/内容枚举、镜像/校验开关及 `script_md5`/`script_sha256` 格式。新增 `tools/test_options.sh` 23 项离线断言与静态护栏第 31 项（[HARD]）。

- **`update_checksums.sh` 抓取失败不再静默覆盖 pin**：任一组件取不到校验和时设置失败标记，`--check` 与写入模式均返回非零；写入模式在失败时保留现有 `component_checksums.txt` 不变（此前会删掉失败组件的旧 pin 并返回 0，与 `version-drift.yml` 的 Fatal 约定不符）。新增 `tools/test_update_checksums.sh` 离线测试（成功刷新、失败不覆盖）。静态护栏与测试同步纳入 `tools/test_offline.sh`。

- **rebuild 模式阻止遗留 `[Unreleased]` 条目**：`tools/prepare_release.sh` 新增 `--check-rebuild`，`release.yml` 的 rebuild 步骤改用它；若待重建版本发布后又有 `[Unreleased]` 修复未折叠进该版本节，流程会直接失败并提示先合并或发新版本，避免重打包的 release 漏掉变更说明。补充对应离线用例。

- **README 移除未实现的 `update_versions.sh --json` 示例**：脚本实际参数为 `--apply` / `--checksums`，文档改为真实可用的组合命令。

## [1.8.1] - 2026-12-30

### 修复

- **CA 根证书自动更新机制**：新增 `update_cacert.sh`（默认 dry-run，`--apply` 写入），以 curl.se 发布的 `cacert.pem.sha256` 为基准检查 `src/cacert.pem`，下载后校验 SHA256 与证书数量再原子替换并把 Mozilla 日期写入 `versions.txt` 的 `cacert_updated`；`version-drift.yml` 每周执行 `update_cacert.sh --apply` 并自动开 PR（改动检测与提交包含 `src/cacert.pem`）。`upgrade.sh --cacert` 改为校验 curl.se SHA256 并在下载/校验/替换失败时返回非零。内置 `src/cacert.pem` 已刷新至 Mozilla 2026-12-03。新增 `tools/test_cacert_update.sh` 7 项离线断言及静态护栏第 30 项（[HARD]）。

- **自升级完整性**：`include/upgrade_script.sh` 不再下载无法与发布清单对应的 `archive/main.tar.gz`，改为下载 GitHub Release 资产 `releases/latest/download/lnmp.tar.gz`，并在解压/覆盖任何用户文件之前用仓库发布的 `sha256sum.txt`（缺失时回退 `md5sum.txt`）校验下载包；清单不可用、校验值格式异常、SHA256/MD5 不匹配或下载失败时直接返回失败并保持现有文件不变。`options.conf` 新增 `script_sha256`，升级成功写回 `script_sha256`/`script_md5`；新增 `tools/test_upgrade_script.sh` 5 项离线断言（正常校验应用、篡改拒绝、已最新跳过下载、清单缺失拒绝、旧版仅 MD5 回退）及静态护栏第 29 项（[HARD]）。

- **发布一致性闭环**：`release.yml` 发版时改为调用新增的 `tools/prepare_release.sh`，自动把 `CHANGELOG.md` 的 `[Unreleased]` 提升为 `## [版本] - 日期` 并更新 `[Unreleased]`/`[版本]` compare 链接，同时同步 `install.sh` 的 `version()` 与 `updated date`，两者在同一 release commit 中提交；`rebuild` 模式先执行 `--check` 校验。新增静态护栏第 28 项（[HARD]）与 `tools/test_prepare_release.sh` 8 项离线用例，阻止版本、日期、CHANGELOG 版本节与链接漂移；同步修正 README/CONTRIBUTING 中的静态护栏计数（29 项）、CI 层级表述、命令行 shellcheck 排除 `./VeryNginx/*` 的范围，并移除 README/迁移方案中易失准的离线用例硬编码计数。

- **PHP `openssl.capath` 指向证书目录而非文件**：`generate_php_ini` 原先将 `curl.cainfo`、`openssl.cafile`、`openssl.capath` 全部设为 `${openssl_install_dir}/cert.pem`，其中 `openssl.capath` 按 OpenSSL 语义必须指向目录（certs 目录）。现改为指向 `${openssl_install_dir}/certs`，并在 `Install_openSSL` 中确保该目录存在；新增离线断言锁定三个 CA INI 配置项的类型与路径。

## [1.8.0] - 2026-12-29

本版汇总 v1.7.12 之后的改动，核心变化是以 VeryNginx 替换 `ngx_lua_waf`、将 VeryNginx 并入单仓内置源码，并包含组件版本更新与安装/卸载逻辑精简。

### 新增

- **组件版本更新**：nghttp2 1.72.0、libsodium 1.0.23、ImageMagick 7.1.2-39、APCu 5.2.0、Phalcon 5.25.0、Swoole 6.3.3、Pure-FTPd 1.0.55、pecl_redis 6.4.0（PHP 8.6 仍为 6.4.0RC3），并同步 `component_checksums.txt`。

- **VeryNginx WAF 替换 ngx_lua_waf**：`addons.sh` 菜单 3 改为安装/卸载 VeryNginx（`--verynginx` / `--verynginx_prefix`）；新增 `include/verynginx.sh` 负责前置检查、内置源码查找（支持 `VERYNGINX_SRC_DIR` 覆盖）、admin 密码预置、旧 WAF 清理、与上游一致的 Firewall Helper 安装/卸载清理，新增 `include/verynginx_tool.py` 负责 nginx.conf/vhost 注入清理与 PBKDF2 密码写入；`vhost.sh` 改为按实际安装前缀自动注入 WAF 钩子，`uninstall.sh --web` 会先移除 VeryNginx。卸载清理仅移除 VeryNginx 标记归属的配置，保留用户自己的 init/map/lua_ssl/env/lua_code_cache 等通用指令，并支持引号 include 与上游 `# vn2-managed` 行尾标记；安装前缀统一规范化/校验，配置备份始终落在前缀之外；安装前对 `nginx.conf`、一级 include/vhost、`/php-fpm_status` 与 TLS 指纹注入目标及 Firewall Helper 的 unit/软链/二进制/runtime/账户与组状态做事务快照，失败时全部恢复并执行 `nginx -t` 校验，保留旧 WAF 与配置备份；VeryNginx 源码随单仓内置在 `VeryNginx/`，默认直接使用内置目录，保留 `VERYNGINX_SRC_DIR` 作为开发源码覆盖（仅校验必需源文件，无需 Git 检出）；Firewall Helper 卸载先禁用 service/socket 再清理启用软链及 `verynginx` 账户/组成员；vhost 钩子生成失败会明确告警。卸载清理仅删除规范化 VeryNginx 前缀精确范围内的 `on_*.lua`、`in_*.conf`、`tls-fingerprint.conf`、Lua 包路径与 include，保留用户在其他目录下的同名配置，拒绝相对或含 `..` 的前缀；`reverse_proxy.sh` 生成的 HTTP/HTTPS vhost 自动注入 VeryNginx 钩子与 TLS 指纹 include，缺失片段时拒绝渲染，`vhost.sh` 新建 SSL vhost（含 Magento 模板）同样注入 TLS 指纹 include；安装后校验 vhost 钩子、`lua-resty-core`/`lua-resty-lrucache` 可见性、Firewall Helper 二进制/unit/启用软链/Unix socket，并重载 nginx，失败自动回滚事务快照；`backup.sh` 将 `configs/{config,waf-rules}.json`、`VERSION`、`COMMIT` 快照到 `${backup_dir}/verynginx/`（700/600 权限，失败计入退出码），`health_check.sh` 检查 VeryNginx 注入/运行时 Lua/钩子/Lua 依赖/Firewall Helper，`upgrade.sh` 在 Nginx/Tengine/OpenResty 升级后执行 VeryNginx 校验并纳入失败状态；Firewall Helper 保持默认启用，并新增 `--verynginx_firewall_helper <on|off>` / `VERYNGINX_FIREWALL_HELPER` 显式开关，关闭时向 `install-lnmp.sh` 传入 `n` 并校验安装后无 helper 二进制/unit/软链/runtime（意外残留触发回滚）；更新已有 vhost 的提示文案；新增 `tools/test_verynginx.sh` 118 项离线断言（主套件计 1 例，含内置源码真实模板/提示契约校验、`nginx -t` 失败回滚、快照复制失败注入、Firewall Helper 开关/策略断言，以及升级后校验/健康检查在 enforce 配置缺少 Firewall Helper 时失败的路径断言）、容器冒烟新增真实内置源码安装/校验/备份/vhost 继承/卸载阶段（含禁用 Firewall Helper 重装），以及静态护栏第 27 项。

### 移除

- **`ngx_lua_waf`**：删除 `include/ngx_lua_waf.sh` 与 `--ngx_lua_waf` 入口，不再保留双轨；已安装用户可直接运行 `./addons.sh --verynginx -i` 迁移，安装时会自动清理旧 WAF 残留。

### 修复

- **VeryNginx 升级后校验漏判 enforce 配置缺少 Firewall Helper**：`include/verynginx.sh` 的 `verynginx_post_upgrade_check` 原先只在 `_verynginx_firewall_helper_artifact_present` 为真时才运行 `_verynginx_verify_firewall_helper`，导致 `configs/config.json` 声明 `kernel_ip_blocking` 为 enabled+enforce 但 helper 二进制/unit/软链/socket 均已缺失时，升级后校验仍会放行——此时内核级 IP 封禁实际已失效却没有任何告警。改为无条件运行默认（y）模式的 helper 校验：helper 缺失且非 enforce 配置时仍只是告警并放行（与安装时行为一致），但 enforce 配置下会直接失败并提示重新安装；`health_check.sh` 的既有 enforce 缺失检查保持不变。`tools/test_verynginx.sh` 新增 4 项断言覆盖该路径：enforce 配置 + 无 helper 时升级后校验失败、补齐 helper 制品后校验恢复通过、显式禁用开关（mode=n）下 enforce 配置同样被拒、健康检查在 enforce 配置缺少 helper 时报 FAIL；`tools/lint/static_checks.sh` 第 27 项新增对应护栏，防止该无条件校验日后被重新包进“helper 存在才校验”的条件分支。

- **VeryNginx vhost 钩子 fallback 与清理工具落后于上游模板**：上游代理管线加固后（`$vn_proxy_peer` 拨号 IP 与 `$vn_proxy_host` Host/SNI 分离、`proxy_pass` 走 `$vn_proxy_scheme` 动态协议、新增 WebSocket 长超时 `@vn_proxy_ws` location 与 log 阶段被动熔断变量 `vn_proxy_upstream`/`vn_proxy_node`），`include/verynginx.sh` 的 vhost 钩子 fallback heredoc 仍渲染旧形状，`include/verynginx_tool.py` 的清理也移除不了新变量与 `@vn_proxy_ws` 块，卸载后会残留 VeryNginx 指令。现 fallback heredoc 补齐 `@vn_proxy_ws`（`proxy_read/send_timeout 3600s`）、`set $vn_proxy_upstream ''`/`set $vn_proxy_node ''` 与 `proxy_pass $vn_proxy_scheme://vn_dynamic_upstream`；清理的 `set $vn_…` 变量白名单扩展 `proxy_upstream`/`proxy_node`，并新增 `location @vn_proxy_ws` 块移除（原 `@vn_proxy` 正则要求其后紧跟 `{`，不会误伤 `_ws`，两者互不覆盖需显式各删一次）；`tools/test_verynginx.sh` 的清理 fixture、模板 fixture 与 fallback 钩子断言同步扩展，`docs/VERYNGINX_MIGRATION_PLAN.md` 的实现状态段同步更新（后续 VeryNginx 已并入单仓内置 `VeryNginx/`）。

### 重构

- **VeryNginx 并入单仓**：以保留提交历史的方式将原 `nengfeng/VeryNginx` 仓库并入 `VeryNginx/`（原仓库保留只读归档）；移除 `options.conf` 的 `verynginx_commit`/`verynginx_ref` 与安装器的 clone/pin/ref/干净工作树校验，默认使用仓库内置源码，并保留 `VERYNGINX_SRC_DIR` 作为开发时的自定义源码目录覆盖；安装入口保持 `./addons.sh --verynginx -i` 与 `./VeryNginx/install-lnmp.sh`，不随 `install.sh` 自动安装。`.gitignore` 改为忽略 `VeryNginx/luajit2/`，并把根级测试忽略规则收窄到仓库根目录以避免遮蔽 `VeryNginx/test/`；VeryNginx v2 的 Lua/Node/Python/Go/容器集成/性能基线检查迁入根仓库 `.github/workflows/verynginx-ci.yml` 并移除旧独立 workflow；`tools/test_verynginx.sh`、`tools/lint/static_checks.sh`、`tools/container/smoke.sh` 改为验证内置源码与 `VERYNGINX_SRC_DIR` 覆盖。

- **代码体量精简**：合并 Debian/Ubuntu 系统初始化为 `include/init_common.sh`（两入口仅保留 `init_os` 选择）；抽取 `include/phpmyadmin-common.sh` 统一 phpMyAdmin 安装/升级的配置与权限设置；PHP 扩展注册表收敛为 `EXT_SPECS` 单数据源并派生脚本/函数/标志/顺序；opcache INI 模板统一由 `_php_write_opcache_ini` 生成；Debian/Ubuntu 依赖解析安装与 libaio 兼容链接收敛为共享 helper；vhost 模板的公共 location/HTTPS 跳转/重载测试/证书安装收敛为 `vhost.sh` 共享 helper；`download_sources.sh` 三处 sources.conf 行解析与 token 展开统一为 `_ds_expand_row`；`include/reverse_proxy.sh` 的 add/update 运行参数校验、上游探测与 Lua 环境准备收敛为共享 helper；下载 URL 去重复用 `_dc_array_append_unique`；删除无引用的 `dc_url_available`。离线用例由 305 增至 324（新增 phpMyAdmin 配置、opcache 共享写入、依赖安装 helper、vhost 模板/证书与 sources.conf 行解析 helper 覆盖，web-build 子套件移除旧 WAF helper 覆盖，新增 VeryNginx 安装/卸载 helper 覆盖），静态护栏由 18 项增至 27 项（新增 init/phpMyAdmin/扩展注册表/依赖安装/opcache 模板/vhost/download_sources/reverse_proxy/VeryNginx 防复制检查）。

## [1.7.12] - 2026-12-20

本版汇总 v1.7.11 之后的修复与重构，无组件版本 bump。

### 新增

- **PHP pgsql 扩展纳入统一扩展菜单**：安装/卸载的 PHP 扩展列表、命令帮助与 README 均包含 `pgsql`，并纳入扩展注册表管理。（be89dde/1a558cf）

### 修复

- **Redis 8.12+ 核心版启动失败**：`redis.conf` 默认加载未构建的 `./modules/*` Stack 模块；安装与升级现在会注释仅指向 `./modules/` 的 `loadmodule` 行（保留用户自定义模块），并在服务未保持运行时报错。升级流程同时加载 Redis helper，避免 `redis_disable_bundled_modules` 未定义。（cf7432b/1d9b2c3）

- **PHP 扩展重编译残留源码**：解压前清理旧源码目录（phpredis、memcached、mongodb、swoole、xdebug 等），phpredis 构建步骤失败即中止，避免跨 PHP 版本残留依赖文件导致编译失败。（a10518c）

- **OpenSSL 全新源码树构建**：源码解压后尚无 Makefile，忽略 `make clean` 失败，保留配置/依赖/安装检查。（293faf8）

- **下载链路回归修复**：恢复 HTTP 错误后最后的 pinned 地址救援；不重复尝试已失败的 pinned 路径；`download_sources.sh` 每次组件下载重置救援状态；缓存归档复用前重新做完整性探测与目录对齐；正确传递 pinned/accelerator 尝试状态。（8307b99/b793e06/1d9b2c3）

- **Web Lua 构建回归修复**：`resty/core/init.lua` 缺失时无条件补建（含 `resty/core` 目录）；LuaJIT / lua-resty / lua-cjson / ngx_brotli 解压前清理旧目录。（6491b2f/f6b2cbb/1d9b2c3）

- **升级脚本退出状态**：`upgrade.sh` 汇总各组件失败并通过退出码返回。预下载默认 PHP 与安装默认对齐为 8.5，移除无用的 ngx_devel_kit 预下载。（be89dde）

### 重构

- **共享实现与防回归**：新增 `include/download_core.sh`，统一安装下载与 `download_sources.sh` 的传输、完整性及目录对齐逻辑；新增 `include/web-build.sh`，统一安装与 Nginx/Tengine/OpenResty 升级的 LuaJIT/Lua/brotli 构建；MySQL/MariaDB 安装/升级回调显式化并合并 `my.cnf` 模板渲染；安装/卸载 PHP 扩展菜单由 `EXT_ORDER` 注册表统一生成；清理未使用的 helper 与重复校验和代码；新增 download-core / web-build / DB install / DB upgrade 单元测试及对应静态护栏。（be89dde/1a558cf/6491b2f/b793e06/3b98e17/8307b99/f6b2cbb/cf7432b/293faf8/1d9b2c3）

## [1.7.11] - 2026-12-20

本版汇总 v1.7.10 之后的全部改动。纯 release housekeeping 与零散补丁版本 bump 不逐条列出。

### 新增

- **PHP 8.6 支持**：安装/升级窗口扩到 8.6，`php86_ver=8.6.1`；PHP 8.6 沿用内置 opcache；安装菜单默认改为 PHP 8.5。（d5bd56a/19acb0e）

- **MySQL 4 段版本与 26.10 实验版**：9.7/8.4 改为跟踪 9.7.4.1 / 8.4.13.1；新增 MySQL 26.10.0.1（菜单 9，Innovation，仅二进制，非 LTS）。（8caf6db）

- **PostgreSQL 19**：`pgsql19_ver=19.0`，默认选项改为 19，保留 18/17/16。（4a3b28f）

- **PHP 8.6 扩展兼容**：memcached 3.4.0 应用上游 PHP 8.6 兼容补丁；phpredis 在 PHP >= 8.6 使用 6.4.0RC3，PHP < 8.6 仍用稳定版 6.3.0。（a1a476b/4ae6aab/01efbbd）

- **依赖版本感知重编**：curl、freetype、libargon2、libsodium、libzip、OpenSSL、jemalloc、tcmalloc 及 LuaJIT / lua-resty-core / lua-resty-lrucache / lua-cjson 按 `versions.txt` 版本戳重编；ImageMagick 版本变化自动重编；`upgrade.sh --php` 构建前自动更新 OpenSSL/PHP 依赖。（bfcc61c/6c39717/c5906a8/57aa4a0）

- **Nginx PGP key**：新增 Roman Arutyunyan 签名密钥。（7b23818）

### 修复

- **反向代理加固**：upstream host 白名单与端口归一化；证书/key 同时备份恢复；add/update/delete 在 `nginx -t`、reload、metadata 失败时回滚；拒绝覆盖非托管 vhost；4xx/5xx 视为可达；DNS-01 保留 email；Lua 模块每 worker 缓存；body 覆盖 `+json`/`+xml`/SVG 并跳过 SSE；HTTPS verify 要求 CA 包；`test` 输出状态码/响应头/body。（15077dc）

- **PHP 升级 opcache / ImageMagick**：跨 minor 升级同步 opcache ini；ImageMagick 版本不一致时重编；tarball 保存名修正。（57aa4a0/a88e8dc）

- **phpredis 下载**：始终下载 6.3.0 与 6.4.0RC3，缺失时自动补下载，避免选到 RC 但 tarball 不存在。（01efbbd）

- **升级重建决策**：抽取 `upgrade_build_now`，统一 Nginx/Tengine/OpenResty 同版本重编提示。（a805e05）

### 变更

- **组件版本**：nginx 1.30.8→1.30.9；OpenSSL 3.5.9→3.5.10；curl 8.23.0→8.24.0；PCRE2 10.49→10.50；PHP 8.3.37→8.3.38、8.4.28→8.4.29、8.5.13→8.5.14；swoole 6.3.0→6.3.2；phalcon 5.24.1→5.24.2；Redis 8.12.0→8.12.2；memcached 1.6.46→1.6.47；PECL MongoDB 2.5.10→2.6.0；ImageMagick 7.1.2-13→7.1.2-38；MySQL 9.7→9.7.4.1、8.4→8.4.13.1。

## [1.7.10] - 2026-12-03

本版汇总 v1.7.9 之后的全部改动。纯 release housekeeping（`chore(release):`、校验和记录、**组件版本 bump**——nginx 1.30.8 / OpenResty 1.31.9.1 / OpenSSL 3.5.10 / Redis 8.12.0 / memcached 1.6.46 / PECL MongoDB 2.5.10 / phalcon 5.24.1 / swoole 6.3.0 等 `versions.txt` 调整）不在此列。

### 新增

- **独立反向代理管理**（`reverse_proxy.sh` + `include/reverse_proxy.sh` + `docs/reverse_proxy.md`）：standalone reverse proxy manager；server/header rewriting；probe；保留 update fields；加固运行时路径；文档。（8806082/6e51769/335cabe/4dfb928）

- **版本 bump 与校验和 pin 联动**：`update_versions.sh --apply --checksums` 在应用小版本更新后跑 `update_checksums.sh` 重新 pin `component_checksums.txt`（`COMPONENTS` 从 `versions.txt` 派生；`update_checksums.sh --check` 可只核漂移；**未联动会让 repo-pinned 校验静默退回上游**）；否则输出提示。（e6f06f5）

- **同版本重编**：`upgrade.sh --nginx/--tengine/--openresty` 同版本时 `[y/N] Recompile … anyway?`（`build_now`；**同版本 ≠ 无变化**，bump 的 `openssl_ver`/`pcre_ver`/`lua_*` 也要重编；非交互 `*_flag=y` 保留；`build_now` 对称三者）。（71c8b74/e6f06f5）

- **重建完整性加固**：rebuild 用 `download_openssl`（官方源 + `verify_sha256` pinned→上游 `.sha256`→`die_hard`；`VERIFY_CHECKSUM=no`；自带 `local VERIFY_CHECKSUM=…yes` 不依赖 caller）；**nginx `.asc` PGP**（repo `keys/*.asc` 含 `nginx.skandaurov.asc`；gpg-missing skip；`VERIFY_CHECKSUM=no`）；`pcre`/`lua` 重建源仍 `Download_src`（见"未覆盖"）。（e6f06f5/31d8c4c）

- **China 模式下载**：GitHub 归档走 codeload；跳过不提供该包的 China mirror。（f23ec10/494fe80）

### 修复

- **校验和**：`update_checksums.sh` nginx 从 nginx.org 取 + **拒绝错误页下载**（867a63c）；`nginx-1.30.8.tar.gz` 命名对齐；`component_checksums.txt` 重新 pin（含 `openssl-3.5.10` 等）；**`download_openssl` 默认 `VERIFY_CHECKSUM=yes`**（此前 `verify_sha256` 读未设 `VERIFY_CHECKSUM`→静默不验证）（31d8c4c）。
- **`memcached` 输出对齐**：`update_versions.sh` memcached 应用 `sed` 却不打印 `✏️ 已更新 memcached_ver=`；已补齐。（e6f06f5）
- **反向代理** 系列修复（header rewriting / probe / preserve update fields / hardening）。
- **tarball 完整性** `gzip -t` + 损坏重下 + 解压/挪动 guard。

### 安全

- **`VERIFY_CHECKSUM`**：`check_download` 校验和 `VERIFY_CHECKSUM=yes` + `die_hard` + **pinned-first→上游→`die_hard`→拒绝加速器+加速器自比**；`download_openssl` 自包含默认 + `VERIFY_CHECKSUM=no` 唯一逃生；nginx PGP；`update_checksums.sh` repo 锚定不与加速器同源 + `--check`。

### 变更

- **`nothing rebuilt`/same-version-stop `exit`→`exit 1`**（原裸 `exit`→`echo`→码 0，对 `&&`/CI 不可见）。（e6f06f5）
- **`read`→`read -r`**（`include/upgrade_web.sh`；仓库 `.shellcheckrc` 已 triage SC2162）。（e6f06f5）
- `update_versions.sh` 参数改**全参扫描**（`--apply`+`--checksums`；原 `$1`→超集）。（e6f06f5）

### 诚实边界 / 未覆盖

- **未**真实 `upgrade.sh` rebuild（联网下载+编译+reload+FPM/lua/openssl）；**未**真实 `update_checksums.sh` 全 re-pin（联网下每个组件）；**未**live gpg keyring。
- **`pcre2_ver`/`lua_*`/`luajit2`/`brotli` 等重建源尚未 `verify_sha256`**（openssl+nginx 已；各上游 `.sha256` 可用性不一）；**`Upgrade_Tengine`/`Upgrade_OpenResty` 尚未 PGP**；**通用 `VERIFY_CHECKSUM` not-pinned→allowed**；`Upgrade_*` 三份重复未抽 shared helper。
- `md5sum.txt`/`sha256sum.txt` 是 **release-time `lnmp.tar.gz` 包校验**（非 per-component，由 `release.yml` 维护，不手改）。

## [1.7.9] - 2026-11-20

### Fixed

- **Web-server upgrades no longer fail at `init_by_lua` with
  `module 'resty.core' not found`.** Older Nginx/Tengine builds without
  LuaJIT shipped a `nginx.conf` with no `lua_package_path`; the upgrade added
  the Lua modules but not the path, so the new master died and the hot swap
  rolled back. The upgrade now injects `lua_package_path`/`lua_package_cpath`
  into the installed config when they are absent (Nginx, Tengine, OpenResty).

- **PHP minor-version upgrades are supported (for example 8.4 → 8.5).**
  `upgrade.sh --php` previously rejected anything outside the installed
  `8.4.xx` series after a backup had already been created. It now accepts any
  patch in the supported 8.3/8.4/8.5 window, backs up only after validation,
  rebuilds PECL extensions on a minor bump (the extension ABI changes), and
  detects the installed extension set from `php.d` because `options.conf` does
  not persist the install-time `--php_extensions` choice.

- **PHP upgrades tolerate a broken old `php` binary.** If a library under the
  old PHP was upgraded out from under it (`libzip.so.4` → `libzip.so.5`),
  `php -i` failed, leaving an empty configure command and a misleading
  `No targets specified and no makefile found`. The upgrade now falls back to
  `php-config --configure-options` (a shell script) for the original configure
  options.

- **PHP builds no longer fail on hosts with a stale GNU libiconv header.**
  Older LNMP releases installed GNU libiconv into `/usr/local`; its
  `iconv.h` shadows glibc's and maps `iconv_open` to `libiconv_open`, while
  PHP is configured for glibc iconv, so bundled libgd failed with undefined
  `libiconv_*` references. The header is temporarily hidden for the PHP build
  and restored afterward, including on failure.

- **Database upgrades do not ask for the root password repeatedly.** An empty
  `dbrootpwd` made the `mysql` client open its own interactive
  `Enter password:` prompt; the script could not capture it and never
  persisted it, so `mysqldump` and later steps asked again. The upgrade now
  prompts explicitly when the stored password is empty and writes the verified
  value back to `options.conf`.

- **Legacy `--with-pcre=../pcre-*` configure arguments are rewritten to
  PCRE2** during Nginx/Tengine upgrades, matching the PCRE2 build used since
  1.7.6.

### Changed

- **Component updates:** nghttp2 1.59.0 → 1.71.0 and libzip 1.11.4 → 1.12.1
  are now tracked by `update_versions.sh`; PHP 8.3.36 → 8.3.37,
  8.4.27 → 8.4.28, 8.5.12 → 8.5.13.

- **The database upgrade prompt defaults to the latest patch release for the
  installed major.minor series from `versions.txt`** (for example 10.11.14 →
  default 10.11.20) instead of merely echoing the installed version.
  Cross-series database upgrades remain manual.

## [1.7.8] - 2026-11-19

### Fixed

- **Nginx 1.30.6 → 1.30.7 fixes several security issues.** The stable
  release carries eight security fixes: a `try_files` + `alias` buffer
  overflow (CVE-2026-125283), an HTTP/2 flow-control window overflow
  (CVE-2026-123007), HTTP/2 and HTTP/3 use-after-free conditions when
  `worker_connections` is exhausted (CVE-2026-123633, CVE-2026-121810), a
  `resolver` use-after-free with simultaneous subrequest resolution
  (CVE-2026-123634), a mail-proxy use-after-free (CVE-2026-113425), a
  stream-module client-certificate verification issue that can select the
  default server instead of the SNI-matched one (CVE-2026-120967), a
  `ngx_stream_ssl_preread_module` ClientHello parsing difference that can
  bypass security restrictions (CVE-2026-123640), and an SSL request-body
  endless-loop condition (CVE-2026-118899). Existing hosts should upgrade
  with `./upgrade.sh --nginx` (or the matching web-server upgrade path).

### Changed

- **Bundled CA bundle refreshed** to Mozilla's 2026-10-20 set (118 roots,
  `src/cacert.pem`). The installer ships this file and reuses it when present,
  so the bundled copy never refreshed itself on new installs, and OpenSSL-based
  builds (`/usr/local/openssl/cert.pem`) inherited the old roots. Existing
  hosts can refresh their copies with `./upgrade.sh --cacert`.

- **Component updates:** OpenResty 1.31.1.1 → 1.31.8.1; MariaDB 12.3.3 →
  12.3.4, 11.8.9 → 11.8.10, 11.4.13 → 11.4.14, 10.11.19 → 10.11.20;
  PostgreSQL 16.15 → 16.16, 17.11 → 17.12, 18.6 → 18.7; LuaJIT
  2.1-20261023 → 2.1-20261117; Redis 8.10.2 → 8.10.3; pecl-mongodb 2.5.5 →
  2.5.7; pecl-swoole 6.2.3 → 6.2.6; and the OpenResty Lua pair
  lua-nginx-module 0.10.32rc7 → 0.10.32rc8 with lua-resty-core
  0.1.35rc2 → 0.1.35rc3. `component_checksums.txt` was refreshed to match.

## [1.7.7] - 2026-10-24

### Fixed

- **`download_sources.sh` downloads non-GitHub components again.** The only
  general-purpose `wget` call was guarded by
  `[ ! -s "$part" ] && [ $wget_rc -ne 0 ]`. `wget_rc` starts at 0, and a
  non-GitHub URL never enters the pinned-address branch that could change it,
  so the guard was false and wget was never run: nginx, PHP, MariaDB, Node.js,
  OpenResty and every other non-GitHub component "failed" with
  `(wget exit code: 0)` without a single request being made (regression from
  9178bb1). Whether to download now depends only on whether the file is
  already present, and the error message distinguishes "no data received"
  from "partial data kept for resume".

- **A China mirror miss no longer aborts the install.** OpenResty was pinned to
  a Tsinghua URL that does not exist (`/openresty/<ver>.tar.gz` is not mirrored;
  the directory only redirects to a yum repository), with no official fallback,
  so a mainland install could not get past the download step. OpenResty now
  uses the official source, and MariaDB/Node.js — whose mirrors do exist but
  lag behind new releases — keep the official URL as an automatic fallback.
  The new `set_src_url` records that fallback, so a mirror miss degrades to a
  slower download instead of a failed install.

- **Overseas downloads no longer take the mainland detour.** The pinned-IP and
  accelerator machinery was tried first for every GitHub file regardless of
  location: extra DNS/DoH probes, a speed sample and a range-request fan-out on
  a network where plain GitHub is faster, and a detour that can break downloads
  on a host behind a proxy. `gh_direct_preferred` now decides the order from
  the detected country: mainland prefers pinned/accelerator, overseas downloads
  directly and uses the pinned address only as a rescue after the direct path
  fails. An unknown location keeps the mainland-safe default, and
  `GH_DIRECT_ENABLED` still forces either behaviour. MariaDB binary downloads
  follow the same rule, and the MySQL mirror fallback now uses the
  `Downloads` path (lowercase `downloads` exists on no mirror).

- **Ubuntu dependency install no longer aborts on a mirror index republish.**
  `apt-get update` fails with "Hash Sum mismatch" when the mirror republishes
  the release file (InRelease) and the Packages indexes it signs in separate
  publication waves — the client fetches the two from different waves. A
  plain re-run never recovers: apt keeps the InRelease it already fetched, so
  it keeps signing the new indexes against the stale release. The installer
  now retries (up to 3 attempts, 30 s apart) and wipes `/var/lib/apt/lists`
  before each retry so the release and its indexes are re-fetched from the
  same wave, on both the Ubuntu dependency path and the PostgreSQL apt path.

- **A downloaded archive with a mismatched top-level directory no longer reaches
  the build step.** `Download_src` re-packed fallback-sourced archives (GitHub
  auto-tag archives unpack to `<repo>-<tag>`, not the release dir) on the wget
  path only; the pinned-address path and the cache-hit path returned the file
  without alignment. With savannah unreachable, a complete GitHub fallback
  archive for freetype (`freetype-VER-2-15-0/`) then failed the PHP
  dependency build with `extraction of freetype-2.15.0.tar.gz did not
  produce freetype-2.15.0/`. All three paths now align the archive; the
  cache path repairs an un-aligned file already in `src/` in place, a failed
  alignment discards the file instead of claiming success, and the
  `enter_src_dir` error now names the directory the archive actually
  produces plus a one-line remedy (rename, or delete and re-download).

- **Corrected the 1.7.6 release notes.** They described `sysv-rc` as an install
  blocker — "does not exist in any supported distribution" — which is false:
  the package is shipped by Debian 12 and 13 (`3.06-4`, `3.14-4`, arch `all`)
  and only ever appeared in `installDepsDebian`'s list, so it installed fine.
  The genuine blocker in that release was the OpenSSL mirror 404 with no
  official-source fallback. The GitHub Release body and the `[1.7.6]`
  CHANGELOG entry have both been corrected; two other claims were checked at
  the same standard and withdrawn (`_url_speed_curl` did not exist in v1.7.5
  at all, so nothing could call it undefined).

### Added

- **Static check #13**: `sysv-rc` must stay out of BOTH dependency lists, and
  each function's `pkgCommon` must stay where the guard reads it. v1.7.6
  removed the package but took its guard with it, and the guard that existed
  was watching the wrong variable — it asserted absence from the Ubuntu list
  while the entry sat in `installDepsDebian`'s, so it could never have fired.
  The check also fails itself when either function's `pkgCommon` is renamed or
  dropped, which is the only way it could otherwise go quietly inert (verified
  against four mutations: package reintroduced in either list, and `pkgCommon`
  renamed in either function).

## [1.7.6] - 2026-09-30

Two waves of work merged since v1.7.5. The headline is that **v1.7.5 could not
complete an install on a host using a China mirror**: the OpenSSL tarball was
requested from a mirror that does not carry upstream OpenSSL releases (that URL
404s), and `_dl` cleared `src_url_fallback`, so the 404 had nowhere to go but
`die_hard` and the `|| exit 1` that followed. Virtual-host management accounts
for 44% of the diff.

### Fixed

*Install and download, merged 2026-09-24/25:*

- **The OpenSSL download could only fail behind a China mirror.** The `_dl`
  call passed `${MIRROR_BASE_URL}/openssl/source/openssl-${openssl_ver}.tar.gz`,
  but the major China mirrors do not carry upstream OpenSSL releases — the URL
  returns HTTP 404 — and `_dl` set `src_url_fallback=""`, so there was no
  official-source retry before `die_hard` took the `|| exit 1` with it. OpenSSL
  is now official-source-only, and `_dl` records the official URL as a fallback
  so a mirror failure retries upstream instead of aborting the run.
- **The GitHub fallback path did not work from behind the GFW.** Five call
  sites fetched `raw.githubusercontent.com` / `github.com` bare, with no
  accelerator behind them: `install.sh --md5sum`'s md5 + sha256 lookups,
  `include/upgrade_script.sh`'s checksum fetch and tarball download, and
  `backup_setup.sh`'s qshell and dbxcli downloads. All five now go through
  `GITHUB_ACCELERATOR_URL` — official source first, accelerator only after it
  fails, so nothing changes for a host that can already reach GitHub.
- **Fallback downloads skipped integrity verification.** A package obtained
  from a mirror or the accelerator was unpacked and built without being
  checked, so the fallback was also the weakest link. Fallback downloads are
  verified like any other.
- **Archives fetched from GitHub unpacked into the wrong directory.** A
  GitHub auto-tag archive expands to `<repo>-<tag>`, not the release
  directory the build step expects, so a fallback-sourced source tree was
  invisible to `make`. `align_archive_top_dir()` repacks it before unpacking.
- **A mirror 404 was not treated as a failure**, so a 404 could be recorded as
  a completed download.
- **A redundant dependency was dropped**: `sysv-rc` is gone from
  `installDepsDebian`'s `pkgCommon`. It installed fine — the package exists in
  Debian 12 and 13 (`3.06-4`, `3.14-4`, arch `all`) and only ever appeared in
  the Debian list, which is the only one that ran it — so this is a cleanup,
  not a fix: `update-rc.d` already comes from `init-system-helpers`
  (`priority: required`). See the Changed entry for the guard that was
  supposed to be watching it.

*Virtual host management, 14 commits merged 2026-09-26 (+325/-114, 44% of
this release's diff):*

- **Let's Encrypt had four consecutive defects on the failure path.** The
  pre-flight check only warned and let the run continue; the post-failure
  cleanup covered some intermediate steps but not all, so a failed issuance
  left partial state behind; and the install-cert guards were broken at
  runtime. All three are fixed — a failed pre-flight now stops the run instead
  of warning past it.
- **A failed or deleted vhost could take down unrelated sites.** The shared
  rewrite templates under `conf/rewrite/` were removed along with the vhost,
  so every other site referencing that template started returning 500. They
  are no longer deleted on failure or on delete.
- **`ssl_stapling` was enabled unconditionally**, including for certificates
  with no OCSP responder of their own, where it slows the handshake and can
  fail it. It is now gated on the certificate's own responder.
- **A stale `https-redirect` block broke SSL vhost creation** — it referenced
  state that no longer existed at that point in the generated config. Dropped.
- **`acme-challenge` was caught by the HTTPS redirect**, so certificate
  renewal was blocked by the site's own 301. Exempted.
- **VeryNginx's injection was incomplete for proxied vhosts** — the
  `$vn_proxy_*` variables and the `@vn_proxy` location were missing, so a
  reverse-proxied site under WAF could not route. Both are now emitted.
- **Proxied vhost configs carried duplicate redirect and anti-hotlinking
  blocks.** Removed.
- **The magento2 rewrite branch used positional `sed` insertions** that broke
  when anything above them shifted. It now anchors on template markers.
- `https_flag` redirect insertions are now verified to have landed instead of
  being assumed to have.
- Domain extraction accepts arbitrary indentation, quotes and trailing
  comments; `Del_NGX_Vhost` reports the canonical path; proxied vhost deletion
  and its domain list were fixed.
- **CRLF line endings silently broke version loading.** A `download_sources.sh`
  or `vhost.sh` carrying CRLF made `load_versions` parse to empty values, so
  version numbers resolved to nothing. Line endings are normalised to LF, a
  static guard rejects a regression, and `.gitattributes` now pins
  `*.sh text eol=lf` so the editor cannot reintroduce it.

*Install, upgrade and backup correctness, merged earlier in this cycle:*

- **README documented the wrong database options in three places** — the
  component list was missing MySQL 9.7 and MariaDB 12.3, the `db_option`
  mapping had drifted from the actual menu, and the troubleshooting examples
  sent `--db_option 1` to MySQL 8.4 when the menu puts MySQL 9.7 there (and
  `--db_option 7` to MariaDB 10.11 under a MariaDB 8.0 label). All three are
  now derived from `install.sh`, and a new static check fails the build if
  they ever drift again.
- **`die_hard` killed the shell with `kill -9 $$`**, which aborted before any
  `EXIT` trap could run — so a failed install left its temporary directory and
  its decrypted-plaintext-password file behind. It now `exit 1`, preserving
  the caller's traps.
- **`trap ... EXIT` handlers built with SC2064 double quotes** expanded the
  paths at registration time rather than at exit, so a changed working
  directory sent the cleanup to the wrong place (3 sites in `backup_setup.sh`).
- **Unquoted `rm -rf` on the boost source directory** in the MySQL/MariaDB
  source-build path — now quoted both ways, with a guard so an empty boost
  version can never degrade into a bare `rm -rf boost_`.
- **`pkill -f` with a substring pattern** in the fail2ban teardown could match
  unrelated processes; switched to `pkill -x`.
- **`check_installed` was defined twice with opposite argument orders** — once
  in `include/common.sh`, once in `upgrade.sh`. Which one ran depended purely
  on which file was sourced last. The `upgrade.sh` copy is now
  `upgrade_target_installed`.
- **Dead `gcc < 5 -> redis_ver=6.2.14` branch** in `check_os.sh`: unreachable,
  since the OS gate only admits Debian 12/13 and Ubuntu 24.04/26.04 (gcc
  12/14/13/15), and it was a second, silently-diverging source of truth for a
  version `versions.txt` owns. Removed along with its `gcc` probe.
- **Four `eval`s removed** where plain assignment or a function call suffices:
  `update_versions.sh` (4 sites — variable reads now use `${!varname}`, and the
  sort command is chosen from a `case` whitelist), `install_db_common`'s
  `init_cmd` (now a real function callback, matching the two other callbacks in
  its own signature), and `vhost.sh`'s DNS API parameters (parsed and exported
  as one quoted word instead of `eval`'d).
- **Entrypoint scripts exited non-zero on success** where a bare `trap`/`popd`
  was the last statement.
- **PostgreSQL databases were never backed up.** `tools/db_bk.sh` only ever
  asked MySQL, and `db_install_dir` is never assigned on a PostgreSQL-only
  host (`include/check_dir.sh` derives it from the MySQL/MariaDB tree alone),
  so the existence probe ran against `/bin/mysql`, logged `[dbname] not exist`
  and set `backup_failed=1` — every scheduled run failed while backing up
  nothing. The engine is now chosen by a `detect_backup_engine` helper, and
  PostgreSQL is dumped with `pg_dump` over `127.0.0.1`, because `pg_hba.conf`
  runs both `local` and host lines in md5 mode and this script is root rather
  than the `postgres` role. The `-- Dump completed` truncation guard remains
  MySQL/MariaDB-only by design: `pg_dump` emits no footer, but its non-zero
  exit already rejects a full disk or a killed run. Adds 8 offline tests for
  the probe (123 → 131).
- **`upgrade.sh --db` claimed no database was installed on a PostgreSQL host.**
  `Upgrade_DB` probed `${db_install_dir}/bin/mysql`, which is never assigned on
  such a host, so a perfectly working PostgreSQL reported "MySQL/MariaDB is not
  installed on your system!" — indistinguishable from a box with nothing
  installed, and with no hint that PostgreSQL had been found but is
  unsupported. It now detects PostgreSQL first, names the running version, and
  points at `pg_dumpall` plus `pg_upgrade` / `pg_upgradecluster`. The upgrade
  itself is not implemented and is recorded under the README's roadmap. Adds 4
  offline tests (131 → 135).
- **Offline pre-downloads missed several installable database versions.**
  `sources.conf` carried `mariadb123`/`mariadb118` but nothing for MariaDB 11.4
  or 10.11, `mysql-src` was pinned to 9.7, and a single `postgresql` key
  resolved to `pgsql18_ver` — so `--db_option 6/7`, a source build of MySQL
  8.4/8.0 (`--dbinstallmethod 2`), and `--pgsql_ver` 17/16 all had nothing to
  pre-download and an offline install died on a missing source.
  `sources.conf` and `get_version` now agree on every version `install.sh` can
  choose, guarded by an 18-case matrix test (135 → 153).
- **`upgrade.sh` never validated the database or phpMyAdmin version it was
  given.** Each option's parser test is a *prefix* match
  (`^[0-9]+\.[0-9]+\.[0-9]+`, no trailing anchor), so `--db 8.4.3.1` is
  accepted by the parser and only `validate_version`'s anchored pattern can
  reject it — but `NEW_db_ver` and `NEW_phpmyadmin_ver` were never passed to
  it, while the other six parsed versions were. A malformed database version
  therefore reached the upgrade untouched (`--nginx 1.28.2.1` was correctly
  refused by the same layer). Both are now validated, and an 8-case guard
  asserts the invariant for every variable the parser fills from `$2`,
  leaving the two literal `=latest` assignments correctly exempt
  (153 → 161).
- **`download_common` contained no database.** `--common` is what
  `include/download.sh` tells you to run when a download fails, and it is
  advertised as "commonly used components", yet it held 22 web-side entries
  and not one database — so following that hint after a failed database
  download still left you unable to install the M in LNMP. It now carries the
  installer's default (`mysql97`, `db_option 1`); every other version stays a
  named download away. Two offline tests assert that the list resolves
  against `sources.conf` and that a database is present (161 → 163).
- **`install.sh --help` advertised a value the parser would refuse.**
  `--mphp_ver` rendered as `[83~5]`: the echo interpolated `PHP_MINOR_MIN`
  and `PHP_MINOR_MAX` with no second leading `8`, so the range read 83~5
  instead of 83~85 — and the parser's own rejection message repeated the
  typo ("Please only input number 83~5") while it accepts 83/84/85 (the
  test is `^8[3-5]$`, and `mphp_ver` is the install-dir suffix, e.g.
  `php84`). The help text also omitted `-V` and `-h|--help`, both accepted
  by the parser, so the help flag could not be discovered from `--help`
  itself.

### Changed

- **The `sysv-rc` static guard was removed along with the package, and it had
  been checking the wrong list.** The guard asserted the package was absent
  from `ubuntu_pkgs`; the entry it was written to police actually lived in
  `installDepsDebian`'s `pkgCommon`, so the guard could not have fired on it.
  The package is now gone from the tree, which left the guard with nothing to
  assert, so it was dropped rather than re-pointed. Nothing currently prevents
  `sysv-rc` being re-added — harmless while it stays in the Debian list, but a
  guard that watches the wrong variable is the actual defect here and is
  tracked separately.
- **shellcheck `warning` level is now a CI gate**, not advisory (28 findings →
  0). `info` level (252 findings) remains advisory so it can be burned down
  without blocking releases. The gate runs at `-S warning`.
- **`tools/mabs.sh`'s `eval set -- "$TEMP"` is kept and documented** — it is
  GNU getopt's own documented idiom, and the only way to get long options into
  positional parameters in bash. The quoting getopt emits is what makes it
  safe; a comment now records why it is the last `eval` in the tree.

### Added

- **Four GitHub-accelerator knobs in `options.conf`**:
  `GITHUB_ACCELERATOR_URL` (the fallback itself), plus
  `GITHUB_SPEED_MIN_KBPS`, `GITHUB_SPEED_TEST_SECONDS` and
  `GITHUB_SPEED_SAMPLE_BYTES` governing a new speed probe
  (`_url_speed_curl` in `download_sources.sh`, introduced together with its
  two call sites) that decides whether the accelerator is worth switching to.
  None of the four is documented in the README's mirror section yet.
- **Static check #12**: README's database documentation (component list,
  `db_option` mapping, example-command comments) must match the `install.sh`
  menu. Verified against four mutations of the historical bugs.
- **60 offline tests** (63 → 123) covering `db-common`, `php-common` and the
  `upgrade_*` chains — including the newly-added init callbacks, the boost
  cleanup guard, and both rollback paths' reversibility.
- **PHP and Redis upgrade chains** in the container upgrade smoke test
  (`upgrade.sh --php` / `--redis`), gated behind `UPGRADE_SMOKE_PHP` /
  `UPGRADE_SMOKE_REDIS` (default on), with the job timeout raised 120 → 240
  minutes to accommodate PHP's mandatory source recompile.
- Project governance docs: `CHANGELOG.md`, `CONTRIBUTING.md`, `SECURITY.md`
  and GitHub issue templates.
- **Complete `install.sh` parameter table in the README** — all 23 options the
  parser accepts, with their value ranges, defaults and per-option semantics
  (`--md5sum` verifies the installer script itself against upstream
  `md5sum.txt`, `--mphp_ver` takes `83`/`84`/`85`, `--dbrootpwd` feeds both
  the MySQL and the PostgreSQL superuser). The README previously showed a
  single example invocation, and 15 of those 23 options appeared nowhere in
  it — including `--help`.
- **CLI surface guard**: the `install.sh` parser, its `--help` text and the
  new README parameter table are asserted to list the same options, in both
  directions — `--help` used to omit `-V`/`-h`, and the help text advertised
  a `--mphp_ver` range the parser refuses (163 → 166).

## [1.7.5] - 2026-09-19

### Fixed

- Successful runs of `vhost.sh`, `uninstall.sh`, `pureftpd_vhost.sh` and
  `upgrade.sh` exited 1.
- **PGP verification was effectively a no-op** — it now matches the install
  path's behaviour. Upstream PGP keys are bundled so signature checks are real.
- `'cannot extract checksum'` was treated as a download passing.
- `disable_functions` shipped in a state that broke Composer and Laravel out of
  the box (`proc_open`, `symlink` and friends were disabled).
- `update_versions.sh`: `check_latest` defaulted to the first match rather than
  the version maximum.
- Health check reported a stale DB password as "connection failed", and failed
  on remote-only backups whose local artefact legitimately did not exist.
- Dropped `mhash` from the PHP build — emulated since PHP 7.4 and unbuildable
  under GCC 15.

### Added

- Health check: backup freshness and secret-file permission checks.
- Smoke test now covers the vhost lifecycle, backup roundtrip and Composer.

## [1.7.4] - 2026-09-18

### Fixed

- `check_system_resources` was never invoked before downloading.
- Mirror selection: `OUTIP_STATE == 'China'` was dead code, so the China mirror
  was never applied.
- MySQL/MariaDB source builds mishandled boost.
- `wget` failures in `verify_md5_with_retry` were not surfaced; archive
  integrity was only probed on cached re-entry, not first download.
- A bare `clear` with no `TERM` in all entry scripts.
- `upgrade_db` issued redundant `mysql_upgrade` calls.

### Changed

- phpMyAdmin upgrades are now reversible; `make install` errors are surfaced
  rather than swallowed.

## [1.7.3] - 2026-09-16

### Fixed

- Services are stopped before their binary is replaced, and `install`/`cp`
  failures are guarded.
- `upgrade_php`: `svc_stop` failure was unguarded and rollback was not
  reversible.
- `upgrade_web`: `ETXTBSY` when replacing a running Nginx binary.
- `update_versions.sh`: a downgrade was misreported as a major update, and rc
  builds were compared incorrectly.
- Backups were accepted as "restorable" on being merely non-empty.

### Added

- **Auto-rollback of a failed in-place DB upgrade.**
- One-click release workflow; `--md5sum` now also verifies sha256.
- actionlint on workflow files, plus an advisory shellcheck-warning ratchet.

## [1.7.2] - 2026-09-15

### Fixed

- **Detection of WSL2 kernels** (the previous field-split only matched WSL1).
- Non-numeric `ssh_port` input was accepted.
- Probe pages (`xprober`, `ocp`, `phpinfo`, `apc`) were reachable from
  anywhere; now localhost-only.
- Nginx was built with `-march=native`, producing binaries that could crash on
  a different CPU; now a portable `Release` build.
- Node checksum mismatch was non-fatal.
- A failed rebuild deleted the existing web installation.
- `run_step` ran every step in a subshell, silently losing variable
  assignments.

### Added

- **Support-policy gate**: releases older than Debian 12 / Ubuntu 24.04 are
  refused, with a decision table pinning the behaviour.
- Weekly CI smoke rotated across the supported distros, and a weekly
  version-bump PR.
- The L2 smoke layer (install → idempotent re-run → uninstall) running under a
  booted systemd image.

## [1.7.1] - 2026-09-10

The hardening release. Source builds previously ignored failures across the
board, and several paths reported success regardless of outcome.

### Fixed

- **Source builds ignored every failure** (`tar`, `cmake`, `configure`, `make`,
  `make install`); a failed build now aborts.
- **Installs reported "Congratulations" after a component failure.**
- A `Type=simple` unit that died immediately was still reported as started.
- `run_step` lost variable assignments (subshell).
- PostgreSQL was silently skipped in non-interactive installs, and its APT
  chain was broken with a password-after-md5 deadlock.
- The extension uninstall loop started at the wrong field and was a no-op for
  12 of 13 extensions.
- `disable_functions` broke Composer and Laravel by default.
- `vhost` deletion could wipe every site under `wwwroot`.
- Password validation/escaping flaws: `escape_password` did not escape `&`,
  `--dbrootpwd` was unvalidated, `reset_db_root_password` desynced
  `options.conf`, and the root password was unquoted in every `mysql`
  invocation.
- `sort -V` ranked rc builds above stable, so the Lua group always looked
  up-to-date; RC/Preview releases masqueraded as stable (PCRE2, MariaDB).
- Backup retention matched only one exact date and failures were silent;
  `db_bk.sh` used two separate `date` calls so `.sql` and `.tgz` could get
  different names.
- `health_check` always exited 0 even when checks failed.
- `upgrade.sh --script` corrupted passwords containing `&`/`|`.
- Removing one component deleted every PATH entry.

### Added

- **CI + shellcheck + static anti-regression checks + offline logic tests** —
  the test infrastructure the project is still extended by today.

## [1.7.0] - 2026-08-15

### Added

- MySQL 9.7 and MariaDB 12.3, with the database menu rearranged.
- `lua-cjson` built alongside Nginx and tracked by `update_versions.sh`.
- GeoIP2/MaxMind DB support (`libmaxminddb-dev`).
- VeryNginx WAF auto-included in new vhosts.

### Fixed

- PGP signature verification silently bypassed on missing `gpg`, failed
  verification, or download failure.
- Checksum verification returned 0 on download failure and callers ignored it.
- `blowfish_secret` generation could produce an empty string.

## [1.6.6] - 2026-06-21

### Added

- Brotli auto-enabled in `nginx.conf` after an upgrade.

## [1.6.5] - 2026-06-20

### Changed

- Default memory allocator switched from tcmalloc to jemalloc.

[Unreleased]: https://github.com/nengfeng/lnmp/compare/v1.8.1...HEAD
[1.8.1]: https://github.com/nengfeng/lnmp/compare/v1.8.0...v1.8.1
[1.8.0]: https://github.com/nengfeng/lnmp/compare/v1.7.12...v1.8.0
[1.7.12]: https://github.com/nengfeng/lnmp/compare/v1.7.11...v1.7.12
[1.7.8]: https://github.com/nengfeng/lnmp/compare/v1.7.7...v1.7.8
[1.7.7]: https://github.com/nengfeng/lnmp/compare/v1.7.6...v1.7.7
[1.7.6]: https://github.com/nengfeng/lnmp/compare/v1.7.5...v1.7.6
[1.7.5]: https://github.com/nengfeng/lnmp/compare/v1.7.4...v1.7.5
[1.7.4]: https://github.com/nengfeng/lnmp/compare/v1.7.3...v1.7.4
[1.7.3]: https://github.com/nengfeng/lnmp/compare/v1.7.2...v1.7.3
[1.7.2]: https://github.com/nengfeng/lnmp/compare/v1.7.1...v1.7.2
[1.7.1]: https://github.com/nengfeng/lnmp/compare/v1.7.0...v1.7.1
[1.7.0]: https://github.com/nengfeng/lnmp/compare/v1.6.6...v1.7.0
[1.6.6]: https://github.com/nengfeng/lnmp/compare/v1.6.5...v1.6.6
[1.6.5]: https://github.com/nengfeng/lnmp/releases/tag/v1.6.5
