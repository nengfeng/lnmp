#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
# Description: Common functions for MySQL/MariaDB installation

# Machine architecture token for binary tarball names ($SYS_ARCH_M / aarch64)
SYS_ARCH_M=$(uname -m)

# ============================================
# Library Compatibility Functions
# ============================================

# Fix libaio.so.1 symlink for Debian 13+ / Ubuntu 24.04+ (time64 transition)
# MySQL/MariaDB expects libaio.so.1 but newer distros install libaio.so.1t64
# Usage: fix_libaio_symlink
fix_libaio_symlink() {
  local libaio_target="/usr/lib/$SYS_ARCH_M-linux-gnu/libaio.so.1"
  
  # Check if libaio.so.1 already exists
  if [ -e "${libaio_target}" ]; then
    return 0
  fi
  
  # Find the actual libaio library (libaio.so.1t64 or libaio.so.1t64.x.x)
  local libaio_src=$(find /usr/lib -name 'libaio.so.1t64*' -type f 2>/dev/null | head -1)
  
  if [ -n "${libaio_src}" ]; then
    ln -sf "${libaio_src}" "${libaio_target}"
    ldconfig
    echo "${CMSG}Created libaio.so.1 symlink -> ${libaio_src}${CEND}"
    return 0
  fi
  
  # If no libaio at all, try to install it
  echo "${CWARNING}libaio library not found, attempting to install...${CEND}"
  if command -v apt-get >/dev/null 2>&1; then
    apt-get -y install libaio1t64 2>/dev/null || apt-get -y install libaio1 2>/dev/null
    # Try again after install
    libaio_src=$(find /usr/lib -name 'libaio.so.1t64*' -type f 2>/dev/null | head -1)
    if [ -n "${libaio_src}" ]; then
      ln -sf "${libaio_src}" "${libaio_target}"
      ldconfig
      echo "${CMSG}Created libaio.so.1 symlink -> ${libaio_src}${CEND}"
    fi
  fi
}

# ============================================
# Database Ready Check Functions
# ============================================

# Wait for MySQL/MariaDB to be ready to accept connections
# Usage: wait_for_db_ready install_dir [timeout_seconds] [socket_path]
# Returns: 0 on success, 1 on timeout
wait_for_db_ready() {
  local install_dir=$1
  local timeout=${2:-600}
  local socket=${3:-/tmp/mysql.sock}
  local mysql_cmd="${install_dir}/bin/mysql"
  
  # Detect mariadb command for MariaDB 11.x+
  [ -x "${install_dir}/bin/mariadb" ] && mysql_cmd="${install_dir}/bin/mariadb"
  
  local start_time=$(date +%s)
  local elapsed=0
  
  echo "${CMSG}Waiting for database to be ready...${CEND}"
  
  while [ ${elapsed} -lt ${timeout} ]; do
    # Check if socket exists (primary indicator of readiness)
    if [ -S "${socket}" ]; then
      socket_ready=1
      
      # Try to connect - try both with and without password
      # Fresh install: no password
      if ${mysql_cmd} -uroot -e "SELECT 1" >/dev/null 2>&1; then
        echo "${CSUCCESS}Database is ready!${CEND}"
        return 0
      fi
      
      # Reinstall or password already set: use password from config
      if [ -n "${dbrootpwd}" ]; then
        if MYSQL_PWD="${dbrootpwd}" ${mysql_cmd} -uroot -e "SELECT 1" >/dev/null 2>&1; then
          echo "${CSUCCESS}Database is ready!${CEND}"
          return 0
        fi
      fi
      
      # Socket exists but auth failed - check if process is running
      # This handles reinstall scenarios with different password
      if pgrep -x "mariadbd" >/dev/null 2>&1 || pgrep -x "mysqld" >/dev/null 2>&1; then
        # Process running and socket exists - DB is ready
        # Auth failure is expected for reinstall with different password
        echo "${CSUCCESS}Database is ready (socket exists, process running)!${CEND}"
        return 0
      fi
    fi
    
    sleep 2
    elapsed=$(($(date +%s) - start_time))
    
    # Progress indicator every 30 seconds
    if [ $((elapsed % 30)) -eq 0 ] && [ ${elapsed} -gt 0 ]; then
      echo "${CMSG}Still waiting... (${elapsed}s elapsed, timeout at ${timeout}s)${CEND}"
    fi
  done
  
  echo "${CFAILURE}Database failed to become ready within ${timeout} seconds${CEND}"
  return 1
}

# ============================================
# Common MySQL Installation Functions
# ============================================

