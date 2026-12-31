#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# VeryNginx WAF integration for LNMP.
#
# VeryNginx is maintained in-tree under VeryNginx/. This file owns the
# LNMP-side lifecycle: prerequisite checks, source lookup, admin password
# seeding, legacy ngx_lua_waf cleanup, firewall-helper removal on uninstall and
# nginx.conf cleanup. The actual file deployment and nginx.conf patching stay
# in VeryNginx/install-lnmp.sh so both entry points share one implementation.

_verynginx_script_dir=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
verynginx_tool_py="${verynginx_tool_py:-${_verynginx_script_dir}/verynginx_tool.py}"
# Development override: when set, use that VeryNginx source directory instead
# of the bundled VeryNginx/ tree. Only the required source files are validated;
# it does not need to be a git checkout.
verynginx_src_dir="${VERYNGINX_SRC_DIR:-}"

# VN_PREFIX is the upstream contract; options.conf provides the LNMP-side
# default. An explicit --verynginx_prefix wins because addons.sh assigns it
# after sourcing this file.
if [ -n "${VN_PREFIX:-}" ]; then
  verynginx_install_dir="${VN_PREFIX}"
fi
verynginx_install_dir="${verynginx_install_dir:-/opt/verynginx}"

# Firewall Helper policy: enabled by default to match upstream's reviewed
# prompt default. Operators can disable it explicitly with
# VERYNGINX_FIREWALL_HELPER=off or addons.sh --verynginx_firewall_helper off.
verynginx_firewall_helper="${VERYNGINX_FIREWALL_HELPER:-${verynginx_firewall_helper:-y}}"

# Overridable system integration paths/commands. Tests point these at temp
# directories and fake binaries so uninstall never touches the host.
verynginx_systemctl="${verynginx_systemctl:-systemctl}"
verynginx_getent="${verynginx_getent:-getent}"
verynginx_id="${verynginx_id:-id}"
verynginx_gpasswd="${verynginx_gpasswd:-gpasswd}"
verynginx_userdel="${verynginx_userdel:-userdel}"
verynginx_groupdel="${verynginx_groupdel:-groupdel}"
verynginx_systemd_dir="${verynginx_systemd_dir:-/etc/systemd/system}"
verynginx_helper_bin="${verynginx_helper_bin:-/usr/local/bin/firewall-helper}"
verynginx_runtime_dir="${verynginx_runtime_dir:-/run/verynginx}"

# Validate and normalize an install prefix. Returns a prefix without trailing
# slashes, or fails on empty, /, relative, unsafe or non-alphanumeric paths.
_verynginx_safe_prefix() {
  local dir=$1
  while [ "${dir%/}" != "${dir}" ]; do
    dir="${dir%/}"
  done
  [ -n "${dir}" ] || return 1
  [ "${dir}" != "/" ] || return 1
  case "${dir}" in
    /*) ;;
    *) return 1 ;;
  esac
  case "${dir}" in
    *[!A-Za-z0-9._/-]*) return 1 ;;
    *//*|*/./*|*/../*|*/.|*/..|.) return 1 ;;
  esac
  printf '%s\n' "${dir}"
}

# Normalize the explicit Firewall Helper switch to the y/n answers expected
# by upstream install-lnmp.sh. Reject unknown values before changing anything.
_verynginx_normalize_firewall_helper() {
  local value=${1,,}
  case "${value}" in
    y|yes|on|1|true|enabled) printf 'y\n' ;;
    n|no|off|0|false|disabled) printf 'n\n' ;;
    *) return 1 ;;
  esac
}

_verynginx_nginx_conf() {
  _verynginx_resolve_web_dir || return 1
  printf '%s\n' "${web_install_dir}/conf/nginx.conf"
}

_verynginx_resolve_web_dir() {
  if [ -n "${web_install_dir:-}" ] && [ -x "${web_install_dir}/sbin/nginx" ]; then
    return 0
  fi
  if [ -n "${nginx_install_dir:-}" ] && [ -x "${nginx_install_dir}/sbin/nginx" ]; then
    web_install_dir="${nginx_install_dir}"
    return 0
  fi
  if [ -n "${tengine_install_dir:-}" ] && [ -x "${tengine_install_dir}/sbin/nginx" ]; then
    web_install_dir="${tengine_install_dir}"
    return 0
  fi
  if [ -n "${openresty_install_dir:-}" ] && [ -x "${openresty_install_dir}/nginx/sbin/nginx" ]; then
    web_install_dir="${openresty_install_dir}/nginx"
    return 0
  fi
  return 1
}

_verynginx_looks_installed() {
  [ -f "$1/on_access.lua" ] && [ -f "$1/configs/config.json" ]
}

# Infer the real install prefix from nginx.conf. Upstream supports two shapes:
#   rewrite_by_lua_file <DIR>/on_rewrite.lua;
#   include <DIR>/nginx_conf/in_*.conf;
# The first is the default patching mode; the second is the manual mode.
_verynginx_infer_dir() {
  local conf inferred
  conf=$(_verynginx_nginx_conf) || return 1
  [ -f "${conf}" ] || return 1
  inferred=$(grep -oP 'rewrite_by_lua_file\s+"?\K/[^;"]*(?=/on_rewrite\.lua)' "${conf}" 2>/dev/null | head -1)
  if [ -z "${inferred}" ]; then
    inferred=$(grep -oP 'include\s+"?\K/[^;"]*(?=/nginx_conf/in_)' "${conf}" 2>/dev/null | head -1)
  fi
  if [ -z "${inferred}" ]; then
    inferred=$(grep -oP 'alias\s+"?\K/[^;"]*(?=/dashboard/)' "${conf}" 2>/dev/null | head -1)
  fi
  inferred="${inferred%/}"
  [ -n "${inferred}" ] || return 1
  _verynginx_safe_prefix "${inferred}"
}

# Prefix-independent: a user can install to /data/vn2 with VN_PREFIX.
verynginx_is_installed() {
  local configured inferred
  configured="${verynginx_install_dir}"
  if [ -n "${configured}" ] && _verynginx_looks_installed "${configured%/}"; then
    return 0
  fi
  inferred=$(_verynginx_infer_dir) || return 1
  inferred=$(_verynginx_safe_prefix "${inferred}") || return 1
  if configured=$(_verynginx_safe_prefix "${configured}"); then
    [ "${inferred}" = "${configured}" ] && return 1
  fi
  _verynginx_looks_installed "${inferred}"
}

get_verynginx_dir() {
  local inferred
  if inferred=$(_verynginx_infer_dir); then
    _verynginx_safe_prefix "${inferred}"
  elif verynginx_is_installed; then
    _verynginx_safe_prefix "${verynginx_install_dir}"
  else
    printf '\n'
  fi
}

verynginx_is_enabled() {
  local conf inferred manual
  conf=$(_verynginx_nginx_conf) || return 1
  [ -f "${conf}" ] || return 1
  if grep -Eq 'lua_shared_dict[[:space:]]+(vn_config|vn_locks|vn_rate_limit|vn_session|statistics|metrics|metrics_labeled|healthcheck|dns_cache|frequency_limit|ip_reputation)[[:space:]]' "${conf}"; then
    return 0
  fi
  # Manual-include shape: the shared dicts live in nginx_conf/in_http_block.conf.
  if inferred=$(_verynginx_infer_dir); then
    manual="${inferred}/nginx_conf/in_http_block.conf"
    [ -f "${manual}" ] && grep -Eq 'lua_shared_dict[[:space:]]+(vn_config|vn_locks|vn_rate_limit|vn_session|statistics|metrics|metrics_labeled|healthcheck|dns_cache|frequency_limit|ip_reputation)[[:space:]]' "${manual}" && return 0
  fi
  return 1
}

_verynginx_install_python3() {
  case "${Family:-}" in
    debian|ubuntu)
      echo "${CMSG}Installing python3 (required by VeryNginx)...${CEND}"
      apt-get update -qq && apt-get install -y python3
      ;;
    *)
      echo "${CFAILURE}python3 is required by VeryNginx. Install it first.${CEND}"
      return 1
      ;;
  esac
}

