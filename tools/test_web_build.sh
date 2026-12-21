#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for include/web-build.sh. No network, no real compiler.
#
# Run: tools/test_web_build.sh
# Called by tools/test_offline.sh so the main suite stays the single entry point.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/versions.txt"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
ko(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

CWARNING=""; CEND=""; CFAILURE=""
current_dir="$ROOT"
. "$ROOT/include/web-build.sh"

WEB_LUA_PREFIX="$work/prefix"
WEB_LUA_LIB_DIR="$WEB_LUA_PREFIX/lib/lua/5.1"
WEB_LUAJIT_LIB="$WEB_LUA_PREFIX/lib/libluajit-5.1.so"
WEB_LUAJIT_INC="$WEB_LUA_PREFIX/include/luajit-2.1"

# Stamps live next to the install, exactly like the real installers.
_luajit2_installed_ver(){ head -1 "${WEB_LUAJIT_LIB%/*}/.lnmp-luajit2.version" 2>/dev/null; }
_lua_resty_core_installed_ver(){ head -1 "${WEB_LUA_LIB_DIR}/.lnmp-lua-resty-core.version" 2>/dev/null; }
_lua_resty_lrucache_installed_ver(){ head -1 "${WEB_LUA_LIB_DIR}/.lnmp-lua-resty-lrucache.version" 2>/dev/null; }
_lua_cjson_installed_ver(){ head -1 "${WEB_LUA_LIB_DIR}/.lnmp-lua-cjson.version" 2>/dev/null; }

_lib_rebuild_reason(){
  local expected=$1 marker=$2 probe=$3 installed
  [ -e "${marker}" ] || return 0
  installed=$("${probe}")
  if [ "${installed}" != "${expected}" ]; then
    echo "installed ${installed:-unknown}, expected ${expected}"
  fi
}

MAKE_LOG="$work/make.log"
TAR_LOG="$work/tar.log"
FETCH_LOG="$work/fetch.log"
: > "$MAKE_LOG"; : > "$TAR_LOG"; : > "$FETCH_LOG"

Download_src(){
  echo "$1" >> "$FETCH_LOG"
  echo fixture > "$1"
}

tar(){
  echo "$2" >> "$TAR_LOG"
  local file=$2 dir
  case "${file}" in
    luajit2-*.tar.gz) dir="${file%.tar.gz}" ;;
    lua-resty-core-*.tar.gz) dir="${file%.tar.gz}" ;;
    lua-resty-lrucache-*.tar.gz) dir="${file%.tar.gz}" ;;
    lua-cjson-*.tar.gz) dir="${file%.tar.gz}" ;;
    ngx_brotli-master.tar.gz) dir="ngx_brotli-master" ;;
    brotli-*.tar.gz) dir="${file%.tar.gz}" ;;
    *) return 1 ;;
  esac
  mkdir -p "${dir}"
  [ "${file}" = "lua-cjson-${lua_cjson_ver}.tar.gz" ] && : > "${dir}/Makefile"
  return 0
}

make(){
  echo "$PWD" >> "$MAKE_LOG"
  case "$PWD" in
    */luajit2-*)
      mkdir -p "${WEB_LUAJIT_LIB%/*}" "${WEB_LUAJIT_INC}"
      echo fixture > "${WEB_LUAJIT_LIB}"
      echo fixture > "${WEB_LUAJIT_INC}/luajit.h"
      ;;
    */lua-resty-core-*)
      mkdir -p "${WEB_LUA_LIB_DIR}/resty"
      echo fixture > "${WEB_LUA_LIB_DIR}/resty/core.lua"
      ;;
    */lua-resty-lrucache-*)
      mkdir -p "${WEB_LUA_LIB_DIR}/resty"
      echo fixture > "${WEB_LUA_LIB_DIR}/resty/lrucache.lua"
      ;;
    */lua-cjson-*)
      mkdir -p "${WEB_LUA_LIB_DIR}"
      echo fixture > "${WEB_LUA_LIB_DIR}/cjson.so"
      ;;
  esac
  return 0
}

cmake(){ return 0; }
ldconfig(){ return 0; }
nproc(){ echo 1; }

src="$work/src"; mkdir -p "$src"; cd "$src" || exit 97

