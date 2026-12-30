#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# BLOG:  https://github.com/nengfeng/lnmp
#
# Pure version-comparison helpers shared by update_versions.sh (kept
# separate from the network scraping so they can be unit-tested offline).

# Helper: compare version strings (returns 1 if $1 < $2)
version_lt() {
  [ "$(printf '%s\n' "$1" "$2" | sort -V | head -n1)" == "$1" ] && [ "$1" != "$2" ]
}

# Helper: classify update type
# For major version tracking: only first number is "major"
# Returns: "same" "minor" "major" "older"
classify_update() {
  local current="$1" latest="$2"
  [[ "$current" == "$latest" ]] && echo "same" && return

  # Direction first: if current is not older than latest, it is a downgrade
  # (or already covered by "same" above), never an upgrade. Without this the
  # "major" branch below fired on cur_major > lat_major too, misreporting a
  # rollback (e.g. 9.7.2 vs 8.4.11) as "major update available".
  if ! version_lt "$current" "$latest"; then
    echo "older"
    return
  fi

  local cur_major lat_major
  cur_major=$(echo "$current" | cut -d. -f1)
  lat_major=$(echo "$latest" | cut -d. -f1)

  if [ "$cur_major" != "$lat_major" ]; then
    echo "major"  # Different major version (e.g., PHP 8.4 → 8.5)
  else
    echo "minor"  # Same major, newer (e.g., PHP 8.5.3 → 8.5.4)
  fi
}

# Helper: rc-aware version less-than
# sort -V ranks 0.10.32rc4 AFTER 0.10.32, but semantically an rc precedes
# the stable release of the same base version
ver_lt_rc() {
  local a="$1" b="$2"
  [[ "$a" == "$b" ]] && return 1
  local a_base="${a%%rc*}" b_base="${b%%rc*}"
  if [ "$a_base" == "$b_base" ]; then
    # Same base version: rc < stable, and rcN < rcM by their N/M numbers.
    # (The previous form only caught "rc vs non-rc", so rc4 < rc5 silently
    # returned false and an rc bump was misreported as "up to date".)
    local a_rc="${a#*rc}" b_rc="${b#*rc}"
    if [[ "$a" == *rc* ]] && [[ "$b" == *rc* ]]; then
      [ "$a_rc" -lt "$b_rc" ] 2>/dev/null
    else
      [[ "$a" == *rc* ]] && [[ "$b" != *rc* ]]
    fi
  else
    version_lt "$a_base" "$b_base"
  fi
}