# Install MySQL from binary package
# Usage: install_mysql_binary mysql_ver install_dir
install_mysql_binary() {
  local mysql_ver=$1
  local install_dir=$2
  local tarball="mysql-${mysql_ver}-linux-${mysql_binary_glibc_tag}-$SYS_ARCH_M.tar.xz"

  echo "${CMSG}[install_mysql_binary] Starting MySQL ${mysql_ver} installation...${CEND}"
  echo "${CMSG}[install_mysql_binary] Current dir: $(pwd)${CEND}"
  echo "${CMSG}[install_mysql_binary] Install dir: ${install_dir}${CEND}"

  # Download if not present
  if [ ! -f "$tarball" ]; then
    echo "${CWARNING}MySQL tarball not found, downloading...${CEND}"
    local mysql_major="${mysql_ver%%.*}"
    local mysql_minor="${mysql_ver#*.}"
    local mysql_dir="MySQL-${mysql_major}.${mysql_minor%%.*}"
    local url="https://cdn.mysql.com/Downloads/${mysql_dir}/${tarball}"
    echo "${CMSG}Downloading: ${url}${CEND}"
    if ! wget --timeout=60 --tries=3 -O "$tarball" "$url" 2>/dev/null; then
      # 镜像站在镜像 cdn.mysql.com 的目录树，路径是 Downloads（大写 D）。
      # 小写的 downloads 在任何镜像上都不存在，这条兜底等于没有。
      url="${MIRROR_BASE_URL:-https://mirrors.tuna.tsinghua.edu.cn}/mysql/Downloads/${mysql_dir}/${tarball}"
      echo "${CMSG}Trying mirror: ${url}${CEND}"
      wget --timeout=60 --tries=3 -O "$tarball" "$url" || {
        echo "${CERROR}Failed to download MySQL ${mysql_ver}.${CEND}"
        return 1
      }
    fi
    echo "${CSUCCESS}Downloaded: ${tarball}${CEND}"
  else
    echo "${CMSG}[install_mysql_binary] Tarball already exists: ${tarball}${CEND}"
  fi

  echo "${CMSG}Extracting ${tarball}...${CEND}"
  tar xJf "$tarball" || {
    echo "${CERROR}Failed to extract ${tarball}${CEND}"
    return 1
  }

  local src_dir="mysql-${mysql_ver}-linux-${mysql_binary_glibc_tag}-$SYS_ARCH_M"
  if [ ! -d "$src_dir" ]; then
    echo "${CERROR}Expected directory ${src_dir} not found after extraction${CEND}"
    echo "${CERROR}Contents of current dir: $(ls -la)${CEND}"
    return 1
  fi

  echo "${CMSG}Installing MySQL ${mysql_ver} to ${install_dir}...${CEND}"
  mkdir -p "$install_dir"
  cp -a ${src_dir}/* ${install_dir}/ || {
    echo "${CERROR}Failed to copy files to ${install_dir}${CEND}"
    return 1
  }
  rm -rf "$src_dir"

  if [ -f "${install_dir}/bin/mysqld_safe" ]; then
    sed -i "s@/usr/local/mysql@${install_dir}@g" ${install_dir}/bin/mysqld_safe
  fi

  if [ ! -x "${install_dir}/bin/mysqld" ]; then
    echo "${CERROR}mysqld binary not found or not executable at ${install_dir}/bin/mysqld${CEND}"
    return 1
  fi

  echo "${CSUCCESS}MySQL ${mysql_ver} installed successfully to ${install_dir}${CEND}"
}

# Install MySQL from source
# Usage: install_mysql_source mysql_ver install_dir data_dir boost_ver thread_count
#   boost_ver: empty = MySQL bundles boost in the source (8.3+); non-empty =
#              extract/point at this external boost (MySQL 8.0).
install_mysql_source() {
  local mysql_ver=$1
  local install_dir=$2
  local data_dir=$3
  local boost_ver=$4
  local threads=$5

  local boostVersion2=""
  if [ -n "${boost_ver}" ]; then
    boostVersion2=$(echo ${boost_ver} | awk -F. '{print $1"_"$2"_"$3}')
    tar xzf boost_${boostVersion2}.tar.gz || echo "${CWARNING}Failed to extract boost_${boostVersion2}.tar.gz, relying on cmake -DDOWNLOAD_BOOST=1${CEND}"
  fi
  tar xzf mysql-${mysql_ver}.tar.gz || { echo "${CERROR}Failed to extract mysql-${mysql_ver}.tar.gz${CEND}"; return 1; }
  pushd mysql-${mysql_ver} > /dev/null || return 1
  [ -e "/usr/bin/cmake3" ] && local CMAKE=cmake3 || local CMAKE=cmake
  local rc=0
  local boost_flag=""
  [ -n "${boost_ver}" ] && boost_flag="-DDOWNLOAD_BOOST=1 -DWITH_BOOST=../boost_${boostVersion2}"
  $CMAKE . -DCMAKE_INSTALL_PREFIX=${install_dir} \
    -DMYSQL_DATADIR=${data_dir} \
    ${boost_flag} \
    -DFORCE_INSOURCE_BUILD=1 \
    -DSYSCONFDIR=/etc \
    -DWITH_INNOBASE_STORAGE_ENGINE=1 \
    -DWITH_FEDERATED_STORAGE_ENGINE=1 \
    -DWITH_BLACKHOLE_STORAGE_ENGINE=1 \
    -DWITH_MYISAM_STORAGE_ENGINE=1 \
    -DENABLED_LOCAL_INFILE=1 \
    -DCMAKE_C_COMPILER=/usr/bin/gcc \
    -DCMAKE_CXX_COMPILER=/usr/bin/g++ \
    -DDEFAULT_CHARSET=utf8mb4 || rc=$?
  if [ ${rc} -eq 0 ]; then
    make -j ${threads} || rc=$?
  fi
  if [ ${rc} -eq 0 ]; then
    make install || rc=$?
  fi
  [ ${rc} -ne 0 ] && echo "${CERROR}MySQL ${mysql_ver} build failed (exit ${rc})${CEND}"
  popd > /dev/null
  return ${rc}
}

# Cleanup MySQL installation files
# Usage: cleanup_mysql_files mysql_ver install_method [boost_ver]
cleanup_mysql_files() {
  local mysql_ver=$1
  local method=$2
  # empty unless a boost version was actually extracted by install_mysql_source
  local boost_ver=${3-}

  if [[ "${method}" == "1" ]]; then
    rm -rf mysql-${mysql_ver}-*-$SYS_ARCH_M
  elif [[ "${method}" == "2" ]]; then
    rm -rf "mysql-${mysql_ver}"
    # quoted both ways: an empty boost_ver must not degrade to `rm -rf boost_`,
    # which would match nothing today but is one typo away from a real target.
    [ -n "${boost_ver}" ] && rm -rf "boost_$(echo "${boost_ver}" | awk -F. '{print $1"_"$2"_"$3}')"
  fi
}

# Initialize the MySQL data directory
# Usage: init_mysql_data
#
# Takes no arguments: the paths come from options.conf, exactly like
# cleanup_mysql_files above. Defined as a function rather than a command string
# passed in as init_cmd because the caller previously handed install_db_common a
# pre-built string that was run through `eval` - a needless eval for what is a
# fixed binary plus fixed flags, and the odd one out in a signature whose other
# two callbacks (cleanup_func, root_setup_func) are already plain function names.
init_mysql_data() {
  "${mysql_install_dir}/bin/mysqld" --initialize-insecure --user=mysql \
    --basedir="${mysql_install_dir}" --datadir="${mysql_data_dir}"
}

# Initialize the MariaDB data directory
# Usage: init_mariadb_data
#
# Same rationale as init_mysql_data: a function name, not an eval'd string.
init_mariadb_data() {
  "${mariadb_install_dir}/scripts/mysql_install_db" --user=mysql \
    --basedir="${mariadb_install_dir}" --datadir="${mariadb_data_dir}"
}

# Setup MySQL root user
# Usage: setup_mysql_root install_dir root_password [reset_master] [use_password]
#   use_password: 'y' = authenticate with password (for post-restore upgrade);
#                 empty = connect without password (fresh install after --initialize-insecure)
setup_mysql_root() {
  local install_dir=$1
  local root_pwd=$(echo "$2" | sed 's/\\/\\\\/g; s/'\''/\\'\''/g; s/\$/\\$/g; s/`/\\`/g; s/"/\\"/g')
  local reset_master=${3:-no}
  local use_password=${4:-}

  # Wait for database to be ready
  wait_for_db_ready ${install_dir} || return 1

  # MySQL 8.0 uses --initialize-insecure which creates root@localhost with empty password
  # When use_password=y (post-upgrade-restore), root already has a password set.
  # Pass credentials through MYSQL_PWD so the password never appears in argv.
  local -a mysql_auth
  if [ "${use_password}" == "y" ]; then
    mysql_auth=(env MYSQL_PWD="${root_pwd}" "${install_dir}/bin/mysql" -uroot -hlocalhost)
  else
    mysql_auth=("${install_dir}/bin/mysql" -uroot -hlocalhost)
  fi

  # 1. Create root@'127.0.0.1'
  if ! "${mysql_auth[@]}" <<SQL
CREATE USER IF NOT EXISTS root@'127.0.0.1' IDENTIFIED BY "${root_pwd}";
SQL
  then
    echo "${CFAILURE}Failed to create root@'127.0.0.1' user${CEND}"
    return 1
  fi

  # 2. Grant privileges to root@'127.0.0.1'
  "${mysql_auth[@]}" -e "GRANT ALL PRIVILEGES ON *.* TO root@'127.0.0.1' WITH GRANT OPTION;" || {
    echo "${CFAILURE}Failed to grant privileges to root@'127.0.0.1'${CEND}"
    return 1
  }

  # 3. Set password for root@'localhost'
  if ! "${mysql_auth[@]}" <<SQL
ALTER USER root@'localhost' IDENTIFIED BY "${root_pwd}";
SQL
  then
    echo "${CFAILURE}Failed to set root@localhost password${CEND}"
    return 1
  fi

  # 4. Grant privileges to root@'localhost'
  MYSQL_PWD="${root_pwd}" ${install_dir}/bin/mysql -uroot -e "GRANT ALL PRIVILEGES ON *.* TO root@'localhost' WITH GRANT OPTION;" || {
    echo "${CFAILURE}Failed to grant privileges to root@'localhost'${CEND}"
    return 1
  }
  
  if [[ "${reset_master}" == "yes" ]]; then
    MYSQL_PWD="${root_pwd}" ${install_dir}/bin/mysql -uroot -e "RESET MASTER;" || {
      echo "${CFAILURE}Failed to reset master${CEND}"
      return 1
    }
  fi
  
  echo "${CSUCCESS}MySQL root user setup completed${CEND}"
  return 0
}

# ============================================
# Common MariaDB Installation Functions
# ============================================

# Install MariaDB from binary package
# Usage: install_mariadb_binary mariadb_ver install_dir
install_mariadb_binary() {
  local mariadb_ver=$1
  local install_dir=$2
  local tarball="mariadb-${mariadb_ver}-linux-systemd-$SYS_ARCH_M.tar.gz"

  # Download if not present
  if [ ! -f "$tarball" ]; then
    echo "${CWARNING}MariaDB tarball not found, downloading...${CEND}"
    # 境内先镜像（更快），境外先官方（镜像在境外更慢，而且不一定同步）。
    local mirror_url="${MIRROR_BASE_URL:-https://mirrors.tuna.tsinghua.edu.cn}/mariadb/mariadb-${mariadb_ver}/bintar-linux-systemd-$SYS_ARCH_M/${tarball}"
    local official_url="https://dlm.mariadb.org/MariaDB/mariadb-${mariadb_ver}/bintar-linux-systemd-$SYS_ARCH_M/${tarball}"
    local first_url="$official_url" second_url="$mirror_url"
    if [ "${USE_CHINA_MIRROR:-n}" = "y" ]; then
      first_url="$mirror_url"
      second_url="$official_url"
    fi
    echo "${CMSG}Downloading: ${first_url}${CEND}"
    if ! wget --timeout=60 --tries=3 -O "$tarball" "$first_url" 2>/dev/null; then
      echo "${CMSG}Trying ${second_url}${CEND}"
      wget --timeout=60 --tries=3 -O "$tarball" "$second_url" || {
        echo "${CERROR}Failed to download MariaDB ${mariadb_ver}.${CEND}"
        echo "${CERROR}Please download manually from https://mariadb.org/download/${CEND}"
        return 1
      }
    fi
    echo "${CSUCCESS}Downloaded: ${tarball}${CEND}"
  fi

  echo "${CMSG}Extracting ${tarball}...${CEND}"
  tar zxf "$tarball" || {
    echo "${CERROR}Failed to extract ${tarball}${CEND}"
    return 1
  }

  local src_dir="mariadb-${mariadb_ver}-linux-systemd-$SYS_ARCH_M"
  if [ ! -d "$src_dir" ]; then
    echo "${CERROR}Expected directory ${src_dir} not found after extraction${CEND}"
    return 1
  fi

  echo "${CMSG}Installing MariaDB ${mariadb_ver} to ${install_dir}...${CEND}"
  mkdir -p "$install_dir"
  cp -a ${src_dir}/* ${install_dir}/ || {
    echo "${CERROR}Failed to copy files to ${install_dir}${CEND}"
    return 1
  }
  rm -rf "$src_dir"
  echo "${CSUCCESS}MariaDB ${mariadb_ver} installed successfully to ${install_dir}${CEND}"
  
  # Inject tcmalloc for better memory performance
  # Use mariadbd-safe for MariaDB 11.x+, mysqld_safe for older versions
  local safe_script="${install_dir}/bin/mariadbd-safe"
  [ ! -f "${safe_script}" ] && safe_script="${install_dir}/bin/mysqld_safe"
  if [ -f "${safe_script}" ]; then
    # Preload the allocator .so into the *_safe wrapper only where that wrapper is
    # actually executed: with systemd the unit calls the daemon directly and the
    # binary already links the allocator (see allocator_ldflag), so there is
    # nothing to preload. Skipped as well when allocator_option=1 ("none") left
    # allocator_so empty.
    if [ -n "${allocator_so}" ] && ! has_systemd; then
      sed -i 's@executing mysqld_safe@executing mysqld_safe\nexport LD_PRELOAD=/usr/local/lib/'"${allocator_so}"'@' ${safe_script}
    fi
    sed -i "s@/usr/local/mysql@${install_dir}@g" ${safe_script}
  fi
}

# Install MariaDB from source
# Usage: install_mariadb_source mariadb_ver install_dir data_dir boost_ver thread_count
#   boost_ver ($4) is intentionally ignored: MariaDB's boost dependency is
#   optional (only the OQGraph engine uses it), so no tarball is extracted or
#   pointed at here; cmake simply skips OQGraph when boost is absent.
install_mariadb_source() {
  local mariadb_ver=$1
  local install_dir=$2
  local data_dir=$3
  local threads=$5

  tar xzf mariadb-${mariadb_ver}.tar.gz || { echo "${CERROR}Failed to extract mariadb-${mariadb_ver}.tar.gz${CEND}"; return 1; }
  pushd mariadb-${mariadb_ver} > /dev/null || return 1
  local rc=0
  cmake . -DCMAKE_INSTALL_PREFIX=${install_dir} \
    -DMYSQL_DATADIR=${data_dir} \
    -DSYSCONFDIR=/etc \
    -DWITH_INNOBASE_STORAGE_ENGINE=1 \
    -DWITH_PARTITION_STORAGE_ENGINE=1 \
    -DWITH_FEDERATED_STORAGE_ENGINE=1 \
    -DWITH_BLACKHOLE_STORAGE_ENGINE=1 \
    -DWITH_MYISAM_STORAGE_ENGINE=1 \
    -DWITH_EMBEDDED_SERVER=1 \
    -DENABLE_DTRACE=0 \
    -DENABLED_LOCAL_INFILE=1 \
    -DDEFAULT_CHARSET=utf8mb4 \
    -DDEFAULT_COLLATION=utf8mb4_general_ci \
    -DEXTRA_CHARSETS=all \
    -DCMAKE_EXE_LINKER_FLAGS="${allocator_ldflag--ljemalloc}" || rc=$?
  if [ ${rc} -eq 0 ]; then
    make -j ${threads} || rc=$?
  fi
  if [ ${rc} -eq 0 ]; then
    make install || rc=$?
  fi
  [ ${rc} -ne 0 ] && echo "${CERROR}MariaDB ${mariadb_ver} build failed (exit ${rc})${CEND}"
  popd > /dev/null
  return ${rc}
}

# Cleanup MariaDB installation files
# Usage: cleanup_mariadb_files mariadb_ver install_method [boost_ver]
cleanup_mariadb_files() {
  local mariadb_ver=$1
  local method=$2
  # boost ($3) is intentionally ignored: MariaDB never extracts boost, so
  # there is no boost directory to clean up.

  if [[ "${method}" == "1" ]]; then
    rm -rf mariadb-${mariadb_ver}-linux-systemd-$SYS_ARCH_M
  elif [[ "${method}" == "2" ]]; then
    rm -rf mariadb-${mariadb_ver}
  fi
}

# Setup MariaDB root user
# Usage: setup_mariadb_root install_dir root_password [cmd_name] [use_password]
# cmd_name: 'mariadb' (default) or 'mysql' for older versions
# use_password: 'y' = authenticate with password (post-restore upgrade); empty = unix_socket/no-password (fresh install)
setup_mariadb_root() {
  local install_dir=$1
  local root_pwd=$(echo "$2" | sed 's/\\/\\\\/g; s/'\''/\\'\''/g; s/\$/\\$/g; s/`/\\`/g; s/"/\\"/g')
  local cmd=${3:-mariadb}
  local use_password=${4:-}

  # Wait for database to be ready
  wait_for_db_ready ${install_dir} || return 1

  # Use ALTER USER syntax (compatible with MariaDB 10.11+ and 11.x)
  # Note: MariaDB 10.4+ uses unix_socket auth by default, so root can connect without password (fresh install)
  # During upgrade after data restore, root already has a password — must authenticate
  # Pass credentials through MYSQL_PWD so the password never appears in argv.
  local -a pw_auth
  if [ "${use_password}" == "y" ]; then
    pw_auth=(env MYSQL_PWD="${root_pwd}" "${install_dir}/bin/${cmd}" -uroot)
  else
    pw_auth=("${install_dir}/bin/${cmd}" -uroot)
  fi

  # 1. Set password for root@'localhost' (this user already exists after mysql_install_db)
  local password_set=0

  # Try ALTER USER first
  if "${pw_auth[@]}" <<SQL 2>/dev/null
ALTER USER root@'localhost' IDENTIFIED BY "${root_pwd}";
SQL
  then
    password_set=1
    echo "${CMSG}root@localhost password set via ALTER USER${CEND}"
  else
    # Fallback to SET PASSWORD
    if "${pw_auth[@]}" <<SQL 2>/dev/null
SET PASSWORD FOR root@'localhost' = PASSWORD("${root_pwd}");
SQL
    then
      password_set=1
      echo "${CMSG}root@localhost password set via SET PASSWORD${CEND}"
    fi
  fi
  
  if [ ${password_set} -eq 0 ]; then
    echo "${CFAILURE}Failed to set root@localhost password!${CEND}"
    echo "${CWARNING}This may indicate database initialization issues.${CEND}"
    return 1
  fi
  
  # 2. Create root@'127.0.0.1' with same password (using password now)
  if ! MYSQL_PWD="${root_pwd}" ${install_dir}/bin/${cmd} -uroot <<SQL
CREATE USER IF NOT EXISTS root@'127.0.0.1' IDENTIFIED BY "${root_pwd}";
SQL
  then
    echo "${CFAILURE}Failed to create root@'127.0.0.1' user${CEND}"
    return 1
  fi
  MYSQL_PWD="${root_pwd}" ${install_dir}/bin/${cmd} -uroot -e "GRANT ALL PRIVILEGES ON *.* TO root@'127.0.0.1' WITH GRANT OPTION;" || {
    echo "${CFAILURE}Failed to grant privileges to root@'127.0.0.1'${CEND}"
    return 1
  }
  
  # 3. Cleanup
  # mysql.user became a READ-ONLY VIEW over mysql.global_priv in MariaDB 10.4,
  # so 'DELETE FROM mysql.user ...' fails with 'not updatable' on every
  # supported release and the anonymous-account cleanup never worked. Query
  # the view (SELECT works on both real table and view) and drop users with
  # DROP USER, which is legal either way. mariadb-install-db 10.4+ normally
  # creates no anonymous accounts, so this is usually a no-op.
  local anon_hosts
  # Select Host only - each output line is then just the host, avoiding
  # IFS parsing of a possibly-empty first field (mysql -B uses tabs, and a
  # leading tab is stripped as IFS whitespace, which breaks field reads)
  anon_hosts=$(MYSQL_PWD="${root_pwd}" ${install_dir}/bin/${cmd} -uroot -N -B -e "SELECT Host FROM mysql.user WHERE User='';" 2>/dev/null)
  if [ -n "${anon_hosts}" ]; then
    local au_host
    while read -r au_host; do
      [ -z "${au_host}" ] && continue
      MYSQL_PWD="${root_pwd}" ${install_dir}/bin/${cmd} -uroot -e "DROP USER ''@'${au_host}';" 2>/dev/null || \
        echo "${CWARNING}Failed to drop anonymous user @${au_host}${CEND}"
    done <<< "${anon_hosts}"
  fi
  # mysql.db is a real table on all supported versions; anonymous grants
  # would linger there
  MYSQL_PWD="${root_pwd}" ${install_dir}/bin/${cmd} -uroot -e "DELETE FROM mysql.db WHERE User='';" || {
    echo "${CFAILURE}Failed to clean mysql.db${CEND}"
    return 1
  }
  MYSQL_PWD="${root_pwd}" ${install_dir}/bin/${cmd} -uroot -e "DELETE FROM mysql.proxies_priv WHERE Host!='localhost';" || {
    echo "${CFAILURE}Failed to clean mysql.proxies_priv${CEND}"
    return 1
  }
  MYSQL_PWD="${root_pwd}" ${install_dir}/bin/${cmd} -uroot -e "DROP DATABASE IF EXISTS test;"
  MYSQL_PWD="${root_pwd}" ${install_dir}/bin/${cmd} -uroot -e "RESET MASTER;"
  
  echo "${CSUCCESS}MariaDB root user setup completed${CEND}"
  return 0
}

# ============================================
# MySQL/MariaDB Configuration Functions
# ============================================

# Configure my.cnf based on server scenario (VPS vs Dedicated)
# Usage: config_my_cnf_scenario my.cnf_path scenario memory_mb
# scenario: "vps" or "dedicated"
config_my_cnf_scenario() {
  local cnf_file=$1
  local scenario=$2
  local mem=$3
  
  # Calculate parameters based on scenario
  if [[ "${scenario}" == "dedicated" ]]; then
    # Dedicated server settings
    # Per-connection buffers (can be larger)
    sed -i 's@^sort_buffer_size.*@sort_buffer_size = 2M@' ${cnf_file}
    sed -i 's@^join_buffer_size.*@join_buffer_size = 2M@' ${cnf_file}
    sed -i 's@^read_buffer_size.*@read_buffer_size = 1M@' ${cnf_file}
    sed -i 's@^read_rnd_buffer_size.*@read_rnd_buffer_size = 1M@' ${cnf_file}
    
    # Connection settings
    local max_conn=$((${mem} / 4))
    [ ${max_conn} -gt 500 ] && max_conn=500
    [ ${max_conn} -lt 50 ] && max_conn=50
    sed -i "s@^max_connections.*@max_connections = ${max_conn}@" ${cnf_file}
    sed -i 's@^max_connect_errors.*@max_connect_errors = 1000@' ${cnf_file}
    sed -i 's@^back_log.*@back_log = 300@' ${cnf_file}
    
    # Thread cache
    local thread_cache=$((max_conn / 8))
    [ ${thread_cache} -lt 16 ] && thread_cache=16
    [ ${thread_cache} -gt 64 ] && thread_cache=64
    sed -i "s@^thread_cache_size.*@thread_cache_size = ${thread_cache}@" ${cnf_file}
    
    # InnoDB settings
    local innodb_buf=$((${mem} * 70 / 100))  # 70% of memory
    sed -i "s@^innodb_buffer_pool_size.*@innodb_buffer_pool_size = ${innodb_buf}M@" ${cnf_file}
    
    # InnoDB buffer pool instances (1 per GB, max 8)
    local instances=$((${innodb_buf} / 1024))
    [ ${instances} -lt 1 ] && instances=1
    [ ${instances} -gt 8 ] && instances=8
    sed -i "s@^#innodb_buffer_pool_instances.*@innodb_buffer_pool_instances = ${instances}@" ${cnf_file}
    # Add if not exists
    grep -q "^innodb_buffer_pool_instances" ${cnf_file} || \
      sed -i "/innodb_buffer_pool_size/a innodb_buffer_pool_instances = ${instances}" ${cnf_file}
    
    # Log file size (1/8 of buffer pool, max 256M)
    local log_size=$((${innodb_buf} / 8))
    [ ${log_size} -lt 32 ] && log_size=32
    [ ${log_size} -gt 256 ] && log_size=256
    # MySQL 8.4+/9.7 replaced innodb_log_file_size with innodb_redo_log_capacity;
    # detect by presence of the new param (even commented) in the template.
    if grep -q 'innodb_redo_log_capacity' "${cnf_file}"; then
      sed -i "s@^#*innodb_redo_log_capacity.*@innodb_redo_log_capacity = ${log_size}M@" "${cnf_file}"
    else
      sed -i "s@^innodb_log_file_size.*@innodb_log_file_size = ${log_size}M@" "${cnf_file}"
    fi
    sed -i 's@^innodb_log_buffer_size.*@innodb_log_buffer_size = 8M@' ${cnf_file}
    
    # Add innodb_flush_method if not exists
    grep -q "^innodb_flush_method" ${cnf_file} || \
      sed -i "/innodb_log_buffer_size/a innodb_flush_method = O_DIRECT" ${cnf_file}
    
    # IO capacity for SSD/better storage
    sed -i 's@^#innodb_io_capacity.*@innodb_io_capacity = 1000@' ${cnf_file}
    grep -q "^innodb_io_capacity" ${cnf_file} || \
      sed -i "/innodb_flush_method/a innodb_io_capacity = 1000" ${cnf_file}
    grep -q "^innodb_io_capacity_max" ${cnf_file} || \
      sed -i "/innodb_io_capacity/a innodb_io_capacity_max = 2000" ${cnf_file}
    
    # Data safety for dedicated servers
    sed -i 's@^innodb_flush_log_at_trx_commit.*@innodb_flush_log_at_trx_commit = 1@' ${cnf_file}
    
    # Table and file settings
    sed -i 's@^table_open_cache.*@table_open_cache = 2000@' ${cnf_file}
    sed -i 's@^innodb_open_files.*@innodb_open_files = 2000@' ${cnf_file}
    
    # Temp tables
    sed -i 's@^tmp_table_size.*@tmp_table_size = 64M@' ${cnf_file}
    sed -i 's@^max_heap_table_size.*@max_heap_table_size = 64M@' ${cnf_file}
    
    # MyISAM
    local key_buf=$((${mem} / 10))
    [ ${key_buf} -gt 256 ] && key_buf=256
    [ ${key_buf} -lt 8 ] && key_buf=8
    sed -i "s@^key_buffer_size.*@key_buffer_size = ${key_buf}M@" ${cnf_file}
    sed -i 's@^myisam_sort_buffer_size.*@myisam_sort_buffer_size = 64M@' ${cnf_file}
    
    # Timeout
    sed -i 's@^interactive_timeout.*@interactive_timeout = 3600@' ${cnf_file}
    sed -i 's@^wait_timeout.*@wait_timeout = 3600@' ${cnf_file}
    
    # Query cache for MySQL 5.7/MariaDB (disable for high concurrency)
    sed -i 's@^query_cache_type.*@query_cache_type = 0@' ${cnf_file} 2>/dev/null
    sed -i 's@^query_cache_size.*@query_cache_size = 0@' ${cnf_file} 2>/dev/null
    
  else
    # VPS settings (resource-limited)
    # Per-connection buffers (smaller to save memory)
    sed -i 's@^sort_buffer_size.*@sort_buffer_size = 512K@' ${cnf_file}
    sed -i 's@^join_buffer_size.*@join_buffer_size = 512K@' ${cnf_file}
    sed -i 's@^read_buffer_size.*@read_buffer_size = 128K@' ${cnf_file}
    sed -i 's@^read_rnd_buffer_size.*@read_rnd_buffer_size = 256K@' ${cnf_file}
    
    # Connection settings
    local max_conn=$((${mem} / 8))
    [ ${max_conn} -gt 100 ] && max_conn=100
    [ ${max_conn} -lt 20 ] && max_conn=20
    sed -i "s@^max_connections.*@max_connections = ${max_conn}@" ${cnf_file}
    sed -i 's@^max_connect_errors.*@max_connect_errors = 100@' ${cnf_file}
    sed -i 's@^back_log.*@back_log = 150@' ${cnf_file}
    
    # Thread cache
    local thread_cache=$((max_conn / 4))
    [ ${thread_cache} -lt 4 ] && thread_cache=4
    [ ${thread_cache} -gt 16 ] && thread_cache=16
    sed -i "s@^thread_cache_size.*@thread_cache_size = ${thread_cache}@" ${cnf_file}
    
    # InnoDB settings
    local innodb_buf=$((${mem} / 2))  # 50% of memory
    sed -i "s@^innodb_buffer_pool_size.*@innodb_buffer_pool_size = ${innodb_buf}M@" ${cnf_file}
    
    # Single instance for VPS
    sed -i 's@^#innodb_buffer_pool_instances.*@innodb_buffer_pool_instances = 1@' ${cnf_file} 2>/dev/null
    
    # Log file size
    # MySQL 8.4+/9.7 replaced innodb_log_file_size with innodb_redo_log_capacity.
    if grep -q 'innodb_redo_log_capacity' "${cnf_file}"; then
      sed -i 's@^#*innodb_redo_log_capacity.*@innodb_redo_log_capacity = 32M@' "${cnf_file}"
    else
      sed -i 's@^innodb_log_file_size.*@innodb_log_file_size = 32M@' "${cnf_file}"
    fi
    sed -i 's@^innodb_log_buffer_size.*@innodb_log_buffer_size = 2M@' ${cnf_file}
    
    # Add innodb_flush_method if not exists
    grep -q "^innodb_flush_method" ${cnf_file} || \
      sed -i "/innodb_log_buffer_size/a innodb_flush_method = O_DIRECT" ${cnf_file}
    
    # IO capacity for VPS (usually slower storage)
    sed -i 's@^#innodb_io_capacity.*@innodb_io_capacity = 200@' ${cnf_file}
    grep -q "^innodb_io_capacity" ${cnf_file} || \
      sed -i "/innodb_flush_method/a innodb_io_capacity = 200" ${cnf_file}
    grep -q "^innodb_io_capacity_max" ${cnf_file} || \
      sed -i "/innodb_io_capacity/a innodb_io_capacity_max = 400" ${cnf_file}
    
    # Performance over safety for VPS
    # WARNING: innodb_flush_log_at_trx_commit = 2 may lose up to 1 second of data on crash
    # For production environments requiring full ACID compliance, change to 1
    echo "${CWARNING}[Security Notice] VPS mode: innodb_flush_log_at_trx_commit=2 may lose up to 1 second of data on crash.${CEND}"
    echo "${CMSG}For production environments requiring full ACID compliance, set server_scenario=dedicated or manually change to 1.${CEND}"
    sed -i 's@^innodb_flush_log_at_trx_commit.*@innodb_flush_log_at_trx_commit = 2@' ${cnf_file}
    
    # Table and file settings
    sed -i 's@^table_open_cache.*@table_open_cache = 400@' ${cnf_file}
    sed -i 's@^innodb_open_files.*@innodb_open_files = 500@' ${cnf_file}
    
    # Temp tables
    sed -i 's@^tmp_table_size.*@tmp_table_size = 16M@' ${cnf_file}
    sed -i 's@^max_heap_table_size.*@max_heap_table_size = 16M@' ${cnf_file}
    
    # MyISAM
    local key_buf=$((${mem} / 20))
    [ ${key_buf} -gt 16 ] && key_buf=16
    [ ${key_buf} -lt 4 ] && key_buf=4
    sed -i "s@^key_buffer_size.*@key_buffer_size = ${key_buf}M@" ${cnf_file}
    sed -i 's@^myisam_sort_buffer_size.*@myisam_sort_buffer_size = 8M@' ${cnf_file}
    
    # Timeout (shorter for VPS to release resources)
    sed -i 's@^interactive_timeout.*@interactive_timeout = 1800@' ${cnf_file}
    sed -i 's@^wait_timeout.*@wait_timeout = 1800@' ${cnf_file}
    
    # Query cache for MySQL 5.7/MariaDB (enable for low concurrency VPS)
    sed -i 's@^query_cache_type.*@query_cache_type = 1@' ${cnf_file} 2>/dev/null
    sed -i 's@^query_cache_size.*@query_cache_size = 8M@' ${cnf_file} 2>/dev/null
  fi
}

# Configure my.cnf based on memory size (additional fine-tuning)
# Usage: config_my_cnf_memory my.cnf_path memory_mb
config_my_cnf_memory() {
  local cnf_file=$1
  local mem=$2
  
  # Additional memory-based adjustments
  if [ ${mem} -le 1024 ]; then
    # Very low memory (<=1GB): further reduce buffers
    sed -i 's@^innodb_buffer_pool_size.*@innodb_buffer_pool_size = 128M@' ${cnf_file}
    sed -i 's@^max_connections.*@max_connections = 20@' ${cnf_file}
  elif [ ${mem} -le 2048 ]; then
    # Low memory (1-2GB)
    sed -i 's@^innodb_buffer_pool_size.*@innodb_buffer_pool_size = 512M@' ${cnf_file}
    sed -i 's@^max_connections.*@max_connections = 50@' ${cnf_file}
  fi
}

# Generate my.cnf for MySQL/MariaDB.
# The common body lives once; engine-specific lines are selected by a case.
# LNMP_MY_CNF_TARGET overrides the output path for offline tests.
generate_my_cnf() {
  local engine=$1 install_dir=$2 data_dir=$3
  local client_mysql_section="" auth_plugin_line="" collation_line=""
  local query_cache_lines="" binlog_format_line="" binlog_expire_lines=""
  local explicit_timestamp_line="" default_storage_comment=""
  local innodb_thread_line="" innodb_log_lines=""

  case "${engine}" in
    mysql8)
      client_mysql_section='[mysql]
prompt="MySQL [\d]> "
no-auto-rehash'
      collation_line='collation-server = utf8mb4_0900_ai_ci'
      binlog_expire_lines='binlog_expire_logs_seconds = 604800'
      explicit_timestamp_line='explicit_defaults_for_timestamp'
      default_storage_comment=$'#default-storage-engine = MyISAM\n'
      innodb_thread_line=$'innodb_thread_concurrency = 0\n'
      innodb_log_lines='innodb_redo_log_capacity = 2G'
      ;;
    mysql80)
      client_mysql_section='[mysql]
prompt="MySQL [\d]> "
no-auto-rehash'
      auth_plugin_line='default_authentication_plugin = mysql_native_password'
      collation_line='collation-server = utf8mb4_0900_ai_ci'
      binlog_format_line=$'binlog_format = mixed\n'
      binlog_expire_lines='binlog_expire_logs_seconds = 604800'
      explicit_timestamp_line='explicit_defaults_for_timestamp'
      default_storage_comment=$'#default-storage-engine = MyISAM\n'
      innodb_thread_line=$'innodb_thread_concurrency = 0\n'
      innodb_log_lines='innodb_log_file_size = 32M
innodb_log_files_in_group = 3'
      ;;
    mariadb)
      query_cache_lines='query_cache_type = 1
query_cache_size = 8M
query_cache_limit = 2M'
      binlog_format_line=$'binlog_format = mixed\n'
      binlog_expire_lines='expire_logs_days = 7'
      innodb_log_lines='innodb_log_file_size = 32M'
      ;;
    *)
      return 1
      ;;
  esac

  local cnf_file="${LNMP_MY_CNF_TARGET:-/etc/my.cnf}"
  CLIENT_MYSQL="$client_mysql_section" \
  AUTH_PLUGIN="$auth_plugin_line" \
  COLLATION="$collation_line" \
  QUERY_CACHE="$query_cache_lines" \
  BINLOG_FORMAT="$binlog_format_line" \
  BINLOG_EXPIRE="$binlog_expire_lines" \
  EXPLICIT_TIMESTAMP="$explicit_timestamp_line" \
  DEFAULT_STORAGE_COMMENT="$default_storage_comment" \
  INNODB_THREAD="$innodb_thread_line" \
  INNODB_LOG="$innodb_log_lines" \
  awk '
    function repl(s, token, val, i) {
      while ((i = index(s, token)) > 0) {
        s = substr(s, 1, i - 1) val substr(s, i + length(token))
      }
      return s
    }
    {
      line = $0
      line = repl(line, "@CLIENT_MYSQL@", ENVIRON["CLIENT_MYSQL"])
      line = repl(line, "@AUTH_PLUGIN@", ENVIRON["AUTH_PLUGIN"])
      line = repl(line, "@COLLATION@", ENVIRON["COLLATION"])
      line = repl(line, "@QUERY_CACHE@", ENVIRON["QUERY_CACHE"])
      line = repl(line, "@BINLOG_FORMAT@", ENVIRON["BINLOG_FORMAT"])
      line = repl(line, "@BINLOG_EXPIRE@", ENVIRON["BINLOG_EXPIRE"])
      line = repl(line, "@EXPLICIT_TIMESTAMP@", ENVIRON["EXPLICIT_TIMESTAMP"])
      line = repl(line, "@DEFAULT_STORAGE_COMMENT@", ENVIRON["DEFAULT_STORAGE_COMMENT"])
      line = repl(line, "@INNODB_THREAD@", ENVIRON["INNODB_THREAD"])
      line = repl(line, "@INNODB_LOG@", ENVIRON["INNODB_LOG"])
      if (line == "") {
        if (!prev_blank) print ""
        prev_blank = 1
      } else {
        print line
        prev_blank = 0
      }
    }
  ' <<EOF > "${cnf_file}"
[client]
port = 3306
socket = /tmp/mysql.sock
default-character-set = utf8mb4

@CLIENT_MYSQL@

[mysqld]
port = 3306
socket = /tmp/mysql.sock
@AUTH_PLUGIN@

basedir = ${install_dir}
datadir = ${data_dir}
pid-file = ${data_dir}/mysql.pid
user = mysql
bind-address = 127.0.0.1
server-id = 1

init-connect = 'SET NAMES utf8mb4'
character-set-server = utf8mb4
@COLLATION@

skip-name-resolve
local_infile = 0
#skip-networking
back_log = 150

max_connections = 100
max_connect_errors = 100
open_files_limit = 65535
table_open_cache = 400
max_allowed_packet = 32M
binlog_cache_size = 1M
max_heap_table_size = 16M
tmp_table_size = 16M

read_buffer_size = 128K
read_rnd_buffer_size = 256K
sort_buffer_size = 512K
join_buffer_size = 512K
key_buffer_size = 4M

thread_cache_size = 8

@QUERY_CACHE@

ft_min_word_len = 4

log_bin = mysql-bin
@BINLOG_FORMAT@@BINLOG_EXPIRE@

log_error = ${data_dir}/mysql-error.log
slow_query_log = 1
long_query_time = 1
slow_query_log_file = ${data_dir}/mysql-slow.log

performance_schema = 0
@EXPLICIT_TIMESTAMP@

#lower_case_table_names = 1

skip-external-locking

default_storage_engine = InnoDB
@DEFAULT_STORAGE_COMMENT@innodb_file_per_table = 1
innodb_open_files = 500
innodb_buffer_pool_size = 64M
innodb_write_io_threads = 4
innodb_read_io_threads = 4
@INNODB_THREAD@innodb_purge_threads = 1
innodb_flush_log_at_trx_commit = 2
# Note: Value 2 may lose up to 1 second of data on crash. For production, use 1 for full ACID compliance.
# This default will be adjusted by config_my_cnf_scenario() based on server_scenario setting
innodb_log_buffer_size = 2M
@INNODB_LOG@
innodb_max_dirty_pages_pct = 75
innodb_lock_wait_timeout = 120

bulk_insert_buffer_size = 8M
myisam_sort_buffer_size = 8M
myisam_max_sort_file_size = 10G

interactive_timeout = 1800
wait_timeout = 1800

[mysqldump]
quick
max_allowed_packet = 32M

[myisamchk]
key_buffer_size = 8M
sort_buffer_size = 8M
read_buffer = 4M
write_buffer = 4M
EOF
}

generate_my_cnf_mysql8() { generate_my_cnf mysql8 "$@"; }
generate_my_cnf_mysql80() { generate_my_cnf mysql80 "$@"; }
generate_my_cnf_mariadb() { generate_my_cnf mariadb "$@"; }

# Setup MySQL/MariaDB service
# Usage: setup_db_service install_dir data_dir
setup_db_service() {
  local install_dir=$1
  local data_dir=$2

  # Determine the actual daemon binary (not the safe wrapper)
  # mysqld_safe/mariadbd-safe are shell scripts that don't work well with systemd
  local daemon_cmd="mysqld"
  if [ -x "${install_dir}/bin/mariadbd" ]; then
    daemon_cmd="mariadbd"
  fi

  if has_systemd; then
    # Use systemd service unit
    # Use Type=simple with direct daemon binary (not *_safe wrapper)
    # Type=simple: systemd considers service started when process is forked
    # The daemon drops privileges to mysql user via --user=mysql in my.cnf
    # Our wait_for_db_ready() function handles checking actual readiness
    cat > /lib/systemd/system/mysqld.service << EOF
[Unit]
Description=MySQL/MariaDB Server
After=network.target

[Service]
Type=simple
User=mysql
Group=mysql
ExecStart=${install_dir}/bin/${daemon_cmd} --basedir=${install_dir} --datadir=${data_dir} --pid-file=${data_dir}/mysql.pid
ExecStop=/bin/kill -TERM \$MAINPID
Restart=on-failure
RestartSec=5
TimeoutStartSec=600
TimeoutStopSec=100
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
    svc_daemon_reload
    svc_enable mysqld
  else
    # Fallback to SysV init (use mysql.server which includes safe wrapper)
    /bin/cp ${install_dir}/support-files/mysql.server /etc/init.d/mysqld
    sed -i "s@^basedir=.*@basedir=${install_dir}@" /etc/init.d/mysqld
    sed -i "s@^datadir=.*@datadir=${data_dir}@" /etc/init.d/mysqld
    chmod +x /etc/init.d/mysqld
    svc_enable mysqld
  fi
}

# Post-install MySQL/MariaDB setup
# Unified database installation workflow
# Handles common installation steps for both MySQL and MariaDB
# Usage: install_db_common db_type install_dir data_dir install_method boost_ver thread_count init_func cleanup_func root_setup_func [mysql_ver] [mariadb_ver]
#   db_type: mysql or mariadb
#   install_dir: installation directory
#   data_dir: data directory
#   install_method: 1 (binary) or 2 (source)
#   boost_ver: boost version for source install
#   thread_count: number of threads for compilation
#   init_func: initialization function name (callback; no arguments, paths come from options.conf)
#   cleanup_func: cleanup function name (callback)
#   root_setup_func: root setup function name (callback)
#   mysql_ver/mariadb_ver: version for the selected engine (one is empty)
#   cnf_func: my.cnf generator for this engine
#   root_setup_arg: reset_master for MySQL, command name for MariaDB
# Usage: install_db_common db_type install_dir data_dir method boost threads \
#          init_func cleanup_func root_setup_func mysql_ver mariadb_ver \
#          cnf_func root_setup_arg
install_db_common() {
  local db_type=$1
  local install_dir=$2
  local data_dir=$3
  local install_method=$4
  local boost_ver=$5
  local thread_count=$6
  local init_func=$7
  local cleanup_func=$8
  local root_setup_func=$9
  local mysql_ver=${10:-}
  local mariadb_ver=${11:-}
  local cnf_func=${12:-}
  local root_setup_arg=${13:-}

  # Compatibility defaults for callers that predate the explicit parameters.
  if [ -z "${cnf_func}" ]; then
    if [ "${db_type}" = "mysql" ]; then
      cnf_func="generate_my_cnf_mysql8"
    else
      cnf_func="generate_my_cnf_mariadb"
    fi
  fi
  if [ -z "${root_setup_arg}" ]; then
    if [ "${db_type}" = "mysql" ]; then
      root_setup_arg="no"
    else
      root_setup_arg="mariadb"
    fi
  fi

  # Fix libaio symlink for Debian 13+ / Ubuntu 24.04+
  fix_libaio_symlink

  pushd ${current_dir}/src > /dev/null
  create_mysql_user

  # Check if data directory is non-empty, auto-backup if needed
  if [ -d "${data_dir}" ] && [ -n "$(ls -A ${data_dir} 2>/dev/null)" ]; then
    local backup_dir="${data_dir}_bak_$(date +%Y%m%d%H%M%S)"
    echo "${CWARNING}Data directory ${data_dir} is not empty, moving to ${backup_dir}${CEND}"
    mv "${data_dir}" "${backup_dir}" || {
      echo "${CERROR}Failed to backup data directory. Please remove or rename ${data_dir} manually.${CEND}"
      popd
      return 1
    }
    mkdir -p "${data_dir}"
    chown mysql:mysql -R "${data_dir}"
  fi

  [ ! -d "${install_dir}" ] && mkdir -p ${install_dir}

  # Installation (binary or source)
  local install_rc=0
  if [[ "${install_method}" == "1" ]]; then
    if [[ "${db_type}" == "mysql" ]]; then
      install_mysql_binary ${mysql_ver} ${install_dir} || install_rc=$?
    else
      install_mariadb_binary ${mariadb_ver} ${install_dir} || install_rc=$?
    fi
  elif [[ "${install_method}" == "2" ]]; then
    if [[ "${db_type}" == "mysql" ]]; then
      install_mysql_source ${mysql_ver} ${install_dir} ${data_dir} "${boost_ver}" ${thread_count} || install_rc=$?
    else
      install_mariadb_source ${mariadb_ver} ${install_dir} ${data_dir} "${boost_ver}" ${thread_count} || install_rc=$?
    fi
  fi

  if [ ${install_rc} -ne 0 ]; then
    rm -rf ${install_dir}
    fail_msg "${db_type}"
    popd
    return ${install_rc}
  fi

  # Post-installation validation and configuration
  if [ ! -d "${install_dir}/support-files" ]; then
    rm -rf ${install_dir}
    fail_msg "${db_type}"
    popd
    return 1
  fi

  # Preload the allocator .so into mysqld_safe. Only the SysV fallback runs that
  # wrapper -- with systemd the unit execs the daemon directly and the binary
  # already links the allocator (see allocator_ldflag). Skipped when
  # allocator_option=1 ("none") left allocator_so empty. The file check replaces
  # the old "2>/dev/null || true", which hid a missing mysqld_safe entirely.
  if [ -n "${allocator_so}" ] && ! has_systemd && [ -f "${install_dir}/bin/mysqld_safe" ]; then
    sed -i 's@executing mysqld_safe@executing mysqld_safe\nexport LD_PRELOAD=/usr/local/lib/'"${allocator_so}"'@' ${install_dir}/bin/mysqld_safe
  fi
  # Update password in options.conf
  local pwd_escaped=$(escape_password "${dbrootpwd}")
  sed -i "s+^dbrootpwd.*+dbrootpwd='${pwd_escaped}'+" ../options.conf
  chmod 600 ../options.conf
  # Call cleanup callback (removes the extracted sources, needs cwd = src);
  # pass the boost version actually used so cleanup removes the right dir
  # (quoted so an empty boost still occupies its argument slot)
  ${cleanup_func} ${mysql_ver:-${mariadb_ver}} ${install_method} "${boost_ver}"

  # Everything below can still fail - the service unit, the data directory
  # initialisation, the first startup and the root password. Report success
  # only after all of it succeeded.
  local rc=0
  setup_db_service ${install_dir} ${data_dir} || rc=$?
  popd

  # Call the engine's my.cnf generator.
  if [ ${rc} -eq 0 ]; then
    ${cnf_func} ${install_dir} ${data_dir} || rc=$?
  fi

  if [ ${rc} -eq 0 ]; then
    config_my_cnf_scenario /etc/my.cnf ${server_scenario} ${Mem} || rc=$?
  fi

  # Initialize database
  # A plain function call, not `eval "${init_cmd}"`: the other two callbacks in
  # this signature were already function names, and an eval here bought nothing
  # but a shell-parsing layer over a fixed binary + fixed flags.
  if [ ${rc} -eq 0 ]; then
    ${init_func} || rc=$?
  fi

  if [ ${rc} -eq 0 ]; then
    chown mysql:mysql -R ${data_dir}
    [ -d "/etc/mysql" ] && /bin/mv /etc/mysql{,_bk}
    svc_start mysqld || rc=$?
  fi

  # Setup root password
  if [ ${rc} -eq 0 ]; then
    add_to_path ${install_dir}/bin
    ${root_setup_func} ${install_dir} ${dbrootpwd} ${root_setup_arg} || rc=$?
  fi

  if [ ${rc} -ne 0 ]; then
    fail_msg "${db_type}"
    return ${rc}
  fi

  post_install_db ${install_dir} ${db_type} ${data_dir}
  success_msg "${db_type}"
  return 0
}

# Usage: post_install_db install_dir db_type data_dir
post_install_db() {
  local install_dir=$1
  local db_type=$2  # mysql or mariadb
  local data_dir=$3

  # WSL compatibility
  [[ "${Wsl}" == true ]] && chmod 600 /etc/my.cnf

  # Cleanup conflicting configs
  rm -rf /etc/ld.so.conf.d/{mysql,mariadb}*.conf
  [ -e "${install_dir}/my.cnf" ] && rm -f ${install_dir}/my.cnf

  # Setup library path
  echo "${install_dir}/lib" > /etc/ld.so.conf.d/z-${db_type}.conf
  ldconfig

  # Setup logrotate
  [ -n "${data_dir}" ] && setup_mysql_logrotate "${data_dir}" "${install_dir}"
}