#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Lucas Albers <lucas.b.albers@gmail.com>
#
# Shared library for usrmanage. Sourced by /usr/sbin/usrmanage.
# BusyBox ash-safe: no pipefail, no bashisms. Paths overridable for tests.

# Defaults. Account-file path and behavior overrides (PASSWD / SHADOW / GROUP /
# REGISTRY / SUDOERS / UID_FLOOR / HOME_ROOT and the infra file paths below)
# are honored ONLY when USRMANAGE_TEST_OVERRIDES=1 (host hermetic tests). In
# production a stray USRMANAGE_* override — e.g. on a forbidden NOPASSWD
# sudoers line — must never redirect root writes to arbitrary paths (#72 / #65).
: "${USRMANAGE_PASS_MINLEN:=8}"
: "${USRMANAGE_UCI_POLICY:=usrmanage.policy}"
: "${USRMANAGE_AUDIT_MAX_BYTES:=131072}"
: "${USRMANAGE_SHELL:=/bin/ash}"
: "${USRMANAGE_SRC:=cli}"
: "${USRMANAGE_ACTOR:=}"
: "${USRMANAGE_DRY_RUN:=0}"
: "${USRMANAGE_LIB_DIR:=/usr/lib/usrmanage}"
: "${USRMANAGE_RPCD_CONFIG:=/etc/config/rpcd}"

# Opt-in LuCI login helpers (issue #86)
if [ -f "$USRMANAGE_LIB_DIR/usrmanage-luci-login.sh" ]; then
	# shellcheck disable=SC1090,SC1091
	. "$USRMANAGE_LIB_DIR/usrmanage-luci-login.sh"
fi

# Frozen health projector (readonly observer LuCI)
if [ -f "$USRMANAGE_LIB_DIR/usrmanage-health.sh" ]; then
	# shellcheck disable=SC1090,SC1091
	. "$USRMANAGE_LIB_DIR/usrmanage-health.sh"
fi

if [ "${USRMANAGE_TEST_OVERRIDES:-0}" = "1" ]; then
	# Hermetic test env: honor the overrides below.
	: "${USRMANAGE_ETC:=/etc/usrmanage}"
	: "${USRMANAGE_REGISTRY:=$USRMANAGE_ETC/users}"
	: "${USRMANAGE_AUDIT_DIR:=/var/log/usrmanage}"
	: "${USRMANAGE_AUDIT:=$USRMANAGE_AUDIT_DIR/audit.log}"
	: "${USRMANAGE_LOCK:=/var/lock/usrmanage.lock}"
	: "${USRMANAGE_INCOMPLETE:=$USRMANAGE_ETC/incomplete}"
	: "${USRMANAGE_PASSWD:=/etc/passwd}"
	: "${USRMANAGE_SHADOW:=/etc/shadow}"
	: "${USRMANAGE_GROUP:=/etc/group}"
	: "${USRMANAGE_SUDOERS:=/etc/sudoers.d/usrmanage}"
	: "${USRMANAGE_UID_FLOOR:=1000}"
	: "${USRMANAGE_HOME_ROOT:=/home}"
else
	# Production: overrides are inert — force the packaged defaults.
	USRMANAGE_ETC=/etc/usrmanage
	USRMANAGE_REGISTRY=$USRMANAGE_ETC/users
	USRMANAGE_AUDIT_DIR=/var/log/usrmanage
	USRMANAGE_AUDIT=$USRMANAGE_AUDIT_DIR/audit.log
	USRMANAGE_LOCK=/var/lock/usrmanage.lock
	USRMANAGE_INCOMPLETE=$USRMANAGE_ETC/incomplete
	USRMANAGE_PASSWD=/etc/passwd
	USRMANAGE_SHADOW=/etc/shadow
	USRMANAGE_GROUP=/etc/group
	USRMANAGE_SUDOERS=/etc/sudoers.d/usrmanage
	USRMANAGE_UID_FLOOR=1000
	USRMANAGE_HOME_ROOT=/home
fi

# Effective password policy (populated by um_policy_load)
UM_POL_PRESET=openwrt
UM_POL_MIN_LENGTH=8
UM_POL_REJECT_USERNAME=1
UM_POL_REQUIRE_LOWER=0
UM_POL_REQUIRE_UPPER=0
UM_POL_REQUIRE_DIGIT=0
UM_POL_REQUIRE_SPECIAL=0
UM_POL_FAIL_REASON=

um_json_escape() {
	# Escape for JSON string content (RFC 8259 C0 controls).
	awk 'BEGIN {
		RS = ""; ORS = ""
		for (n = 1; n < 128; n++)
			ord[sprintf("%c", n)] = n
	}
	{
		for (i = 1; i <= length($0); i++) {
			c = substr($0, i, 1)
			if (c == "\\") printf "\\\\"
			else if (c == "\"") printf "\\\""
			else if (c == "\t") printf "\\t"
			else if (c == "\r") printf "\\r"
			else if (c == "\n") printf "\\n"
			else {
				o = ord[c] + 0
				if (o > 0 && o < 32)
					printf "\\u%04x", o
				else if (o == 127)
					printf "\\u007f"
				else
					printf "%s", c
			}
		}
	}'
}

um_err() {
	printf '%s\n' "$*" >&2
}

um_die() {
	_msg=$*
	# LuCI mutators expect structured JSON on stdout (issue #3 M8).
	# Keep stderr for CLI operators; exit 1 for shell scripts. rpcd ignores
	# the CLI exit status and forwards stdout as the ubus reply.
	if [ "${JSON_OUT:-0}" = "1" ]; then
		_err=$_msg
		case "$_err" in
			error:\ *) _err=${_err#error: } ;;
		esac
		printf '{"ok":false,"error":"%s"}\n' "$(printf '%s' "$_err" | um_json_escape)"
	fi
	um_err "$_msg"
	exit 1
}

um_actor_resolve() {
	_raw=
	if [ -n "$USRMANAGE_ACTOR" ]; then
		_raw=$USRMANAGE_ACTOR
	elif [ -n "${USER:-}" ]; then
		_raw=$USER
	else
		_raw=$(id -un 2>/dev/null) || _raw=
	fi
	# Whitelist: block audit field injection (spaces, =, newlines).
	case "$_raw" in
		''|*[!A-Za-z0-9._@-]*)
			printf '%s' "unknown"
			return 0
			;;
	esac
	_alen=${#_raw}
	if [ "$_alen" -lt 1 ] || [ "$_alen" -gt 64 ]; then
		printf '%s' "unknown"
		return 0
	fi
	printf '%s' "$_raw"
}

um_validate_src() {
	case "${USRMANAGE_SRC:-cli}" in
		cli|luci) ;;
		*) USRMANAGE_SRC=cli ;;
	esac
}

# Sanitize a single audit token (no spaces/=/newlines) for log lines.
um_audit_token() {
	_tok=$1
	_fallback=${2:--}
	case "$_tok" in
		''|*[!A-Za-z0-9._@:=-]*)
			printf '%s' "$_fallback"
			return 0
			;;
	esac
	_tlen=${#_tok}
	if [ "$_tlen" -gt 64 ]; then
		printf '%s' "$_fallback"
		return 0
	fi
	printf '%s' "$_tok"
}

um_require_root() {
	[ "$(id -u)" = "0" ] || um_die "error: manage commands require root"
}

um_validate_username() {
	_name=$1
	case "$_name" in
		''|*[!a-z0-9_-]*|[0-9]*|-*)
			return 1
			;;
	esac
	# leading letter or underscore
	case "$_name" in
		[a-z_]* ) ;;
		*) return 1 ;;
	esac
	# length 1..32
	_len=${#_name}
	[ "$_len" -ge 1 ] && [ "$_len" -le 32 ] || return 1
	# deny-list
	case "$_name" in
		root|daemon|ftp|network|nobody|nogroup|admin|ubus|sync)
			return 1
			;;
	esac
	return 0
}

um_validate_role() {
	case "$1" in
		readonly|admin) return 0 ;;
		*) return 1 ;;
	esac
}

um_uci_bool() {
	case "$1" in
		1|true|yes|on) printf '1' ;;
		*) printf '0' ;;
	esac
}

um_policy_defaults_openwrt() {
	UM_POL_PRESET=openwrt
	UM_POL_MIN_LENGTH=8
	UM_POL_REJECT_USERNAME=1
	UM_POL_REQUIRE_LOWER=0
	UM_POL_REQUIRE_UPPER=0
	UM_POL_REQUIRE_DIGIT=0
	UM_POL_REQUIRE_SPECIAL=0
}

um_policy_apply_preset_values() {
	case "$1" in
		openwrt)
			um_policy_defaults_openwrt
			;;
		standard)
			UM_POL_PRESET=standard
			UM_POL_MIN_LENGTH=10
			UM_POL_REJECT_USERNAME=1
			UM_POL_REQUIRE_LOWER=1
			UM_POL_REQUIRE_UPPER=1
			UM_POL_REQUIRE_DIGIT=1
			UM_POL_REQUIRE_SPECIAL=0
			;;
		strict)
			UM_POL_PRESET=strict
			UM_POL_MIN_LENGTH=12
			UM_POL_REJECT_USERNAME=1
			UM_POL_REQUIRE_LOWER=1
			UM_POL_REQUIRE_UPPER=1
			UM_POL_REQUIRE_DIGIT=1
			UM_POL_REQUIRE_SPECIAL=1
			;;
		*)
			return 1
			;;
	esac
	return 0
}

um_policy_detect_preset() {
	if [ "$UM_POL_MIN_LENGTH" = "8" ] && [ "$UM_POL_REJECT_USERNAME" = "1" ] \
		&& [ "$UM_POL_REQUIRE_LOWER" = "0" ] && [ "$UM_POL_REQUIRE_UPPER" = "0" ] \
		&& [ "$UM_POL_REQUIRE_DIGIT" = "0" ] && [ "$UM_POL_REQUIRE_SPECIAL" = "0" ]; then
		printf 'openwrt'
		return 0
	fi
	if [ "$UM_POL_MIN_LENGTH" = "10" ] && [ "$UM_POL_REJECT_USERNAME" = "1" ] \
		&& [ "$UM_POL_REQUIRE_LOWER" = "1" ] && [ "$UM_POL_REQUIRE_UPPER" = "1" ] \
		&& [ "$UM_POL_REQUIRE_DIGIT" = "1" ] && [ "$UM_POL_REQUIRE_SPECIAL" = "0" ]; then
		printf 'standard'
		return 0
	fi
	if [ "$UM_POL_MIN_LENGTH" = "12" ] && [ "$UM_POL_REJECT_USERNAME" = "1" ] \
		&& [ "$UM_POL_REQUIRE_LOWER" = "1" ] && [ "$UM_POL_REQUIRE_UPPER" = "1" ] \
		&& [ "$UM_POL_REQUIRE_DIGIT" = "1" ] && [ "$UM_POL_REQUIRE_SPECIAL" = "1" ]; then
		printf 'strict'
		return 0
	fi
	printf 'custom'
}

um_policy_label() {
	_p=${1:-$UM_POL_PRESET}
	case "$_p" in
		openwrt) printf 'OpenWrt' ;;
		standard) printf 'Standard' ;;
		strict) printf 'Strict' ;;
		*) printf 'Custom' ;;
	esac
}

