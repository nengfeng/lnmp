#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Prepare or verify release metadata consistency.
#
# A release has to keep three facts in lockstep:
#   - install.sh version() and its updated date
#   - CHANGELOG.md's top numbered heading (`## [X.Y.Z] - YYYY-MM-DD`)
#   - CHANGELOG.md's link references ([Unreleased] / [X.Y.Z])
# Historically the release workflow only sed-updated install.sh, leaving the
# CHANGELOG to be promoted by hand (and the docs to drift).
#
# Usage:
#   tools/prepare_release.sh <version> [YYYY-MM-DD]   promote [Unreleased]
#   tools/prepare_release.sh --dry-run <version> [YYYY-MM-DD]
#                                       preview the promotion without writing
#   tools/prepare_release.sh --check                  verify the tree
#   tools/prepare_release.sh --check-rebuild          verify the tree and that
#                                                     [Unreleased] is empty
#   tools/prepare_release.sh --notes <version>        print the CHANGELOG body
#                                                     of [version] (release notes)
#
# LNMP_RELEASE_ROOT overrides the repository root (used by offline tests).

set -u

ROOT="${LNMP_RELEASE_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
CHANGELOG="${ROOT}/CHANGELOG.md"
INSTALL="${ROOT}/install.sh"
REPO_URL="https://github.com/nengfeng/lnmp"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

install_version() {
  sed -n 's/^  echo "version: \([0-9][0-9.]*\)"$/\1/p' "$INSTALL" | head -n 1 | tr -d '\r'
}

install_date() {
  sed -n 's/^  echo "updated date: \(.*\)"$/\1/p' "$INSTALL" | head -n 1 | tr -d '\r'
}

