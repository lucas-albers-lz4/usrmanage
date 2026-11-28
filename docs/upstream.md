# Upstream path (OpenWrt)

Owner for cutting both packages into the official OpenWrt trees and filing
the upstream PRs. Playbook shape follows
[fwlive #209](https://github.com/lucas-albers-lz4/fwlive/issues/209) /
[fwlive upstream-openwrt.md](https://github.com/lucas-albers-lz4/fwlive/blob/master/docs/developer/upstream-openwrt.md),
adapted for a **two-repo** split.

This monorepo is the development home.
The OpenWrt PRs are **copies**, not a move.
The signed binary feed and `src-link` stay for users who do not use snapshots.

Living tracker: [#213](https://github.com/lucas-albers-lz4/usrmanage/issues/213)
(fwlive #209 analog). Keep walk-risks on that issue as proposed PR-body
answers — not as separate tickets unless a reviewer nacks. Update the issue
when starting a prep or review wave.

## Two packages, two PRs

| Package | Proposed tree | Notes |
|---------|---------------|--------|
| `usrmanage` | [openwrt/packages](https://github.com/openwrt/packages) `admin/usrmanage/` | CLI + sudoers + registry (`SECTION:=admin` already) |
| `luci-app-usrmanage` | [openwrt/luci](https://github.com/openwrt/luci) `applications/luci-app-usrmanage/` | JS view + rpcd + ACL; `.pot` only on first PR |

File **packages first**. `luci-app-usrmanage` depends on `usrmanage`; a luci
Test Build cannot see the CLI until it is in the packages feed (or the luci
PR body must say the dep is in-flight).

Keep `usrmanage.css` in the luci cut — the view loads it. (fwlive dropped
`fwlive.css` because that view used `css.js`.)

Forks: `lucas-albers-lz4/luci` already exists. Fork `openwrt/packages` as
`lucas-albers-lz4/packages` during prep (not before).

## Maintenance model

This section answers questions from packages / LuCI maintainers.

### Which tree wins

| Tree | Role |
|------|------|
| **[lucas-albers-lz4/usrmanage](https://github.com/lucas-albers-lz4/usrmanage)** | Primary source. Develop, test, release, and cut from this tree. |
| **`openwrt/packages` `admin/usrmanage/`** | Snapshot for the community packages feed. |
| **`openwrt/luci` `applications/luci-app-usrmanage/`** | Snapshot for OpenWrt snapshot images and the luci feed. |
| **Signed binary feed** | Second install path for users who do not use snapshots. Not a second source of truth. |

If the trees disagree, **this monorepo wins**.
The next cut replaces the OpenWrt copies (code and, for luci, `.pot`).
Do not use the packages or luci trees as a second place to develop.

### Keeping OpenWrt copies current

When we ship a fix or a release, cut the change into both trees again.
Use the same FormalityCheck path as the first PRs.
After Weblate owns `po/<lang>/` in luci, a re-cut must **not** replace those
locale files. Re-cut only code and `.pot` ([After merge](#after-merge-upstream)).

We keep two (three) trees on purpose, with one winner.
Send fixes here. Do not leave long-lived patches only in packages or luci.

### Why not `PKG_SOURCE`

We looked at a `PKG_SOURCE` / tarball package. We **do not** use that design
for either package:

- The CLI is OpenWrt-native shell already living under `files/` next to the
  Makefile — the shape [packages CONTRIBUTING](https://github.com/openwrt/packages/blob/master/CONTRIBUTING.md)
  wants for integration files.
- LuCI apps usually live **in the tree** under `applications/`.
- After merge, **Weblate** owns `po/<lang>/` in luci. A GitHub download still
  needs version bumps and still has two places to update.
- Snapshot and image builders expect a plain tree. They must not fetch from
  the network when they build the package.

An in-tree snapshot with a clear “usrmanage wins” rule fits better than an
out-of-tree tarball. Record this as a walk-risk / PR-body answer; do not
pre-emptively rewrite the Makefile unless a reviewer nacks.

## Where it lands

| Place | Role | First PR? |
|-------|------|-----------|
| [`openwrt/packages`](https://github.com/openwrt/packages) `admin/usrmanage/` on **master** | Community packages feed | **Yes** (first) |
| [`openwrt/luci`](https://github.com/openwrt/luci) `applications/luci-app-usrmanage/` on **master** | Official LuCI apps; snapshot images | **Yes** (second) |
| `openwrt/packages` / `openwrt/luci` `openwrt-24.10` (etc.) | Stable branches | Later cherry-pick after master; new packages stay off stable |
| [`openwrt/openwrt`](https://github.com/openwrt/openwrt) `package/` | Core firmware | No |
| This repo’s signed feed | Out-of-tree install | Parallel track; not a substitute |

## Prep in this repo

Checklist for a later prep PR (not yet implemented). Keep items unchecked on
the tracking issue until each lands.

1. Dual cut (one script with two prefixes, or two scripts):
   - `openwrt-feed/usrmanage/` → `out/upstream/usrmanage/`
   - `openwrt-feed/luci-app-usrmanage/` → `out/upstream/luci-app-usrmanage/`
2. Cut behaviour (mirror fwlive `upstream-cut.sh`):
   - Refuse uncommitted edits under the package prefix (`--allow-dirty` to override)
   - `git subtree split --prefix=openwrt-feed/usrmanage` and
     `git subtree split --prefix=openwrt-feed/luci-app-usrmanage` onto
     temporary branches (hard-code both prefixes; do not split the repo root)
   - Luci: rewrite today’s
     `include $(TOPDIR)/feeds/luci/luci.mk` to `include ../../luci.mk`;
     drop the feed-wiring Makefile header comment block
   - Luci: drop `po/de` (first luci PR is `.pot` only; keep `.po` here for the binary feed)
   - Luci: **keep** `usrmanage.css` (view loads it)
   - Rewrite monorepo-only paths in comments (e.g. `openwrt-feed/...` in
     `APP_VERSION` sync comments in the JS views)
   - Keep `PKG_VERSION` / `PKG_RELEASE` (lockstep with `APP_VERSION`)
   - Verify file counts and absence of monorepo-only comment paths
3. Packages CI helpers: add `test.sh` and/or `test-version.sh` next to the
   Makefile — the CLI has no `--version` today, so the generic packages
   version check will need an override or a small `--version` addition.
4. Luci-shaped copy + `i18n-scan.pl` parity check (see below). Extend POT
   generation so the upstream bar is met (today’s template is incomplete —
   see [Luci-shaped copy + POT](#luci-shaped-copy--pot)).
5. Host gate: `./scripts/smoke-host.sh`. Guest proof when needed:
   `./scripts/qemu-smoke-usrmanage.sh` ([developer/testing.md](developer/testing.md)).
6. Fork `openwrt/packages` → `lucas-albers-lz4/packages` if missing.

### Luci-shaped copy + POT

**Phase 1+ only** — `scripts/upstream-cut.sh` is not implemented yet.

**First luci PR only** for the full-tree `rm -rf` below (no Weblate `po/<lang>/`
yet). After merge, re-cut **must not** wipe locales — see
[After merge](#after-merge-upstream). Same fail-closed cut gating applies to
fwlive’s recipe ([fwlive#1382](https://github.com/lucas-albers-lz4/fwlive/issues/1382)).

Paths assume this monorepo and an `openwrt/luci` checkout as siblings.
Gate every `rm`/`cp` on a successful cut (`set -e` or `&&`) so a failed cut
never deletes the luci checkout or copies a stale `out/upstream/` tree:

```sh
set -e
USRMANAGE=/path/to/usrmanage
LUCI=/path/to/luci

# Phase 1+: requires scripts/upstream-cut.sh (not in tree yet)
"$USRMANAGE/scripts/upstream-cut.sh"   # or the luci-only target once implemented
rm -rf "$LUCI/applications/luci-app-usrmanage"
mkdir -p "$LUCI/applications/luci-app-usrmanage"
cp -a "$USRMANAGE/out/upstream/luci-app-usrmanage/." \
  "$LUCI/applications/luci-app-usrmanage/"

cd "$LUCI"
./build/i18n-scan.pl applications/luci-app-usrmanage > /tmp/luci-app-usrmanage.pot
diff /tmp/luci-app-usrmanage.pot \
  applications/luci-app-usrmanage/po/templates/luci-app-usrmanage.pot
```

The scan is a **parity check**, not a rewrite. The cut should ship a
luci-shaped `.pot` with `#:` refs under `applications/luci-app-usrmanage/...`.
Do **not** copy a luci-shaped `.pot` back into this monorepo.

**Monorepo POT refs today** are package-relative `#: htdocs/...` only (no
`#: root/...` yet), not `openwrt-feed/...`. Phase 1 may either keep that shape
and rewrite refs in the cut, or adopt fwlive-style `openwrt-feed/...` refs plus
a normalizer — pick one and document it in the cut script.

**Upstream POT bar** (first luci PR / i18n-scan parity): JS `_()` strings
**and** `#:` refs from `menu.d/*.json` **and** ACL `description` strings from
`root/usr/share/rpcd/acl.d/luci-app-usrmanage.json` (four descriptions today:
session, health, diagnostic-rpc, app). **Today’s**
`po/templates/luci-app-usrmanage.pot` already has the two menu title *msgids*
via view `_('User Management')` / `_('Device health')`, but does **not** yet
emit `menu.d` or ACL `#:` refs the way luci `i18n-scan.pl` does for peer apps —
so a naive `diff` against the scanner will fail until Phase 1 extends POT
generation. Parity is about **refs + ACL strings**, not merely those two
title msgids.

Same commit in luci: package tree + refreshed `.pot`.

### Packages-shaped copy

**Phase 1+ only** — `scripts/upstream-cut.sh` is not implemented yet.

Same fail-closed rule: do not `rm`/`cp` unless the cut succeeded.

```sh
set -e
USRMANAGE=/path/to/usrmanage
PACKAGES=/path/to/packages

# Phase 1+: requires scripts/upstream-cut.sh (not in tree yet)
"$USRMANAGE/scripts/upstream-cut.sh"   # or the packages-only target
rm -rf "$PACKAGES/admin/usrmanage"
mkdir -p "$PACKAGES/admin/usrmanage"
cp -a "$USRMANAGE/out/upstream/usrmanage/." \
  "$PACKAGES/admin/usrmanage/"
```

## FormalityCheck

Feature branches (not `master` / `main`). One commit per upstream PR after
squash.

| PR | Subject example |
|----|-----------------|
| packages | `usrmanage: add local UNIX user management CLI` |
| luci | `luci-app-usrmanage: add local UNIX user management` |

Formality configs:
[luci `.github/formalities.json`](https://github.com/openwrt/luci/blob/master/.github/formalities.json),
[packages `.github/formalities.json`](https://github.com/openwrt/packages/blob/master/.github/formalities.json).
Common expectations:

- Non-empty body, wrap to 100 characters (not trailers-only)
- Author == `Signed-off-by: Lucas Albers <lucas.b.albers@gmail.com>`
  (no GitHub noreply)
- Verify that the commit author’s email is linked to a verified GitHub account
- GPG/SSH signing is **not** required; `check_signature` only validates a
  signature if present
- **Body must describe the actual diff.** Do not claim files or behaviours
  that are not in the commit. Host-side tests live in this repo — say so
  explicitly; do not imply they ship in packages/luci.
- Luci: after squash say **This commit ships `po/templates` only**, not
  “First commit”. Use the same wording in the luci PR body Design notes.

## Filing sequence (prep → packages → luci)

1. **usrmanage prep branch** — cut scripts, Makefile/i18n prep, packages
   `test-version.sh` / `--version` as needed. Meet the repo review gate
   (luna or grok + Bugbot; CodeRabbit on Ready).
2. **Packages cut** from merged master (or the final prep tip) → FormalityCheck
   commit on `lucas-albers-lz4/packages` → PR against `openwrt/packages`
   `master`.
3. **Luci cut** after packages is filed (ideally merged, or note in-flight dep)
   → FormalityCheck commit on `lucas-albers-lz4/luci` → PR against
   `openwrt/luci` `master` with product/FormalityCheck prose only — no bot quotes.
4. CodeRabbit comments stay on **this** repo. Apply code into the cut; do not
   paste review threads upstream.

## Review waves (after OpenWrt PRs are open)

Once a packages or luci PR is filed, `openwrt-ai` and maintainers review in
**rounds on that tree**. Each round:

1. **Triage** threads — blockers vs nits. Do not paste CodeRabbit or other
   bot quotes when replying upstream.
2. **Fix in usrmanage** — feature branch with the usual review gate.
3. **After the usrmanage wave merge** — verify upstream is still open
   **before** the next cut (catches accidental auto-close; see
   [Upstream merge safety](#upstream-merge-safety)).
4. **Re-cut** into the OpenWrt feature branch → FormalityCheck commit
   (still one commit; luci body still says “This commit ships `po/templates`
   only”) → push.
5. **Reply and resolve** — two separate steps:
   - Reply inline: `Fixed in <sha>` + one product / FormalityCheck line.
   - Resolve the thread (human “Resolve conversation”, or GraphQL
     `resolveReviewThread` with `isResolved: true` verified).

### Upstream CI on fork heads

Heavy checks (Test Build, CodeQL, ESLint) often land `action_required` on
fork heads until a maintainer approves. That is a **maintainer approval gate,
not a failure** — do not retry from the fork. FormalityCheck green plus the
absence of review findings is what an agent can act on.

### AI policy (OpenWrt)

[packages AI_POLICY](https://github.com/openwrt/packages/blob/master/AI_POLICY.md)
(and the short form in CONTRIBUTING):

- Disclose LLM usage in the OpenWrt PR body; tick the packages PR-template
  AI checkbox.
- Human `Signed-off-by` only — never a tool.
- OpenWrt **comments** are human-written (short). Do not post wall-of-text
  or autonomous agent comments.
- Do not open OpenWrt PRs autonomously or in bulk without human review of
  each push.
- **Testing:** build and run on a device or VM (e.g. QEMU). For usrmanage,
  satisfy this by cutting from a tip that already has matching **release**
  smoke evidence (`./scripts/smoke-host.sh` +
  `./scripts/qemu-smoke-usrmanage.sh` / feed smoke from [release.md](release.md)).
  State the release tag (or tip SHA) and which smoke jobs passed in the
  OpenWrt PR body — host-only stubs are not enough.

## Upstream merge safety

GitHub treats closing keywords + `OWNER/REPO#N` (or a github.com URL) as
close syntax in **any** parsed text — PR titles, bodies, and every commit
subject/body on the branch. Worked example: fwlive squash subject
`fix: openwrt/luci#8992 …` closed the upstream PR.

Rules:

1. Reference upstream threads only as `Refs owner/repo#N` (no closing keyword).
2. Closing keywords (`fix`, `fixes`, `fixed`, `resolve`, `resolves`,
   `resolved`, `close`, `closes`, `closed` — case-insensitive) pair **only**
   with same-repo `#N`, where closing a usrmanage issue is intentional.
3. Pre-merge audit (wave PRs): case-insensitive grep of the PR title, body,
   and all branch commit messages for a closing keyword followed by a
   cross-repo reference. Patterns require PCRE (`grep -P` / `rg`):

```regex
(?i)\b(close|closes|closed|fix|fixes|fixed|resolve|resolves|resolved)\b\s*:?\s*(?:https?://github\.com/)?[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#\d+
(?i)\b(close|closes|closed|fix|fixes|fixed|resolve|resolves|resolved)\b\s*:?\s*https?://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/(?:pull|issues)/\d+
```

4. After each internal wave merge, verify upstream is still open and note the
   head OID **before** the next cut.

## Walk-risks (PR-body answers — do not pre-fix)

Confirm or amend on the tracking issue. Do not pre-fix code unless
CodeRabbit or an OpenWrt reviewer shows a nack.

| Topic | Position |
|-------|----------|
| `%wheel` full sudo, no NOPASSWD | Intentional; admin = root after password |
| Passwords | Never argv; rpcd → `--password-fd` / stdin |
| LuCI login | Opt-in; owned logins `$p$user` only |
| ACL | Role-locked: admin+LuCI = Full `*`; readonly+LuCI = diagnostic 9-set; no `--scope` picker |
| Custom rpcd | Intentional; sessions do not get `luci-base` file list / `getWirelessDevices` |
| Policy default | OpenWrt (min 8, reject username) until Save |
| Translations | `.pot` only on first luci PR; Weblate after merge |
| `PKG_VERSION` | Keep; lockstep with `APP_VERSION` |
| Dual tree / `PKG_SOURCE` | This repo wins; in-tree `files/` snapshot; feed stays |
| License | Apache-2.0; `PKG_LICENSE` already set. Luci: do not add `PKG_LICENSE_FILES` (peer apps). Packages: optional `LICENSE` copy if FormalityCheck asks |
| Host tests | Live in this repo (`tests/`, `smoke-host.sh`); not shipped upstream |
| CSS | Ship `usrmanage.css` (view loads it) |

## Checklist before first OpenWrt PR

- [ ] Apache-2.0 SPDX / `PKG_LICENSE` / `PKG_MAINTAINER` set
- [ ] Test-only env overrides stay gated (`USRMANAGE_TEST_OVERRIDES=1`); no
      deploy-specific hooks ship in core packages
- [ ] README distinguishes UNIX users vs `luci-app-acl` web logins
- [ ] Document intentional `%wheel` full-sudo boundary (PR body + threat model)
- [ ] Luci `po/templates` exists today; **Phase 1:** menu.d + ACL `#:` refs and
      ACL description strings complete (see [Luci-shaped copy + POT](#luci-shaped-copy--pot))
- [ ] ShellCheck clean; ash-safe
- [ ] Cut scripts green; i18n-scan parity; packages `test-version.sh` or `--version`
- [ ] Cut from a tip with matching **release** smoke (host + QEMU/feed lab);
      OpenWrt PR body cites the tag/SHA and which jobs passed
- [ ] Security notes + threat model linked from package description / PR body
- [ ] LLM disclosure ready for OpenWrt PR bodies

## Staging / phases

1. Develop in this repo (`openwrt-feed/`)
2. Binary feed ([binary-feed.md](binary-feed.md)) for field users
3. Field use + security review ([security-review.md](security-review.md))
4. **Phase 0 (this doc):** process doc + tracking issue
5. **Phase 1:** cut scripts, luci.mk rewrite, i18n-scan, packages test helpers, fork packages
6. **Phase 2:** FormalityCheck + PR to `openwrt/packages` `master`
7. **Phase 3:** FormalityCheck + PR to `openwrt/luci` `master` (`.pot` only)
8. **Phase 4:** recut waves until both merge

## After merge (upstream)

- Re-cut **deltas** (code + luci `.pot` only). Never clobber Weblate `po/<lang>/`.
  Do **not** re-run the first-PR full-tree `rm -rf` recipe after locales exist —
  replace code and `po/templates/` only. If using `rsync`, exclude locale dirs
  explicitly (e.g. `--exclude 'po/de/' --exclude 'po/fr/'`, …) — do **not**
  exclude `po/*/`, which also drops `po/templates/` and leaves the upstream
  `.pot` stale.
- Binary feed stays for non-snapshot users.
- Cherry-pick to `openwrt-xx.yy` only after master, and only when maintainers
  want the package on that stable line.

## Out of scope (first OpenWrt PRs)

Cut-script implementation in Phase 0, SPDX on every JS file, hand `.po` in
luci, 23.05, killing the binary feed, cherry-pick to stable as a merge gate,
RADIUS / LDAP / TACACS+.
