#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline tests for tools/prepare_release.sh (called by tools/test_offline.sh).
# Run: tools/test_prepare_release.sh

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# shellcheck source=test_lib.sh
. "$(cd "$(dirname "$0")" && pwd)/test_lib.sh"

make_fixture() {
  local dir=$1
  rm -rf "$dir"
  mkdir -p "$dir"
  cat > "$dir/install.sh" <<'EOF'
#!/bin/bash
version() {
  echo "version: 1.8.0"
  echo "updated date: 2026-12-29"
}
EOF
  cat > "$dir/CHANGELOG.md" <<'EOF'
# Changelog

## [Unreleased]

### 新增

- Unreleased item

## [1.8.0] - 2026-12-29

- Released item

[Unreleased]: https://github.com/nengfeng/lnmp/compare/v1.8.0...HEAD
[1.8.0]: https://github.com/nengfeng/lnmp/compare/v1.7.12...v1.8.0
EOF
  chmod 644 "$dir/CHANGELOG.md"
}

# 1. A consistent fixture passes --check.
fx="$work/consistent"
make_fixture "$fx"
if LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" --check >/dev/null 2>&1; then
  ok "prepare_release --check accepts a consistent tree"
else
  ko "prepare_release --check rejected a consistent tree"
fi

# 1b. Rebuild refuses a tree with pending [Unreleased] entries.
if LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" --check-rebuild >/dev/null 2>&1; then
  ko "prepare_release --check-rebuild accepted pending [Unreleased] entries"
else
  ok "prepare_release --check-rebuild rejects pending [Unreleased] entries"
fi

# 2. Version drift is rejected.
fx="$work/version-drift"
make_fixture "$fx"
sed -i 's/echo "version: 1.8.0"/echo "version: 1.9.0"/' "$fx/install.sh"
if LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" --check >/dev/null 2>&1; then
  ko "prepare_release --check missed install.sh/CHANGELOG version drift"
else
  ok "prepare_release --check rejects install.sh/CHANGELOG version drift"
fi

# 3. Date drift is rejected.
fx="$work/date-drift"
make_fixture "$fx"
sed -i 's/echo "updated date: 2026-12-29"/echo "updated date: 2026-12-30"/' "$fx/install.sh"
if LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" --check >/dev/null 2>&1; then
  ko "prepare_release --check missed install.sh/CHANGELOG date drift"
else
  ok "prepare_release --check rejects install.sh/CHANGELOG date drift"
fi

# 4. Missing/stale CHANGELOG compare links are rejected.
fx="$work/link-drift"
make_fixture "$fx"
sed -i 's@compare/v1.8.0\.\.\.HEAD@compare/v1.7.12...HEAD@' "$fx/CHANGELOG.md"
if LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" --check >/dev/null 2>&1; then
  ko "prepare_release --check missed a stale [Unreleased] compare link"
else
  ok "prepare_release --check rejects a stale [Unreleased] compare link"
fi

# 5. Preparing a release promotes [Unreleased] and keeps a fresh empty one.
fx="$work/prepare"
make_fixture "$fx"
if LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" 1.9.0 2027-01-01 >/dev/null 2>&1 \
  && grep -q '^  echo "version: 1.9.0"$' "$fx/install.sh" \
  && grep -q '^  echo "updated date: 2027-01-01"$' "$fx/install.sh" \
  && sed 's/\r$//' "$fx/CHANGELOG.md" | grep -qx '## \[Unreleased\]' \
  && sed 's/\r$//' "$fx/CHANGELOG.md" | grep -qx '## \[1.9.0\] - 2027-01-01' \
  && sed 's/\r$//' "$fx/CHANGELOG.md" | grep -q '^- Unreleased item$' \
  && sed 's/\r$//' "$fx/CHANGELOG.md" | grep -qxF \
       '[Unreleased]: https://github.com/nengfeng/lnmp/compare/v1.9.0...HEAD' \
  && sed 's/\r$//' "$fx/CHANGELOG.md" | grep -qxF \
       '[1.9.0]: https://github.com/nengfeng/lnmp/compare/v1.8.0...v1.9.0' \
  && [ "$(stat -c '%a' "$fx/CHANGELOG.md")" = "644" ]; then
  ok "prepare_release promotes [Unreleased] into [1.9.0] with compare links and preserves file mode"
else
  ko "prepare_release did not promote [Unreleased]/links correctly"
fi

# 6. The prepared tree passes --check/--check-rebuild and the old section stays intact.
if LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" --check >/dev/null 2>&1 \
  && LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" --check-rebuild >/dev/null 2>&1 \
  && sed 's/\r$//' "$fx/CHANGELOG.md" | grep -qx '## \[1.8.0\] - 2026-12-29' \
  && sed 's/\r$//' "$fx/CHANGELOG.md" | grep -qxF \
       '[1.8.0]: https://github.com/nengfeng/lnmp/compare/v1.7.12...v1.8.0'; then
  ok "prepared tree passes --check and preserves the previous release section"
else
  ko "prepared tree did not pass --check or lost the previous release section"
fi