um_policy_load() {
	um_policy_defaults_openwrt
	_ml=
	_ru=
	_rl=
	_ru2=
	_rd=
	_rs=
	if command -v uci >/dev/null 2>&1; then
		_ml=$(uci -q get usrmanage.policy.min_length 2>/dev/null) || _ml=
		_ru=$(uci -q get usrmanage.policy.reject_username 2>/dev/null) || _ru=
		_rl=$(uci -q get usrmanage.policy.require_lower 2>/dev/null) || _rl=
		_ru2=$(uci -q get usrmanage.policy.require_upper 2>/dev/null) || _ru2=
		_rd=$(uci -q get usrmanage.policy.require_digit 2>/dev/null) || _rd=
		_rs=$(uci -q get usrmanage.policy.require_special 2>/dev/null) || _rs=
	fi
	[ -n "$_ml" ] && UM_POL_MIN_LENGTH=$_ml
	[ -n "$_ru" ] && UM_POL_REJECT_USERNAME=$(um_uci_bool "$_ru")
	[ -n "$_rl" ] && UM_POL_REQUIRE_LOWER=$(um_uci_bool "$_rl")
	[ -n "$_ru2" ] && UM_POL_REQUIRE_UPPER=$(um_uci_bool "$_ru2")
	[ -n "$_rd" ] && UM_POL_REQUIRE_DIGIT=$(um_uci_bool "$_rd")
	[ -n "$_rs" ] && UM_POL_REQUIRE_SPECIAL=$(um_uci_bool "$_rs")
	case "$UM_POL_MIN_LENGTH" in
		8|10|12|14|16) ;;
		*) UM_POL_MIN_LENGTH=8 ;;
	esac
	UM_POL_PRESET=$(um_policy_detect_preset)
	USRMANAGE_PASS_MINLEN=$UM_POL_MIN_LENGTH
}

um_policy_save() {
	command -v uci >/dev/null 2>&1 || return 1
	# Refuse shared pending changes: they would remain effective after our commit.
	_pending=$(uci -q changes usrmanage 2>/dev/null) || return 1
	[ -z "$_pending" ] || return 1
	_policy_delta=$(mktemp -d "${TMPDIR:-/tmp}/usrmanage-policy.XXXXXX") || return 1
	(
		uci -q -t "$_policy_delta" set usrmanage.policy=usrmanage &&
		uci -q -t "$_policy_delta" set usrmanage.policy.preset="$UM_POL_PRESET" &&
		uci -q -t "$_policy_delta" set usrmanage.policy.min_length="$UM_POL_MIN_LENGTH" &&
		uci -q -t "$_policy_delta" set usrmanage.policy.reject_username="$UM_POL_REJECT_USERNAME" &&
		uci -q -t "$_policy_delta" set usrmanage.policy.require_lower="$UM_POL_REQUIRE_LOWER" &&
		uci -q -t "$_policy_delta" set usrmanage.policy.require_upper="$UM_POL_REQUIRE_UPPER" &&
		uci -q -t "$_policy_delta" set usrmanage.policy.require_digit="$UM_POL_REQUIRE_DIGIT" &&
		uci -q -t "$_policy_delta" set usrmanage.policy.require_special="$UM_POL_REQUIRE_SPECIAL" &&
		uci -q -t "$_policy_delta" commit usrmanage
	)
	_policy_rc=$?
	rm -rf "$_policy_delta"
	return "$_policy_rc"
}

um_policy_bool_json() {
	[ "$1" = "1" ] && printf 'true' || printf 'false'
}

um_policy_set_fields() {
	# preset min reject lower upper digit special
	_preset=$1
	_min=$2
	_rej=$3
	_low=$4
	_up=$5
	_dig=$6
	_spe=$7
	case "$_preset" in
		openwrt|standard|strict)
			um_policy_apply_preset_values "$_preset" || return 1
			;;
		custom)
			case "$_min" in
				8|10|12|14|16) UM_POL_MIN_LENGTH=$_min ;;
				*) um_err "error: invalid min_length"; return 1 ;;
			esac
			UM_POL_REJECT_USERNAME=$(um_uci_bool "${_rej:-0}")
			UM_POL_REQUIRE_LOWER=$(um_uci_bool "${_low:-0}")
			UM_POL_REQUIRE_UPPER=$(um_uci_bool "${_up:-0}")
			UM_POL_REQUIRE_DIGIT=$(um_uci_bool "${_dig:-0}")
			UM_POL_REQUIRE_SPECIAL=$(um_uci_bool "${_spe:-0}")
			UM_POL_PRESET=$(um_policy_detect_preset)
			;;
		*)
			um_err "error: invalid preset"
			return 1
			;;
	esac
	USRMANAGE_PASS_MINLEN=$UM_POL_MIN_LENGTH
	return 0
}

um_policy_json_name() {
	um_policy_load
	_lab=$(um_policy_label "$UM_POL_PRESET")
	_pe=$(printf '%s' "$UM_POL_PRESET" | um_json_escape)
	_le=$(printf '%s' "$_lab" | um_json_escape)
	printf '{"preset":"%s","label":"%s"}\n' "$_pe" "$_le"
}

um_policy_json_full() {
	um_policy_load
	_lab=$(um_policy_label "$UM_POL_PRESET")
	_pe=$(printf '%s' "$UM_POL_PRESET" | um_json_escape)
	_le=$(printf '%s' "$_lab" | um_json_escape)
	printf '{"preset":"%s","label":"%s","min_length":%s,"reject_username":%s,"require_lower":%s,"require_upper":%s,"require_digit":%s,"require_special":%s}\n' \
		"$_pe" "$_le" "$UM_POL_MIN_LENGTH" \
		"$(um_policy_bool_json "$UM_POL_REJECT_USERNAME")" \
		"$(um_policy_bool_json "$UM_POL_REQUIRE_LOWER")" \
		"$(um_policy_bool_json "$UM_POL_REQUIRE_UPPER")" \
		"$(um_policy_bool_json "$UM_POL_REQUIRE_DIGIT")" \
		"$(um_policy_bool_json "$UM_POL_REQUIRE_SPECIAL")"
}

um_str_has_control() {
	# 0 if the string contains a C0 control char (0x01-0x1F) or DEL (0x7f);
	# multi-byte UTF-8 passes. Newline is checked via case because awk
	# RS="" splits records on blank lines; everything else via awk (#72 P2).
	_s=$1
	[ -n "$_s" ] || return 1
	_nl=$(printf '\nx')
	_nl=${_nl%x}
	case "$_s" in
		*"$_nl"*) return 0 ;;
	esac
	printf '%s' "$_s" | awk 'BEGIN {
		RS = ""; ORS = ""
		for (n = 1; n < 128; n++)
			ord[sprintf("%c", n)] = n
	}
	{
		for (i = 1; i <= length($0); i++) {
			c = substr($0, i, 1)
			o = ord[c] + 0
			if ((o > 0 && o < 32) || o == 127) {
				found = 1
				exit
			}
		}
	}
	END { if (found) exit 0; exit 1 }'
}

um_validate_password() {
	_user=$1
	_pass=$2
	UM_POL_FAIL_REASON=
	um_policy_load
	[ -n "$_pass" ] || {
		UM_POL_FAIL_REASON=empty
		return 1
	}
	if um_str_has_control "$_pass"; then
		UM_POL_FAIL_REASON=control_char
		return 1
	fi
	_plen=${#_pass}
	if [ "$_plen" -lt "$UM_POL_MIN_LENGTH" ]; then
		UM_POL_FAIL_REASON=min_length
		return 1
	fi
	if [ "$UM_POL_REJECT_USERNAME" = "1" ] && [ "$_pass" = "$_user" ]; then
		UM_POL_FAIL_REASON=reject_username
		return 1
	fi
	if [ "$UM_POL_REQUIRE_LOWER" = "1" ]; then
		case "$_pass" in
			*[a-z]*) ;;
			*) UM_POL_FAIL_REASON=require_lower; return 1 ;;
		esac
	fi
	if [ "$UM_POL_REQUIRE_UPPER" = "1" ]; then
		case "$_pass" in
			*[A-Z]*) ;;
			*) UM_POL_FAIL_REASON=require_upper; return 1 ;;
		esac
	fi
	if [ "$UM_POL_REQUIRE_DIGIT" = "1" ]; then
		case "$_pass" in
			*[0-9]*) ;;
			*) UM_POL_FAIL_REASON=require_digit; return 1 ;;
		esac
	fi
	if [ "$UM_POL_REQUIRE_SPECIAL" = "1" ]; then
		_stripped=$(printf '%s' "$_pass" | tr -d 'A-Za-z0-9')
		if [ -z "$_stripped" ]; then
			UM_POL_FAIL_REASON=require_special
			return 1
		fi
	fi
	return 0
}

um_ensure_dirs() {
	# um_ensure_dirs [strict] — soft by default; strict hard-fails (issue #3 M4).
	_strict=0
	[ "${1:-}" = "strict" ] && _strict=1
	if [ "$_strict" = "1" ]; then
		mkdir -p "$USRMANAGE_ETC" "$USRMANAGE_AUDIT_DIR" "$(dirname "$USRMANAGE_LOCK")" \
			|| um_die "error: dirs_failed"
		[ -f "$USRMANAGE_REGISTRY" ] || touch "$USRMANAGE_REGISTRY" || um_die "error: dirs_failed"
		[ -f "$USRMANAGE_AUDIT" ] || touch "$USRMANAGE_AUDIT" || um_die "error: dirs_failed"
	else
		mkdir -p "$USRMANAGE_ETC" "$USRMANAGE_AUDIT_DIR" "$(dirname "$USRMANAGE_LOCK")" 2>/dev/null || true
		[ -f "$USRMANAGE_REGISTRY" ] || touch "$USRMANAGE_REGISTRY"
		[ -f "$USRMANAGE_AUDIT" ] || touch "$USRMANAGE_AUDIT"
	fi
	chmod 0750 "$USRMANAGE_AUDIT_DIR" 2>/dev/null || true
	chmod 0640 "$USRMANAGE_REGISTRY" "$USRMANAGE_AUDIT" 2>/dev/null || true
}

um_ensure_dirs_strict() { um_ensure_dirs strict; }

um_is_managed() {
	_u=$1
	[ -f "$USRMANAGE_REGISTRY" ] || return 1
	grep -qx "$_u" "$USRMANAGE_REGISTRY" 2>/dev/null
}

um_registry_add() {
	_u=$1
	um_is_managed "$_u" && return 0
	printf '%s\n' "$_u" >> "$USRMANAGE_REGISTRY" || return 1
	chmod 0640 "$USRMANAGE_REGISTRY" 2>/dev/null || true
	chown 0:0 "$USRMANAGE_REGISTRY" 2>/dev/null || true
}

um_registry_del() {
	# D3: umask 077 temp, chmod 0640, chown 0:0, then mv (match um_atomic_edit).
	_u=$1
	_tmp="${USRMANAGE_REGISTRY}.tmp.$$"
	if [ -f "$USRMANAGE_REGISTRY" ]; then
		(
			umask 077
			grep -vx "$_u" "$USRMANAGE_REGISTRY" > "$_tmp" 2>/dev/null
			_rc=$?
			[ "$_rc" -le 1 ]
		) || {
			rm -f "$_tmp"
			return 1
		}
		chmod 0640 "$_tmp" || {
			rm -f "$_tmp"
			return 1
		}
		chown 0:0 "$_tmp" 2>/dev/null || true
		mv "$_tmp" "$USRMANAGE_REGISTRY" || {
			rm -f "$_tmp"
			return 1
		}
	fi
}

um_passwd_line() {
	# Field-anchored: first colon-field must equal the username exactly (L10 / #118).
	# Unanchored grep -F "${user}:" matched suffixes (tp → ntp, n → daemon).
	# Match awk END exit status to grep: no row → non-zero (callers use || return 1).
	_u=$1
	awk -F: -v u="$_u" '$1 == u { print; found=1; exit } END { exit !found }' "$USRMANAGE_PASSWD" 2>/dev/null
}

um_user_exists() {
	um_passwd_line "$1" >/dev/null
}

um_passwd_field() {
	# um_passwd_field <user> <field> — 3=uid 4=gid 6=home 7=shell
	_line=$(um_passwd_line "$1") || return 1
	printf '%s' "$_line" | cut -d: -f"$2"
}

um_user_uid() { um_passwd_field "$1" 3; }
um_user_gid() { um_passwd_field "$1" 4; }
um_user_home() { um_passwd_field "$1" 6; }
um_user_shell() { um_passwd_field "$1" 7; }

um_user_locked() {
	_u=$1
	_sh=$(awk -F: -v u="$_u" '$1 == u { print $2; found=1; exit } END { exit !found }' "$USRMANAGE_SHADOW" 2>/dev/null) || return 1
	case "$_sh" in
		'!'*|'*'*) return 0 ;;
		*) return 1 ;;
	esac
}

