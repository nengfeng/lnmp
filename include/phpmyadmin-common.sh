#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

# Configure a freshly placed phpMyAdmin tree: config.inc.php defaults, upload
# directories and permissions. Shared by install and upgrade.
# Usage: configure_phpmyadmin <phpmyadmin_dir>
configure_phpmyadmin() {
  local pma_dir=$1
  /bin/cp "${pma_dir}/config.sample.inc.php" "${pma_dir}/config.inc.php"
  mkdir "${pma_dir}/upload" "${pma_dir}/save"
  sed -i "s@UploadDir.*@UploadDir'\] = 'upload';@" "${pma_dir}/config.inc.php"
  sed -i "s@SaveDir.*@SaveDir'\] = 'save';@" "${pma_dir}/config.inc.php"
  sed -i "s@host'\].*@host'\] = '127.0.0.1';@" "${pma_dir}/config.inc.php"
  sed -i "s@blowfish_secret.*;@blowfish_secret\'\] = \'$(openssl rand -base64 32 | head -c 32)\';@" "${pma_dir}/config.inc.php"
  # Set secure permissions for phpMyAdmin
  chmod 755 "${pma_dir}" "${pma_dir}/upload" "${pma_dir}/save"
  chown "${run_user}:${run_group}" "${pma_dir}" "${pma_dir}/upload" "${pma_dir}/save"

  # Ensure proper permissions for subdirectories and files
  find "${pma_dir}" -type d -exec chmod 755 {} \; 2>/dev/null
  find "${pma_dir}" -type f -exec chmod 644 {} \; 2>/dev/null
}
