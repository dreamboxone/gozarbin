#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 dreamboxone
#
# Downloads the sing-box rule sets named in /etc/config/gozarbin. Every source is a
# plain URL the user can change, so a mirror can be used when the default host is
# unreachable. A rule set is only moved into place once it looks like one.

set -e
. /lib/functions.sh
. /usr/libexec/gozarbin/fetch.sh

geo_dir=${GOZARBIN_GEO_DIR:-/etc/gozarbin/geo}
mkdir -p "$geo_dir"

# The defaults live here as well as in /etc/config/gozarbin, so a config that was
# hand-edited or trimmed still has somewhere to fetch from.
rules=https://raw.githubusercontent.com/FDeghy/Iran-v2ray-rules/release/srs

config_load gozarbin
config_get geoip_url main geoip_url "$rules/ir.srs"
config_get geosite_url main geosite_url "$rules/geosite-ir.srs"
config_get ads_url main geosite_ads_url "$rules/geosite-category-ads-all.srs"
config_get_bool block_ads main block_ads 0

download_set() {
	local url="$1" name="$2" tmp ext
	[ -n "$url" ] || { echo "no source configured for $name" >&2; return 1; }
	case "$url" in
		*.json) ext=json ;;
		*) ext=srs ;;
	esac
	tmp="/tmp/gozarbin-$name.$$"
	# raw.githubusercontent.com is one of the hosts most often unreachable from
	# here, so this goes through the tunnel when direct does not work.
	fetch "$url" "$tmp" 120 || { rm -f "$tmp"; echo "download failed: $url" >&2; return 1; }
	[ -s "$tmp" ] || { rm -f "$tmp"; echo "empty download: $url" >&2; return 1; }
	if [ "$ext" = srs ]; then
		# Every compiled sing-box rule set starts with the same three bytes.
		[ "$(dd if="$tmp" bs=1 count=3 2>/dev/null)" = SRS ] || {
			rm -f "$tmp"; echo "not a sing-box rule set: $url" >&2; return 1; }
	else
		grep -q '"rules"' "$tmp" || { rm -f "$tmp"; echo "not a rule set source: $url" >&2; return 1; }
	fi
	cp "$tmp" "$geo_dir/.$name.$$.$ext"
	mv "$geo_dir/.$name.$$.$ext" "$geo_dir/$name.$ext"
	rm -f "$tmp"
	case "$ext" in srs) rm -f "$geo_dir/$name.json" ;; json) rm -f "$geo_dir/$name.srs" ;; esac
	date +%s > "$geo_dir/.$name.updated.$$"
	mv "$geo_dir/.$name.updated.$$" "$geo_dir/.$name.updated"
	rm -f "$geo_dir/.$name.refresh"
	changed=1
	echo "updated $name.$ext ($(wc -c < "$geo_dir/$name.$ext") bytes)"
}

status=0
changed=0
case "${1:-all}" in
	geoip) download_set "$geoip_url" geoip-ir || status=1 ;;
	geosite) download_set "$geosite_url" geosite-ir || status=1 ;;
	ads) download_set "$ads_url" geosite-ads || status=1 ;;
	all)
		download_set "$geoip_url" geoip-ir || status=1
		download_set "$geosite_url" geosite-ir || status=1
		[ "$block_ads" != 1 ] || { download_set "$ads_url" geosite-ads || status=1; } ;;
	*) exit 2 ;;
esac

if [ "$status" = 0 ]; then date +%s > "$geo_dir/.updated"; fi
[ "$changed" != 1 ] || { [ "$(uci -q get gozarbin.main.enabled)" != 1 ] || /etc/init.d/gozarbin reload >/dev/null 2>&1 || true; }
if [ "$status" = 0 ]; then logger -t gozarbin 'geo rule sets updated'
else logger -t gozarbin 'geo rule set download failed'; fi
exit "$status"
