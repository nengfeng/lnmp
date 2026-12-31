#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# upgrade_web helpers, vhost/verynginx/web-build delegates, redis config
# Extracted from the former monolithic tools/test_offline.sh; runs standalone
# and is executed by tools/test_offline.sh for CI.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_lib.sh"

# shellcheck disable=SC1090  # _unit_lib is set by _lib.sh, sourced above
. "${_unit_lib}"

echo "== upgrade_build_now (same-version recompile; shared Nginx/Tengine/OpenResty) =="
CMSG=""; CEND=""; CWARNING=""
openssl_ver=3.5.10; pcre_ver=10.49

if printf '' | upgrade_build_now 1.0.1 1.0.0 n Nginx >/dev/null 2>&1; then ok "version differs -> rebuild"; else ko "version differs -> rebuild"; fi
if printf '' | upgrade_build_now 1.0.0 1.0.0 y Nginx >/dev/null 2>&1; then ok "non-interactive flag=y -> rebuild same version"; else ko "non-interactive flag=y"; fi
if printf 'y\n' | upgrade_build_now 1.0.0 1.0.0 n Nginx >/dev/null 2>&1; then ok "interactive same + 'y' -> rebuild"; else ko "interactive same + y"; fi
if printf 'Y\n' | upgrade_build_now 1.0.0 1.0.0 n Nginx >/dev/null 2>&1; then ok "interactive same + 'Y' -> rebuild"; else ko "interactive same + Y"; fi
if printf 'n\n' | upgrade_build_now 1.0.0 1.0.0 n Nginx >/dev/null 2>&1; then ko "interactive same + n -> rebuild anyway"; else ok "interactive same + 'n' -> keep installed + stop"; fi
if printf '\n' | upgrade_build_now 1.0.0 1.0.0 n Nginx >/dev/null 2>&1; then ko "interactive same + empty -> rebuild"; else ok "interactive same + empty -> keep installed + stop (default No)"; fi

_out=$(printf 'n\n' | upgrade_build_now 1.0.0 1.0.0 n Tengine 2>&1)
# `read -p` prompt prints only on a real terminal; verify source + emitted lines.
if grep -qF 'read -r -e -p "Recompile ${comp} anyway? [y/N]: " rebuild_same' "${ROOT}/include/upgrade_web.sh"; then ok "prompt names component + [y/N] (read -r -e -p)"; else ko "prompt source"; fi
case "$_out" in *"Tengine version is the same as installed (1.0.0)."*) ok "same-version message names component + old version";; *) ko "same message: $_out";; esac
case "$_out" in *openssl_ver=3.5.10*pcre_ver=10.49*) ok "reason lists openssl_ver/pcre_ver";; *) ko "reason fields: $_out";; esac
case "$_out" in *lua_**sources*) ok "reason lists lua_* sources";; *) ko "lua phrase: $_out";; esac
case "$_out" in *"rebuilding recompiles Tengine against current sources."*) ok "reason names component rebuild";; *) ko "component rebuild phrase: $_out";; esac
case "$_out" in *"Keeping installed Tengine; nothing rebuilt."*) ok "decline message";; *) ko "decline message: $_out";; esac

echo "== set_ld_opt (include/upgrade_web.sh) =="
# The bug class this function exists for: rewriting --with-ld-opt with
# `sed s@--with-ld-opt=[^ ]*@...@` stops at the first space, so an ld-opt whose
# value holds several tokens (the allocator supplies exactly that) left the
# tail of the OLD value stranded in the configure string.
_ld_args='--prefix=/usr/local/nginx --with-ld-opt=-L/usr/local/lib -Wl,-u,pcre_version --with-http_ssl_module'
got=$(set_ld_opt "$_ld_args" "-Wl,-rpath,/opt/lib")
want='--prefix=/usr/local/nginx --with-ld-opt=-Wl,-rpath,/opt/lib --with-http_ssl_module'
[ "$got" = "$want" ] && ok "multi-token old value fully replaced, no orphaned tail" || ko "got [$got]"
got=$(set_ld_opt "$_ld_args" "")
want='--prefix=/usr/local/nginx --with-http_ssl_module'
[ "$got" = "$want" ] && ok "empty new value drops --with-ld-opt entirely" || ko "got [$got]"
got=$(set_ld_opt "--with-ld-opt=-old --with-http_ssl_module" "-new")
[ "$got" = "--with-ld-opt=-new --with-http_ssl_module" ] && ok "single-token value replaced" || ko "got [$got]"
# Contract: set_ld_opt only ever REMOTES/REPLACES. Appending when the flag is
# absent is the CALLER's job (upgrade_web.sh checks the result and appends), so
# a no-op here is correct - pin it so a future "helpful" append cannot silently
# double the flag next to the caller's own append.
got=$(set_ld_opt "--prefix=/opt/x --with-http_v2_module" "-L/foo")
[ "$got" = "--prefix=/opt/x --with-http_v2_module" ] && ok "absent flag is left alone (caller appends)" || ko "got [$got]"