verynginx_check_prereqs() {
  if [ "$("${verynginx_id}" -u 2>/dev/null)" != "0" ]; then
    echo "${CFAILURE}VeryNginx must be installed as root.${CEND}"
    return 1
  fi

  local normalized_prefix
  if ! normalized_prefix=$(_verynginx_safe_prefix "${verynginx_install_dir}"); then
    case "${verynginx_install_dir}" in
      /*) ;;
      *)
        echo "${CFAILURE}VeryNginx install prefix must be absolute: ${verynginx_install_dir}${CEND}"
        return 1
        ;;
    esac
    case "${verynginx_install_dir}" in
      *[!A-Za-z0-9._/-]*)
        echo "${CFAILURE}VeryNginx install prefix may only contain [A-Za-z0-9._/-]: ${verynginx_install_dir}${CEND}"
        return 1
        ;;
    esac
    echo "${CFAILURE}VeryNginx install prefix is not allowed (empty, /, or contains . / .. / //): ${verynginx_install_dir}${CEND}"
    return 1
  fi
  verynginx_install_dir="${normalized_prefix}"

  if ! command -v python3 >/dev/null 2>&1; then
    _verynginx_install_python3 || return 1
  fi

  _verynginx_resolve_web_dir || {
    echo "${CFAILURE}No web server found. Install Nginx/Tengine/OpenResty first.${CEND}"
    return 1
  }
  [ -x "${web_install_dir}/sbin/nginx" ] || {
    echo "${CFAILURE}Nginx is not installed at ${web_install_dir}${CEND}"
    return 1
  }

  # OpenResty has built-in Lua support; its nginx -V does not contain the
  # lua-nginx-module string, so skip the grep for that engine. Detect it by
  # path shape as well as the options.conf variable, because openresty_install_dir
  # may be unset when the user pointed options.conf at a custom prefix.
  local is_openresty=n
  if [ -n "${openresty_install_dir:-}" ] \
    && [ "${web_install_dir}" = "${openresty_install_dir}/nginx" ]; then
    is_openresty=y
  elif [ "${web_install_dir}" = "/usr/local/openresty/nginx" ]; then
    is_openresty=y
  fi
  if [ "${is_openresty}" = n ] \
    && ! "${web_install_dir}/sbin/nginx" -V 2>&1 | grep -Eq 'lua-nginx-module|ngx_http_lua_module'; then
    echo "${CFAILURE}Nginx was not compiled with lua-nginx-module!${CEND}"
    echo "${CWARNING}Run ./upgrade.sh --nginx to rebuild it with the Lua module.${CEND}"
    return 1
  fi

  # Upstream's detect_web_server() only knows the default LNMP paths. A custom
  # prefix would make it fail after the source has been copied, so warn early.
  case "${web_install_dir}" in
    /usr/local/nginx|/usr/local/tengine|/usr/local/openresty/nginx) ;;
    *)
      echo "${CWARNING}VeryNginx upstream installer auto-detects only the default${CEND}"
      echo "${CWARNING}LNMP web paths (/usr/local/nginx, /usr/local/tengine,${CEND}"
      echo "${CWARNING}/usr/local/openresty/nginx). Current path: ${web_install_dir}${CEND}"
      ;;
  esac

  return 0
}

_verynginx_validate_source() {
  local src_dir=$1
  [ -f "${src_dir}/install-lnmp.sh" ] || {
    echo "${CFAILURE}VeryNginx install-lnmp.sh not found in ${src_dir}${CEND}" >&2
    return 1
  }
  [ -f "${src_dir}/verynginx/configs/config.default.json" ] || {
    echo "${CFAILURE}VeryNginx config template not found in ${src_dir}${CEND}" >&2
    return 1
  }
  [ -f "${src_dir}/verynginx/on_access.lua" ] || {
    echo "${CFAILURE}VeryNginx runtime files not found in ${src_dir}${CEND}" >&2
    return 1
  }
  return 0
}

_verynginx_source_dir() {
  local base bundled
  base="${current_dir:-$(cd "${_verynginx_script_dir}/.." && pwd)}"

  if [ -n "${verynginx_src_dir}" ]; then
    _verynginx_validate_source "${verynginx_src_dir}" || return 1
    printf '%s\n' "${verynginx_src_dir}"
    return 0
  fi

  bundled="${base}/VeryNginx"
  if ! _verynginx_validate_source "${bundled}"; then
    echo "${CWARNING}VeryNginx is bundled with lnmp; restore ${bundled} or set VERYNGINX_SRC_DIR.${CEND}" >&2
    return 1
  fi
  printf '%s\n' "${bundled}"
}

_verynginx_random_password() {
  local password=""
  if command -v openssl >/dev/null 2>&1; then
    password=$(openssl rand -base64 18 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 12)
  fi
  if [ -z "${password}" ]; then
    password=$(dd if=/dev/urandom bs=18 count=1 2>/dev/null | base64 | tr -dc 'A-Za-z0-9' | head -c 12)
  fi
  # Never fall back to a predictable value such as a timestamp: a weak admin
  # password is worse than a failed install that the operator can retry with
  # VN_ADMIN_PASSWORD set explicitly.
  if [ "${#password}" -lt 12 ]; then
    return 1
  fi
  printf '%s\n' "${password}"
}

_verynginx_config_has_hash() {
  python3 - "$1" <<'PYEOF'
import json
import sys

try:
    with open(sys.argv[1], encoding='utf-8') as handle:
        config = json.load(handle)
except Exception:
    sys.exit(1)
admin = config.get('admin') or [{}]
sys.exit(0 if admin[0].get('password_hash') else 1)
PYEOF
}

# Seed config.json before upstream runs. Upstream's setup_admin_password()
# skips the prompt when password_hash is already present, which also makes
# non-interactive installs deterministic.
_verynginx_prepare_admin() {
  local src_dir=$1 cfg_dir cfg password generated
  cfg_dir="${verynginx_install_dir}/configs"
  mkdir -p "${cfg_dir}" || return 1
  cfg="${cfg_dir}/config.json"

  if [ ! -f "${cfg}" ]; then
    cp "${src_dir}/verynginx/configs/config.default.json" "${cfg}" || return 1
  fi

  if _verynginx_config_has_hash "${cfg}"; then
    echo "${CMSG}VeryNginx admin password already configured; keeping it.${CEND}"
    return 0
  fi

  password="${VN_ADMIN_PASSWORD:-}"
  generated=n
  if [ -z "${password}" ] && [ -t 0 ]; then
    local entered
    read -rsp "VeryNginx admin password (min 6 chars, empty for random): " entered
    echo
    if [ -n "${entered}" ]; then
      password="${entered}"
    else
      generated=y
    fi
  elif [ -z "${password}" ]; then
    generated=y
  fi

  if [ "${generated}" = y ] || [ -z "${password}" ]; then
    if ! password=$(_verynginx_random_password); then
      echo "${CFAILURE}Failed to generate a random VeryNginx admin password; set VN_ADMIN_PASSWORD and retry.${CEND}"
      return 1
    fi
    generated=y
  fi
  if [ "${#password}" -lt 6 ]; then
    echo "${CFAILURE}VeryNginx admin password must be at least 6 characters.${CEND}"
    return 1
  fi

  if ! VN_ADMIN_PASSWORD="${password}" VN_CONFIG="${cfg}" VN_USER="verynginx" \
    python3 "${verynginx_tool_py}" seed-admin; then
    echo "${CFAILURE}Failed to seed the VeryNginx admin password.${CEND}"
    return 1
  fi

  if [ "${generated}" = y ]; then
    echo "${CSUCCESS}Generated VeryNginx admin password: ${password}${CEND}"
    echo "${CWARNING}Save this password now; it is not printed again.${CEND}"
  else
    echo "${CSUCCESS}VeryNginx admin password set.${CEND}"
  fi
  return 0
}

_verynginx_has_legacy_lua_waf() {
  local conf
  _verynginx_resolve_web_dir || return 1
  conf="${web_install_dir}/conf/nginx.conf"
  [ -f "${conf}" ] && grep -q 'include waf.conf;' "${conf}"
}

_verynginx_disable_legacy_lua_waf() {
  local conf
  _verynginx_resolve_web_dir || return 0
  conf="${web_install_dir}/conf/nginx.conf"
  [ -f "${conf}" ] || return 0
  sed -i '/include waf.conf;/d' "${conf}"
}

_verynginx_remove_legacy_lua_waf_files() {
  _verynginx_resolve_web_dir || return 0
  rm -rf "${web_install_dir}/conf/waf" "${web_install_dir}/conf/waf.conf"
}

_verynginx_remove_legacy_lua_waf() {
  local conf
  _verynginx_resolve_web_dir || return 0
  conf="${web_install_dir}/conf/nginx.conf"
  if [ -f "${conf}" ] && grep -q 'include waf.conf;' "${conf}"; then
    echo "${CMSG}Detected legacy ngx_lua_waf, removing it...${CEND}"
    _verynginx_disable_legacy_lua_waf || return 1
    _verynginx_remove_legacy_lua_waf_files || return 1
    echo "${CMSG}Legacy ngx_lua_waf removed.${CEND}"
  fi
}

_verynginx_remove_firewall_helper() {
  local conf web_user="" helper_present=n
  if [ -e "${verynginx_systemd_dir}/firewall-helper.service" ] \
    || [ -e "${verynginx_systemd_dir}/firewall-helper.socket" ] \
    || [ -L "${verynginx_systemd_dir}/multi-user.target.wants/firewall-helper.service" ] \
    || [ -L "${verynginx_systemd_dir}/sockets.target.wants/firewall-helper.socket" ] \
    || [ -e "${verynginx_helper_bin}" ] \
    || [ -d "${verynginx_runtime_dir}" ]; then
    helper_present=y
  fi
  if command -v "${verynginx_systemctl}" >/dev/null 2>&1; then
    "${verynginx_systemctl}" stop firewall-helper.socket 2>/dev/null || true
    "${verynginx_systemctl}" stop firewall-helper.service 2>/dev/null || true
    "${verynginx_systemctl}" disable firewall-helper.socket 2>/dev/null || true
    "${verynginx_systemctl}" disable firewall-helper.service 2>/dev/null || true
  fi
  rm -f "${verynginx_systemd_dir}/firewall-helper.service" \
    "${verynginx_systemd_dir}/firewall-helper.socket" \
    "${verynginx_systemd_dir}/multi-user.target.wants/firewall-helper.service" \
    "${verynginx_systemd_dir}/sockets.target.wants/firewall-helper.socket"
  if command -v "${verynginx_systemctl}" >/dev/null 2>&1; then
    "${verynginx_systemctl}" daemon-reload 2>/dev/null || true
    "${verynginx_systemctl}" reset-failed firewall-helper.service 2>/dev/null || true
  fi
  rm -f "${verynginx_helper_bin}"
  rm -rf "${verynginx_runtime_dir}"

  # Upstream creates the dedicated verynginx system user/group and adds the
  # nginx worker user to that group for socket access only when installing
  # the Firewall Helper. Skip account cleanup when no helper artifact was
  # present, so a pre-existing unrelated verynginx account is left alone.
  [ "${helper_present}" = y ] || return 0
  conf=$(_verynginx_nginx_conf 2>/dev/null) || conf=""
  if [ -n "${conf}" ] && [ -f "${conf}" ]; then
    web_user=$(awk '/^[ \t]*user[ \t]+/ { print $2; exit }' "${conf}" | tr -d ';')
  fi
  if "${verynginx_getent}" group verynginx >/dev/null 2>&1; then
    if [ -n "${web_user}" ] && "${verynginx_id}" "${web_user}" >/dev/null 2>&1; then
      if "${verynginx_id}" -nG "${web_user}" 2>/dev/null | tr ' ' '\n' | grep -qx 'verynginx'; then
        if command -v "${verynginx_gpasswd}" >/dev/null 2>&1; then
          "${verynginx_gpasswd}" -d "${web_user}" verynginx >/dev/null 2>&1 \
            || echo "${CWARNING}Could not remove ${web_user} from verynginx group.${CEND}"
        fi
      fi
    fi
  fi
  if "${verynginx_getent}" passwd verynginx >/dev/null 2>&1; then
    if command -v "${verynginx_userdel}" >/dev/null 2>&1; then
      "${verynginx_userdel}" verynginx >/dev/null 2>&1 \
        || echo "${CWARNING}Could not remove verynginx user; remove it manually.${CEND}"
    fi
  fi
  if "${verynginx_getent}" group verynginx >/dev/null 2>&1; then
    if command -v "${verynginx_groupdel}" >/dev/null 2>&1; then
      "${verynginx_groupdel}" verynginx >/dev/null 2>&1 \
        || echo "${CWARNING}Could not remove verynginx group; remove it manually.${CEND}"
    fi
  fi
}

# The answer stream in install_verynginx() is positional: the first y
# answers the nginx.conf patch prompt, the second answers the Firewall Helper
# prompt from the explicit switch. If upstream adds, removes or renames either
# prompt, the answers would land on the wrong question. Detect that before
# invoking.
_verynginx_upstream_prompts_changed() {
  local script=$1
  grep -q 'confirm "Patch nginx.conf to enable VeryNginx?"' "${script}" || return 0
  grep -q 'confirm "Install Firewall Helper for kernel IP blocking?"' "${script}" || return 0
  return 1
}

_verynginx_print_summary() {
  echo
  echo "${CSUCCESS}VeryNginx installed at ${verynginx_install_dir}${CEND}"
  echo "  Dashboard: http://<your-ip>/verynginx/"
  echo "  Upgrade:   ${verynginx_install_dir}/tools/upgrade.sh"
  echo
  echo "${CMSG}Existing server blocks in nginx.conf and one-level includes were patched.${CEND}"
  echo "${CWARNING}Vhosts from nested includes or manual includes still need the *by_lua_file hooks.${CEND}"
}

# Every server{} block that references any VeryNginx hook must carry all three
# hooks (rewrite/access/log) for that prefix: flags counted across different
# files could otherwise mask a half-patched site.
_verynginx_verify_vhost_hooks() {
  local nginx_conf=$1 vn_dir=$2 f
  local files=()
  while IFS= read -r f; do
    [ -n "${f}" ] && files+=("${f}")
  done < <(_verynginx_list_config_files "${nginx_conf}")
  if [ "${#files[@]}" -eq 0 ] || ! command -v python3 >/dev/null 2>&1 \
    || ! python3 - "${vn_dir}" "${files[@]}" <<'PYEOF'
import re
import sys

vn_dir = sys.argv[1].rstrip('/')


def strip_comments(text):
    out = []
    for line in text.splitlines():
        quote = None
        for i, ch in enumerate(line):
            if quote:
                if ch == quote:
                    quote = None
            elif ch in '"\'':
                quote = ch
            elif ch == '#':
                line = line[:i]
                break
        out.append(line)
    return '\n'.join(out)


def server_blocks(text):
    for m in re.finditer(r'(?<![A-Za-z0-9_])server\s*\{', text):
        start = text.index('{', m.start())
        depth = 0
        for i in range(start, len(text)):
            if text[i] == '{':
                depth += 1
            elif text[i] == '}':
                depth -= 1
                if depth == 0:
                    yield text[start + 1:i]
                    break


def hook_re(directive, lua):
    return re.compile(
        r'(?<![A-Za-z0-9_])' + directive + r'\s+"?'
        + re.escape(vn_dir) + r'/' + re.escape(lua) + r'"?\s*;'
    )


r_re = hook_re('rewrite_by_lua_file', 'on_rewrite.lua')
a_re = hook_re('access_by_lua_file', 'on_access.lua')
l_re = hook_re('log_by_lua_file', 'on_log.lua')
complete = 0
incomplete = 0
for path in sys.argv[2:]:
    try:
        with open(path, encoding='utf-8', errors='replace') as fh:
            text = strip_comments(fh.read())
    except OSError:
        continue
    for block in server_blocks(text):
        flags = (bool(r_re.search(block)), bool(a_re.search(block)), bool(l_re.search(block)))
        if any(flags):
            if all(flags):
                complete += 1
            else:
                incomplete += 1
sys.exit(0 if complete > 0 and incomplete == 0 else 1)
PYEOF
  then
    echo "${CFAILURE}VeryNginx vhost hooks are missing or incomplete in a server block.${CEND}"
    echo "${CWARNING}Every hooked server block needs rewrite/access/log *_by_lua_file hooks for ${vn_dir}.${CEND}"
    return 1
  fi
  return 0
}

_verynginx_lua_dep_roots() {
  local nginx_conf=$1 f value seg root
  if [ -n "${verynginx_lua_roots:-}" ]; then
    for root in ${verynginx_lua_roots}; do
      printf '%s\n' "${root}"
    done
    return 0
  fi
  printf '%s\n' \
    "${web_install_dir}/lualib" \
    "${web_install_dir}/../lualib" \
    "/usr/local/share/lua/5.1" \
    "/usr/local/lib/lua/5.1" \
    "/usr/share/lua/5.1" \
    "/usr/lib/lua/5.1"
  for root in /usr/local/share/luajit-2.1.* /usr/local/openresty/lualib; do
    [ -d "${root}" ] && printf '%s\n' "${root}"
  done
  while IFS= read -r f; do
    [ -n "${f}" ] || continue
    while IFS= read -r value; do
      local old_ifs=$IFS
      IFS=';'
      for seg in ${value}; do
        root=${seg%%\?*}
        root=${root%/}
        [ -n "${root}" ] && printf '%s\n' "${root}"
      done
      IFS=${old_ifs}
    done < <(sed -n 's/^[[:space:]]*lua_package_path[[:space:]]*"\([^"]*\)".*/\1/p' "${f}" 2>/dev/null)
  done < <(_verynginx_list_config_files "${nginx_conf}")
}

