#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp

. include/redis.sh

Upgrade_Redis() {
  pushd ${current_dir}/src > /dev/null
  [ ! -d "$redis_install_dir" ] && echo "${CWARNING}Redis is not installed on your system! ${CEND}" && exit 1
  OLD_redis_ver=$($redis_install_dir/bin/redis-cli --version | awk '{print $2}')
  Latest_redis_ver=$(curl --connect-timeout 2 -m 3 -s https://github.com/redis/redis/releases.atom | grep -oP '<title>v?\K[0-9][0-9.]*' | sort -V | tail -1)
  Latest_redis_ver=${Latest_redis_ver:-8.10.0}
  echo "Current Redis Version: ${CMSG}$OLD_redis_ver${CEND}"
  while :; do echo
    [ "${redis_flag}" != 'y' ] && read -e -p "Please input upgrade Redis Version(default: ${Latest_redis_ver}): " NEW_redis_ver
    NEW_redis_ver=${NEW_redis_ver:-${Latest_redis_ver}}
    if [ "$NEW_redis_ver" != "$OLD_redis_ver" ]; then
      [ ! -s "redis-$NEW_redis_ver.tar.gz" ] && { wget -c "https://download.redis.io/releases/redis-$NEW_redis_ver.tar.gz" > /dev/null 2>&1 || rm -f "redis-$NEW_redis_ver.tar.gz"; }
      if [ -s "redis-$NEW_redis_ver.tar.gz" ]; then
        gzip -t "redis-$NEW_redis_ver.tar.gz" 2>/dev/null || \
          { echo "${CFAILURE}redis-$NEW_redis_ver.tar.gz is corrupted, re-downloading...${CEND}"; rm -f "redis-$NEW_redis_ver.tar.gz"; wget -c "https://download.redis.io/releases/redis-$NEW_redis_ver.tar.gz" > /dev/null 2>&1; }
        echo "Download [${CMSG}redis-$NEW_redis_ver.tar.gz${CEND}] successfully! "
        break
      else
        echo "${CWARNING}Redis version does not exist! ${CEND}"
      fi
    else
      echo "${CWARNING}input error! Upgrade Redis version is the same as the old version${CEND}"
      exit
    fi
  done

  if [ -s "redis-$NEW_redis_ver.tar.gz" ]; then
    echo "[${CMSG}redis-$NEW_redis_ver.tar.gz${CEND}] found"
    if [ "${redis_flag}" != 'y' ]; then
      echo "Press Ctrl+c to cancel or Press any key to continue..."
      char=$(get_char)
    fi
    tar xzf redis-$NEW_redis_ver.tar.gz
    pushd redis-$NEW_redis_ver
    make clean
    # Redis 8+ default make also builds the bundled Stack modules (needs cargo /
    # a readies python3); only the core server is used here, so build core-only
    # when the module-aware build system is present.
    if [ -f scripts/build.sh ]; then
      compile_check "build core"
    else
      compile_check
    fi

    if [ -f "src/redis-server" ]; then
      echo "Stoping Redis..."
      if ! service_action stop redis-server; then
        echo "${CFAILURE}Failed to stop redis-server! Aborting before replacing the running binary.${CEND}"
        echo "${CYELLOW}Stop it manually then re-run the upgrade.${CEND}"
        popd > /dev/null
        exit 1
      fi
      if ! /bin/cp src/{redis-benchmark,redis-check-aof,redis-check-rdb,redis-cli,redis-sentinel,redis-server} $redis_install_dir/bin/; then
        echo "${CFAILURE}Failed to copy new binaries! Restarting old redis-server...${CEND}"
        service_action start redis-server
        popd > /dev/null
        exit 1
      fi
      # Redis 8.12+ configs load bundled Stack modules that this installer does
      # not build; comment them out before starting the new binary.
      redis_disable_bundled_modules "${redis_install_dir}/etc/redis.conf"
      if ! service_action start redis-server || ! svc_is_active redis-server; then
        echo "${CFAILURE}Redis failed to start after upgrade; see: systemctl status redis-server${CEND}"
        popd > /dev/null
        exit 1
      fi
      popd > /dev/null
      echo "You have ${CMSG}successfully${CEND} upgrade from ${CWARNING}$OLD_redis_ver${CEND} to ${CWARNING}$NEW_redis_ver${CEND}"
      cleanup_src redis-$NEW_redis_ver
    else
      fail_msg "Redis upgrade"
    fi
  fi
  popd > /dev/null
}
