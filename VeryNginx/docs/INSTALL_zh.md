# VeryNginx v2 安装手册

## 系统要求

| 依赖 | 最低版本 | 说明 |
|---|---|---|
| Linux / macOS | — | 生产环境推荐 Linux |
| Python | 3.x（仅 3；脚本使用 `open(..., encoding=)`，不支持 Python 2） | 用于 `install.py` 脚本 |
| GCC / Make | — | 编译 OpenResty 时需要 |
| PCRE, OpenSSL, zlib 开发库 | — | 编译 OpenResty 时需要 |
| LuaJIT | 2.1 | OpenResty 内置；手动安装时需单独编译 |
| Nginx | 1.30+ | 需编译 `ngx_http_lua_module` |
| ngx_http_lua_module | 0.10.32+ | JA4 指纹依赖 `ssl_client_hello_by_lua*` 接口 |

---

## 方法一：install.py 一键安装（推荐）

自动下载并编译 OpenResty + VeryNginx，适合首次使用。

```bash
# 1. 克隆仓库
git clone https://github.com/nengfeng/VeryNginx.git
cd VeryNginx

# 2. 一键安装（OpenResty + VeryNginx），默认安装到 /opt/verynginx/
python3 install.py install

# 可指定自定义安装路径：
# python3 install.py --prefix /opt/custom-path install
```

# 3. 设置管理员密码
python3 install.py hash-password your_password
```

复制输出的 `password_hash`，编辑 `/opt/verynginx/configs/config.json`，填入 `admin[0].password_hash` 字段。

```bash
# 4. 启动
/opt/verynginx/openresty/nginx/sbin/nginx

# 5. 访问管理面板
# http://<your-ip>/verynginx/index.html
# 默认用户名: verynginx
```

### 目录结构

```
/opt/verynginx/
├── openresty/                     # OpenResty 安装目录
│   └── nginx/
│       ├── sbin/nginx             # Nginx 二进制
│       └── conf/nginx.conf        # 主配置文件
│
├── core/                         # 核心框架
├── matcher/                      # 匹配器
├── action/                       # 动作处理器
├── plugin/                       # 插件（filter, proxy_pass 等）
├── api/                          # REST API 控制器
├── dashboard/                    # Web 管理界面（Vue 3 SPA）
├── nginx_conf/                   # Nginx 配置片段
│   ├── in_external.conf
│   ├── in_http_block.conf
│   └── in_server_block.conf
├── lua_script/                   # 捆绑的 Lua 库
│   ├── module/                   # dkjson, json, cookie, util
│   └── resty/dns/                # DNS 解析器
├── configs/                      # 运行时配置
│   ├── config.json               # 主配置（由 Web UI 写入）
│   ├── config.default.json       # 默认配置模板
│   └── backups/                  # 自动备份（保留最近 10 份）
├── on_rewrite.lua                # rewrite 阶段入口
├── on_access.lua                 # access 阶段入口
└── on_log.lua                    # log 阶段入口
```

---

## 方法二：使用已有的 OpenResty

如果已经安装了 OpenResty，只需部署 VeryNginx 应用代码。

```bash
# 1. 克隆仓库，只复制 verynginx 目录
git clone https://github.com/nengfeng/VeryNginx.git
cd VeryNginx

# 2. 复制应用代码
cp -r verynginx/. /opt/verynginx/

# 3. 初始化配置
cp verynginx/configs/config.default.json /opt/verynginx/configs/config.json
mkdir -p /opt/verynginx/configs/backups
# 权限契约（与 install.py 一致）：configs/ 存 session_secret 与 admin 密码哈希，
# 必须 chown 给 web 属主（nginx worker 所属用户），目录 750、文件 640，
# 755 会让任意本地用户离线伪造 admin 会话
chown -R nginx:nginx /opt/verynginx/configs
chmod 750 /opt/verynginx/configs
find /opt/verynginx/configs -type f -exec chmod 640 {} +

# 4. 设置密码
python3 install.py hash-password your_password
# 复制输出，填入 config.json 的 admin[0].password_hash

# 5. 编辑 OpenResty nginx.conf，加入以下三个 include
#
#    在 http 配置块之外:
#    include /opt/verynginx/nginx_conf/in_external.conf;
#
#    在 http 配置块之内:
#    include /opt/verynginx/nginx_conf/in_http_block.conf;
#
#    在 server 配置块之内:
#    include /opt/verynginx/nginx_conf/in_server_block.conf;

