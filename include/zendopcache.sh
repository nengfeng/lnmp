#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

Install_ZendOPcache() {
  if [ -e "${php_install_dir}/bin/phpize" ]; then
    # _php_write_opcache_ini lives in php-common.sh; --mphp_addons can reach
    # this function without Install_PHP having sourced it.
    declare -F _php_write_opcache_ini >/dev/null 2>&1 || . include/php-common.sh
    pushd ${current_dir}/src > /dev/null
    PHP_detail_ver=$(${php_install_dir}/bin/php-config --version)

    # PHP 8.5+ has opcache built-in, just need configuration (no .so file needed).
    # Matched as "NOT 8.0-8.4" so future majors (9.x, 10.x) keep the built-in
    # branch without maintaining an ever-growing version list -- opcache being
    # built-in is the permanent direction since 8.5, not a per-version special.
    if [[ ! "${PHP_detail_ver}" =~ ^8\.[0-4]\. ]]; then
      # Built-in opcache for PHP 8.5+
      _php_write_opcache_ini "${php_install_dir}" 1 "" y
      echo "${CSUCCESS}PHP opcache module (built-in) configured successfully! ${CEND}"
    else
      # PHP 8.4 and earlier: check for opcache.so
      phpExtensionDir=$(${php_install_dir}/bin/php-config --extension-dir)
      if [ -f "${phpExtensionDir}/opcache.so" ] || [ -f "${php_install_dir}/lib/php/extensions/*/opcache.so" ]; then
        _php_write_opcache_ini "${php_install_dir}" 1 "opcache.so" n
        echo "${CSUCCESS}PHP opcache module installed successfully! ${CEND}"
      else
        echo "${CFAILURE}PHP opcache module not found! ${CEND}"
      fi
    fi
    popd > /dev/null
  fi
}

Uninstall_ZendOPcache() {
  local PHP_detail_ver=''
  [ -e "${php_install_dir}/bin/php-config" ] && PHP_detail_ver=$(${php_install_dir}/bin/php-config --version)
  if [[ ! "${PHP_detail_ver}" =~ ^8\.[0-4]\. ]]; then
    # PHP 8.5+: opcache is built into the binary and always loaded; it cannot be
    # removed, so "uninstall" means disabling it via INI
    cat > ${php_install_dir}/etc/php.d/02-opcache.ini << EOF
[opcache]
opcache.enable=0
opcache.enable_cli=0
EOF
    echo; echo "${CMSG}PHP opcache (built-in) disabled${CEND}"
  elif [ -e "${php_install_dir}/etc/php.d/02-opcache.ini" ]; then
    rm -f ${php_install_dir}/etc/php.d/02-opcache.ini
    echo; echo "${CMSG}PHP opcache module uninstall completed${CEND}"
  else
    echo; echo "${CWARNING}PHP opcache module does not exist! ${CEND}"
  fi
}
