#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

. include/phpmyadmin-common.sh

Install_phpMyAdmin() {
  if [ -e "${php_install_dir}/bin/phpize" ]; then
    pushd ${current_dir}/src > /dev/null
    tar xzf phpMyAdmin-${phpmyadmin_ver}-all-languages.tar.gz
    /bin/mv phpMyAdmin-${phpmyadmin_ver}-all-languages ${wwwroot_dir}/default/phpMyAdmin
    configure_phpmyadmin "${wwwroot_dir}/default/phpMyAdmin"
    popd > /dev/null
  fi
}