um_in_wheel() {
	_u=$1
	_line=$(grep -m1 '^wheel:' "$USRMANAGE_GROUP" 2>/dev/null) || return 1
	_members=$(printf '%s' "$_line" | cut -d: -f4)
	case ",${_members}," in
		*",${_u},"*) return 0 ;;
		*) return 1 ;;
	esac
}

um_role_of() {
	_u=$1
	if um_in_wheel "$_u"; then
		printf '%s' "admin"
	else
		printf '%s' "readonly"
	fi
}

um_count_managed_admins() {
	_n=0
	[ -f "$USRMANAGE_REGISTRY" ] || { printf '%s' "0"; return 0; }
	while IFS= read -r _u || [ -n "$_u" ]; do
		case "$_u" in
			''|\#*) continue ;;
		esac
		um_user_exists "$_u" || continue
		if um_in_wheel "$_u"; then
			_n=$((_n + 1))
		fi
	done < "$USRMANAGE_REGISTRY"
	printf '%s' "$_n"
}

# Live managed users only (registry names that still exist in passwd).
# Stale I5 registry leftovers do not count — used by doctor wheel severity.
um_count_managed_users() {
	_cmu_n=0
	[ -f "$USRMANAGE_REGISTRY" ] || { printf '%s' "0"; return 0; }
	while IFS= read -r _cmu_u || [ -n "$_cmu_u" ]; do
		case "$_cmu_u" in
			''|\#*) continue ;;
		esac
		um_user_exists "$_cmu_u" || continue
		_cmu_n=$((_cmu_n + 1))
	done < "$USRMANAGE_REGISTRY"
	printf '%s' "$_cmu_n"
}

# Print 3–4 digit octal mode, or return 1 if unmeasurable / garbage.
# BusyBox may expose a non-functional `stat` stub — validate output.
um_file_mode_octal() {
	_fmo_p=$1
	_fmo_m=
	_fmo_m=$(stat -c '%a' "$_fmo_p" 2>/dev/null) || _fmo_m=
	case "$_fmo_m" in
		[0-7][0-7][0-7]|[0-7][0-7][0-7][0-7])
			printf '%s' "$_fmo_m"
			return 0
			;;
	esac
	_fmo_m=$(stat -f '%OLp' "$_fmo_p" 2>/dev/null) || _fmo_m=
	case "$_fmo_m" in
		[0-7][0-7][0-7]|[0-7][0-7][0-7][0-7])
			printf '%s' "$_fmo_m"
			return 0
			;;
	esac
	return 1
}

um_audit_rotate_if_needed() {
	[ -f "$USRMANAGE_AUDIT" ] || return 0
	_sz=$(wc -c < "$USRMANAGE_AUDIT" 2>/dev/null | tr -d ' ')
	[ -n "$_sz" ] || return 0
	if [ "$_sz" -gt "$USRMANAGE_AUDIT_MAX_BYTES" ]; then
		_keep=$((USRMANAGE_AUDIT_MAX_BYTES / 2))
		_rot="${USRMANAGE_AUDIT}.1"
		# L6: write under umask 077 (ambient umask would leave .1 world-readable
		# until the post-mv chmod), then chown before rename.
		(
			umask 077
			tail -c "$_keep" "$USRMANAGE_AUDIT" > "$_rot" 2>/dev/null
		) && {
			chmod 0640 "$_rot" 2>/dev/null || true
			chown 0:0 "$_rot" 2>/dev/null || true
			mv "$_rot" "$USRMANAGE_AUDIT"
		}
		rm -f "$_rot" 2>/dev/null || true
		chmod 0640 "$USRMANAGE_AUDIT" 2>/dev/null || true
		chown 0:0 "$USRMANAGE_AUDIT" 2>/dev/null || true
	fi
}

um_audit() {
	# um_audit <action> <user> <result> [reason] [role]
	_action=$(um_audit_token "$1" "unknown")
	_auser=$(um_audit_token "$2" "invalid")
	_result=$(um_audit_token "$3" "fail")
	_reason=
	[ -n "${4:-}" ] && _reason=$(um_audit_token "$4" "")
	_role=
	[ -n "${5:-}" ] && _role=$(um_audit_token "$5" "")
	um_validate_src
	_actor=$(um_actor_resolve)
	_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)
	_line="${_ts} ${_action} user=${_auser}"
	[ -n "$_role" ] && _line="${_line} role=${_role}"
	_line="${_line} actor=${_actor} src=${USRMANAGE_SRC} result=${_result}"
	[ -n "$_reason" ] && _line="${_line} reason=${_reason}"
	um_ensure_dirs
	um_audit_rotate_if_needed
	printf '%s\n' "$_line" >> "$USRMANAGE_AUDIT"
	logger -t usrmanage -- "$_line" 2>/dev/null || true
}

um_incomplete_set() {
	# L12: ambient umask 022 would leave the marker 0644 (world-readable
	# in-flight mutator). Match registry: umask 077 write, then 0640 / 0:0.
	( umask 077; printf '%s\n' "$1" > "$USRMANAGE_INCOMPLETE" ) || return 1
	chmod 0640 "$USRMANAGE_INCOMPLETE" 2>/dev/null || true
	chown 0:0 "$USRMANAGE_INCOMPLETE" 2>/dev/null || true
}

um_incomplete_clear() {
	rm -f "$USRMANAGE_INCOMPLETE"
}

# Multi-file transaction snapshots (create/delete/set-role; includes rpcd for
# opt-in LuCI logins). Restored on EXIT unless um_tx_commit runs. Paths honor
# USRMANAGE_*.
# EXIT hook is installed once. BusyBox ash/dash cannot reliably chain a prior
# EXIT trap via $(trap | grep) capture (empty inside command substitution), so
# we do not attempt chaining. The shipped CLI installs no prior EXIT trap;
# the hook alone is the safety net for uncommitted transactions.
UM_TX_SNAPDIR=
UM_TX_COMMITTED=0
UM_TX_ACTIVE=0

um_tx_exit_hook() {
	_tx_rc=$?
	if [ "${UM_TX_ACTIVE:-0}" = "1" ] && [ "${UM_TX_COMMITTED:-0}" != "1" ]; then
		um_tx_rollback || _tx_rc=1
	fi
	[ "$_tx_rc" -eq 0 ] || exit "$_tx_rc"
}

um_tx_ensure_exit_hook() {
	# Always install in this shell — EXIT traps are not inherited across
	# subshells, so a once-only flag would skip install after the parent ran.
	trap 'um_tx_exit_hook' EXIT
}

um_tx_snap_one() {
	_tx_src=$1
	_tx_label=$2
	[ -n "$UM_TX_SNAPDIR" ] || return 1
	if [ -f "$_tx_src" ]; then
		cp "$_tx_src" "${UM_TX_SNAPDIR}/${_tx_label}" || return 1
	else
		printf 'missing\n' > "${UM_TX_SNAPDIR}/${_tx_label}.missing"
	fi
	return 0
}

um_tx_begin() {
	# Snapshot passwd/shadow/group/registry/rpcd for rollback on failure. rpcd
	# carries the opt-in LuCI login config so mutators that drop or rewrite
	# owned web logins stay inside the rollback blast radius (issue #94 M3).
	# Install EXIT hook + ACTIVE before the snap loop so a mid-begin
	# um_die still cleans the snapdir (via rollback incomplete-begin path).
	if [ "${UM_TX_ACTIVE:-0}" = "1" ]; then
		um_die "error: tx_nested"
	fi
	UM_TX_COMMITTED=0
	UM_TX_SNAPDIR=$(mktemp -d "${TMPDIR:-/tmp}/usrmanage-tx.XXXXXX") \
		|| um_die "error: tx_snapshot_failed"
	um_tx_ensure_exit_hook
	UM_TX_ACTIVE=1
	um_tx_snap_one "$USRMANAGE_PASSWD" passwd || um_die "error: tx_snapshot_failed"
	um_tx_snap_one "$USRMANAGE_SHADOW" shadow || um_die "error: tx_snapshot_failed"
	um_tx_snap_one "$USRMANAGE_GROUP" group || um_die "error: tx_snapshot_failed"
	um_tx_snap_one "$USRMANAGE_REGISTRY" registry || um_die "error: tx_snapshot_failed"
	um_tx_snap_one "$USRMANAGE_RPCD_CONFIG" rpcd || um_die "error: tx_snapshot_failed"
	# Marker: rollback treats missing .complete as aborted begin (discard snapdir).
	touch "${UM_TX_SNAPDIR}/.complete" || um_die "error: tx_snapshot_failed"
}

um_tx_restore_one() {
	_tx_dst=$1
	_tx_label=$2
	_tx_mode=
	[ -n "$UM_TX_SNAPDIR" ] || return 1
	if [ -f "${UM_TX_SNAPDIR}/${_tx_label}.missing" ]; then
		rm -f "$_tx_dst" || return 1
		return 0
	fi
	[ -f "${UM_TX_SNAPDIR}/${_tx_label}" ] || return 1
	case "$_tx_label" in
		shadow|rpcd) _tx_mode=0600 ;;
		passwd|group) _tx_mode=0644 ;;
		registry) _tx_mode=0640 ;;
		*) _tx_mode=0600 ;;
	esac
	# I4: restore via temp+rename (same torn-write discipline as um_atomic_edit).
	_tx_tmp="${_tx_dst}.txrest.$$"
	(
		umask 077
		cp "${UM_TX_SNAPDIR}/${_tx_label}" "$_tx_tmp"
	) || {
		rm -f "$_tx_tmp"
		return 1
	}
	chmod "$_tx_mode" "$_tx_tmp" 2>/dev/null || {
		rm -f "$_tx_tmp"
		return 1
	}
	chown 0:0 "$_tx_tmp" 2>/dev/null || true
	mv "$_tx_tmp" "$_tx_dst" || {
		rm -f "$_tx_tmp"
		return 1
	}
	return 0
}

um_tx_rollback() {
	[ "${UM_TX_COMMITTED:-0}" = "1" ] && return 0
	[ -n "${UM_TX_SNAPDIR:-}" ] || {
		UM_TX_ACTIVE=0
		return 0
	}
	# Aborted begin (never reached .complete): live files untouched; discard.
	if [ ! -f "${UM_TX_SNAPDIR}/.complete" ]; then
		UM_TX_ACTIVE=0
		rm -rf "$UM_TX_SNAPDIR"
		UM_TX_SNAPDIR=
		return 0
	fi
	_ok=1
	um_tx_restore_one "$USRMANAGE_PASSWD" passwd || _ok=0
	um_tx_restore_one "$USRMANAGE_SHADOW" shadow || _ok=0
	um_tx_restore_one "$USRMANAGE_GROUP" group || _ok=0
	um_tx_restore_one "$USRMANAGE_REGISTRY" registry || _ok=0
	um_tx_restore_one "$USRMANAGE_RPCD_CONFIG" rpcd || _ok=0
	UM_TX_ACTIVE=0
	if [ "$_ok" != "1" ]; then
		# Keep snapdir for CLI/doctor recovery (tmpfs until reboot).
		# Callers must pass path= into um_die so JSON/LuCI see it (stdout);
		# um_err covers CLI stderr. Doctor scans for orphaned usrmanage-tx.*.
		um_err "error: tx_restore_failed path=$UM_TX_SNAPDIR"
		return 1
	fi
	rm -rf "$UM_TX_SNAPDIR"
	UM_TX_SNAPDIR=
	return 0
}

um_tx_commit() {
	UM_TX_COMMITTED=1
	UM_TX_ACTIVE=0
	[ -n "${UM_TX_SNAPDIR:-}" ] && rm -rf "$UM_TX_SNAPDIR"
	UM_TX_SNAPDIR=
}

# Atomic awk rewrite: umask 077 temp, fixed mode + chown 0:0, then mv (D3).
# Usage: um_atomic_edit <path> <octal_mode> [awk args...]
# Remaining args are passed to awk; <path> is appended as the input file.
um_atomic_edit() {
	_path=$1
	_mode=$2
	shift 2
	_tmp="${_path}.tmp.$$"
	(
		umask 077
		awk "$@" "$_path" > "$_tmp"
	) || {
		rm -f "$_tmp"
		return 1
	}
	chmod "$_mode" "$_tmp" || {
		rm -f "$_tmp"
		return 1
	}
	chown 0:0 "$_tmp" 2>/dev/null || true
	mv "$_tmp" "$_path" || {
		rm -f "$_tmp"
		return 1
	}
	return 0
}

