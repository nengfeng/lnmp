#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# Shared build helpers for Nginx/Tengine/OpenResty.
#
# Install and upgrade used to carry separate copies of the LuaJIT, Lua
# library and brotli setup. Keeping them here means a fix (or a version bump)
# only has to be made once. All helpers assume the caller is in ${current_dir}/src
# and return non-zero on failure; the caller decides which fail_msg to print.

if [ -n "${_WEB_BUILD_SH_LOADED:-}" ]; then
  return 0
fi
_WEB_BUILD_SH_LOADED=1

# Install prefix and derived paths. Overridable so the offline tests can use a
# temporary tree instead of touching /usr/local.
WEB_LUA_PREFIX="${WEB_LUA_PREFIX:-/usr/local}"
WEB_LUA_LIB_DIR="${WEB_LUA_LIB_DIR:-${WEB_LUA_PREFIX}/lib/lua/5.1}"
WEB_LUAJIT_LIB="${WEB_LUAJIT_LIB:-${WEB_LUA_PREFIX}/lib/libluajit-5.1.so}"
WEB_LUAJIT_INC="${WEB_LUAJIT_INC:-${WEB_LUA_PREFIX}/include/luajit-2.1}"

# Fetch a source archive through Download_src, reusing a valid cached file.
# Usage: _web_fetch <filename> <url>
_web_fetch() {
  local file=$1 url=$2
  # Let Download_src own reuse as well: it probes cached archives for
  # truncation/corruption and aligns the top-level dir. A bare `[ -s file ]`
  # would hand a half-downloaded tarball straight to tar.
  src_url="${url}"
  Download_src "${file}"
}

# Fail with an actionable message when a pre-downloaded archive is absent.
_web_require_archive() {
  local file=$1
  if [ ! -s "${file}" ]; then
    echo "${CERROR}${file} is missing or empty in src/. Pre-download it with ./download_sources.sh <component> and retry.${CEND}"
    return 1
  fi
}

# Build/install LuaJIT when it is missing or does not match versions.txt.
# Usage: ensure_luajit [download]
#   download=y  fetch the archive with Download_src when it is absent
ensure_luajit() {
  local download=${1:-}
  local marker="${WEB_LUAJIT_LIB}"
  local header="${WEB_LUAJIT_INC}/luajit.h"
  local file="luajit2-${luajit2_ver}.tar.gz"
  local dir="luajit2-${luajit2_ver}"
  # 与默认 5.1 行为相比，开启 LUA52COMPAT 才能拿到 table.unpack、__pairs、
  # os.execute 返回布尔值等 Lua 5.2 兼容语义；stamp 带上构建变体，旧安装会
  # 在下次安装/升级时自动重编译一次，而不是一直复用未开该开关的库。
  local luajit_xcflags="-DLUAJIT_ENABLE_LUA52COMPAT"
  local stamp="${luajit2_ver}+lua52compat"
  local reason

  reason=$(_lib_rebuild_reason "${stamp}" "${marker}" _luajit2_installed_ver)
  if [ ! -e "${marker}" ] || [ ! -f "${header}" ] || [ -n "${reason}" ]; then
    if [ -n "${reason}" ]; then
      echo "${CWARNING}LuaJIT rebuild required (${reason}); rebuilding...${CEND}"
    fi
    if [ "${download}" = y ]; then
      _web_fetch "${file}" "https://github.com/openresty/luajit2/archive/refs/tags/v${luajit2_ver}.tar.gz" || return 1
    fi
    _web_require_archive "${file}" || return 1
    rm -rf "${dir}"
    tar xzf "${file}" || return 1
    pushd "${dir}" > /dev/null || return 1
    if ! make -j"$(nproc)" XCFLAGS="${luajit_xcflags}" \
      || ! make install XCFLAGS="${luajit_xcflags}"; then
      popd > /dev/null
      return 1
    fi
    echo "${stamp}" > "${WEB_LUAJIT_LIB%/*}/.lnmp-luajit2.version"
    popd > /dev/null
    rm -rf "${dir}"
    ldconfig
  fi

  export LUAJIT_LIB="${WEB_LUAJIT_LIB%/*}"
  export LUAJIT_INC="${WEB_LUAJIT_INC}"
  return 0
}

