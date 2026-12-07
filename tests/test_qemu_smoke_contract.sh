#!/usr/bin/env bash
# Structural guards for repeat-safe QEMU smoke fixtures and page status checks.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/scripts/qemu-smoke-usrmanage.sh"

# Keep the last-admin coverage while reusing/promoting umadmin on reruns.
grep -q 'usrmanage show umadmin --json' "$SRC"
grep -q 'usrmanage set-role umadmin --role admin' "$SRC"
grep -q 'reset_fixture umsmoke' "$SRC"
# Exercise fixture cleanup without touching a guest or host accounts.
eval "$(sed -n '/^reset_fixture() {/,/^}/p' "$SRC")"
die() { exit 1; }
ssh_guest() {
	case "$1" in
		*'usrmanage show'*)
			case "$state" in
				managed) printf '{"user":{"managed":true}}\n' ;;
				unmanaged) printf '{"user":{"managed":false}}\n' ;;
				*) return 1 ;;
			esac ;;
		*'usrmanage del'*) [[ "$1" == *'--purge-home'* ]] || return 1; deleted=1 ;;
		*'id '*) [[ "$state" == unmanaged ]] ;;
		*'test -e'*) [[ "$state" == home ]] ;;
		*) return 1 ;;
	esac
}
state=managed deleted=0
reset_fixture umsmoke
[[ "$deleted" == 1 ]] || { echo "FAIL: managed fixture not purged" >&2; exit 1; }
for state in unmanaged home; do
	deleted=0
	if ( reset_fixture umsmoke ); then
		echo "FAIL: $state collision accepted" >&2; exit 1
	fi
	[[ "$deleted" == 0 ]] || { echo "FAIL: $state collision deleted" >&2; exit 1; }
done
# Authentication redirects must not count as the requested LuCI page loading.
grep -q '\[\[ "\$HTTP_CODE" == 200 \]\]' "$SRC"
if grep -qE '200\|302\|303|302\|303\|200' "$SRC"; then
	echo "FAIL: smoke accepts a redirect as page success" >&2
	exit 1
fi
# Do not remove the explicit last-admin guard coverage.
grep -q 'last-admin guard blocks del umadmin' "$SRC"
echo "QEMU smoke contract tests passed (static only)"

# Exercise exact package version verification via mocked SSH; the normal
# installer remains usable without expected versions.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cat > "$work/bin/ssh" <<'SH'
#!/usr/bin/env bash
cmd="${*: -1}"
case "$cmd" in
  'command -v apk'*) [[ "$MOCK_MANAGER" == apk ]] ;;
  'opkg status'*)
    name="${cmd#*\'}"
    name="${name%\'}"
    printf 'Package: %s\nStatus: install user installed\nVersion: %s\n' "$name" "$MOCK_VERSION" ;;
  'apk info --installed '*) [[ "$cmd" == *"=$MOCK_VERSION'" ]] ;;
  *) : ;;
esac
SH
chmod +x "$work/bin/ssh"
for manager in opkg apk; do
  export MOCK_MANAGER="$manager" MOCK_VERSION=1.2.3-r1
  PATH="$work/bin:$PATH" "$ROOT/scripts/qemu-install-from-feed.sh" --no-smoke \
    --expect-usrmanage 1.2.3-r1 --expect-luci 1.2.3-r1 >/dev/null 2>&1
  if PATH="$work/bin:$PATH" "$ROOT/scripts/qemu-install-from-feed.sh" --no-smoke \
    --expect-usrmanage 1.2.3-r2 --expect-luci 1.2.3-r1 >/dev/null 2>&1; then
    echo "FAIL: $manager accepted wrong installed version" >&2; exit 1
  fi
  PATH="$work/bin:$PATH" "$ROOT/scripts/qemu-install-from-feed.sh" --no-smoke >/dev/null 2>&1
done
echo 'feed installed-version tests passed'
