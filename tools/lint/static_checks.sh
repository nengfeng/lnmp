#!/bin/bash
# Static anti-regression checks for the LNMP installer (the exact bug classes
# fixed in v1.7.1). Hard-fails on regressions; reports advisory findings.
# Run: tools/lint/static_checks.sh   (exit 0 = clean)
#
# Admission policy for NEW checks (and for reworking existing ones):
#   1. A check must map to a real incident (a bug that actually shipped) or to
#      a cross-file contract that offline tests cannot express (e.g. "module X
#      is sourced by entry script Y", "guard token Z appears in the function
#      that is protected by lint item N").
#   2. If the property CAN be asserted as behavior, write it as an offline test
#      in tools/test_*.sh / tools/offline/ instead of a text pattern here.
#      Behavioral tests survive refactors; token greps only survive renames.
#   3. Prefer asserting a *contract* (does the file still wire A to B) over
#      snapshotting *implementation* (exact wording, line order, exhaustive
#      file enumerations) — every implementation snapshot becomes a recurring
#      maintenance tax on unrelated changes.
#   4. Classify HARD only when violating it shipped a user-visible break.
#      Everything else is ADVISORY.

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
FILES=$(find . -name '*.sh' -not -path './src/*')
FAIL=0
echo "== 0. shell script line endings [HARD] =="
crlf_bad=0
while IFS= read -r _f; do
  [ -n "$_f" ] || continue
  if grep -qU $'\r' "$_f" 2>/dev/null; then
    echo "  $_f contains carriage return bytes"
    crlf_bad=1
  fi
done < <(find . -name '*.sh' -not -path './src/*' -not -path './VeryNginx/*' -print)
[ "$crlf_bad" -eq 0 ] && echo "  OK"
[ "$crlf_bad" -eq 1 ] && FAIL=1

echo "== 1. bash syntax (bash -n) [HARD] =="
for f in $FILES; do
  bash -n "$f" 2>/dev/null || { echo "  syntax error in $f"; FAIL=1; }
done
echo "  done"

echo "== 2. 'cmd | tee' without PIPESTATUS in file [ADVISORY] =="
# A build/download piped to tee that is never PIPESTATUS-checked silently
# swallows its exit status. Advisory only (some '| tee' are log-only).
REPORT=0
for f in $FILES; do
  if grep -nE '\| *tee' "$f" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*#' >/dev/null 2>&1; then
    if ! grep -q 'PIPESTATUS' "$f"; then
      echo "  $f: '| tee' present but no PIPESTATUS check - verify the pipeline's exit is handled"
      REPORT=1
    fi
  fi
done
[ "$REPORT" -eq 0 ] && echo "  OK"

echo "== 3. _extract_tar calls must be failure-guarded [HARD] =="
XBAD=1
while IFS=: read -r file lnum _; do :; done < <(grep -rnE '_extract_tar +\(' "$FILES" 2>/dev/null)
for f in $FILES; do
  n=0; g=0
  while IFS= read -r body; do
    n=$((n+1))
    echo "$body" | grep -q '||' && g=$((g+1))
  done < <(grep -E '_extract_tar +\(' "$f" 2>/dev/null)
  if [ "$n" -gt 0 ] && [ "$n" -ne "$g" ]; then
    echo "  $f: $((n-g)) unguarded _extract_tar call(s)"
    XBAD=0; FAIL=1
  fi
done
[ "$XBAD" -eq 1 ] && echo "  OK"

echo "== 4. pushd/popd balance per function [ADVISORY] =="
# enter_src_dir intentionally pushd's and leaves the popd to its caller.
awk '
  /^[ \t]*[A-Za-z_][A-Za-z0-9_]*\(\)[ \t]*\{/ {
    if (fn != "" && p > q && name !~ /enter_src_dir/) print "  " FILE " " name " pushd=" p " popd=" q " (leak?)"
    fn = $0; name = $0; p = 0; q = 0
  }
  fn != "" && /pushd/ { p++ }
  fn != "" && /popd/  { q++ }
  END {
    if (fn != "" && p > q && name !~ /enter_src_dir/) print "  " FILE " " name " pushd=" p " popd=" q " (leak?)"
  }
' $FILES
echo "  (advisory only: early-return paths skew the naive per-function count)"

echo "== 5. package names proven absent must not reappear [HARD] =="
# Each of these aborted the ENTIRE dependency stage while it was present, and
# each was verified against the archives (Debian madison / packages.ubuntu.com):
#   libidn12-dev               - shipped by no Debian or Ubuntu release (libidn-dev is)
#   software-properties-common - unused here, and Debian 13 (trixie) dropped it
# Only the package-list assignment lines are inspected, so the explanatory
# comments (which do name these packages) cannot trip the check.
debian_pkgs=$(sed -n '/^installDepsDebian/,/^}/p' include/check_sw.sh | grep -E '^[[:space:]]*(local )?(pkgCommon|pkgExtra)=')
ubuntu_pkgs=$(sed -n '/^installDepsUbuntu/,/^}/p' include/check_sw.sh | grep -E '^[[:space:]]*(local )?(pkgCommon|pkgExtra)=')
absent_ok=1
for n in libidn12-dev software-properties-common; do
  if echo "${debian_pkgs}${ubuntu_pkgs}" | grep -qw -- "$n"; then
    echo "  include/check_sw.sh: '$n' is not shipped by any supported release"
    absent_ok=0
  fi
done
[ "$absent_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 6. entry-point scripts must not end on a bare '&&' compound [HARD] =="
# `test && action` as the script's LAST statement hands the script the status of
# `test`: when the test is false the script exits 1 even though every step before
# it succeeded.  install.sh used to end with
#     [[ "${reboot_flag}" == y ]] && reboot
# so every non-interactive install (CI, Ansible, docker build, `echo n | ...`)
# reported failure while printing the success banner.  Use `if ...; then ...; fi`
# instead.  A trailing '||' is fine: `a || b` returns 0 when a succeeds, and
# `a && { ...; exit 0; } || { ...; exit 1; }` ends on '||' with an explicit exit
# in both branches (tools/test_offline.sh relies on exactly that shape).  Only a
# last statement whose final operator is '&&' leaves the script exposed.
# include/*.sh are sourced libraries, so their last statement is not an exit code.
tail_ok=1
# while read, not `for f in $(find ...)`: filenames with whitespace would be
# split into two bogus paths and the rule would silently pass them (SC2044).
while IFS= read -r f; do
  last=$(grep -vE '^[[:space:]]*(#|$)' "$f" 2>/dev/null | tail -1)
  case "$last" in
    *'&&'*)
      case "$last" in
        *'||'*) : ;;   # ends on '||' - it has its own fallback, not this bug class
        *) echo "  $f: last statement is a '&&' compound - the script exit status becomes that of its left-hand test"
           echo "        $last"
           tail_ok=0 ;;
      esac ;;
  esac
