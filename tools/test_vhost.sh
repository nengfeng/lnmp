#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for the vhost.sh template and certificate helpers.
#
# Run: tools/test_vhost.sh
# Called by tools/test_offline.sh so the main suite stays the single entry point.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
ko(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

mphp_ver=$(sed -n 's/^php85_ver=8\.\([0-9]*\).*/8\1/p' "$ROOT/versions.txt")

# Helpers live inside vhost.sh, which runs its main flow at the bottom when
# executed. Extract only the function definitions needed here.
extract_fn() {
  awk -v fn="$1" '
    index($0, fn "() {") == 1 { p = 1; print; next }
    p && $0 ~ /^[A-Za-z_][A-Za-z0-9_]*\(\) \{/ { exit }
    p { print }
  ' "$ROOT/vhost.sh"
}
for fn in _ssl_install_cert _vhost_common_locations _vhost_replace_marker_block \
          _vhost_apply_https_redirect _vhost_test_and_reload _vhost_print_summary \
          Create_nginx_phpfpm_conf Create_nginx_proxy_conf; do
  def=$(extract_fn "$fn")
  [ -n "$def" ] || { echo "missing function $fn in vhost.sh" >&2; exit 1; }
  eval "$def"
done

CLEANUP_LOG="$work/cleanup.log"
NGINX_LOG="$work/nginx.log"
ACME_LOG="$work/acme.log"
export NGINX_LOG ACME_LOG
: > "$CLEANUP_LOG"; : > "$NGINX_LOG"; : > "$ACME_LOG"

cleanup_vhost_artifacts(){ echo cleanup >> "$CLEANUP_LOG"; }
web_engine_supports_ssl_conf_command(){ return 1; }
Print_SSL(){ echo "PRINT_SSL"; }

mkdir -p "$work/bin" "$work/nginx/sbin" "$work/nginx/conf/vhost" "$work/nginx/conf/rewrite" "$work/ssl"
cat > "$work/nginx/sbin/nginx" <<'EOF'
#!/bin/bash
echo "$*" >> "$NGINX_LOG"
if [ "$1" = "-t" ] && [ -n "${NGINX_TEST_FAIL:-}" ]; then
  echo "nginx: configuration test failed" >&2
  exit 1
fi
exit 0
EOF
chmod +x "$work/nginx/sbin/nginx"

cat > "$work/acme.sh" <<'EOF'
#!/bin/bash
echo "$*" >> "$ACME_LOG"
case "${ACME_MODE:-ok}" in
  fail-no-cert) exit 1 ;;
  fail-with-cert) printf 'cert\n' > "${CREATE_CERT:-/nonexistent}"; exit 1 ;;
esac
exit 0
EOF
chmod +x "$work/acme.sh"

echo "== shared vhost template pieces =="
locs=$(_vhost_common_locations)
[ "$(printf '%s\n' "$locs" | grep -c '^  location ')" -eq 4 ] \
  && ok "common template emits the four shared location blocks" \
  || ko "common template location block count was $(printf '%s\n' "$locs" | grep -c '^  location ')"
printf '%s\n' "$locs" | grep -qF 'location ~ .*\.(gif|jpg|jpeg|png|bmp|swf|flv|mp4|ico)$ {' \
  && printf '%s\n' "$locs" | grep -qF 'location /.well-known {' \
  && ok "common template covers static assets and ACME challenges" \
  || ko "common template is missing static/ACME locations"

render_vhost() {
  local mode=$1
  local w="$work/render-$mode"
  mkdir -p "$w/nginx/conf/vhost" "$w/nginx/conf/rewrite" "$w/nginx/sbin" "$w/ssl"
  cp "$work/nginx/sbin/nginx" "$w/nginx/sbin/nginx"
  (
    web_install_dir="$w/nginx"; PATH_SSL="$w/ssl"; domain=example.com
    moredomainame=" www.example.com"; Nginx_conf="NGX_CONF_LINE"; verynginx_include=""
    verynginx_include="${VN_INCLUDE:-}"; verynginx_tls_include="${VN_TLS:-}"
    Nginx_log="access_log off;"; vhostdir="/data/wwwroot/example"; Nginx_redirect=""
    anti_hotlinking=""; NGX_CONF=""; rewrite="wordpress"; rewrite_flag="n"
    https_flag="y"; Proxy_Pass="http://127.0.0.1:8080"; nginx_ssl_flag="n"
    redirect_flag="n"; anti_hotlinking_flag="n"; mphp_ver="${mphp_ver}"
    CMSG=""; CEND=""; CFAILURE=""
    if [ "$mode" = phpfpm ]; then
      Create_nginx_phpfpm_conf
    else
      Create_nginx_proxy_conf
    fi
  ) > "$w/stdout" 2>&1
  echo "$w"
}

