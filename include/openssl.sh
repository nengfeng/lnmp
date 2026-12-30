#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

# All supported PHP versions use the same OpenSSL configure argument, so a
# single php_with_ssl variable serves every version (each include/php-X.Y.sh
# passes ${php_with_ssl} to the unified Install_PHP). Adding a new PHP version
# no longer needs a new variable here -- the value is identical across versions.
# The _with_openssl/_with_curl variants were removed as dead: php.sh hardcodes
# those two arguments and never consumed the per-version copies.

# The support window (Debian 12+) only ships OpenSSL 3.x; the 1.0/1.1
# branches existed for releases below that window and are gone with it.
# Callable again by the PHP upgrade path (argument 'y' means PHP is being
# built/upgraded, so a local OpenSSL tree is wanted on OpenSSL 3 hosts).
# Usage: _openssl_init_php_ssl [php_selected]
_openssl_init_php_ssl() {
  local php_selected=${1:-${php_option:-}}
  with_old_openssl_flag=""
  if openssl version 2>/dev/null | grep -Eqi 'OpenSSL 3.*'; then
    php_with_ssl="--with-ssl"
    if [[ "${php_selected}" =~ ^[1-${PHP_OPTION_MAX}]$ || "${php_selected}" == 'y' ]]; then
      with_old_openssl_flag=y
    fi
  else
    php_with_ssl="--with-ssl=${openssl_install_dir}"
    with_old_openssl_flag=y
  fi
}
_openssl_init_php_ssl "${php_option:-}"

# Marker for an installed OpenSSL build. OpenSSL 3.x on Debian/Ubuntu installs
# into lib64 while older configure flags used lib; accept either so a
# current install is not rebuilt on every run.
_openssl_install_marker() {
  local prefix="${1:-${openssl_install_dir}}"
  if [ -e "${prefix}/lib/libssl.a" ]; then
    printf '%s\n' "${prefix}/lib/libssl.a"
  elif [ -e "${prefix}/lib64/libssl.a" ]; then
    printf '%s\n' "${prefix}/lib64/libssl.a"
  else
    printf '%s\n' "${prefix}/lib/libssl.a"
  fi
}

# Why the configured OpenSSL tree needs (re)building; empty when current.
# A missing marker is reported too so callers can decide to fetch/install it.
_openssl_rebuild_reason() {
  local marker reason
  marker=$(_openssl_install_marker "${openssl_install_dir}")
  if [ ! -e "${marker}" ]; then
    printf 'not installed (%s missing)\n' "${marker}"
    return 0
  fi
  reason=$(_lib_rebuild_reason "${openssl_ver}" "${marker}" _openssl_installed_ver)
  [ -n "${reason}" ] && printf '%s\n' "${reason}"
  return 0
}

# rc 0 when the OpenSSL install is wanted and absent or version-mismatched.
_openssl_rebuild_needed() {
  [[ "${with_old_openssl_flag}" == 'y' ]] || return 1
  [ -n "$(_openssl_rebuild_reason)" ]
}

# Installed OpenSSL version from its header (the binary can report a different
# runtime library version when libcrypto was upgraded separately). Optional
# first argument overrides the install prefix for tests.
_openssl_installed_ver() {
  local prefix="${1:-${openssl_install_dir}}" ver=""
  local hdr="${prefix}/include/openssl/opensslv.h"
  if [ -r "${hdr}" ]; then
    ver=$(sed -n 's/^#[[:space:]]*define OPENSSL_VERSION_STR "\([^"]*\)".*/\1/p' "${hdr}" | head -1)
  fi
  if [ -z "${ver}" ] && [ -x "${prefix}/bin/openssl" ]; then
    ver=$("${prefix}/bin/openssl" version 2>/dev/null | sed -n 's/^OpenSSL \([0-9][0-9.]*\).*/\1/p' | head -1)
  fi
  [ -n "${ver}" ] && printf '%s\n' "${ver}"
  return 0
}

Install_openSSL() {
  if [[ "${with_old_openssl_flag}" == 'y' ]]; then
    local _marker="" _reason=""
    _marker=$(_openssl_install_marker)
    _reason=$(_lib_rebuild_reason "${openssl_ver}" "${_marker}" _openssl_installed_ver)
    if [ ! -e "${_marker}" ] || [ -n "${_reason}" ]; then
      if [ -n "${_reason}" ]; then
        echo "${CWARNING}OpenSSL rebuild required (${_reason}); rebuilding...${CEND}"
      fi
      pushd ${current_dir}/src > /dev/null || return 1
      if ! tar xzf openssl-${openssl_ver}.tar.gz || ! pushd openssl-${openssl_ver} > /dev/null; then
        echo "${CFAILURE}OpenSSL extraction failed (openssl-${openssl_ver}.tar.gz)${CEND}"
        popd > /dev/null 2>&1 || true
        return 1
      fi
      # A fresh OpenSSL source tree has no Makefile until ./config runs, so
      # "make clean" is only meaningful when a previous build left one behind.
      make clean || true
      if ! ./config -Wl,-rpath=${openssl_install_dir}/lib -fPIC --prefix=${openssl_install_dir} --openssldir=${openssl_install_dir} || ! make depend || ! compile_and_install; then
        echo "${CFAILURE}OpenSSL build failed${CEND}"
        popd > /dev/null 2>&1 || true
        popd > /dev/null 2>&1 || true
        return 1
      fi
      popd > /dev/null
      # OpenSSL 3.x 默认构建共享库，检查 libcrypto.so 或 libcrypto.a
      local installed_ok=0
      if { [ -f "${openssl_install_dir}/lib/libcrypto.a" ] || [ -f "${openssl_install_dir}/lib/libcrypto.so" ] \
        || [ -f "${openssl_install_dir}/lib64/libcrypto.a" ] || [ -f "${openssl_install_dir}/lib64/libcrypto.so" ]; } \
         && mkdir -p "${openssl_install_dir}/certs" \
         && /bin/cp cacert.pem "${openssl_install_dir}/cert.pem"; then
        success_msg "openSSL"
        cleanup_src openssl-${openssl_ver}
        installed_ok=1
      else
        fail_msg "openSSL"
      fi
      popd > /dev/null
      [ "${installed_ok}" -eq 1 ] || return 1
    fi
  fi
  return 0
}
