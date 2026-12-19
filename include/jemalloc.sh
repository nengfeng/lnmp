#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

# Installed jemalloc version from jemalloc-config ("5.3.1-0-g..."); optional
# first argument overrides the install prefix for tests.
_jemalloc_installed_ver() {
  local prefix="${1:-/usr/local}" cfg raw=""
  cfg="${prefix}/bin/jemalloc-config"
  [ -x "${cfg}" ] || return 0
  raw=$("${cfg}" --version 2>/dev/null | head -1)
  printf '%s\n' "${raw}" | sed -n 's/^\([0-9][0-9.]*\).*/\1/p'
  return 0
}

Install_Jemalloc() {
  local _reason=""
  _reason=$(_lib_rebuild_reason "${jemalloc_ver}" "/usr/local/lib/libjemalloc.so" _jemalloc_installed_ver)
  if [ ! -e "/usr/local/lib/libjemalloc.so" ] || [ -n "${_reason}" ]; then
    if [ -n "${_reason}" ]; then
      echo "${CWARNING}jemalloc rebuild required (${_reason}); rebuilding...${CEND}"
    fi
    pushd ${current_dir}/src > /dev/null
    tar xjf jemalloc-${jemalloc_ver}.tar.bz2
    pushd jemalloc-${jemalloc_ver} > /dev/null
    ./configure --prefix=/usr/local
    compile_and_install
    popd > /dev/null
    if [ -f "/usr/local/lib/libjemalloc.so" ]; then
      add_lib_path /usr/local/lib
      success_msg "jemalloc"
      cleanup_src jemalloc-${jemalloc_ver}
    else
      fail_msg "jemalloc"
    fi
    popd > /dev/null
  fi
}
