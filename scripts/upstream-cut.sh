#!/usr/bin/env bash
# Upstream cut: produce PR-ready trees for openwrt/packages (usrmanage) and
# openwrt/luci (luci-app-usrmanage) from openwrt-feed/.
#
# Usage: ./scripts/upstream-cut.sh [--packages] [--luci] [--replace] [--allow-dirty] [outdir]
#   Default: both packages and luci. outdir defaults to out/upstream/
#   --replace updates canonical split refs upstream/usrmanage and
#   upstream/luci-app-usrmanage after a verified cut.
#
# After the cut (fail-closed — use set -e when copying):
#   packages → copy out/upstream/usrmanage/ into packages/admin/usrmanage/
#   luci     → copy out/upstream/luci-app-usrmanage/ into
#              luci/applications/luci-app-usrmanage/
# See docs/upstream.md.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

DO_PACKAGES=0
DO_LUCI=0
REPLACE_CANONICAL=0
ALLOW_DIRTY=0
OUT_ROOT=""
TARGET_SET=0

while [[ $# -gt 0 ]]; do
	case "$1" in
		--packages) DO_PACKAGES=1; TARGET_SET=1; shift ;;
		--luci) DO_LUCI=1; TARGET_SET=1; shift ;;
		--replace) REPLACE_CANONICAL=1; shift ;;
		--allow-dirty) ALLOW_DIRTY=1; shift ;;
		-h | --help)
			sed -n '1,16p' "$0"
			exit 0
			;;
		-*)
			echo "unknown arg: $1" >&2
			exit 1
			;;
		*)
			if [[ -n "$OUT_ROOT" ]]; then
				echo "upstream-cut: extra positional '${1}' (already have outdir '${OUT_ROOT}')" >&2
				exit 1
			fi
			OUT_ROOT="$1"
			shift
			;;
	esac
done

if [[ "$TARGET_SET" -eq 0 ]]; then
	DO_PACKAGES=1
	DO_LUCI=1
fi
OUT_ROOT="${OUT_ROOT:-out/upstream}"

upstream_cut_verify_no_symlinks() {
	local root="$1" path found=0
	while IFS= read -r -d '' path; do
		printf '  FAIL: symlink is not supported in cut artifact: %s\n' "${path#"$root"/}"
		found=1
	done < <(find "$root" -type l -print0)
	return "$found"
}

upstream_cut_refuse_dirty() {
	local pkg="$1" dirty
	dirty="$(git status --porcelain -- "$pkg")"
	if [[ -z "$dirty" ]]; then
		return 0
	fi
	if [[ "$ALLOW_DIRTY" == 1 ]]; then
		echo "WARNING: --allow-dirty: uncommitted changes under ${pkg} are omitted from git archive." >&2
		printf '%s\n' "$dirty" >&2
		return 0
	fi
	echo "ERROR: uncommitted changes under ${pkg} (git archive would omit them). Commit or pass --allow-dirty." >&2
	printf '%s\n' "$dirty" >&2
	return 1
}

