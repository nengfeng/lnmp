#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# MySQL/MariaDB my.cnf configuration/tuning templates (split out of
# include/db-common.sh; sourced there).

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