_verynginx_lua_has_module() {
  local module=$1 nginx_conf=$2 root rel
  while IFS= read -r root; do
    [ -n "${root}" ] || continue
    for rel in "resty/${module}.lua" "resty/${module}/init.lua" "resty/${module}.so"; do
      [ -f "${root}/${rel}" ] && return 0
    done
  done < <(_verynginx_lua_dep_roots "${nginx_conf}" | sort -u)
  return 1
}

_verynginx_verify_lua_deps() {
  local nginx_conf=$1 rc=0
  _verynginx_lua_has_module core "${nginx_conf}" || {
    echo "${CFAILURE}Lua dependency lua-resty-core is not installed or not discoverable.${CEND}"
    echo "${CWARNING}VeryNginx needs resty.core for ngx.re.* regex matching.${CEND}"
    rc=1
  }
  _verynginx_lua_has_module lrucache "${nginx_conf}" || {
    echo "${CFAILURE}Lua dependency lua-resty-lrucache is not installed or not discoverable.${CEND}"
    echo "${CWARNING}VeryNginx needs resty.lrucache for rewrite/rule caches.${CEND}"
    rc=1
  }
  return "${rc}"
}

_verynginx_firewall_helper_artifact_present() {
  local path
  while IFS= read -r path; do
    [ -n "${path}" ] || continue
    if [ -e "${path}" ] || [ -L "${path}" ]; then
      return 0
    fi
  done < <(_verynginx_helper_artifact_paths)
  return 1
}