# 6. 启动 / 重载
/path/to/openresty/nginx/sbin/nginx -s reload
```

> **注意**：如果 OpenResty 安装路径不是 `/opt/verynginx/openresty`，确保 in_external.conf 中的 `lua_package_path` 指向正确的绝对路径，并且 on_rewrite/on_access/on_log 中的路径也相应调整。

---

## 方法三：使用 Nginx + lua-nginx-module + lua-resty-core

VeryNginx 不需要完整的 OpenResty 发行版，只需标准 Nginx 加 Lua 模块即可。

### 3.1 编译安装 LuaJIT

```bash
curl -L https://github.com/openresty/luajit2/archive/refs/tags/v2.1-20261117.tar.gz -o luajit2.tar.gz
tar -xzf luajit2.tar.gz
cd luajit2-*
make && make install

# 确保安装到了标准路径
export LUAJIT_LIB=/usr/local/lib
export LUAJIT_INC=/usr/local/include/luajit-2.1
```

### 3.2 编译 Nginx（带 lua-nginx-module）

```bash
# 下载 nginx
curl -L https://nginx.org/download/nginx-1.30.8.tar.gz -o nginx.tar.gz
tar -xzf nginx.tar.gz

# 下载 lua-nginx-module（0.10.32 提供 ssl_client_hello_by_lua* 等 JA4 所需接口）
curl -L https://github.com/openresty/lua-nginx-module/archive/refs/tags/v0.10.32rc8.tar.gz -o lua-nginx-module.tar.gz
tar -xzf lua-nginx-module.tar.gz

# 下载 ngx_devel_kit（必需）
curl -L https://github.com/vision5/ngx_devel_kit/archive/refs/tags/v0.3.3.tar.gz -o ndk.tar.gz
tar -xzf ndk.tar.gz

# 配置并编译
cd nginx-1.30.8
export LUAJIT_LIB=/usr/local/lib
export LUAJIT_INC=/usr/local/include/luajit-2.1

./configure --prefix=/opt/verynginx/openresty/nginx \
    --with-http_v2_module \
    --with-http_sub_module \
    --with-http_stub_status_module \
    --with-pcre-jit \
    --with-stream \
    --with-stream_ssl_module \
    --add-module=../ngx_devel_kit-0.3.3 \
    --add-module=../lua-nginx-module-0.10.32rc8

make && make install
```

### 3.3 安装 lua-resty-core

```bash
# lua-resty-core 提供与 OpenResty 兼容的 Lua API
curl -L https://github.com/openresty/lua-resty-core/archive/refs/tags/v0.1.35rc3.tar.gz -o lua-resty-core.tar.gz
tar -xzf lua-resty-core.tar.gz
cd lua-resty-core-*
make install  # 或手动复制 .lua 文件到 Lua 模块路径
```

### 3.4 部署 VeryNginx

```bash
git clone https://github.com/nengfeng/VeryNginx.git
cd VeryNginx

cp -r verynginx/. /opt/verynginx/
cp verynginx/configs/config.default.json /opt/verynginx/configs/config.json
mkdir -p /opt/verynginx/configs/backups
# 权限契约（与 install.py 一致）：configs/ 存 session_secret 与 admin 密码哈希，
# chown 给 web 属主（nginx worker 所属用户），目录 750、文件 640（勿用 755，
# 任意本地用户可离线伪造 admin 会话）
chown -R nginx:nginx /opt/verynginx/configs
chmod 750 /opt/verynginx/configs
find /opt/verynginx/configs -type f -exec chmod 640 {} +

# 设置密码
python3 install.py hash-password your_password
```

### 3.5 配置 nginx.conf

参考仓库根的 `nginx.conf` 模板（`install.py` 安装时会把它复制到 OpenResty 的 conf 目录）或以下：

```nginx
user  nginx;
worker_processes  auto;
error_log  logs/error.log  warn;
pid        logs/nginx.pid;

events {
    worker_connections  1024;
}

# === 外部块：upstream 和 Lua 包路径 ===
include /opt/verynginx/nginx_conf/in_external.conf;

http {
    include       mime.types;
    default_type  application/octet-stream;
    sendfile      on;
    keepalive_timeout  65;

    # === HTTP 块：共享字典和初始化 ===
    include /opt/verynginx/nginx_conf/in_http_block.conf;

    server {
        listen       80;

        # === Server 块：请求处理和代理 ===
        include /opt/verynginx/nginx_conf/in_server_block.conf;

        # 可选的根路径跳转
        location = / {
            return 302 /verynginx/index.html;
        }
    }
}
```

> **提示**：如果使用 LUAJIT 而非 OpenResty，可能需要调整 `lua_package_path` 以包含 lua-resty-core 的安装路径。

---

## 方法四：Docker

```bash
git clone https://github.com/nengfeng/VeryNginx.git
cd VeryNginx
docker build -t verynginx .
docker run -d --name=verynginx -p 8080:80 verynginx
```

访问 `http://localhost:8080/verynginx/index.html`。

