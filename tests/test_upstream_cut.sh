#!/usr/bin/env bash
# Host gate for scripts/upstream-cut.sh (Phase 1 / issue #213).
# Optional luci i18n-scan parity when a scanner is available; set
# USRMANAGE_I18N_REQUIRE_SCAN=1 to fail closed for release/upstream sign-off.
set -euo pipefail

SOURCE_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
I18N_REQUIRE_SCAN="${USRMANAGE_I18N_REQUIRE_SCAN:-0}"

die() { echo "upstream-cut test FAIL: $*" >&2; exit 1; }
ok() { echo "upstream-cut test OK: $*"; }

[[ "$I18N_REQUIRE_SCAN" == 0 || "$I18N_REQUIRE_SCAN" == 1 ]] \
	|| die "USRMANAGE_I18N_REQUIRE_SCAN must be 0 or 1"

CUT_WORK=$(mktemp -d)
trap 'rm -rf "$CUT_WORK"' EXIT
# A clone keeps the cut's split and recovery refs private to this test.
ROOT="$CUT_WORK/repo"
git clone --quiet --shared --no-checkout "$SOURCE_ROOT" "$ROOT"
git -C "$ROOT" checkout --quiet --detach "$(git -C "$SOURCE_ROOT" rev-parse HEAD)"
cp "$SOURCE_ROOT/scripts/upstream-cut.sh" "$ROOT/scripts/upstream-cut.sh"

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

VIEW_PATH=htdocs/luci-static/resources/view/system/usrmanage.js
VIEW_SOURCE="openwrt-feed/luci-app-usrmanage/$VIEW_PATH"
printf '\n// Local cut-test edit\n' >> "$ROOT/$VIEW_SOURCE"
"$ROOT/scripts/upstream-cut.sh" --luci --allow-dirty "$CUT_WORK/allow-dirty" \
	> "$CUT_WORK/allow-dirty.log" 2>&1 || die "allow-dirty cut failed ($(tail -6 "$CUT_WORK/allow-dirty.log"))"
if grep -Fq 'Local cut-test edit' "$CUT_WORK/allow-dirty/luci-app-usrmanage/$VIEW_PATH"; then
	die "allow-dirty exported an uncommitted change"
fi
git -C "$ROOT" restore -- "$VIEW_SOURCE"
ok "allow-dirty verifies the committed source"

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

# Preserve independent checkouts, including bare repos.
COLLISION="$CUT_WORK/collision"
mkdir -p "$COLLISION/usrmanage"
echo prior-cut > "$COLLISION/usrmanage/sentinel"
git init --quiet "$COLLISION/luci-app-usrmanage"
echo uncommitted > "$COLLISION/luci-app-usrmanage/sentinel"
if "$ROOT/scripts/upstream-cut.sh" "$COLLISION" >/dev/null 2>"$CUT_WORK/repository.err"; then
	die "collision with a separate checkout must refuse"
fi
grep -q 'is a Git repository' "$CUT_WORK/repository.err" || die "repository collision diagnostic missing"
[[ -d "$COLLISION/luci-app-usrmanage/.git" ]] || die "separate Git checkout was removed"
[[ -f "$COLLISION/luci-app-usrmanage/sentinel" ]] || die "uncommitted file in separate checkout was removed"
[[ -f "$COLLISION/usrmanage/sentinel" ]] || die "first target changed before repository preflight failed"

git init --quiet --bare "$CUT_WORK/bare/usrmanage"
if "$ROOT/scripts/upstream-cut.sh" --packages "$CUT_WORK/bare" >/dev/null 2>"$CUT_WORK/bare.err"; then
	die "collision with a bare repository must refuse"
fi
grep -q 'is a Git repository' "$CUT_WORK/bare.err" || die "bare repository collision diagnostic missing"
ok "repository collisions fail before either export"

echo "== cut both targets =="
"$ROOT/scripts/upstream-cut.sh" "$CUT_WORK/out" >/dev/null

# Existing generated output remains replaceable.
"$ROOT/scripts/upstream-cut.sh" --packages "$CUT_WORK/out" >/dev/null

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
grep -qx 'define Build/Prepare/luci-app-usrmanage' "$LUCI_OUT/Makefile" || die "LuCI metadata hook missing"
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
		"$SOURCE_ROOT/../luci/build/i18n-scan.pl" \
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