# Exit 0 when the installed config declares kernel IP blocking as
# enabled+enforce (i.e. the helper is required for the stated policy).
# Any parse/prefix problem is treated as "not required" so this check never
# turns an unrelated config issue into a helper failure.
_verynginx_helper_required_by_config() {
  local vn_dir cfg
  vn_dir=$(get_verynginx_dir 2>/dev/null) || return 1
  cfg="${vn_dir}/configs/config.json"
  [ -f "${cfg}" ] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  python3 - "${cfg}" <<'PYEOF'
import json
import sys

try:
    with open(sys.argv[1], encoding='utf-8') as handle:
        cfg = json.load(handle)
except Exception:
    sys.exit(1)
kb = cfg.get('kernel_ip_blocking') or {}
if kb.get('enabled') is True and (kb.get('mode') or 'observe') == 'enforce':
    sys.exit(0)
sys.exit(1)
PYEOF
}

_verynginx_verify_firewall_helper() {
  local mode=${1:-y} rc=0
  local socket_path="${verynginx_runtime_dir%/}/firewall-helper.sock"
  case "${mode}" in
    y|n) ;;
    *)
      echo "${CFAILURE}Unknown Firewall Helper verification mode: ${mode}${CEND}"
      return 1
      ;;
  esac
  if [ "${mode}" = n ]; then
    if _verynginx_firewall_helper_artifact_present; then
      echo "${CFAILURE}Firewall Helper is disabled but helper artifacts are present.${CEND}"
      return 1
    fi
    if _verynginx_helper_required_by_config; then
      echo "${CFAILURE}Firewall Helper is disabled but kernel_ip_blocking is enabled in enforce mode; traffic is NOT being blocked.${CEND}"
      return 1
    fi
    echo "${CMSG}Firewall Helper disabled by explicit switch; verified no helper artifacts.${CEND}"
    return 0
  fi
  if ! _verynginx_firewall_helper_artifact_present; then
    if _verynginx_helper_required_by_config; then
      echo "${CFAILURE}Firewall Helper is missing but kernel_ip_blocking is enabled in enforce mode; traffic is NOT being blocked.${CEND}"
      return 1
    fi
    echo "${CWARNING}Firewall Helper is not installed (kernel IP blocking unavailable); WAF remains active.${CEND}"
    return 0
  fi
  [ -x "${verynginx_helper_bin}" ] || {
    echo "${CFAILURE}Firewall Helper binary is missing or not executable: ${verynginx_helper_bin}${CEND}"
    rc=1
  }
  if command -v "${verynginx_systemctl}" >/dev/null 2>&1 \
    && [ -d "${verynginx_systemd_dir}" ]; then
    [ -f "${verynginx_systemd_dir}/firewall-helper.service" ] || {
      echo "${CFAILURE}firewall-helper.service unit is missing.${CEND}"
      rc=1
    }
    [ -f "${verynginx_systemd_dir}/firewall-helper.socket" ] || {
      echo "${CFAILURE}firewall-helper.socket unit is missing.${CEND}"
      rc=1
    }
    [ -e "${verynginx_systemd_dir}/multi-user.target.wants/firewall-helper.service" ] || {
      echo "${CFAILURE}firewall-helper.service enable symlink is missing.${CEND}"
      rc=1
    }
    [ -e "${verynginx_systemd_dir}/sockets.target.wants/firewall-helper.socket" ] || {
      echo "${CFAILURE}firewall-helper.socket enable symlink is missing.${CEND}"
      rc=1
    }
  fi
  [ -S "${socket_path}" ] || {
    echo "${CFAILURE}Firewall Helper socket is missing or not a socket: ${socket_path}${CEND}"
    rc=1
  }
  return "${rc}"
}

_verynginx_reload_nginx() {
  local svc=nginx
  if command -v svc_reload >/dev/null 2>&1 && svc_reload "${svc}"; then
    return 0
  fi
  if [ -x "${web_install_dir}/sbin/nginx" ] \
    && "${web_install_dir}/sbin/nginx" -s reload >/dev/null 2>&1; then
    return 0
  fi
  echo "${CFAILURE}nginx reload failed after VeryNginx installation.${CEND}"
  return 1
}

_verynginx_verify_install() {
  local nginx_conf=$1 vn_dir=$2 helper_mode=${3:-y} rc=0
  verynginx_is_installed || {
    echo "${CFAILURE}VeryNginx installation verification failed: prefix/runtime files missing.${CEND}"
    rc=1
  }
  verynginx_is_enabled || {
    echo "${CFAILURE}VeryNginx installation verification failed: lua_shared_dict injection missing.${CEND}"
    rc=1
  }
  _verynginx_verify_vhost_hooks "${nginx_conf}" "${vn_dir}" || rc=1
  _verynginx_verify_lua_deps "${nginx_conf}" || rc=1
  _verynginx_verify_firewall_helper "${helper_mode}" || rc=1
  [ "${rc}" -eq 0 ] || return 1
  _verynginx_reload_nginx || return 1
  return 0
}

# Render the server-level VeryNginx block for a new vhost by reading the
# upstream in_server_block.conf. Using the installed template keeps a new
# vhost in sync with the VeryNginx version actually installed instead of
# duplicating the block here. The "location /" fallback is dropped because
# LNMP vhosts define their own root and location /.
verynginx_tls_fingerprint_include() {
  local vn_dir=${1%/}
  [ -n "${vn_dir}" ] || return 1
  [ -f "${vn_dir}/nginx_conf/tls-fingerprint.conf" ] || return 1
  printf 'include %s/nginx_conf/tls-fingerprint.conf;\n' "${vn_dir}"
}

