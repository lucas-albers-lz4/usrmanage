#!/bin/sh
# Host happy-path mutator flows: add → set-role → passwd → demote → del.
# Mirrors the LuCI product tour without touching a live guest (DRY_RUN / stubs).
set -e

ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB="$ROOT/openwrt-feed/usrmanage/files/usr/lib/usrmanage/usrmanage-lib.sh"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

export USRMANAGE_LIB_DIR=$(dirname "$LIB")
export USRMANAGE_ETC="$TMP/etc"
export USRMANAGE_REGISTRY="$TMP/etc/users"
export USRMANAGE_AUDIT_DIR="$TMP/log"
export USRMANAGE_AUDIT="$TMP/log/audit.log"
export USRMANAGE_LOCK="$TMP/lock/usrmanage.lock"
export USRMANAGE_INCOMPLETE="$TMP/etc/incomplete"
export USRMANAGE_PASSWD="$TMP/passwd"
export USRMANAGE_SHADOW="$TMP/shadow"
export USRMANAGE_GROUP="$TMP/group"
export USRMANAGE_SUDOERS="$TMP/sudoers"
export USRMANAGE_RPCD_CONFIG="$TMP/rpcd"
export USRMANAGE_HOME_ROOT="$TMP/home"
export USRMANAGE_SRC=cli
export USRMANAGE_ACTOR=testhost
export USRMANAGE_TEST_OVERRIDES=1
export USRMANAGE_DRY_RUN=1
export JSON_OUT=0

mkdir -p "$USRMANAGE_ETC" "$USRMANAGE_AUDIT_DIR" "$(dirname "$USRMANAGE_LOCK")" \
	"$TMP/bin" "$USRMANAGE_HOME_ROOT"
touch "$USRMANAGE_REGISTRY" "$USRMANAGE_AUDIT"
printf 'root:x:0:0:root:/root:/bin/ash\nops:x:1002:1002:ops:/home/ops:/bin/ash\n' > "$USRMANAGE_PASSWD"
printf 'root:$6$salt$hash:0:99999:7:::\nops:$6$salt$ophash:0:99999:7:::\n' > "$USRMANAGE_SHADOW"
printf 'root:x:0:\nwheel:x:10:ops\n' > "$USRMANAGE_GROUP"
printf 'ops\n' > "$USRMANAGE_REGISTRY"
printf '%%wheel ALL=(ALL:ALL) ALL\n' > "$USRMANAGE_SUDOERS"
chmod 0440 "$USRMANAGE_SUDOERS"
printf 'config rpcd\n\toption socket /var/run/ubus/ubus.sock\n\n' > "$USRMANAGE_RPCD_CONFIG"

# shellcheck disable=SC1090
. "$LIB"
. "$ROOT/tests/lib.sh"

fail=0
ok() { echo "ok: $*"; }
bad() { echo "FAIL: $*" >&2; fail=1; }

# --- seeded flow: promote → passwd → demote → del ---
# Seed a second managed readonly user so promote/demote/del are allowed.
printf 'root:x:0:0:root:/root:/bin/ash\nops:x:1002:1002:ops:/home/ops:/bin/ash\nalice:x:1003:1003:alice:/home/alice:/bin/ash\n' > "$USRMANAGE_PASSWD"
printf 'root:$6$salt$hash:0:99999:7:::\nops:$6$salt$ophash:0:99999:7:::\nalice:$6$salt$ahash:0:99999:7:::\n' > "$USRMANAGE_SHADOW"
printf 'root:x:0:\nalice:x:1003:\nwheel:x:10:ops\n' > "$USRMANAGE_GROUP"
printf 'ops\nalice\n' > "$USRMANAGE_REGISTRY"
: > "$USRMANAGE_AUDIT"

um_with_lock um_mut_set_role alice admin
um_in_wheel alice && ok "flow: alice promote → wheel" || bad "flow: alice not in wheel after promote"
[ "$(um_role_of alice)" = "admin" ] && ok "flow: alice role admin" || bad "flow: alice role $(um_role_of alice)"
grep -q 'grant user=alice\|result=ok' "$USRMANAGE_AUDIT" && ok "flow: promote audited" \
	|| bad "flow: promote not audited"

printf 'FlowPass1!\n' | um_with_lock um_mut_passwd alice 0
ok "flow: passwd alice"
grep -q 'passwd\|password' "$USRMANAGE_AUDIT" && ok "flow: passwd audited" || bad "flow: passwd not audited"

um_with_lock um_mut_set_role alice readonly
um_in_wheel alice && bad "flow: alice still in wheel after demote" || ok "flow: alice demote cleared wheel"
[ "$(um_role_of alice)" = "readonly" ] && ok "flow: alice role readonly" || bad "flow: demote role $(um_role_of alice)"

um_with_lock um_mut_del alice 0
# DRY_RUN skips userdel — passwd row may remain; registry is the managed gate.
um_is_managed alice && bad "flow: alice still managed after del" || ok "flow: del alice (registry)"

# --- last_admin / unmanaged denials still hold after flow ---
: > "$USRMANAGE_AUDIT"
if ( um_with_lock um_mut_set_role ops readonly ) 2>/dev/null; then
	bad "flow: last admin demote should fail"
else
	ok "flow: last_admin demote denied"
fi
grep -q 'last_admin' "$USRMANAGE_AUDIT" && ok "flow: last_admin audited" || bad "flow: last_admin audit missing"