# Smallest free uid in USRMANAGE_UID_FLOOR..60000 whose paired gid is free (D4).
# Prints "uid gid" on success. Audits and returns 1 on range exhaustion.
um_id_taken() {
	# um_id_taken <file> <id>
	awk -F: -v id="$2" '$3 == id { found = 1; exit } END { exit !found }' "$1" 2>/dev/null
}

um_uid_taken() { um_id_taken "$USRMANAGE_PASSWD" "$1"; }
um_gid_taken() { um_id_taken "$USRMANAGE_GROUP" "$1"; }

um_alloc_ids() {
	_uid=$USRMANAGE_UID_FLOOR
	while [ "$_uid" -le 60000 ]; do
		if ! um_uid_taken "$_uid" && ! um_gid_taken "$_uid"; then
			printf '%s %s\n' "$_uid" "$_uid"
			return 0
		fi
		_uid=$((_uid + 1))
	done
	um_audit "denied" "-" "fail" "uid_range_exhausted" || true
	um_err "error: uid_range_exhausted"
	return 1
}

um_lock_open() {
	# Create / tighten the op lock so unprivileged local UIDs cannot take
	# LOCK_EX on a world-readable fd (L7). flock(2) grants exclusive locks on
	# read-only descriptors; a 0644 lock is therefore a DoS on every mutator.
	# Explicit chmod also tightens a file left 0644 by an older build (survives
	# until reboot otherwise).
	( umask 077; : >> "$USRMANAGE_LOCK" ) 2>/dev/null || return 1
	chmod 0600 "$USRMANAGE_LOCK" 2>/dev/null || true
	chown 0:0 "$USRMANAGE_LOCK" 2>/dev/null || true
	return 0
}

um_with_lock() {
	# um_with_lock <shell function name> [args...]
	# Requires flock (BusyBox or util-linux). No mkdir fallback — that path
	# broke set -e and left stale locks on um_die (issue #3 C3/C4).
	# BusyBox flock on OpenWrt 24.10/25.12 has no -w timeout (only -sxun);
	# a stuck holder therefore blocks concurrent callers indefinitely.
	um_ensure_dirs_strict
	command -v flock >/dev/null 2>&1 || um_die "error: flock_required"
	um_lock_open || um_die "error: lock_open_failed"
	_fn=$1
	shift
	(
		flock -x 9 || exit 1
		"$_fn" "$@"
	) 9>"$USRMANAGE_LOCK"
}

um_ensure_wheel_group() {
	if grep -q '^wheel:' "$USRMANAGE_GROUP" 2>/dev/null; then
		return 0
	fi
	if [ "$USRMANAGE_DRY_RUN" = "1" ]; then
		return 0
	fi
	if command -v groupadd >/dev/null 2>&1; then
		groupadd -r wheel 2>/dev/null || groupadd wheel || return 1
	else
		_gid=100
		while grep -q ":${_gid}:" "$USRMANAGE_GROUP" 2>/dev/null; do
			_gid=$((_gid + 1))
		done
		echo "wheel:x:${_gid}:" >> "$USRMANAGE_GROUP"
	fi
}

um_wheel_add_user() {
	_u=$1
	um_ensure_wheel_group || return 1
	if um_in_wheel "$_u"; then
		return 0
	fi
	if command -v gpasswd >/dev/null 2>&1; then
		gpasswd -a "$_u" wheel >/dev/null 2>&1 && um_in_wheel "$_u" && return 0
	fi
	if command -v usermod >/dev/null 2>&1; then
		usermod -a -G wheel "$_u" >/dev/null 2>&1 && um_in_wheel "$_u" && return 0
	fi
	# Manual append to wheel members (atomic replace, D3 modes)
	# shellcheck disable=SC2016
	if um_atomic_edit "$USRMANAGE_GROUP" 0644 -v u="$_u" -F: '
		BEGIN { OFS=":" }
		$1=="wheel" {
			if ($4 == "") $4 = u
			else if (index("," $4 ",", "," u ",") == 0) $4 = $4 "," u
		}
		{ print }
	'; then
		um_in_wheel "$_u"
		return $?
	fi
	return 1
}

um_wheel_del_user() {
	_u=$1
	if ! um_in_wheel "$_u"; then
		return 0
	fi
	if command -v gpasswd >/dev/null 2>&1; then
		gpasswd -d "$_u" wheel >/dev/null 2>&1 || true
		if ! um_in_wheel "$_u"; then
			return 0
		fi
	fi
	# shellcheck disable=SC2016
	if um_atomic_edit "$USRMANAGE_GROUP" 0644 -v u="$_u" -F: '
		BEGIN { OFS=":" }
		$1=="wheel" {
			n = split($4, a, ",")
			out = ""
			for (i = 1; i <= n; i++) {
				if (a[i] == "" || a[i] == u) continue
				if (out == "") out = a[i]
				else out = out "," a[i]
			}
			$4 = out
		}
		{ print }
	'; then
		if um_in_wheel "$_u"; then
			return 1
		fi
		return 0
	fi
	return 1
}

um_user_hash_is_sha512() {
	# um_user_hash_is_sha512 <user> — true iff the stored shadow hash is
	# sha512 crypt ($6$). Field-anchored lookup, same idiom as um_user_locked.
	_sh=$(awk -F: -v u="$1" '$1 == u { print $2; found=1; exit } END { exit !found }' "$USRMANAGE_SHADOW" 2>/dev/null) || return 1
	# shellcheck disable=SC2016
	case "$_sh" in
		'$6$'*) return 0 ;;
		*) return 1 ;;
	esac
}

um_password_write() {
	# um_password_write <user> <password> — chpasswd preferred; busybox passwd -a sha512.
	# Fail closed (#148): BusyBox chpasswd hashes with the build-time
	# CONFIG_FEATURE_DEFAULT_PASSWD_ALGO, which may be md5/des on some images.
	# After every write the stored shadow hash must be $6$; otherwise retry via
	# the pinned busybox path and fail loudly rather than leave a weak hash.
	_u=$1
	_pw=$2
	# Prefer chpasswd (stdin: user:pass) — avoids shell echo | passwd
	if command -v chpasswd >/dev/null 2>&1; then
		printf '%s:%s\n' "$_u" "$_pw" | chpasswd
		_rc=$?
		if [ "$_rc" = "0" ] && um_user_hash_is_sha512 "$_u"; then
			_pw=
			return 0
		fi
	fi
	# Weak or unverified write (or no chpasswd): pipe new+retype; pin sha512
	# crypt ($6$) via -a (D6), then re-verify before accepting the result.
	printf '%s\n%s\n' "$_pw" "$_pw" | passwd -a sha512 "$_u" >/dev/null 2>&1
	_rc=$?
	_pw=
	if [ "$_rc" != "0" ]; then
		# Tool failure (missing/broken passwd): NOT an unverified-hash
		# condition — rc=1 so um_mut_passwd keeps the legacy fail audit
		# instead of mislabeling it password_hash_unverified (CodeRabbit r4).
		return 1
	fi
	if um_user_hash_is_sha512 "$_u"; then
		return 0
	fi
	um_err "error: password_hash_unverified"
	# rc=2 signals "unverifiable hash" distinctly from a tool failure (rc=1),
	# so um_mut_passwd can audit/report the real reason (CodeRabbit r2 fold).
	return 2
}

um_password_capture_fd() {
	# um_password_capture_fd <user> <fd>
	# Read password once from FD (no echo to logs) and stage it in
	# UM_PASSWORD_STAGED. The whole fd is validated, not just the first line:
	# an embedded (or trailing) newline must fail explicitly instead of
	# silently truncating the secret (#72 P2). Policy failures return 1 with
	# UM_POL_FAIL_REASON set and leave the staged value empty.
	_u=$1
	_fd=$2
	UM_PASSWORD_STAGED=
	# shellcheck disable=SC2039
	IFS= read -r UM_PASSWORD_STAGED <&"$_fd" || true
	if [ ! -t "$_fd" ]; then
		# Non-TTY fd: any second line (even an empty one) means the caller
		# sent a multi-line value — reject before touching the account.
		_has_more=0
		_rest=
		if IFS= read -r _rest <&"$_fd" || [ -n "$_rest" ]; then
			_has_more=1
		fi
		_rest=
		if [ "$_has_more" = "1" ]; then
			UM_PASSWORD_STAGED=
			UM_POL_FAIL_REASON=multi_line
			return 1
		fi
	fi
	um_validate_password "$_u" "$UM_PASSWORD_STAGED" || {
		UM_PASSWORD_STAGED=
		return 1
	}
	return 0
}

um_password_tty_echo_on() {
	command -v stty >/dev/null 2>&1 || return 0
	stty echo 2>/dev/null || true
}

um_password_read_hidden() {
	# um_password_read_hidden <prompt> — read one line without echo; sets
	# UM_PASSWORD_READ_HIDDEN. Uses stty -echo when stty exists (fail-closed
	# on error); otherwise BusyBox ash/bash read -s (stock OpenWrt has no stty;
	# -s is part of ASH_BASH_COMPAT, not ASH_READ_NCHARS).
	_label="$1"
	UM_PASSWORD_READ_HIDDEN=
	printf '%s' "$_label" >&2
	if [ "${USRMANAGE_TEST_OVERRIDES:-0}" = "1" ] && [ "${USRMANAGE_TEST_FORCE_READ_S:-0}" = "1" ]; then
		# Host test hook: stock OpenWrt has no stty applet; desktop busybox may
		# still expose stty as an applet — force the read -s path (#cli-no-echo).
		# shellcheck disable=SC2039,SC3045
		if ! IFS= read -s -r UM_PASSWORD_READ_HIDDEN; then
			UM_POL_FAIL_REASON=read_error
			printf '\n' >&2
			return 1
		fi
	elif command -v stty >/dev/null 2>&1; then
		# INT/TERM only — never EXIT (um_tx_exit_hook owns EXIT; BusyBox ash
		# cannot chain traps). Prompt runs before um_tx_begin on add/passwd.
		trap 'um_password_tty_echo_on; exit 130' INT
		trap 'um_password_tty_echo_on; exit 143' TERM
		if ! stty -echo 2>/dev/null; then
			trap - INT TERM
			UM_POL_FAIL_REASON=echo_disable
			um_err "error: cannot disable terminal echo; use --password-fd"
			return 1
		fi
		if ! IFS= read -r UM_PASSWORD_READ_HIDDEN; then
			um_password_tty_echo_on
			trap - INT TERM
			UM_POL_FAIL_REASON=read_error
			printf '\n' >&2
			return 1
		fi
		um_password_tty_echo_on
		trap - INT TERM
	else
		# shellcheck disable=SC2039,SC3045
		if ! IFS= read -s -r UM_PASSWORD_READ_HIDDEN; then
			UM_POL_FAIL_REASON=read_error
			printf '\n' >&2
			return 1
		fi
	fi
	printf '\n' >&2
	return 0
}

um_password_capture_prompt() {
	# um_password_capture_prompt <user> — interactive TTY prompt; stages the
	# accepted value in UM_PASSWORD_STAGED. Echo is restored after each read in
	# um_password_read_hidden; do not install EXIT traps here — um_tx_exit_hook
	# owns EXIT during mutators (BusyBox ash cannot chain traps).
	# Sets UM_POL_FAIL_REASON on failure: no_tty | echo_disable | read_error |
	# mismatch | policy tokens.
	_u="$1"
	_p1=
	_p2=
	UM_PASSWORD_STAGED=
	UM_POL_FAIL_REASON=
	if [ ! -t 0 ]; then
		UM_POL_FAIL_REASON=no_tty
		um_err "error: no TTY; use --password-fd"
		return 1
	fi
	um_password_read_hidden 'New password: ' || return 1
	_p1="$UM_PASSWORD_READ_HIDDEN"
	UM_PASSWORD_READ_HIDDEN=
	um_password_read_hidden 'Confirm password: ' || {
		_p1=
		return 1
	}
	_p2="$UM_PASSWORD_READ_HIDDEN"
	UM_PASSWORD_READ_HIDDEN=
	[ "$_p1" = "$_p2" ] || {
		_p1=
		_p2=
		UM_POL_FAIL_REASON=mismatch
		um_err "error: passwords do not match"
		return 1
	}
	um_validate_password "$_u" "$_p1" || {
		_p1=
		_p2=
		um_err "error: password policy failed (${UM_POL_FAIL_REASON:-policy})"
		return 1
	}
	_p2=
	UM_PASSWORD_STAGED="$_p1"
	_p1=
	return 0
}