echo "== export_lua_env =="
export_lua_env
[ "${LUAJIT_LIB}" = "${WEB_LUA_PREFIX}/lib" ] \
  && [ "${LUAJIT_INC}" = "${WEB_LUAJIT_INC}" ] \
  && [[ "${LUA_PATH}" == "${WEB_LUA_LIB_DIR}/?.lua"* ]] \
  && [[ "${LUA_CPATH}" == "${WEB_LUA_LIB_DIR}/?.so"* ]] \
  && ok "LuaJIT/Lua paths follow WEB_LUA_PREFIX" \
  || ko "Lua env paths are wrong: LIB=${LUAJIT_LIB} INC=${LUAJIT_INC}"

echo "== ensure_luajit =="
mkdir -p "${WEB_LUAJIT_LIB%/*}" "${WEB_LUAJIT_INC}"
: > "${WEB_LUAJIT_LIB}"; : > "${WEB_LUAJIT_INC}/luajit.h"
echo "${luajit2_ver}" > "${WEB_LUAJIT_LIB%/*}/.lnmp-luajit2.version"
: > "$MAKE_LOG"
ensure_luajit >/dev/null 2>&1
[ $? -eq 0 ] && [ ! -s "$MAKE_LOG" ] \
  && ok "current LuaJIT is reused without rebuilding" \
  || ko "current LuaJIT was rebuilt or failed"

rm -f "${WEB_LUAJIT_LIB}" "${WEB_LUAJIT_INC}/luajit.h" "${WEB_LUAJIT_LIB%/*}/.lnmp-luajit2.version"
: > "$MAKE_LOG"
ensure_luajit y >/dev/null 2>&1
[ -s "${WEB_LUAJIT_LIB}" ] && [ -s "${WEB_LUAJIT_INC}/luajit.h" ] \
  && [ -s "$MAKE_LOG" ] && [ -s "$FETCH_LOG" ] \
  && ok "missing LuaJIT is fetched and rebuilt" \
  || ko "LuaJIT rebuild did not produce the marker/header"

echo "== _web_fetch =="
: > "$FETCH_LOG"
echo fixture > cached.tar.gz
_web_fetch cached.tar.gz "https://example.invalid/cached.tar.gz" >/dev/null 2>&1
grep -q 'cached.tar.gz' "$FETCH_LOG" \
  && ok "_web_fetch delegates cached archives to Download_src (integrity probe)" \
  || ko "_web_fetch reused a cached file without probing it"

echo "== ensure_lua_resty =="
mkdir -p "${WEB_LUA_LIB_DIR}/resty"
echo core > "${WEB_LUA_LIB_DIR}/resty/core.lua"; echo lru > "${WEB_LUA_LIB_DIR}/resty/lrucache.lua"
echo "${lua_resty_core_ver}" > "${WEB_LUA_LIB_DIR}/.lnmp-lua-resty-core.version"
echo "${lua_resty_lrucache_ver}" > "${WEB_LUA_LIB_DIR}/.lnmp-lua-resty-lrucache.version"
: > "$MAKE_LOG"
ensure_lua_resty >/dev/null 2>&1
[ $? -eq 0 ] && [ ! -s "$MAKE_LOG" ] \
  && ok "current resty libraries are reused" \
  || ko "current resty libraries were rebuilt or failed"

# core.lua and the stamp can be present while resty/core/init.lua is missing
# (partial uninstall/old tree). require("resty.core") needs init.lua, so it
# must be recreated without rebuilding the library.
rm -rf "${WEB_LUA_LIB_DIR}/resty/core"
: > "$MAKE_LOG"
ensure_lua_resty >/dev/null 2>&1
[ $? -eq 0 ] && [ ! -s "$MAKE_LOG" ] && [ -s "${WEB_LUA_LIB_DIR}/resty/core/init.lua" ] \
  && ok "missing resty/core/init.lua is recreated without rebuilding" \
  || ko "resty/core/init.lua was not recreated when core.lua already existed"

rm -f "${WEB_LUA_LIB_DIR}/resty/core.lua" "${WEB_LUA_LIB_DIR}/resty/lrucache.lua" \
      "${WEB_LUA_LIB_DIR}/.lnmp-lua-resty-core.version" "${WEB_LUA_LIB_DIR}/.lnmp-lua-resty-lrucache.version"