verynginx_vhost_hooks() {
  local vn_dir=${1%/} template hooks
  [ -n "${vn_dir}" ] || return 1
  template="${vn_dir}/nginx_conf/in_server_block.conf"
  if [ -f "${template}" ]; then
    if ! command -v python3 >/dev/null 2>&1; then
      echo "${CFAILURE}python3 is required to render VeryNginx vhost hooks from ${template}.${CEND}" >&2
      return 1
    fi
    hooks=$(python3 - "${template}" "${vn_dir}" <<'PYEOF'
import re
import sys

template, vn_dir = sys.argv[1], sys.argv[2].rstrip('/')
with open(template, encoding='utf-8') as handle:
    text = handle.read()
text = text.replace('/opt/verynginx', vn_dir)


def drop_top_level_location_root(source):
    lines = source.splitlines(keepends=True)
    out = []
    root_re = re.compile(r'^location[ \t]+/[ \t]*\{')
    i = 0
    while i < len(lines):
        if not root_re.match(lines[i]):
            out.append(lines[i])
            i += 1
            continue
        depth = 0
        started = False
        quote = None
        comment = False
        j = i
        closed = False
        while j < len(lines):
            line = lines[j]
            k = 0
            while k < len(line):
                ch = line[k]
                if comment:
                    if ch == '\n':
                        comment = False
                    k += 1
                    continue
                if quote is not None:
                    if ch == '\\':
                        k += 2
                        continue
                    if ch == quote:
                        quote = None
                    k += 1
                    continue
                if ch == '#':
                    comment = True
                    k += 1
                    continue
                if ch in ('"', "'"):
                    quote = ch
                    k += 1
                    continue
                if ch == '{':
                    depth += 1
                    started = True
                elif ch == '}':
                    depth -= 1
                    if started and depth == 0:
                        closed = True
                        break
                k += 1
            j += 1
            if closed:
                break
        if not closed:
            # Unbalanced input: keep it verbatim so the caller can fail
            # validation instead of silently swallowing the rest of the file.
            out.append(lines[i])
            i += 1
            continue
        i = j
    return ''.join(out)


# Drop the top-level location / fallback (including any nested blocks) only;
# the @vn_proxy / dashboard locations that follow stay.
text = drop_top_level_location_root(text)
lines = []
for line in text.splitlines():
    stripped = line.strip()
    if not stripped or stripped.startswith('#'):
        continue
    lines.append('  ' + stripped)
print('\n'.join(lines))
PYEOF
) || {
      echo "${CFAILURE}Failed to render VeryNginx vhost hooks from ${template}.${CEND}" >&2
      return 1
    }
    if [ -z "${hooks}" ] || ! printf '%s\n' "${hooks}" | grep -q '_by_lua_file'; then
      echo "${CFAILURE}VeryNginx vhost hook template produced no usable hooks: ${template}.${CEND}" >&2
      return 1
    fi
    printf '%s\n' "${hooks}"
    return 0
  fi
  cat <<EOF
  set \$vn_proxy_scheme "http";
  set \$vn_proxy_host \$host;
  set \$vn_proxy_port "80";
  set \$vn_proxy_sni '';
  set \$vn_proxy_peer '';
  set \$vn_proxy_upstream '';
  set \$vn_proxy_node '';
  set \$vn_in_exec '';
  set \$vn_static_root '';
  set \$vn_static_expires 'epoch';
  rewrite_by_lua_file ${vn_dir}/on_rewrite.lua;
  access_by_lua_file ${vn_dir}/on_access.lua;
  log_by_lua_file ${vn_dir}/on_log.lua;
  location @vn_proxy {
    proxy_http_version 1.1;
    proxy_set_header Host \$vn_proxy_host;
    proxy_set_header X-Request-Id \$request_id;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$connection_upgrade;
    proxy_ssl_name \$vn_proxy_sni;
    proxy_ssl_server_name on;
    proxy_pass \$vn_proxy_scheme://vn_dynamic_upstream;
  }
  location @vn_proxy_ws {
    proxy_http_version 1.1;
    proxy_set_header Host \$vn_proxy_host;
    proxy_set_header X-Request-Id \$request_id;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$connection_upgrade;
    proxy_ssl_name \$vn_proxy_sni;
    proxy_ssl_server_name on;
    # Long-lived: keep idle WebSocket connections open.
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
    proxy_pass \$vn_proxy_scheme://vn_dynamic_upstream;
  }
  location /verynginx/static/ {
    alias ${vn_dir}/dashboard/;
    expires epoch;
  }
  location /verynginx/ {
  }
EOF
}

_verynginx_nginx_web_user() {
  local conf=$1
  [ -f "${conf}" ] || return 0
  awk '/^[ \t]*user[ \t]+/ { print $2; exit }' "${conf}" | tr -d ';'
}

# List the main nginx.conf plus every literal/glob include it directly names.
# This mirrors upstream install-lnmp.sh's collect_files() scope (one include
# level): those are exactly the configuration files it can rewrite.
_verynginx_list_config_files() {
  local nginx_conf=$1
  python3 - "${nginx_conf}" <<'PYEOF'
import glob
import os
import re
import sys

nginx_conf = sys.argv[1]
seen = set()
files = []


def add(path):
    if not os.path.isfile(path):
        return
    real = os.path.realpath(path)
    if real in seen:
        return
    seen.add(real)
    files.append(path)


add(nginx_conf)
try:
    with open(nginx_conf, encoding='utf-8') as handle:
        text = handle.read()
except OSError:
    print(nginx_conf)
    sys.exit(0)
text = re.sub(r'(?m)#.*$', '', text)
base = os.path.dirname(nginx_conf) or '.'
for match in re.finditer(r'^[ \t]*include[ \t]+([^;]+);', text, re.M):
    inc = match.group(1).strip().strip('"\'')
    if not inc:
        continue
    if not os.path.isabs(inc):
        inc = os.path.join(base, inc)
    for expanded in sorted(glob.glob(inc)):
        add(expanded)
for path in files:
    print(path)
PYEOF
}

_verynginx_snapshot_configs() {
  local nginx_conf=$1 snap_dir=$2 f saved idx=0
  mkdir -p "${snap_dir}/files" || return 1
  : > "${snap_dir}/config-files.manifest" || return 1
  while IFS= read -r f; do
    [ -n "${f}" ] || continue
    idx=$((idx + 1))
    saved="${snap_dir}/files/${idx}"
    if ! cp -a -- "${f}" "${saved}"; then
      echo "${CFAILURE}Failed to snapshot ${f}.${CEND}"
      return 1
    fi
    printf '%s\t%s\n' "${f}" "${saved}" >> "${snap_dir}/config-files.manifest"
  done < <(_verynginx_list_config_files "${nginx_conf}")
  if [ "${idx}" -eq 0 ]; then
    echo "${CFAILURE}No nginx configuration files were snapshotted.${CEND}"
    return 1
  fi
  if [ -f "${nginx_conf}.vn_lpp" ]; then
    cp -a -- "${nginx_conf}.vn_lpp" "${snap_dir}/vn_lpp" || return 1
    printf 'y\n' > "${snap_dir}/vn_lpp.existed"
  else
    printf 'n\n' > "${snap_dir}/vn_lpp.existed"
  fi
  return 0
}

_verynginx_restore_configs() {
  local nginx_conf=$1 snap_dir=$2 orig saved rc=0 count=0
  [ -f "${snap_dir}/config-files.manifest" ] || return 1
  while IFS=$'\t' read -r orig saved; do
    [ -n "${orig}" ] || continue
    count=$((count + 1))
    if [ ! -e "${saved}" ] && [ ! -L "${saved}" ]; then
      echo "${CFAILURE}Snapshot copy missing for ${orig}.${CEND}"
      rc=1
      continue
    fi
    mkdir -p "$(dirname "${orig}")" || { rc=1; continue; }
    cp -a -- "${saved}" "${orig}" || rc=1
  done < "${snap_dir}/config-files.manifest"
  [ "${count}" -gt 0 ] || rc=1
  if [ "$(cat "${snap_dir}/vn_lpp.existed" 2>/dev/null)" = y ]; then
    cp -a -- "${snap_dir}/vn_lpp" "${nginx_conf}.vn_lpp" || rc=1
  else
    rm -f -- "${nginx_conf}.vn_lpp"
  fi
  return "${rc}"
}

_verynginx_helper_artifact_paths() {
  printf '%s\n' \
    "${verynginx_systemd_dir}/firewall-helper.service" \
    "${verynginx_systemd_dir}/firewall-helper.socket" \
    "${verynginx_systemd_dir}/multi-user.target.wants/firewall-helper.service" \
    "${verynginx_systemd_dir}/sockets.target.wants/firewall-helper.socket" \
    "${verynginx_helper_bin}" \
    "${verynginx_runtime_dir}"
}

_verynginx_snapshot_helper_state() {
  local snap_dir=$1 nginx_conf=$2 helper_dir path saved idx=0 present=n web_user
  helper_dir="${snap_dir}/helper"
  mkdir -p "${helper_dir}/artifacts" || return 1
  : > "${helper_dir}/artifact-manifest" || return 1
  : > "${helper_dir}/managed-paths" || return 1
  while IFS= read -r path; do
    [ -n "${path}" ] || continue
    printf '%s\n' "${path}" >> "${helper_dir}/managed-paths"
    if [ -e "${path}" ] || [ -L "${path}" ]; then
      present=y
      idx=$((idx + 1))
      saved="${helper_dir}/artifacts/${idx}"
      cp -a -- "${path}" "${saved}" || return 1
      printf '%s\t%s\n' "${path}" "${saved}" >> "${helper_dir}/artifact-manifest"
    fi
  done < <(_verynginx_helper_artifact_paths)
  printf '%s\n' "${present}" > "${helper_dir}/helper-present"
  if "${verynginx_getent}" group verynginx >/dev/null 2>&1; then
    printf 'y\n' > "${helper_dir}/group-existed"
  else
    printf 'n\n' > "${helper_dir}/group-existed"
  fi
  if "${verynginx_getent}" passwd verynginx >/dev/null 2>&1; then
    printf 'y\n' > "${helper_dir}/user-existed"
  else
    printf 'n\n' > "${helper_dir}/user-existed"
  fi
  web_user=$(_verynginx_nginx_web_user "${nginx_conf}")
  printf '%s\n' "${web_user}" > "${helper_dir}/web-user"
  if [ -n "${web_user}" ] && "${verynginx_id}" "${web_user}" >/dev/null 2>&1 \
    && "${verynginx_id}" -nG "${web_user}" 2>/dev/null | tr ' ' '\n' | grep -qx 'verynginx'; then
    printf 'y\n' > "${helper_dir}/member-existed"
  else
    printf 'n\n' > "${helper_dir}/member-existed"
  fi
  return 0
}

