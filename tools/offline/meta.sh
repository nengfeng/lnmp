#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# release/CLI consistency, self-upgrade/checksum/version-utils delegates
# Extracted from the former monolithic tools/test_offline.sh; runs standalone
# and is executed by tools/test_offline.sh for CI.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_lib.sh"

echo "== upgrade.sh validates every parser-assigned version =="
# Each option's parser test is a PREFIX match (^N.N.N with no trailing
# anchor), so it accepts "8.4.3.1" and only validate_version's ANCHORED
# pattern can reject that. A variable the parser fills from $2 but the validate
# block never checks is therefore silently unvalidated - which is how --db and
# --phpmyadmin shipped: `--db 8.4.3.1` reached the upgrade untouched while
# `--nginx 1.28.2.1` was refused. Assert it per variable so a newly parsed
# flag cannot regress, and let literal assignments (NEW_*_ver=latest) exempt
# themselves by never matching the parser pattern.
_validated=$(grep -oE 'validate_version "\$\{NEW_[A-Za-z_]*\}' "$ROOT/upgrade.sh" | grep -oE 'NEW_[A-Za-z_]*' | sort -u)
while IFS= read -r _v; do
  [ -z "${_v}" ] && continue
  if grep -qx "${_v}" <<< "${_validated}"; then
    ok "${_v}: parsed from \$2 and checked by validate_version"
  else
    ko "${_v}: parsed from \$2 but never passed to validate_version"
  fi
done < <(grep -oE 'NEW_[A-Za-z_]*=\$2' "$ROOT/upgrade.sh" | sed 's/=.*//' | sort -u)
unset _validated _v

echo "== install.sh CLI surface: parser, --help and README agree =="
# Three surfaces describe the same command line: parse_args' case labels
# (what is accepted), Show_Help (what --help prints) and the README parameter
# table (what the docs promise). Each has drifted alone before -- the help
# text omitted -V and -h, advertised a --mphp_ver range the parser refuses,
# and 15 of the 23 options were missing from the README. Tokens keep digits
# or --md5sum would be compared as --md.
_parser_opts=$(sed -n '/^parse_args() {/,/^}/p' "$ROOT/install.sh" | grep -E '^[[:space:]]+(-[a-zA-Z]|--)' | grep -oE '\-\-[a-z0-9_]+' | sort -u)
_help_opts=$(sed -n '/^Show_Help() {/,/^}/p' "$ROOT/install.sh" | grep -oE '(^|[[:space:]])--[a-z0-9_]+' | tr -d ' ' | sort -u)
_readme_opts=$(grep -E '^\| `--' "$ROOT/README.md" | grep -oE '\-\-[a-z0-9_]+' | sort -u)
_gap=$(comm -23 <(echo "$_parser_opts") <(echo "$_help_opts") | tr '\n' ' ')
[ -z "${_gap}" ] && ok "every option the parser accepts is printed by --help" || ko "accepted by the parser but absent from --help: ${_gap}"
_gap=$(comm -13 <(echo "$_parser_opts") <(echo "$_help_opts") | tr '\n' ' ')
[ -z "${_gap}" ] && ok "--help advertises no option the parser rejects" || ko "--help lists options the parser does not accept: ${_gap}"
_gap=$(comm -23 <(echo "$_parser_opts") <(echo "$_readme_opts") | tr '\n' ' ')
[ -z "${_gap}" ] && ok "README parameter table covers every parser option" || ko "parser options with no README row: ${_gap}"
unset _parser_opts _help_opts _readme_opts _gap

echo "== upgrade.sh reports component failures through its exit status =="
grep -q '^exit ${upgrade_failed}$' "$ROOT/upgrade.sh" \
  && ok "upgrade.sh exits with the accumulated failure status" \
  || ko "upgrade.sh no longer exits with upgrade_failed"
grep -q 'upgrade_failed=1' "$ROOT/upgrade.sh" \
  && ok "upgrade.sh records component failures" \
  || ko "upgrade.sh does not record component failures"


echo "== CLI guards, secret handling, health_check --fix and backup failures =="
if bash "$ROOT/tools/test_hardening.sh"; then
  ok "hardening regression tests passed"
else
  ko "hardening regression tests failed"
fi

echo "== release metadata preparation (tools/prepare_release.sh) =="
if bash "$ROOT/tools/test_prepare_release.sh"; then
  ok "release metadata tests passed"
else
  ko "release metadata tests failed"
fi

echo "== self-upgrade integrity (include/upgrade_script.sh) =="
if bash "$ROOT/tools/test_upgrade_script.sh"; then
  ok "self-upgrade integrity tests passed"
else
  ko "self-upgrade integrity tests failed"
fi

echo "== CA bundle update mechanism (update_cacert.sh / Upgrade_Cacert) =="
if bash "$ROOT/tools/test_cacert_update.sh"; then
  ok "CA bundle update tests passed"
else
  ko "CA bundle update tests failed"
fi

echo "== component checksum refresh failure handling (update_checksums.sh) =="
if bash "$ROOT/tools/test_update_checksums.sh"; then
  ok "update_checksums tests passed"
else
  ko "update_checksums tests failed"
fi

echo "== component catalog and options.conf validation =="
if bash "$ROOT/tools/test_options.sh"; then
  ok "component/options tests passed"
else
  ko "component/options tests failed"
fi

echo "== version comparison helpers (include/version-utils.sh) =="
if bash "$ROOT/tools/test_version_utils.sh"; then
  ok "version-utils tests passed"
else
  ko "version-utils tests failed"
fi

echo "== restore safety (restore.sh) =="
if bash "$ROOT/tools/test_restore.sh"; then
  ok "restore tests passed"
else
  ko "restore tests failed"
fi

offline_summary "release/CLI consistency, self-upgrade/checksum/version-utils delegates"
