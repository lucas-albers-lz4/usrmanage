#!/usr/bin/env bash
# Host gate for scripts/upstream-cut.sh (Phase 1 / issue #213).
# Optional luci i18n-scan parity when a scanner is available; set
# USRMANAGE_I18N_REQUIRE_SCAN=1 to fail closed for release/upstream sign-off.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
I18N_REQUIRE_SCAN="${USRMANAGE_I18N_REQUIRE_SCAN:-0}"

die() { echo "upstream-cut test FAIL: $*" >&2; exit 1; }
ok() { echo "upstream-cut test OK: $*"; }

[[ "$I18N_REQUIRE_SCAN" == 0 || "$I18N_REQUIRE_SCAN" == 1 ]] \
	|| die "USRMANAGE_I18N_REQUIRE_SCAN must be 0 or 1"

CUT_WORK=$(mktemp -d)
SAVED_PKG=
SAVED_LUCI=
if git -C "$ROOT" rev-parse --verify refs/heads/upstream/usrmanage >/dev/null 2>&1; then
	SAVED_PKG=$(git -C "$ROOT" rev-parse refs/heads/upstream/usrmanage)
fi
if git -C "$ROOT" rev-parse --verify refs/heads/upstream/luci-app-usrmanage >/dev/null 2>&1; then
	SAVED_LUCI=$(git -C "$ROOT" rev-parse refs/heads/upstream/luci-app-usrmanage)
fi
cleanup() {
	rm -rf "$CUT_WORK"
	# Drop leftover temp cut branches from this test.
	git -C "$ROOT" for-each-ref --format='%(refname:short)' 'refs/heads/upstream/*-cut-*' \
		| while read -r b; do git -C "$ROOT" branch -D "$b" >/dev/null 2>&1 || true; done
	if [ -n "${SAVED_PKG:-}" ]; then
		git -C "$ROOT" update-ref refs/heads/upstream/usrmanage "$SAVED_PKG" >/dev/null 2>&1 || true
	else
		git -C "$ROOT" branch -D upstream/usrmanage >/dev/null 2>&1 || true
	fi
	if [ -n "${SAVED_LUCI:-}" ]; then
		git -C "$ROOT" update-ref refs/heads/upstream/luci-app-usrmanage "$SAVED_LUCI" >/dev/null 2>&1 || true
	else
		git -C "$ROOT" branch -D upstream/luci-app-usrmanage >/dev/null 2>&1 || true
	fi
}
trap cleanup EXIT

DIRTY_PROBE="$ROOT/openwrt-feed/luci-app-usrmanage/.upstream-cut-dirty-probe-$$"
echo probe >"$DIRTY_PROBE"
if "$ROOT/scripts/upstream-cut.sh" --luci "$CUT_WORK/dirty" >/dev/null 2>"$CUT_WORK/dirty.err"; then
	rm -f "$DIRTY_PROBE"
	die "dirty luci package tree must refuse the cut"
fi
rm -f "$DIRTY_PROBE"
grep -q 'uncommitted changes' "$CUT_WORK/dirty.err" \
	|| die "dirty refuse missing ($(cat "$CUT_WORK/dirty.err"))"
ok "dirty package tree refuses the cut"

if "$ROOT/scripts/upstream-cut.sh" "$CUT_WORK/a" "$CUT_WORK/b" >/dev/null 2>"$CUT_WORK/extra.err"; then
	die "extra positional must fail"
fi
grep -q 'extra positional' "$CUT_WORK/extra.err" \
	|| die "extra positional message ($(cat "$CUT_WORK/extra.err"))"
ok "second outdir is rejected"

if "$ROOT/scripts/upstream-cut.sh" --packages openwrt-feed/usrmanage >/dev/null 2>"$CUT_WORK/overlap.err"; then
	die "overlapping outdir must refuse"
fi
grep -q 'overlaps source package' "$CUT_WORK/overlap.err" \
	|| die "overlap refuse missing ($(cat "$CUT_WORK/overlap.err"))"
ok "overlapping outdir refuses the cut"

# A cross-package overlap in the second output must fail before the first
# destination is exported or replaced.
mkdir -p "$CUT_WORK/preflight/usrmanage"
echo sentinel > "$CUT_WORK/preflight/usrmanage/sentinel"
ln -s "$ROOT/openwrt-feed/usrmanage" "$CUT_WORK/preflight/luci-app-usrmanage"
if "$ROOT/scripts/upstream-cut.sh" "$CUT_WORK/preflight" >/dev/null 2>"$CUT_WORK/preflight.err"; then
	die "cross-package overlap must refuse"
fi
grep -q 'overlaps source package' "$CUT_WORK/preflight.err" || die "cross-package overlap diagnostic missing"
[[ -f "$CUT_WORK/preflight/usrmanage/sentinel" ]] || die "first target changed before preflight failed"
ok "cross-package overlap fails before either export"