um_password_commit() {
	# um_password_commit <user> — write the staged password to shadow
	# (skipped in DRY_RUN) and scrub the staged value.
	_u=$1
	_rc=0
	if [ "$USRMANAGE_DRY_RUN" != "1" ]; then
		um_password_write "$_u" "$UM_PASSWORD_STAGED"
		_rc=$?
	fi
	UM_PASSWORD_STAGED=
	return $_rc
}

um_set_password_from_fd() {
	_u=$1
	_fd=$2
	um_password_capture_fd "$_u" "$_fd" || return 1
	um_password_commit "$_u"
}

um_set_password_prompt() {
	_u=$1
	um_password_capture_prompt "$_u" || return 1
	um_password_commit "$_u"
}

um_lock_account() {
	_u=$1
	if [ "$USRMANAGE_DRY_RUN" = "1" ]; then
		return 0
	fi
	if command -v passwd >/dev/null 2>&1; then
		passwd -l "$_u" >/dev/null 2>&1 && return 0
	fi
	# Already locked (! or * prefix) counts as success when passwd -l fails.
	if um_user_locked "$_u"; then
		return 0
	fi
	if command -v usermod >/dev/null 2>&1; then
		usermod -L "$_u" >/dev/null 2>&1 && return 0
	fi
	# Manual lock: prefix hash with ! while preserving aging fields (D2).
	# shellcheck disable=SC2016
	um_atomic_edit "$USRMANAGE_SHADOW" 0600 -v u="$_u" -F: '
		BEGIN { OFS=":" }
		$1 == u {
			if (substr($2, 1, 1) != "!" && substr($2, 1, 1) != "*")
				$2 = "!" $2
		}
		{ print }
	' && um_user_locked "$_u"
}