> **首次启动会自动生成随机密码**，查看容器日志获取：
> ```bash
> docker logs verynginx 2>&1 | grep "generated admin password"
> ```
> 建议登录后立即在「Config」页面修改密码。

如需自定义端口：`docker run -d --name=verynginx -p 你想要的端口:80 verynginx`

将已有配置挂载到容器：
```bash
docker run -d --name=verynginx \
    -p 8080:80 \
    -v /host/path/config.json:/opt/verynginx/configs/config.json \
    verynginx
```

### 快速排错

| 现象 | 原因 | 解决 |
|------|------|------|
| 访问管理面板返回 502 | `lua_package_path` 配置错误 | 检查 `in_external.conf` 中的路径是否与实际安装路径一致 |
| 登录提示密码无效 | `password_hash` 未设置或格式错误 | 使用 `python3 install.py hash-password` 重新生成 |
| Docker 容器启动后无法登录 | 密码是自动生成的随机字符串 | 执行 `docker logs <容器名> 2>&1 \| grep "generated admin password"` 查看密码 |
| 管理面板返回 404 | nginx.conf 缺少 `include` 指令 | 确认三个 `include`（`in_external.conf` / `in_http_block.conf` / `in_server_block.conf`）都已添加 |
| 修改配置后不生效 | 配置缓存未刷新 | 执行 `nginx -s reload` 重载配置；Dashboard 修改会自动热重载 |

---

## 方法五：LNMP 集成（install-lnmp.sh）