check_consistency() {
  local ver date heading head_ver head_date unrel_ln ver_ln ver_esc
  [ -f "$CHANGELOG" ] || die "CHANGELOG.md not found at ${CHANGELOG}"
  [ -f "$INSTALL" ] || die "install.sh not found at ${INSTALL}"

  ver=$(install_version)
  [ -n "$ver" ] || die "install.sh version() not found"
  [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "install.sh version '${ver}' is not X.Y.Z"
  date=$(install_date)
  [[ "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "install.sh updated date '${date}' is not YYYY-MM-DD"

  unrel_ln=$(sed 's/\r$//' "$CHANGELOG" | grep -n '^## \[Unreleased\]$' | head -n 1 | cut -d: -f1)
  [ -n "$unrel_ln" ] || die "CHANGELOG.md has no '## [Unreleased]' heading"

  heading=$(sed 's/\r$//' "$CHANGELOG" \
    | grep -E '^## \[[0-9]+\.[0-9]+\.[0-9]+\] - [0-9]{4}-[0-9]{2}-[0-9]{2}$' \
    | head -n 1)
  [ -n "$heading" ] || die "CHANGELOG.md has no dated release heading"
  ver_ln=$(sed 's/\r$//' "$CHANGELOG" \
    | grep -nE '^## \[[0-9]+\.[0-9]+\.[0-9]+\] - [0-9]{4}-[0-9]{2}-[0-9]{2}$' \
    | head -n 1 | cut -d: -f1)
  [ "$unrel_ln" -lt "$ver_ln" ] || die "CHANGELOG.md must list [Unreleased] before the latest release"

  head_ver=${heading#*[}
  head_ver=${head_ver%%]*}
  head_date=${heading##* - }

  [ "$head_ver" = "$ver" ] \
    || die "version drift: install.sh says ${ver} but CHANGELOG latest heading is ${head_ver}"
  [ "$head_date" = "$date" ] \
    || die "date drift: install.sh says ${date} but CHANGELOG latest heading is ${head_date}"

  ver_esc=${ver//./\\.}
  if ! sed 's/\r$//' "$CHANGELOG" \
    | grep -qxF "[Unreleased]: ${REPO_URL}/compare/v${ver}...HEAD"; then
    die "CHANGELOG.md [Unreleased] link must point at compare/v${ver}...HEAD"
  fi
  if ! sed 's/\r$//' "$CHANGELOG" \
    | grep -qE "^\[${ver_esc}\]: ${REPO_URL}/compare/v[0-9]+\.[0-9]+\.[0-9]+\.\.\.v${ver_esc}$"; then
    die "CHANGELOG.md is missing the compare link for [${ver}]"
  fi
}

prepare_release() {
  local ver=$1 date=${2:-$(date +%Y-%m-%d)}
  local current old_link new_un new_ver tmp
  [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must be X.Y.Z, got '${ver}'"
  [[ "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "date must be YYYY-MM-DD, got '${date}'"
  [ -f "$CHANGELOG" ] || die "CHANGELOG.md not found at ${CHANGELOG}"
  [ -f "$INSTALL" ] || die "install.sh not found at ${INSTALL}"

  current=$(install_version)
  [ -n "$current" ] || die "install.sh version() not found"
  [ "$current" != "$ver" ] || die "install.sh already reads ${ver}; use --check or rebuild"

  [ "$(sed 's/\r$//' "$CHANGELOG" | grep -c '^## \[Unreleased\]$')" -eq 1 ] \
    || die "CHANGELOG.md must contain exactly one '## [Unreleased]' heading"
  if sed 's/\r$//' "$CHANGELOG" | grep -qE "^## \[${ver//./\\.}\] "; then
    die "CHANGELOG.md already has a section for [${ver}]"
  fi

  old_link="[Unreleased]: ${REPO_URL}/compare/v${current}...HEAD"
  if ! sed 's/\r$//' "$CHANGELOG" | grep -qxF "$old_link"; then
    die "CHANGELOG.md [Unreleased] link is not '${old_link}' (CHANGELOG and install.sh out of sync)"
  fi
  new_un="${REPO_URL}/compare/v${ver}...HEAD"
  new_ver="${REPO_URL}/compare/v${current}...v${ver}"

  tmp=$(mktemp "${CHANGELOG}.XXXXXX") || die "mktemp failed"
  chmod --reference="${CHANGELOG}" "${tmp}" || die "failed to preserve CHANGELOG.md permissions"
  trap 'rm -f "${tmp}"' EXIT
  awk -v ver="$ver" -v date="$date" -v old_link="$old_link" \
      -v new_un="$new_un" -v new_ver="$new_ver" '
    {
      cr = (substr($0, length($0), 1) == "\r") ? "\r" : ""
      line = $0
      sub(/\r$/, "", line)
      if (line == "## [Unreleased]") {
        printf "## [Unreleased]%s\n%s\n## [%s] - %s%s\n", cr, cr, ver, date, cr
        next
      }
      if (line == old_link) {
        printf "[Unreleased]: %s%s\n", new_un, cr
        printf "[%s]: %s%s\n", ver, new_ver, cr
        next
      }
      printf "%s%s\n", line, cr
    }
  ' "$CHANGELOG" > "$tmp" || die "failed to rewrite CHANGELOG.md"
  mv "$tmp" "$CHANGELOG" || die "failed to replace CHANGELOG.md"
  trap - EXIT

  sed -i "s@^  echo \"version: .*\"@  echo \"version: ${ver}\"@" "$INSTALL" \
    || die "failed to update install.sh version"
  sed -i "s@^  echo \"updated date: .*\"@  echo \"updated date: ${date}\"@" "$INSTALL" \
    || die "failed to update install.sh updated date"

  check_consistency
  echo "Released ${ver} (${date}): CHANGELOG.md and install.sh are consistent."
}

check_rebuild_ready() {
  local ver
  check_consistency
  ver=$(install_version)
  if sed 's/\r$//' "$CHANGELOG" | awk '
    /^## \[Unreleased\]$/ { in_unrel = 1; next }
    /^## \[/ { in_unrel = 0 }
    in_unrel && NF { found = 1 }
    END { exit(found ? 0 : 1) }
  '; then
    die "CHANGELOG.md [Unreleased] has pending entries; fold them into [${ver}] before rebuild, or release a new version"
  fi
  echo "Release rebuild metadata check: PASS"
}

# Print the CHANGELOG body of the [version] section (without the heading),
# trimmed of surrounding blank lines, for use as GitHub release notes.
# rc 0 only when the section exists and has non-blank content, so callers
# (the release workflow) can fall back to the annotated tag message.
print_release_notes() {
  local ver=$1 body
  [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  [ -f "$CHANGELOG" ] || return 1
  body=$(sed 's/\r$//' "$CHANGELOG" | awk -v ver="## [${ver}]" '
    index($0, ver) == 1 { found = 1; next }
    # End the section at the next heading - or at a link-reference line,
    # which terminates the last section too (no further heading follows).
    found && (/^## \[/ || /^\[[^]]*\]: /) { exit }
    found { print }
  ')
  body=${body#"${body%%[![:space:]]*}"}
  body=${body%"${body##*[![:space:]]}"}
  [ -n "$body" ] || return 1
  printf '%s\n' "$body"
}

# Same validations as prepare_release, then print the planned edits instead of
# applying them. Lets a human review the promotion (headings, compare links,
# install.sh version/date) before anything touches disk.
dry_run_release() {
  local ver=$1 date=${2:-$(date +%Y-%m-%d)}
  local current old_link new_un new_ver pending
  [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must be X.Y.Z, got '${ver}'"
  [[ "$date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "date must be YYYY-MM-DD, got '${date}'"
  [ -f "$CHANGELOG" ] || die "CHANGELOG.md not found at ${CHANGELOG}"
  [ -f "$INSTALL" ] || die "install.sh not found at ${INSTALL}"

  current=$(install_version)
  [ -n "$current" ] || die "install.sh version() not found"
  [ "$current" != "$ver" ] || die "install.sh already reads ${ver}"

  [ "$(sed 's/\r$//' "$CHANGELOG" | grep -c '^## \[Unreleased\]$')" -eq 1 ] \
    || die "CHANGELOG.md must contain exactly one '## [Unreleased]' heading"
  if sed 's/\r$//' "$CHANGELOG" | grep -qE "^## \[${ver//./\\.}\] "; then
    die "CHANGELOG.md already has a section for [${ver}]"
  fi
  old_link="[Unreleased]: ${REPO_URL}/compare/v${current}...HEAD"
  if ! sed 's/\r$//' "$CHANGELOG" | grep -qxF "$old_link"; then
    die "CHANGELOG.md [Unreleased] link is not '${old_link}' (CHANGELOG and install.sh out of sync)"
  fi
  new_un="${REPO_URL}/compare/v${ver}...HEAD"
  new_ver="${REPO_URL}/compare/v${current}...v${ver}"

  pending=$(sed 's/\r$//' "$CHANGELOG" | awk '
    /^## \[Unreleased\]$/ { in_unrel = 1; next }
    /^## \[/ { in_unrel = 0 }
    in_unrel && NF { n++ }
    END { print n + 0 }
  ')

  echo "DRY RUN - no files were modified. Planned changes for ${ver} (${date}):"
  echo "  CHANGELOG.md:"
  echo "    '## [Unreleased]' is followed by a new '## [${ver}] - ${date}' heading"
  echo "    (currently ${pending} non-empty [Unreleased] line(s) will fall under it)"
  echo "    link '${old_link}' becomes:"
  echo "      [Unreleased]: ${new_un}"
  echo "      [${ver}]: ${new_ver}"
  echo "  install.sh:"
  echo "    version: ${current} -> ${ver}"
  echo "    updated date: $(install_date) -> ${date}"
}

if [ "${1:-}" = "--check" ]; then
  check_consistency
  echo "Release metadata check: PASS"
  exit 0
fi
if [ "${1:-}" = "--check-rebuild" ]; then
  check_rebuild_ready
  exit 0
fi
if [ "${1:-}" = "--dry-run" ]; then
  shift
  if [ "$#" -ge 1 ] && [ "$#" -le 2 ]; then
    dry_run_release "$@"
    exit 0
  fi
  echo "Usage: $0 --dry-run <version> [YYYY-MM-DD]" >&2
  exit 2
fi
if [ "${1:-}" = "--notes" ]; then
  [ -n "${2:-}" ] || die "--notes requires a version argument"
  print_release_notes "$2" || die "no non-empty [${2}] section in CHANGELOG.md"
  exit 0
fi
if [ "$#" -ge 1 ] && [ "$#" -le 2 ]; then
  prepare_release "$@"
  exit 0
fi
echo "Usage: $0 <version> [YYYY-MM-DD]" >&2
echo "       $0 --dry-run <version> [YYYY-MM-DD]" >&2
echo "       $0 --check" >&2
echo "       $0 --check-rebuild" >&2
echo "       $0 --notes <version>" >&2
exit 2