_verynginx_rollback_helper_state() {
  local snap_dir=$1 helper_dir present path saved rc=0
  local web_user group_existed user_existed member_existed
  helper_dir="${snap_dir}/helper"
  [ -d "${helper_dir}" ] || return 0
  present=$(cat "${helper_dir}/helper-present" 2>/dev/null || printf 'n')
  if [ "${present}" != y ] && command -v "${verynginx_systemctl}" >/dev/null 2>&1; then
    "${verynginx_systemctl}" stop firewall-helper.socket >/dev/null 2>&1 || true
    "${verynginx_systemctl}" stop firewall-helper.service >/dev/null 2>&1 || true
    "${verynginx_systemctl}" disable firewall-helper.socket >/dev/null 2>&1 || true
    "${verynginx_systemctl}" disable firewall-helper.service >/dev/null 2>&1 || true
  fi
  if [ -f "${helper_dir}/managed-paths" ]; then
    while IFS= read -r path; do
      [ -n "${path}" ] || continue
      saved=$(awk -F '\t' -v p="${path}" '$1 == p { print $2; exit }' "${helper_dir}/artifact-manifest" 2>/dev/null)
      # A pre-existing live runtime dir holds the active helper's unix socket
      # inode; rm+cp would orphan listeners and break a still-running helper.
      if [ "${path}" = "${verynginx_runtime_dir}" ] && [ -n "${saved}" ]; then
        continue
      fi
      rm -rf -- "${path}" || rc=1
      if [ -n "${saved}" ]; then
        mkdir -p "$(dirname "${path}")" || { rc=1; continue; }
        cp -a -- "${saved}" "${path}" || rc=1
      fi
    done < "${helper_dir}/managed-paths"
  fi
  if command -v "${verynginx_systemctl}" >/dev/null 2>&1; then
    "${verynginx_systemctl}" daemon-reload >/dev/null 2>&1 || true
    if [ "${present}" != y ]; then
      "${verynginx_systemctl}" reset-failed firewall-helper.service >/dev/null 2>&1 || true
    fi
  fi

  web_user=$(cat "${helper_dir}/web-user" 2>/dev/null || true)
  group_existed=$(cat "${helper_dir}/group-existed" 2>/dev/null || printf 'y')
  user_existed=$(cat "${helper_dir}/user-existed" 2>/dev/null || printf 'y')
  member_existed=$(cat "${helper_dir}/member-existed" 2>/dev/null || printf 'y')
  if [ "${member_existed}" = n ] && [ -n "${web_user}" ] \
    && "${verynginx_getent}" group verynginx >/dev/null 2>&1 \
    && "${verynginx_id}" "${web_user}" >/dev/null 2>&1 \
    && "${verynginx_id}" -nG "${web_user}" 2>/dev/null | tr ' ' '\n' | grep -qx 'verynginx'; then
    if command -v "${verynginx_gpasswd}" >/dev/null 2>&1; then
      "${verynginx_gpasswd}" -d "${web_user}" verynginx >/dev/null 2>&1 || rc=1
    fi
  fi
  if [ "${user_existed}" = n ] \
    && "${verynginx_getent}" passwd verynginx >/dev/null 2>&1 \
    && command -v "${verynginx_userdel}" >/dev/null 2>&1; then
    "${verynginx_userdel}" verynginx >/dev/null 2>&1 || rc=1
  fi
  if [ "${group_existed}" = n ] \
    && "${verynginx_getent}" group verynginx >/dev/null 2>&1 \
    && command -v "${verynginx_groupdel}" >/dev/null 2>&1; then
    "${verynginx_groupdel}" verynginx >/dev/null 2>&1 || rc=1
  fi
  return "${rc}"
}

_verynginx_rollback_nginx_conf() {
  local nginx_conf=$1 backup=$2
  if cp -a -- "${backup}" "${nginx_conf}"; then
    echo "${CWARNING}Restored ${nginx_conf} from ${backup}.${CEND}"
    return 0
  fi
  echo "${CFAILURE}Failed to restore ${nginx_conf} from ${backup}; restore it manually.${CEND}"
  return 1
}

# Set to 1 when rollback could not reload nginx back to the old config: in that
# case running workers may still execute code under the failed install prefix.
_VERY_NGINX_KEEP_PREFIX=0

_verynginx_rollback_install() {
  local nginx_conf=$1 backup=$2 snap_dir=$3 rc=0
  _VERY_NGINX_KEEP_PREFIX=0
  if ! _verynginx_restore_configs "${nginx_conf}" "${snap_dir}"; then
    echo "${CFAILURE}Failed to restore all nginx configuration files.${CEND}"
    _verynginx_rollback_nginx_conf "${nginx_conf}" "${backup}" || true
    rc=1
  fi
  if ! _verynginx_rollback_helper_state "${snap_dir}"; then
    echo "${CFAILURE}Failed to fully roll back Firewall Helper state.${CEND}"
    rc=1
  fi
  if [ "${rc}" -eq 0 ] && [ -x "${web_install_dir}/sbin/nginx" ]; then
    if "${web_install_dir}/sbin/nginx" -t >/dev/null 2>&1; then
      # Upstream reloaded nginx mid-install; reload again so workers actually
      # drop the failed VeryNginx config before callers remove its prefix.
      if _verynginx_reload_nginx >/dev/null 2>&1; then
        echo "${CWARNING}Rolled back nginx.conf, included vhosts and Firewall Helper; reloaded nginx.${CEND}"
      else
        echo "${CFAILURE}nginx reload failed after rollback; keeping prefix and snapshot for recovery.${CEND}"
        _VERY_NGINX_KEEP_PREFIX=1
        rc=1
      fi
    else
      echo "${CFAILURE}nginx -t failed after rollback; inspect restored configuration manually.${CEND}"
      rc=1
    fi
  fi
  return "${rc}"
}

# Remove only prefix artifacts created by the failed install. Never touch the
# prefix when rollback itself failed (running workers may still depend on it).
_verynginx_rollback_prefix_artifacts() {
  local prefix_created=$1 rollback_rc=$2 snap=$3 after_list rel rc=0
  [ "${_VERY_NGINX_KEEP_PREFIX:-0}" -ne 1 ] || return 0
  if [ "${prefix_created}" = n ] && [ "${rollback_rc}" -ne 0 ]; then
    return 0
  fi
  if [ "${prefix_created}" = y ]; then
    if [ -d "${verynginx_install_dir}" ]; then
      rm -rf -- "${verynginx_install_dir}" || return 1
    fi
    return 0
  fi
  after_list="${snap}/vn-prefix-files.after"
  [ -f "${snap}/vn-prefix-files.before" ] && [ -d "${verynginx_install_dir}" ] || return 0
  (cd "${verynginx_install_dir}" \
    && find . -mindepth 1 \( -type f -o -type l \) -print | sed 's@^\./@@' | LC_ALL=C sort) \
    > "${after_list}" 2>/dev/null || return 1
  while IFS= read -r rel; do
    [ -n "${rel}" ] || continue
    rm -f -- "${verynginx_install_dir}/${rel}" 2>/dev/null || rc=1
  done < <(LC_ALL=C comm -13 "${snap}/vn-prefix-files.before" "${after_list}")
  return "${rc}"
}