: > "$USRMANAGE_AUDIT"
if ( um_with_lock um_mut_del nobody 0 ) 2>/dev/null; then
	bad "flow: unmanaged del should fail"
else
	ok "flow: unmanaged del denied"
fi

# --- add (stubbed real path) → set-role → passwd → del ---
_flock_abs=$(command -v flock) || bad "flock missing"
ln -sf "$_flock_abs" "$TMP/bin/flock"
printf '#!/bin/sh\nexit 1\n' > "$TMP/bin/passwd"
cat > "$TMP/bin/chpasswd" <<'CHP'
#!/bin/sh
IFS= read -r line || exit 1
u=${line%%:*}
_tmp=$(mktemp)
awk -F: -v u="$u" 'BEGIN{OFS=":"} $1==u{$2="$6$testsalt$flowhash"} {print}' \
	"$USRMANAGE_SHADOW" > "$_tmp" || exit 1
if grep -q "^${u}:" "$_tmp"; then
	mv "$_tmp" "$USRMANAGE_SHADOW"
else
	rm -f "$_tmp"
	printf '%s:$6$testsalt$flowhash:0:99999:7:::\n' "$u" >> "$USRMANAGE_SHADOW" || exit 1
fi
chmod 0600 "$USRMANAGE_SHADOW" 2>/dev/null || true
exit 0
CHP
chmod +x "$TMP/bin/passwd" "$TMP/bin/chpasswd"
_oldpath=$PATH
export PATH="$TMP/bin:/usr/bin:/bin"
USRMANAGE_DRY_RUN=0
: > "$USRMANAGE_AUDIT"
printf 'FlowPassAdd1!\n' | um_with_lock um_mut_add flowu readonly 0 0
um_is_managed flowu && ok "flow: add flowu registered" || bad "flow: add flowu not managed"
[ "$(um_role_of flowu)" = "readonly" ] && ok "flow: add role readonly" || bad "flow: add role $(um_role_of flowu)"

# Second admin already present (ops); promote then demote flowu.
um_with_lock um_mut_set_role flowu admin
um_in_wheel flowu && ok "flow: add→promote wheel" || bad "flow: promote after add"
printf 'FlowPassAdd2!\n' | um_with_lock um_mut_passwd flowu 0
ok "flow: passwd after add"
um_with_lock um_mut_set_role flowu readonly
um_in_wheel flowu && bad "flow: still wheel after demote" || ok "flow: demote after add"
um_with_lock um_mut_del flowu 0
um_is_managed flowu && bad "flow: flowu still managed" || ok "flow: del after add"
USRMANAGE_DRY_RUN=1
export PATH="$_oldpath"
rm -f "$TMP/bin/passwd" "$TMP/bin/chpasswd" "$TMP/bin/flock"

# Preferred useradd can add an account with a retained home. Exercise both
# failure branches after it succeeds, including the manual cleanup fallback.
for _failed_step in uid_floor wheel_grant fresh_home; do
	_fixture_user="home_${_failed_step}"
	_fixture_home="$USRMANAGE_HOME_ROOT/$_fixture_user"
	if [ "$_failed_step" != fresh_home ]; then
		mkdir -p "$_fixture_home"
		printf 'retained files\n' > "$_fixture_home/notes"
	fi
	rm -f "$TMP/rollback-userdel"
	if (
		USRMANAGE_DRY_RUN=0
		um_password_capture_fd() { return 0; }
		useradd() {
			_fixture_uid=1100
			[ "$_failed_step" != uid_floor ] || _fixture_uid=999
			mkdir -p "$3"
			printf '%s:x:%s:%s::%s:/bin/ash\n' "$6" "$_fixture_uid" "$_fixture_uid" "$3" >> "$USRMANAGE_PASSWD"
			printf '%s:!:0:99999:7:::\n' "$6" >> "$USRMANAGE_SHADOW"
			printf '%s:x:%s:\n' "$6" "$_fixture_uid" >> "$USRMANAGE_GROUP"
		}
		userdel() { printf '%s\n' "$1" > "$TMP/rollback-userdel"; return 1; }
		deluser() { return 1; }
		um_wheel_add_user() { return 1; }
		um_with_lock um_mut_add "$_fixture_user" admin 0 0
	) >"$TMP/add-failure.out" 2>&1; then
		bad "$_failed_step: add should fail"
	fi
	grep -qx 'error: create_failed' "$TMP/add-failure.out" || bad "$_failed_step: add did not reach creation"
	if [ "$_failed_step" = fresh_home ]; then
		grep -qx -- '-r' "$TMP/rollback-userdel" || bad "$_failed_step: cleanup skipped purge for the new home"
		[ ! -e "$_fixture_home" ] || bad "$_failed_step: newly created home was left behind"
	else
		grep -qx "$_fixture_user" "$TMP/rollback-userdel" || bad "$_failed_step: cleanup requested a home purge"
		grep -qx 'retained files' "$_fixture_home/notes" 2>/dev/null || bad "$_failed_step: retained home was removed"
	fi
	if um_user_exists "$_fixture_user" || um_is_managed "$_fixture_user"; then
		bad "$_failed_step: account was not rolled back"
	fi
done

if [ "$fail" -ne 0 ]; then
	echo "test_mutator_flows: FAILED" >&2
	exit 1
fi
echo "test_mutator_flows: ok"