: > "$MAKE_LOG"
ensure_lua_resty y >/dev/null 2>&1
[ -s "${WEB_LUA_LIB_DIR}/resty/core.lua" ] && [ -s "${WEB_LUA_LIB_DIR}/resty/lrucache.lua" ] \
  && [ -s "${WEB_LUA_LIB_DIR}/resty/core/init.lua" ] && [ -s "$MAKE_LOG" ] \
  && ok "missing resty libraries are fetched, built and linked" \
  || ko "resty rebuild did not produce core/lrucache/init.lua"

echo "== ensure_lua_cjson =="
: > "${WEB_LUA_LIB_DIR}/cjson.so"
echo "${lua_cjson_ver}" > "${WEB_LUA_LIB_DIR}/.lnmp-lua-cjson.version"
: > "$MAKE_LOG"
ensure_lua_cjson >/dev/null 2>&1
[ $? -eq 0 ] && [ ! -s "$MAKE_LOG" ] \
  && ok "current lua-cjson is reused" \
  || ko "current lua-cjson was rebuilt or failed"

rm -f "${WEB_LUA_LIB_DIR}/cjson.so" "${WEB_LUA_LIB_DIR}/.lnmp-lua-cjson.version"
: > "$MAKE_LOG"
ensure_lua_cjson y >/dev/null 2>&1
[ -s "${WEB_LUA_LIB_DIR}/cjson.so" ] && [ -s "$MAKE_LOG" ] \
  && ok "missing lua-cjson is fetched and built" \
  || ko "lua-cjson rebuild did not produce cjson.so"

echo "== ensure_brotli =="
mkdir -p ngx_brotli
: > "$TAR_LOG"
ensure_brotli >/dev/null 2>&1
[ $? -eq 0 ] && [ ! -s "$TAR_LOG" ] \
  && ok "existing ngx_brotli is reused" \
  || ko "existing ngx_brotli was rebuilt or failed"

rm -rf ngx_brotli
echo fixture > ngx_brotli-master.tar.gz
echo fixture > "brotli-${brotli_ver}.tar.gz"
: > "$TAR_LOG"
ensure_brotli >/dev/null 2>&1
[ -d ngx_brotli/deps/brotli ] && [ -s "$TAR_LOG" ] \
  && ok "missing ngx_brotli is extracted and brotli is staged" \
  || ko "ngx_brotli extraction did not stage deps/brotli"

rm -rf ngx_brotli
: > "$TAR_LOG"
ensure_brotli y y >/dev/null 2>&1
[ -d ngx_brotli/deps/brotli ] && [ -s "$TAR_LOG" ] \
  && ok "force rebuild re-extracts ngx_brotli" \
  || ko "force rebuild did not re-extract ngx_brotli"

echo "== lua waf helpers =="
. "$ROOT/include/ngx_lua_waf.sh"
# The ensure_* tests above left current markers, so this must not rebuild.
mkdir -p "${WEB_LUA_PREFIX}/share/lua"
rm -rf "${WEB_LUA_PREFIX}/share/lua/5.1"
: > "$MAKE_LOG"
_lua_waf_install_runtime >/dev/null 2>&1
[ $? -eq 0 ] && [ ! -s "$MAKE_LOG" ] && [ -h "${WEB_LUA_PREFIX}/share/lua/5.1" ] \
  && ok "lua waf runtime reuses current Lua libs and links share/lua" \
  || ko "lua waf runtime rebuilt or missed the share/lua link"

mkdir -p "$work/fake-nginx/sbin"
cat > "$work/fake-nginx/sbin/nginx" <<'EOF'
#!/bin/bash
echo "configure arguments: --add-module=../lua-nginx-module-0.10.28" >&2
EOF
chmod +x "$work/fake-nginx/sbin/nginx"
_lua_waf_require_module "Nginx" "$work/fake-nginx" >/dev/null 2>&1 \
  && ok "lua waf module guard accepts a Lua-enabled server" \
  || ko "lua waf module guard rejected a Lua-enabled server"

cat > "$work/fake-nginx/sbin/nginx" <<'EOF'
#!/bin/bash
echo "configure arguments: --without-http_rewrite_module" >&2
EOF
chmod +x "$work/fake-nginx/sbin/nginx"
if _lua_waf_require_module "Nginx" "$work/fake-nginx" >/dev/null 2>&1; then
  ko "lua waf module guard accepted a server without Lua"
else
  ok "lua waf module guard rejects a server without Lua"
fi

echo ""
echo "Web build tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
