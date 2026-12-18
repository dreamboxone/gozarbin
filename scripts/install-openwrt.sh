#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 dreamboxone
set -eu
umask 077

die() { printf '%s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die 'Run this installer as root on the OpenWrt router.'
[ -r /etc/openwrt_release ] || die 'OpenWrt was not detected.'
. /etc/openwrt_release
[ "$DISTRIB_ID" = OpenWrt ] || die 'Only OpenWrt is supported.'
arch="$DISTRIB_ARCH"
case "$arch" in ''|*[!A-Za-z0-9_-]*) die 'Invalid package architecture.' ;; esac
series=$(printf '%s\n' "$DISTRIB_RELEASE" | cut -d. -f1,2)
case "$series" in
	25.12) manager=apk; ext=apk ;;
	24.10) manager=opkg; ext=ipk ;;
	*) die 'Supported OpenWrt series: 24.10 and 25.12.' ;;
esac
command -v "$manager" >/dev/null || die "Missing package manager: $manager"
if command -v gozarbinctl >/dev/null || [ -e /usr/share/gozarbin/version ]; then
	die 'Gozarbin is already installed. Use its LuCI update page.'
fi
printf 'OpenWrt %s (%s)\n' "$DISTRIB_RELEASE" "$arch"

# Install only missing bootstrap tools from the configured OpenWrt feeds.
set --
command -v curl >/dev/null || set -- "$@" curl
command -v openssl >/dev/null || set -- "$@" openssl-util
command -v jsonfilter >/dev/null || set -- "$@" jsonfilter
if [ "$#" -gt 0 ]; then
	"$manager" update
	case "$manager" in apk) apk add "$@" ;; opkg) opkg install "$@" ;; esac
fi

work=$(mktemp -d /tmp/gozarbin-install.XXXXXX)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
download() {
	curl -q -fL --proto '=https' --proto-redir '=https' --tlsv1.2 \
		--connect-timeout 30 --max-time 900 --retry 2 -o "$2" "$1"
}

repo=https://github.com/dreamboxone/gozarbin/releases/download
download https://api.github.com/repos/dreamboxone/gozarbin/releases/latest "$work/release.json"
tag=$(jsonfilter -i "$work/release.json" -e '@.tag_name')
printf '%s\n' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(r[1-9][0-9]*)?$' ||
	die 'Invalid release tag.'
[ "$(jsonfilter -i "$work/release.json" -e '@.prerelease')" = false ] || die 'Expected a stable release.'
[ "$(jsonfilter -i "$work/release.json" -e '@.draft')" = false ] || die 'Expected a published release.'

# The same release verification key is bundled in the OpenWrt package.
cat > "$work/release-public.pem" <<'PEM'
-----BEGIN PUBLIC KEY-----
MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEA13dQEwa+gq5JWsUbGP+Z
MXPOLwZj2xpMfcuEW99hBp6HKCg2fWukhm6eyzKt4TTplJTvG5dBm4e7IS2dZ8Fa
bdkG9SBz6FNZiG165qrvyv1rpq2x1WHOuV2sgv/bhwETmrgWzk8HaPwY1HlvUbJq
x4vM7Gb+1hmcPbeT5R8FE6cPbFeAKg9HIeRASGC2QiFnwMOf5tu42DRH5Z/dR5Ot
yXrS8IyuafQWhJUAwQIcJnVWffTDroVVQko5RPZy9ZedHsApRCZ66xubis3SiwuU
jHl9j3QvJ3XxYXJPy2tFtNVZnIllqkXgbdPjU8bd5duFENgFTioLhbDemSlYeGTy
QkkCgLBuuV80pR6KdENs6r7Vn7FiTlr9s8xz34RZUfAGhIybdUYXyDfxDnB0Jmkk
4wHtWgJML0qrwZ3uqlQEEDldK+nCbbq1Q+XWiQO40QtnlTCgBXA3lw6/1Uco7Eow
wHEfxuTG+7ptzYu92gzTTsEc22rVNNoVxWCViR0j1W95AgMBAAE=
-----END PUBLIC KEY-----
PEM
download "$repo/$tag/SHA256SUMS.txt" "$work/sums"
download "$repo/$tag/SHA256SUMS.txt.sig" "$work/sums.sig"
{ printf '%s\n' "$tag"; cat "$work/sums"; } > "$work/signed-sums"
openssl dgst -sha256 -verify "$work/release-public.pem" \
	-signature "$work/sums.sig" "$work/signed-sums" || die 'Release signature verification failed.'

# A package may be built with a different patch release of the same series.
name=$(awk -v prefix="gozarbin-openwrt-$series." -v suffix="-$arch.$ext" '
	index($2, prefix) == 1 && length($2) > length(prefix) + length(suffix) &&
	substr($2, length($2)-length(suffix)+1) == suffix &&
	substr($2, length(prefix)+1, length($2)-length(prefix)-length(suffix)) ~ /^[0-9]+$/ { print $2 }
' "$work/sums")
[ -n "$name" ] && [ "$(printf '%s\n' "$name" | wc -l)" -eq 1 ] ||
	die "No unique package for OpenWrt $series / $arch in $tag."
digest=$(awk -v name="$name" '$2 == name {print $1}' "$work/sums")
[ "${#digest}" = 64 ] && printf '%s\n' "$digest" | grep -Eq '^[0-9a-f]{64}$' || die 'Invalid package checksum.'
printf 'Installing %s (%s)\n' "$tag" "$name"
download "$repo/$tag/$name" "$work/$name"
actual=$(sha256sum "$work/$name" | awk '{print $1}')
[ "$actual" = "$digest" ] || die 'Package checksum verification failed.'

# The release signature and package digest were checked above.
case "$manager" in
	apk) apk add --allow-untrusted "$work/$name" ;;
	opkg) opkg install "$work/$name" ;;
esac
printf '%s\n' 'Gozarbin installed. Open LuCI: Services -> Gozarbin.'