# Install the pure-Lua resty libraries when missing or outdated.
# Usage: ensure_lua_resty [download]
ensure_lua_resty() {
  local download=${1:-}
  local reason file dir

  file="lua-resty-core-${lua_resty_core_ver}.tar.gz"
  dir="lua-resty-core-${lua_resty_core_ver}"
  reason=$(_lib_rebuild_reason "${lua_resty_core_ver}" "${WEB_LUA_LIB_DIR}/resty/core.lua" _lua_resty_core_installed_ver)
  if [ ! -e "${WEB_LUA_LIB_DIR}/resty/core.lua" ] || [ -n "${reason}" ]; then
    if [ -n "${reason}" ]; then
      echo "${CWARNING}lua-resty-core rebuild required (${reason}); rebuilding...${CEND}"
    fi
    if [ "${download}" = y ]; then
      _web_fetch "${file}" "https://github.com/openresty/lua-resty-core/archive/refs/tags/v${lua_resty_core_ver}.tar.gz" || return 1
    fi
    _web_require_archive "${file}" || return 1
    rm -rf "${dir}"
    tar xzf "${file}" || return 1
    pushd "${dir}" > /dev/null || return 1
    if ! make install LUA_LIB_DIR="${WEB_LUA_LIB_DIR}"; then
      popd > /dev/null
      return 1
    fi
    echo "${lua_resty_core_ver}" > "${WEB_LUA_LIB_DIR}/.lnmp-lua-resty-core.version"
    popd > /dev/null
    rm -rf "${dir}"
  fi
  # Create resty/core/init.lua so require("resty.core") works, even when the
  # resty/core.lua + version marker are already in place (partial uninstall).
  # Lua require("resty.core") searches resty/core.so then resty/core/init.lua.
  if [ -f "${WEB_LUA_LIB_DIR}/resty/core.lua" ] && [ ! -e "${WEB_LUA_LIB_DIR}/resty/core/init.lua" ]; then
    mkdir -p "${WEB_LUA_LIB_DIR}/resty/core" || return 1
    cp "${WEB_LUA_LIB_DIR}/resty/core.lua" "${WEB_LUA_LIB_DIR}/resty/core/init.lua" || return 1
  fi

  file="lua-resty-lrucache-${lua_resty_lrucache_ver}.tar.gz"
  dir="lua-resty-lrucache-${lua_resty_lrucache_ver}"
  reason=$(_lib_rebuild_reason "${lua_resty_lrucache_ver}" "${WEB_LUA_LIB_DIR}/resty/lrucache.lua" _lua_resty_lrucache_installed_ver)
  if [ ! -e "${WEB_LUA_LIB_DIR}/resty/lrucache.lua" ] || [ -n "${reason}" ]; then
    if [ -n "${reason}" ]; then
      echo "${CWARNING}lua-resty-lrucache rebuild required (${reason}); rebuilding...${CEND}"
    fi
    if [ "${download}" = y ]; then
      _web_fetch "${file}" "https://github.com/openresty/lua-resty-lrucache/archive/refs/tags/v${lua_resty_lrucache_ver}.tar.gz" || return 1
    fi
    _web_require_archive "${file}" || return 1
    rm -rf "${dir}"
    tar xzf "${file}" || return 1
    pushd "${dir}" > /dev/null || return 1
    if ! make install LUA_LIB_DIR="${WEB_LUA_LIB_DIR}"; then
      popd > /dev/null
      return 1
    fi
    echo "${lua_resty_lrucache_ver}" > "${WEB_LUA_LIB_DIR}/.lnmp-lua-resty-lrucache.version"
    popd > /dev/null
    rm -rf "${dir}"
  fi
  return 0
}

