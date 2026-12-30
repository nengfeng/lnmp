#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# Shared vhost helpers split out of vhost.sh (template locations, marker
# replacement, HTTPS redirect, reload/rollback, certificate install and summary).
# Sourced by vhost.sh; functions rely on the globals set there.

# Returns 0 when the active web engine supports OpenResty-only directives.
web_engine_supports_ssl_conf_command() {
  [ -n "${web_install_dir}" ] || return 1
  [ -n "${openresty_install_dir}" ] || return 1
  [ -e "${openresty_install_dir}/nginx/sbin/nginx" ] && [ -e "${web_install_dir}/sbin/nginx" ] &&
    [ "$(readlink -f "${web_install_dir}/sbin/nginx")" = "$(readlink -f "${openresty_install_dir}/nginx/sbin/nginx")" ]
}

# Returns 0 when the installed nginx binary understands the standalone
# `http2 on;` directive (nginx 1.25.1+ / OpenResty with a recent core).
nginx_supports_http2_on() {
  local ver
  [ -n "${web_install_dir}" ] && [ -x "${web_install_dir}/sbin/nginx" ] || return 1
  ver=$(${web_install_dir}/sbin/nginx -v 2>&1 | sed -n 's/.*nginx version: nginx\///p')
  [[ -n "$ver" ]] || return 1
  local major minor
  major=${ver%%.*}
  minor=${ver#*.}; minor=${minor%%.*}
  [[ "${major}" =~ ^[0-9]+$ && "${minor}" =~ ^[0-9]+$ ]] || return 1
  (( major > 1 )) && return 0
  (( major == 1 && minor >= 25 ))
}

# Remove the artifacts created while adding a vhost, leaving the running server
# in the state it had before this attempt.
cleanup_vhost_artifacts() {
  rm -f "${web_install_dir}/conf/vhost/${domain}.conf" \
        "${PATH_SSL}/${domain}.crt" "${PATH_SSL}/${domain}.key" "${PATH_SSL}/${domain}.csr" 2>/dev/null
  # The rewrite file is a SHARED template (conf/rewrite/wordpress.conf is
  # included by every site created with that template): deleting it because
  # one add failed would break every other site's next nginx reload. Only
  # remove it when no remaining vhost conf still includes it. Runs AFTER
  # the vhost conf removal above so the failed conf cannot match itself.
  local rewrite_conf="${web_install_dir}/conf/rewrite/${rewrite:-__none__}.conf"
  if [ -f "${rewrite_conf}" ] \
     && ! grep -rq "rewrite/${rewrite:-__none__}.conf" "${web_install_dir}/conf/vhost/" 2>/dev/null; then
    rm -f "${rewrite_conf}"
  fi
}

# Install the certificate issued by acme.sh. A reloadcmd failure is tolerated
# only when the certificate files actually arrived; otherwise remove the
# half-installed vhost and report.
_ssl_install_cert() {
  if ! "$@" > /dev/null; then
    if [ ! -s "${PATH_SSL}/${domain}.crt" ]; then
      echo "${CFAILURE}install-cert failed for ${domain}${CEND}"
      cleanup_vhost_artifacts
      "${web_install_dir}/sbin/nginx" -s reload >/dev/null 2>&1
      echo "${CFAILURE}The temporary HTTP vhost was removed - nothing left half-installed.${CEND}"
      exit 1
    fi
    echo "${CWARNING}install-cert reported failure after installing the certificate (reload step?) - continuing; the final vhost reload applies it.${CEND}"
  fi
}


# The static asset/security locations shared by every generated vhost.
_vhost_common_locations() {
  cat <<'EOF'
  location ~ .*\.(gif|jpg|jpeg|png|bmp|swf|flv|mp4|ico)$ {
    expires 30d;
    access_log off;
  }
  location ~ .*\.(js|css)?$ {
    expires 7d;
    access_log off;
  }
  location ~ /(\.user\.ini|\.ht|\.git|\.svn|\.project|LICENSE|README\.md) {
    deny all;
  }
  location /.well-known {
    allow all;
  }
EOF
}

# Replace a standalone marker line with multi-line block content.
_vhost_replace_marker_block() {
  local file=$1 marker=$2 content=$3
  local tmp="${file}.marker.$$"
  {
    while IFS= read -r line || [ -n "${line}" ]; do
      if [ "${line}" = "  ${marker}" ]; then
        printf '%s\n' "${content}"
      else
        printf '%s\n' "${line}"
      fi
    done < "${file}"
  } > "${tmp}" && mv -f "${tmp}" "${file}"
}

# Insert the HTTP->HTTPS redirect used for ACME challenges and fail loudly
# when the template no longer carries the anchor it edits.
_vhost_apply_https_redirect() {
  local conf="${web_install_dir}/conf/vhost/${domain}.conf"
  [[ "${https_flag}" == y ]] || return 0
  sed -i "s@^  root.*;@&\n  if (\$ssl_protocol = \"\") { set \$redirect_to_https 1; }\n  if (\$request_uri ~ ^/.well-known/acme-challenge) { set \$redirect_to_https 0; }\n  if (\$redirect_to_https = 1) { return 301 https://\$host\$request_uri; }@" "${conf}"
  if ! grep -q "ssl_protocol" "${conf}" 2>/dev/null; then
    echo "${CFAILURE}https redirect insertion missed - the vhost template drifted; failing instead of silently skipping the redirect.${CEND}"
    cleanup_vhost_artifacts
    "${web_install_dir}/sbin/nginx" -s reload >/dev/null 2>&1
    exit 1
  fi
}

# Test and reload nginx after writing a vhost; remove a broken one on failure.
_vhost_test_and_reload() {
  echo
  if ${web_install_dir}/sbin/nginx -t; then
    echo "Reload Nginx......"
    ${web_install_dir}/sbin/nginx -s reload
  else
    cleanup_vhost_artifacts
    echo "Create virtualhost ... [${CFAILURE}FAILED${CEND}]"
    exit 1
  fi
}

# Print the shared summary footer; only the PHP-FPM variant lists vhostdir.
_vhost_print_summary() {
  local show_dir=$1
  printf "\n#######################################################################\n#######################################################################\n"
  echo "$(printf "%-30s" "Your domain:")${CMSG}${domain}${CEND}"
  echo "$(printf "%-30s" "Virtualhost conf:")${CMSG}${web_install_dir}/conf/vhost/${domain}.conf${CEND}"
  [ "${show_dir}" = y ] && echo "$(printf "%-30s" "Directory of:")${CMSG}${vhostdir}${CEND}"
  [[ "${rewrite_flag}" == y && "${rewrite}" != magento2 && "${rewrite}" != pathinfo ]] && echo "$(printf "%-30s" "Rewrite rule:")${CMSG}${web_install_dir}/conf/rewrite/${rewrite}.conf${CEND}"
  Print_SSL
}

