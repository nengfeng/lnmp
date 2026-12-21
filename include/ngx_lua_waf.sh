#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

# LuaJIT/Lua library builds live in web-build.sh; reuse them so WAF setup
# cannot drift from the install/upgrade path.
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/web-build.sh"

# Build/install the Lua runtime the WAF needs.
_lua_waf_install_runtime() {
  # LuaJIT 2.0.5 left files that confuse a later install; clear them before
  # ensure_luajit checks the current marker/header.
  if [ -e "${WEB_LUAJIT_LIB}.2.0.5" ]; then
    find "${WEB_LUA_PREFIX}" -name '*luajit*' -print0 | xargs -0 -r rm -rf
  fi
  ensure_luajit y || { fail_msg "LuaJIT"; return 1; }
  ensure_lua_resty y || { fail_msg "lua-resty"; return 1; }
  # Lua 5.1's default search path includes share/lua/5.1; point it at the
  # installed tree once.
  if [ ! -h "${WEB_LUA_PREFIX}/share/lua/5.1" ]; then
    rm -rf "${WEB_LUA_PREFIX}/share/lua/5.1"
    ln -s "${WEB_LUA_PREFIX}/lib/lua" "${WEB_LUA_PREFIX}/share/lua/5.1"
  fi
  ensure_lua_cjson y || { fail_msg "lua-cjson"; return 1; }
}

# Abort when the installed server lacks lua-nginx-module.
# Usage: _lua_waf_require_module <label> <install_dir>
_lua_waf_require_module() {
  local label=$1 install_dir=$2 args
  args=$("${install_dir}/sbin/nginx" -V 2>&1 | grep 'configure arguments:' | awk -F: '{print $2}')
  if [ -z "$(echo ${args} | grep lua-nginx-module)" ]; then
    echo "${CFAILURE}Current ${label} was not compiled with lua-nginx-module.${CEND}"
    echo "${CWARNING}Please upgrade ${label} first (upgrade_web.sh adds the Lua module automatically), then retry.${CEND}"
    return 1
  fi
}

Nginx_lua_waf() {
  pushd "${current_dir}/src" > /dev/null || return 1
  if [ ! -e "${nginx_install_dir}/sbin/nginx" ]; then
    echo "${CWARNING}Nginx is not installed on your system! ${CEND}"
    exit 1
  fi
  _lua_waf_install_runtime || { popd > /dev/null; return 1; }
  _lua_waf_require_module "Nginx" "${nginx_install_dir}" || { popd > /dev/null; return 1; }
  popd > /dev/null
}

Tengine_lua_waf() {
  pushd "${current_dir}/src" > /dev/null || return 1
  if [ ! -e "${tengine_install_dir}/sbin/nginx" ]; then
    echo "${CWARNING}Tengine is not installed on your system! ${CEND}"
    exit 1
  fi
  _lua_waf_install_runtime || { popd > /dev/null; return 1; }
  _lua_waf_require_module "Tengine" "${tengine_install_dir}" || { popd > /dev/null; return 1; }
  popd > /dev/null
}

enable_lua_waf() {
  pushd ${current_dir}/src > /dev/null
  . ../include/check_dir.sh
  rm -f ngx_lua_waf.tar.gz
  src_url="https://github.com/loveshell/ngx_lua_waf/archive/master.tar.gz" && Download_src
  tar xzf ngx_lua_waf.tar.gz -C ${web_install_dir}/conf
  [ -e "${web_install_dir}/conf/resty" ] && /bin/mv ${web_install_dir}/conf/resty{,_bak}
  sed -i "s@/usr/local/nginx@${web_install_dir}@g" ${web_install_dir}/conf/waf.conf
  sed -i "s@/usr/local/nginx@${web_install_dir}@" ${web_install_dir}/conf/waf/config.lua
  sed -i "s@/data/wwwlogs@${wwwlogs_dir}@" ${web_install_dir}/conf/waf/config.lua
  [ -z "$(grep 'include waf.conf;' ${web_install_dir}/conf/nginx.conf)" ] && sed -i "s@ vhost/\*.conf;@&\n  include waf.conf;@" ${web_install_dir}/conf/nginx.conf
  ${web_install_dir}/sbin/nginx -t
  if [ $? -eq 0 ]; then
    svc_reload nginx
    echo "${CSUCCESS}ngx_lua_waf enabled successfully! ${CEND}"
    chown ${run_user}:${run_group} ${wwwlogs_dir}
  else
    echo "${CFAILURE}ngx_lua_waf enable failed! ${CEND}"
  fi
  popd > /dev/null
}

disable_lua_waf() {
  pushd ${current_dir}/src > /dev/null
  . ../include/check_dir.sh
  sed -i '/include waf.conf;/d' ${web_install_dir}/conf/nginx.conf
  ${web_install_dir}/sbin/nginx -t
  if [ $? -eq 0 ]; then
    rm -rf ${web_install_dir}/conf/{waf,waf.conf}
    [ -e "${web_install_dir}/conf/resty_bak" ] && /bin/mv ${web_install_dir}/conf/resty{_bak,}
    svc_reload nginx
    echo "${CSUCCESS}ngx_lua_waf disabled successfully! ${CEND}"
  else
    echo "${CFAILURE}ngx_lua_waf disable failed! ${CEND}"
  fi
  popd > /dev/null
}