install_verynginx() {
  local helper_answer
  helper_answer=$(_verynginx_normalize_firewall_helper "${verynginx_firewall_helper}") || {
    echo "${CFAILURE}Invalid Firewall Helper setting: ${verynginx_firewall_helper}${CEND}"
    echo "${CWARNING}Use on/off (or y/n); Firewall Helper is enabled by default.${CEND}"
    return 1
  }

  verynginx_check_prereqs || return 1

  # Both files on disk AND nginx.conf activation are required: a failed
  # earlier run may have left on_access.lua/config.json without an active
  # config, and treating that as "already installed" would wedge upgrades.
  if verynginx_is_installed && verynginx_is_enabled; then
    echo "${CWARNING}VeryNginx is already installed at $(get_verynginx_dir).${CEND}"
    echo "${CWARNING}Use ${verynginx_install_dir}/tools/upgrade.sh to upgrade it.${CEND}"
    return 0
  fi

  local src_dir nginx_conf backup snapshot_dir rc legacy_waf=n prefix_created=n rollback_rc=0
  # Validate everything and snapshot every file upstream can rewrite BEFORE
  # changing nginx.conf or removing the legacy WAF, so an early failure leaves
  # the old setup intact.
  src_dir=$(_verynginx_source_dir) || return 1
  _verynginx_validate_source "${src_dir}" || return 1

  nginx_conf=$(_verynginx_nginx_conf) || return 1
  [ -f "${nginx_conf}" ] || {
    echo "${CFAILURE}nginx.conf not found at ${nginx_conf}${CEND}"
    return 1
  }

  # The answer stream is bound to the two prompts in the reviewed upstream
  # install-lnmp.sh:
  #   confirm "Patch nginx.conf to enable VeryNginx?"    -> y
  #   confirm "Install Firewall Helper for kernel IP blocking?" -> helper_answer
  # setup_admin_password() is skipped because the hash is already seeded.
  # Verify the prompts still exist before feeding the answers, so an upstream
  # prompt change fails loudly instead of feeding answers into wrong questions.
  if _verynginx_upstream_prompts_changed "${src_dir}/install-lnmp.sh"; then
    echo "${CFAILURE}Upstream install-lnmp.sh prompts changed; refusing to feed blind answers.${CEND}"
    echo "${CWARNING}Review ${src_dir}/install-lnmp.sh and update include/verynginx.sh.${CEND}"
    return 1
  fi

  backup="${nginx_conf}.lnmp-pre-verynginx.$(date +%Y%m%d%H%M%S)"
  local backup_seq=1
  while [ -e "${backup}" ]; do
    backup="${nginx_conf}.lnmp-pre-verynginx.$(date +%Y%m%d%H%M%S)-${backup_seq}"
    backup_seq=$((backup_seq + 1))
  done
  cp -a -- "${nginx_conf}" "${backup}" || {
    echo "${CFAILURE}Failed to back up ${nginx_conf}.${CEND}"
    return 1
  }
  snapshot_dir="${backup}.files"
  if ! _verynginx_snapshot_configs "${nginx_conf}" "${snapshot_dir}" \
    || ! _verynginx_snapshot_helper_state "${snapshot_dir}" "${nginx_conf}"; then
    echo "${CFAILURE}Failed to snapshot nginx configuration/helper state; nothing changed.${CEND}"
    rm -rf -- "${snapshot_dir}"
    return 1
  fi

  [ -e "${verynginx_install_dir}" ] || prefix_created=y
  if [ "${prefix_created}" = n ] && [ -d "${verynginx_install_dir}" ]; then
    (cd "${verynginx_install_dir}" \
      && find . -mindepth 1 \( -type f -o -type l \) -print | sed 's@^\./@@' | LC_ALL=C sort) \
      > "${snapshot_dir}/vn-prefix-files.before" 2>/dev/null || true
  fi
  if ! _verynginx_prepare_admin "${src_dir}"; then
    if [ "${prefix_created}" = y ]; then
      rm -rf -- "${verynginx_install_dir}"
    fi
    rm -rf -- "${snapshot_dir}"
    return 1
  fi

  # Remove the old include before upstream merges VeryNginx paths into an
  # existing lua_package_path (waf.conf could otherwise become the target),
  # but keep the legacy WAF files until the new install is verified so a
  # rollback can restore them.
  if _verynginx_has_legacy_lua_waf; then
    legacy_waf=y
    echo "${CMSG}Detected legacy ngx_lua_waf, removing it...${CEND}"
    if ! _verynginx_disable_legacy_lua_waf; then
      echo "${CFAILURE}Failed to remove legacy ngx_lua_waf include from ${nginx_conf}.${CEND}"
      rollback_rc=0
      _verynginx_rollback_install "${nginx_conf}" "${backup}" "${snapshot_dir}" || rollback_rc=1
      _verynginx_rollback_prefix_artifacts "${prefix_created}" "${rollback_rc}" "${snapshot_dir}" || rollback_rc=1
      if [ "${rollback_rc}" -eq 0 ]; then
        rm -rf -- "${snapshot_dir}"
      else
        echo "${CWARNING}Rollback snapshot kept at ${snapshot_dir}${CEND}"
      fi
      return 1
    fi
  fi

  if [ "${helper_answer}" = y ]; then
    echo "${CMSG}Firewall Helper enabled (default policy).${CEND}"
  else
    echo "${CMSG}Firewall Helper disabled by explicit switch; kernel IP blocking will be unavailable.${CEND}"
  fi
  printf 'y\n%s\n' "${helper_answer}" \
    | VN_PREFIX="${verynginx_install_dir}" bash "${src_dir}/install-lnmp.sh"
  rc=${PIPESTATUS[1]}
  if [ "${rc}" -ne 0 ]; then
    echo "${CFAILURE}VeryNginx install-lnmp.sh failed (exit ${rc}).${CEND}"
    rollback_rc=0
    _verynginx_rollback_install "${nginx_conf}" "${backup}" "${snapshot_dir}" || rollback_rc=1
    _verynginx_rollback_prefix_artifacts "${prefix_created}" "${rollback_rc}" "${snapshot_dir}" || rollback_rc=1
    if [ "${rollback_rc}" -eq 0 ]; then
      rm -rf -- "${snapshot_dir}"
    else
      echo "${CWARNING}Rollback snapshot kept at ${snapshot_dir}${CEND}"
    fi
    echo "${CWARNING}nginx.conf backup kept at ${backup}${CEND}"
    return 1
  fi

  if ! "${web_install_dir}/sbin/nginx" -t; then
    echo "${CFAILURE}nginx -t failed after VeryNginx install.${CEND}"
    rollback_rc=0
    _verynginx_rollback_install "${nginx_conf}" "${backup}" "${snapshot_dir}" || rollback_rc=1
    _verynginx_rollback_prefix_artifacts "${prefix_created}" "${rollback_rc}" "${snapshot_dir}" || rollback_rc=1
    if [ "${rollback_rc}" -eq 0 ]; then
      rm -rf -- "${snapshot_dir}"
    else
      echo "${CWARNING}Rollback snapshot kept at ${snapshot_dir}${CEND}"
    fi
    echo "${CWARNING}nginx.conf backup: ${backup}${CEND}"
    return 1
  fi
  if ! _verynginx_verify_install "${nginx_conf}" "${verynginx_install_dir}" "${helper_answer}"; then
    echo "${CFAILURE}VeryNginx post-install functional verification failed.${CEND}"
    echo "${CWARNING}Check ${nginx_conf} for lua_shared_dict / *_by_lua_file injections,${CEND}"
    echo "${CWARNING}lua-resty dependencies, reload status and Firewall Helper units/socket.${CEND}"
    rollback_rc=0
    _verynginx_rollback_install "${nginx_conf}" "${backup}" "${snapshot_dir}" || rollback_rc=1
    _verynginx_rollback_prefix_artifacts "${prefix_created}" "${rollback_rc}" "${snapshot_dir}" || rollback_rc=1
    if [ "${rollback_rc}" -eq 0 ]; then
      rm -rf -- "${snapshot_dir}"
    else
      echo "${CWARNING}Rollback snapshot kept at ${snapshot_dir}${CEND}"
    fi
    echo "${CWARNING}nginx.conf backup: ${backup}${CEND}"
    return 1
  fi

  rm -rf -- "${snapshot_dir}"
  if [ "${legacy_waf}" = y ]; then
    _verynginx_remove_legacy_lua_waf_files || true
    echo "${CMSG}Legacy ngx_lua_waf removed.${CEND}"
  fi

  _verynginx_print_summary
  return 0
}

# Copy the user-editable VeryNginx configuration plus release metadata into a
# timestamped snapshot under <backup_dir>/verynginx/. Returns snapshot path.
verynginx_backup_configs() {
  local dest_root=${1:-${backup_dir:-}} vn_dir stamp snap tmp seq=1 rel
  [ -n "${dest_root}" ] || {
    echo "${CFAILURE}VeryNginx backup destination is empty (backup_dir).${CEND}"
    return 1
  }
  vn_dir=$(get_verynginx_dir) || vn_dir=""
  if [ -z "${vn_dir}" ]; then
    echo "${CFAILURE}VeryNginx is installed but its prefix could not be resolved.${CEND}"
    return 1
  fi
  vn_dir=$(_verynginx_safe_prefix "${vn_dir}") || return 1
  [ -d "${vn_dir}/configs" ] || {
    echo "${CFAILURE}VeryNginx configs directory is missing: ${vn_dir}/configs${CEND}"
    return 1
  }

  local dest_base="${dest_root%/}/verynginx"
  mkdir -p "${dest_base}" || return 1
  chmod 700 "${dest_base}" 2>/dev/null || true
  stamp=$(date +%Y%m%d_%H%M%S)
  snap="${dest_base}/${stamp}"
  while [ -e "${snap}" ]; do
    snap="${dest_base}/${stamp}-${seq}"
    seq=$((seq + 1))
  done
  tmp="${dest_base}/.tmp.$$"
  rm -rf "${tmp}"
  mkdir -p "${tmp}/configs" || return 1
  chmod 700 "${tmp}" "${tmp}/configs" 2>/dev/null || true

  for rel in configs/config.json configs/waf-rules.json; do
    if [ ! -f "${vn_dir}/${rel}" ]; then
      echo "${CFAILURE}VeryNginx backup source is missing: ${vn_dir}/${rel}${CEND}"
      rm -rf "${tmp}"
      return 1
    fi
    cp -p -- "${vn_dir}/${rel}" "${tmp}/${rel}" || { rm -rf "${tmp}"; return 1; }
    chmod 600 "${tmp}/${rel}" 2>/dev/null || true
  done
  for rel in VERSION COMMIT; do
    if [ -f "${vn_dir}/${rel}" ]; then
      cp -p -- "${vn_dir}/${rel}" "${tmp}/${rel}" || { rm -rf "${tmp}"; return 1; }
      chmod 600 "${tmp}/${rel}" 2>/dev/null || true
    fi
  done

  if ! mv -- "${tmp}" "${snap}"; then
    rm -rf "${tmp}"
    return 1
  fi
  printf '%s
' "${snap}"
}

