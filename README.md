# LNMP 一键安装脚本

适用于 Debian/Ubuntu 的 LNMP (Linux + Nginx + MySQL/MariaDB + PHP) 一键安装脚本。

## 支持的组件

### Web 服务器
- Nginx / Tengine / OpenResty
- 自动配置 HTTPS (Let's Encrypt / 自签名 / 自定义证书)
- 支持 TLS 1.2/1.3、HTTP/2、OCSP Stapling、HSTS Preload

### 数据库
- MySQL 8.0 / 8.4 / 9.7 / 26.10（26.10 为 Innovation 测试版，非 LTS，仅支持二进制安装）
- MariaDB 10.11 / 11.4 / 11.8 / 12.3
- PostgreSQL 16 / 17 / 18 / 19

### PHP
- PHP 8.3 / 8.4 / 8.5 / 8.6 (支持多版本共存)
- 14 种 PHP 扩展 (ioncube、imagick、fileinfo、imap、ldap、phalcon、yaf、redis、memcached、memcache、mongodb、pgsql、swoole、xdebug)

> PHP 8.6 的 PECL redis 使用 `6.4.0RC3`（6.3.0 缺少 PHP 8.6 兼容修复）；PHP < 8.6 仍使用稳定版 6.3.0。

> **注意**: gmagick (GraphicsMagick PHP 扩展) 已于 v1.4.12 移除。该扩展自 2018 年起停止维护，所有版本均为 RC 候选版，从未发布稳定版。建议使用 imagick (ImageMagick PHP 扩展) 替代，imagick 仍在积极维护中。

### 其他服务
- Redis / Memcached / Pure-FTPd / phpMyAdmin / Node.js
- Fail2ban (安全防护) / Composer / VeryNginx (WAF，源码随仓库内置)
- 独立反向代理管理 (`reverse_proxy.sh`) / 备份与恢复 (`backup.sh`、`backup_setup.sh`、`restore.sh`) / 健康检查 (`health_check.sh`)

## 快速开始

### 1. 配置安装选项

```bash
vim options.conf
```

主要配置项：
- `nginx_option`: Web 服务器 (1=Nginx, 2=Tengine, 3=OpenResty)
- `db_option`: 数据库 (1=MySQL 9.7, 2=MySQL 8.4, 3=MySQL 8.0, 4=MariaDB 12.3, 5=MariaDB 11.8, 6=MariaDB 11.4, 7=MariaDB 10.11, 8=PostgreSQL, 9=MySQL 26.10 Innovation 测试版，仅二进制)
- `php_option`: PHP 版本 (1=8.3, 2=8.4, 3=8.5, 4=8.6)
- `allocator_option`: 内存分配器 (1=无, 2=tcmalloc, 3=jemalloc，默认 jemalloc)
- `server_scenario`: 服务器场景 (vps=资源受限, dedicated=独立服务器)
- `MIRROR_BASE_URL`: 下载镜像源 (默认清华镜像)

### 2. 预下载组件（推荐）

```bash
./download_sources.sh --common          # 自动检测 IP 选择镜像（含默认数据库 MySQL 9.7）
./download_sources.sh --china --common  # 强制国内镜像
./download_sources.sh --all             # 下载所有组件
./download_sources.sh mariadb118        # 单独下载指定版本的数据库
```

### 3. 执行安装

```bash
./install.sh
```

交互式安装或通过命令行参数指定选项：
```bash
./install.sh --nginx_option 1 --db_option 1 --php_option 3 --dbrootpwd "YourPassword"
```

### 4. install.sh 命令行参数

不带参数运行 `./install.sh` 进入交互式安装；无人值守安装使用下表参数，`bash install.sh --help` 打印同一份清单：

| 参数 | 取值 | 说明 |
|------|------|------|
| `--version, -v, -V` | - | 显示版本信息后退出 |
| `--help, -h` | - | 显示帮助后退出 |
| `--nginx_option` | `1-3` | Web 服务器：1=Nginx、2=Tengine、3=OpenResty |
| `--php_option` | `1-4` | PHP 版本：1=8.3、2=8.4、3=8.5、4=8.6 |
| `--mphp_ver` | `83`~`86` | 另装一个 PHP（83=8.3、84=8.4、85=8.5、86=8.6），装入 `${php_install_dir}` 拼上该值的目录，如 `php86` |
| `--mphp_addons` | - | 只为 `--mphp_ver` 那套并行 PHP 安装扩展 |
| `--phpcache_option` | `1-2` | opcode 缓存：1=opcache（默认）、2=APCu |
| `--php_extensions` | 扩展名列表 | 逗号或空格分隔，可选：ioncube、imagick、fileinfo、imap、ldap、phalcon、yaf、redis、memcached、memcache、mongodb、pgsql、swoole、xdebug |
| `--nodejs` | - | 安装 Node.js（已安装则跳过） |
| `--db_option` | `1-9` | 数据库，取值见上文「主要配置项」中的 `db_option` |
| `--dbrootpwd` | 密码 | 数据库超级密码，MySQL/MariaDB 的 `root` 与 PostgreSQL 的 `postgres` 共用；不可含 `+`、`\|`、`&` |
| `--dbinstallmethod` | `1-2` | MySQL/MariaDB 安装方式：1=二进制包（默认）、2=源码编译；ARM 上强制 2 |
| `--pgsqlinstallmethod` | `1-2` | PostgreSQL 安装方式：1=APT 源（默认）、2=源码编译 |
| `--pgsql_ver` | 版本号 | PostgreSQL 版本，默认取最新（19.x）；交互菜单给 19/18/17/16 |
| `--pureftpd` | - | 安装 Pure-FTPd |
| `--redis` | - | 安装 Redis |
| `--memcached` | - | 安装 Memcached |
| `--phpmyadmin` | - | 安装 phpMyAdmin |
| `--ssh_port` | 端口 | 设置 SSH 端口：22 或 1025~65534 |
| `--firewall` | - | 启用防火墙 |
| `--md5sum` | - | 校验安装脚本自身与上游 `md5sum.txt` 的 md5/sha256 |
| `--reboot` | - | 安装完成后重启服务器 |
| `--preflight` | - | 只校验本发行版能否满足安装依赖（APT 解析）即退出，不下载、不编译；会实际安装依赖包，供 CI / 试跑用 |

## 架构设计

### 目录结构

```
├── install.sh          # 主安装脚本
├── uninstall.sh        # 卸载脚本
├── upgrade.sh          # 组件/脚本升级脚本
├── download_sources.sh # 组件预下载 (镜像选择/校验)
├── update_versions.sh  # 组件版本检测与 versions.txt 更新
├── update_checksums.sh # 更新 component_checksums.txt 固定校验值
├── update_cacert.sh    # 检测/更新内置 CA 根证书 src/cacert.pem (SHA256 校验)
├── vhost.sh            # 虚拟主机管理 (支持 HTTPS)
├── reverse_proxy.sh    # 反向代理管理 (独立脚本，支持 header/body 改写)
├── addons.sh           # 附加组件 (Composer/Fail2ban/VeryNginx)
├── backup.sh           # 网站/数据库备份
├── backup_setup.sh     # 云存储/备份环境配置
├── restore.sh          # 从备份归档恢复数据库/网站/VeryNginx 配置
├── health_check.sh     # 安装后健康检查 (--fix 可自动尝试修复)
├── pureftpd_vhost.sh   # FTP 虚拟用户管理
├── reset_db_root_password.sh  # 数据库密码重置
│
├── include/            # 核心模块
│   ├── common.sh       # 通用抽象层 (服务管理/输入函数/镜像检测/日志轮转)
│   ├── components.sh   # 组件元数据目录 (目录/二进制/服务/标签/类型)
│   ├── options-validate.sh # options.conf 参数合法性校验 (安装/升级前置)
│   ├── version-utils.sh # 版本比较/更新分类共享 helper (update_versions)
│   ├── download_core.sh # 下载/传输/完整性共享原语
│   ├── check_download.sh # 下载管理 (镜像检测/校验码)
│   ├── gh_direct.sh    # GitHub 固定 IP 直连/测速/加速器选择
│   ├── ip_detect.sh    # IP 检测 (替代闭源 ois 二进制)
│   ├── ext-common.sh   # PHP 扩展统一注册表与安装/卸载
│   ├── db-common.sh    # MySQL/MariaDB 通用安装/配置/调优
│   ├── mysql.sh / mariadb.sh / postgresql.sh  # 各数据库安装函数
│   ├── php-common.sh / php.sh / mphp.sh       # PHP 编译/配置/FPM/多版本
│   ├── web-common.sh / web-build.sh           # Web 服务器与 Lua/brotli 构建
│   ├── init_common.sh  # Debian/Ubuntu 系统初始化
│   ├── phpmyadmin-common.sh  # phpMyAdmin 配置与权限
│   ├── verynginx.sh / verynginx_tool.py       # VeryNginx 生命周期与配置注入
│   ├── upgrade_*.sh    # 各组件及脚本自身升级
│   └── ...
│
├── config/             # 配置文件模板 (Nginx/PHP/数据库/反向代理)
├── systemd/            # systemd 服务文件
├── keys/               # 上游 PGP 公钥
├── VeryNginx/          # 内置 VeryNginx WAF 源码、测试与 Firewall Helper
├── docs/               # 反向代理、VeryNginx 迁移等文档
├── tools/              # lint / 离线测试 / systemd 容器冒烟与升级测试
├── src/                # 下载的源码包与补丁
└── DOWNLOAD_SOURCES.txt # 组件下载源文档
```

### 核心抽象层 (common.sh)

统一的服务管理和用户交互函数：

**服务管理** (自动检测 systemd/SysV init):
```bash
svc_start <service>     # 启动服务
svc_stop <service>      # 停止服务
svc_restart <service>   # 重启服务
svc_reload <service>    # 重载配置
svc_enable <service>    # 开机启动
svc_disable <service>   # 取消开机启动
svc_is_active <service> # 检查运行状态
```

**安全输入函数**:
```bash
confirm "提示" var_name [default]           # y/n 确认
select_number "提示" var min max default    # 数字选择
input_string "提示" var_name [default]      # 文本输入
input_password "提示" var default min_len   # 密码输入 (含校验)
check_installed type path name              # 防重复安装检查
```

**镜像检测**:
```bash
init_mirror                    # 自动检测 IP 设置镜像源
get_mirror_url official china  # 获取镜像 URL
```

**日志轮转**:
```bash
setup_nginx_logrotate <logdir>      # Nginx 日志轮转
setup_mysql_logrotate <datadir>     # MySQL 日志轮转
setup_php_fpm_logrotate <phpdir>    # PHP-FPM 日志轮转
```

### IP 检测 (ip_detect.sh)

纯 bash 实现，替代已移除的闭源二进制：

```bash
. ./include/ip_detect.sh
ip_local           # 获取本机 IP
ip_state           # 获取国家代码 (CN/US/SG...)，4级 API fallback
conn_port -h X -p Y  # TCP 端口连通测试
```

### PHP 扩展管理 (ext-common.sh)

声明式扩展注册表，统一安装/卸载逻辑：

```bash
# 安装所有启用的扩展
install_enabled_exts

# 卸载所有启用的扩展
uninstall_enabled_exts
```

## 服务器场景调优

`server_scenario` 参数影响性能配置：

| 参数 | VPS (资源受限) | 独立服务器 |
|------|---------------|-----------|
| **MySQL** | | |
| innodb_buffer_pool | 内存 50% | 内存 70% |
| max_connections | 内存/8 (最大100) | 内存/4 (最大500) |
| flush_log_at_trx_commit | 2 (性能优先) | 1 (ACID 安全) |
| **PHP-FPM** | | |
| pm.max_children | 内存/60 | 内存/30 |
| rlimit_files | 51200 | 102400 |
| **Nginx** | | |
| worker_connections | 51200 | 102400 |
| keepalive_timeout | 60s | 300s |
| open_file_cache | 禁用 | 启用 |

## 下载源配置

### 镜像自动选择 (默认)

脚本自动检测 IP 位置：
- **中国 IP** → `MIRROR_BASE_URL` (清华镜像)，但只用于 `sources.conf` 中确实存在对应版本文件的组件；目前主要是 MariaDB 和 Node.js
- **其他地区** → 官方源

`sources.conf` 中 `china_mirror_url` 为空的组件表示默认镜像不提供该包，境内下载会直接使用官方源，不会先撞一次 404。

GitHub 归档包（`/owner/repo/archive/...`）在境内模式会优先使用 `codeload.github.com`；实测与 `github.com` 内容完全一致。GitHub Release 资产不能用 codeload 替代，仍走官方源加加速器兜底。

支持的镜像站 (`options.conf`):
```bash
MIRROR_BASE_URL=https://mirrors.tuna.tsinghua.edu.cn  # 清华 (默认)
MIRROR_BASE_URL=https://mirrors.ustc.edu.cn           # 中科大
MIRROR_BASE_URL=https://mirrors.aliyun.com            # 阿里云
MIRROR_BASE_URL=https://mirrors.xtom.com              # xtom (国际CDN)
```

### 手动指定

```bash
MIRROR_MODE=china ./install.sh      # 强制国内镜像
MIRROR_MODE=official ./install.sh   # 强制官方源
```

### 校验码验证

默认启用 SHA256/PGP/MD5 校验，防止下载文件被篡改。跳过方式：
```bash
VERIFY_CHECKSUM=no ./download_sources.sh nginx
```

### 脚本自升级校验

`./upgrade.sh --script` 只下载 GitHub Release 资产 `lnmp.tar.gz`（不下载 `main` 分支归档），覆盖文件前先用仓库发布的 `sha256sum.txt`（缺失时回退 `md5sum.txt`）校验下载包；清单不可用、校验失败或归档不完整时直接中止且不改动现有文件，成功后把 `script_sha256`/`script_md5` 写回 `options.conf`。

## HTTPS 支持

创建虚拟主机时 (`./vhost.sh`)，支持四种模式：

| 模式 | 说明 |
|------|------|
| HTTP Only | 仅 HTTP，无 SSL |
| 自签名证书 | OpenSSL 生成，有效期 100 年 |
| Let's Encrypt | acme.sh 自动申请，支持自动续期 |
| 自定义证书 | 使用已购买的商业证书 (.crt + .key) |

**Let's Encrypt 特性**:
- 支持 RSA (2048/3072/4096/8192) 和 ECC (ec-256/ec-384/ec-521)
- 支持 DNS-01 验证 (通配符证书)，支持 12+ DNS 提供商
- 支持 HTTP-01 验证 (标准域名验证)

**TLS 安全配置**:
- 仅 TLS 1.2 / 1.3
- 现代加密套件 (ECDHE + AES-GCM + CHACHA20)
- OCSP Stapling 启用
- HSTS (含 includeSubDomains + preload)
- HTTP/2 启用

## 安全特性

### 代码安全
- **无 eval 注入风险**: 参数解析使用纯 bash，不使用 `eval set`
- **安全输入函数**: `confirm`/`select_number`/`input_password` 防注入
- **完整日志轮转**: Nginx/MySQL/PHP-FPM 自动轮转，防止磁盘爆满
- **目录权限**: `/data` 目录默认 750，仅 root 可访问

### 下载安全
- 所有下载源使用 HTTPS 加密传输
- 支持 SHA256/PGP/MD5 校验码验证
- 脚本自升级只接受与发布清单匹配的 Release 资产，拒绝未校验包
- IP 自动检测选择最优镜像源

### 数据库安全
- 数据库仅监听本地地址 (127.0.0.1)
- 密码输入禁止 `+` `|` `&` 等危险字符
- VPS 模式 `innodb_flush_log_at_trx_commit=2` (可能丢失 ≤1s 数据)
- 独立服务器模式 `innodb_flush_log_at_trx_commit=1` (完全 ACID)

### PHP 安全
- 禁用危险函数: `exec`, `system`, `shell_exec`, `passthru`, `popen` 等
- 隐藏 PHP 版本 (`expose_php = Off`)
- 文件上传限制: 50MB
- 执行时间限制: 600s

## 更新

```bash
./upgrade.sh --script            # 更新脚本本身
./upgrade.sh --nginx 1.28.2      # 更新 Nginx
./upgrade.sh --php 8.4.10        # 更新 PHP
./upgrade.sh --db 8.4.3          # 更新数据库
./upgrade.sh --redis 7.4.1       # 更新 Redis
./upgrade.sh --cacert            # 校验 curl.se SHA256 后更新运行中的 CA 根证书
```

### 版本检测 (update_versions.sh)

自动检测组件最新版本：

```bash
./update_versions.sh           # 检测版本更新（dry-run）
./update_versions.sh --apply   # 自动应用小版本更新
./update_versions.sh --apply --checksums  # 同时刷新 component_checksums.txt
```

功能特性：
- 自动检测 Nginx、PHP、PostgreSQL、Redis 等组件的最新版本
- 小版本更新（如 8.5.3 → 8.5.4）可自动应用
- 大版本更新（如 PHP 8.4 → 8.5）仅提示，需手动确认

### CA 根证书更新（update_cacert.sh）

```bash
./update_cacert.sh            # 检查 src/cacert.pem 是否落后于 curl.se（dry-run）
./update_cacert.sh --apply    # 下载 curl.se 的 cacert.pem，校验官方 sha256 后替换
```

- 以 curl.se 发布的 `cacert.pem.sha256` 为准，下载的 bundle 校验 SHA256 与证书数量通过后才原子替换 `src/cacert.pem`，并把 Mozilla 日期写入 `versions.txt` 的 `cacert_updated`
- `version-drift.yml` 每周自动运行 `update_cacert.sh --apply`，发现上游更新时像组件版本一样提交 PR（包含刷新后的 `src/cacert.pem`），不会静默跳过
- 已安装主机可执行 `./upgrade.sh --cacert` 更新运行中的 `${openssl_install_dir}/cert.pem`；该路径同样先校验 curl.se 的 SHA256，校验失败会返回非零并保留旧文件

## 卸载

```bash
./uninstall.sh                   # 交互式卸载
./uninstall.sh --all --quiet --yes  # 静默全部卸载（--yes 显式确认）
```

数据目录会重命名为带时间戳的备份，不会直接删除。

## 系统要求

- **操作系统**: Debian 12/13、Ubuntu 24.04/26.04
- **内存**: 最低 512MB，推荐 1GB+
- **磁盘**: 最低 5GB，推荐 10GB+
- **架构**: x86_64, aarch64

### 支持策略

**只支持各发行版最近的 2–3 个正式版本**，其中 Ubuntu 只支持 LTS（长期支持）版本：

| 发行版 | 支持版本 |
|--------|----------|
| Debian | 12 (bookworm)、13 (trixie) |
| Ubuntu | 24.04 LTS、26.04 LTS |

- 新版本发布后，经实测验证才加入支持列表；同时最早的一个版本移出，始终维持 2–3 个。
- **不在列表中的版本会被安装脚本直接拒绝，比列表更新的版本同样拒绝**，并提示当前支持的版本号。理由是新版本没有经过验证的依赖包清单，放行只会在后续某个步骤报出与真实原因无关的错误，不如一开始就说明。
- 衍生发行版按其上游基底判断（例如 Linux Mint 22.x、elementary OS 8.x 对应 Ubuntu 24.04；Kali 为滚动版，按 Debian 12 起算）。
- 该支持集合同时固化在安装脚本的两道版本检查（`include/check_os.sh`、`include/check_sw.sh`）与 CI 用例表（`tools/lint/os_gate_checks.sh`）中。新增版本需同时修改这两个脚本与 `.github/workflows/container.yml`，用例表会拦住漏改。

## 数据库与 CPU 兼容性

### 二进制安装 vs 源码编译

安装时可选择两种方式（`dbinstallmethod` 参数）：
- `1` - 二进制安装（快速，但可能存在 CPU 兼容性问题）
- `2` - 源码编译（较慢，但完全兼容当前 CPU）

### MariaDB 二进制包

MariaDB 官方仅提供 `bintar-linux-systemd-x86_64` 二进制包，该包针对较新的 CPU 优化编译。

**可能遇到的问题：**
- 运行时出现 `Illegal instruction` 错误
- 表示二进制文件使用了当前 CPU 不支持的指令集

**推荐配置：**
| CPU | SSE4.2 | AVX | AVX2 | 建议 |
|-----|--------|-----|------|------|
| 较新 (2013年后) | ✓ | ✓ | ✓ | 二进制安装可用 |
| 较旧 (2013年前) | ✗ | - | - | 使用源码编译 |

**常见兼容 CPU：**
- Intel: Sandy Bridge (2代) 及以后
- AMD: Bulldozer 及以后

### MySQL 二进制包

MySQL 官方二进制包兼容性更好，对旧 CPU 支持更完善。

**推荐配置：**
| CPU | 兼容性 | 建议 |
|-----|--------|------|
| 任意 x86_64 | ✓ | 二进制安装可用 |

### 解决方案

如果 MariaDB 二进制安装出现 `Illegal instruction`：

```bash
# 方案1: 使用 MySQL 替代
./install.sh --db_option 2  # MySQL 8.4

# 方案2: 源码编译 MariaDB
./install.sh --dbinstallmethod 2 --db_option 7  # MariaDB 10.11
```

**检查 CPU 支持的指令集：**
```bash
cat /proc/cpuinfo | grep -o 'flags.*' | head -1
# 检查是否包含 sse4_2, avx, avx2 等
```

## 依赖说明

### PCRE2

本项目使用 **PCRE2** (Perl Compatible Regular Expressions) 作为 Nginx/Tengine/OpenResty 的正则表达式库。

| 组件 | PCRE2 要求 |
|------|-----------|
| Nginx | ≥ 1.21.5 |
| Tengine | ≥ 2.3.0 |
| OpenResty | ≥ 1.21.4.1 |

**注意**: 旧版 Nginx (< 1.21.5) 使用 PCRE1，如需兼容旧版本请手动修改 `versions.txt` 和下载源配置。

**为什么切换到 PCRE2?**
- PCRE1 (8.x) 已于 2021 年停止维护
- PCRE2 性能更好、功能更完整
- 现代 Nginx 版本已全面支持 PCRE2

**PHP 与 PCRE2:**

PHP 从 8.0 开始完全内置 PCRE2，不再依赖系统 PCRE 库：

| PHP 版本 | PCRE 支持 |
|---------|----------|
| PHP 7.3 | 开始支持 PCRE2（可选） |
| PHP 7.4 | 默认使用 PCRE2 |
| PHP 8.0+ | 完全内置 PCRE2 |

本项目 PHP 8.3/8.4/8.5/8.6 已内置 PCRE2，**不依赖系统 PCRE**。

## 常用命令

```bash
# 健康检查
./health_check.sh             # 服务/端口/功能/备份/资源 五项检查，存在 FAIL 时退出码为 1
./health_check.sh --fix       # 同上，并自动尝试重启故障服务

# 服务管理
systemctl {start|stop|restart|reload} nginx
systemctl {start|stop|restart|reload} php-fpm
systemctl {start|stop|restart} mysqld
systemctl {start|stop|restart} redis-server

# 虚拟主机
./vhost.sh                    # 添加
./vhost.sh del                # 删除

# 反向代理（独立脚本，不写入 vhost.sh 管理范围）
./reverse_proxy.sh add -d a.example -u https://b.example
./reverse_proxy.sh list
./reverse_proxy.sh show -d a.example
./reverse_proxy.sh test -d a.example
./reverse_proxy.sh delete -d a.example
# 详见 docs/reverse_proxy.md

# 数据库密码重置
./reset_db_root_password.sh

# 备份与恢复
./backup.sh                    # 按 options.conf 的 backup_destination/backup_content 备份
./restore.sh --list            # 列出 backup_dir 里可用的归档与镜像
./restore.sh --db mydb         # 恢复数据库（默认取最新归档，交互确认）
./restore.sh --db mydb --drop-db   # 导入前先 DROP + CREATE（PostgreSQL 覆盖现有库时必须）
./restore.sh --web example.com # 恢复站点目录（归档或大站镜像）
./restore.sh --verynginx       # 恢复 VeryNginx 配置与规则快照
./restore.sh --db mydb --dry-run   # 只打印将要做什么，不改动任何东西
# 恢复是破坏性操作：非交互环境（cron/CI）必须显式加 --yes，否则直接拒绝执行
# 覆盖前会自动留快照（数据库走 db_bk.sh，站点挪到 backup_dir/prerestore/），
# 因此恢复本身可以回退；--skip-prerestore 可关闭该行为

# FTP 用户管理
./pureftpd_vhost.sh

# 附加组件
./addons.sh                   # Composer / Fail2ban / WAF
./VeryNginx/install-lnmp.sh   # 直接使用内置 VeryNginx 源码目录的安装脚本
./addons.sh --verynginx -i    # 安装 VeryNginx（需先装 Nginx + Lua；默认启用 Firewall Helper）
# VeryNginx 源码随仓库内置在 VeryNginx/；开发时可用 VERYNGINX_SRC_DIR 指向自定义源码目录
./addons.sh --verynginx_firewall_helper off --verynginx -i   # 显式禁用内核 IP 封禁 Helper
VERYNGINX_FIREWALL_HELPER=off ./addons.sh --verynginx -i     # 同上（环境变量）
./addons.sh --verynginx -u    # 卸载 VeryNginx（保留 WAF 规则备份）
```

## 配置文件位置

| 组件 | 路径 |
|------|------|
| Nginx | `/usr/local/nginx/conf/nginx.conf` |
| 虚拟主机 | `/usr/local/nginx/conf/vhost/*.conf` |
| SSL 证书 | `/usr/local/nginx/conf/ssl/` |
| PHP | `/usr/local/php/etc/php.ini` |
| PHP-FPM | `/usr/local/php/etc/php-fpm.conf` |
| OPCache | `/usr/local/php/etc/php.d/02-opcache.ini` |
| MySQL/MariaDB | `/etc/my.cnf` |
| Redis | `/usr/local/redis/etc/redis.conf` |
| Pure-FTPd | `/usr/local/pureftpd/etc/pure-ftpd.conf` |

## 项目状态

项目在 2026 年完成安全审计、多轮功能重构，并由分层 CI 持续验证（见下「CI 测试」）。当前状态以可核查事实描述：

- **支持范围**：Debian 12/13、Ubuntu 24.04/26.04 精确白名单（见「支持策略」），列表之外的版本会直接拒绝
- **L0 静态/离线**：33 项自定义静态护栏、离线逻辑测试、21 用例发行版门禁决策表
- **L1–L3 容器真装**：四发行版依赖预检 + systemd 容器安装/幂等/卸载冒烟 + 升级链
- **发布一致性**：`release.yml` 与 `tools/prepare_release.sh` 保证 `install.sh` 版本/日期与 CHANGELOG 版本节、compare 链接一致
- **自升级完整性**：只下载并校验 GitHub Release 的 `lnmp.tar.gz`（SHA256 优先、MD5 回退）后才覆盖现有文件

**历史代码风格重构统计（2026年3月，72 次提交）：**

| 类别 | 修复前 | 修复后 | 说明 |
|------|--------|--------|------|
| 反引号 `` ` `` | ~80 处 | 0 处 | 全部替换为 `$()` |
| `echo -e` | 154 处 | 0 处 | 全部替换为 `printf "%b"` |
| `[ ] ==` | ~350 处 | 0 处 | 全部替换为 `[[ ]]` |
| `[ ] -a/-o` | ~20 处 | 0 处 | 全部替换为 `&&`/`\|\|` |
| 变量未加引号 | ~50 处 | 0 处 | 命令替换全部加引号 |
| HTTP 明文 URL | 10+ 处 | 0 处 | 全部 HTTPS |
| linuxeye.com 引用 | 74 处 | 0 处 | 全部清除 |
| `while` 死循环 | 7 处 | 0 处 | 改为 `while :` |
| `$?` 无意义检查 | 6 处 | 0 处 | 赋值后检查已清除 |

**POSIX 兼容说明：**

所有脚本使用 `#!/bin/bash`，因此 bash 特性（`[[ ]]`、`local`、`read -e`、`=~` 等）是**故意为之**，不是兼容性问题。修复的 POSIX 问题包括：

- `echo -e` → `printf "%b"`（`echo -e` 在 bash 中也不推荐）
- `[ ] ==` → `[[ ]]`（`==` 在 `[ ]` 中是未定义行为）
- `[ ] -a/-o` → `[[ ]] &&/||`（`-a/-o` 已被 POSIX 废弃）
- 反引号 → `$()`（反引号在 POSIX 中有效但可读性差）

**安全修复：**
- eval DNS_PAR 注入漏洞 → 输入验证 + 格式检查
- curl\|bash 管道执行 → 下载后验证再执行
- linuxeye.com 投毒域名引用 → 全部清除
- 403 重定向到外部域名 → `return 403`

**主要功能：**
- 独立反向代理管理 `reverse_proxy.sh`（header/body 改写、探测、TLS 指纹注入）
- VeryNginx WAF（源码内置、事务化安装/卸载/回滚、Firewall Helper 可开关）
- 备份 `backup.sh` / `backup_setup.sh`、恢复 `restore.sh`、健康检查 `health_check.sh`、数据库密码重置
- `--customcert` 自定义证书、`--preflight` 依赖预检、`--md5sum` 安装包校验、`--version` 版本信息

**CI 测试：**

本项目通过 GitHub Actions 建立了分层 CI 测试网，全部跑在 `.github/workflows/` 下：

| 层级 | 工作流 | 内容 |
|------|--------|------|
| L0 静态/离线 | `lint.yml` | `bash -n` 全量语法检查、ShellCheck 静态分析（warning 级为门禁；info 级清单与核实结论见 `.shellcheckrc`）、33 项自定义静态护栏（`tools/lint/static_checks.sh`，含 README 与 `install.sh` 数据库菜单一致性检查、发布版本/日期/CHANGELOG 一致性检查、自升级 Release 资产校验检查、CA 根证书校验更新检查、组件目录/options 校验接线检查、版本比较共享模块检查）、离线逻辑测试（`tools/test_offline.sh`）与发行版门禁决策表 21 用例（`tools/lint/os_gate_checks.sh`）；另有 `verynginx-ci.yml` 覆盖 VeryNginx Lua/Python/Node/Go 测试 |
| L1 发行版矩阵 | `container.yml` | 在 Debian 12/13、Ubuntu 24.04/26.04 四个容器内跑 `install.sh --preflight`，真装依赖、验证包名是否漂移；`push`/PR 触发 |
| L2 全量冒烟 | `container-smoke.yml` | systemd 容器内跑 `tools/container/smoke.sh`：完整安装 → 安装树/服务/Type=simple 存活探针/vhost 生命周期/备份往返/恢复闭环（销毁数据库与站点后用 `restore.sh` 还原并校验 marker）/Composer/VeryNginx 安装卸载校验 → 幂等复跑 → `uninstall --quiet --yes --all` 卸载；每周日定时 + 手动触发，按周轮换四个受支持发行版 |
| L3 升级链 | `container-upgrade.yml` | systemd 容器内跑 `tools/container/upgrade_smoke.sh`：安装 Nginx/MariaDB/PHP/Redis → `upgrade.sh --db/--nginx/--php/--redis` → 幂等复跑 → 卸载。PHP 升级必然完整重编译，故超时放宽至 240 分钟，且可用 `UPGRADE_SMOKE_PHP=0` / `UPGRADE_SMOKE_REDIS=0` 关闭对应链路；同 workflow 另有一个轻量 `script-upgrade` job，在普通容器内经本地 HTTP 对 `upgrade.sh --script` 做端到端演练（真实 curl/wget 取包 → 校验 → options.conf 合并 → 原子覆盖，含校验和不匹配拒绝负例）；每周日定时 + 手动触发 |

**未来改进方向：**

1. **配置验证** — 安装前自动校验 `options.conf` 参数合法性
2. **多语言支持** — 支持中英文双语提示信息
3. **PostgreSQL 自动升级** — `upgrade.sh --db` 目前只覆盖 MySQL/MariaDB。PostgreSQL 需先 `pg_dumpall` 备份，再用 `pg_upgrade`（源码安装）或发行版的 `pg_upgradecluster`（APT 安装）手动升级。在 PostgreSQL 主机上运行 `upgrade.sh --db` 会明确说明这一点并给出上述步骤，而不是误报 "MySQL/MariaDB is not installed"。

## 参与贡献与安全

- **[CHANGELOG.md](CHANGELOG.md)** — 版本变更记录，按 `新增` / `修复` / `重构` 等分组，覆盖 v1.6.5 至今（发版由 `tools/prepare_release.sh` 自动把 `[Unreleased]` 提升为带日期的版本节）
- **[CONTRIBUTING.md](CONTRIBUTING.md)** — 提交规范（Conventional Commits），以及推送前必须全绿的四项检查：

  ```bash
  bash tools/lint/static_checks.sh      # 33 项静态护栏
  bash tools/test_offline.sh            # 离线逻辑测试
  bash tools/lint/os_gate_checks.sh     # 21 用例发行版门禁
  shellcheck -S warning $(find . -name '*.sh' -not -path './src/*' -not -path './VeryNginx/*')
  ```

- **[SECURITY.md](SECURITY.md)** — 支持版本与漏洞报告方式。**安全问题请勿公开提交 Issue**，请改用 GitHub 的[私密安全报告](https://github.com/nengfeng/lnmp/security/advisories/new)。

提交问题请使用仓库内置的 **Bug 报告 / 功能建议** 模板，其中已包含复现步骤、发行版、架构与日志打码等必填项。

## 致谢

本项目最初基于 [linuxeye/lnmp](https://github.com/linuxeye/lnmp) 构建，在此基础上进行了全面的安全审计、架构重构和功能增强。感谢原项目作者 yeho 的初始工作。

感谢 [主机测评](https://www.zhujiceping.com) 提供的修改调试环境。

## License

Apache License 2.0