# Build/install lua-cjson when missing or outdated.
# Usage: ensure_lua_cjson [download]
ensure_lua_cjson() {
  local download=${1:-}
  local file="lua-cjson-${lua_cjson_ver}.tar.gz"
  local dir="lua-cjson-${lua_cjson_ver}"
  local reason

  reason=$(_lib_rebuild_reason "${lua_cjson_ver}" "${WEB_LUA_LIB_DIR}/cjson.so" _lua_cjson_installed_ver)
  if [ ! -e "${WEB_LUA_LIB_DIR}/cjson.so" ] || [ -n "${reason}" ]; then
    if [ -n "${reason}" ]; then
      echo "${CWARNING}lua-cjson rebuild required (${reason}); rebuilding...${CEND}"
    fi
    if [ "${download}" = y ]; then
      _web_fetch "${file}" "https://github.com/openresty/lua-cjson/archive/refs/tags/${lua_cjson_ver}.tar.gz" || return 1
    fi
    _web_require_archive "${file}" || return 1
    rm -rf "${dir}"
    tar xzf "${file}" || return 1
    pushd "${dir}" > /dev/null || return 1
    sed -i 's@^LUA_INCLUDE_DIR.*@&/luajit-2.1@' Makefile
    if ! make -j"$(nproc)" || ! make install; then
      popd > /dev/null
      rm -rf "${dir}"
      return 1
    fi
    if [ ! -e "${WEB_LUA_LIB_DIR}/cjson.so" ]; then
      popd > /dev/null
      rm -rf "${dir}"
      return 1
    fi
    echo "${lua_cjson_ver}" > "${WEB_LUA_LIB_DIR}/.lnmp-lua-cjson.version"
    popd > /dev/null
    rm -rf "${dir}"
  fi
  return 0
}

# Extract and build ngx_brotli + its bundled brotli static library.
# Usage: ensure_brotli [download] [force]
#   download=y  fetch both archives with Download_src when absent
#   force=y     rebuild even when ngx_brotli already exists
ensure_brotli() {
  local download=${1:-}
  local force=${2:-}
  local master="ngx_brotli-master.tar.gz"
  local brotli="brotli-${brotli_ver}.tar.gz"

  if [ "${force}" != y ] && [ -d "ngx_brotli" ]; then
    return 0
  fi

  if [ "${download}" = y ]; then
    _web_fetch "${master}" "https://github.com/google/ngx_brotli/archive/refs/heads/master.tar.gz" || return 1
    _web_fetch "${brotli}" "https://github.com/google/brotli/archive/refs/tags/v${brotli_ver}.tar.gz" || return 1
  fi

  _web_require_archive "${master}" || return 1
  rm -rf ngx_brotli-master
  tar xzf "${master}" || return 1
  if [ -d ngx_brotli-master ]; then
    rm -rf ngx_brotli
    mv ngx_brotli-master ngx_brotli || return 1
  elif [ ! -d ngx_brotli ]; then
    return 1
  fi

  _web_require_archive "${brotli}" || return 1
  rm -rf "brotli-${brotli_ver}"
  tar xzf "${brotli}" || return 1
  rm -rf ngx_brotli/deps/brotli
  mkdir -p ngx_brotli/deps || return 1
  mv "brotli-${brotli_ver}" ngx_brotli/deps/brotli || return 1

  pushd ngx_brotli/deps/brotli > /dev/null || return 1
  mkdir -p out || { popd > /dev/null; return 1; }
  pushd out > /dev/null || { popd > /dev/null; return 1; }
  # Plain Release build (-O3, portable codegen). The former custom flags
  # (-march=native -mtune=native) baked the build host's CPU features into the
  # nginx binary: a VPS live-migrated onto older hardware then dies with SIGILL.
  if ! cmake -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
       -DCMAKE_INSTALL_PREFIX=./installed ..; then
    popd > /dev/null
    popd > /dev/null
    return 1
  fi
  if ! cmake --build . --config Release --target brotlienc; then
    popd > /dev/null
    popd > /dev/null
    return 1
  fi
  popd > /dev/null
  popd > /dev/null
  return 0
}

# Environment lua-nginx-module and the Lua libraries expect.
export_lua_env() {
  export LUAJIT_LIB="${WEB_LUAJIT_LIB%/*}"
  export LUAJIT_INC="${WEB_LUAJIT_INC}"
  export LUA_PATH="${WEB_LUA_LIB_DIR}/?.lua;${WEB_LUA_LIB_DIR}/?/init.lua;${WEB_LUA_PREFIX}/share/lua/5.1/?.lua;${WEB_LUA_PREFIX}/share/lua/5.1/?/init.lua;;"
  export LUA_CPATH="${WEB_LUA_LIB_DIR}/?.so;;"
}