echo "== cut both targets =="
"$ROOT/scripts/upstream-cut.sh" "$CUT_WORK/out" >/dev/null

PKG_OUT="$CUT_WORK/out/usrmanage"
LUCI_OUT="$CUT_WORK/out/luci-app-usrmanage"

[[ -f "$PKG_OUT/Makefile" ]] || die "packages Makefile missing"
[[ -f "$PKG_OUT/files/usr/sbin/usrmanage" ]] || die "packages CLI missing"
[[ -f "$PKG_OUT/test-version.sh" ]] || die "packages test-version.sh missing"
PKG_VER=$(sed -n 's/^PKG_VERSION:=//p' "$PKG_OUT/Makefile" | head -1)
CUT_VER=$("$PKG_OUT/files/usr/sbin/usrmanage" --version)
[[ "$CUT_VER" == "usrmanage $PKG_VER" ]] \
	|| die "cut CLI --version '$CUT_VER' != PKG_VERSION $PKG_VER"
ok "packages cut layout"

grep -q '^include ../../luci.mk' "$LUCI_OUT/Makefile" || die "luci.mk not rewritten"
[[ ! -e "$LUCI_OUT/po/de" ]] || die "po/de still present"
[[ -f "$LUCI_OUT/htdocs/luci-static/resources/view/system/usrmanage.css" ]] || die "css missing"
[[ -f "$LUCI_OUT/po/templates/luci-app-usrmanage.pot" ]] || die "pot missing"
grep -q '^#: applications/luci-app-usrmanage/' "$LUCI_OUT/po/templates/luci-app-usrmanage.pot" \
	|| die "pot refs not luci-shaped"
if grep -rn 'openwrt-feed/' "$LUCI_OUT" --include='*.js' --include='Makefile' >/dev/null 2>&1; then
	die "openwrt-feed/ remains in luci cut"
fi
ok "luci cut rewrites"

# Optional i18n-scan parity against the cut tree.
find_scanner() {
	local cand
	for cand in \
		"${USRMANAGE_LUCI_SCANNER:-}" \
		"$ROOT/../luci/build/i18n-scan.pl" \
		"$HOME/gitroot/luci/build/i18n-scan.pl"
	do
		[[ -n "$cand" && -x "$cand" ]] || continue
		printf '%s\n' "$cand"
		return 0
	done
	return 1
}

if SCANNER=$(find_scanner); then
	SCAN_TMP=$(mktemp -d)
	mkdir -p "$SCAN_TMP/applications"
	cp -a "$LUCI_OUT" "$SCAN_TMP/applications/luci-app-usrmanage"
	"$SCANNER" "$SCAN_TMP/applications/luci-app-usrmanage" >"$CUT_WORK/scan.pot"
	# Normalize absolute #: prefixes for diff against cut pot (already luci-shaped
	# relative to applications/...). Scanner emits absolute paths.
	python3 - "$CUT_WORK/scan.pot" "$LUCI_OUT/po/templates/luci-app-usrmanage.pot" <<'PY'
import re, sys
from pathlib import Path
scan = Path(sys.argv[1]).read_text()
cut = Path(sys.argv[2]).read_text()
m = re.search(r'^#: (.+/applications/luci-app-usrmanage/)', scan, re.M)
if not m:
    raise SystemExit('scan pot missing applications prefix')
scan_norm = scan.replace('#: ' + m.group(1), '#: applications/luci-app-usrmanage/')
# Compare msgid sets (line numbers may differ slightly if scanner wraps differ).
def msgids(text):
    out = set()
    cur = []
    in_id = False
    for line in text.splitlines():
        if line.startswith('msgid '):
            in_id = True
            cur = [line]
        elif in_id:
            if line.startswith('msgstr'):
                out.add('\n'.join(cur))
                in_id = False
                cur = []
            else:
                cur.append(line)
    return out
a, b = msgids(scan_norm), msgids(cut)
missing = sorted(a - b)[:10]
extra = sorted(b - a)[:10]
if missing or extra:
    print('msgid parity drift: missing_from_cut=%d extra_in_cut=%d' % (len(a-b), len(b-a)))
    for x in missing:
        print('  missing:', x[:120].replace('\n',' / '))
    for x in extra:
        print('  extra:', x[:120].replace('\n',' / '))
    raise SystemExit(1)
print('msgid parity OK (%d msgids)' % len(a))
PY
	rm -rf "$SCAN_TMP"
	ok "i18n-scan msgid parity"
else
	if [[ "$I18N_REQUIRE_SCAN" == 1 ]]; then
		die "msgid parity required but i18n-scan.pl not found"
	fi
	echo "SKIP: msgid parity (no i18n-scan.pl)"
fi

echo "upstream-cut tests passed"