# Refuse outdir that would rm -rf a source package (or contain one).
# Resolve without mkdir so a bad path never creates dirs under the package.
upstream_cut_refuse_overlapping_out() {
	local out="$1" pkg="$2"
	local out_abs pkg_abs
	pkg_abs="$(cd "$ROOT/$pkg" && pwd -P)"
	if command -v realpath >/dev/null 2>&1; then
		out_abs="$(realpath -m -- "$out")"
	else
		out_abs="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$out")"
	fi
	if [[ "$out_abs" == "$pkg_abs" || "$out_abs" == "$pkg_abs"/* || "$pkg_abs" == "$out_abs"/* ]]; then
		echo "ERROR: outdir '${out}' overlaps source package '${pkg}' — refusing rm -rf." >&2
		return 1
	fi
}

# Preflight all requested destinations before exporting either target. Each
# destination must be disjoint from both source packages, including symlinks.
for target in usrmanage luci-app-usrmanage; do
	if [[ "$target" == usrmanage && "$DO_PACKAGES" != 1 ]] ||
	   [[ "$target" == luci-app-usrmanage && "$DO_LUCI" != 1 ]]; then
		continue
	fi
	for source in openwrt-feed/usrmanage openwrt-feed/luci-app-usrmanage; do
		upstream_cut_refuse_overlapping_out "$OUT_ROOT/$target" "$source"
	done
	destination="$OUT_ROOT/$target"
	if [[ -e "$destination/.git" || -L "$destination/.git" ]] ||
	   git rev-parse --resolve-git-dir "$destination" >/dev/null 2>&1; then
		echo "ERROR: destination '${destination}' is a Git repository — refusing replacement." >&2
		exit 1
	fi
done

# Promote verified temp split onto the canonical branch name.
upstream_cut_promote_canonical() {
	local canonical="$1" split_branch="$2" current
	current="$(git branch --show-current)"
	if [[ "$current" == "$canonical" ]]; then
		echo "ERROR: ${canonical} is checked out; verified split kept on ${split_branch}" >&2
		return 1
	fi
	if ! git branch -f "$canonical" "$split_branch"; then
		echo "ERROR: could not update ${canonical}; verified split kept on ${split_branch}" >&2
		return 1
	fi
	git branch -D "$split_branch" >/dev/null 2>&1 || true
}

cut_packages() {
	local PKG=openwrt-feed/usrmanage
	local OUT="$OUT_ROOT/usrmanage"
	local CANONICAL_SPLIT_BRANCH=upstream/usrmanage
	local SPLIT_BRANCH="${CANONICAL_SPLIT_BRANCH}-cut-$$"
	local KEEP_SPLIT_BRANCH=0
	local fail=0 src_count out_count

	cleanup_split_branch() {
		if [[ "${KEEP_SPLIT_BRANCH}" == 1 ]]; then
			return 0
		fi
		git branch -D "$SPLIT_BRANCH" >/dev/null 2>&1 || true
	}
	trap cleanup_split_branch EXIT

	upstream_cut_refuse_dirty "$PKG"
	upstream_cut_refuse_overlapping_out "$OUT" "$PKG"

	echo "== packages 1/4 git subtree split ($PKG -> $SPLIT_BRANCH) =="
	git subtree split --prefix="$PKG" --branch="$SPLIT_BRANCH" >/dev/null

	if git ls-tree -r "$SPLIT_BRANCH" | grep -q " commit "; then
		echo "ERROR: split tree contains gitlinks (submodules) — not PR-able upstream" >&2
		exit 1
	fi

	echo "== packages 2/4 export tree to $OUT =="
	rm -rf "$OUT"
	mkdir -p "$OUT"
	git archive "$SPLIT_BRANCH" | tar -x -C "$OUT"

	if ! upstream_cut_verify_no_symlinks "$OUT"; then
		echo "Upstream cut FAILED — remove symlinks from the package tree." >&2
		exit 1
	fi

	echo "== packages 3/4 verify =="
	src_count=$(git ls-tree -r --name-only "HEAD:$PKG" | wc -l | tr -d ' ')
	out_count=$(find "$OUT" -type f | wc -l | tr -d ' ')
	if [[ "$out_count" -ne "$src_count" ]]; then
		echo "  FAIL: file count mismatch (source $src_count, out $out_count)" >&2
		fail=1
	fi
	if [[ ! -f "$OUT/Makefile" ]]; then
		echo "  FAIL: Makefile missing" >&2
		fail=1
	fi
	if [[ ! -f "$OUT/files/usr/sbin/usrmanage" ]]; then
		echo "  FAIL: files/usr/sbin/usrmanage missing" >&2
		fail=1
	fi
	if [[ ! -f "$OUT/test-version.sh" ]]; then
		echo "  FAIL: test-version.sh missing (packages CI version override)" >&2
		fail=1
	fi
	if ! grep -q 'PKG_VERSION:=' "$OUT/Makefile"; then
		echo "  FAIL: PKG_VERSION missing" >&2
		fail=1
	fi
	if grep -rn 'openwrt-feed/' "$OUT" --include='*.sh' --include='Makefile' >/dev/null 2>&1; then
		echo "  FAIL: monorepo path openwrt-feed/ remains in cut comments/Makefile" >&2
		fail=1
	fi

	if [[ "$fail" -ne 0 ]]; then
		echo "Upstream packages cut FAILED — fix the checks above." >&2
		exit 1
	fi

	if [[ "$REPLACE_CANONICAL" == 1 ]]; then
		KEEP_SPLIT_BRANCH=1
		upstream_cut_promote_canonical "$CANONICAL_SPLIT_BRANCH" "$SPLIT_BRANCH"
		SPLIT_BRANCH="$CANONICAL_SPLIT_BRANCH"
	fi

	trap - EXIT
	cleanup_split_branch

	echo "  OK: packages cut $out_count files → $OUT"
	echo "  Next: copy into packages/admin/usrmanage/ (set -e; only after this cut succeeds)."
}

cut_luci() {
	local PKG=openwrt-feed/luci-app-usrmanage
	local OUT="$OUT_ROOT/luci-app-usrmanage"
	local CANONICAL_SPLIT_BRANCH=upstream/luci-app-usrmanage
	local SPLIT_BRANCH="${CANONICAL_SPLIT_BRANCH}-cut-$$"
	local KEEP_SPLIT_BRANCH=0
	local DROP_PO_LANGS=(de)
	local fail=0 src_count out_count drop_count expected
	local view_js health_js pot_out

	cleanup_split_branch() {
		if [[ "${KEEP_SPLIT_BRANCH}" == 1 ]]; then
			return 0
		fi
		git branch -D "$SPLIT_BRANCH" >/dev/null 2>&1 || true
	}
	trap cleanup_split_branch EXIT

	upstream_cut_refuse_dirty "$PKG"
	upstream_cut_refuse_overlapping_out "$OUT" "$PKG"

	echo "== luci 1/5 git subtree split ($PKG -> $SPLIT_BRANCH) =="
	git subtree split --prefix="$PKG" --branch="$SPLIT_BRANCH" >/dev/null

	if git ls-tree -r "$SPLIT_BRANCH" | grep -q " commit "; then
		echo "ERROR: split tree contains gitlinks (submodules) — not PR-able upstream" >&2
		exit 1
	fi

	echo "== luci 2/5 export tree to $OUT =="
	rm -rf "$OUT"
	mkdir -p "$OUT"
	git archive "$SPLIT_BRANCH" | tar -x -C "$OUT"

	if ! upstream_cut_verify_no_symlinks "$OUT"; then
		echo "Upstream cut FAILED — remove symlinks from the package tree." >&2
		exit 1
	fi

	echo "== luci 3/5 rewrite monorepo-relative references =="
	# shellcheck disable=SC2016  # $TOPDIR must stay literal for sed
	sed -i 's|include $(TOPDIR)/feeds/luci/luci.mk|include ../../luci.mk|' \
		"$OUT/Makefile"

	# Drop feed-wiring header; keep SPDX.
	sed -i '/^# Wire feed first/,/^$/d' "$OUT/Makefile"

	# Drop SOURCE_DATE_EPOCH block (no-op in luci; cites monorepo flow).
	sed -i '/^ifdef SOURCE_DATE_EPOCH/,/^endif$/d' "$OUT/Makefile"
	# Squeeze double blank before PKG_LICENSE if left behind.
	sed -i '/^PKG_RELEASE:=/{n;/^$/{n;/^$/d;};}' "$OUT/Makefile"

	for lang in "${DROP_PO_LANGS[@]}"; do
		rm -rf "$OUT/po/$lang"
	done

	view_js="$OUT/htdocs/luci-static/resources/view/system/usrmanage.js"
	health_js="$OUT/htdocs/luci-static/resources/view/system/usrmanage-health.js"
	if [[ -f "$view_js" ]]; then
		sed -i \
			's|Keep in sync with openwrt-feed/luci-app-usrmanage/Makefile PKG_VERSION|Keep in sync with Makefile PKG_VERSION|' \
			"$view_js"
	fi
	if [[ -f "$health_js" ]]; then
		sed -i \
			's|Keep in sync with openwrt-feed/luci-app-usrmanage/Makefile PKG_VERSION|Keep in sync with Makefile PKG_VERSION|' \
			"$health_js"
	fi

	# Soften monorepo issue refs in Makefile comments (GitHub would link them
	# against openwrt/luci). Substitution keeps line counts for .pot refs.
	sed -i 's|(#156 skew)|(migrate skew)|' "$OUT/Makefile"

	pot_out="$OUT/po/templates/luci-app-usrmanage.pot"
	if [[ -f "$pot_out" ]]; then
		# Package-relative htdocs/ and root/ → luci applications/ shape.
		# Use # delimiters so BRE \| alternation is not eaten by s||| .
		sed -i \
			-e '/^#: /s#\(^\| \)htdocs/#\1applications/luci-app-usrmanage/htdocs/#g' \
			-e '/^#: /s#\(^\| \)root/#\1applications/luci-app-usrmanage/root/#g' \
			"$pot_out"
	fi

	echo "== luci 4/5 verify =="
	src_count=$(git ls-tree -r --name-only "HEAD:$PKG" | wc -l | tr -d ' ')
	drop_count=0
	for lang in "${DROP_PO_LANGS[@]}"; do
		# Count files under each dropped locale dir (not dir count).
		drop_count=$((drop_count + $(git ls-tree -r --name-only "HEAD:$PKG" \
			| grep -cE "^po/${lang}/" || true)))
	done
	expected=$((src_count - drop_count))
	out_count=$(find "$OUT" -type f | wc -l | tr -d ' ')
	if [[ "$out_count" -ne "$expected" ]]; then
		echo "  FAIL: file count mismatch (source $src_count - $drop_count drops = $expected, out $out_count)" >&2
		fail=1
	fi

	for lang in "${DROP_PO_LANGS[@]}"; do
		if [[ -e "$OUT/po/$lang" ]]; then
			echo "  FAIL: po/$lang still present (first luci PR is .pot only)" >&2
			fail=1
		fi
	done

	if [[ ! -f "$OUT/htdocs/luci-static/resources/view/system/usrmanage.css" ]]; then
		echo "  FAIL: usrmanage.css missing (view loads it)" >&2
		fail=1
	fi

	if ! grep -q '^include ../../luci.mk' "$OUT/Makefile"; then
		echo "  FAIL: Makefile include not rewritten to ../../luci.mk" >&2
		fail=1
	fi
	if grep -q 'TOPDIR)/feeds/luci' "$OUT/Makefile"; then
		echo "  FAIL: feed-path luci.mk include remains in Makefile" >&2
		fail=1
	fi
	if grep -qE '^(ifdef|export)[[:space:]]+SOURCE_DATE_EPOCH([[:space:]]|$)' "$OUT/Makefile"; then
		echo "  FAIL: SOURCE_DATE_EPOCH export block remains in luci-shaped Makefile" >&2
		fail=1
	fi
	if grep -q 'Wire feed first' "$OUT/Makefile"; then
		echo "  FAIL: feed-wiring header remains in luci-shaped Makefile" >&2
		fail=1
	fi
	if [[ ! -f "$pot_out" ]]; then
		echo "  FAIL: po/templates/luci-app-usrmanage.pot missing" >&2
		fail=1
	fi
	if ! grep -q '^#: applications/luci-app-usrmanage/' "$pot_out"; then
		echo "  FAIL: .pot #: refs are not luci-shaped" >&2
		fail=1
	fi
	if grep -qE '^#: (htdocs|root)/' "$pot_out"; then
		echo "  FAIL: package-relative #: refs remain in cut .pot" >&2
		fail=1
	fi
	if grep -rn 'openwrt-feed/' "$OUT" --include='*.js' --include='Makefile' >/dev/null 2>&1; then
		echo "  FAIL: monorepo path openwrt-feed/ remains in cut JS/Makefile" >&2
		fail=1
	fi
	if ! grep -q 'PKG_VERSION:=' "$OUT/Makefile"; then
		echo "  FAIL: PKG_VERSION missing" >&2
		fail=1
	fi

	# Line-count / luci-shaped ref check for .pot
	if ! python3 - "$OUT" "$SPLIT_BRANCH" <<'PY'
import subprocess
import sys
from pathlib import Path

out, split_branch = Path(sys.argv[1]), sys.argv[2]
pot = out / 'po/templates/luci-app-usrmanage.pot'
if not pot.is_file():
    sys.exit(0)
prefix = 'applications/luci-app-usrmanage/'
bad = []
refs = {}
for line in pot.read_text(encoding='utf-8').splitlines():
    if not line.startswith('#: '):
        continue
    for token in line[3:].split():
        path, sep, lineno = token.rpartition(':')
        if not sep or not lineno.isdigit():
            bad.append('unparseable ref %r' % token)
            continue
        if not path.startswith(prefix):
            bad.append('ref is not luci-shaped: %s' % token)
            continue
        refs.setdefault(path[len(prefix):], []).append(int(lineno))
for rel in sorted(refs):
    target = out / rel
    if not target.is_file():
        bad.append('ref target missing from cut: %s' % rel)
        continue
    source = subprocess.run(
        ['git', 'show', f'{split_branch}:{rel}'], capture_output=True
    )
    if source.returncode != 0:
        bad.append('ref target missing from split: %s' % rel)
        continue
    cut_lines = len(target.read_text(encoding='utf-8', errors='replace').splitlines())
    src_lines = len(source.stdout.decode('utf-8', errors='replace').splitlines())
    if src_lines != cut_lines:
        bad.append('referenced file changed line count: %s (%d -> %d)'
                   % (rel, src_lines, cut_lines))
    for n in refs[rel]:
        if n < 1 or n > cut_lines:
            bad.append('ref line out of range: %s:%d (%d lines)' % (rel, n, cut_lines))
for msg in bad[:20]:
    print('  FAIL: %s' % msg)
sys.exit(1 if bad else 0)
PY
	then
		fail=1
	fi

	if [[ "$fail" -ne 0 ]]; then
		echo "Upstream luci cut FAILED — fix the checks above." >&2
		exit 1
	fi

	if [[ "$REPLACE_CANONICAL" == 1 ]]; then
		KEEP_SPLIT_BRANCH=1
		upstream_cut_promote_canonical "$CANONICAL_SPLIT_BRANCH" "$SPLIT_BRANCH"
		SPLIT_BRANCH="$CANONICAL_SPLIT_BRANCH"
	fi

	trap - EXIT
	cleanup_split_branch

	echo "  OK: luci cut $out_count files → $OUT (po locales dropped; css kept)"
	echo "  Next: copy into luci/applications/luci-app-usrmanage/ (set -e; only after this cut succeeds)."
}

if [[ "$DO_PACKAGES" == 1 ]]; then
	cut_packages
fi
if [[ "$DO_LUCI" == 1 ]]; then
	cut_luci
fi

echo "== done =="
echo "  Artifacts under $OUT_ROOT/"
