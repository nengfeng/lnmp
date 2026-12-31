# Contributing to LNMP

Thanks for taking the time to contribute. This document describes how to work
on the project and what a change has to satisfy before it can land.

## Ground rules

This installer runs as **root** on someone's server. The bar is therefore not
"it looks right", it is "a regression is caught before it ships". Most of the
review comments you will see come down to one of two questions:

1. **How does this fail?** A build step, download or service start that can
   fail must be able to *say* it failed. Silently falling through and printing
   a success banner is the bug class this project has spent the most effort
   removing.
2. **How do we know?** Prefer a test, a static check, or a CI assertion over a
   comment claiming the behaviour is correct.

## Getting set up

You need `bash` and [`shellcheck`](https://www.shellcheck.net/) (the project
pins **0.10.0** in CI — `info`-level output differs between versions). Nothing
else: the offline tests stub every external command and touch no network.

```bash
git clone https://github.com/nengfeng/lnmp.git
cd lnmp
```

Note that the full install is only exercised inside a systemd-enabled
container by CI; a local machine is where you run the fast checks below.

## Before you push

These four commands are the merge gate. All must be clean.

```bash
# 1. syntax + project-specific anti-regression rules (33 checks)
bash tools/lint/static_checks.sh

# 2. offline logic tests (no network, no root needed)
bash tools/test_offline.sh

# 3. supported-OS policy gate, pinned by a decision table
bash tools/lint/os_gate_checks.sh

# 4. shellcheck, warning level and above
shellcheck -S warning $(find . -name '*.sh' -not -path './src/*' -not -path './VeryNginx/*')
```

`lint` and the `container.yml` dependency preflight run automatically on pull
requests. The deep systemd container workflows (`container-smoke.yml`,
`container-upgrade.yml`) do **not** run on PR/push: they are scheduled weekly
and can be dispatched manually with `workflow_dispatch`; each run builds a
systemd image, performs a real install, an idempotent re-run and an uninstall
(or the upgrade chain). They are slow (40-90 min for smoke, up to ~140 min for
upgrade) and rotate weekly across Debian 12/13 and Ubuntu 24.04/26.04.

## Writing shell that passes

`.shellcheckrc` records *why* each disable is in place. Before adding a new
one, consider whether the underlying pattern is actually safe here — most
disables exist because the alternative (a subshell, or `find | while`) would
have broken something else.

Things this codebase is strict about:

- **Quote everything that could be empty or contain spaces**, but *not* globs
  you want expanded. `rm -rf "boost_${ver}"` is right;
  `rm -rf "mysql-${ver}-*"` silently stops matching anything.
- **No unguarded `eval`.** `tools/mabs.sh` keeps one — GNU getopt's documented
  idiom for long options — and the comment there explains why it is safe and
  why it is the last one. If you need one, expect to justify it in review.
- **Traps registered with `trap` must use the `CMD` form, not `trap "CMD" EXIT`**
  when the value should be expanded at exit rather than registration time.
- **Entry scripts must end on an explicit `exit`.** A script whose last
  statement is a `trap` or a `popd` inherits that command's exit status, which
  is how successful runs used to exit 1.
- **Don't duplicate a helper in two files.** `check_installed` existed in both
  `include/common.sh` and `upgrade.sh` with *opposite* argument orders; which
  one ran depended on sourcing order. It is now `upgrade_target_installed`.

### When you fix a bug, add the check that would have caught it

This is the part that matters most. The static checks and offline tests exist
because each corresponds to a bug that shipped. `static_checks.sh` has an
`[HARD]` section for anything that must never regress; a new rule belongs there
with a comment naming the bug it prevents, and ideally a **mutation test** in
your description showing it actually fires.

## Commit messages