for mode in phpfpm proxy; do
  rw=$(render_vhost "$mode")
  conf="$rw/nginx/conf/vhost/example.com.conf"
  want='NGX_CONF_LINE'
  want_locs=4
  if [ "$mode" = proxy ]; then
    want='proxy_pass "http://127.0.0.1:8080";'
    want_locs=5
  fi
  [ "$(grep -c '^  location ' "$conf")" -eq "$want_locs" ] \
    && grep -qF "$want" "$conf" \
    && ok "$mode vhost uses the shared location block once" \
    || ko "$mode vhost template output is wrong"
  grep -qF 'if ($redirect_to_https = 1) { return 301 https://$host$request_uri; }' "$conf" \
    && ok "$mode vhost gets the HTTPS redirect helper output" \
    || ko "$mode vhost is missing the HTTPS redirect"
  grep -qF 'PRINT_SSL' "$rw/stdout" && ok "$mode vhost prints the summary footer" \
    || ko "$mode vhost summary footer missing"
done
VN_INCLUDE="  rewrite_by_lua_file /srv/vn/on_rewrite.lua;
  access_by_lua_file /srv/vn/on_access.lua;
  log_by_lua_file /srv/vn/on_log.lua;" VN_TLS="  include /srv/vn/nginx_conf/tls-fingerprint.conf;" render_vhost phpfpm >/dev/null
rw_vn="$work/render-phpfpm"
grep -qF 'rewrite_by_lua_file /srv/vn/on_rewrite.lua;' "$rw_vn/nginx/conf/vhost/example.com.conf" \
  && grep -qF 'include /srv/vn/nginx_conf/tls-fingerprint.conf;' "$rw_vn/nginx/conf/vhost/example.com.conf" \
  && ok "new SSL vhost renders VeryNginx hooks and TLS fingerprint include" \
  || ko "new SSL vhost is missing VeryNginx hooks/TLS include"

echo "== marker block replacement for the Magento template =="
printf 'server {\n  __VN_TEST__\n  after;\n}\n' > "$work/marker.conf"
_vhost_replace_marker_block "$work/marker.conf" "__VN_TEST__" "  hook one;
  hook two;"
if grep -qF 'hook one;' "$work/marker.conf" && grep -qF 'hook two;' "$work/marker.conf" \
  && grep -qF 'after;' "$work/marker.conf" && ! grep -q '__VN_TEST__' "$work/marker.conf"; then
  ok "multi-line marker replacement keeps surrounding lines"
else
  ko "multi-line marker replacement failed"
fi
grep -qF '__VERYNGINX_INCLUDE__' "$ROOT/config/magento2.conf" \
  && grep -qF '__VERYNGINX_TLS_INCLUDE__' "$ROOT/config/magento2.conf" \
  && ok "Magento template carries VeryNginx hook/TLS markers" \
  || ko "Magento template markers are missing"

rw_php=$(render_vhost phpfpm)
grep -qF 'Directory of:' "$rw_php/stdout" \
  && ok "php-fpm summary lists the site directory" \
  || ko "php-fpm summary lost the site directory"
rw_proxy=$(render_vhost proxy)
if grep -qF 'Directory of:' "$rw_proxy/stdout"; then
  ko "proxy summary should not list the PHP site directory"
else
  ok "proxy summary omits the PHP site directory"
fi

echo "== HTTPS redirect drift guard =="
: > "$CLEANUP_LOG"; : > "$NGINX_LOG"
printf 'server {}\n' > "$work/nginx/conf/vhost/drift.example.conf"
drift_out=$(
  web_install_dir="$work/nginx"; domain=drift.example; https_flag=y
  PATH_SSL="$work/ssl"; CFAILURE=""; CMSG=""; CEND=""
  _vhost_apply_https_redirect
) 2>&1; drift_rc=$?
[ "$drift_rc" -ne 0 ] && printf '%s' "$drift_out" | grep -q 'https redirect insertion missed' \
  && grep -q cleanup "$CLEANUP_LOG" && grep -qF -- '-s reload' "$NGINX_LOG" \
  && ok "missing redirect anchor fails loudly and cleans up" \
  || ko "redirect drift guard did not fail loudly (rc=$drift_rc)"
