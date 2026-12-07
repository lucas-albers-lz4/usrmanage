#!/usr/bin/env bash
# Shared helpers for staging signed opkg/apk feeds.
# Source from publish-packages.sh — do not execute directly.
set -euo pipefail

# shellcheck source=sdk-matrix.sh
source "$(dirname "${BASH_SOURCE[0]}")/sdk-matrix.sh"

feed_publish_root() {
	if [[ -n "${FEED_PUBLISH_ROOT:-}" ]]; then
		printf '%s' "$FEED_PUBLISH_ROOT"
		return 0
	fi
	local here
	here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
	printf '%s' "$here"
}

feed_publish_abspath() {
	local path="$1"
	if [[ "$path" != /* ]]; then
		path="$(feed_publish_root)/${path#./}"
	fi
	(
		cd "$(dirname "$path")"
		printf '%s/%s' "$(pwd)" "$(basename "$path")"
	)
}

# Map user version key → feed directory name on GitHub Pages.
feed_publish_feed_dir() {
	case "$(sdk_matrix_version_label "$1")" in
		21.02.7) printf '%s' '21.02' ;;
		22.03.7) printf '%s' '22.03' ;;
		24.10.8) printf '%s' '24.10' ;;
		25.12.5) printf '%s' '25.12' ;;
		*) sdk_matrix_version_label "$1" ;;
	esac
}

feed_publish_find_artifacts() {
	# Print both current, metadata-verified packages for a version label.
	local version_label="$1"
	local root dir
	root="$(feed_publish_root)"
	dir="${root}/out/x86_64/${version_label}/usrmanage"
	sdk_matrix_validate_package_dir "$dir" "$version_label" || return 1
	shopt -s nullglob
	local candidates=(
		"${dir}"/usrmanage_*_all.ipk
		"${dir}"/luci-app-usrmanage_*_all.ipk
		"${dir}"/usrmanage-*.apk
		"${dir}"/luci-app-usrmanage-*.apk
		"${dir}"/usrmanage_*.apk
		"${dir}"/luci-app-usrmanage_*.apk
	)
	shopt -u nullglob
	[[ ${#candidates[@]} -eq 2 ]] || {
		echo "expected exactly two usrmanage artifacts for ${version_label} in ${dir}" >&2
		return 1
	}
	printf '%s\n' "${candidates[@]}" | sort -u
}

# Back-compat: first artifact (prefer luci-app for single-file callers)
feed_publish_find_artifact() {
	feed_publish_find_artifacts "$1" | head -1
}

# Map SDK output dir (e.g. 21.02.7) → feed/release key (e.g. 21.02).
feed_publish_release_key() {
	case "$1" in
		21.02.7) printf '%s' '21.02' ;;
		22.03.7) printf '%s' '22.03' ;;
		24.10.8) printf '%s' '24.10' ;;
		25.12.5) printf '%s' '25.12' ;;
		*) printf '%s' "$1" ;;
	esac
}

# GitHub Releases require unique asset basenames; each OpenWrt line builds the same _all.ipk name.
feed_publish_release_asset_basename() {
	local path="$1"
	local ver_label base key
	ver_label="$(basename "$(dirname "$(dirname "$path")")")"
	base="$(basename "$path")"
	key="$(feed_publish_release_key "$ver_label")"
	case "$base" in
		*.ipk) printf '%s' "${base/_all.ipk/_${key}_all.ipk}" ;;
		*.apk) printf '%s' "${base%.apk}_${key}.apk" ;;
		*) printf '%s' "$base" ;;
	esac
}

# Copy built artifacts into a flat dir with unique release asset names.
feed_publish_stage_release_assets() {
	local dest="$1"
	local root ver ver_label path name artifacts count=0
	root="$(feed_publish_root)"
	# Validate every release cell before creating any staged asset.
	for ver in 24.10 25.12; do
		ver_label="$(sdk_matrix_version_label "$ver")"
		sdk_matrix_validate_package_dir "${root}/out/x86_64/${ver_label}/usrmanage" "$ver" || return 1
	done
	mkdir -p "$dest" || return 1
	find "$dest" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || return 1
	for ver in 24.10 25.12; do
		ver_label="$(sdk_matrix_version_label "$ver")"
		artifacts="$(feed_publish_find_artifacts "$ver_label")" || return 1
		while IFS= read -r path; do
			[[ -n "$path" ]] || continue
			name="$(feed_publish_release_asset_basename "$path")"
			if [[ -e "${dest}/${name}" ]]; then
				echo "duplicate release asset name: ${name} (${path})" >&2
				return 1
			fi
			cp -a "$path" "${dest}/${name}" || return 1
			count=$((count + 1))
		done <<< "$artifacts"
	done
	[[ "$count" -eq 4 ]] || {
		echo "release staging expected 4 package assets, got ${count}" >&2
		return 1
	}
}

# Run before publishing Pages. A missing release is allowed only on HTTP 404;
# immutable releases must already contain exactly the bytes we intend to publish.
feed_publish_preflight_release() (
	local tag="$1" staging="$2" tmp status rc encoded id immutable draft info
	tmp="$(mktemp -d)" || return 1
	trap 'rm -rf "$tmp"' EXIT
	encoded="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$tag")" || return 1
	rc=0
	gh api --include "repos/{owner}/{repo}/releases/tags/${encoded}" >"$tmp/response" 2>"$tmp/error" || rc=$?
	status="$(sed -n '1s/^HTTP\/[0-9.]* \([0-9][0-9][0-9]\).*/\1/p' "$tmp/response" | tr -d '\r')"
	if [[ "$status" == 404 ]]; then
		printf 'absent\n'
		return 0
	fi
	if [[ "$rc" != 0 || "$status" != 200 ]]; then
		echo "release preflight: GitHub API failed (HTTP ${status:-unknown})" >&2
		cat "$tmp/error" >&2
		return 1
	fi
	info="$(python3 - "$tmp/response" <<'PYCODE'
import json, sys
from pathlib import Path

raw = Path(sys.argv[1]).read_bytes().replace(b'\r\n', b'\n')
parts = raw.split(b'\n\n', 1)
if len(parts) != 2:
    raise SystemExit('release preflight: malformed HTTP response')
obj = json.loads(parts[1])
if not isinstance(obj, dict) or type(obj.get('id')) is not int or type(obj.get('immutable')) is not bool or type(obj.get('draft')) is not bool:
    raise SystemExit('release preflight: missing release metadata')
print(obj['id'], str(obj['immutable']).lower(), str(obj['draft']).lower())
PYCODE
	)" || return 1
	read -r id immutable draft <<< "$info"
	if [[ "$draft" == true ]]; then
		printf 'draft\n'
		return 0
	fi
	if [[ "$immutable" != true ]]; then
		printf 'mutable\n'
		return 0
	fi
	if ! gh api --paginate --slurp "repos/{owner}/{repo}/releases/${id}/assets?per_page=100" >"$tmp/assets"; then
		echo "release preflight: unable to list release assets" >&2
		return 1
	fi
	if ! python3 - "$staging" "$tmp/assets" <<'PYCODE'
import hashlib, json, re, sys
from pathlib import Path
staging = Path(sys.argv[1])
pages = json.load(open(sys.argv[2]))
if not isinstance(pages, list) or any(not isinstance(p, list) for p in pages):
    raise SystemExit('release preflight: malformed asset list')
assets = [item for page in pages for item in page]
expected = {p.name: 'sha256:' + hashlib.sha256(p.read_bytes()).hexdigest()
            for p in staging.iterdir() if p.is_file()}
if len(expected) != 4 or len(assets) != len(expected):
    raise SystemExit('release preflight: immutable asset set differs')
seen = set()
for asset in assets:
    if not isinstance(asset, dict):
        raise SystemExit('release preflight: malformed asset')
    name, digest = asset.get('name'), asset.get('digest')
    if (not isinstance(name, str) or name in seen or name not in expected
            or asset.get('state') != 'uploaded'
            or not isinstance(digest, str) or not re.fullmatch(r'sha256:[0-9a-f]{64}', digest)
            or digest != expected[name]):
        raise SystemExit('release preflight: immutable asset name, state, or digest differs')
    seen.add(name)
print('release preflight: immutable assets match staged SHA-256 digests', file=sys.stderr)
PYCODE
	then return 1; fi
	printf 'immutable\n'
)

# Signing uses tools and libraries from the pinned image, never the writable
# SDK volume or host PATH. A mutable image tag is not a safe fallback.
feed_publish_signing_image() {
	local version_key="$1"
	sdk_matrix_use_pinned_image x86-64 "$version_key" || return 1
	printf '%s' "$SDK_MATRIX_IMAGE"
}

feed_publish_stage_opkg_sdk() {
	local version_key="$1" pkg_dir="$2" key_abs image
	pkg_dir="$(feed_publish_abspath "$pkg_dir")"
	key_abs="$(feed_publish_abspath "$OPKG_FEED_SECRET_KEY")"
	image="$(feed_publish_signing_image "$version_key")" || return 1
	docker run --rm --network none --user root --platform linux/amd64 --pull never \
		-v "${pkg_dir}:/feed/pkgdir" \
		-v "${key_abs}:/feed/opkg-secret.key:ro" \
		--entrypoint /bin/sh "$image" -ec '
			USIGN=/builder/staging_dir/host/bin/usign
			INDEX=/builder/scripts/ipkg-make-index.sh
			MKHASH=/builder/staging_dir/host/bin/mkhash
			export MKHASH
			test -x "$USIGN"
			test -x "$INDEX"
			test -x "$MKHASH"
			cd /feed/pkgdir
			RAW="$(mktemp)"
			trap "rm -f \"$RAW\"" EXIT
			"$INDEX" . >"$RAW"
			grep -vE "^(Maintainer|LicenseFiles|Source|SourceName|Require|SourceDateEpoch)" "$RAW" > Packages || true
			test -s Packages
			gzip -9cn Packages > Packages.gz
			"$USIGN" -S -m Packages -s /feed/opkg-secret.key -x Packages.sig
		'
}

feed_publish_stage_opkg() {
	local version_key="$1" staging="$2"
	local ver_label feed_dir artifact pkg_dir count=0 artifacts
	sdk_matrix_validate_version "$version_key" || return 1
	ver_label="$(sdk_matrix_version_label "$version_key")"
	feed_publish_find_artifacts "$ver_label" >/dev/null || return 1
	artifacts="$(feed_publish_find_artifacts "$ver_label")" || return 1
	feed_dir="${staging}/$(feed_publish_feed_dir "$version_key")"
	mkdir -p "$feed_dir" || return 1
	while IFS= read -r artifact; do
		[[ -n "$artifact" ]] || continue
		cp -a "$artifact" "$feed_dir/" || return 1
		count=$((count + 1))
	done <<< "$artifacts"
	[[ "$count" -eq 2 ]] || {
		echo "expected both built packages for ${ver_label}, got ${count}" >&2
		return 1
	}
	[[ -n "${OPKG_FEED_SECRET_KEY:-}" ]] || {
		echo "OPKG_FEED_SECRET_KEY must point to usign secret key file" >&2
		return 1
	}
	pkg_dir="$feed_dir"
	echo "  index+sign via pinned SDK image" >&2
	feed_publish_stage_opkg_sdk "$version_key" "$pkg_dir"
}

feed_publish_stage_apk() {
	local version_key="$1" staging="$2"
	local ver_label feed_dir artifact pkg_dir count=0 artifacts
	sdk_matrix_validate_version "$version_key" || return 1
	ver_label="$(sdk_matrix_version_label "$version_key")"
	feed_publish_find_artifacts "$ver_label" >/dev/null || return 1
	artifacts="$(feed_publish_find_artifacts "$ver_label")" || return 1
	feed_dir="${staging}/$(feed_publish_feed_dir "$version_key")/all"
	mkdir -p "$feed_dir" || return 1
	while IFS= read -r artifact; do
		[[ -n "$artifact" ]] || continue
		cp -a "$artifact" "$feed_dir/" || return 1
		count=$((count + 1))
	done <<< "$artifacts"
	[[ "$count" -eq 2 ]] || {
		echo "expected both built packages for ${ver_label}, got ${count}" >&2
		return 1
	}
	[[ -n "${APK_FEED_SECRET_KEY:-}" ]] || {
		echo "APK_FEED_SECRET_KEY must point to RSA private key for apk mkndx --sign" >&2
		return 1
	}
	pkg_dir="$(feed_publish_abspath "$feed_dir")"
	local key_abs image
	key_abs="$(feed_publish_abspath "$APK_FEED_SECRET_KEY")"
	image="$(feed_publish_signing_image "$version_key")" || return 1
	docker run --rm --network none --user root --platform linux/amd64 --pull never \
		-v "${pkg_dir}:/feed/pkgdir" \
		-v "${key_abs}:/feed/apk-secret.rsa:ro" \
		--entrypoint /bin/sh "$image" -ec '
			APK=/builder/staging_dir/host/bin/apk
			test -x "$APK"
			cd /feed/pkgdir
			"$APK" mkndx --allow-untrusted --sign /feed/apk-secret.rsa --output packages.adb *.apk
		'

}

feed_publish_copy_keys() {
	local staging="$1"
	[[ -n "${OPKG_FEED_PUBLIC_KEY:-}" && -f "$OPKG_FEED_PUBLIC_KEY" ]] && cp -a "$OPKG_FEED_PUBLIC_KEY" "${staging}/public.key"
	[[ -n "${APK_FEED_PUBLIC_KEY:-}" && -f "$APK_FEED_PUBLIC_KEY" ]] && cp -a "$APK_FEED_PUBLIC_KEY" "${staging}/usrmanage-feed.rsa.pub"
}

feed_publish_write_manifest() {
	local staging="$1" git_tag="${2:-unknown}"
	local manifest ver artifact ver_label sum artifacts root count=0
	local target image digest
	root="$(feed_publish_root)"
	for ver in 24.10 25.12; do
		ver_label="$(sdk_matrix_version_label "$ver")"
		sdk_matrix_validate_package_dir "${root}/out/x86_64/${ver_label}/usrmanage" "$ver" || return 1
	done
	manifest="${staging}/manifest.json"
	: > "$manifest"
	printf '{\n  "git_tag": "%s",\n  "sdk_images": [\n' "${git_tag//\"/\\\"}" >> "$manifest"
	local first=1
	for target in "${SDK_MATRIX_TARGETS[@]}"; do
		for ver in "${SDK_MATRIX_VERSIONS[@]}"; do
			digest="$(sdk_matrix_image_digest "$target" "$ver")" || {
				echo "feed-publish: no SDK image digest for ${target}/${ver}" >&2
				return 1
			}
			image="ghcr.io/openwrt/sdk:$(sdk_matrix_image_tag "$target" "$ver")"
			[[ $first -eq 1 ]] || printf ',\n' >> "$manifest"
			first=0
			printf '    {"openwrt": "%s", "target": "%s", "image": "%s", "digest": "%s"}' \
				"$(sdk_matrix_version_label "$ver")" "$target" "$image" "$digest" >> "$manifest"
		done
	done
	printf '\n  ],\n  "packages": [\n' >> "$manifest"
	first=1
	for ver in 24.10 25.12; do
		ver_label="$(sdk_matrix_version_label "$ver")"
		artifacts="$(feed_publish_find_artifacts "$ver_label")" || return 1
		while IFS= read -r artifact; do
			[[ -n "$artifact" ]] || continue
			sum="$(sha256sum "$artifact" | awk '{print $1}')" || return 1
			[[ -n "$sum" ]] || return 1
			[[ $first -eq 1 ]] || printf ',\n' >> "$manifest"
			first=0
			printf '    {"openwrt": "%s", "file": "%s", "sha256": "%s"}' "$ver" "$(basename "$artifact")" "$sum" >> "$manifest"
			count=$((count + 1))
		done <<< "$artifacts"
	done
	[[ "$count" -eq 4 ]] || { echo "manifest expected 4 package entries, got ${count}" >&2; return 1; }
	printf '\n  ]\n}\n' >> "$manifest"
}
