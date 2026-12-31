#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for include/verynginx.sh and include/verynginx_tool.py.
# No network, no real nginx, no package installation.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
ko(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

CMSG=""; CEND=""; CWARNING=""; CSUCCESS=""; CFAILURE=""; CERROR=""
Family=debian
quiet_flag=y
current_dir="$work"
web_install_dir="$work/nginx"
nginx_install_dir="$web_install_dir"
tengine_install_dir=""
openresty_install_dir=""
verynginx_install_dir="$work/vn"
verynginx_tool_py="$ROOT/include/verynginx_tool.py"

# Isolate every host-level side effect of uninstall_verynginx: fake systemd
# units/directories, fake account commands and a recording svc_reload.
mkdir -p "$work/fake-bin" "$work/systemd/multi-user.target.wants" \
  "$work/systemd/sockets.target.wants" "$work/runtime"
FAKE_LOG="$work/fake.log"
RELOAD_LOG="$work/reload.log"
export FAKE_LOG
cat > "$work/fake-bin/fake-cmd" <<'EOF'
#!/bin/bash
printf '%s %s\n' "$(basename "$0")" "$*" >> "$FAKE_LOG"
exit 0
EOF
chmod +x "$work/fake-bin/fake-cmd"
for _name in systemctl gpasswd userdel groupdel; do
  ln -sf fake-cmd "$work/fake-bin/$_name"
done
cat > "$work/fake-bin/fake-getent" <<'EOF'
#!/bin/bash
if { [ "$1" = "group" ] || [ "$1" = "passwd" ]; } && [ "$2" = "verynginx" ]; then
  exit 0
fi
exit 2
EOF
cat > "$work/fake-bin/fake-id" <<'EOF'
#!/bin/bash
if [ "$1" = "-u" ]; then
  echo 0
  exit 0
fi
if [ "$1" = "-nG" ]; then
  echo "www verynginx"
fi
exit 0
EOF
chmod +x "$work/fake-bin/fake-getent" "$work/fake-bin/fake-id"
verynginx_systemctl="$work/fake-bin/systemctl"
verynginx_getent="$work/fake-bin/fake-getent"
verynginx_id="$work/fake-bin/fake-id"
verynginx_gpasswd="$work/fake-bin/gpasswd"
verynginx_userdel="$work/fake-bin/userdel"
verynginx_groupdel="$work/fake-bin/groupdel"
verynginx_systemd_dir="$work/systemd"
verynginx_helper_bin="$work/fake-bin/firewall-helper"
verynginx_runtime_dir="$work/runtime"
svc_reload() { printf '%s\n' "$1" >> "$RELOAD_LOG"; return 0; }

mkdir -p "$web_install_dir/conf/vhost" "$web_install_dir/sbin"
cat > "$web_install_dir/sbin/nginx" <<'EOF'
#!/bin/bash
if [ "$1" = "-V" ]; then
  echo "configure arguments: --add-module=../lua-nginx-module-0.10.32" >&2
fi
exit 0
EOF
chmod +x "$web_install_dir/sbin/nginx"

# shellcheck disable=SC1091
unset VERYNGINX_FIREWALL_HELPER
. "$ROOT/include/verynginx.sh"

echo "== Firewall Helper explicit switch =="
[ "${verynginx_firewall_helper}" = y ] \
  && ok "Firewall Helper defaults to enabled" \
  || ko "Firewall Helper default setting is [${verynginx_firewall_helper}]"
_switch_ok=y
for _switch_value in y yes on 1 true enabled Y ON; do
  [ "$(_verynginx_normalize_firewall_helper "${_switch_value}")" = y ] || _switch_ok=n
done
for _switch_value in n no off 0 false disabled N OFF; do
  [ "$(_verynginx_normalize_firewall_helper "${_switch_value}")" = n ] || _switch_ok=n
done
[ "${_switch_ok}" = y ] \
  && ok "Firewall Helper switch normalizes enable/disable values to y/n" \
  || ko "Firewall Helper switch normalization is wrong"
if ( verynginx_firewall_helper=bogus; install_verynginx ) >"$work/install-bad-switch.out" 2>&1; then
  ko "install_verynginx accepted an invalid Firewall Helper switch"
else
  ok "install_verynginx rejects an invalid Firewall Helper switch before changes"
fi
grep -q 'Invalid Firewall Helper setting' "$work/install-bad-switch.out" \
  && ok "invalid Firewall Helper switch reports a clear error" \
  || ko "invalid Firewall Helper switch error message is missing"

echo "== install detection =="
if verynginx_is_installed; then
  ko "empty prefix was reported as installed"
else
  ok "empty prefix is not installed"
fi

mkdir -p "${verynginx_install_dir}/configs"
: > "${verynginx_install_dir}/on_access.lua"
: > "${verynginx_install_dir}/configs/config.json"
verynginx_is_installed && ok "prefix with on_access.lua + config.json is installed" \
  || ko "installed prefix was not detected"

cat > "${web_install_dir}/conf/nginx.conf" <<'EOF'
http {
    lua_shared_dict vn_config 2m;
    server {
        listen 80;
        rewrite_by_lua_file /data/vn/on_rewrite.lua;
        access_by_lua_file /data/vn/on_access.lua;
        log_by_lua_file /data/vn/on_log.lua;
    }
}
EOF
verynginx_is_enabled && ok "lua_shared_dict marks VeryNginx as enabled" \
  || ko "enabled VeryNginx was not detected"

[ "$(get_verynginx_dir)" = "/data/vn" ] \
  && ok "prefix is inferred from rewrite_by_lua_file" \
  || ko "inferred prefix was [$(get_verynginx_dir)]"

cat > "${web_install_dir}/conf/nginx.conf" <<'EOF'
http {
    include /data/vn/nginx_conf/in_http_block.conf;
    server {
        include /data/vn/nginx_conf/in_server_block.conf;
    }
}
EOF
[ "$(get_verynginx_dir)" = "/data/vn" ] \
  && ok "prefix is inferred from manual include shape" \
  || ko "manual include prefix was [$(get_verynginx_dir)]"
mkdir -p "$work/manual-vn/nginx_conf"
cat > "$work/manual-vn/nginx_conf/in_http_block.conf" <<'EOF'
lua_shared_dict vn_config 2m;
EOF
cat > "${web_install_dir}/conf/nginx.conf" <<EOF
http {
    include ${work}/manual-vn/nginx_conf/in_http_block.conf;
}
EOF
verynginx_is_enabled && ok "manual include shape marks VeryNginx as enabled" \
  || ko "manual include shape was not detected as enabled"

echo "== cleanup-nginx-conf =="
cat > "$work/nginx.conf" <<'EOF'
http {
    lua_package_path "/usr/local/lib/lua/5.1/?.lua;/opt/verynginx/?.lua;;";
    lua_package_cpath "/usr/local/lib/lua/5.1/?.so;/opt/verynginx/?.so;;";
    lua_shared_dict vn_config 2m;
    init_by_lua_block { require("core.init").init() }
    init_worker_by_lua_block { require("core.init").init_worker() }
    upstream vn_dynamic_upstream { server 0.0.0.1; }
    map $http_upgrade $connection_upgrade { default upgrade; '' close; }
    server {
        listen 80;
        set $vn_proxy_scheme "http";
        set $vn_proxy_host $host;
        set $vn_proxy_port "80";
        set $vn_proxy_sni '';
        set $vn_proxy_peer '';
        set $vn_proxy_upstream '';
        set $vn_proxy_node '';
        rewrite_by_lua_file /opt/verynginx/on_rewrite.lua;
        access_by_lua_file /opt/verynginx/on_access.lua;
        log_by_lua_file /opt/verynginx/on_log.lua;
        location @vn_proxy { proxy_pass $vn_proxy_scheme://vn_dynamic_upstream; }
        location @vn_proxy_ws { proxy_pass $vn_proxy_scheme://vn_dynamic_upstream; }
        location /verynginx/static/ { alias /opt/verynginx/dashboard/; }
        location /verynginx/ { }
    }
}
EOF
python3 "$verynginx_tool_py" cleanup-nginx-conf "$work/nginx.conf" --prefix /opt/verynginx >/dev/null
grep -q 'verynginx\|vn_config\|vn_dynamic_upstream\|on_rewrite.lua' "$work/nginx.conf" \
  && ko "cleanup left VeryNginx directives behind" \
  || ok "cleanup removed VeryNginx directives"
grep -q 'lua_package_path "/usr/local/lib/lua/5.1/?.lua;;";' "$work/nginx.conf" \
  && ok "cleanup preserved the user lua_package_path and its trailing ;;" \
  || ko "cleanup damaged lua_package_path: $(grep lua_package_path "$work/nginx.conf")"
grep -q 'lua_package_cpath "/usr/local/lib/lua/5.1/?.so;;";' "$work/nginx.conf" \
  && ok "cleanup preserved the user lua_package_cpath" \
  || ko "cleanup damaged lua_package_cpath: $(grep lua_package_cpath "$work/nginx.conf")"

echo "== cleanup-nginx-tree =="
cat > "$work/nginx.conf" <<'EOF'
http {
    include vhost/*.conf;
    server { listen 80; rewrite_by_lua_file /opt/verynginx/on_rewrite.lua; }
}
EOF
cat > "$work/nginx/conf/vhost/example.com.conf" <<'EOF'
server {
    listen 80;
    access_by_lua_file /opt/verynginx/on_access.lua;
    location /verynginx/static/ { alias /opt/verynginx/dashboard/; }
}
EOF
# cleanup-nginx-tree reads the given nginx.conf; use the fake web tree.
cp "$work/nginx.conf" "${web_install_dir}/conf/nginx.conf"
python3 "$verynginx_tool_py" cleanup-nginx-tree "${web_install_dir}/conf/nginx.conf" --prefix /opt/verynginx >/dev/null
grep -q 'on_access.lua\|verynginx' "${web_install_dir}/conf/vhost/example.com.conf" \
  && ko "cleanup-nginx-tree left vhost injections behind" \
  || ok "cleanup-nginx-tree cleaned the included vhost"
grep -q 'on_rewrite.lua\|verynginx' "${web_install_dir}/conf/nginx.conf" \
  && ko "cleanup-nginx-tree left nginx.conf injections behind" \
  || ok "cleanup-nginx-tree cleaned nginx.conf"

echo "== seed-admin =:"
printf '{"admin": [], "security": {}}\n' > "$work/config.json"
VN_ADMIN_PASSWORD='secret123' VN_CONFIG="$work/config.json" VN_USER='verynginx' \
  python3 "$verynginx_tool_py" seed-admin >/dev/null
grep -q '"password_hash": "p1\$600000\$' "$work/config.json" \
  && ok "seed-admin wrote a p1 PBKDF2 hash" \
  || ko "seed-admin hash format is wrong"
grep -q '"session_secret": "[0-9a-f]\{64\}"' "$work/config.json" \
  && ok "seed-admin generated a session secret" \
  || ko "seed-admin did not generate a session secret"

echo "== VeryNginx admin password seeding =="
_rand_pw=$(_verynginx_random_password)
[ "${#_rand_pw}" -ge 12 ] \
  && ok "random admin password generator returns a 12+ character secret" \
  || ko "random admin password generator returned [${_rand_pw}]"
mkdir -p "$work/pw-src/verynginx/configs" "$work/no-rng"
printf '{"admin": [], "security": {}}\n' > "$work/pw-src/verynginx/configs/config.default.json"
cat > "$work/no-rng/openssl" <<'EOF'
#!/bin/bash
exit 1
EOF
cat > "$work/no-rng/dd" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod +x "$work/no-rng/openssl" "$work/no-rng/dd"
_saved_vn_install_dir="$verynginx_install_dir"
verynginx_install_dir="$work/pw-fail-prefix"
rm -rf "$verynginx_install_dir"
if PATH="$work/no-rng:$PATH" _verynginx_prepare_admin "$work/pw-src" >"$work/pw-fail.out" 2>&1; then
  ko "prepare_admin succeeded when both RNG paths failed"
else
  ok "prepare_admin fails closed when random password generation fails"
fi
grep -q 'Failed to generate a random VeryNginx admin password' "$work/pw-fail.out" \
  && ok "prepare_admin reports random password generation failure" \
  || ko "prepare_admin did not report the RNG failure"
if grep -q 'password_hash' "$verynginx_install_dir/configs/config.json" 2>/dev/null; then
  ko "prepare_admin wrote a password hash after RNG failure"
else
  ok "prepare_admin left no seeded admin hash after RNG failure"
fi
verynginx_install_dir="$work/pw-ok-prefix"
rm -rf "$verynginx_install_dir"
if _verynginx_prepare_admin "$work/pw-src" >"$work/pw-ok.out" 2>&1; then
  grep -q 'password_hash' "$verynginx_install_dir/configs/config.json" \
    && ok "prepare_admin seeds a hashed password with the generated secret" \
    || ko "prepare_admin returned success without writing a password hash"
else
  ko "prepare_admin failed with a working RNG"
fi
rm -rf "$verynginx_install_dir"
verynginx_install_dir="$_saved_vn_install_dir"
unset _rand_pw _saved_vn_install_dir

echo "== package/resolver/comment cleanup safety =="
cat > "$work/safety.conf" <<'EOF'
http {
    # user note about VeryNginx deployment
    # VeryNginx v2 - server-level handlers (WAF for all requests)
    lua_package_path "/data/myverynginx/?.lua;/opt/verynginx/?.lua;/usr/share/lua/5.1/?.lua;;";
    lua_package_cpath "/opt/verynginx/?.so;/usr/share/lua/5.1/?.so;;";
    resolver 8.8.8.8 1.1.1.1 valid=30s;
    # VeryNginx v2 - resolver (managed)
    resolver 127.0.0.1 valid=10s;
    server {
        listen 80;
        rewrite_by_lua_file /opt/verynginx/on_rewrite.lua;
    }
}
EOF
python3 "$verynginx_tool_py" cleanup-nginx-conf "$work/safety.conf" --prefix /opt/verynginx >/dev/null
grep -q '/data/myverynginx' "$work/safety.conf"   && ok "cleanup keeps user paths containing the verynginx substring"   || ko "cleanup removed a user lua_package_path segment"
grep -q 'resolver 8.8.8.8' "$work/safety.conf"   && ok "cleanup keeps a bare resolver 8.8.8.8 configured by the user"   || ko "cleanup removed the user's resolver"
grep -q 'user note about VeryNginx' "$work/safety.conf"   && ok "cleanup keeps a user comment that mentions VeryNginx"   || ko "cleanup removed the user's comment"
! grep -q '/opt/verynginx/\?\.lua' "$work/safety.conf" \
  && ok "cleanup drops the VeryNginx lua_package_path segment" \
  || ko "cleanup left the VeryNginx lua_package_path segment"
! grep -q 'VeryNginx v2 - server-level handlers' "$work/safety.conf" \
  && ok "cleanup drops upstream VeryNginx marker comments" \
  || ko "cleanup left an upstream marker comment"

echo "== cleanup is limited to the exact normalized prefix =="
cat > "$work/same-names.conf" <<'EOF'
http {
    include /srv/user/nginx_conf/in_http_block.conf;
    include "/home/ops/nginx_conf/in_server_block.conf";
    include /srv/user/nginx_conf/tls-fingerprint.conf;
    include /opt/verynginx-other/nginx_conf/in_server_block.conf;
    include /opt/verynginx/nginx_conf/in_http_block.conf;
    include "/opt/verynginx/nginx_conf/tls-fingerprint.conf";
    server {
        rewrite_by_lua_file /srv/user/on_rewrite.lua;
        access_by_lua_file /opt/verynginx-other/on_access.lua;
        log_by_lua_file /opt/verynginx2/on_log.lua;
        rewrite_by_lua_file /opt/verynginx/on_rewrite.lua;
        access_by_lua_file "/opt/verynginx/on_access.lua";
    }
}
EOF
python3 "$verynginx_tool_py" cleanup-nginx-conf "$work/same-names.conf" --prefix /opt/verynginx/ >/dev/null
grep -qF 'include /srv/user/nginx_conf/in_http_block.conf;' "$work/same-names.conf" \
  && grep -qF 'include "/home/ops/nginx_conf/in_server_block.conf";' "$work/same-names.conf" \
  && grep -qF 'include /srv/user/nginx_conf/tls-fingerprint.conf;' "$work/same-names.conf" \
  && grep -qF 'include /opt/verynginx-other/nginx_conf/in_server_block.conf;' "$work/same-names.conf" \
  && grep -qF 'rewrite_by_lua_file /srv/user/on_rewrite.lua;' "$work/same-names.conf" \
  && grep -qF 'access_by_lua_file /opt/verynginx-other/on_access.lua;' "$work/same-names.conf" \
  && grep -qF 'log_by_lua_file /opt/verynginx2/on_log.lua;' "$work/same-names.conf" \
  && ok "cleanup preserves user same-named on_*.lua / in_*.conf / tls-fingerprint.conf files" \
  || ko "cleanup deleted user config outside the exact prefix"
! grep -qF '/opt/verynginx/' "$work/same-names.conf" \
  && ! grep -qF 'access_by_lua_file "/opt/verynginx/on_access.lua";' "$work/same-names.conf" \
  && ok "cleanup removes hooks and includes belonging to the normalized prefix" \
  || ko "cleanup left normalized-prefix artifacts behind"

cat > "$work/custom-prefix.conf" <<'EOF'
http {
    lua_package_path "/opt/verynginx/?.lua;/data/vn2/?.lua;/usr/share/lua/5.1/?.lua;;";
    include /opt/verynginx/nginx_conf/in_http_block.conf;
    include /data/vn2/nginx_conf/in_http_block.conf;
    server {
        access_by_lua_file /opt/verynginx/on_access.lua;
        access_by_lua_file /data/vn2/on_access.lua;
    }
}
EOF
python3 "$verynginx_tool_py" cleanup-nginx-conf "$work/custom-prefix.conf" --prefix /data/vn2 >/dev/null
grep -qF '/opt/verynginx/?.lua' "$work/custom-prefix.conf" \
  && grep -qF 'include /opt/verynginx/nginx_conf/in_http_block.conf;' "$work/custom-prefix.conf" \
  && grep -qF 'access_by_lua_file /opt/verynginx/on_access.lua;' "$work/custom-prefix.conf" \
  && ! grep -qF '/data/vn2' "$work/custom-prefix.conf" \
  && ok "custom-prefix cleanup leaves the default prefix and user config untouched" \
  || ko "custom-prefix cleanup did not stay within its prefix"

cp "$work/custom-prefix.conf" "$work/bad-prefix.conf"
if python3 "$verynginx_tool_py" cleanup-nginx-conf "$work/bad-prefix.conf" --prefix '../vn' >/dev/null 2>&1; then
  ko "cleanup accepted a relative/unsafe prefix"
else
  cmp -s "$work/custom-prefix.conf" "$work/bad-prefix.conf" \
    && ok "cleanup rejects a relative/unsafe prefix without editing config" \
    || ko "cleanup edited config before rejecting an unsafe prefix"
fi

echo "== cleanup handles real upstream markers without touching user config =="
cat > "$work/upstream-shape.conf" <<'EOF'
http {
    env SSL_CERT_FILE=/user/ca.pem;
    lua_code_cache off;
    lua_ssl_trusted_certificate /user/ca.pem;
    lua_ssl_verify_depth 5;
    map $http_upgrade $connection_upgrade { default upgrade; '' close; }
    # VeryNginx is enabled by the operator
    init_by_lua_block { require("my.app").init() }
    init_worker_by_lua_block { require("my.app").worker() }
    init_worker_by_lua_block { my.init_worker() }
    # VeryNginx v2 - CA bundle for cosocket TLS verification
    env SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt;
    # VeryNginx v2 - trust chain for cosocket TLS verification
    lua_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
    lua_ssl_verify_depth 2;
    # VeryNginx v2 - main process initialization
    init_by_lua_block {
        require("core.init").init()
    }
    # VeryNginx v2 - worker-level timers
    init_worker_by_lua_block {
        require("core.init").init_worker()
    }
    # VeryNginx v2 - WebSocket connection upgrade
    map $http_upgrade $connection_upgrade {
        default upgrade;
        '' close;
    }
    lua_package_path "/usr/local/lib/lua/5.1/?.lua;/opt/verynginx/?.lua;;"; # vn2-managed
    # VeryNginx v2 - server-level handlers (WAF for all requests)
    rewrite_by_lua_file /opt/verynginx/on_rewrite.lua;
    include "/opt/verynginx/nginx_conf/in_http_block.conf";
}
EOF
python3 "$verynginx_tool_py" cleanup-nginx-conf "$work/upstream-shape.conf" --prefix /opt/verynginx >/dev/null
grep -qF 'env SSL_CERT_FILE=/user/ca.pem;' "$work/upstream-shape.conf" \
  && grep -qF 'lua_code_cache off;' "$work/upstream-shape.conf" \
  && grep -qF 'lua_ssl_trusted_certificate /user/ca.pem;' "$work/upstream-shape.conf" \
  && grep -qF 'lua_ssl_verify_depth 5;' "$work/upstream-shape.conf" \
  && grep -qF 'require("my.app").init()' "$work/upstream-shape.conf" \
  && grep -qF 'require("my.app").worker()' "$work/upstream-shape.conf" \
  && grep -qF 'my.init_worker()' "$work/upstream-shape.conf" \
  && grep -qF '# VeryNginx is enabled by the operator' "$work/upstream-shape.conf" \
  && [ "$(grep -c 'map \$http_upgrade \$connection_upgrade' "$work/upstream-shape.conf")" -eq 1 ] \
  && ok "cleanup keeps unmarked user env/lua_ssl/init/map/lua_code_cache config and comments" \
  || ko "cleanup removed user-owned generic directives"
! grep -qE 'core\.init|/etc/ssl/certs/ca-certificates\.crt|vn2-managed|in_http_block\.conf|/opt/verynginx' "$work/upstream-shape.conf" \
  && ok "cleanup removes marked upstream env/lua_ssl/init/map, inline vn2-managed and quoted include" \
  || ko "cleanup left upstream markers or quoted includes behind"
cat > "$work/upstream-env-space.conf" <<'EOF'
env SSL_CERT_FILE /space/separated.pem;
# VeryNginx v2 - CA bundle for cosocket TLS verification
env SSL_CERT_FILE=/equal/sign.pem;
EOF
python3 "$verynginx_tool_py" cleanup-nginx-conf "$work/upstream-env-space.conf" --prefix /opt/verynginx >/dev/null
grep -qF 'env SSL_CERT_FILE /space/separated.pem;' "$work/upstream-env-space.conf" \
  && ! grep -q '/equal/sign.pem' "$work/upstream-env-space.conf" \
  && ok "marked env SSL_CERT_FILE cleanup matches the upstream '=' form and keeps user space form" \
  || ko "marked env SSL_CERT_FILE cleanup is wrong"
cat > "$work/only-vn-path.conf" <<'EOF'
http {
    lua_package_path "/opt/verynginx/?.lua;;"; # vn2-managed
    lua_package_cpath "/opt/verynginx/?.so";
}
EOF
python3 "$verynginx_tool_py" cleanup-nginx-conf "$work/only-vn-path.conf" --prefix /opt/verynginx >/dev/null
! grep -qE 'lua_package_(path|cpath)|^[[:space:]]*;' "$work/only-vn-path.conf" \
  && ok "cleanup removes lua_package_path/cpath lines containing only VeryNginx paths" \
  || ko "cleanup left a bare semicolon or VeryNginx-only package path behind"

echo "== nested include cleanup =="
mkdir -p "$work/nest/conf/extra"
cat > "$work/nest/conf/nginx.conf" <<'EOF'
http {
    include vhost/*.conf;
}
EOF
mkdir -p "$work/nest/conf/vhost"
cat > "$work/nest/conf/vhost/a.conf" <<'EOF'
server {
    listen 80;
    include ../extra/b.conf;
}
EOF
cat > "$work/nest/conf/extra/b.conf" <<'EOF'
server {
    listen 81;
    access_by_lua_file /opt/verynginx/on_access.lua;
}
EOF
python3 "$verynginx_tool_py" cleanup-nginx-tree "$work/nest/conf/nginx.conf" --prefix /opt/verynginx >/dev/null
! grep -q 'on_access.lua' "$work/nest/conf/extra/b.conf" \
  && ok "cleanup-nginx-tree follows nested includes" \
  || ko "cleanup-nginx-tree missed a nested include"

mkdir -p "$work/qnest/conf/vhost"
cat > "$work/qnest/conf/nginx.conf" <<'EOF'
http {
    include "vhost/*.conf";
}
EOF
cat > "$work/qnest/conf/vhost/q.conf" <<'EOF'
server {
    listen 80;
    access_by_lua_file /opt/verynginx/on_access.lua;
}
EOF
python3 "$verynginx_tool_py" cleanup-nginx-tree "$work/qnest/conf/nginx.conf" --prefix /opt/verynginx >/dev/null
! grep -q 'on_access.lua' "$work/qnest/conf/vhost/q.conf" \
  && ok "cleanup-nginx-tree follows quoted include paths" \
  || ko "cleanup-nginx-tree missed a quoted include path"

echo "== upstream prompt guard =="
_verynginx_upstream_prompts_changed /dev/null \
  && ok "missing upstream prompts are detected" \
  || ko "prompt guard did not flag an empty script"
cat > "$work/upstream.sh" <<'EOF'
confirm "Patch nginx.conf to enable VeryNginx?" DO_PATCH "y"
confirm "Install Firewall Helper for kernel IP blocking?" DO_HELPER "y"
EOF
if _verynginx_upstream_prompts_changed "$work/upstream.sh"; then
  ko "prompt guard rejected the reviewed upstream prompts"
else
  ok "prompt guard accepts the reviewed upstream prompts"
fi
cat > "$work/upstream-changed.sh" <<'EOF'
confirm "Patch nginx.conf to enable VeryNginx?" DO_PATCH "y"
confirm "Install a different helper?" DO_HELPER "y"
EOF
_verynginx_upstream_prompts_changed "$work/upstream-changed.sh" \
  && ok "prompt guard catches a renamed upstream prompt" \
  || ko "prompt guard missed a renamed upstream prompt"

echo "== vhost hooks follow installed template =="
mkdir -p "${verynginx_install_dir}/nginx_conf" "${verynginx_install_dir}/dashboard"
cat > "${verynginx_install_dir}/nginx_conf/in_server_block.conf" <<'EOF'
# VeryNginx v2 - server block configuration
set $vn_proxy_scheme "http";
set $vn_proxy_peer '';
set $vn_proxy_upstream '';
set $vn_proxy_node '';
rewrite_by_lua_file /opt/verynginx/on_rewrite.lua;
location / {
    try_files $uri $uri/ /index.html;
    add_header X-Brace "{";
    location /nested {
        return 200;
    }
}
location @vn_proxy {
    proxy_pass $vn_proxy_scheme://vn_dynamic_upstream;
}
location @vn_proxy_ws {
    proxy_pass $vn_proxy_scheme://vn_dynamic_upstream;
}
location /verynginx/static/ {
    alias /opt/verynginx/dashboard/;
    expires epoch;
}
location /verynginx/ {
}
EOF
hooks=$(verynginx_vhost_hooks "${verynginx_install_dir}")
echo "$hooks" | grep -q "rewrite_by_lua_file ${verynginx_install_dir}/on_rewrite.lua" \
  && ok "vhost hooks rewrite prefix paths from the upstream template" \
  || ko "vhost hooks did not rewrite the prefix"
echo "$hooks" | grep -q 'location @vn_proxy' && echo "$hooks" | grep -q 'location @vn_proxy_ws' \
  && echo "$hooks" | grep -qF 'set $vn_proxy_upstream' && echo "$hooks" | grep -q 'location /verynginx/static/' \
  && ok "vhost hooks include @vn_proxy, @vn_proxy_ws, M10 vars and dashboard static" \
  || ko "vhost hooks are missing upstream blocks"
! echo "$hooks" | grep -q 'try_files \$uri \$uri/ /index.html' \
  && ! echo "$hooks" | grep -q 'X-Brace' \
  && ! echo "$hooks" | grep -q 'location /nested' \
  && ok "vhost hooks drop the upstream location / fallback including nested content" \
  || ko "vhost hooks kept the upstream location / fallback or leaked nested content"

mkdir -p "$work/emptybin" "$work/failpy"
cat > "$work/failpy/python3" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod +x "$work/failpy/python3"
if PATH="$work/emptybin" verynginx_vhost_hooks "${verynginx_install_dir}" >/dev/null 2>&1; then
  ko "vhost hooks reported success without python3"
else
  ok "vhost hooks fail when python3 is missing"
fi
if PATH="$work/failpy:$PATH" verynginx_vhost_hooks "${verynginx_install_dir}" >/dev/null 2>&1; then
  ko "vhost hooks reported success when python3 failed"
else
  ok "vhost hooks fail when the renderer exits non-zero"
fi
mkdir -p "$work/vn-notemplate"
fallback_hooks=$(verynginx_vhost_hooks "$work/vn-notemplate")
echo "$fallback_hooks" | grep -q 'location @vn_proxy' \
  && echo "$fallback_hooks" | grep -q 'location @vn_proxy_ws' \
  && echo "$fallback_hooks" | grep -qF 'set $vn_proxy_host' \
  && echo "$fallback_hooks" | grep -qF 'set $vn_proxy_peer' \
  && echo "$fallback_hooks" | grep -qF 'set $vn_proxy_upstream' \
  && echo "$fallback_hooks" | grep -qF 'set $vn_proxy_node' \
  && echo "$fallback_hooks" | grep -q 'proxy_pass \$vn_proxy_scheme://vn_dynamic_upstream' \
  && echo "$fallback_hooks" | grep -q 'location /verynginx/' \
  && echo "$fallback_hooks" | grep -q 'access_by_lua_file' \
  && ok "vhost hooks fallback includes proxy vars, @vn_proxy, @vn_proxy_ws and dashboard locations" \
  || ko "vhost hooks fallback is incomplete"

echo "== bundled VeryNginx contract =="
_upstream="$ROOT/VeryNginx"
if [ ! -f "$_upstream/install-lnmp.sh" ]; then
  ko "bundled VeryNginx source is missing"
else
  bash -n "$_upstream/install-lnmp.sh" \
    && ! _verynginx_upstream_prompts_changed "$_upstream/install-lnmp.sh" \
    && ok "bundled VeryNginx installer parses and keeps the reviewed prompts" \
    || ko "bundled VeryNginx installer prompt contract drifted"
  _real_vn="$work/real-upstream-prefix"
  rm -rf "$_real_vn"
  mkdir -p "$_real_vn"
  cp -a "$_upstream/verynginx/." "$_real_vn/"
  _real_hooks=$(verynginx_vhost_hooks "$_real_vn")
  printf '%s\n' "$_real_hooks" | grep -qF "rewrite_by_lua_file ${_real_vn}/on_rewrite.lua;" \
    && printf '%s\n' "$_real_hooks" | grep -qF "access_by_lua_file ${_real_vn}/on_access.lua;" \
    && printf '%s\n' "$_real_hooks" | grep -qF "log_by_lua_file ${_real_vn}/on_log.lua;" \
    && printf '%s\n' "$_real_hooks" | grep -qF 'location @vn_proxy' \
    && printf '%s\n' "$_real_hooks" | grep -qF 'location /verynginx/static/' \
    && ! printf '%s\n' "$_real_hooks" | grep -qF 'try_files $uri $uri/ /index.html;' \
    && ok "vhost hooks render the bundled in_server_block.conf without its location / fallback" \
    || ko "vhost hooks rendering of the bundled template is wrong"
  _real_tls=$(verynginx_tls_fingerprint_include "$_real_vn")
  [ "$_real_tls" = "include ${_real_vn}/nginx_conf/tls-fingerprint.conf;" ] \
    && ok "bundled VeryNginx ships the TLS fingerprint snippet used by SSL vhosts" \
    || ko "bundled VeryNginx TLS fingerprint helper output is [$_real_tls]"
  cp "$_upstream/verynginx/configs/config.default.json" "$work/real-config.json"
  VN_ADMIN_PASSWORD='real-config-test' VN_CONFIG="$work/real-config.json" VN_USER='verynginx' \
    python3 "$verynginx_tool_py" seed-admin >/dev/null
  if python3 - "$work/real-config.json" <<'PY'
import json
import sys

config = json.load(open(sys.argv[1], encoding='utf-8'))
admin = config['admin'][0]
assert config.get('version') == '2.0'
assert admin['user'] == 'verynginx'
assert admin['enable'] is True
assert admin['password'] is None
assert admin['password_hash'].startswith('p1$600000$')
assert len(config['security'].get('session_secret', '')) == 64
PY
  then
    ok "seed-admin upgrades the bundled config.default.json with PBKDF2 and session secret"
  else
    ko "seed-admin did not preserve/upgrade the bundled config template"
  fi
fi

echo "== bundled VeryNginx source resolution =="
if grep -qE '^verynginx_(commit|ref)=' "$ROOT/options.conf"; then
  ko "options.conf still carries dual-repo VeryNginx pin/ref settings"
else
  ok "options.conf has no dual-repo pin/ref settings"
fi
[ -f "$ROOT/VeryNginx/install-lnmp.sh" ] \
  && [ -f "$ROOT/VeryNginx/verynginx/configs/config.default.json" ] \
  && [ -f "$ROOT/VeryNginx/verynginx/on_access.lua" ] \
  && ok "VeryNginx is tracked in-tree under VeryNginx/" \
  || ko "bundled VeryNginx source is incomplete"
_saved_src="$verynginx_src_dir"
_saved_current_dir="$current_dir"
verynginx_src_dir=""
current_dir="$ROOT"
[ "$(_verynginx_source_dir)" = "$ROOT/VeryNginx" ] \
  && ok "default source resolves to the bundled VeryNginx directory" \
  || ko "default source did not resolve to bundled VeryNginx"

mkdir -p "$work/custom-vn/verynginx/configs"
printf '#!/bin/bash\nexit 0\n' > "$work/custom-vn/install-lnmp.sh"
printf '{"admin": []}\n' > "$work/custom-vn/verynginx/configs/config.default.json"
: > "$work/custom-vn/verynginx/on_access.lua"
verynginx_src_dir="$work/custom-vn"
[ "$(_verynginx_source_dir)" = "$work/custom-vn" ] \
  && ok "VERYNGINX_SRC_DIR override selects a custom source directory" \
  || ko "custom source override was not honored"

verynginx_src_dir="$work/custom-vn-broken"
mkdir -p "$work/custom-vn-broken"
if _verynginx_source_dir >/dev/null 2>&1; then
  ko "incomplete source override was accepted"
else
  ok "incomplete source override is rejected"
fi

verynginx_src_dir=""
current_dir="$work/no-bundled-vn"
mkdir -p "$current_dir"
if _verynginx_source_dir >/dev/null 2>&1; then
  ko "missing bundled VeryNginx directory was accepted"
else
  ok "missing bundled VeryNginx directory is rejected"
fi
verynginx_src_dir="$_saved_src"
current_dir="$_saved_current_dir"

echo "== legacy ngx_lua_waf cleanup =="
mkdir -p "${web_install_dir}/conf/waf"
: > "${web_install_dir}/conf/waf.conf"
cat > "${web_install_dir}/conf/nginx.conf" <<'EOF'
http {
    include waf.conf;
}
EOF
_verynginx_remove_legacy_lua_waf
[ ! -e "${web_install_dir}/conf/waf" ] && [ ! -e "${web_install_dir}/conf/waf.conf" ] \
  && ! grep -q 'include waf.conf;' "${web_install_dir}/conf/nginx.conf" \
  && ok "legacy ngx_lua_waf include and files are removed" \
  || ko "legacy ngx_lua_waf cleanup was incomplete"

echo "== preserve configs on uninstall =="
mkdir -p "$work/vn2/configs"
: > "$work/vn2/configs/waf-rules.json"
: > "$work/vn2/VERSION"
_verynginx_keep_configs "$work/vn2" >/dev/null
[ -d "$work/vn2_configs_bak_"* ] && [ ! -d "$work/vn2/configs" ] \
  && ok "configs and VERSION are moved to a sibling backup" \
  || ko "configs were not preserved"

mkdir -p "$work/vn-slash/configs"
: > "$work/vn-slash/configs/waf-rules.json"
_verynginx_keep_configs "$work/vn-slash/" >/dev/null
slash_bak=$(find "$work" -maxdepth 1 -type d -name 'vn-slash_configs_bak_*' | head -1)
[ -n "$slash_bak" ] && [ -f "$slash_bak/waf-rules.json" ] \
  && [ ! -e "$work/vn-slash/configs" ] \
  && ok "trailing-slash prefix still preserves configs in a sibling backup" \
  || ko "trailing-slash prefix put the config backup inside the install prefix"
unsafe_ok=y
for bad_prefix in "" "/" "../vn" "/tmp/../etc" "/tmp//vn" "/tmp/./vn"; do
  if _verynginx_safe_prefix "$bad_prefix" >/dev/null 2>&1; then
    unsafe_ok=n
  fi
done
[ "$unsafe_ok" = y ] && [ "$(_verynginx_safe_prefix '/data/vn///')" = "/data/vn" ] \
  && ok "unsafe prefixes are rejected and trailing slashes are normalized" \
  || ko "prefix validation/normalization is wrong"

echo "== already-installed install is a no-op =="
cat > "$work/fake-bin/nonroot-id" <<'EOF'
#!/bin/bash
if [ "$1" = "-u" ]; then
  echo 1000
fi
exit 0
EOF
chmod +x "$work/fake-bin/nonroot-id"
_saved_id="$verynginx_id"
verynginx_id="$work/fake-bin/nonroot-id"
if verynginx_check_prereqs >/dev/null 2>&1; then
  ko "install prerequisite check accepted a non-root uid"
else
  ok "install prerequisite check rejects a non-root uid"
fi
verynginx_id="$_saved_id"
mkdir -p "${verynginx_install_dir}/configs"
: > "${verynginx_install_dir}/on_access.lua"
: > "${verynginx_install_dir}/configs/config.json"
cat > "${web_install_dir}/conf/nginx.conf" <<'EOF'
http {
    lua_shared_dict vn_config 2m;
    server { rewrite_by_lua_file /opt/verynginx/on_rewrite.lua; }
}
EOF
install_verynginx >/dev/null 2>&1
[ $? -eq 0 ] && ok "install_verynginx exits 0 when VeryNginx is already installed" \
  || ko "already-installed path returned non-zero"

echo "== uninstall cleans nginx.conf and keeps configs =="
mkdir -p "${verynginx_install_dir}/configs"
: > "${verynginx_install_dir}/on_access.lua"
: > "${verynginx_install_dir}/configs/waf-rules.json"
cat > "${web_install_dir}/conf/nginx.conf" <<EOF
user www www;
http {
    lua_shared_dict vn_config 2m;
    server {
        rewrite_by_lua_file ${verynginx_install_dir}/on_rewrite.lua;
        access_by_lua_file ${verynginx_install_dir}/on_access.lua;
    }
}
EOF
: > "$FAKE_LOG"
: > "$RELOAD_LOG"
touch "$verynginx_systemd_dir/firewall-helper.service" \
  "$verynginx_systemd_dir/firewall-helper.socket" \
  "$verynginx_helper_bin"
ln -sf /etc/systemd/system/firewall-helper.service \
  "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service"
ln -sf /etc/systemd/system/firewall-helper.socket \
  "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket"
mkdir -p "$verynginx_runtime_dir"
: > "$verynginx_runtime_dir/firewall-helper.sock"
uninstall_verynginx >/dev/null 2>&1
[ $? -eq 0 ] && [ ! -d "${verynginx_install_dir}" ]   && ! grep -q 'on_access.lua\|verynginx' "${web_install_dir}/conf/nginx.conf"   && [ -d "${verynginx_install_dir}_configs_bak_"* ]   && ok "uninstall removes the prefix, cleans nginx.conf and keeps configs"   || ko "uninstall cleanup was incomplete"
[ ! -e "$verynginx_systemd_dir/firewall-helper.service" ] \
  && [ ! -e "$verynginx_systemd_dir/firewall-helper.socket" ] \
  && [ ! -e "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service" ] \
  && [ ! -e "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket" ] \
  && [ ! -e "$verynginx_helper_bin" ] && [ ! -e "$verynginx_runtime_dir" ] \
  && ok "uninstall removes firewall-helper units, enable symlinks, binary and runtime dir" \
  || ko "firewall-helper uninstall left artifacts behind"
grep -q '^systemctl disable firewall-helper.service$' "$FAKE_LOG" \
  && grep -q '^gpasswd -d www verynginx$' "$FAKE_LOG" \
  && grep -q '^userdel verynginx$' "$FAKE_LOG" \
  && grep -q '^groupdel verynginx$' "$FAKE_LOG" \
  && ok "uninstall disables the helper service and removes verynginx membership/user/group" \
  || ko "firewall-helper service disable or account cleanup was skipped"
: > "$FAKE_LOG"
_verynginx_remove_firewall_helper
if grep -qE '^(gpasswd|userdel|groupdel) ' "$FAKE_LOG"; then
  ko "helper cleanup deleted accounts even without any helper artifacts"
else
  ok "helper cleanup leaves pre-existing accounts alone when no helper was present"
fi

echo "== install failure rolls back main conf, included vhosts and helper =="
mkdir -p "${web_install_dir}/conf/waf"
: > "${web_install_dir}/conf/waf.conf"
cat > "${web_install_dir}/conf/nginx.conf" <<'EOF'
user www www;
http {
    include waf.conf;
    include vhost/*.conf;
}
EOF
cat > "${web_install_dir}/conf/vhost/example.com.conf" <<'EOF'
server {
    listen 80;
    server_name example.test;
    location ~ \.php$ {
        fastcgi_pass unix:/run/php-fpm.sock;
    }
}
EOF
cp "${web_install_dir}/conf/vhost/example.com.conf" "$work/vhost.before"
cp "${web_install_dir}/conf/nginx.conf" "$work/nginx.before"
mkdir -p "$work/fake-src/verynginx/configs"
: > "$work/fake-src/verynginx/on_access.lua"
printf '{"admin": [], "security": {}}\n' > "$work/fake-src/verynginx/configs/config.default.json"
account_state="$work/account-state"
mkdir -p "$account_state"
cat > "$work/fake-bin/state-getent" <<EOF
#!/bin/bash
if [ "\$1" = "group" ] && [ "\$2" = "verynginx" ]; then
  [ -f "$account_state/group" ] && exit 0
  exit 2
fi
if [ "\$1" = "passwd" ] && [ "\$2" = "verynginx" ]; then
  [ -f "$account_state/user" ] && exit 0
  exit 2
fi
exit 2
EOF
cat > "$work/fake-bin/state-id" <<EOF
#!/bin/bash
if [ "\$1" = "-u" ]; then
  echo 0
  exit 0
fi
if [ "\$1" = "-nG" ]; then
  if [ -f "$account_state/member" ]; then
    echo "www verynginx"
  else
    echo "www"
  fi
  exit 0
fi
exit 0
EOF
chmod +x "$work/fake-bin/state-getent" "$work/fake-bin/state-id"
cat > "$work/fake-src/install-lnmp.sh" <<EOF
#!/bin/bash
# confirm "Patch nginx.conf to enable VeryNginx?" DO_PATCH "y"
# confirm "Install Firewall Helper for kernel IP blocking?" DO_HELPER "y"
cat >/dev/null || true
echo '# partial upstream patch' >> "${web_install_dir}/conf/nginx.conf"
echo '# VeryNginx: expose PHP-FPM status to the panel (loopback only)' >> "${web_install_dir}/conf/vhost/example.com.conf"
echo 'include ${work}/vn-install-fail/nginx_conf/tls-fingerprint.conf;' >> "${web_install_dir}/conf/vhost/example.com.conf"
echo 'managed-paths' > "${web_install_dir}/conf/nginx.conf.vn_lpp"
mkdir -p "${verynginx_runtime_dir}"
: > "${verynginx_runtime_dir}/firewall-helper.sock"
touch "${verynginx_systemd_dir}/firewall-helper.service" \
  "${verynginx_systemd_dir}/firewall-helper.socket" \
  "${verynginx_helper_bin}"
touch "$account_state/group" "$account_state/user" "$account_state/member"
exit 1
EOF
chmod +x "$work/fake-src/install-lnmp.sh"
git -C "$work/fake-src" init -q
git -C "$work/fake-src" config user.email test@example.invalid
git -C "$work/fake-src" config user.name test
git -C "$work/fake-src" add -A
git -C "$work/fake-src" commit -qm "failing upstream fixture"
_old_vn_dir="$verynginx_install_dir"
_old_src_dir="$verynginx_src_dir"
_old_getent="$verynginx_getent"
_old_id="$verynginx_id"
verynginx_install_dir="$work/vn-install-fail"
verynginx_src_dir="$work/fake-src"
verynginx_getent="$work/fake-bin/state-getent"
verynginx_id="$work/fake-bin/state-id"
: > "$FAKE_LOG"
if install_verynginx >/dev/null 2>&1; then
  ko "failing upstream installer was reported as success"
else
  ok "failing upstream installer returns non-zero"
fi
[ -e "${web_install_dir}/conf/waf" ] && [ -e "${web_install_dir}/conf/waf.conf" ] \
  && cmp -s "$work/nginx.before" "${web_install_dir}/conf/nginx.conf" \
  && ! grep -q 'partial upstream patch' "${web_install_dir}/conf/nginx.conf" \
  && [ ! -e "${web_install_dir}/conf/nginx.conf.vn_lpp" ] \
  && [ ! -d "${verynginx_install_dir}" ] \
  && ls "${web_install_dir}"/conf/nginx.conf.lnmp-pre-verynginx.* >/dev/null 2>&1 \
  && ok "install failure preserves legacy WAF, restores nginx.conf and keeps backup" \
  || ko "install failure damaged legacy WAF or nginx.conf"
cmp -s "$work/vhost.before" "${web_install_dir}/conf/vhost/example.com.conf" \
  && ! grep -q 'php-fpm_status\|tls-fingerprint' "${web_install_dir}/conf/vhost/example.com.conf" \
  && ok "install failure restores included vhost /php-fpm_status and TLS hook edits" \
  || ko "install failure left included vhost edits behind"
[ ! -e "${verynginx_systemd_dir}/firewall-helper.service" ] \
  && [ ! -e "${verynginx_systemd_dir}/firewall-helper.socket" ] \
  && [ ! -e "${verynginx_helper_bin}" ] \
  && [ ! -e "${verynginx_runtime_dir}" ] \
  && ok "install failure removes newly created firewall-helper artifacts" \
  || ko "install failure left firewall-helper artifacts behind"
grep -q '^gpasswd -d www verynginx$' "$FAKE_LOG" \
  && grep -q '^userdel verynginx$' "$FAKE_LOG" \
  && grep -q '^groupdel verynginx$' "$FAKE_LOG" \
  && ok "install failure removes accounts/groups created by the failed install" \
  || ko "install failure did not roll back created verynginx accounts/groups"
verynginx_install_dir="$_old_vn_dir"
verynginx_src_dir="$_old_src_dir"
verynginx_getent="$_old_getent"
verynginx_id="$_old_id"

echo "== rollback restores pre-existing helper artifacts =="
touch "${verynginx_systemd_dir}/firewall-helper.service"
printf 'old-unit\n' > "${verynginx_systemd_dir}/firewall-helper.service"
mkdir -p "$work/rollback-pre"
_rollback_snap="$work/rollback-pre/snap"
mkdir -p "$_rollback_snap"
cp "$work/nginx.before" "${web_install_dir}/conf/nginx.conf"
_verynginx_snapshot_configs "${web_install_dir}/conf/nginx.conf" "$_rollback_snap" >/dev/null 2>&1
_verynginx_snapshot_helper_state "$_rollback_snap" "${web_install_dir}/conf/nginx.conf" >/dev/null 2>&1
printf 'new-unit\n' > "${verynginx_systemd_dir}/firewall-helper.service"
touch "${verynginx_helper_bin}"
mkdir -p "${verynginx_runtime_dir}"
: > "${verynginx_runtime_dir}/firewall-helper.sock"
_verynginx_rollback_install "${web_install_dir}/conf/nginx.conf" \
  "$work/nginx.before" "$_rollback_snap" >/dev/null 2>&1
[ "$(cat "${verynginx_systemd_dir}/firewall-helper.service")" = "old-unit" ] \
  && [ ! -e "${verynginx_helper_bin}" ] && [ ! -e "${verynginx_runtime_dir}" ] \
  && ok "rollback restores pre-existing helper unit and removes newly added artifacts" \
  || ko "rollback did not restore pre-existing helper state"
rm -f "${verynginx_systemd_dir}/firewall-helper.service"

# When runtime_dir already existed at snapshot time, rollback must not rm/cp
# it (preserves the live unix socket inode).
mkdir -p "${verynginx_runtime_dir}"
_rollback_snap2="$work/rollback-pre/snap2"
mkdir -p "$_rollback_snap2"
_verynginx_snapshot_configs "${web_install_dir}/conf/nginx.conf" "$_rollback_snap2" >/dev/null 2>&1
_verynginx_snapshot_helper_state "$_rollback_snap2" "${web_install_dir}/conf/nginx.conf" >/dev/null 2>&1
# Stand in for the live socket inode owned by a running helper.
printf 'live-socket-placeholder\n' > "${verynginx_runtime_dir}/firewall-helper.sock"
_verynginx_rollback_helper_state "$_rollback_snap2" >/dev/null 2>&1
[ "$(cat "${verynginx_runtime_dir}/firewall-helper.sock" 2>/dev/null)" = "live-socket-placeholder" ] \
  && ok "rollback preserves pre-existing helper runtime dir and live socket inode" \
  || ko "rollback replaced pre-existing helper runtime dir (would orphan socket inode)"
rm -rf "${verynginx_runtime_dir}"

echo "== shared TLS fingerprint include helper =="
mkdir -p "$work/vn-tls/nginx_conf"
printf 'ssl_client_hello_by_lua_block { }\n' > "$work/vn-tls/nginx_conf/tls-fingerprint.conf"
inc=$(verynginx_tls_fingerprint_include "$work/vn-tls/")
[ "$inc" = "include $work/vn-tls/nginx_conf/tls-fingerprint.conf;" ] \
  && ok "TLS fingerprint include helper normalizes the prefix" \
  || ko "TLS fingerprint include helper returned [$inc]"
if verynginx_tls_fingerprint_include "$work/no-tls" >/dev/null 2>&1; then
  ko "TLS fingerprint include helper accepted a missing snippet"
else
  ok "TLS fingerprint include helper rejects a missing snippet"
fi

echo "== post-install functional verification =="
cat > "$work/verify.conf" <<EOF
http {
    lua_shared_dict vn_config 2m;
    server {
        listen 80;
        rewrite_by_lua_file ${verynginx_install_dir}/on_rewrite.lua;
        access_by_lua_file "${verynginx_install_dir}/on_access.lua";
        log_by_lua_file ${verynginx_install_dir}/on_log.lua;
    }
}
EOF
_verynginx_verify_vhost_hooks "$work/verify.conf" "$verynginx_install_dir" >/dev/null 2>&1 \
  && ok "post-install hook check accepts complete VeryNginx hooks" \
  || ko "post-install hook check rejected valid hooks"
cat > "$work/verify-missing.conf" <<EOF
http {
    lua_shared_dict vn_config 2m;
    server {
        listen 80;
        access_by_lua_file ${verynginx_install_dir}/on_access.lua;
    }
}
EOF
if _verynginx_verify_vhost_hooks "$work/verify-missing.conf" "$verynginx_install_dir" >/dev/null 2>&1; then
  ko "post-install hook check accepted missing rewrite/log hooks"
else
  ok "post-install hook check rejects missing vhost hooks"
fi
# Hooks split across two different server blocks must NOT sum to a pass.
cat > "$work/verify-split.conf" <<EOF
http {
    server {
        listen 80;
        rewrite_by_lua_file ${verynginx_install_dir}/on_rewrite.lua;
    }
    server {
        listen 81;
        access_by_lua_file ${verynginx_install_dir}/on_access.lua;
        log_by_lua_file ${verynginx_install_dir}/on_log.lua;
    }
}
EOF
if _verynginx_verify_vhost_hooks "$work/verify-split.conf" "$verynginx_install_dir" >/dev/null 2>&1; then
  ko "post-install hook check accepted hooks split across different server blocks"
else
  ok "post-install hook check requires all three hooks inside the same server block"
fi

# A quoted "}" (e.g. inside a regex) must not close the server block early
# and hide the hooks that follow it; a quoted "{" must not swallow the next
# block into this one either.
cat > "$work/verify-quoted.conf" <<EOF
http {
    server {
        listen 80;
        rewrite_by_lua_file ${verynginx_install_dir}/on_rewrite.lua;
        access_by_lua_file ${verynginx_install_dir}/on_access.lua;
        location ~ "^}{x" { return 403; }
        location ~ "^/a{2}/x" { return 404; }
        log_by_lua_file ${verynginx_install_dir}/on_log.lua;
    }
}
EOF
if _verynginx_verify_vhost_hooks "$work/verify-quoted.conf" "$verynginx_install_dir" >/dev/null 2>&1; then
  ok "hook check ignores braces inside quoted strings"
else
  ko "hook check truncated a server block at a brace inside quotes"
fi

lua_root="$work/lua-root"
mkdir -p "$lua_root/resty"
: > "$lua_root/resty/core.lua"
: > "$lua_root/resty/lrucache.lua"
verynginx_lua_roots="$lua_root"
_verynginx_verify_lua_deps "$work/verify.conf" >/dev/null 2>&1 \
  && ok "post-install Lua dependency check accepts resty.core + resty.lrucache" \
  || ko "post-install Lua dependency check rejected present modules"
rm -f "$lua_root/resty/lrucache.lua"
if _verynginx_verify_lua_deps "$work/verify.conf" >/dev/null 2>&1; then
  ko "post-install Lua dependency check accepted missing resty.lrucache"
else
  ok "post-install Lua dependency check rejects missing resty.lrucache"
fi
: > "$lua_root/resty/lrucache.lua"

mkdir -p "$verynginx_runtime_dir"
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' \
  "$verynginx_runtime_dir/firewall-helper.sock"
: > "$verynginx_systemd_dir/firewall-helper.service"
: > "$verynginx_systemd_dir/firewall-helper.socket"
ln -sf "$verynginx_systemd_dir/firewall-helper.service" \
  "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service"
ln -sf "$verynginx_systemd_dir/firewall-helper.socket" \
  "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket"
printf '#!/bin/bash\n' > "$verynginx_helper_bin"
chmod +x "$verynginx_helper_bin"
_verynginx_verify_firewall_helper >/dev/null 2>&1 \
  && ok "post-install helper check accepts complete binary/unit/symlink/socket state" \
  || ko "post-install helper check rejected a complete helper install"
if _verynginx_verify_firewall_helper n >/dev/null 2>&1; then
  ko "disabled helper policy accepted leftover helper artifacts"
else
  ok "disabled helper policy rejects leftover helper artifacts"
fi
rm -f "$verynginx_runtime_dir/firewall-helper.sock"
: > "$verynginx_runtime_dir/firewall-helper.sock"
if _verynginx_verify_firewall_helper >/dev/null 2>&1; then
  ko "post-install helper check accepted a regular file as helper socket"
else
  ok "post-install helper check rejects a non-socket helper socket path"
fi
rm -f "$verynginx_runtime_dir/firewall-helper.sock"
if _verynginx_verify_firewall_helper >/dev/null 2>&1; then
  ko "post-install helper check accepted a missing helper socket"
else
  ok "post-install helper check rejects a missing helper socket"
fi
rm -f "$verynginx_systemd_dir/firewall-helper.service" \
  "$verynginx_systemd_dir/firewall-helper.socket" \
  "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service" \
  "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket" \
  "$verynginx_helper_bin"
rm -rf "$verynginx_runtime_dir"
_verynginx_verify_firewall_helper >/dev/null 2>&1 \
  && ok "post-install helper check accepts an intentionally skipped helper" \
  || ko "post-install helper check failed when helper was not installed"
_verynginx_verify_firewall_helper n >/dev/null 2>&1 \
  && ok "disabled helper policy accepts an absent helper" \
  || ko "disabled helper policy rejected an absent helper"

# A config that declares kernel IP blocking as enforce must not pass while the
# helper is absent: that combination silently fails open and floods the log.
# Use an isolated prefix plus a web dir without nginx.conf, so get_verynginx_dir
# cannot infer a leftover prefix from the earlier nginx.conf fixtures.
_vn_saved_install_dir="$verynginx_install_dir"
_vn_saved_web_dir="$web_install_dir"
_vn_saved_nginx_dir="$nginx_install_dir"
_vn_saved_tengine_dir="$tengine_install_dir"
_vn_saved_openresty_dir="$openresty_install_dir"
verynginx_install_dir="$work/vn-helper-required"
mkdir -p "$verynginx_install_dir/configs"
: > "$verynginx_install_dir/on_access.lua"
_vn_cfg="$verynginx_install_dir/configs/config.json"
web_install_dir="$work/no-web-conf"
nginx_install_dir="$web_install_dir"
tengine_install_dir=""
openresty_install_dir=""
printf '%s\n' '{"kernel_ip_blocking":{"enabled":true,"mode":"enforce"}}' > "$_vn_cfg"
if _verynginx_helper_required_by_config; then
  ok "helper-required check detects enabled+enforce config"
else
  ko "helper-required check missed enabled+enforce config"
fi
if _verynginx_verify_firewall_helper >/dev/null 2>&1; then
  ko "helper verification accepted enforce config with no helper"
else
  ok "helper verification rejects enforce config with no helper"
fi
if _verynginx_verify_firewall_helper n >/dev/null 2>&1; then
  ko "disabled helper policy accepted an enforce config with no helper"
else
  ok "disabled helper policy rejects an enforce config with no helper"
fi
printf '%s\n' '{"version":"2.0","kernel_ip_blocking":{"enabled":false,"mode":"observe"}}' > "$_vn_cfg"
_verynginx_verify_firewall_helper >/dev/null 2>&1 \
  && ok "helper verification accepts observe config without helper" \
  || ko "helper verification rejected observe config without helper"
_verynginx_verify_firewall_helper n >/dev/null 2>&1 \
  && ok "disabled helper policy accepts an observe config without helper" \
  || ko "disabled helper policy rejected an observe config without helper"
verynginx_install_dir="$_vn_saved_install_dir"
web_install_dir="$_vn_saved_web_dir"
nginx_install_dir="$_vn_saved_nginx_dir"
tengine_install_dir="$_vn_saved_tengine_dir"
openresty_install_dir="$_vn_saved_openresty_dir"
rm -rf "$work/vn-helper-required"

: > "$RELOAD_LOG"
_verynginx_reload_nginx >/dev/null 2>&1 && grep -qx 'nginx' "$RELOAD_LOG" \
  && ok "post-install reload uses the shared nginx service" \
  || ko "post-install reload did not use svc_reload nginx"
mkdir -p "$work/reload-fail/sbin"
cat > "$work/reload-fail/sbin/nginx" <<'EOF'
#!/bin/bash
exit 1
EOF
chmod +x "$work/reload-fail/sbin/nginx"
if ( svc_reload() { return 1; }; web_install_dir="$work/reload-fail" \
  _verynginx_reload_nginx >/dev/null 2>&1 ); then
  ko "post-install reload succeeded after both reload paths failed"
else
  ok "post-install reload fails when service reload and nginx -s reload fail"
fi

echo "== successful install runs post-install checks and cleans its snapshot =="
cp "$work/nginx.before" "${web_install_dir}/conf/nginx.conf"
cp "$work/vhost.before" "${web_install_dir}/conf/vhost/example.com.conf"
verynginx_install_dir="$work/vn-install-ok"
verynginx_src_dir="$work/fake-src"
cat > "$work/fake-src/install-lnmp.sh" <<EOF
#!/bin/bash
# confirm "Patch nginx.conf to enable VeryNginx?" DO_PATCH "y"
# confirm "Install Firewall Helper for kernel IP blocking?" DO_HELPER "y"
IFS= read -r answer_patch || true
IFS= read -r answer_helper || true
printf '%s\n%s\n' "\${answer_patch:-}" "\${answer_helper:-}" > "${work}/install-answers.log"
vn_prefix="\${VN_PREFIX:?}"
mkdir -p "\${vn_prefix}"
touch "\${vn_prefix}/on_access.lua" \
  "\${vn_prefix}/on_rewrite.lua" \
  "\${vn_prefix}/on_log.lua"
cat > "${web_install_dir}/conf/nginx.conf" <<'CONF'
user www www;
http {
    lua_shared_dict vn_config 2m;
    lua_package_path "/usr/local/share/lua/5.1/?.lua;;";
    include vhost/*.conf;
}
CONF
cat > "${web_install_dir}/conf/vhost/example.com.conf" <<CONF
server {
    listen 80;
    server_name example.test;
    rewrite_by_lua_file \${vn_prefix}/on_rewrite.lua;
    access_by_lua_file \${vn_prefix}/on_access.lua;
    log_by_lua_file \${vn_prefix}/on_log.lua;
}
CONF
if [ "\${VN_TEST_SKIP_HELPER:-n}" != "y" ]; then
  mkdir -p "${verynginx_runtime_dir}"
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' \
    "${verynginx_runtime_dir}/firewall-helper.sock"
  : > "${verynginx_systemd_dir}/firewall-helper.service"
  : > "${verynginx_systemd_dir}/firewall-helper.socket"
  ln -sf "${verynginx_systemd_dir}/firewall-helper.service" \
    "${verynginx_systemd_dir}/multi-user.target.wants/firewall-helper.service"
  ln -sf "${verynginx_systemd_dir}/firewall-helper.socket" \
    "${verynginx_systemd_dir}/sockets.target.wants/firewall-helper.socket"
  printf '#!/bin/bash\n' > "${verynginx_helper_bin}"
  chmod +x "${verynginx_helper_bin}"
fi
exit 0
EOF
chmod +x "$work/fake-src/install-lnmp.sh"
verynginx_lua_roots="$lua_root"
: > "$RELOAD_LOG"
if install_verynginx > "$work/install-ok.out" 2>&1; then
  ok "install_verynginx succeeds when post-install checks pass"
else
  ko "install_verynginx failed despite complete post-install state"
fi
grep -qx 'nginx' "$RELOAD_LOG" \
  && ! find "${web_install_dir}/conf" -maxdepth 1 -name 'nginx.conf.lnmp-pre-verynginx.*.files' | grep -q . \
  && grep -q 'Existing server blocks in nginx.conf' "$work/install-ok.out" \
  && ! grep -q 'Vhosts created before this install' "$work/install-ok.out" \
  && ok "successful install reloads nginx, removes the snapshot and prints current vhost guidance" \
  || ko "successful install skipped reload/snapshot cleanup or kept outdated vhost guidance"
printf 'y\ny\n' > "$work/answers-default"
cmp -s "$work/answers-default" "$work/install-answers.log" \
  && grep -q 'Firewall Helper enabled (default policy)' "$work/install-ok.out" \
  && ok "default install feeds y/y to upstream and reports the default helper policy" \
  || ko "default install did not feed y/y or report helper policy"

echo "== explicit switch disables Firewall Helper and verifies no artifacts =="
rm -rf "$work/vn-install-ok"
rm -f "$verynginx_systemd_dir/firewall-helper.service" \
  "$verynginx_systemd_dir/firewall-helper.socket" \
  "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service" \
  "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket" \
  "$verynginx_helper_bin"
rm -rf "$verynginx_runtime_dir"
cp "$work/nginx.before" "${web_install_dir}/conf/nginx.conf"
cp "$work/vhost.before" "${web_install_dir}/conf/vhost/example.com.conf"
verynginx_install_dir="$work/vn-install-no-helper"
: > "$RELOAD_LOG"
: > "$work/install-answers.log"
if ( export VN_TEST_SKIP_HELPER=y; verynginx_firewall_helper=off; \
  install_verynginx ) > "$work/install-no-helper.out" 2>&1; then
  ok "install_verynginx succeeds with Firewall Helper explicitly disabled"
else
  ko "install_verynginx failed when Firewall Helper was explicitly disabled"
fi
printf 'y\nn\n' > "$work/answers-no-helper"
cmp -s "$work/answers-no-helper" "$work/install-answers.log" \
  && grep -q 'Firewall Helper disabled by explicit switch' "$work/install-no-helper.out" \
  && grep -q 'verified no helper artifacts' "$work/install-no-helper.out" \
  && ok "disabled helper install feeds y/n to upstream and reports the explicit switch" \
  || ko "disabled helper install did not feed y/n or verify helper absence"
[ ! -e "$verynginx_systemd_dir/firewall-helper.service" ] \
  && [ ! -e "$verynginx_systemd_dir/firewall-helper.socket" ] \
  && [ ! -e "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service" ] \
  && [ ! -e "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket" ] \
  && [ ! -e "$verynginx_helper_bin" ] && [ ! -e "$verynginx_runtime_dir" ] \
  && grep -qx 'nginx' "$RELOAD_LOG" \
  && ok "disabled helper install leaves no helper artifacts and still reloads nginx" \
  || ko "disabled helper install left helper artifacts or skipped reload"

echo "== disabled helper policy rolls back unexpected helper artifacts =="
rm -rf "$verynginx_install_dir"
cp "$work/nginx.before" "${web_install_dir}/conf/nginx.conf"
cp "$work/vhost.before" "${web_install_dir}/conf/vhost/example.com.conf"
rm -f "$verynginx_systemd_dir/firewall-helper.service" \
  "$verynginx_systemd_dir/firewall-helper.socket" \
  "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service" \
  "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket" \
  "$verynginx_helper_bin"
rm -rf "$verynginx_runtime_dir"
verynginx_install_dir="$work/vn-install-no-helper-mismatch"
: > "$RELOAD_LOG"
if ( verynginx_firewall_helper=off; install_verynginx ) \
  > "$work/install-no-helper-mismatch.out" 2>&1; then
  ko "disabled helper install succeeded despite unexpected helper artifacts"
else
  ok "disabled helper policy fails when upstream still creates helper artifacts"
fi
cmp -s "$work/nginx.before" "${web_install_dir}/conf/nginx.conf" \
  && [ ! -e "$verynginx_install_dir" ] \
  && [ ! -e "$verynginx_systemd_dir/firewall-helper.service" ] \
  && [ ! -e "$verynginx_helper_bin" ] && [ ! -e "$verynginx_runtime_dir" ] \
  && grep -qx 'nginx' "$RELOAD_LOG" \
  && ok "helper policy mismatch rolls back configs, prefix and helper and reloads nginx" \
  || ko "helper policy mismatch rollback was incomplete"
rm -rf "$work/vn-install-no-helper-mismatch"

echo "== post-install failure rolls back configs and helper =="
cp "$work/nginx.before" "${web_install_dir}/conf/nginx.conf"
cp "$work/vhost.before" "${web_install_dir}/conf/vhost/example.com.conf"
rm -f "$verynginx_systemd_dir/firewall-helper.service" \
  "$verynginx_systemd_dir/firewall-helper.socket" \
  "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service" \
  "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket" \
  "$verynginx_helper_bin"
rm -rf "$verynginx_runtime_dir"
verynginx_install_dir="$work/vn-install-verify-fail"
mkdir -p "$work/missing-lua"
verynginx_lua_roots="$work/missing-lua"
: > "$RELOAD_LOG"
if install_verynginx >/dev/null 2>&1; then
  ko "install_verynginx succeeded despite missing Lua dependencies"
else
  ok "post-install verification failure fails the install"
fi
cmp -s "$work/nginx.before" "${web_install_dir}/conf/nginx.conf" \
  && cmp -s "$work/vhost.before" "${web_install_dir}/conf/vhost/example.com.conf" \
  && [ ! -e "$verynginx_install_dir" ] \
  && [ ! -e "$verynginx_systemd_dir/firewall-helper.service" ] \
  && [ ! -e "$verynginx_helper_bin" ] \
  && [ ! -e "$verynginx_runtime_dir" ] \
  && grep -qx 'nginx' "$RELOAD_LOG" \
  && ok "post-install verification failure restores configs/helper and reloads nginx" \
  || ko "post-install verification failure rollback was incomplete"

echo "== nginx -t failure rolls back upstream changes and keeps the snapshot =="
cp "$work/nginx.before" "${web_install_dir}/conf/nginx.conf"
cp "$work/vhost.before" "${web_install_dir}/conf/vhost/example.com.conf"
rm -f "$verynginx_systemd_dir/firewall-helper.service" \
  "$verynginx_systemd_dir/firewall-helper.socket" \
  "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service" \
  "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket" \
  "$verynginx_helper_bin"
rm -rf "$verynginx_runtime_dir"
find "${web_install_dir}/conf" -maxdepth 1 -name 'nginx.conf.lnmp-pre-verynginx.*.files' -exec rm -rf {} +
cp "${web_install_dir}/sbin/nginx" "$work/nginx.bin.orig"
cat > "${web_install_dir}/sbin/nginx" <<'EOF'
#!/bin/bash
if [ "$1" = "-V" ]; then
  echo "configure arguments: --add-module=../lua-nginx-module-0.10.32" >&2
fi
if [ "$1" = "-t" ]; then
  echo "injected nginx -t failure" >&2
  exit 1
fi
exit 0
EOF
chmod +x "${web_install_dir}/sbin/nginx"
verynginx_install_dir="$work/vn-install-nginx-t-fail"
verynginx_lua_roots="$lua_root"
: > "$RELOAD_LOG"
if install_verynginx > "$work/install-nginx-t-fail.out" 2>&1; then
  ko "install_verynginx succeeded despite nginx -t failure"
else
  ok "nginx -t failure after upstream install fails the install"
fi
cmp -s "$work/nginx.before" "${web_install_dir}/conf/nginx.conf" \
  && cmp -s "$work/vhost.before" "${web_install_dir}/conf/vhost/example.com.conf" \
  && [ ! -e "$verynginx_install_dir" ] \
  && [ ! -e "$verynginx_systemd_dir/firewall-helper.service" ] \
  && [ ! -e "$verynginx_helper_bin" ] \
  && [ ! -e "$verynginx_runtime_dir" ] \
  && ! grep -qx 'nginx' "$RELOAD_LOG" \
  && ok "nginx -t failure restores configs/helper and never reloads nginx" \
  || ko "nginx -t failure rollback was incomplete"
grep -q 'Rollback snapshot kept' "$work/install-nginx-t-fail.out" \
  && find "${web_install_dir}/conf" -maxdepth 1 -name 'nginx.conf.lnmp-pre-verynginx.*.files' | grep -q . \
  && ok "failed rollback validation keeps the transaction snapshot for manual recovery" \
  || ko "failed rollback validation did not keep its recovery snapshot"
cp "$work/nginx.bin.orig" "${web_install_dir}/sbin/nginx"
chmod +x "${web_install_dir}/sbin/nginx"

echo "== snapshot failure aborts before touching config or helper =="
find "${web_install_dir}/conf" -maxdepth 1 -name 'nginx.conf.lnmp-pre-verynginx.*.files' -exec rm -rf {} +
cp "$work/nginx.before" "${web_install_dir}/conf/nginx.conf"
cp "$work/vhost.before" "${web_install_dir}/conf/vhost/example.com.conf"
rm -f "$verynginx_systemd_dir/firewall-helper.service" \
  "$verynginx_systemd_dir/firewall-helper.socket" \
  "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service" \
  "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket" \
  "$verynginx_helper_bin"
rm -rf "$verynginx_runtime_dir"
mkdir -p "$work/failcp-bin"
cat > "$work/failcp-bin/cp" <<'EOF'
#!/bin/bash
last=""
for arg in "$@"; do last="$arg"; done
case "$last" in
  */files/1) echo "injected snapshot copy failure" >&2; exit 1 ;;
esac
exec /bin/cp "$@"
EOF
chmod +x "$work/failcp-bin/cp"
verynginx_install_dir="$work/vn-install-snapshot-fail"
if ( PATH="$work/failcp-bin:$PATH" install_verynginx ) > "$work/install-snap-fail.out" 2>&1; then
  ko "install_verynginx succeeded despite snapshot copy failure"
else
  ok "snapshot copy failure aborts the install"
fi
cmp -s "$work/nginx.before" "${web_install_dir}/conf/nginx.conf" \
  && cmp -s "$work/vhost.before" "${web_install_dir}/conf/vhost/example.com.conf" \
  && [ ! -e "$verynginx_install_dir" ] \
  && [ ! -e "$verynginx_systemd_dir/firewall-helper.service" ] \
  && [ ! -e "$verynginx_helper_bin" ] \
  && ! find "${web_install_dir}/conf" -maxdepth 1 -name 'nginx.conf.lnmp-pre-verynginx.*.files' | grep -q . \
  && ok "snapshot failure leaves nginx config, vhosts and helper untouched" \
  || ko "snapshot failure changed configuration or left a snapshot"

rm -rf "$work/vn-install-ok"
rm -rf "$verynginx_install_dir"
rm -f "$verynginx_systemd_dir/firewall-helper.service" \
  "$verynginx_systemd_dir/firewall-helper.socket" \
  "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service" \
  "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket" \
  "$verynginx_helper_bin"
rm -rf "$verynginx_runtime_dir"
verynginx_install_dir="$_old_vn_dir"
verynginx_src_dir="$_old_src_dir"
verynginx_lua_roots=""
cp "$work/nginx.before" "${web_install_dir}/conf/nginx.conf"
cp "$work/vhost.before" "${web_install_dir}/conf/vhost/example.com.conf"

echo "== backup snapshots configs and metadata under backup_dir/verynginx =="
_old_web_bk="$web_install_dir"
_old_nginx_bk="$nginx_install_dir"
_old_vn_bk="$verynginx_install_dir"
_bk_vn="$work/backup-vn"
mkdir -p "$_bk_vn/configs"
printf '{"admin":[{"password_hash":"stored-hash"}],"secret":"stored-secret"}\n' > "$_bk_vn/configs/config.json"
printf '{"rules":[{"id":"rule-42"}]}\n' > "$_bk_vn/configs/waf-rules.json"
printf 'V2.3.2-test\n' > "$_bk_vn/VERSION"
printf '0123456789abcdef0123456789abcdef01234567\n' > "$_bk_vn/COMMIT"
: > "$_bk_vn/on_access.lua"
web_install_dir="$work/backup-no-web"
nginx_install_dir="$web_install_dir"
tengine_install_dir=""
openresty_install_dir=""
verynginx_install_dir="$_bk_vn"
vn_backup_root="$work/backup-dest"
vn_snap1=$(verynginx_backup_configs "$vn_backup_root") && [ -d "$vn_snap1" ] \
  && [ "$(dirname "$vn_snap1")" = "$vn_backup_root/verynginx" ] \
  && ok "VeryNginx backup lands under backup_dir/verynginx/<timestamp>" \
  || ko "VeryNginx backup destination is wrong"
cmp -s "$_bk_vn/configs/config.json" "$vn_snap1/configs/config.json" \
  && cmp -s "$_bk_vn/configs/waf-rules.json" "$vn_snap1/configs/waf-rules.json" \
  && cmp -s "$_bk_vn/VERSION" "$vn_snap1/VERSION" \
  && cmp -s "$_bk_vn/COMMIT" "$vn_snap1/COMMIT" \
  && ok "VeryNginx backup copies config.json, waf-rules.json, VERSION and COMMIT" \
  || ko "VeryNginx backup is missing files or changed contents"
[ "$(stat -c %a "$vn_snap1/configs/config.json")" = 600 ] \
  && [ "$(stat -c %a "$vn_snap1")" = 700 ] \
  && ok "VeryNginx backup files are 600 inside a 700 snapshot directory" \
  || ko "VeryNginx backup permissions are too open"
vn_snap2=$(verynginx_backup_configs "$vn_backup_root")
[ -n "$vn_snap2" ] && [ "$vn_snap2" != "$vn_snap1" ] && [ -d "$vn_snap2" ] \
  && ok "repeated VeryNginx backups create distinct snapshots" \
  || ko "repeated VeryNginx backup overwrote the first snapshot"
mv "$_bk_vn/configs/waf-rules.json" "$_bk_vn/configs/waf-rules.json.missing"
if verynginx_backup_configs "$vn_backup_root" >/dev/null 2>&1; then
  ko "VeryNginx backup succeeded without waf-rules.json"
else
  find "$vn_backup_root/verynginx" -maxdepth 1 -name '.tmp.*' | grep -q . \
    && ko "failed VeryNginx backup left a temp directory" \
    || ok "missing waf-rules.json fails the backup and cleans temp files"
fi
mv "$_bk_vn/configs/waf-rules.json.missing" "$_bk_vn/configs/waf-rules.json"
if (unset backup_dir; verynginx_backup_configs "") >/dev/null 2>&1; then
  ko "VeryNginx backup accepted an empty destination"
else
  ok "VeryNginx backup rejects an empty destination"
fi
web_install_dir="$_old_web_bk"
nginx_install_dir="$_old_nginx_bk"
verynginx_install_dir="$_old_vn_bk"

echo "== post-upgrade validation =="
_up_vn="$work/upgrade-vn"
_up_web="$work/upgrade-web"
mkdir -p "$_up_vn/configs" "$_up_web/conf" "$_up_web/sbin"
: > "$_up_vn/configs/config.json"
: > "$_up_vn/on_rewrite.lua"
: > "$_up_vn/on_access.lua"
: > "$_up_vn/on_log.lua"
cat > "$_up_web/conf/nginx.conf" <<EOF
http {
    lua_shared_dict vn_config 2m;
    server {
        rewrite_by_lua_file ${_up_vn}/on_rewrite.lua;
        access_by_lua_file ${_up_vn}/on_access.lua;
        log_by_lua_file ${_up_vn}/on_log.lua;
    }
}
EOF
cat > "$_up_web/sbin/nginx" <<'EOF'
#!/bin/bash
exit "${FAKE_NGINX_TEST_RC:-0}"
EOF
chmod +x "$_up_web/sbin/nginx"
_old_web_up="$web_install_dir"
_old_nginx_up="$nginx_install_dir"
_old_vn_up="$verynginx_install_dir"
_old_lua_up="$verynginx_lua_roots"
web_install_dir="$_up_web"
nginx_install_dir="$_up_web"
tengine_install_dir=""
openresty_install_dir=""
verynginx_install_dir="$_up_vn"
verynginx_lua_roots="$lua_root"
vn_up_out=$(FAKE_NGINX_TEST_RC=0 verynginx_post_upgrade_check 2>&1) \
  && printf '%s' "$vn_up_out" | grep -q 'VeryNginx still active' \
  && ok "post-upgrade check accepts intact VeryNginx integration" \
  || ko "post-upgrade check rejected intact VeryNginx integration"
if FAKE_NGINX_TEST_RC=1 verynginx_post_upgrade_check >/dev/null 2>&1; then
  ko "post-upgrade check accepted a failing nginx -t"
else
  ok "post-upgrade check fails when nginx -t fails"
fi
rm -f "$_up_vn/on_log.lua"
if verynginx_post_upgrade_check >/dev/null 2>&1; then
  ko "post-upgrade check accepted missing runtime lua file"
else
  ok "post-upgrade check rejects a missing runtime lua file"
fi
: > "$_up_vn/on_log.lua"
sed -i '/lua_shared_dict/d' "$_up_web/conf/nginx.conf"
if verynginx_post_upgrade_check >/dev/null 2>&1; then
  ko "post-upgrade check accepted missing nginx.conf injection"
else
  ok "post-upgrade check rejects missing nginx.conf injection"
fi
# An enforce policy without the installed helper must fail the post-upgrade
# check, even though every other integration piece is intact.
sed -i '1s/^http {/http {\n    lua_shared_dict vn_config 2m;/' "$_up_web/conf/nginx.conf"
printf '%s\n' '{"kernel_ip_blocking":{"enabled":true,"mode":"enforce"}}' \
  > "$_up_vn/configs/config.json"
if verynginx_post_upgrade_check >/dev/null 2>&1; then
  ko "post-upgrade check accepted an enforce config with no Firewall Helper"
else
  ok "post-upgrade check fails when an enforce config has no Firewall Helper"
fi
# ...and the same enforce config must pass again once the helper artifacts
# are present, so the check does not fail open or fail closed by accident.
mkdir -p "$verynginx_runtime_dir"
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()' \
  "$verynginx_runtime_dir/firewall-helper.sock"
: > "$verynginx_systemd_dir/firewall-helper.service"
: > "$verynginx_systemd_dir/firewall-helper.socket"
ln -sf "$verynginx_systemd_dir/firewall-helper.service" \
  "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service"
ln -sf "$verynginx_systemd_dir/firewall-helper.socket" \
  "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket"
printf '#!/bin/bash\n' > "$verynginx_helper_bin"
chmod +x "$verynginx_helper_bin"
verynginx_post_upgrade_check >/dev/null 2>&1 \
  && ok "post-upgrade check passes when the enforce config has the Firewall Helper" \
  || ko "post-upgrade check rejected a complete enforce + helper setup"
rm -f "$verynginx_systemd_dir/firewall-helper.service" \
  "$verynginx_systemd_dir/firewall-helper.socket" \
  "$verynginx_systemd_dir/multi-user.target.wants/firewall-helper.service" \
  "$verynginx_systemd_dir/sockets.target.wants/firewall-helper.socket" \
  "$verynginx_helper_bin"
rm -rf "$verynginx_runtime_dir"
: > "$_up_vn/configs/config.json"
web_install_dir="$_old_web_up"
nginx_install_dir="$_old_nginx_up"
verynginx_install_dir="$_old_vn_up"
verynginx_lua_roots="$_old_lua_up"

echo "== health_check VeryNginx section =="
cat > "$_up_web/conf/nginx.conf" <<EOF
http {
    lua_shared_dict vn_config 2m;
    server {
        rewrite_by_lua_file ${_up_vn}/on_rewrite.lua;
        access_by_lua_file ${_up_vn}/on_access.lua;
        log_by_lua_file ${_up_vn}/on_log.lua;
    }
}
EOF
web_install_dir="$_up_web"
nginx_install_dir="$_up_web"
verynginx_install_dir="$_up_vn"
verynginx_lua_roots="$lua_root"
eval "$(awk '/^check_verynginx\(\) \{/{p=1} p{print} p && /^\}/{exit}' "$ROOT/health_check.sh")"
health_log="$work/health-vn.log"
health_run() {
  : > "$health_log"
  (
    check_header() { echo "HEADER $1" >> "$health_log"; }
    check_pass() { echo "PASS $1" >> "$health_log"; }
    check_warn() { echo "WARN $1" >> "$health_log"; }
    check_fail() { echo "FAIL $1" >> "$health_log"; }
    check_verynginx
  )
}
health_run
grep -q 'PASS VeryNginx nginx.conf injection: active' "$health_log" \
  && grep -q 'PASS VeryNginx vhost hooks: present' "$health_log" \
  && grep -q 'PASS VeryNginx Lua dependencies' "$health_log" \
  && ! grep -q '^FAIL' "$health_log" \
  && ok "health_check passes when VeryNginx injection, hooks and Lua deps are intact" \
  || ko "health_check reported a problem for a healthy VeryNginx integration"
sed -i '/lua_shared_dict/d' "$_up_web/conf/nginx.conf"
health_run
grep -q '^FAIL VeryNginx nginx.conf injection: missing' "$health_log" \
  && ok "health_check fails when VeryNginx injection is removed" \
  || ko "health_check did not fail on missing VeryNginx injection"
sed -i '1s/^http {/http {\n    lua_shared_dict vn_config 2m;/' "$_up_web/conf/nginx.conf"
rm -f "$_up_vn/on_log.lua"
health_run
grep -q '^FAIL VeryNginx runtime file missing' "$health_log" \
  && ok "health_check fails when a VeryNginx runtime Lua file is missing" \
  || ko "health_check did not fail on a missing VeryNginx runtime file"
: > "$_up_vn/on_log.lua"
printf '%s\n' '{"kernel_ip_blocking":{"enabled":true,"mode":"enforce"}}' \
  > "$_up_vn/configs/config.json"
health_run
grep -q '^FAIL Firewall Helper: kernel IP blocking is enabled in enforce mode' "$health_log" \
  && ok "health_check fails when an enforce config has no Firewall Helper" \
  || ko "health_check did not flag an enforce config without the Firewall Helper"
: > "$_up_vn/configs/config.json"
web_install_dir="$_old_web_up"
nginx_install_dir="$_old_nginx_up"
verynginx_install_dir="$_old_vn_up"
verynginx_lua_roots="$_old_lua_up"

echo "== OpenResty uninstall reloads the nginx unit =="
mkdir -p "$work/openresty/nginx/conf" "$work/openresty/nginx/sbin"
cp "$web_install_dir/sbin/nginx" "$work/openresty/nginx/sbin/nginx"
chmod +x "$work/openresty/nginx/sbin/nginx"
mkdir -p "$work/vn-openresty/configs"
: > "$work/vn-openresty/on_access.lua"
: > "$work/vn-openresty/configs/config.json"
cat > "$work/openresty/nginx/conf/nginx.conf" <<EOF
http {
    lua_shared_dict vn_config 2m;
    server {
        access_by_lua_file ${work}/vn-openresty/on_access.lua;
    }
}
EOF
_old_web_dir="$web_install_dir"
_old_vn_dir="$verynginx_install_dir"
web_install_dir="$work/openresty/nginx"
verynginx_install_dir="$work/vn-openresty"
: > "$RELOAD_LOG"
uninstall_verynginx >/dev/null 2>&1
[ $? -eq 0 ] && grep -qx 'nginx' "$RELOAD_LOG" && ! grep -qx 'openresty' "$RELOAD_LOG" \
  && [ ! -d "$work/vn-openresty" ] \
  && ok "OpenResty uninstall reloads the nginx service, not openresty" \
  || ko "OpenResty uninstall reloaded the wrong service"
web_install_dir="$_old_web_dir"
verynginx_install_dir="$_old_vn_dir"

echo "== half-installed prefix (files without nginx.conf activation) is not a no-op =="
mkdir -p "$work/vn-half/configs"
: > "$work/vn-half/on_access.lua"
printf '{}\n' > "$work/vn-half/configs/config.json"
cp "$work/nginx.before" "${web_install_dir}/conf/nginx.conf"
: > "$work/install-answers.log"
_old_src_half="$verynginx_src_dir"
verynginx_install_dir="$work/vn-half"
verynginx_src_dir="$work/fake-src"
verynginx_is_installed && half_looks=y || half_looks=n
verynginx_is_enabled && half_on=y || half_on=n
install_verynginx > "$work/install-half.out" 2>&1 || true
if [ "$half_looks" = y ] && [ "$half_on" = n ] \
   && [ -s "$work/install-answers.log" ] \
   && ! grep -q 'VeryNginx is already installed' "$work/install-half.out"; then
  ok "install_verynginx retries upstream install when files exist but activation is missing"
else
  ko "install_verynginx treated an unactivated half-install as already installed"
fi
verynginx_src_dir="$_old_src_half"
verynginx_install_dir="$_old_vn_dir"

echo "== uninstall cleans leftover nginx hooks even when prefix files are missing =="
rm -rf "$work/vn-leftover"
cat > "${web_install_dir}/conf/nginx.conf" <<EOF
http {
    lua_shared_dict vn_config 2m;
    server {
        listen 80;
        rewrite_by_lua_file $work/vn-leftover/on_rewrite.lua;
        access_by_lua_file $work/vn-leftover/on_access.lua;
        log_by_lua_file $work/vn-leftover/on_log.lua;
    }
}
EOF
verynginx_install_dir="$work/vn-leftover"
: > "$RELOAD_LOG"
if ! verynginx_is_installed && verynginx_is_enabled \
   && uninstall_verynginx >/dev/null 2>&1 \
   && ! grep -q 'on_access.lua\|lua_shared_dict vn_config' "${web_install_dir}/conf/nginx.conf" \
   && grep -qx 'nginx' "$RELOAD_LOG"; then
  ok "uninstall_verynginx cleans hooks and reloads nginx even without marker files"
else
  ko "uninstall_verynginx skipped or failed on leftover hooks without prefix files"
fi
cp "$work/nginx.before" "${web_install_dir}/conf/nginx.conf"
verynginx_install_dir="$_old_vn_dir"

echo "== uninstall aborts and keeps the prefix when the reload fails =="
rm -rf "$work/vn-reload-fail"
mkdir -p "$work/vn-reload-fail/configs"
: > "$work/vn-reload-fail/on_rewrite.lua"
: > "$work/vn-reload-fail/on_access.lua"
: > "$work/vn-reload-fail/on_log.lua"
printf '{}\n' > "$work/vn-reload-fail/configs/config.json"
cat > "${web_install_dir}/conf/nginx.conf" <<EOF
http {
    lua_shared_dict vn_config 2m;
    server {
        rewrite_by_lua_file $work/vn-reload-fail/on_rewrite.lua;
        access_by_lua_file $work/vn-reload-fail/on_access.lua;
        log_by_lua_file $work/vn-reload-fail/on_log.lua;
    }
}
EOF
_old_vn_rlf="$verynginx_install_dir"
verynginx_install_dir="$work/vn-reload-fail"
if ( svc_reload() { return 1; }; uninstall_verynginx >/dev/null 2>&1 ); then
  ko "uninstall_verynginx removed the prefix even though the reload failed"
elif [ -d "$work/vn-reload-fail" ]; then
  ok "uninstall_verynginx keeps the prefix and aborts when the reload fails"
else
  ko "uninstall_verynginx lost track of the prefix on reload failure"
fi
verynginx_install_dir="$_old_vn_rlf"

echo ""
echo "VeryNginx tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