: > "$CLEANUP_LOG"; : > "$NGINX_LOG"
printf 'server {}\n' > "$work/nginx/conf/vhost/plain.example.conf"
https_off_rc=0
(
  web_install_dir="$work/nginx"; domain=plain.example; https_flag=n
  PATH_SSL="$work/ssl"; CFAILURE=""
  _vhost_apply_https_redirect
) || https_off_rc=$?
[ "$https_off_rc" -eq 0 ] && ! grep -q cleanup "$CLEANUP_LOG" \
  && ok "HTTP-only vhost skips the redirect helper" \
  || ko "HTTP-only vhost touched the redirect path"

echo "== nginx test/reload helper =="
: > "$CLEANUP_LOG"; : > "$NGINX_LOG"
( web_install_dir="$work/nginx"; domain=example.com; CFAILURE=""; _vhost_test_and_reload ) \
  > "$work/reload-ok.out" 2>&1; reload_rc=$?
[ "$reload_rc" -eq 0 ] && grep -qF -- '-t' "$NGINX_LOG" && grep -qF -- '-s reload' "$NGINX_LOG" \
  && ! grep -q cleanup "$CLEANUP_LOG" \
  && ok "successful nginx -t reloads without cleanup" \
  || ko "nginx test/reload success path failed (rc=$reload_rc)"
: > "$CLEANUP_LOG"; : > "$NGINX_LOG"
( export NGINX_TEST_FAIL=1; web_install_dir="$work/nginx"; domain=example.com; CFAILURE=""
  _vhost_test_and_reload ) > "$work/reload-fail.out" 2>&1; reload_fail_rc=$?
[ "$reload_fail_rc" -ne 0 ] && grep -q cleanup "$CLEANUP_LOG" \
  && grep -qF 'Create virtualhost ... [' "$work/reload-fail.out" \
  && ok "failed nginx -t cleans up and reports failure" \
  || ko "nginx test/reload failure path failed (rc=$reload_fail_rc)"

echo "== acme install-cert helper =="
: > "$CLEANUP_LOG"; : > "$NGINX_LOG"; : > "$ACME_LOG"
( PATH_SSL="$work/ssl"; domain=cert.example; web_install_dir="$work/nginx"
  CFAILURE=""; CWARNING=""; CEND=""; export ACME_LOG ACME_MODE=ok
  _ssl_install_cert "$work/acme.sh" --force --install-cert -d cert.example ) \
  > "$work/cert-ok.out" 2>&1; cert_rc=$?
[ "$cert_rc" -eq 0 ] && grep -qF -- '--install-cert -d cert.example' "$ACME_LOG" \
  && [ ! -s "$work/cert-ok.out" ] && ! grep -q cleanup "$CLEANUP_LOG" \
  && ok "successful install-cert stays quiet" \
  || ko "install-cert success path failed (rc=$cert_rc)"
: > "$CLEANUP_LOG"; : > "$NGINX_LOG"; : > "$ACME_LOG"
: > "$work/ssl/cert.example.crt"
( PATH_SSL="$work/ssl"; domain=cert.example; web_install_dir="$work/nginx"
  CFAILURE=""; CWARNING=""; CEND=""; export ACME_LOG ACME_MODE=fail-with-cert CREATE_CERT="$work/ssl/cert.example.crt"
  _ssl_install_cert "$work/acme.sh" --force --install-cert -d cert.example ) \
  > "$work/cert-warn.out" 2>&1; cert_warn_rc=$?
[ "$cert_warn_rc" -eq 0 ] && grep -q 'reported failure after installing the certificate' "$work/cert-warn.out" \
  && ! grep -q cleanup "$CLEANUP_LOG" \
  && ok "install-cert reload failure keeps a delivered certificate" \
  || ko "install-cert warning path failed (rc=$cert_warn_rc)"
: > "$CLEANUP_LOG"; : > "$NGINX_LOG"; : > "$ACME_LOG"
rm -f "$work/ssl/cert.example.crt"
( PATH_SSL="$work/ssl"; domain=cert.example; web_install_dir="$work/nginx"
  CFAILURE=""; CWARNING=""; CEND=""; export ACME_LOG ACME_MODE=fail-no-cert
  _ssl_install_cert "$work/acme.sh" --force --install-cert -d cert.example ) \
  > "$work/cert-fail.out" 2>&1; cert_fail_rc=$?
[ "$cert_fail_rc" -ne 0 ] && grep -q 'install-cert failed for cert.example' "$work/cert-fail.out" \
  && grep -q 'temporary HTTP vhost was removed' "$work/cert-fail.out" \
  && grep -q cleanup "$CLEANUP_LOG" && grep -qF -- '-s reload' "$NGINX_LOG" \
  && ok "failed install-cert cleans up the half-installed vhost" \
  || ko "install-cert failure path failed (rc=$cert_fail_rc)"

echo ""
echo "Vhost tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
