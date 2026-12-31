#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# allocator/password-escaping/dependency-install logic
# Extracted from the former monolithic tools/test_offline.sh; runs standalone
# and is executed by tools/test_offline.sh for CI.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_lib.sh"

echo "== allocator (init_allocator) =="
cd "$current_dir"
unset allocator_ldflag allocator_so allocator_name allocator_option
allocator_option=1; init_allocator
[ -z "${allocator_ldflag}" ] && [ -z "${allocator_so}" ] && ok "option 1 (none) -> empty ldflag/so" || ko "none should leave flags empty"
[ "${allocator_ldflag--ljemalloc}" = "" ] && ok "none -> build flag contributes nothing" || ko "none leaked a build flag"
unset allocator_option; init_allocator
[ "$allocator_option" = "3" ] && [ "$allocator_ldflag" = "-ljemalloc" ] && ok "unset -> jemalloc default (matches options.conf)" || ko "default should be jemalloc (got opt=$allocator_option ldflag=$allocator_ldflag)"

echo "== escape_password =="
esc="$(escape_password 'a&b')"
[ "$esc" = 'a\&b' ] && ok "'&' is escaped for sed replacement" || ko "escape_password did not escape & (got [$esc])"

echo "== resolve_pkg_name / pkg_exists (t64 renames) =="
# Emulate the apt index faithfully; this is the distinction that killed the
# Ubuntu 24.04 preflight and, later, the debian:13 one. 'apt-cache show' answers
# for names the archive does not ship, and it is wrong in both directions:
#   REAL     -- the release ships it: stdout is the 'Package: <name>' stanza.
#   PROVIDED -- gone from the archive, but another package still Provides it
#               (libglib2.0-0t64 does for libglib2.0-0). Modeled as the hardest
#               false positive: the PROVIDER's stanza is printed and apt-cache
#               exits 0. (The debian:13 CI log shows the real thing is even
#               easier -- the rename to libglib2.0-0t64 fired under the old
#               exit-code test, so there no stanza is printed at all and the
#               exit is non-zero. Either way the requested name must not match.)
#   REFERRED -- gone, with no provider, only a stale dependency mention
#               (multiverse libodpic4 still Recommends libaio1). apt gets a
#               version-less placeholder, prints only an N: notice on stderr and
#               EXITS 0 -- which is how the old test passed libaio1 on Ubuntu
#               24.04 and let apt-get be the one to catch it.
# Neither the exit code nor the presence of *a* stanza decides it; only the
# requested name's own Package field does. The pre-2ee3e02 stub returned 1 for
# the last two cases, which is why every test passed while the distro run died.
REAL=" libaio1t64 libglib2.0-0t64 libncurses6 libidn-dev libaio-dev "
PROVIDED=" libglib2.0-0 "
REFERRED=" libaio1 "
apt-cache(){
  [ "$1" = "show" ] || return 1
  case " ${REAL} " in *" $2 "*) echo "Package: $2"; return 0 ;; esac
  case " ${PROVIDED} " in *" $2 "*) echo "Package: ${2}t64"; echo "Provides: $2"; return 0 ;; esac
  case " ${REFERRED} " in *" $2 "*) return 0 ;; esac   # exit 0, no stdout stanza
  return 1
}
pkg_exists libaio1t64 && ok "a package the release ships exists" || ko "real package not found"
if pkg_exists libglib2.0-0; then ko "a provider's stanza was taken for the requested package"; else ok "a provided-only name is not an existing package"; fi
if pkg_exists libaio1; then ko "a merely-referenced name was treated as an existing package"; else ok "a merely-referenced name is not an existing package"; fi
if pkg_exists absent-pkg; then ko "an absent name was treated as existing"; else ok "an absent name is not an existing package"; fi
[ "$(resolve_pkg_name libaio1)" = "libaio1t64" ] && ok "referenced-only old name resolves to its t64 name" || ko "t64 rename not resolved (got $(resolve_pkg_name libaio1))"
[ "$(resolve_pkg_name libglib2.0-0)" = "libglib2.0-0t64" ] && ok "provided-only old name resolves to its t64 name" || ko "libglib2.0-0 t64 rename not resolved"
[ "$(resolve_pkg_name libncurses6)" = "libncurses6" ] && ok "name shipped as-is is not rewritten" || ko "unchanged name was rewritten"
[ "$(resolve_pkg_name absent-pkg)" = "absent-pkg" ] && ok "unknown name is passed through so apt reports it" || ko "unknown name was rewritten"
REAL=" libaio1 libglib2.0-0 libidn-dev "
PROVIDED=""
REFERRED=""
[ "$(resolve_pkg_name libaio1)" = "libaio1" ] && ok "pre-t64 release keeps the original name" || ko "old name was rewritten on a pre-t64 release"