um_kill_user_procs() {
	_u=$1
	if [ "$USRMANAGE_DRY_RUN" = "1" ]; then
		return 0
	fi
	# Best-effort; BusyBox may lack pkill -u
	if command -v pkill >/dev/null 2>&1; then
		pkill -u "$_u" 2>/dev/null || true
		sleep 1
		pkill -9 -u "$_u" 2>/dev/null || true
		return 0
	fi
	_uid=$(um_user_uid "$_u") || return 0
	# Fallback: scan /proc
	for _d in /proc/[0-9]*; do
		[ -r "$_d/status" ] || continue
		_pu=$(awk '/^Uid:/{print $2; exit}' "$_d/status" 2>/dev/null) || continue
		if [ "$_pu" = "$_uid" ]; then
			_pid=${_d#/proc/}
			kill "$_pid" 2>/dev/null || true
		fi
	done
	sleep 1
	for _d in /proc/[0-9]*; do
		[ -r "$_d/status" ] || continue
		_pu=$(awk '/^Uid:/{print $2; exit}' "$_d/status" 2>/dev/null) || continue
		if [ "$_pu" = "$_uid" ]; then
			_pid=${_d#/proc/}
			kill -9 "$_pid" 2>/dev/null || true
		fi
	done
	return 0
}

# --- BusyBox / manual account mutation fallbacks (shadow-free) ---

um_passwd_entry_add() {
	_u=$1
	_uid=$2
	_gid=$3
	_home=$4
	_shell=$5
	um_user_exists "$_u" && return 0
	printf '%s:x:%s:%s:%s:%s:%s\n' "$_u" "$_uid" "$_gid" "$_u" "$_home" "$_shell" \
		>> "$USRMANAGE_PASSWD" || return 1
	chmod 0644 "$USRMANAGE_PASSWD" 2>/dev/null || true
	chown 0:0 "$USRMANAGE_PASSWD" 2>/dev/null || true
	return 0
}

um_group_entry_add() {
	_name=$1
	_gid=$2
	_line=$(grep -m1 "^${_name}:" "$USRMANAGE_GROUP" 2>/dev/null) || true
	if [ -n "$_line" ]; then
		_egid=$(printf '%s' "$_line" | cut -d: -f3)
		if [ "$_egid" != "$_gid" ]; then
			um_err "error: group_gid_mismatch"
			return 1
		fi
		return 0
	fi
	printf '%s:x:%s:\n' "$_name" "$_gid" >> "$USRMANAGE_GROUP" || return 1
	chmod 0644 "$USRMANAGE_GROUP" 2>/dev/null || true
	chown 0:0 "$USRMANAGE_GROUP" 2>/dev/null || true
	return 0
}

um_shadow_entry_add() {
	# D2: new-user placeholder is locked "!"; preserve aging defaults.
	_u=$1
	if grep -q "^${_u}:" "$USRMANAGE_SHADOW" 2>/dev/null; then
		return 0
	fi
	# shadow(5): name:pass:lastchg:min:max:warn:inactive:expire
	# Empty lastchg; min=0 max=99999 warn=7 (mirrors stock root:::0:99999:7:::).
	printf '%s:!::0:99999:7:::\n' "$_u" >> "$USRMANAGE_SHADOW" || return 1
	chmod 0600 "$USRMANAGE_SHADOW" 2>/dev/null || true
	chown 0:0 "$USRMANAGE_SHADOW" 2>/dev/null || true
	return 0
}

um_home_create() {
	_u=$1
	_uid=$2
	_gid=$3
	_home=$4
	# Refuse symlinks (matches um_home_remove) — never chmod/chown through them.
	if [ -L "$_home" ]; then
		um_err "error: home_is_symlink"
		return 1
	fi
	# Match useradd -m: do not take over an existing path (incl. root-owned).
	if [ -e "$_home" ]; then
		um_err "error: home_exists"
		return 1
	fi
	mkdir -p "$_home" || return 1
	if [ -L "$_home" ]; then
		um_err "error: home_is_symlink"
		return 1
	fi
	chmod 0750 "$_home" || return 1
	if ! chown "${_uid}:${_gid}" "$_home" 2>/dev/null; then
		# Root must own the home for the new UID; non-root host tests are best-effort.
		if [ "$(id -u 2>/dev/null)" = "0" ]; then
			um_err "error: home_chown_failed"
			return 1
		fi
	fi
	return 0
}

um_passwd_entry_del() {
	_u=$1
	# shellcheck disable=SC2016
	um_atomic_edit "$USRMANAGE_PASSWD" 0644 -v u="$_u" -F: '$1 != u { print }'
}

um_shadow_entry_del() {
	_u=$1
	# shellcheck disable=SC2016
	um_atomic_edit "$USRMANAGE_SHADOW" 0600 -v u="$_u" -F: '$1 != u { print }'
}

um_group_entry_del() {
	# Remove private group named after user; bail if other members present.
	# Supplementary-group cleanup must still run when no private group exists.
	_u=$1
	_line=$(grep -m1 "^${_u}:" "$USRMANAGE_GROUP" 2>/dev/null) || _line=
	if [ -n "$_line" ]; then
		_members=$(printf '%s' "$_line" | cut -d: -f4)
		_others=
		if [ -n "$_members" ]; then
			_others=$(printf '%s' "$_members" | tr ',' '\n' | grep -vx '' | grep -vx "$_u" || true)
		fi
		if [ -n "$_others" ]; then
			um_audit "denied" "$_u" "fail" "group_has_members" || true
			um_err "error: group_has_members"
			return 1
		fi
	fi
	# A same-name group can still be the primary group of another account.
	_keep_group=0
	if [ -n "$_line" ]; then
		_gid=$(printf '%s\n' "$_line" | cut -d: -f3)
		_primary=$(awk -F: -v gid="$_gid" -v u="$_u" '$1 != u && $4 == gid { found=1 } END { print found+0 }' "$USRMANAGE_PASSWD") || return 1
		[ "$_primary" = 0 ] || _keep_group=1
	fi
	# Strip user from all groups and retain a shared primary group.
	# shellcheck disable=SC2016
	um_atomic_edit "$USRMANAGE_GROUP" 0644 -v u="$_u" -v keep="$_keep_group" -F: '
		BEGIN { OFS=":" }
		$1 == u && !keep { next }
		{
			n = split($4, a, ",")
			out = ""
			for (i = 1; i <= n; i++) {
				if (a[i] == "" || a[i] == u) continue
				if (out == "") out = a[i]
				else out = out "," a[i]
			}
			$4 = out
			print
		}
	'
}

um_home_remove() {
	_home=$1
	[ -e "$_home" ] || return 0
	# Refuse symlinks and non-directories
	if [ -L "$_home" ] || [ ! -d "$_home" ]; then
		um_err "error: home_not_directory"
		return 1
	fi
	rm -rf "$_home" || return 1
	return 0
}

um_delete_account() {
	_u=$1
	_purge=$2
	if [ "$USRMANAGE_DRY_RUN" = "1" ]; then
		return 0
	fi
	_home=$(um_user_home "$_u" 2>/dev/null) || _home="${USRMANAGE_HOME_ROOT}/${_u}"
	if command -v userdel >/dev/null 2>&1; then
		if [ "$_purge" = "1" ]; then
			userdel -r "$_u" >/dev/null 2>&1 && return 0
		else
			userdel "$_u" >/dev/null 2>&1 && return 0
		fi
	fi
	if command -v deluser >/dev/null 2>&1; then
		if [ "$_purge" = "1" ]; then
			deluser --remove-home "$_u" >/dev/null 2>&1 && return 0
		else
			deluser "$_u" >/dev/null 2>&1 && return 0
		fi
	fi
	# Manual fallback
	um_passwd_entry_del "$_u" || return 1
	um_shadow_entry_del "$_u" || return 1
	um_group_entry_del "$_u" || return 1
	if [ "$_purge" = "1" ]; then
		um_home_remove "$_home" || return 1
	fi
	return 0
}

um_create_user() {
	_u=$1
	_role=$2
	_create_purge_home=${3:-0}
	if [ "$USRMANAGE_DRY_RUN" = "1" ]; then
		return 0
	fi
	_home="${USRMANAGE_HOME_ROOT}/${_u}"
	if command -v useradd >/dev/null 2>&1; then
		useradd -m -d "$_home" -s "$USRMANAGE_SHELL" "$_u" || return 1
	elif command -v adduser >/dev/null 2>&1; then
		# BusyBox adduser non-interactive (absent on stock OpenWrt)
		adduser -D -h "$_home" -s "$USRMANAGE_SHELL" "$_u" || return 1
	else
		# Manual create: private group gid=uid (D1), locked shadow placeholder (D2)
		_ids=$(um_alloc_ids) || return 1
		_uid=${_ids%% *}
		_gid=${_ids##* }
		um_group_entry_add "$_u" "$_gid" || return 1
		um_passwd_entry_add "$_u" "$_uid" "$_gid" "$_home" "$USRMANAGE_SHELL" || return 1
		um_shadow_entry_add "$_u" || return 1
		um_home_create "$_u" "$_uid" "$_gid" "$_home" || return 1
	fi
	_uid=$(um_user_uid "$_u") || return 1
	if [ "$_uid" -lt "$USRMANAGE_UID_FLOOR" ]; then
		um_delete_account "$_u" "$_create_purge_home" || true
		um_err "error: allocated UID ${_uid} below floor ${USRMANAGE_UID_FLOOR}"
		return 1
	fi
	if [ "$_role" = "admin" ]; then
		um_wheel_add_user "$_u" || {
			um_delete_account "$_u" "$_create_purge_home" || true
			return 1
		}
	fi
	return 0
}

um_doctor_checks() {
	_ok=1
	_json_checks=
	_fail_lines=
	# _add_check ID OK MSG [severity]
	# Failed checks keep ok:false; severity defaults to error (flips top-level ok).
	# warn does not flip top-level ok. Passed checks get severity "ok".
	_add_check() {
		_id=$1
		_cok=$2
		_msg=$3
		_sev=${4:-}
		if [ "$_cok" = "true" ]; then
			_sev=ok
		else
			[ -n "$_sev" ] || _sev=error
			if [ "$_sev" = "error" ]; then
				_ok=0
			fi
			if [ -n "$_fail_lines" ]; then
				_fail_lines="${_fail_lines}
${_sev} ${_id}: ${_msg}"
			else
				_fail_lines="${_sev} ${_id}: ${_msg}"
			fi
		fi
		if [ -n "$_json_checks" ]; then
			_json_checks="${_json_checks},"
		fi
		_em=$(printf '%s' "$_msg" | um_json_escape)
		_json_checks="${_json_checks}{\"id\":\"${_id}\",\"ok\":${_cok},\"severity\":\"${_sev}\",\"msg\":\"${_em}\"}"
	}

	if command -v sudo >/dev/null 2>&1; then
		_add_check sudo true "sudo present"
	else
		_add_check sudo false "sudo missing"
	fi

	# Tool presence is preference info only — stock images use busybox fallbacks.
	if command -v useradd >/dev/null 2>&1 || command -v adduser >/dev/null 2>&1; then
		_add_check useradd true "useradd/adduser present (preferred)"
	else
		_add_check useradd true "useradd/adduser absent; using busybox file fallback"
	fi

	if command -v userdel >/dev/null 2>&1 || command -v deluser >/dev/null 2>&1; then
		_add_check userdel true "userdel/deluser present (preferred)"
	else
		_add_check userdel true "userdel/deluser absent; using busybox file fallback"
	fi

	# Fallback prerequisites: writable account files + home parent + registry.
	# Missing HOME_ROOT is OK — um_home_create does mkdir -p; require a writable
	# ancestor so create can succeed.
	_paths_ok=1
	_paths_msg=
	for _p in "$USRMANAGE_PASSWD" "$USRMANAGE_SHADOW" "$USRMANAGE_GROUP"; do
		if [ ! -f "$_p" ]; then
			_paths_ok=0
			_paths_msg="missing ${_p}"
			break
		fi
		if [ ! -w "$_p" ]; then
			_paths_ok=0
			_paths_msg="not writable ${_p}"
			break
		fi
	done
	if [ "$_paths_ok" = "1" ]; then
		_regdir=$(dirname "$USRMANAGE_REGISTRY")
		if [ ! -d "$_regdir" ] || [ ! -w "$_regdir" ]; then
			_paths_ok=0
			_paths_msg="registry dir not writable"
		elif [ -d "$USRMANAGE_HOME_ROOT" ]; then
			if [ ! -w "$USRMANAGE_HOME_ROOT" ]; then
				_paths_ok=0
				_paths_msg="home parent not writable"
			fi
		else
			_hr_parent=$(dirname "$USRMANAGE_HOME_ROOT")
			if [ ! -d "$_hr_parent" ] || [ ! -w "$_hr_parent" ]; then
				_paths_ok=0
				_paths_msg="home parent not creatable"
			fi
		fi
	fi
	if [ "$_paths_ok" = "1" ]; then
		_add_check fallback_paths true "passwd/shadow/group/registry/home writable"
	else
		_add_check fallback_paths false "fallback paths: ${_paths_msg}"
	fi

	# Wheel is created on first add (um_ensure_wheel_group). Missing with no
	# live managed users is expected (warn). Missing after users exist is error.
	# Residual: foreign wheel members outside the registry are invisible once
	# the wheel: line is gone from group.
	if grep -q '^wheel:' "$USRMANAGE_GROUP" 2>/dev/null; then
		_add_check wheel true "wheel group present"
	else
		_live_mu=$(um_count_managed_users)
		if [ "$_live_mu" = "0" ]; then
			_add_check wheel false "wheel group missing (created when you add the first user)" warn
		else
			_add_check wheel false "wheel group missing with live managed users"
		fi
	fi

	# Symlink check before [ -f ] (which follows links). Mode: validated stat,
	# else BusyBox-safe find -perm 440 (trust nonempty print). Ownership check
	# only when running as root (host tests are non-root).
	if [ -L "$USRMANAGE_SUDOERS" ]; then
		_add_check sudoers false "sudoers path is a symlink"
	elif [ -f "$USRMANAGE_SUDOERS" ]; then
		_su_mode=
		_su_mode=$(um_file_mode_octal "$USRMANAGE_SUDOERS") || _su_mode=
		_su_mode_ok=0
		if [ -n "$_su_mode" ]; then
			case "$_su_mode" in
				440|0440) _su_mode_ok=1 ;;
				*)
					_add_check sudoers false "sudoers mode ${_su_mode} (want 0440)"
					;;
			esac
		else
			_su_find=$(find "$USRMANAGE_SUDOERS" -maxdepth 0 -perm 440 -print 2>/dev/null || true)
			if [ -n "$_su_find" ]; then
				_su_mode_ok=1
				_su_mode=440
			else
				_add_check sudoers false "sudoers mode unknown (want 0440)"
			fi
		fi
		if [ "$_su_mode_ok" = "1" ]; then
			if [ "$(id -u 2>/dev/null)" = "0" ]; then
				_su_own=$(find "$USRMANAGE_SUDOERS" -maxdepth 0 -user root -group root -perm 440 -print 2>/dev/null || true)
				if [ -z "$_su_own" ]; then
					_add_check sudoers false "sudoers not root:root mode 0440"
					_su_mode_ok=0
				fi
			fi
		fi
		if [ "$_su_mode_ok" = "1" ]; then
			if command -v visudo >/dev/null 2>&1; then
				if visudo -cf "$USRMANAGE_SUDOERS" >/dev/null 2>&1; then
					_add_check sudoers true "sudoers fragment ok (mode 0440)"
				else
					_add_check sudoers false "sudoers fragment invalid"
				fi
			else
				_add_check sudoers true "sudoers fragment present mode 0440 (visudo unavailable)"
			fi
		fi
	else
		_add_check sudoers false "sudoers fragment missing"
	fi

	if [ -d "$USRMANAGE_ETC" ] && [ -f "$USRMANAGE_REGISTRY" ]; then
		_add_check registry true "registry ok"
	else
		_add_check registry false "registry missing"
	fi

	if [ -d "$USRMANAGE_AUDIT_DIR" ]; then
		_add_check audit true "audit dir ok"
	else
		_add_check audit false "audit dir missing"
	fi

	if command -v flock >/dev/null 2>&1; then
		_add_check flock true "flock present"
	else
		_add_check flock false "flock missing (required for safe locks)"
	fi

	_add_check lock true "lock path $(dirname "$USRMANAGE_LOCK")"

	# Orphaned tx snapdirs (partial restore kept them for recovery; tmpfs).
	# Skip while the op lock is held — in-flight mutators keep a live snapdir.
	_tx_orphan_msg=
	_tx_orphan_count=0
	_tx_lock_busy=0
	if command -v flock >/dev/null 2>&1; then
		# L11: tighten lock mode before any 9> create (same as um_with_lock / L7).
		um_lock_open || true
		if ! ( flock -n 9 || exit 1 ) 9>"$USRMANAGE_LOCK"; then
			_tx_lock_busy=1
		fi
	fi
	if [ "$_tx_lock_busy" = "1" ]; then
		_add_check tx_snapdirs true "tx lock held; snapdir scan skipped"
	else
		for _tx_d in "${TMPDIR:-/tmp}"/usrmanage-tx.*; do
			[ -d "$_tx_d" ] || continue
			_tx_orphan_count=$((_tx_orphan_count + 1))
			if [ -z "$_tx_orphan_msg" ]; then
				_tx_orphan_msg=$_tx_d
			else
				_tx_orphan_msg="${_tx_orphan_msg} ${_tx_d}"
			fi
		done
		if [ "$_tx_orphan_count" -eq 0 ]; then
			_add_check tx_snapdirs true "no orphaned tx snapdirs"
		else
			_add_check tx_snapdirs false "orphaned tx snapdirs: ${_tx_orphan_msg}"
		fi
	fi

	# Tampered owned LuCI logins (#150): surface as ERROR. Live sessions are
	# auto-revoked inside um_luci_login_state; doctor only reports. The health
	# JSON schema is frozen — no fields are added there.
	_tam_users=
	_insp_fail=
	if [ -f "$USRMANAGE_REGISTRY" ] && command -v um_luci_login_state >/dev/null 2>&1; then
		while IFS= read -r _tam_u || [ -n "$_tam_u" ]; do
			[ -n "$_tam_u" ] || continue
			# Fail closed on inspection errors (CodeRabbit fold): an unreadable
			# state must never be reported as "no tampered owned logins".
			if ! _tam_st=$(um_luci_login_state "$_tam_u" 2>/dev/null); then
				_insp_fail="$_insp_fail $_tam_u"
				continue
			fi
			[ "$_tam_st" = "tampered" ] || continue
			if [ -n "$_tam_users" ]; then
				_tam_users="$_tam_users $_tam_u"
			else
				_tam_users=$_tam_u
			fi
		done < "$USRMANAGE_REGISTRY"
	fi
	if [ -n "$_tam_users" ] && [ -n "$_insp_fail" ]; then
		_add_check luci_tampered false "tampered owned logins (live sessions revoked): ${_tam_users}; state inspection failed:${_insp_fail}"
	elif [ -n "$_tam_users" ]; then
		_add_check luci_tampered false "tampered owned logins (live sessions revoked): ${_tam_users}"
	elif [ -n "$_insp_fail" ]; then
		_add_check luci_tampered false "luci login state inspection failed:${_insp_fail}"
	else
		_add_check luci_tampered true "no tampered owned logins"
	fi

	# A migration can remove the login and still have sessions left to revoke.
	_pending_revoke="$USRMANAGE_ETC/migration-revoke-pending"
	if [ -L "$_pending_revoke" ] || { [ -e "$_pending_revoke" ] && { [ ! -f "$_pending_revoke" ] || [ ! -r "$_pending_revoke" ]; }; }; then
		_add_check luci_migration_revoke false "cannot read the LuCI migration session cleanup queue"
	elif [ -s "$_pending_revoke" ]; then
		_add_check luci_migration_revoke false "LuCI migration session cleanup is pending"
	else
		_add_check luci_migration_revoke true "no pending LuCI migration session cleanup"
	fi

	_incomplete=
	if [ -f "$USRMANAGE_INCOMPLETE" ]; then
		_inc=$(cat "$USRMANAGE_INCOMPLETE" 2>/dev/null)
		_ie=$(printf '%s' "$_inc" | um_json_escape)
		_incomplete="\"${_ie}\""
		_ok=0
	fi

	if [ "${1:-}" = "--json" ] || [ "${JSON_OUT:-0}" = "1" ]; then
		_dok=true
		[ "$_ok" = "1" ] || _dok=false
		_pol=$(um_policy_json_name | tr -d '\n')
		if [ -z "$_incomplete" ]; then
			printf '{"ok":%s,"checks":[%s],"incomplete":[],"policy":%s}\n' "$_dok" "$_json_checks" "$_pol"
		else
			printf '{"ok":%s,"checks":[%s],"incomplete":[%s],"policy":%s}\n' "$_dok" "$_json_checks" "$_incomplete" "$_pol"
		fi
	else
		printf 'doctor ok=%s\n' "$_ok"
		um_policy_load
		printf 'policy=%s min_length=%s\n' "$UM_POL_PRESET" "$UM_POL_MIN_LENGTH"
		[ -z "$_fail_lines" ] || printf '%s\n' "$_fail_lines"
		[ ! -f "$USRMANAGE_INCOMPLETE" ] || um_err "incomplete: $(cat "$USRMANAGE_INCOMPLETE")"
	fi
	[ "$_ok" = "1" ]
}

um_emit_user_json() {
	_u=$1
	_managed=false
	um_is_managed "$_u" && _managed=true
	_uid=$(um_user_uid "$_u" 2>/dev/null) || _uid=0
	_gid=$(um_user_gid "$_u" 2>/dev/null) || _gid=0
	_home=$(um_user_home "$_u" 2>/dev/null) || _home=
	_shell=$(um_user_shell "$_u" 2>/dev/null) || _shell=
	_role=$(um_role_of "$_u")
	_locked=false
	um_user_locked "$_u" && _locked=true
	_luci=none
	if command -v um_luci_login_state >/dev/null 2>&1; then
		_luci=$(um_luci_login_state "$_u") || _luci=error
	fi
	_nu=$(printf '%s' "$_u" | um_json_escape)
	_nh=$(printf '%s' "$_home" | um_json_escape)
	_ns=$(printf '%s' "$_shell" | um_json_escape)
	_nl=$(printf '%s' "$_luci" | um_json_escape)
	printf '{"name":"%s","uid":%s,"gid":%s,"role":"%s","shell":"%s","home":"%s","managed":%s,"locked":%s,"luci_login":"%s"}' \
		"$_nu" "$_uid" "$_gid" "$_role" "$_ns" "$_nh" "$_managed" "$_locked" "$_nl"
}

um_cli_require_readable() {
	# Read commands must not turn inaccessible state into empty/truncated output.
	if [ -f "$1" ] && [ -r "$1" ]; then
		return 0
	fi
	um_die "error: read_failed"
}

um_cmd_list() {
	_all=0
	_json=0
	for _a in "$@"; do
		case "$_a" in
			--all) _all=1 ;;
			--json) _json=1 ;;
		esac
	done
	um_cli_require_readable "$USRMANAGE_PASSWD"
	um_cli_require_readable "$USRMANAGE_SHADOW"
	um_cli_require_readable "$USRMANAGE_REGISTRY"
	um_cli_require_readable "$USRMANAGE_GROUP"
	cat "$USRMANAGE_GROUP" >/dev/null 2>&1 || um_die "error: read_failed"
	_first=1
	if [ "$_json" = "1" ]; then
		printf '{"users":['
	fi
	if [ "$_all" = "1" ]; then
		while IFS=: read -r _name _x _uid _rest; do
			[ -n "$_name" ] || continue
			case "$_name" in \#*) continue ;; esac
			[ "$_uid" -ge "$USRMANAGE_UID_FLOOR" ] 2>/dev/null || continue
			if [ "$_json" = "1" ]; then
				[ "$_first" = "1" ] || printf ','
				_first=0
				um_emit_user_json "$_name"
			else
				_m=no
				um_is_managed "$_name" && _m=yes
				printf '%s uid=%s role=%s managed=%s\n' "$_name" "$_uid" "$(um_role_of "$_name")" "$_m"
			fi
		done < "$USRMANAGE_PASSWD"
	else
		[ -f "$USRMANAGE_REGISTRY" ] || {
			[ "$_json" = "1" ] && printf ']}\n'
			return 0
		}
		while IFS= read -r _name || [ -n "$_name" ]; do
			case "$_name" in ''|\#*) continue ;; esac
			um_user_exists "$_name" || continue
			if [ "$_json" = "1" ]; then
				[ "$_first" = "1" ] || printf ','
				_first=0
				um_emit_user_json "$_name"
			else
				printf '%s uid=%s role=%s managed=yes\n' "$_name" "$(um_user_uid "$_name")" "$(um_role_of "$_name")"
			fi
		done < "$USRMANAGE_REGISTRY"
	fi
	if [ "$_json" = "1" ]; then
		printf ']}\n'
	fi
}

