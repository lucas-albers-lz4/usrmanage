#!/usr/bin/env bash
# Host-only contract test: no actual credentials, network, or Docker daemon.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=../scripts/lib/feed-publish.sh
source "$ROOT/scripts/lib/feed-publish.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/feed" "$tmp/stage"
touch "$tmp/key" "$tmp/usrmanage-fixture.apk" "$tmp/luci-app-usrmanage-fixture.apk"
export OPKG_FEED_SECRET_KEY="$tmp/key" APK_FEED_SECRET_KEY="$tmp/key"
TEST_PIN="ghcr.io/openwrt/sdk@sha256:$(printf '%064d' 0)"
sdk_matrix_use_pinned_image() { [[ "$TEST_PIN" =~ ^ghcr\.io/openwrt/sdk@sha256:[0-9a-f]{64}$ ]] || return 1; SDK_MATRIX_IMAGE="$TEST_PIN"; }
docker() { printf '%s\n' "$@" > "$tmp/docker-args"; }
assert_run() {
 local key="$1"
 grep -qx -- '--network' "$tmp/docker-args"
 grep -qx -- 'none' "$tmp/docker-args"
 grep -qx -- '--pull' "$tmp/docker-args"
 grep -qx -- 'never' "$tmp/docker-args"
 grep -qx -- "$TEST_PIN" "$tmp/docker-args"
 grep -q -- ":/feed/${key}:ro$" "$tmp/docker-args"
 [[ "$(grep -c '^/.*:/feed/' "$tmp/docker-args")" == 2 ]]
 ! grep -qE 'sdk-export|/feed/tools|/feed/lib' "$tmp/docker-args"
}
feed_publish_stage_opkg_sdk 24.10 "$tmp/feed"
assert_run opkg-secret.key
sdk_matrix_validate_version() { :; }
sdk_matrix_version_label() { echo 25.12.5; }
feed_publish_feed_dir() { echo 25.12; }
feed_publish_find_artifacts() { printf '%s\n' "$tmp/usrmanage-fixture.apk" "$tmp/luci-app-usrmanage-fixture.apk"; }
feed_publish_stage_apk 25.12 "$tmp/stage"
assert_run apk-secret.rsa
rm "$tmp/docker-args"
TEST_PIN='ghcr.io/openwrt/sdk:mutable-tag'
if feed_publish_stage_opkg_sdk 24.10 "$tmp/feed" 2>/dev/null; then echo 'mutable tag accepted' >&2; exit 1; fi
[[ ! -e "$tmp/docker-args" ]]
TEST_PIN=''
if feed_publish_stage_opkg_sdk 24.10 "$tmp/feed" 2>/dev/null; then echo 'missing TEST_PIN accepted' >&2; exit 1; fi
[[ ! -e "$tmp/docker-args" ]]
echo 'signing isolation tests passed'
