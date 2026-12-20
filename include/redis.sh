#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

# Redis 8.12+ ships a redis.conf that loads the bundled Redis Stack modules
# from ./modules/. This installer builds core-only and does not install those
# modules, so the server aborts at startup with "Can't load module". Comment
# out only the bundled ./modules/ paths; user loadmodule lines are preserved.
redis_disable_bundled_modules() {
  local conf=$1
  [ -f "${conf}" ] || return 0
  sed -i 's@^\([[:space:]]*\)\(loadmodule[[:space:]][[:space:]]*\./modules/\)@\1# \2@' "${conf}"
}

Install_redis_server() {
  pushd ${current_dir}/src > /dev/null
  ext_extract_src "redis-${redis_ver}.tar.gz" "redis-${redis_ver}" || fail_msg "Redis-server"
  pushd redis-${redis_ver} > /dev/null
  # Redis 8+ bundles the Redis Stack modules and its default 'make' builds them
  # too, which pulls in toolchains this installer neither provisions nor needs
  # (Rust/cargo for redisearch; a readies-local python3 for redisjson /
  # redistimeseries). Install_redis_server only installs the core redis-server
  # + redis.conf (it never copies or loadmodule's the module .so files), so
  # build core-only when the module-aware build system (scripts/build.sh) is
  # present; fall back to a plain make for classic Redis.
  if [ -f scripts/build.sh ]; then
    compile_check "build core"
  else
    compile_check
  fi
  if [ -f "src/redis-server" ]; then
    mkdir -p ${redis_install_dir}/{bin,etc,var}
    /bin/cp src/{redis-benchmark,redis-check-aof,redis-check-rdb,redis-cli,redis-sentinel,redis-server} ${redis_install_dir}/bin/
    /bin/cp redis.conf ${redis_install_dir}/etc/
    ln -s ${redis_install_dir}/bin/* /usr/local/bin/
    sed -i 's@pidfile.*@pidfile /run/redis/redis.pid@' ${redis_install_dir}/etc/redis.conf
    sed -i "s@logfile.*@logfile ${redis_install_dir}/var/redis.log@" ${redis_install_dir}/etc/redis.conf
    sed -i "s@^dir.*@dir ${redis_install_dir}/var@" ${redis_install_dir}/etc/redis.conf
    sed -i 's@daemonize no@daemonize yes@' ${redis_install_dir}/etc/redis.conf
    sed -i "s@^# bind 127.0.0.1@bind 127.0.0.1@" ${redis_install_dir}/etc/redis.conf
    [ -z "$(grep ^maxmemory ${redis_install_dir}/etc/redis.conf)" ] && sed -i "s@maxmemory <bytes>@maxmemory <bytes>\nmaxmemory $(expr $Mem / 8)000000@" ${redis_install_dir}/etc/redis.conf
    redis_disable_bundled_modules "${redis_install_dir}/etc/redis.conf"
    success_msg "Redis-server"
    popd > /dev/null
    cleanup_src redis-${redis_ver}
    id -u redis >/dev/null 2>&1
    [ $? -ne 0 ] && useradd -M -s /sbin/nologin redis
    chown -R redis:redis ${redis_install_dir}/{var,etc}

    /bin/cp ../systemd/redis-server.service /lib/systemd/system/
    sed -i "s@/usr/local/redis@${redis_install_dir}@g" /lib/systemd/system/redis-server.service
    service_action enable redis-server
    if ! service_action start redis-server || ! svc_is_active redis-server; then
      echo "${CFAILURE}Redis-server failed to start; see: systemctl status redis-server${CEND}"
      fail_msg "Redis-server"
    fi
  else
    rm -rf ${redis_install_dir}
    fail_msg "Redis-server"
  fi
  popd > /dev/null
}

Install_pecl_redis() {
  if [ -e "${php_install_dir}/bin/phpize" ]; then
    pushd ${current_dir}/src > /dev/null
    phpExtensionDir=$(${php_install_dir}/bin/php-config --extension-dir)

    local _redis_ver="${pecl_redis_ver}"
    if php_ver_ge_86 "$(${php_install_dir}/bin/php-config --version)"; then
      _redis_ver="${pecl_redis_php86_ver}"
    fi

    local _redis_tgz="redis-${_redis_ver}.tgz"
    if [ ! -s "${_redis_tgz}" ]; then
      echo "${CWARNING}${_redis_tgz} not found; downloading it now.${CEND}"
      if ! curl -fsSL --connect-timeout 10 --max-time 300 \
        -o "${_redis_tgz}.tmp" \
        "https://pecl.php.net/get/redis-${_redis_ver}.tgz"; then
        rm -f "${_redis_tgz}.tmp"
        fail_msg "download ${_redis_tgz}"
      fi
      mv -f "${_redis_tgz}.tmp" "${_redis_tgz}"
    fi

    echo "Using phpredis ${_redis_ver} for PHP $(${php_install_dir}/bin/php-config --version)"
    ext_extract_src "${_redis_tgz}" "redis-${_redis_ver}" \
      || fail_msg "extract ${_redis_tgz}"
    pushd redis-${_redis_ver} > /dev/null \
      || fail_msg "enter redis-${_redis_ver}"
    if ! "${php_install_dir}/bin/phpize" \
      || ! ./configure --with-php-config="${php_install_dir}/bin/php-config" \
      || ! compile_and_install; then
      popd > /dev/null
      fail_msg "PHP Redis module"
    fi
    popd > /dev/null
    if [ -f "${phpExtensionDir}/redis.so" ]; then
      echo 'extension=redis.so' > ${php_install_dir}/etc/php.d/05-redis.ini
      success_msg "PHP Redis module"
      cleanup_src redis-${_redis_ver}
    else
      fail_msg "PHP Redis module"
    fi
    popd > /dev/null
  fi
}

Uninstall_pecl_redis() {
  if [ -e "${php_install_dir}/etc/php.d/05-redis.ini" ]; then
    rm -f ${php_install_dir}/etc/php.d/05-redis.ini
    echo; echo "${CMSG}PHP redis module uninstall completed${CEND}"
  else
    echo; echo "${CWARNING}PHP redis module does not exist! ${CEND}"
  fi
}