[Conventional Commits](https://www.conventionalcommits.org/), as used
throughout the history:

```
fix(cli): successful runs of vhost.sh exited 1
test(offline): cover the php rollback reversibility path
ci: boot systemd from a built image
chore(release): version 1.7.5
```

Types in use: `fix`, `feat`, `test`, `ci`, `docs`, `refactor`, `style`,
`chore`. The scope is optional but appreciated — `fix(php)`, `fix(upgrade_db)`,
`test(offline)` are common. Write the subject in the imperative mood, and use
the body when the *reason* is not obvious from the diff.

## Pull requests

- Keep one logical change per PR. A refactor that fixes a bug belongs in two
  commits, so the fix can be read on its own.
- Describe **how you tested it**. For changes CI cannot reach (anything
  needing a live systemd, or a distro-specific path), say what you ran and on
  what — and say plainly what you could *not* verify. An honest "untested
  because X" is fine; an unqualified "should work" is not.
- If your change makes an existing check stricter, mention how you confirmed
  the existing codebase passes it.
- Update `CHANGELOG.md` under `## [Unreleased]` for anything user-visible,
  following the grouping already used there (`Fixed` / `Changed` / `Added`).

## Release runbook

Releases run in `.github/workflows/release.yml` via `workflow_dispatch`. The
pipeline is strictly ordered — push tag → create **draft** release → download
and verify the uploaded asset SHA256 → push `md5sum.txt`/`sha256sum.txt` to
`main` → publish (`--draft=false --latest`) → verify the asset served by
`releases/latest/download/`. Every failure path deletes what it had staged, so
a failed run never leaves a half-published release behind on its own.

When a run fails, decide **rerun vs `rebuild=true`** by where it failed:

| Failure point | State left behind | What to do |
|---|---|---|
| tag push or draft creation | nothing (normal releases delete the staged tag first) | fix the cause, then rerun as a plain release |
| asset upload / draft verification | draft release + remote tag | normal releases: rerun (failure paths delete release + tag). If the log shows the tag already exists and blocks the push, `git push origin --delete vX.Y.Z` first |
| manifest push to `main` | draft release + tag | rerun; the failure path deletes the staged draft and tag |
| **rebuild** (`rebuild=true`) failure | tag and draft are **kept on purpose** | rerun `rebuild=true` unchanged — the retry *requires* the existing tag; deleting it manually makes the next run fail at the "delete old release/tag" step |
| public asset check fails after publish | release is live and wrong | treat as an incident: `gh release delete` + delete the tag, fix, re-release. Both the draft stage and the publish stage verify SHA256, so this means GitHub-side corruption or a wrong `--latest` target |

Use `rebuild=true` only for re-packaging **the same version**. A new version
always goes through `tools/prepare_release.sh <version> [date]` (promote
`[Unreleased]`, preview with `--dry-run` first), which is also what
`--check-rebuild` validates before a rebuild may run.

Freeze gates before tagging a release — all must be green:

1. `container-smoke.yml` and `container-upgrade.yml` (manual dispatch, includes
   the `upgrade.sh --script` drill) — not just L0/L1.
2. `tools/prepare_release.sh --check` passes.
3. `git diff --check` is clean.

## Project layout

```
install.sh / upgrade.sh / uninstall.sh   entry scripts (arg parsing, menus)
backup.sh / restore.sh                   backup + restore entry scripts
include/common.sh                        shared abstraction layer (svc, download, escaping)
include/download_core.sh                 shared download/transfer primitives
include/download-verify.sh               fetch -> hash-verify -> atomic-replace primitives (dv_*)
include/db-common.sh                     MySQL + MariaDB via one install_db_common
include/mysql-config.sh                  my.cnf scenario/memory templates
include/php-common.sh                    PHP build/ini/fpm/service
include/web-build.sh                     shared LuaJIT/Lua/brotli build helpers
include/web-common.sh                    web component compile_and_install helpers
include/vhost-common.sh                  vhost/SSL shared helpers
include/reverse_proxy-render.sh          reverse-proxy config rendering helpers
include/init_common.sh                   shared Debian/Ubuntu system init
include/phpmyadmin-common.sh             shared phpMyAdmin config/permissions
include/components.sh                    declarative component catalog (dirs/binary/service/tags)
include/options-validate.sh              options.conf validation shared by install/upgrade
include/version-utils.sh                 version comparison / update classification
include/upgrade_script.sh                self-upgrade fetch/verify/atomic-overlay chain
include/verynginx_*.py                   VeryNginx hook helpers extracted from verynginx.sh
include/upgrade_*.sh                     one upgrade chain per component
tools/lint/static_checks.sh              project-specific anti-regression rules
tools/lint/os_gate_checks.sh             supported-release policy gate
tools/test_offline.sh                    offline logic tests (aggregator)
tools/offline/                           offline test suites: download/deps/services/php/db/web/meta
tools/test_lib.sh                        shared test assertion/summary helpers
tools/test_web_build.sh                  web-build helper unit tests
tools/test_verynginx.sh                  VeryNginx helper unit tests
tools/test_vhost.sh                      vhost template/cert helper unit tests
tools/test_download_core.sh              download-core helper unit tests
tools/test_db_install.sh                 DB install callback unit tests
tools/test_db_upgrade.sh                 DB upgrade apply unit tests
tools/test_hardening.sh                  CLI guard/secret/health/backup regression tests
tools/test_reverse_proxy.sh              reverse-proxy rendering unit tests
tools/prepare_release.sh                 release metadata promotion/verification helper
tools/test_prepare_release.sh            release metadata helper unit tests
tools/test_upgrade_script.sh             self-upgrade integrity unit tests
tools/test_cacert_update.sh              CA bundle updater / Upgrade_Cacert tests
tools/test_update_checksums.sh           component checksum refresh tests
tools/test_options.sh                    component catalog / options.conf validation tests
tools/test_version_utils.sh              version comparison/update classification tests
tools/test_restore.sh                    restore.sh archive-verification/refusal/rollback tests
tools/container/                         systemd image + preflight/smoke/upgrade/script-drill harnesses
VeryNginx/                               in-tree VeryNginx WAF source, tests and Firewall Helper
.github/workflows/verynginx-ci.yml       VeryNginx Lua/Node/Python/Go/container CI
versions.txt                             single source of truth for component versions
```

`versions.txt` owns every component version. If you find a version number
hardcoded anywhere else — as `redis_ver=6.2.14` was, inside a dead `gcc` branch
— remove the copy rather than keeping both in sync.

## Reporting bugs

Use the issue templates. For anything that is a security concern rather than a
plain bug, please follow [SECURITY.md](SECURITY.md) instead of opening a public
issue.