如果你已经用 [LNMP](https://github.com/nengfeng/lnmp) 装好了 Nginx + PHP 环境，直接用 `install-lnmp.sh` 把 VeryNginx 装到现有 LNMP 之上：

```bash
cd VeryNginx
sudo bash install-lnmp.sh
```

脚本会自动：检测 LNMP 的 Nginx（含 lua-nginx-module）、把文件安装到 `/opt/verynginx/`、向 `nginx.conf` 的 http 块注入 Lua 包路径 / shared dict / init 逻辑 / resolver 等，并可选择安装 Firewall Helper（内核 IP 拦截）。

### 给站点加保护

**后续新增的 vhost 自动受保护**。VeryNginx 安装之后，正常用 LNMP 添加站点即可——`lnmp vhost add` 会检测到 VeryNginx，自动把 WAF 处理器写进新生成的 vhost：

```bash
lnmp vhost add   # 按提示填域名，生成的 vhost 自带 VeryNginx 保护
```

**安装 VeryNginx 之前已创建的 vhost 不会自动补**，需要手动在它的 `server {}` 块里加三行处理器（不要 include 完整的 `in_server_block.conf`——它自带的 `location /` 会与 vhost 自己的 `location /` 冲突）：

```nginx
rewrite_by_lua_file /opt/verynginx/on_rewrite.lua;
access_by_lua_file  /opt/verynginx/on_access.lua;
log_by_lua_file     /opt/verynginx/on_log.lua;
location /verynginx/static/ { alias /opt/verynginx/dashboard/; expires epoch; }
location /verynginx/ { }
```

改完执行 `nginx -t && systemctl reload nginx` 生效。

#### ⚠️ 新增站点后必须确认 TLS 握手钩子（v2.3.0 起）

**每个含 SSL 的 server 块都必须有这一行**（`ssl_client_hello_by_lua*` 的工作方式所致：同端口上任一 server 定义了它，其余未定义的 server 会在握手阶段被中止，用户侧是 **Cloudflare 525 / `tlsv1 alert internal error`**）：

```nginx
include /opt/verynginx/nginx_conf/tls-fingerprint.conf;
```

- 它只能放在**有 `ssl_certificate` 的 server 块里**——放进纯 HTTP server 会让 `nginx -t` 直接失败（`no ssl configured for the server`）。
- `lnmp vhost add` 只写 WAF 的三条处理器，**不会写这一行**。已内置该注入的 LNMP（`/root/lnmp/vhost.sh` 里带 `tls-fingerprint` 追加逻辑）不受影响；未内置的版本请在加完站点后执行一次：

```bash
python3 /opt/verynginx/tools/inject_tls_fingerprint.py \
  --nginx-conf /usr/local/nginx/conf/nginx.conf \
  --include /opt/verynginx/nginx_conf/tls-fingerprint.conf --backup
nginx -t && systemctl reload nginx
```

- **每次新增域名/站点后，用审计模式自查**（只读，发现缺失即退出码非 0）：

```bash
python3 /opt/verynginx/tools/inject_tls_fingerprint.py \
  --nginx-conf /usr/local/nginx/conf/nginx.conf \
  --include /opt/verynginx/nginx_conf/tls-fingerprint.conf --check
```

- 该钩子自身做了降级保护：即使 Lua 模块加载失败或 JA4 计算出错，也只是「本次没有 JA4」，**不会影响握手**（早期版本未保护 `require`，模块一缺失就会掐死该站点的每一次 TLS 连接）。
- 排查此类问题请看 **LNMP 的错误日志**（`nginx.conf` 里 `error_log` 指向 `/data/wwwlogs/`，如 `/data/wwwlogs/error_nginx.log`），不是 `/usr/local/nginx/logs/`。症状与日志对照：`no ssl_client_hello_by_lua* defined in server X`（alert）→ 正是本节说的钩子缺失。

> **不安装 VeryNginx 时**，`lnmp vhost add` 生成的 vhost 与普通 LNMP 站点完全一致，不受任何影响。

---

## 安装后配置

### 设置管理员密码

```bash
cd /path/to/VeryNginx
python3 install.py hash-password my_secure_password
# 输出: p1$12000$<salt>$<hash>
```

复制输出的完整字符串，编辑 `/opt/verynginx/configs/config.json`：

```json
{
    "admin": [
        {
            "user": "verynginx",
            "password_hash": "p1$12000$<salt>$<hash>",
            "enable": true
        }
    ]
}
```

设置完成后**必须重启或重载 Nginx** 使新配置生效（首次安装）。

### 启动与停止

```bash
# 启动
/opt/verynginx/openresty/nginx/sbin/nginx

# 停止
/opt/verynginx/openresty/nginx/sbin/nginx -s stop

# 重载（修改 nginx.conf 后）
/opt/verynginx/openresty/nginx/sbin/nginx -s reload
```

### 验证安装

访问 http://你的服务器地址/verynginx/index.html，看到登录页面即安装成功。

---

## 更新

```bash
cd /path/to/VeryNginx
git pull

# 仅更新 VeryNginx 代码（保留现有配置）
python3 install.py update verynginx

# 更新 OpenResty
python3 install.py update openresty
```

---

## 常见安装问题

| 问题 | 原因 | 解决 |
|---|---|---|
| `lua_package_path` 找不到模块 | 路径配置不对 | 确认 in_external.conf 中的路径与实际安装路径一致 |
| `proxy_ssl_verify on` 导致上游连接失败 | 自签名证书 | 默认已是 `off`；如需验证请配置 CA 证书 |
| 管理面板 404 | nginx.conf 未正确 include | 确认三个 include 指令都已添加 |
| 登录后提示密码无效 | `password_hash` 未设置或格式错误 | 使用 `python3 install.py hash-password` 重新生成 |
| Docker 中无法访问面板 | Docker 端口映射错误 | 确认 `docker run -p` 映射了容器 80 端口 |

---

## 内核 IP 拦截（Kernel IP Blocking）

启用内核 IP 拦截需要部署 **Firewall Helper**（Go 二进制），它是一个通过 Unix Domain Socket 与 VeryNginx 通信的特权进程。

### 系统要求

| 依赖 | 说明 |
|------|------|
| Linux kernel 3.13+ | 需要 `CONFIG_NF_TABLES` 支持 |
| nftables 用户态工具 | `apt-get install -y nftables` |
| Go 1.21+（可选） | 用于从源码编译 Helper，也可直接用预编译二进制 |

### 快速部署

```bash
# 方式 A：install-lnmp.sh 一站式安装（推荐）
sudo bash install-lnmp.sh    # 选择 "Install Firewall Helper"

# 方式 B：手动编译 + 部署
cd helper
go build -o firewall-helper .
sudo cp firewall-helper /usr/local/bin/
sudo cp helper/firewall-helper.{socket,service} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now firewall-helper.socket

# 方式 C：Docker（Helper 运行在宿主机）
# docker-compose 已内置 firewall-helper sidecar，见 test/v2/docker-compose.yml
```

### Helm / Docker Compose（推荐阅读）

生产环境建议用 Docker Compose：
- `verynginx` 容器：无特权，通过共享 volume 连接到 Helper
- `firewall-helper` 容器：`cap_add: NET_ADMIN`，操作 nftables 内核
- 两者通过 Unix Domain Socket 通信

### 权限说明

- Helper 仅需 `CAP_NET_ADMIN` capability，不需要 root
- systemd service 使用 `AmbientCapabilities=CAP_NET_ADMIN`
- Docker: `cap_add: [NET_ADMIN]` 仅给 Helper 容器，不给 verynginx 容器

---

## 参考

- [USAGE_zh.md](USAGE_zh.md) — 使用手册（含 Kernel Blocking 章节）
- [KERNEL_IP_BLOCKING_DESIGN.md](KERNEL_IP_BLOCKING_DESIGN.md) — 详细设计文档
- [DESIGN_V2.md](DESIGN_V2.md) — v2 架构设计文档
- [VeryNginx Issues](https://github.com/nengfeng/VeryNginx/issues)
