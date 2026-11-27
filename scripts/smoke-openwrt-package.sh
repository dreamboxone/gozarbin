#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 dreamboxone

set -euo pipefail
release=$1
format=$2
candidate=$3
expected=$4
case "$release:$format" in 24.10.8:ipk|25.12.5:apk) ;; *) exit 2 ;; esac

work=$(mktemp -d)
trap 'sudo rm -rf -- "$work"' EXIT
root=$work/root
mkdir "$root"
upstream="https://downloads.openwrt.org/releases/$release/targets/x86/64"
image="openwrt-$release-x86-64-rootfs.tar.gz"
previous="https://github.com/dreamboxone/gozarbin/releases/download/v5.8.21r2"
base_package="gozarbin-openwrt-$release-x86_64.$format"
download() { curl -fsSL --retry 2 --retry-all-errors --connect-timeout 20 --max-time 180 "$1" -o "$2"; }
download "$upstream/sha256sums" "$work/openwrt.sums"
download "$upstream/$image" "$work/$image"
download "$previous/SHA256SUMS.txt" "$work/gozarbin.sums"
download "$previous/$base_package" "$work/$base_package"
(
	cd "$work"
	awk -v name="$image" '$2 == "*" name || $2 == name' openwrt.sums | sha256sum -c -
	awk -v name="$base_package" '$2 == name' gozarbin.sums | sha256sum -c -
)
sudo tar -xzf "$work/$image" -C "$root"
sudo install -m 644 "$work/$base_package" "$root/tmp/gozarbin-old.$format"
sudo install -m 644 "$candidate" "$root/tmp/gozarbin-new.$format"
sudo rm -f "$root/etc/resolv.conf"
sudo install -m 644 /etc/resolv.conf "$root/etc/resolv.conf"
sudo setpriv --bounding-set=-net_admin,-sys_admin,-sys_module chroot "$root" /bin/sh -es -- "$format" "$expected" <<'OPENWRT'
format=$1
expected=$2
old=/tmp/gozarbin-old.$format
new=/tmp/gozarbin-new.$format
mkdir -p /var/lock /var/run
case "$format" in
	ipk) opkg update; opkg install "$old" ;;
	apk) apk update; apk add --allow-untrusted "$old" ;;
esac
[ "$(cat /usr/share/gozarbin/version)" = 5.8.21-r2 ]
uci set gozarbin.main.tproxy_port=19234
uci commit gozarbin
case "$format" in
	ipk) opkg install "$new" ;;
	apk) apk add --allow-untrusted "$new" ;;
esac
[ "$(cat /usr/share/gozarbin/version)" = "$expected" ]
[ "$(uci get gozarbin.main.tproxy_port)" = 19234 ]
test -s /usr/share/gozarbin/release-public.pem
test -s /www/luci-static/resources/view/gozarbin/update.js
openssl pkey -pubin -in /usr/share/gozarbin/release-public.pem -noout
case "$format" in
	ipk) opkg install --force-downgrade --force-reinstall "$old" ;;
	apk) apk add --allow-untrusted "$old" ;;
esac
[ "$(cat /usr/share/gozarbin/version)" = 5.8.21-r2 ]
[ "$(uci get gozarbin.main.tproxy_port)" = 19234 ]
OPENWRT