# 7. Re-preparing the same version fails instead of duplicating headings.
if LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" 1.9.0 2027-01-01 >/dev/null 2>&1; then
  ko "prepare_release allowed releasing the same version twice"
else
  ok "prepare_release refuses to release the same version twice"
fi

# 8. CRLF working trees are preserved by prepare_release.
fx="$work/crlf"
make_fixture "$fx"
sed -i 's/$/\r/' "$fx/CHANGELOG.md"
if LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" 2.0.0 2027-02-02 >/dev/null 2>&1 \
  && sed 's/\r$//' "$fx/CHANGELOG.md" | grep -qx '## \[2.0.0\] - 2027-02-02' \
  && [ "$(grep -c $'\r$' "$fx/CHANGELOG.md")" -eq "$(wc -l < "$fx/CHANGELOG.md")" ]; then
  ok "prepare_release preserves CRLF line endings in CHANGELOG.md"
else
  ko "prepare_release did not preserve CRLF line endings"
fi

# 8b. --dry-run previews the same promotion without touching any file.
fx="$work/dry-run"
make_fixture "$fx"
before_cl=$(cat "$fx/CHANGELOG.md")
before_in=$(cat "$fx/install.sh")
if out=$(LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" --dry-run 1.9.0 2027-01-01 2>&1); then
  if printf '%s' "$out" | grep -q 'DRY RUN - no files were modified' \
     && printf '%s' "$out" | grep -q '## \[1.9.0\] - 2027-01-01' \
     && printf '%s' "$out" | grep -qF '[Unreleased]: https://github.com/nengfeng/lnmp/compare/v1.9.0...HEAD' \
     && printf '%s' "$out" | grep -qF '[1.9.0]: https://github.com/nengfeng/lnmp/compare/v1.8.0...v1.9.0' \
     && printf '%s' "$out" | grep -q 'version: 1.8.0 -> 1.9.0' \
     && printf '%s' "$out" | grep -q 'updated date: 2026-12-29 -> 2027-01-01' \
     && [ "$(cat "$fx/CHANGELOG.md")" = "$before_cl" ] \
     && [ "$(cat "$fx/install.sh")" = "$before_in" ]; then
    ok "prepare_release --dry-run previews headings/links/version without writing"
  else
    ko "prepare_release --dry-run output missed the planned changes: $(printf '%s' "$out" | head -3 | tr '\n' ' ')"
  fi
else
  ko "prepare_release --dry-run failed on a promotable tree: $(printf '%s' "$out" | tail -1)"
fi

# 8c. --dry-run still refuses the invalid cases (no section duplication preview).
fx="$work/dry-run-dup"
make_fixture "$fx"
sed -i 's@^## \[1.8.0\] - 2026-12-29@## [1.9.0] - 2026-12-29@' "$fx/CHANGELOG.md"
if LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" --dry-run 1.9.0 >/dev/null 2>&1; then
  ko "prepare_release --dry-run accepted an already-released version"
else
  ok "prepare_release --dry-run refuses to preview an already-released version"
fi

# 9. --notes prints the version section body without the heading and blanks.
if notes=$(LNMP_RELEASE_ROOT="$work/consistent" bash "$ROOT/tools/prepare_release.sh" --notes 1.8.0 2>/dev/null) \
  && [ "$notes" = "- Released item" ]; then
  ok "prepare_release --notes prints the section body trimmed of heading and blanks"
else
  ko "prepare_release --notes output wrong: $(printf '%s' "$notes" | head -2 | tr '\n' ' ')"
fi

# 9b. --notes works on the just-promoted section (multi-line body) and on a CRLF tree.
promoted="### 新增

- Unreleased item"
if notes=$(LNMP_RELEASE_ROOT="$work/prepare" bash "$ROOT/tools/prepare_release.sh" --notes 1.9.0 2>/dev/null) \
  && [ "$notes" = "$promoted" ]; then
  ok "prepare_release --notes reads a freshly promoted section"
else
  ko "prepare_release --notes missed the freshly promoted section: $(printf '%s' "$notes" | head -2 | tr '\n' ' ')"
fi
if notes=$(LNMP_RELEASE_ROOT="$work/crlf" bash "$ROOT/tools/prepare_release.sh" --notes 2.0.0 2>/dev/null) \
  && [ "$notes" = "$promoted" ]; then
  ok "prepare_release --notes strips CRLF line endings"
else
  ko "prepare_release --notes did not handle a CRLF CHANGELOG: $(printf '%s' "$notes" | head -2 | tr '\n' ' ')"
fi

# 9c. --notes refuses missing versions and empty sections.
fx="$work/empty-section"
make_fixture "$fx"
sed -i '/^- Released item$/d' "$fx/CHANGELOG.md"
if LNMP_RELEASE_ROOT="$fx" bash "$ROOT/tools/prepare_release.sh" --notes 1.8.0 >/dev/null 2>&1 \
  || LNMP_RELEASE_ROOT="$work/consistent" bash "$ROOT/tools/prepare_release.sh" --notes 9.9.9 >/dev/null 2>&1; then
  ko "prepare_release --notes accepted a missing/empty section"
else
  ok "prepare_release --notes refuses missing versions and empty sections"
fi

test_summary "Release metadata tests" || exit 1