done < <(find . -name '*.sh' -not -path './src/*' -not -path './include/*' -not -path './.workbuddy/*')
[ "$tail_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 7. svc_start must re-verify Type=simple units [HARD] =="
# systemd reports a Type=simple unit as started the moment the process is forked,
# so `systemctl start` returning 0 says nothing about whether the process will
# still be alive a moment later. Both php-fpm.service and the generated
# mysqld.service are Type=simple; without the re-check in svc_start a service
# that dies on the spot (missing shared library, unusable config) is recorded as
# installed while the installer prints its success banner -- which is how a
# php-fpm that could not load libsodium.so.26 got past a full install. The
# container smoke job runs weekly and off push, so this pin is what stands
# between a "simplification" of svc_start and the silent return of that bug.
# Details: .workbuddy/ci-smoke-round2.md (the smoke run that found it).
svc_start_body=$(sed -n '/^svc_start()/,/^}/p' include/common.sh)
svc_ok=1
if [ -z "${svc_start_body}" ]; then
  echo "  include/common.sh: svc_start() not found (renamed, or no longer a top-level function)"
  svc_ok=0
elif ! echo "${svc_start_body}" | grep -q 'svc_unit_is_simple'; then
  echo "  include/common.sh: svc_start() no longer re-checks Type=simple units"
  echo "        a service that dies right after fork would be reported as installed again"
  svc_ok=0
fi
[ "$svc_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 8. --reloadcmd values must be self-contained commands [HARD] =="
# acme.sh stores the --reloadcmd string in ~/.acme.sh/<domain>/<domain>.conf
# and eval's it inside ITS OWN process: at issuance a child of this shell, at
# every cron renewal a child of crond. Shell functions defined in this tree
# are not visible in either process (they are not exported), so a reloadcmd
# naming one fails with 'command not found' on every renewal while issuance
# looks fine -- install-cert copies the certs before running reloadcmd, the
# error was silenced by '> /dev/null', and this script's own
# 'nginx -t && nginx -s reload' picked the cert up a moment later. That was
# vhost.sh:248 for its whole life: 30 days of daily reload failures, then
# the served certificate expired. Shared helpers now live in
# include/vhost-common.sh (sourced by vhost.sh).
# The historical spelling hid the function two hops deep
#     Nginx_cmd="svc_restart nginx"; Command="${Nginx_cmd}";
#     --reloadcmd "${Command}"
# so checking the reloadcmd line literally is not enough: follow ${VAR}
# references through same-file assignments (max 5 hops) before scanning.
# Details: the auto-renewal bug report (renewal fails, issuance ok).
resolve_value() { # resolve_value <value> <file>
  local v=$1 f=$2 i var rhs needle
  for i in 1 2 3 4 5; do
    var=$(printf '%s\n' "$v" | sed -nE 's/.*\$\{([A-Za-z_][A-Za-z0-9_]*)\}.*/\1/p' | head -n1)
    [ -z "$var" ] && break
    rhs=$(grep -hE "^[[:space:]]*(local[[:space:]]+)?${var}=" "$f" 2>/dev/null \
            | head -n1 | sed -E "s/^[[:space:]]*(local[[:space:]]+)?${var}=\"([^\"]*)\".*/\2/")
    needle='${'"$var"'}'
    v=${v//"$needle"/$rhs}
  done
  printf '%s\n' "$v"
}
func_names=$(grep -hE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*\(\)' $FILES 2>/dev/null | sed -E 's/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)\(\).*/\1/' | sort -u)
reload_ok=1
while IFS=: read -r f lnum line; do
  [ -z "$line" ] && continue
  case "$line" in
    *--reloadcmd*) ;;
    *) continue ;;
  esac
  value=$(printf '%s\n' "$line" | sed -E 's/.*--reloadcmd[[:space:]]+"([^"]*)".*/\1/')
  value=$(resolve_value "$value" "$f")
  for fn in $func_names; do
    if printf '%s\n' "$value" | grep -qw -- "$fn"; then
      echo "  $f:$lnum: --reloadcmd resolves to a command naming shell function '$fn' - it does not exist inside acme.sh's process"
      echo "        resolved: $value"
      reload_ok=0
    fi
  done
done < <(grep -n -- '--reloadcmd' $FILES 2>/dev/null | grep -v 'tools/lint/static_checks.sh')
# (self-excluded: this rule's own message text contains the literal
# "--reloadcmd" plus the word "command" - a test stub defines command() -
# and a rule must not flag its own error message.)
[ "$reload_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 9. cp to sbin/bin in an upgrade must be preceded by stop/mv [HARD] =="
# An upgrade that cp's a freshly built binary straight over the running
# daemon's path hits ETXTBSY ("Text file busy"): the kernel forbids truncating
# an in-use executable, so `cp objs/nginx /usr/local/nginx/sbin/nginx` fails
# while the old master is still alive. This bit every web/cache upgrade in
# v1.7.3. The correct fix is to either stop the service first (svc_stop /
# service_action stop, with its return value checked) or move the old binary
# aside with mv (a rename never touches the in-use inode). This check pins that
# rule: inside an upgrade script, any cp whose target is an sbin/ or bin/ path
# must have a stop or mv guard EARLIER in the same function.
#
# make install is deliberately NOT scanned: its target is an implicit --prefix
# and is statically indistinguishable from a third-party library build
# (luajit2, lua-resty-core, ...) that installs into lib/ and is harmless. The
# binary-overwriting make installs (nginx/tengine/openresty/php/memcached) are
# guarded by the same stop/mv presence, so this rule still trips if that guard
# is removed -- which is exactly the regression it exists to catch.
ovr_hits=$(
  for f in include/upgrade_*.sh; do
    awk '
      /^[A-Za-z_][A-Za-z0-9_]*\(\)[[:space:]]*\{/ { in_fn=1; guarded=0 }
      in_fn && /svc_stop|service_action[[:space:]]+stop/ { guarded=1 }
      in_fn && /(\/bin\/)?mv([[:space:]]+-f)?[[:space:]]/ { guarded=1 }
      in_fn && /(\/bin\/)?cp[[:space:]]/ && /(sbin\/|bin\/)/ && !/\.bak/ && !guarded {
        print "  " FILENAME ":" FNR ": cp to sbin/bin without a prior stop/mv guard"
      }
      /^[[:space:]]*\}[[:space:]]*$/ { in_fn=0; guarded=0 }
    ' "$f"
  done
)
if [ -n "$ovr_hits" ]; then
  echo "$ovr_hits"
  FAIL=1
else
  echo "  OK"
fi

echo "== 10. PHP version mappings stay derived from the support window [HARD] =="
# include/common.sh owns PHP_OPTION_MAX / PHP_MINOR_MIN / PHP_MINOR_MAX and
# derives menus, tags and version mappings (php_tag_for_option /
# php_ver_for_tag / php_supported_tags). The literal forms below are how a
# forgotten spot survives a version bump: the regex gates accept option 4
# while a hardcoded case/loop silently skips it.
GREP_EX="(^|/)\.workbuddy/|(^|/)src/"
win_bad=1
hits=$(grep -rnE 'for php_ver in [0-9]{2} [0-9]{2} [0-9]{2}' --include='*.sh' . | grep -vE "$GREP_EX" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' )
if [ -n "$hits" ]; then echo "  literal 'for php_ver in <tags>' loop (use \$(php_supported_tags)):"; echo "$hits"; win_bad=0; fi
hits=$(grep -rnE 'php_option"\]?\s*==\s*["'"'"']?[0-9]' --include='*.sh' . | grep -vE "$GREP_EX" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' )
if [ -n "$hits" ]; then echo "  numeric php_option equality (map via php_tag_for_option):"; echo "$hits"; win_bad=0; fi
hits=$(grep -rnE 'mphp_ver=[0-9]{2}[[:space:]]*(;;|$)' --include='*.sh' . | grep -vE "$GREP_EX" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' )
if [ -n "$hits" ]; then echo "  literal mphp_ver=NN assignment:"; echo "$hits"; win_bad=0; fi
hits=$(grep -rnE '(\$\{php8[0-9]_ver\}|Install_PHP8[0-9]|include/php-8\.[0-9]\.sh)' --include='*.sh' . | grep -vE "$GREP_EX" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' )
if [ -n "$hits" ]; then echo "  literal per-version variable/function/include (use php_ver_for_tag):"; echo "$hits"; win_bad=0; fi
[ "$win_bad" -eq 1 ] && echo "  OK" || FAIL=1


echo "== 11. entry-point scripts must end on an explicit exit [HARD] =="
# Rule 6 checks the literal last line; its blind spot is a dispatch that
# ends on 'fi' whose last EXECUTED statement is a false test-compound:
# vhost.sh's arg dispatch ended with '[[ delete_flag ]] && Del_NGX_Vhost',
# so a successful 'vhost.sh --add' exited 1 - the smoke run's expect
# wrapper failed a fully-successful vhost creation, and every scripted
# caller of vhost.sh --add/--list saw rc 1. uninstall.sh (--redis alone)
# and pureftpd_vhost.sh had the same class. Requiring an explicit exit
# forces the author to own the exit status.
exit_ok=1
# while read, not `for f in $(find ...)` (SC2044) - see rule 6 above.
while IFS= read -r f; do
  last=$(grep -vE '^[[:space:]]*(#|$)' "$f" 2>/dev/null | tail -1)
  case "$last" in
    *exit*) : ;;
    *)
      # download_sources.sh deliberately ends on a guarded 'main' so the
      # offline tests can source them; everything else must exit explicitly.
      if [ "$f" != "./download_sources.sh" ] && [ "$f" != "./tools/test_lib.sh" ]; then
        echo "  $f: last statement is not an explicit exit - the exit status is whatever the last command returned"
        echo "        $last"
        exit_ok=0
      fi ;;
  esac
done < <(find . -name '*.sh' -not -path './src/*' -not -path './include/*' -not -path './.workbuddy/*' -not -path './VeryNginx/*' -not -path './tools/offline/*' -not -path './tools/lint/static_checks.sh')
[ "$exit_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 12. README db facts must match the install.sh menu [HARD] =="
# install.sh owns the menu; README describes it in three separate places, and
# all three have drifted before (options 1/3 documented as the wrong database,
# MariaDB 12.3 and MySQL 9.7 missing from the component list). Cheap to derive
# both sides from the menu and diff them, so a renumber or a new release cannot
# silently desync the docs again.
db_doc_ok=1
menu_map=$(grep -ohE '\$\{CMSG\}[0-9]+\$\{CEND\}\. Install (MySQL|MariaDB)-[0-9]+\.[0-9]+' install.sh | sed -E 's/.*\$\{CMSG\}([0-9]+)\$\{CEND\}\. Install (MySQL|MariaDB)-([0-9]+\.[0-9]+)/\1 \2 \3/' | sort -u)
readme_map=$(grep -E '^- `db_option`:' README.md | grep -oE '[0-9]+=(MySQL|MariaDB) [0-9]+\.[0-9]+' | sed 's/=/ /' | sort -u)
if [ "$menu_map" != "$readme_map" ]; then
  echo "  README db_option numbering does not match the install.sh menu:"
  comm -3 <(echo "$menu_map") <(echo "$readme_map") | sed 's/^/      menu-only|readme-only: /'
  db_doc_ok=0
fi
# Component list: every database version the menu offers must appear in the
# README's family bullet (and the bullet must not list one the menu does not).
for family in MySQL MariaDB; do
  menu_v=$(grep -ohE "Install ${family}-[0-9]+\.[0-9]+" install.sh | sed "s/Install ${family}-//" | sort -u)
  readme_v=$(grep -E "^- ${family} " README.md | tr '/' '\n' | grep -oE '[0-9]+\.[0-9]+' | sort -u)
  if [ "$menu_v" != "$readme_v" ]; then
    echo "  README '- ${family}' component list does not match the menu:"
    comm -3 <(echo "$menu_v") <(echo "$readme_v") | sed 's/^/      menu-only|readme-only: /'
    db_doc_ok=0
  fi
done
# Example commands: `--db_option N  # Family Ver` must name the database the
# menu actually puts at N - this is the drift that sent users to the wrong
# database from the troubleshooting section.
while IFS= read -r line; do
  [ -z "$line" ] && continue
  opt=$(grep -oE '\-\-db_option [0-9]+' <<< "$line" | grep -oE '[0-9]+')
  want=$(grep -oE '# *(MySQL|MariaDB) [0-9]+\.[0-9]+' <<< "$line" | sed 's/# *//')
  [ -z "$want" ] && continue   # examples without a comment make no claim
  actual=$(grep -E "^${opt} " <<< "$menu_map" | awk '{print $2" "$3}')
  if [ "$want" != "$actual" ]; then
    echo "  README example claims '--db_option ${opt}' is ${want}, menu says ${actual:-<none>}: ${line}"
    db_doc_ok=0
  fi
done < <(grep -E -- '--db_option [0-9]+.*#' README.md)
[ "$db_doc_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 13. unnecessary/absent packages stay out of BOTH dep lists [HARD] =="
# Check #5 already polices a short list of package names, but it scoped
# 'sysv-rc' to the Ubuntu list only — while the entry it was meant to police
# actually lived in installDepsDebian's pkgCommon. The guard watched a variable
# the package was never in, so it could not have fired. That is the defect
# worth closing, not the package: a name-scoped guard has to be checked against
# every list that can carry the name, or re-adding the package walks straight
# past it.
#
# Scope note, so this is not mistaken for check #5's "does not exist upstream":
#   sysv-rc - IS shipped by Debian 12/13 (3.06-4, 3.14-4, arch all) and by no
#             Ubuntu release. It is banned from BOTH lists because it is
#             unnecessary everywhere: update-rc.d comes from
#             init-system-helpers (priority: required), which every supported
#             release carries. Re-adding it buys nothing and re-couples the
#             Debian list to a package name that only some families ship.
dep_lists=$(sed -n '/^installDepsDebian/,/^}/p;/^installDepsUbuntu/,/^}/p' include/check_sw.sh \
  | grep -E '^[[:space:]]*(local )?(pkgCommon|pkgExtra)=')
unnec_ok=1
if grep -qw -- 'sysv-rc' <<< "$dep_lists"; then
  echo "  include/check_sw.sh: 'sysv-rc' is unnecessary (init-system-helpers provides update-rc.d) but is back in a dep list:"
  grep -nw -- 'sysv-rc' <<< "$dep_lists" | sed 's/^/      /'
  unnec_ok=0
fi
# Each function's pkgCommon must be seen INDIVIDUALLY. A single combined grep
# keeps passing while one family's list has been renamed or dropped, and a
# per-function count over pkgCommon+pkgExtra is not enough either — pkgExtra
# also lives in both bodies, so the count stays non-zero and the guard goes on
# reporting OK while no longer reading the list that matters. That is the same
# blind spot this check exists to close.
deb_common=$(sed -n '/^installDepsDebian/,/^}/p' include/check_sw.sh \
  | grep -cE '^[[:space:]]*(local )?pkgCommon=')
ubu_common=$(sed -n '/^installDepsUbuntu/,/^}/p' include/check_sw.sh \
  | grep -cE '^[[:space:]]*(local )?pkgCommon=')
if [ "$deb_common" -eq 0 ] || [ "$ubu_common" -eq 0 ]; then
  echo "  a dependency function's pkgCommon is no longer where this guard looks - it is not being watched:"
  echo "      installDepsDebian pkgCommon: ${deb_common}, installDepsUbuntu pkgCommon: ${ubu_common}"
  unnec_ok=0
fi
[ "$unnec_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 14. web-build helpers stay shared, not copied [HARD] =="
# Install and upgrade used to carry separate LuaJIT/Lua/brotli blocks. The
# helpers in include/web-build.sh are the single implementation; a regression
# that copies the blocks back would silently diverge again.
web_ok=1
for f in include/web-common.sh include/upgrade_web.sh; do
  grep -q '^[[:space:]]*\. include/web-build.sh' "$f" || {
    echo "  $f does not source include/web-build.sh"
    web_ok=0
  }
done
for fn in ensure_luajit ensure_lua_resty ensure_lua_cjson ensure_brotli; do
  grep -q "$fn" include/web-common.sh || {
    echo "  include/web-common.sh does not use $fn"
    web_ok=0
  }
  grep -q "$fn" include/upgrade_web.sh || {
    echo "  include/upgrade_web.sh does not use $fn"
    web_ok=0
  }
done
if grep -qE 'luajit_reason|resty_core_reason|lrucache_reason|cjson_reason' include/web-common.sh include/upgrade_web.sh; then
  echo "  duplicated Lua rebuild blocks are back:"
  grep -nE 'luajit_reason|resty_core_reason|lrucache_reason|cjson_reason' include/web-common.sh include/upgrade_web.sh | sed 's/^/      /'
  web_ok=0
fi
[ "$web_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 15. download/verify core stays shared, not copied [HARD] =="
# include/download.sh and download_sources.sh used to carry separate pinned
# address / accelerator / wget retry blocks. dc_transfer is the single
# implementation; a copied block would diverge again.
dc_ok=1
for f in include/download.sh download_sources.sh; do
  grep -q 'download_core.sh' "$f" || {
    echo "  $f does not source include/download_core.sh"
    dc_ok=0
  }
  grep -q 'dc_transfer' "$f" || {
    echo "  $f does not use dc_transfer"
    dc_ok=0
  }
done
if grep -qE '_pinned_done|_prefer_pinned|gh_direct_speed_probe' include/download.sh download_sources.sh; then
  echo "  duplicated pinned/accelerator download blocks are back:"
  grep -nE '_pinned_done|_prefer_pinned|gh_direct_speed_probe' include/download.sh download_sources.sh | sed 's/^/      /'
  dc_ok=0
fi
grep -q 'Direct sources failed; retrying through a pinned address' include/download.sh || {
  echo "  include/download.sh lost the final pinned rescue for HTTP/HTML failures"
  dc_ok=0
}
[ "$dc_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 16. DB install/upgrade callbacks are explicit [HARD] =="
# install_db_common used to read cnf_func from a global and reset_master/root_cmd
# through Bash dynamic scoping. The callbacks are now explicit parameters, and
# Upgrade_DB uses one apply function for both engines.
db_ok=1
[ -f include/mysql-config.sh ] && grep -q 'mysql-config.sh' include/db-common.sh || {
  echo "  MySQL config/tuning module is missing or not sourced by include/db-common.sh"
  db_ok=0
}
if grep -q 'reset_master:-\${root_cmd:-}' include/db-common.sh; then
  echo "  include/db-common.sh still reads reset_master/root_cmd through dynamic scoping"
  db_ok=0
fi
grep -q '${cnf_func} ${install_dir} ${data_dir}' include/db-common.sh || {
  echo "  include/db-common.sh does not call the explicit cnf_func"
  db_ok=0
}
grep -q '${root_setup_func} ${install_dir} ${dbrootpwd} ${root_setup_arg}' include/db-common.sh || {
  echo "  include/db-common.sh does not pass root_setup_arg explicitly"
  db_ok=0
}
grep -q '"${cnf_func}" "${reset_master}"' include/mysql.sh || {
  echo "  include/mysql.sh does not pass cnf_func/reset_master explicitly"
  db_ok=0
}
grep -q '"generate_my_cnf_mariadb" "${root_cmd}"' include/mariadb.sh || {
  echo "  include/mariadb.sh does not pass cnf_func/root_cmd explicitly"
  db_ok=0
}
grep -q '_upgrade_db_apply "mariadb"' include/upgrade_db.sh || {
  echo "  include/upgrade_db.sh has no MariaDB apply path"
  db_ok=0
}
grep -q '_upgrade_db_apply "mysql"' include/upgrade_db.sh || {
  echo "  include/upgrade_db.sh has no MySQL apply path"
  db_ok=0
}
[ "$db_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 17. redis config disables bundled modules [HARD] =="
# Redis 8.12+ redis.conf loads ./modules/* Stack modules. The installer builds
# core-only, so leaving those lines uncommented makes redis-server abort.
redis_ok=1
grep -q '^redis_disable_bundled_modules()' include/redis.sh || {
  echo "  include/redis.sh has no redis_disable_bundled_modules helper"
  redis_ok=0
}
grep -q 'redis_disable_bundled_modules "${redis_install_dir}/etc/redis.conf"' include/redis.sh || {
  echo "  install path does not sanitize redis.conf"
  redis_ok=0
}
grep -q 'redis_disable_bundled_modules "${redis_install_dir}/etc/redis.conf"' include/upgrade_redis.sh || {
  echo "  upgrade path does not sanitize redis.conf"
  redis_ok=0
}
[ "$redis_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 18. OpenSSL build tolerates a fresh source tree [HARD] =="
# OpenSSL source tarballs have no Makefile until ./config runs. "make clean"
# must not abort the build when the tree is fresh.
ossl_ok=1
grep -q 'make clean || true' include/openssl.sh || {
  echo "  include/openssl.sh aborts when a fresh OpenSSL tree has no Makefile"
  ossl_ok=0
}
[ "$ossl_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 19. distro init stays shared, not copied [HARD] =="
# Debian and Ubuntu init scripts had 39 duplicated 5-line blocks. The shared
# body lives in include/init_common.sh; the distro files only select init_os.
init_ok=1
[ -f include/init_common.sh ] || { echo "  include/init_common.sh is missing"; init_ok=0; }
for pair in init_Debian.sh:debian init_Ubuntu.sh:ubuntu; do
  f="include/${pair%%:*}"
  os="${pair##*:}"
  grep -q "^init_os=${os}$" "$f" 2>/dev/null || {
    echo "  $f does not select init_os=${os}"
    init_ok=0
  }
  grep -q 'init_common.sh' "$f" 2>/dev/null || {
    echo "  $f does not source init_common.sh"
    init_ok=0
  }
  if [ "$(wc -l < "$f" 2>/dev/null || echo 999)" -gt 12 ]; then
    echo "  $f contains duplicated init body (should be a thin wrapper)"
    init_ok=0
  fi
done
[ "$init_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 20. phpMyAdmin setup stays shared, not copied [HARD] =="
# config.inc.php edits + permissions used to be copied between install and
# upgrade; configure_phpmyadmin in include/phpmyadmin-common.sh is the single
# implementation.
pma_ok=1
for f in include/phpmyadmin.sh include/upgrade_phpmyadmin.sh; do
  grep -q 'phpmyadmin-common.sh' "$f" || {
    echo "  $f does not source include/phpmyadmin-common.sh"
    pma_ok=0
  }
  grep -q 'configure_phpmyadmin' "$f" || {
    echo "  $f does not call configure_phpmyadmin"
    pma_ok=0
  }
done
if grep -qE "blowfish_secret|UploadDir" include/phpmyadmin.sh include/upgrade_phpmyadmin.sh; then
  echo "  duplicated phpMyAdmin config edits are back in install/upgrade"
  pma_ok=0
fi
[ "$pma_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 21. PHP extension registry is single-sourced [HARD] =="
# EXT_SCRIPTS/EXT_FLAGS/EXT_ORDER/EXT_LABEL used to be four parallel tables;
# adding an extension meant editing all of them. EXT_SPECS is the only list.
ext_ok=1
grep -q '^EXT_SPECS=(' include/ext-common.sh || {
  echo "  include/ext-common.sh has no EXT_SPECS registry"
  ext_ok=0
}
if grep -qE '^(declare -A EXT_SCRIPTS|declare -A EXT_FLAGS|EXT_ORDER)=\($' include/ext-common.sh; then
  echo "  a parallel extension table is back in include/ext-common.sh"
  ext_ok=0
fi
[ "$ext_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 22. distro dependency install stays shared, not copied [HARD] =="
# installDepsDebian / installDepsUbuntu used to carry identical package
# resolution and libaio symlink loops. They must delegate to the helpers.
dep_ok=1
grep -q '^resolve_and_install_deps()' include/check_sw.sh || {
  echo "  include/check_sw.sh has no resolve_and_install_deps helper"
  dep_ok=0
}
grep -q '^ensure_libaio_symlink()' include/check_sw.sh || {
  echo "  include/check_sw.sh has no ensure_libaio_symlink helper"
  dep_ok=0
}
for fn in installDepsDebian installDepsUbuntu; do
  body=$(sed -n "/^${fn}/,/^}/p" include/check_sw.sh)
  case "${body}" in
    *'resolve_and_install_deps "${pkgCommon}" "${pkgExtra}"'*) ;;
    *) echo "  ${fn} does not call resolve_and_install_deps"; dep_ok=0 ;;
  esac
  case "${body}" in
    *'ensure_libaio_symlink'*) ;;
    *) echo "  ${fn} does not call ensure_libaio_symlink"; dep_ok=0 ;;
  esac
  if printf '%s\n' "${body}" | grep -qE '^[[:space:]]*(for pkg in|local resolved=|resolved\+=)|ln -sf .*libaio'; then
    echo "  ${fn} reintroduced a copied resolve/libaio loop"
    dep_ok=0
  fi
done
[ "$dep_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 23. opcache INI writer stays shared [HARD] =="
# Every full opcache INI goes through _php_write_opcache_ini; zendopcache.sh
# must not grow its own opcache settings template again.
opcache_ok=1
grep -q '^_php_write_opcache_ini()' include/php-common.sh || {
  echo "  include/php-common.sh has no _php_write_opcache_ini helper"
  opcache_ok=0
}
[ "$(grep -c '_php_write_opcache_ini' include/zendopcache.sh)" -ge 2 ] || {
  echo "  include/zendopcache.sh does not use the shared INI writer"
  opcache_ok=0
}
if grep -q 'opcache.memory_consumption' include/zendopcache.sh; then
  echo "  a copied opcache template is back in include/zendopcache.sh"
  opcache_ok=0
fi
[ "$opcache_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 24. vhost template/reload/cert helpers stay shared [HARD] =="
# The PHP-FPM and proxy vhost writers used to carry identical location blocks,
# HTTPS redirect insertion, nginx test/reload and summary footer code. Both
# must route through the helpers in vhost.sh, and the certificate install
# handler must stay shared between the RSA and ECC branches.
vhost_ok=1
[ -f include/vhost-common.sh ] && grep -q 'include/vhost-common.sh' vhost.sh || {
  echo "  include/vhost-common.sh is missing or not sourced by vhost.sh"
  vhost_ok=0
}
for fn in _vhost_common_locations _vhost_apply_https_redirect _vhost_test_and_reload _vhost_print_summary _ssl_install_cert; do
  grep -q "^${fn}()" include/vhost-common.sh || {
    echo "  include/vhost-common.sh has no ${fn} helper"
    vhost_ok=0
  }
done
for fn in Create_nginx_phpfpm_conf Create_nginx_proxy_conf; do
  body=$(awk -v fn="$fn" 'index($0, fn "() {") == 1 { p=1; next } p && /^[A-Za-z_][A-Za-z0-9_]*\(\) \{/ { exit } p { print }' vhost.sh)
  for call in _vhost_common_locations _vhost_apply_https_redirect _vhost_test_and_reload _vhost_print_summary; do
    case "$body" in
      *"$call"*) ;;
      *) echo "  ${fn} does not call ${call}"; vhost_ok=0 ;;
    esac
  done
done
vhost_all=$(cat vhost.sh include/vhost-common.sh)
if [ "$(printf '%s\n' "$vhost_all" | grep -cF 'location ~ .*\.(gif|jpg|jpeg|png|bmp|swf|flv|mp4|ico)$ {')" -ne 1 ]; then
  echo "  duplicated vhost location block is back in vhost.sh"
  vhost_ok=0
fi
if [ "$(printf '%s\n' "$vhost_all" | grep -cF 'if (\$redirect_to_https = 1) { return 301 https://\$host\$request_uri; }')" -ne 1 ]; then
  echo "  duplicated HTTPS redirect insertion is back in vhost.sh"
  vhost_ok=0
fi
if [ "$(printf '%s\n' "$vhost_all" | grep -cF 'Create virtualhost ... [')" -ne 1 ]; then
  echo "  duplicated nginx reload failure handling is back in vhost.sh"
  vhost_ok=0
fi
if [ "$(printf '%s\n' "$vhost_all" | grep -cF 'The temporary HTTP vhost was removed')" -ne 1 ]; then
  echo "  duplicated install-cert failure cleanup is back in vhost.sh"
  vhost_ok=0
fi
[ "$vhost_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 25. sources.conf row parsing stays shared [HARD] =="
# download_component and list_components used to repeat the comment/blank
# filtering plus mirror/arch token substitution on every row.
ds_ok=1
grep -q '^_ds_expand_row()' download_sources.sh || {
  echo "  download_sources.sh has no _ds_expand_row helper"
  ds_ok=0
}
for fn in download_component list_components; do
  body=$(sed -n "/^${fn}()/,/^}/p" download_sources.sh)
  case "$body" in
    *'_ds_expand_row "$line"'*) ;;
    *) echo "  ${fn} does not call _ds_expand_row"; ds_ok=0 ;;
  esac
  if printf '%s\n' "$body" | grep -qE 'echo "\$line" \| cut -d|s/\{arch_'; then
    echo "  ${fn} reintroduced copied row parsing/token expansion"
    ds_ok=0
  fi
done
for pat in 's|\${MIRROR_BASE_URL}|' 's|\${GITHUB_ACCELERATOR_URL}|' 's/{arch_i}/'; do
  if [ "$(grep -cF "$pat" download_sources.sh)" -ne 1 ]; then
    echo "  token expansion '$pat' is duplicated outside _ds_expand_row"
    ds_ok=0
  fi
done
[ "$ds_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 26. reverse proxy runtime validation stays shared [HARD] =="
# add and update used to repeat cert-mode/rewrite/timeout/CA validation, the
# SSRF/probe block and the Lua module setup.
rp_ok=1
[ -f include/reverse_proxy-render.sh ] && grep -q 'reverse_proxy-render.sh' include/reverse_proxy.sh || {
  echo "  reverse proxy rendering module is missing or not sourced"
  rp_ok=0
}
for fn in rp_proxy_set_lines rp_render_proxy_location rp_render_server80 rp_render_server443 rp_render_conf; do
  grep -q "^${fn}()" include/reverse_proxy-render.sh || {
    echo "  include/reverse_proxy-render.sh has no ${fn} helper"
    rp_ok=0
  }
done
for fn in rp_validate_runtime_options rp_check_upstream_target rp_prepare_lua_runtime; do
  grep -q "^${fn}()" include/reverse_proxy.sh || {
    echo "  include/reverse_proxy.sh has no ${fn} helper"
    rp_ok=0
  }
done
for fn in rp_command_add rp_command_update; do
  body=$(sed -n "/^${fn}()/,/^}/p" include/reverse_proxy.sh)
  for call in rp_validate_runtime_options rp_check_upstream_target rp_prepare_lua_runtime; do
    case "$body" in
      *"$call"*) ;;
      *) echo "  ${fn} does not call ${call}"; rp_ok=0 ;;
    esac
  done
  if printf '%s\n' "$body" | grep -qE 'Invalid cert mode|rewrite must be 0 or 1|rp_lua_probe|rp_probe_upstream|rp_check_ssrf'; then
    echo "  ${fn} reintroduced copied runtime validation/probe code"
    rp_ok=0
  fi
done
for msg in 'Invalid cert mode' 'rewrite must be 0 or 1'; do
  if [ "$(grep -cF "$msg" include/reverse_proxy.sh)" -ne 1 ]; then
    echo "  validation message '$msg' is duplicated outside the helper"
    rp_ok=0
  fi
done
[ "$rp_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 27. VeryNginx replaces the old WAF entry [HARD] =="
vn_ok=1
[ -f include/verynginx.sh ] || { echo "  include/verynginx.sh is missing"; vn_ok=0; }
[ -f include/verynginx_tool.py ] || { echo "  include/verynginx_tool.py is missing"; vn_ok=0; }
for vn_py in verynginx_admin_hash.py verynginx_verify_hooks.py \
             verynginx_helper_required.py verynginx_render_hooks.py \
             verynginx_list_configs.py; do
  [ -f "include/${vn_py}" ] || { echo "  include/${vn_py} is missing (extracted python3 helpers)"; vn_ok=0; }
done
for vn_py in verynginx_admin_hash.py verynginx_verify_hooks.py \
             verynginx_helper_required.py verynginx_render_hooks.py \
             verynginx_list_configs.py; do
  grep -qF '"${_verynginx_py_dir}/'"${vn_py}"'"' include/verynginx.sh || {
    echo "  include/verynginx.sh does not invoke ${_verynginx_py_dir}/${vn_py} via _verynginx_py_dir"
    vn_ok=0
  }
done
grep -q 'include/verynginx.sh' addons.sh || {
  echo "  addons.sh does not source include/verynginx.sh"
  vn_ok=0
}
grep -q 'Install/Uninstall VeryNginx' addons.sh || {
  echo "  addons.sh menu does not offer VeryNginx"
  vn_ok=0
}
grep -q 'install_verynginx' addons.sh || {
  echo "  addons.sh does not call install_verynginx"
  vn_ok=0
}
grep -q 'uninstall_verynginx' addons.sh || {
  echo "  addons.sh does not call uninstall_verynginx"
  vn_ok=0
}
grep -q 'verynginx_is_installed' vhost.sh || {
  echo "  vhost.sh does not detect VeryNginx through the shared helper"
  vn_ok=0
}
grep -q 'get_verynginx_dir' vhost.sh || {
  echo "  vhost.sh does not use get_verynginx_dir"
  vn_ok=0
}
grep -q 'include/verynginx.sh' uninstall.sh || {
  echo "  uninstall.sh does not source include/verynginx.sh"
  vn_ok=0
}
if grep -qE 'ngx_lua_waf|Nginx_lua_waf|Tengine_lua_waf|enable_lua_waf|disable_lua_waf' addons.sh vhost.sh; then
  echo "  old ngx_lua_waf entry points are back in addons.sh/vhost.sh"
  vn_ok=0
fi
grep -q 'local svc=nginx' include/verynginx.sh || {
  echo "  include/verynginx.sh does not reload the shared nginx service"
  vn_ok=0
}
if grep -q 'svc=openresty' include/verynginx.sh; then
  echo "  include/verynginx.sh reloads an openresty unit that LNMP never installs"
  vn_ok=0
fi
grep -q 'disable firewall-helper.service' include/verynginx.sh || {
  echo "  firewall-helper.service is not disabled before unit removal"
  vn_ok=0
}
grep -q '_verynginx_safe_prefix' include/verynginx.sh || {
  echo "  include/verynginx.sh has no install-prefix safety validation"
  vn_ok=0
}
keep_body=$(sed -n '/^_verynginx_keep_configs()/,/^}/p' include/verynginx.sh)
if ! printf '%s\n' "$keep_body" | grep -q '_verynginx_safe_prefix'; then
  echo "  _verynginx_keep_configs does not normalize/validate the prefix"
  vn_ok=0
fi
install_body=$(sed -n '/^install_verynginx()/,/^}/p' include/verynginx.sh)
src_line=$(printf '%s\n' "$install_body" | grep -n '_verynginx_source_dir' | head -1 | cut -d: -f1)
legacy_line=$(printf '%s\n' "$install_body" | grep -n '_verynginx_has_legacy_lua_waf' | head -1 | cut -d: -f1)
if [ -z "$src_line" ] || [ -z "$legacy_line" ] || [ "$src_line" -ge "$legacy_line" ]; then
  echo "  install_verynginx validates source/backup too late (legacy WAF could be removed first)"
  vn_ok=0
fi
grep -q '_verynginx_rollback_nginx_conf' include/verynginx.sh || {
  echo "  install_verynginx has no nginx.conf rollback path"
  vn_ok=0
}
for _vn_tx in _verynginx_snapshot_configs _verynginx_restore_configs \
  _verynginx_snapshot_helper_state _verynginx_rollback_helper_state; do
  grep -q "^${_vn_tx}()" include/verynginx.sh || {
    echo "  include/verynginx.sh is missing transactional helper ${_vn_tx}"
    vn_ok=0
  }
done
vn_install_body=$(sed -n '/^install_verynginx()/,/^}/p' include/verynginx.sh)
printf '%s\n' "$vn_install_body" | grep -q '_verynginx_snapshot_configs' \
  && printf '%s\n' "$vn_install_body" | grep -q '_verynginx_snapshot_helper_state' \
  && printf '%s\n' "$vn_install_body" | grep -q '_verynginx_rollback_install' || {
  echo "  install_verynginx does not snapshot/rollback configs and helper state"
  vn_ok=0
}
grep -q 'nginx -t failed after rollback' include/verynginx.sh || {
  echo "  install rollback does not revalidate nginx with nginx -t"
  vn_ok=0
}
for _vn_verify in _verynginx_verify_vhost_hooks _verynginx_verify_lua_deps \
  _verynginx_verify_firewall_helper _verynginx_verify_install _verynginx_reload_nginx; do
  grep -q "^${_vn_verify}()" include/verynginx.sh || {
    echo "  include/verynginx.sh is missing post-install verifier ${_vn_verify}"
    vn_ok=0
  }
done
vn_verify_install_body=$(sed -n '/^_verynginx_verify_install()/,/^}/p' include/verynginx.sh)
printf '%s\n' "$vn_verify_install_body" | grep -q '_verynginx_verify_vhost_hooks' \
  && printf '%s\n' "$vn_verify_install_body" | grep -q '_verynginx_verify_lua_deps' \
  && printf '%s\n' "$vn_verify_install_body" | grep -q '_verynginx_verify_firewall_helper' \
  && printf '%s\n' "$vn_verify_install_body" | grep -q '_verynginx_reload_nginx' || {
  echo "  _verynginx_verify_install does not run hooks/Lua/helper/reload checks"
  vn_ok=0
}
grep -q 'verify_install "${nginx_conf}"' include/verynginx.sh || {
  echo "  install_verynginx does not call post-install functional verification"
  vn_ok=0
}
grep -q '^verynginx_tls_fingerprint_include()' include/verynginx.sh || {
  echo "  include/verynginx.sh has no shared TLS fingerprint include helper"
  vn_ok=0
}
grep -q 'include/verynginx.sh' include/reverse_proxy.sh || {
  echo "  include/reverse_proxy.sh does not source the shared VeryNginx helper"
  vn_ok=0
}
rp_body=$(cat include/reverse_proxy.sh include/reverse_proxy-render.sh)
printf '%s\n' "$rp_body" | grep -q 'verynginx_is_installed' \
  && printf '%s\n' "$rp_body" | grep -q 'verynginx_vhost_hooks' \
  && printf '%s\n' "$rp_body" | grep -q 'tls-fingerprint.conf' || {
  echo "  reverse_proxy.sh does not inject VeryNginx hooks and TLS fingerprint"
  vn_ok=0
}
vu_body=$(sed -n '/^Add_Vhost()/,/^}/p' vhost.sh)
printf '%s\n' "$vu_body" | grep -q 'verynginx_tls_fingerprint_include' || {
  echo "  Add_Vhost does not inject the VeryNginx TLS fingerprint include"
  vn_ok=0
}
grep -qF '__VERYNGINX_INCLUDE__' config/magento2.conf \
  && grep -qF '__VERYNGINX_TLS_INCLUDE__' config/magento2.conf \
  && grep -q '_vhost_replace_marker_block' vhost.sh || {
  echo "  Magento/vhost templates do not render VeryNginx hooks"
  vn_ok=0
}
if grep -q 'Vhosts created before this install are not patched automatically' include/verynginx.sh; then
  echo "  install summary still claims existing vhosts are never patched"
  vn_ok=0
fi
grep -q '^verynginx_backup_configs()' include/verynginx.sh || {
  echo "  include/verynginx.sh has no VeryNginx config backup helper"
  vn_ok=0
}
grep -q '^verynginx_post_upgrade_check()' include/verynginx.sh || {
  echo "  include/verynginx.sh has no post-upgrade validation helper"
  vn_ok=0
}
grep -qF 'include/verynginx.sh' backup.sh \
  && grep -qF 'verynginx_backup_configs "${backup_dir}"' backup.sh \
  && grep -qF 'VeryNginx config backup failed' backup.sh || {
  echo "  backup.sh does not snapshot VeryNginx configs or report failure"
  vn_ok=0
}
hc_body=$(sed -n '/^check_verynginx()/,/^}/p' health_check.sh)
printf '%s\n' "$hc_body" | grep -q 'verynginx_is_installed' \
  && printf '%s\n' "$hc_body" | grep -q 'verynginx_is_enabled' \
  && printf '%s\n' "$hc_body" | grep -q 'on_access.lua' \
  && printf '%s\n' "$hc_body" | grep -q '_verynginx_verify_vhost_hooks' \
  && printf '%s\n' "$hc_body" | grep -q '_verynginx_verify_lua_deps' \
  && grep -q 'include/verynginx.sh' health_check.sh \
  && grep -q '^check_verynginx$' health_check.sh || {
  echo "  health_check.sh does not source/run the VeryNginx health checks"
  vn_ok=0
}
grep -q 'include/verynginx.sh' upgrade.sh || {
  echo "  upgrade.sh does not source include/verynginx.sh"
  vn_ok=0
}
for _vn_web in Nginx Tengine OpenResty; do
  if [ "$(grep -c "Upgrade_${_vn_web} && verynginx_post_upgrade_check || upgrade_failed=1" upgrade.sh)" -lt 2 ]; then
    echo "  upgrade.sh does not validate VeryNginx after ${_vn_web} upgrade in every entry path"
    vn_ok=0
  fi
done
vp_body=$(sed -n '/^_verynginx_upstream_prompts_changed()/,/^}/p' include/verynginx.sh)
printf '%s\n' "$vp_body" | grep -q 'Patch nginx.conf to enable VeryNginx?' \
  && printf '%s\n' "$vp_body" | grep -q 'Install Firewall Helper for kernel IP blocking?' || {
  echo "  upstream prompt guard no longer pins both reviewed prompts"
  vn_ok=0
}
grep -q 'nginx -t failed after VeryNginx install' include/verynginx.sh \
  && [ "$(grep -c '_verynginx_rollback_install "${nginx_conf}" "${backup}" "${snapshot_dir}"' include/verynginx.sh)" -ge 3 ] \
  && grep -q 'Rollback snapshot kept at' include/verynginx.sh || {
  echo "  install_verynginx does not roll back every post-mutation failure path"
  vn_ok=0
}
grep -q '== bundled VeryNginx contract ==' tools/test_verynginx.sh \
  && grep -q 'addons.sh --verynginx -i' tools/container/smoke.sh \
  && grep -q 'using bundled VeryNginx source' tools/container/smoke.sh || {
  echo "  tests do not cover the bundled VeryNginx contract/integration"
  vn_ok=0
}
grep -q 'verynginx_firewall_helper="${VERYNGINX_FIREWALL_HELPER:-${verynginx_firewall_helper:-y}}"' include/verynginx.sh \
  && grep -q '^_verynginx_normalize_firewall_helper()' include/verynginx.sh || {
  echo "  Firewall Helper switch is missing or no longer defaults to enabled"
  vn_ok=0
}
printf '%s\n' "$vn_install_body" | grep -q '_verynginx_normalize_firewall_helper' \
  && printf '%s\n' "$vn_install_body" | grep -qF "printf 'y\n%s\n' \"\${helper_answer}\"" \
  && ! printf '%s\n' "$vn_install_body" | grep -qF "printf 'y\ny\n'" \
  && ! printf '%s\n' "$vn_install_body" | grep -q 'if \[ -t 0 \]' || {
  echo "  install_verynginx does not feed the explicit Firewall Helper answer to upstream"
  vn_ok=0
}
vf_body=$(sed -n '/^_verynginx_verify_firewall_helper()/,/^}/p' include/verynginx.sh)
printf '%s\n' "$vf_body" | grep -q 'Firewall Helper is disabled but helper artifacts are present' \
  && printf '%s\n' "$vn_verify_install_body" | grep -q '_verynginx_verify_firewall_helper "${helper_mode}"' || {
  echo "  post-install verification does not enforce disabled helper absence"
  vn_ok=0
}
grep -q -- '--verynginx_firewall_helper' addons.sh \
  && grep -q 'verynginx_firewall_helper=$2' addons.sh \
  && grep -q -- '--verynginx_firewall_helper' README.md \
  && grep -q 'VERYNGINX_FIREWALL_HELPER' README.md || {
  echo "  addons.sh/README do not expose the explicit Firewall Helper switch"
  vn_ok=0
}
grep -q 'VN_TEST_SKIP_HELPER' tools/test_verynginx.sh \
  && grep -q 'firewall_helper=off' tools/test_verynginx.sh \
  && grep -q '_verynginx_verify_firewall_helper n' tools/test_verynginx.sh \
  && grep -q 'verynginx_firewall_helper off' tools/container/smoke.sh || {
  echo "  tests do not cover the explicit Firewall Helper switch"
  vn_ok=0
}
if grep -qE '^verynginx_(commit|ref)=' options.conf; then
  echo "  options.conf still carries dual-repo VeryNginx commit/ref settings"
  vn_ok=0
fi
[ -f VeryNginx/install-lnmp.sh ] \
  && [ -f VeryNginx/verynginx/configs/config.default.json ] \
  && [ -f VeryNginx/verynginx/on_access.lua ] || {
  echo "  bundled VeryNginx source is incomplete"
  vn_ok=0
}
if grep -qE '_verynginx_(pinned_commit|validate_ref|verify_source_pin)|VERYNGINX_(REPO_URL|COMMIT|REF)|git clone' include/verynginx.sh; then
  echo "  include/verynginx.sh still contains dual-repo clone/pin logic"
  vn_ok=0
fi
if ! grep -q 'verynginx_src_dir="${VERYNGINX_SRC_DIR:-}"' include/verynginx.sh \
  || ! grep -q '_verynginx_validate_source "${verynginx_src_dir}"' include/verynginx.sh; then
  echo "  include/verynginx.sh does not retain the VERYNGINX_SRC_DIR override"
  vn_ok=0
fi
if grep -q '^/VeryNginx$' .gitignore || ! grep -q '^/VeryNginx/luajit2/$' .gitignore; then
  echo "  .gitignore must track VeryNginx while ignoring VeryNginx/luajit2/"
  vn_ok=0
fi
grep -q 'if verynginx_include=$(verynginx_vhost_hooks' vhost.sh \
  && grep -q 'refusing to create an unprotected vhost' vhost.sh || {
  echo "  vhost.sh does not handle VeryNginx hook generation failure"
  vn_ok=0
}
grep -q '^def _normalize_prefix' include/verynginx_tool.py || {
  echo "  include/verynginx_tool.py does not normalize/validate the cleanup prefix"
  vn_ok=0
}
cleanup_text_body=$(sed -n '/^def cleanup_text(/,/^def /p' include/verynginx_tool.py)
printf '%s\n' "$cleanup_text_body" | grep -q 'vn_prefix = re.escape(prefix)' || {
  echo "  cleanup_text does not bind cleanup patterns to the exact prefix"
  vn_ok=0
}
if printf '%s\n' "$cleanup_text_body" | grep -qE 'include.*\[\^;.*nginx_conf|\\S\*on_\('; then
  echo "  cleanup_text still matches same-named hooks/includes outside the prefix"
  vn_ok=0
fi
clean_pkg_body=$(sed -n '/^def _clean_package_paths(/,/^def /p' include/verynginx_tool.py)
if printf '%s\n' "$clean_pkg_body" | grep -q 'default_prefix'; then
  echo "  _clean_package_paths still strips the default prefix during custom-prefix cleanup"
  vn_ok=0
fi
if command -v python3 >/dev/null 2>&1; then
  for vn_py in include/verynginx_tool.py include/verynginx_admin_hash.py \
               include/verynginx_verify_hooks.py include/verynginx_helper_required.py \
               include/verynginx_render_hooks.py include/verynginx_list_configs.py; do
    python3 -c 'import ast,sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "${vn_py}" || {
      echo "  ${vn_py} does not compile"
      vn_ok=0
    }
  done
fi
post_upgrade_body=$(sed -n '/^verynginx_post_upgrade_check()/,/^}/p' include/verynginx.sh)
printf '%s\n' "$post_upgrade_body" | grep -q '_verynginx_verify_firewall_helper || rc=1' \
  || {
    echo "  verynginx_post_upgrade_check no longer verifies the Firewall Helper"
    vn_ok=0
  }
if printf '%s\n' "$post_upgrade_body" | grep -q 'if _verynginx_firewall_helper_artifact_present; then'; then
  echo "  verynginx_post_upgrade_check only verifies the helper when the artifact is present, missing an enforce config that silently stopped blocking traffic"
  vn_ok=0
fi
health_body=$(sed -n '/^check_verynginx()/,/^}/p' health_check.sh)
printf '%s\n' "$health_body" | grep -q '_verynginx_helper_required_by_config' \
  || {
    echo "  health_check.sh does not fail on an enforce config missing the Firewall Helper"
    vn_ok=0
  }
grep -q 'post-upgrade check fails when an enforce config has no Firewall Helper' tools/test_verynginx.sh \
  && grep -q 'post-upgrade check passes when the enforce config has the Firewall Helper' tools/test_verynginx.sh \
  && grep -q 'disabled helper policy rejects an enforce config with no helper' tools/test_verynginx.sh \
  && grep -q 'health_check fails when an enforce config has no Firewall Helper' tools/test_verynginx.sh \
  || {
    echo "  tests do not cover the enforce-config/missing-helper failure path"
    vn_ok=0
  }
[ "$vn_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 28. release metadata stays consistent across install.sh/CHANGELOG [HARD] =="
# v1.8.0 shipped with install.sh and CHANGELOG promoted by separate commits, and
# earlier releases left CHANGELOG on [Unreleased] while install.sh carried the
# new version. A release has to keep version(), updated date, the top CHANGELOG
# heading and its compare links in lockstep; tools/prepare_release.sh owns both
# the promotion and this check, so the workflow and lint gate share one rule.
rel_ok=1
if [ ! -f tools/prepare_release.sh ]; then
  echo "  tools/prepare_release.sh is missing"
  rel_ok=0
elif ! bash tools/prepare_release.sh --check; then
  echo "  install.sh / CHANGELOG release metadata is inconsistent"
  rel_ok=0
fi
grep -q 'prepare_release.sh" --check' tools/test_prepare_release.sh \
  && grep -rq 'test_prepare_release.sh' tools/test_offline.sh tools/offline/ \
  && grep -q 'tools/prepare_release.sh "${VERSION}"' .github/workflows/release.yml \
  && grep -q 'git add install.sh CHANGELOG.md' .github/workflows/release.yml || {
  echo "  tests or release workflow no longer exercise the release metadata helper"
  rel_ok=0
}
[ "$rel_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 29. self-upgrade verifies the published release artifact before applying [HARD] =="
# Upgrade_Script used to download archive/main.tar.gz - whose bytes can never
# match the release manifests - and overlay it without verifying any checksum.
# Pin the release-asset URL, both manifest lookups, rejection before extraction
# and the offline integrity test suite.
su_ok=1
[ -f include/upgrade_script.sh ] || {
  echo "  include/upgrade_script.sh is missing"
  su_ok=0
}
grep -q 'releases/latest/download/lnmp.tar.gz' include/upgrade_script.sh || {
  echo "  Upgrade_Script no longer downloads the published release asset"
  su_ok=0
}
if grep -q 'archive/main.tar.gz' include/upgrade_script.sh; then
  echo "  Upgrade_Script still downloads the unverifiable main branch archive"
  su_ok=0
fi
for token in 'sha256sum.txt' 'md5sum.txt' 'package SHA256 mismatch' 'package MD5 mismatch' 'script_sha256'; do
  grep -q "${token}" include/upgrade_script.sh || {
    echo "  include/upgrade_script.sh is missing self-upgrade integrity token: ${token}"
    su_ok=0
  }
done
verify_ln=$(grep -n 'package SHA256 mismatch' include/upgrade_script.sh | head -n 1 | cut -d: -f1)
extract_ln=$(grep -n 'tar xzf' include/upgrade_script.sh | head -n 1 | cut -d: -f1)
if [ -z "${verify_ln}" ] || [ -z "${extract_ln}" ] || [ "${verify_ln}" -ge "${extract_ln}" ]; then
  echo "  checksum verification must run before tar extraction"
  su_ok=0
fi
grep -q '^script_sha256=' options.conf || {
  echo "  options.conf is missing script_sha256"
  su_ok=0
}
[ -f tools/test_upgrade_script.sh ] && grep -rq 'test_upgrade_script.sh' tools/test_offline.sh tools/offline/ || {
  echo "  tests do not cover self-upgrade integrity"
  su_ok=0
}
grep -q 'copy_failed=1' include/upgrade_script.sh \
  && grep -q 'rolled back' include/upgrade_script.sh \
  && grep -q 'overlay copy failure' tools/test_upgrade_script.sh || {
  echo "  self-upgrade overlay copy failure no longer checked/rolled back/tested"
  su_ok=0
}
# Signal interruption mid-overlay must roll back (not just delete the temp
# dir), overlay must install via the shared sibling-temp + mv primitive
# (never truncate live inodes), and package + checksum must not both come
# from GITHUB_ACCELERATOR_URL.
for token in "_upgrade_rollback_overlay" "trap 'exit 143' TERM" \
  'dv_atomic_replace' 'chmod 600 "${new_root}/options.conf"' \
  'both fetched through GITHUB_ACCELERATOR_URL' '_UPGRADE_DOWNLOAD_SOURCE' \
  '[ "${grc}" -gt 1 ]'; do
  grep -qF "${token}" include/upgrade_script.sh || {
    echo "  include/upgrade_script.sh is missing atomic/rollback/source guard: ${token}"
    su_ok=0
  }
done
# The atomic-install primitive itself lives in include/download-verify.sh.
for token in '${dst}.lnmp-tmp.$$' 'mv -f "${tmp}" "${dst}"'; do
  grep -qF "${token}" include/download-verify.sh || {
    echo "  include/download-verify.sh lost the atomic sibling-temp install primitive: ${token}"
    su_ok=0
  }
done
grep -q 'SIGTERM mid-overlay' tools/test_upgrade_script.sh || {
  echo "  self-upgrade tests no longer cover SIGTERM rollback"
  su_ok=0
}
grep -q 'tarball download failure' tools/test_upgrade_script.sh || {
  echo "  self-upgrade tests no longer cover tarball download failure rc propagation"
  su_ok=0
}

echo "== 29b. release and PostgreSQL health invariants [HARD] =="
rel_pipe_ok=1
grep -q 'concurrency:' .github/workflows/release.yml \
  && grep -q -- '--draft' .github/workflows/release.yml \
  && grep -q -- '--draft=false --latest' .github/workflows/release.yml \
  && grep -q 'releases/download\|gh release download' .github/workflows/release.yml || {
  echo "  release.yml must serialize releases and stage draft releases before moving latest"
  rel_pipe_ok=0
}
# Tag + draft + asset verification must precede `git push origin main`.
tag_push_ln=$(grep -n 'git push origin "v${VERSION}"' .github/workflows/release.yml | head -n 1 | cut -d: -f1)
main_push_ln=$(grep -n 'git push origin main' .github/workflows/release.yml | head -n 1 | cut -d: -f1)
if [ -z "${tag_push_ln}" ] || [ -z "${main_push_ln}" ] || [ "${tag_push_ln}" -ge "${main_push_ln}" ]; then
  echo "  release.yml must push/verify the release asset before pushing main manifest"
  rel_pipe_ok=0
fi
hc_pg_ok=1
grep -q 'pgrep -x postgres' health_check.sh || {
  echo "  health_check.sh must verify a live postgres process (postgresql.service is oneshot)"
  hc_pg_ok=0
}
[ "$rel_pipe_ok" -eq 1 ] && [ "$hc_pg_ok" -eq 1 ] && echo "  OK" || FAIL=1
[ "$su_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 30. bundled CA bundle has a verified tracked update path [HARD] =="
# src/cacert.pem used to be refreshed only when a maintainer remembered to
# replace it by hand, and Upgrade_Cacert replaced the installed copy without
# checking a hash (and returned 0 on failure). Pin the curl.se sha256-verified
# updater, its schedule/workflow wiring, and the upgrade path's integrity.
ca_ok=1
[ -f update_cacert.sh ] || {
  echo "  update_cacert.sh is missing"
  ca_ok=0
}
for token in 'cacert.pem.sha256' 'failed SHA256 verification' 'cacert_updated='; do
  grep -q "${token}" update_cacert.sh || {
    echo "  update_cacert.sh is missing CA update integrity token: ${token}"
    ca_ok=0
  }
done
ca_verify_ln=$(grep -n 'failed SHA256 verification' update_cacert.sh | head -n 1 | cut -d: -f1)
ca_replace_ln=$(grep -n 'dv_atomic_replace "${work}/cacert.pem" "${CACERT_FILE}"' update_cacert.sh | head -n 1 | cut -d: -f1)
if [ -z "${ca_verify_ln}" ] || [ -z "${ca_replace_ln}" ] || [ "${ca_verify_ln}" -ge "${ca_replace_ln}" ]; then
  echo "  update_cacert.sh must verify SHA256 before replacing src/cacert.pem"
  ca_ok=0
fi
grep -q 'update_cacert.sh --apply' .github/workflows/version-drift.yml \
  && grep -q 'src/cacert.pem' .github/workflows/version-drift.yml || {
  echo "  version-drift.yml does not refresh/detect src/cacert.pem"
  ca_ok=0
}
grep -q '^cacert_updated=' versions.txt || {
  echo "  versions.txt is missing cacert_updated"
  ca_ok=0
}
upgrade_cacert_body=$(sed -n '/^Upgrade_Cacert()/,/^}/p' upgrade.sh)
printf '%s\n' "${upgrade_cacert_body}" | grep -q 'cacert.pem.sha256' \
  && printf '%s\n' "${upgrade_cacert_body}" | grep -q 'SHA256 verification' \
  && printf '%s\n' "${upgrade_cacert_body}" | grep -q 'return 1' \
  && printf '%s\n' "${upgrade_cacert_body}" | grep -q 'return 0' || {
  echo "  upgrade.sh Upgrade_Cacert no longer verifies SHA256 or reports failures"
  ca_ok=0
}
[ -f tools/test_cacert_update.sh ] && grep -rq 'test_cacert_update.sh' tools/test_offline.sh tools/offline/ || {
  echo "  tests do not cover the CA bundle update mechanism"
  ca_ok=0
}
[ "$ca_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 31. component catalog and options validation stay wired [HARD] =="
# Component metadata used to be repeated across entry points, and options.conf
# was consumed without validation until a download/build failed. Pin the
# catalog/validator files, their entry-point wiring and the health_check
# migration to the catalog.
cc_ok=1
for f in include/components.sh include/options-validate.sh; do
  [ -f "$f" ] || {
    echo "  $f is missing"
    cc_ok=0
  }
done
grep -q '^validate_options()' include/options-validate.sh || {
  echo "  include/options-validate.sh has no validate_options()"
  cc_ok=0
}
grep -q 'validate_options' install.sh && grep -q 'validate_options' upgrade.sh || {
  echo "  install.sh/upgrade.sh no longer call validate_options"
  cc_ok=0
}
grep -q 'include/components.sh' health_check.sh \
  && grep -q 'component_installed' health_check.sh \
  && grep -q 'component_service' health_check.sh \
  && grep -q 'component_version' health_check.sh || {
  echo "  health_check.sh no longer resolves services/versions through include/components.sh"
  cc_ok=0
}
grep -q 'include/components.sh' upgrade.sh \
  && grep -q 'component_version' upgrade.sh || {
  echo "  upgrade.sh no longer shows versions through include/components.sh"
  cc_ok=0
}
[ -f tools/test_options.sh ] && grep -rq 'test_options.sh' tools/test_offline.sh tools/offline/ || {
  echo "  tests do not cover the component catalog/options validator"
  cc_ok=0
}
if grep -q 'password must not contain' include/options-validate.sh; then
  echo "  validate_options rejects legacy password characters again (would block upgrade.sh/self-upgrade)"
  cc_ok=0
fi
grep -q 'legacy passwords containing' tools/test_options.sh || {
  echo "  tests no longer cover legacy password acceptance"
  cc_ok=0
}
[ "$cc_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 32. update_versions pure helpers stay shared and tested [HARD] =="
# Version comparison/classification used to live only inside the 900-line
# update_versions.sh main script with no unit tests. Pin the shared module,
# its sourcing in update_versions.sh and the offline test suite.
vu_ok=1
[ -f include/version-utils.sh ] || {
  echo "  include/version-utils.sh is missing"
  vu_ok=0
}
for fn in version_lt classify_update ver_lt_rc; do
  grep -q "^${fn}()" include/version-utils.sh || {
    echo "  include/version-utils.sh is missing ${fn}()"
    vu_ok=0
  }
done
grep -q '^\. ./include/version-utils.sh' update_versions.sh || {
  echo "  update_versions.sh no longer sources include/version-utils.sh"
  vu_ok=0
}
[ -f tools/test_version_utils.sh ] && grep -rq 'test_version_utils.sh' tools/test_offline.sh tools/offline/ || {
  echo "  tests do not cover include/version-utils.sh"
  vu_ok=0
}
core_uv_body=$(sed -n '/# --- lua-resty-core ---/,/# --- lua-resty-lrucache ---/p' update_versions.sh)
if printf '%s\n' "$core_uv_body" | grep -q 'version_lt "\$'; then
  echo "  lua-resty-core block still uses version_lt instead of rc-aware ver_lt_rc"
  vu_ok=0
fi
[ "$vu_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo "== 33. VeryNginx/vhost transactional and fail-closed guards [HARD] =="
vn_guard_ok=1
for token in '_verynginx_rollback_prefix_artifacts' \
  'verynginx_is_installed && verynginx_is_enabled' \
  '_verynginx_apply_cleaned_config'; do
  grep -qF "${token}" include/verynginx.sh || {
    echo "  include/verynginx.sh is missing guard: ${token}"
    vn_guard_ok=0
  }
done
# The per-server-block hook verification moved into its extracted python3
# helper; the fail-closed decision (incomplete blocks -> non-zero) stays there.
grep -qF 'incomplete == 0' include/verynginx_verify_hooks.py || {
  echo "  include/verynginx_verify_hooks.py is missing guard: incomplete == 0"
  vn_guard_ok=0
}
sed -n '/^Uninstall_Web()/,/^}/p' uninstall.sh | grep -q 'verynginx_is_enabled' || {
  echo "  uninstall.sh Uninstall_Web must clean up VeryNginx even when only hooks remain"
  vn_guard_ok=0
}
vu_add_body=$(sed -n '/^Add_Vhost()/,/^}/p' vhost.sh)
printf '%s\n' "$vu_add_body" | grep -q 'refusing to create an unprotected vhost' || {
  echo "  Add_Vhost must fail closed when VeryNginx hooks cannot be rendered"
  vn_guard_ok=0
}
[ "$vn_guard_ok" -eq 1 ] && echo "  OK" || FAIL=1

echo ""
[ "$FAIL" -eq 0 ] && { echo "STATIC CHECKS: PASS"; exit 0; } || { echo "STATIC CHECKS: FAIL"; exit 1; }