# Validate that a web server upgrade (which replaces the binary but keeps
# nginx.conf) left the VeryNginx integration intact. Does not reload nginx.
verynginx_post_upgrade_check() {
  local vn_dir nginx_conf rc=0 f output
  if ! verynginx_is_installed; then
    return 0
  fi
  _verynginx_resolve_web_dir || {
    echo "${CFAILURE}VeryNginx post-upgrade check failed: no web server found.${CEND}"
    return 1
  }
  nginx_conf="${web_install_dir}/conf/nginx.conf"
  vn_dir=$(get_verynginx_dir) || vn_dir=""
  if [ -z "${vn_dir}" ] || [ ! -f "${vn_dir}/on_access.lua" ]; then
    echo "${CFAILURE}VeryNginx config detected but runtime files are missing${vn_dir:+ at ${vn_dir}}.${CEND}"
    echo "${CWARNING}Run ./addons.sh --verynginx -u && ./addons.sh --verynginx -i${CEND}"
    return 1
  fi
  echo "${CMSG}Verifying VeryNginx after web server upgrade (${vn_dir})...${CEND}"

  for f in on_rewrite.lua on_access.lua on_log.lua; do
    [ -f "${vn_dir}/${f}" ] || {
      echo "${CFAILURE}VeryNginx runtime file is missing: ${vn_dir}/${f}${CEND}"
      rc=1
    }
  done
  if ! verynginx_is_enabled; then
    echo "${CFAILURE}VeryNginx nginx.conf injection is missing (lua_shared_dict/init block).${CEND}"
    rc=1
  fi
  _verynginx_verify_vhost_hooks "${nginx_conf}" "${vn_dir}" || rc=1
  _verynginx_verify_lua_deps "${nginx_conf}" || rc=1
  # An upgrade that leaves kernel_ip_blocking in enforce mode with no helper
  # installed would silently stop blocking traffic: run the default (y) helper
  # check unconditionally instead of skipping it when the artifact is absent.
  _verynginx_verify_firewall_helper || rc=1
  if [ "${rc}" -eq 0 ] && [ -x "${web_install_dir}/sbin/nginx" ]; then
    if ! output=$("${web_install_dir}/sbin/nginx" -t 2>&1); then
      echo "${CFAILURE}nginx -t failed after web server upgrade.${CEND}"
      printf '%s\n' "${output}" | tail -n 5
      rc=1
    fi
  fi
  if [ "${rc}" -ne 0 ]; then
    echo "${CWARNING}VeryNginx post-upgrade validation failed; fix the installation before serving traffic.${CEND}"
    echo "${CWARNING}Reinstall with: ./addons.sh --verynginx -u && ./addons.sh --verynginx -i${CEND}"
    return 1
  fi
  echo "${CSUCCESS}VeryNginx still active at ${vn_dir} and nginx -t passed.${CEND}"
  return 0
}

_verynginx_keep_configs() {
  local vn_dir=$1 move_configs keep_dir local_file
  if ! vn_dir=$(_verynginx_safe_prefix "${vn_dir}"); then
    echo "${CFAILURE}Refusing to preserve configs for unsafe prefix: $1${CEND}"
    return 1
  fi
  [ -d "${vn_dir}/configs" ] || return 0

  move_configs=y
  if [ "${quiet_flag:-}" != y ] && [ -t 0 ]; then
    read -e -p "Move ${vn_dir}/configs to a backup directory? (y/n): " move_configs
  fi

  if [ "${move_configs}" = y ]; then
    keep_dir="${vn_dir}_configs_bak_$(date +%Y%m%d%H)"
  else
    keep_dir="${vn_dir}_configs"
  fi
  if [ -e "${keep_dir}" ]; then
    keep_dir="${keep_dir}_$(date +%s)"
  fi

  /bin/mv "${vn_dir}/configs" "${keep_dir}" || {
    echo "${CFAILURE}Failed to preserve ${vn_dir}/configs; aborting removal.${CEND}"
    return 1
  }
  for local_file in VERSION COMMIT; do
    if [ -f "${vn_dir}/${local_file}" ] && ! cp -a -- "${vn_dir}/${local_file}" "${keep_dir}/"; then
      rm -f -- "${keep_dir}/VERSION" "${keep_dir}/COMMIT"
      /bin/mv "${keep_dir}" "${vn_dir}/configs" 2>/dev/null || true
      echo "${CFAILURE}Failed to preserve ${vn_dir}/${local_file}; restored configs directory.${CEND}"
      return 1
    fi
  done
  echo "${CMSG}VeryNginx rules preserved: ${keep_dir}${CEND}"
  return 0
}

# Apply the cleaned nginx configuration to running workers while the VN prefix
# is still on disk. Once this succeeds, later file-removal errors cannot leave
# running nginx pointing at half-deleted lua paths.
_verynginx_apply_cleaned_config() {
  if [ -x "${web_install_dir}/sbin/nginx" ]; then
    if ! "${web_install_dir}/sbin/nginx" -t; then
      echo "${CFAILURE}nginx -t failed after VeryNginx config cleanup.${CEND}"
      echo "${CWARNING}VeryNginx prefix was kept; inspect nginx configuration and reload manually.${CEND}"
      return 1
    fi
    # LNMP installs every web engine (including OpenResty) under the
    # systemd unit/service name "nginx".
    local svc=nginx
    if command -v svc_reload >/dev/null 2>&1; then
      svc_reload "${svc}" || echo "${CWARNING}${svc} reload failed; reload it manually.${CEND}"
    else
      "${web_install_dir}/sbin/nginx" -s reload 2>/dev/null \
        || echo "${CWARNING}${svc} reload failed; reload it manually.${CEND}"
    fi
  fi
  return 0
}

uninstall_verynginx() {
  # Also clean up partial installs: config hooks present while marker files
  # are gone (or vice versa). Only a completely clean system is a no-op.
  local vn_dir nginx_conf
  nginx_conf=$(_verynginx_nginx_conf 2>/dev/null || true)
  if ! verynginx_is_installed && ! verynginx_is_enabled \
    && ! _verynginx_infer_dir >/dev/null 2>&1 \
    && { [ -z "${nginx_conf}" ] || ! grep -Eq '(on_rewrite|on_access|on_log)\.lua' "${nginx_conf}" 2>/dev/null; }; then
    echo "${CWARNING}VeryNginx is not installed.${CEND}"
    return 0
  fi

  vn_dir=$(get_verynginx_dir)
  [ -n "${vn_dir}" ] || vn_dir="${verynginx_install_dir}"
  if ! vn_dir=$(_verynginx_safe_prefix "${vn_dir}"); then
    echo "${CFAILURE}Refusing to uninstall unsafe VeryNginx prefix: ${vn_dir}${CEND}"
    return 1
  fi

  if ! command -v python3 >/dev/null 2>&1 || [ ! -f "${verynginx_tool_py}" ]; then
    echo "${CFAILURE}python3 is required to clean VeryNginx from nginx.conf.${CEND}"
    echo "${CWARNING}Install python3, then retry. Nothing was deleted.${CEND}"
    return 1
  fi

  nginx_conf=$(_verynginx_nginx_conf) || return 1
  python3 "${verynginx_tool_py}" cleanup-nginx-tree "${nginx_conf}" --prefix "${vn_dir}" || {
    echo "${CFAILURE}Failed to clean VeryNginx from ${nginx_conf}.${CEND}"
    return 1
  }
  _verynginx_apply_cleaned_config || return 1

  _verynginx_keep_configs "${vn_dir}" || return 1
  _verynginx_remove_firewall_helper
  if ! rm -rf "${vn_dir}"; then
    echo "${CFAILURE}Failed to remove ${vn_dir}.${CEND}"
    return 1
  fi

  echo "${CSUCCESS}VeryNginx uninstalled successfully.${CEND}"
  return 0
}
