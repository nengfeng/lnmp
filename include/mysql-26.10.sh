#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
# Description: MySQL 26.10 Innovation installer (delegates to unified mysql.sh)
# Note: 26.10 is an Innovation release, experimental only - not an LTS branch.

. include/mysql.sh

Install_MySQL2610() {
  # MySQL 8.3+ bundles boost in the source, so no boost argument.
  Install_MySQL "${mysql2610_ver}" "generate_my_cnf_mysql8" "no"
}
