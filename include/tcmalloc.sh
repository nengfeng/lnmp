#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

# Installed gperftools (tcmalloc) version from its header ("2.18" when the
# patch component is empty); optional first argument overrides the prefix for
# tests.
_tcmalloc_installed_ver() {
  local prefix="${1:-/usr/local}" major="" minor="" patch="" ver=""
  local hdr="${prefix}/include/gperftools/tcmalloc.h"
  if [ -r "${hdr}" ]; then
    major=$(awk '/^#define TC_VERSION_MAJOR[[:space:]]/{print $3; exit}' "${hdr}")
    minor=$(awk '/^#define TC_VERSION_MINOR[[:space:]]/{print $3; exit}' "${hdr}")
    patch=$(awk '/^#define TC_VERSION_PATCH[[:space:]]/{gsub(/"/, "", $3); print $3; exit}' "${hdr}")
  fi
  if [ -n "${major}" ] && [ -n "${minor}" ]; then
    if [ -n "${patch}" ]; then
      ver="${major}.${minor}.${patch}"
    else
      ver="${major}.${minor}"
    fi
  fi
  if [ -z "${ver}" ]; then
    local pc="${prefix}/lib/pkgconfig/libtcmalloc.pc"
    [ -r "${pc}" ] && ver=$(sed -n 's/^Version:[[:space:]]*//p' "${pc}" | head -1)
  fi
  [ -n "${ver}" ] && printf '%s\n' "${ver}"
  return 0
}

Install_Tcmalloc() {
  local _reason=""
  _reason=$(_lib_rebuild_reason "${tcmalloc_ver}" "/usr/local/lib/libtcmalloc.so" _tcmalloc_installed_ver)
  if [ ! -e "/usr/local/lib/libtcmalloc.so" ] || [ -n "${_reason}" ]; then
    if [ -n "${_reason}" ]; then
      echo "${CWARNING}tcmalloc rebuild required (${_reason}); rebuilding...${CEND}"
    fi
    pushd ${current_dir}/src > /dev/null
    tar xzf gperftools-${tcmalloc_ver}.tar.gz
    pushd gperftools-${tcmalloc_ver} > /dev/null
    ./configure --prefix=/usr/local
    compile_and_install
    popd > /dev/null
    if [ -f "/usr/local/lib/libtcmalloc.so" ]; then
      add_lib_path /usr/local/lib
      success_msg "tcmalloc (gperftools)"
      cleanup_src gperftools-${tcmalloc_ver}
    else
      fail_msg "tcmalloc"
    fi
    popd > /dev/null
  fi
}