echo "== _ensure_lua_package_path (include/upgrade_web.sh) =="
_lp_conf="$work/nginx_lua.conf"
printf 'http {\n    server {\n        listen 80;\n    }\n}\n' > "$_lp_conf"
_ensure_lua_package_path "$_lp_conf"
grep -q 'lua_package_path "/usr/local/lib/lua/5.1/?.lua' "$_lp_conf" \
  && ok "missing lua_package_path is injected" || ko "lua_package_path was not injected"
grep -q 'lua_package_cpath "/usr/local/lib/lua/5.1/?.so' "$_lp_conf" \
  && ok "missing lua_package_cpath is injected" || ko "lua_package_cpath was not injected"
_ensure_lua_package_path "$_lp_conf"
[ "$(grep -c 'lua_package_path' "$_lp_conf")" -eq 1 ] \
  && ok "existing lua_package_path is not duplicated" || ko "lua_package_path was duplicated"
rm -f "$_lp_conf"


echo "== vhost helpers (vhost.sh) =="
if bash "$ROOT/tools/test_vhost.sh"; then
  ok "vhost helper tests passed"
else
  ko "vhost helper tests failed"
fi

echo "== web-build helpers (include/web-build.sh) =="
if bash "$ROOT/tools/test_web_build.sh"; then
  ok "web-build helper tests passed"
else
  ko "web-build helper tests failed"
fi

echo "== VeryNginx helpers (include/verynginx.sh) =="
if bash "$ROOT/tools/test_verynginx.sh"; then
  ok "VeryNginx helper tests passed"
else
  ko "VeryNginx helper tests failed"
fi

echo "== redis config: bundled modules are disabled =="
# Redis 8.12+ redis.conf loads ./modules/* Stack modules. The installer builds
# core-only, so those lines must be commented out or redis-server aborts.
_redis_cfg_ok=$(bash -c '
  . "$1/include/redis.sh"
  conf=$2
  cat > "$conf" <<EOF
loadmodule ./modules/redisbloom/redisbloom.so
loadmodule ./modules/redisearch/redisearch.so
loadmodule /opt/custom/custom.so
EOF
  redis_disable_bundled_modules "$conf" || exit 1
  grep -q "^# loadmodule ./modules/redisbloom/" "$conf" || exit 2
  grep -q "^# loadmodule ./modules/redisearch/" "$conf" || exit 3
  grep -q "^loadmodule /opt/custom/custom.so$" "$conf" || exit 4
  redis_disable_bundled_modules "$conf" || exit 5
' _ "$ROOT" "$work/redis.conf"; echo $?)
[ "${_redis_cfg_ok}" = 0 ] \
  && ok "redis config disables bundled modules and preserves user loadmodule" \
  || ko "redis config module handling regression (exit ${_redis_cfg_ok})"
_redis_upgrade_helper_ok=$(bash -c '
  cd "$1" || exit 1
  . include/upgrade_redis.sh
  declare -F redis_disable_bundled_modules >/dev/null || exit 2
' _ "$ROOT"; echo $?)
[ "${_redis_upgrade_helper_ok}" = 0 ] \
  && ok "upgrade_redis.sh loads the Redis helper it calls" \
  || ko "upgrade_redis.sh does not load redis_disable_bundled_modules (exit ${_redis_upgrade_helper_ok})"
unset _redis_cfg_ok _redis_upgrade_helper_ok

offline_summary "upgrade_web helpers, vhost/verynginx/web-build delegates, redis config"
