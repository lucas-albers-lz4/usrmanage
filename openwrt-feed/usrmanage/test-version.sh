#!/bin/sh
# packages CI version check override — generic --version scan is unreliable
# for shell packages. Receives PKG_NAME / PKG_VERSION from the CI harness.
# shellcheck shell=busybox

case "$PKG_NAME" in
usrmanage)
	usrmanage --version | grep -F "$PKG_VERSION"
	;;
*)
	echo "Untested package: $PKG_NAME" >&2
	exit 1
	;;
esac