echo "== resolve_and_install_deps (shared dependency install flow) =="
_saved_resolve=$(declare -f resolve_pkg_name)
_saved_apt=$(declare -f apt_install_packages)
resolve_pkg_name(){ case "$1" in libaio1) echo "libaio1t64" ;; *) echo "$1" ;; esac; }
apt_install_packages(){ printf 'APT:%s\n' "$*"; }
out="$(resolve_and_install_deps "libaio1 libzip-dev" "extra-pkg" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "resolve_and_install_deps installs the combined list" || ko "resolve_and_install_deps failed"
[ "$(printf '%s\n' "$out" | grep -c '^APT:')" -eq 1 ] && printf '%s\n' "$out" | grep -q '^APT:libaio1t64 libzip-dev extra-pkg$' \
  && ok "resolve_and_install_deps resolves every package and passes names to apt" || ko "unexpected apt invocation [$out]"
case "$out" in *"libaio1 -> libaio1t64"*) ok "resolve_and_install_deps logs package renames" ;; *) ko "package rename was not reported" ;; esac
apt_install_packages(){ printf 'APT:%s\n' "$*"; return 1; }
resolve_and_install_deps "libaio1" "" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "resolve_and_install_deps propagates apt failure" || ko "resolve_and_install_deps swallowed apt failure"
eval "$_saved_resolve"
eval "$_saved_apt"
unset _saved_resolve _saved_apt out rc

echo "== _extract_tar =="
cd "$current_dir/src"
rm -rf goodpkg-1.0 goodpkg-1.0.tar.gz
if _extract_tar "nonexistent-1.0.tar.gz"; then ko "missing tarball should fail"; else ok "missing tarball returns non-zero"; fi
mkdir -p goodpkg-1.0; echo hi > goodpkg-1.0/f.txt; tar czf goodpkg-1.0.tar.gz -C "$current_dir/src" goodpkg-1.0; rm -rf goodpkg-1.0
if _extract_tar "goodpkg-1.0.tar.gz"; then [ -d goodpkg-1.0 ] && ok "present tarball extracts ok" || ko "extracted dir missing"; else ko "present tarball should succeed"; fi

echo "== apt_install_packages (apt decides, apt-cache is advisory) =="
# apt-cache has answered "no such package" for names the archive really ships
# (Debian 13: libxml2, libxml2-dev, libevent-dev, libxslt1-dev, rsync), so the
# pre-check must not be able to fail the list. It only reports what apt-cache
# missed; apt-get's exit status decides. A package apt truly cannot install
# still fails the list, with apt's own error line naming it.
REAL=" libzip-dev "
REFERRED=" libaio1 "
APTGET_LOG="$work/aptget.log"
rm -f "$APTGET_LOG"
apt-cache(){
  [ "$1" = "show" ] || return 1
  case " ${REAL} " in *" $2 "*) echo "Package: $2"; return 0 ;; esac
  case " ${REFERRED} " in *" $2 "*) return 0 ;; esac   # exit 0, no stdout stanza
  return 1
}
apt-get(){
  echo "$*" >> "$APTGET_LOG"
  case " $* " in *" ghostpkg "*) echo "E: Unable to locate package ghostpkg" >&2; return 100 ;; esac
  return 0
}
out="$(apt_install_packages libzip-dev 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "all-known list installs cleanly" || ko "known-only list failed [$out]"
case "$out" in *"apt-cache does not list"*) ko "clean list raised a false advisory [$out]" ;; *) ok "clean list raises no advisory" ;; esac
out="$(apt_install_packages libaio1 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "an apt-cache miss alone cannot fail the list" || ko "apt-cache miss failed the list [$out]"
case "$out" in *libaio1*) ok "the missed name is still surfaced for the log" ;; *) ko "missed name not reported [$out]" ;; esac
out="$(apt_install_packages ghostpkg 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok "a package apt cannot install fails the list" || ko "apt failure was accepted"
case "$out" in *"E: Unable to locate package ghostpkg"*) ok "apt's own error names the failing package" ;; *) ko "apt error missing [$out]" ;; esac
out="$(apt_install_packages libzip-dev ghostpkg 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok "a mixed list still fails on the apt failure" || ko "mixed list passed despite an apt failure"


offline_summary "allocator/password-escaping/dependency-install logic"
