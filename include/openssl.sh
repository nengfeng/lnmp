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
if openssl version | grep -Eqi 'OpenSSL 3.*'; then
  php_with_ssl="--with-ssl"

  [[ ${php_option} =~ ^[1-${PHP_OPTION_MAX}]$ ]] && with_old_openssl_flag=y
else
  php_with_ssl="--with-ssl=${openssl_install_dir}"

  with_old_openssl_flag=y
fi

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
    local _reason=""
    _reason=$(_lib_rebuild_reason "${openssl_ver}" "${openssl_install_dir}/lib/libssl.a" _openssl_installed_ver)
    if [ ! -e "${openssl_install_dir}/lib/libssl.a" ] || [ -n "${_reason}" ]; then
      if [ -n "${_reason}" ]; then
        echo "${CWARNING}OpenSSL rebuild required (${_reason}); rebuilding...${CEND}"
      fi
      pushd ${current_dir}/src > /dev/null
      tar xzf openssl-${openssl_ver}.tar.gz
      pushd openssl-${openssl_ver} > /dev/null
      make clean
      ./config -Wl,-rpath=${openssl_install_dir}/lib -fPIC --prefix=${openssl_install_dir} --openssldir=${openssl_install_dir}
      make depend
      compile_and_install
      popd > /dev/null
      # OpenSSL 3.x 默认构建共享库，检查 libcrypto.so 或 libcrypto.a
      if [ -f "${openssl_install_dir}/lib/libcrypto.a" ] || [ -f "${openssl_install_dir}/lib/libcrypto.so" ] || [ -f "${openssl_install_dir}/lib64/libcrypto.so" ]; then
        success_msg "openSSL"
        /bin/cp cacert.pem ${openssl_install_dir}/cert.pem
        cleanup_src openssl-${openssl_ver}
      else
        fail_msg "openSSL"
      fi
      popd > /dev/null
    fi
  fi
}