um_cmd_show() {
	_json=0
	_name=
	for _a in "$@"; do
		case "$_a" in
			--json) _json=1 ;;
			*) _name=$_a ;;
		esac
	done
	[ -n "$_name" ] || um_die "usage: usrmanage show <user> [--json]"
	um_cli_require_readable "$USRMANAGE_PASSWD"
	um_cli_require_readable "$USRMANAGE_SHADOW"
	um_cli_require_readable "$USRMANAGE_REGISTRY"
	um_cli_require_readable "$USRMANAGE_GROUP"
	cat "$USRMANAGE_GROUP" >/dev/null 2>&1 || um_die "error: read_failed"
	um_validate_username "$_name" || um_die "error: invalid_username"
	um_user_exists "$_name" || um_die "error: not_found"
	if [ "$_json" = "1" ]; then
		printf '{"user":'
		um_emit_user_json "$_name"
		printf '}\n'
	else
		um_emit_user_json "$_name"
		printf '\n'
	fi
}

um_cmd_audit() {
	_json=0
	_last=50
	_prev=
	for _a in "$@"; do
		case "$_a" in
			--json) _json=1 ;;
			--last) _prev=last ;;
			*)
				if [ "$_prev" = "last" ]; then
					_last=$_a
					_prev=
				fi
				;;
		esac
	done
	# The runtime log can be missing after reboot. Initialize only audit state.
	if [ ! -e "$USRMANAGE_AUDIT" ] && [ ! -L "$USRMANAGE_AUDIT" ]; then
		(
			umask 027
			mkdir -p "$USRMANAGE_AUDIT_DIR" && touch "$USRMANAGE_AUDIT" &&
				chmod 0750 "$USRMANAGE_AUDIT_DIR"
		) 2>/dev/null || um_die "error: read_failed"
	fi
	um_cli_require_readable "$USRMANAGE_AUDIT"
	case "$_last" in
		''|*[!0-9]*) _last=50 ;;
	esac
	if [ "$_json" = "1" ]; then
		# Read the complete selection before emitting JSON, so tail failure
		# cannot turn into a successful empty or partial events array.
		_audit_lines=$(tail -n "$_last" "$USRMANAGE_AUDIT") || um_die "error: read_failed"
		printf '{"events":['
		_first=1
		printf '%s\n' "$_audit_lines" | while IFS= read -r _line || [ -n "$_line" ]; do
			[ -n "$_line" ] || continue
			# Parse compact line into JSON object (best-effort)
			_ts=$(printf '%s' "$_line" | awk '{print $1}')
			_action=$(printf '%s' "$_line" | awk '{print $2}')
			_user=$(printf '%s' "$_line" | sed -n 's/.* user=\([^ ]*\).*/\1/p')
			_role=$(printf '%s' "$_line" | sed -n 's/.* role=\([^ ]*\).*/\1/p')
			_actor=$(printf '%s' "$_line" | sed -n 's/.* actor=\([^ ]*\).*/\1/p')
			_src=$(printf '%s' "$_line" | sed -n 's/.* src=\([^ ]*\).*/\1/p')
			_result=$(printf '%s' "$_line" | sed -n 's/.* result=\([^ ]*\).*/\1/p')
			_reason=$(printf '%s' "$_line" | sed -n 's/.* reason=\([^ ]*\).*/\1/p')
			_jo=$(printf '{"ts":"%s","action":"%s","user":"%s","role":"%s","actor":"%s","src":"%s","result":"%s"' \
				"$(printf '%s' "$_ts" | um_json_escape)" \
				"$(printf '%s' "$_action" | um_json_escape)" \
				"$(printf '%s' "$_user" | um_json_escape)" \
				"$(printf '%s' "$_role" | um_json_escape)" \
				"$(printf '%s' "$_actor" | um_json_escape)" \
				"$(printf '%s' "$_src" | um_json_escape)" \
				"$(printf '%s' "$_result" | um_json_escape)")
			if [ -n "$_reason" ]; then
				_jo="${_jo},\"reason\":\"$(printf '%s' "$_reason" | um_json_escape)\"}"
			else
				_jo="${_jo}}"
			fi
			if [ "$_first" = "1" ]; then
				printf '%s' "$_jo"
				_first=0
			else
				printf ',%s' "$_jo"
			fi
		done
		printf ']}\n'
	else
		tail -n "$_last" "$USRMANAGE_AUDIT" || um_die "error: read_failed"
	fi
}


# Mutator shared prologue / failure helpers (refactor #47).
um_mut_require_valid_username() {
	# um_mut_require_valid_username <user> <role>
	um_validate_username "$1" || {
		um_audit denied "$1" denied invalid_username "$2"
		um_die "error: invalid_username"
	}
}

um_mut_require_managed() {
	# um_mut_require_managed <user> <role>
	um_is_managed "$1" || {
		um_audit denied "$1" denied unmanaged "$2"
		um_die "error: unmanaged"
	}
}

um_mut_require_exists() {
	# um_mut_require_exists <user> <role> <reason>
	um_user_exists "$1" || {
		um_audit denied "$1" denied "$3" "$2"
		um_die "error: $3"
	}
}

um_mut_fail() {
	# um_mut_fail <user> <role> <home> <purge_home> <audit_reason> <die_message>
	# Never rm -rf a pre-existing home.
	if [ "$4" = "1" ]; then
		um_home_remove "$3" 2>/dev/null || true
	fi
	um_tx_rollback || um_die "error: tx_restore_failed path=$UM_TX_SNAPDIR"
	um_incomplete_clear
	um_audit fail "$1" fail "$5" "$2"
	um_die "$6"
}

um_password_capture_denied() {
	# um_password_capture_denied <name> <role> — audit+die for capture/policy
	# failures before mutation (shared by um_mut_add / um_mut_passwd).
	_cap_name=$1
	_cap_role=$2
	_cap="${UM_POL_FAIL_REASON:-failed}"
	case "$_cap" in
		no_tty|echo_disable|mismatch|read_error)
			um_audit denied "$_cap_name" denied "password_${_cap}" "$_cap_role"
			um_die "error: password_${_cap}"
			;;
		*)
			um_audit denied "$_cap_name" denied "password_${_cap}" "$_cap_role"
			um_die "error: password_policy:${_cap}"
			;;
	esac
}

um_set_password() {
	# um_set_password <user> <password_fd_or_empty>
	if [ -n "$2" ]; then
		um_set_password_from_fd "$1" "$2"
	else
		um_set_password_prompt "$1"
	fi
}

um_mut_add() {
	_name=$1
	_role=$2
	_pfd=$3
	_luci_login=${4:-0}
	um_mut_require_valid_username "$_name" "$_role"
	um_validate_role "$_role" || {
		um_audit denied "$_name" denied invalid_role
		um_die "error: invalid_role"
	}
	um_user_exists "$_name" && {
		um_audit denied "$_name" denied exists "$_role"
		um_die "error: exists"
	}
	um_ensure_wheel_group || {
		um_audit denied "$_name" denied wheel_missing "$_role"
		um_die "error: wheel_missing"
	}
	if [ "$_luci_login" = "1" ] && command -v um_luci_login_state >/dev/null 2>&1; then
		um_rpcd_pending_ok || {
			um_audit denied "$_name" denied rpcd_pending_changes "$_role"
			um_die "error: rpcd_pending_changes"
		}
		_pre=$(um_luci_login_state "$_name") || {
			um_audit denied "$_name" denied luci_login_state "$_role"
			um_die "error: luci_login_state"
		}
		case "$_pre" in
			none) ;;
			foreign)
				um_audit denied "$_name" denied login_exists_foreign "$_role"
				um_die "error: login_exists_foreign"
				;;
			tampered)
				um_audit denied "$_name" denied login_tampered "$_role"
				um_die "error: login_tampered"
				;;
			owned)
				# Defensive: owned requires managed+exact ACLs, so this arm is
				# unreachable for a normal add (user is not managed yet). Keep
				# a distinct token if classify ever changes.
				um_audit denied "$_name" denied login_exists "$_role"
				um_die "error: login_exists"
				;;
		esac
	fi
	# Policy gate before account-file mutation (same ordering as um_mut_passwd):
	# capture once; commit only after um_create_user inside the tx snapshot.
	if [ -n "$_pfd" ]; then
		um_password_capture_fd "$_name" "$_pfd" || um_password_capture_denied "$_name" "$_role"
	else
		um_password_capture_prompt "$_name" || um_password_capture_denied "$_name" "$_role"
	fi
	_home="${USRMANAGE_HOME_ROOT}/${_name}"
	_purge_add_home=1
	if [ -e "$_home" ] || [ -L "$_home" ]; then
		_purge_add_home=0
	fi
	um_tx_begin
	um_incomplete_set "add:${_name}"
	um_create_user "$_name" "$_role" "$_purge_add_home" || um_mut_fail "$_name" "$_role" "$_home" "$_purge_add_home" create "error: create_failed"
	um_password_commit "$_name" || {
		_pw_rc=$?
		if [ "$_pw_rc" = "2" ]; then
			um_mut_fail "$_name" "$_role" "$_home" "$_purge_add_home" password_hash_unverified "error: password_hash_unverified"
		fi
		um_mut_fail "$_name" "$_role" "$_home" "$_purge_add_home" password "error: password_write_failed"
	}
	um_registry_add "$_name" || um_mut_fail "$_name" "$_role" "$_home" "$_purge_add_home" registry "error: registry_failed"
	if [ "$_luci_login" = "1" ] && command -v um_luci_login_enable_user >/dev/null 2>&1; then
		if ! um_luci_login_enable_user "$_name"; then
			um_luci_login_remove_owned_best_effort "$_name" 2>/dev/null || true
			um_mut_fail "$_name" "$_role" "$_home" "$_purge_add_home" luci_login \
				"error: ${UM_LUCI_ERR:-luci_login_failed}"
		fi
	fi
	um_tx_commit
	um_incomplete_clear
	um_audit grant "$_name" ok "" "$_role"
	_luci_st=none
	if command -v um_luci_login_state >/dev/null 2>&1; then
		_luci_st=$(um_luci_login_state "$_name") || _luci_st=error
	fi
	if [ "${JSON_OUT:-0}" = "1" ]; then
		printf '{"ok":true,"name":"%s","role":"%s","luci_login":"%s"}\n' \
			"$(printf '%s' "$_name" | um_json_escape)" "$_role" "$_luci_st"
	else
		printf 'ok: added %s role=%s luci_login=%s\n' "$_name" "$_role" "$_luci_st"
	fi
}

um_mut_set_role() {
	_name=$1
	_role=$2
	um_mut_require_valid_username "$_name" "$_role"
	um_validate_role "$_role" || {
		um_audit denied "$_name" denied invalid_role
		um_die "error: invalid_role"
	}
	um_mut_require_managed "$_name" "$_role"
	um_mut_require_exists "$_name" "$_role" not_found
	_cur=$(um_role_of "$_name")
	if [ "$_cur" = "admin" ] && [ "$_role" = "readonly" ]; then
		_n=$(um_count_managed_admins)
		if [ "$_n" -le 1 ]; then
			um_audit denied "$_name" denied last_admin "$_role"
			um_die "error: last_admin"
		fi
	fi
	um_incomplete_set "set-role:${_name}:${_role}"
	# Crash-atomic under the tx snapshot: a kill between the wheel change and
	# the rpcd ACL rewrite restores both on any failure (issue #96 M5).
	um_tx_begin
	_um_set_role_rollback() {
		if [ "$_cur" = "admin" ]; then
			um_wheel_add_user "$_name" 2>/dev/null || true
		else
			um_wheel_del_user "$_name" 2>/dev/null || true
		fi
		if command -v um_luci_login_sync_acls >/dev/null 2>&1; then
			_rb=$(um_luci_login_state "$_name") || _rb=unknown
			# After wheel rollback, re-sync owned ACLs to previous role if still owned/tampered-with-marker.
			if [ "$_rb" = "owned" ] || [ "$_rb" = "tampered" ]; then
				# m7: never swallow an ACL rollback-sync failure — record it.
				if ! um_luci_login_sync_acls "$_name" "$_cur" 2>/dev/null; then
					um_audit fail "$_name" fail luci_login_rollback "$_cur"
				fi
			fi
		fi
	}
	_um_set_role_sync_acls() {
		if command -v um_luci_login_sync_acls >/dev/null 2>&1; then
			_lst=$(um_luci_login_state "$_name") || {
				_um_set_role_rollback
				um_tx_rollback || um_die "error: tx_restore_failed path=$UM_TX_SNAPDIR"
				um_incomplete_clear
				um_audit fail "$_name" fail rpcd_config_unparsable "$_role"
				um_die "error: rpcd_config_unparsable"
			}
			_ours=$(um_luci_login_ours_index "$_name" 2>/dev/null || true)
			if [ -n "$_ours" ]; then
				um_luci_login_sync_acls "$_name" "$_role" || {
					_um_set_role_rollback
					um_tx_rollback || um_die "error: tx_restore_failed path=$UM_TX_SNAPDIR"
					um_incomplete_clear
					um_audit fail "$_name" fail luci_login_sync "$_role"
					um_die "error: luci_login_sync_failed"
				}
			elif [ "$_lst" = "foreign" ] || [ "$_lst" = "tampered" ]; then
				: # leave foreign/forged alone; UNIX role still changes
			fi
		fi
	}
	_um_set_role_revoke() {
		if command -v um_session_revoke_user >/dev/null 2>&1; then
			if ! um_session_revoke_user "$_name"; then
				_um_set_role_rollback
				um_tx_rollback || um_die "error: tx_restore_failed path=$UM_TX_SNAPDIR"
				um_incomplete_clear
				um_audit fail "$_name" fail session_revoke_unavailable "$_role"
				um_die "error: session_revoke_unavailable"
			fi
		fi
	}
	if [ "$_cur" = "readonly" ] && [ "$_role" = "admin" ]; then
		# Promote: wheel first, then web ACL grant (role-locked full), so a kill
		# never grants * before wheel membership.
		um_wheel_add_user "$_name" || {
			_um_set_role_rollback
			um_tx_rollback || um_die "error: tx_restore_failed path=$UM_TX_SNAPDIR"
			um_incomplete_clear
			um_audit fail "$_name" fail wheel_add "$_role"
			um_die "error: wheel_add_failed"
		}
		_um_set_role_sync_acls
		_um_set_role_revoke
	elif [ "$_cur" = "admin" ] && [ "$_role" = "readonly" ]; then
		# Demote: rewrite ACL first (drop * → diagnostic), then revoke,
		# drop wheel, revoke again. Fail closed if a live SID remains when ubus
		# is present. Commit the privilege drop before dying so leftover SIDs
		# cannot keep * via tx rollback.
		_um_set_role_sync_acls
		_um_set_role_revoke
		um_wheel_del_user "$_name" || {
			_um_set_role_rollback
			um_tx_rollback || um_die "error: tx_restore_failed path=$UM_TX_SNAPDIR"
			um_incomplete_clear
			um_audit fail "$_name" fail wheel_del "$_role"
			um_die "error: wheel_del_failed"
		}
		_um_set_role_revoke
		if command -v ubus >/dev/null 2>&1 && command -v um_session_user_has_live_sid >/dev/null 2>&1; then
			if um_session_user_has_live_sid "$_name"; then
				um_tx_commit
				um_incomplete_clear
				um_audit fail "$_name" fail session_sid_lingering "$_role"
				um_die "error: session_sid_lingering"
			fi
		fi
	else
		# Same-role transition (e.g. readonly -> readonly): no wheel change —
		# a same-role set must never grant or revoke sudo. Sync ACLs to repair
		# drift, then revoke live sessions so elevated ACLs cannot linger (L1).
		_um_set_role_sync_acls
		_um_set_role_revoke
	fi
	um_tx_commit
	um_incomplete_clear
	um_audit role "$_name" ok "from=${_cur}" "$_role"
	if [ "${JSON_OUT:-0}" = "1" ]; then
		printf '{"ok":true,"name":"%s","role":"%s"}\n' \
			"$(printf '%s' "$_name" | um_json_escape)" "$_role"
	else
		printf 'ok: %s role %s -> %s\n' "$_name" "$_cur" "$_role"
	fi
}

um_mut_passwd() {
	_name=$1
	_pfd=$2
	_role=$(um_role_of "$_name")
	um_mut_require_valid_username "$_name" "$_role"
	um_mut_require_managed "$_name" "$_role"
	um_mut_require_exists "$_name" "$_role" not_found
	# Policy gate before any state change (issue #92): a rejected password must
	# not destroy the target's live LuCI sessions or touch the shadow hash.
	# The fd/prompt is consumed exactly once (staged); never read twice.
	if [ -n "$_pfd" ]; then
		um_password_capture_fd "$_name" "$_pfd" || um_password_capture_denied "$_name" "$_role"
	else
		um_password_capture_prompt "$_name" || um_password_capture_denied "$_name" "$_role"
	fi
	um_incomplete_set "passwd:${_name}"
	# Revoke before write so a failed revoke cannot leave live sessions after
	# a password change; policy already validated above.
	if command -v um_session_revoke_required >/dev/null 2>&1; then
		um_session_revoke_required "$_name"
	fi
	# Transaction wrap (#152 fold): a failed or unverified hash write must
	# roll the shadow back to the pre-change state — the um_tx EXIT hook
	# restores the snapshotted files unless um_tx_commit runs, so a reported
	# failure never leaves a half-applied (e.g. weak-hash) password.
	um_tx_begin
	um_password_commit "$_name" || {
		_rc=$?
		um_tx_rollback || um_die "error: tx_restore_failed path=$UM_TX_SNAPDIR"
		um_incomplete_clear
		# rc=2 = unverifiable hash (weak hash survived the pinned fallback):
		# report the real reason — policy already passed before the write
		# (CodeRabbit r2 fold). Any other failure keeps the legacy label.
		if [ "$_rc" = "2" ]; then
			um_audit denied "$_name" denied password_hash_unverified "$_role"
			um_die "error: password_hash_unverified"
		fi
		um_audit fail "$_name" fail password_write_failed "$_role"
		um_die "error: password_write_failed"
	}
	um_tx_commit
	um_incomplete_clear
	um_audit passwd "$_name" ok "" "$(um_role_of "$_name")"
	if [ "${JSON_OUT:-0}" = "1" ]; then
		printf '{"ok":true,"name":"%s"}\n' "$(printf '%s' "$_name" | um_json_escape)"
	else
		printf 'ok: password updated for %s\n' "$_name"
	fi
}

um_mut_del() {
	_name=$1
	_purge=$2
	_role=$(um_role_of "$_name")
	um_mut_require_valid_username "$_name" "$_role"
	um_mut_require_managed "$_name" "$_role"
	um_mut_require_exists "$_name" "$_role" not_found
	if [ "$_role" = "admin" ]; then
		_n=$(um_count_managed_admins)
		if [ "$_n" -le 1 ]; then
			um_audit denied "$_name" denied last_admin "$_role"
			um_die "error: last_admin"
		fi
	fi
	um_incomplete_set "del:${_name}"
	# Fail closed before UNIX delete: revoke sessions and drop our rpcd login
	# first. Both run inside the tx so a failed delete (e.g. lock_failed) rolls
	# the web login back too — an interrupted del must leave the account alive
	# WITH its login (issue #94 M3).
	um_tx_begin
	if command -v um_session_revoke_user >/dev/null 2>&1; then
		if ! um_session_revoke_user "$_name"; then
			um_mut_fail "$_name" "$_role" "" 0 session_revoke_unavailable "error: session_revoke_unavailable"
		fi
	fi
	if command -v um_luci_login_remove_owned_best_effort >/dev/null 2>&1; then
		if ! um_luci_login_remove_owned_best_effort "$_name"; then
			um_mut_fail "$_name" "$_role" "" 0 luci_login_cleanup "error: luci_login_cleanup_failed"
		fi
	fi
	um_lock_account "$_name" || um_mut_fail "$_name" "$_role" "" 0 lock "error: lock_failed"
	um_kill_user_procs "$_name"
	um_wheel_del_user "$_name" || um_mut_fail "$_name" "$_role" "" 0 wheel_del "error: wheel_del_failed"
	um_delete_account "$_name" "$_purge" || um_mut_fail "$_name" "$_role" "" 0 delete "error: delete_failed"
	# Commit before registry_del: purge may have removed the home already, so
	# EXIT rollback must not recreate passwd/shadow/group without a home.
	um_tx_commit
	um_registry_del "$_name" || {
		# I5: keep incomplete so doctor can see the post-commit registry gap.
		um_audit fail "$_name" fail registry "$_role"
		um_die "error: registry_failed"
	}
	um_incomplete_clear
	um_audit remove "$_name" ok "" "$_role"
	if [ "${JSON_OUT:-0}" = "1" ]; then
		printf '{"ok":true,"name":"%s"}\n' "$(printf '%s' "$_name" | um_json_escape)"
	else
		printf 'ok: removed %s\n' "$_name"
	fi
}
