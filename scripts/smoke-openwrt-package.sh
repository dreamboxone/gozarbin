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
mirror_pid=
cleanup() {
	if [[ -n $mirror_pid ]]; then kill "$mirror_pid" 2>/dev/null || true; fi
	sudo rm -rf -- "$work"
}
trap cleanup EXIT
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
# The minimal rootfs provides the package managers and their signing keys.
# Fetch their HTTPS requests using the runner's TLS stack and trust store.
python3 - "$work/mirror.port" <<'PYTHON' &
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import shutil
import sys
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import urlopen

class Mirror(BaseHTTPRequestHandler):
    def do_GET(self):
        path = urlsplit(self.path)
        if path.scheme or path.netloc or not path.path.startswith('/releases/'):
            self.send_error(404)
            return
        try:
            upstream = urlopen('https://downloads.openwrt.org' + self.path, timeout=60)
        except HTTPError as exc:
            self.send_error(exc.code)
            return
        except (URLError, TimeoutError):
            self.send_error(502)
            return
        with upstream:
            self.send_response(200)
            if upstream.headers.get('Content-Length'):
                self.send_header('Content-Length', upstream.headers['Content-Length'])
            self.end_headers()
            shutil.copyfileobj(upstream, self.wfile)

with ThreadingHTTPServer(('127.0.0.1', 0), Mirror) as server:
    Path(sys.argv[1]).write_text(f'{server.server_port}\n')
    server.serve_forever()
PYTHON
mirror_pid=$!
for _ in {1..50}; do
	[[ -s "$work/mirror.port" ]] && break
	kill -0 "$mirror_pid"
	sleep 0.1
done
port=$(cat "$work/mirror.port")
case "$format" in
	ipk) feeds=("$root/etc/opkg/distfeeds.conf") ;;
	apk) feeds=("$root/etc/apk/repositories.d/"*.list) ;;
esac
sudo sed -i "s|https://downloads.openwrt.org/|http://127.0.0.1:$port/|g" "${feeds[@]}"
sudo setpriv --bounding-set=-net_admin,-sys_admin,-sys_module chroot "$root" /bin/sh -es -- "$format" "$expected" <<'OPENWRT'
format=$1
expected=$2
view_version=$(printf '%s' "$expected" | tr '.' '-')
old=/tmp/gozarbin-old.$format
new=/tmp/gozarbin-new.$format
assert_equal() {
	if [ "$1" != "$2" ]; then
		printf '%s: expected %s, got %s\n' "$3" "$2" "$1" >&2
		return 1
	fi
}
assert_file() {
	if [ ! -s "$1" ]; then printf 'Missing or empty file: %s\n' "$1" >&2; return 1; fi
}
mkdir -p /var/lock /var/run
case "$format" in
	ipk) opkg update; opkg install "$old" ;;
	apk) apk update; apk add --allow-untrusted "$old" ;;
esac
assert_equal "$(cat /usr/share/gozarbin/version)" 5.8.21-r2 'Baseline package version'
uci set gozarbin.main.tproxy_port=19234
uci commit gozarbin
case "$format" in
	ipk) opkg install "$new" ;;
	apk) apk add --allow-untrusted "$new" ;;
esac
assert_equal "$(cat /usr/share/gozarbin/version)" "$expected" 'Upgraded package version'
assert_equal "$(uci get gozarbin.main.tproxy_port)" 19234 'Configuration after upgrade'
assert_file /usr/share/gozarbin/release-public.pem
assert_file "/www/luci-static/resources/view/gozarbin/update-$view_version.js"
grep -F "\"gozarbin/update-$view_version\"" /usr/share/luci/menu.d/luci-app-gozarbin.json
openssl pkey -pubin -in /usr/share/gozarbin/release-public.pem -noout
case "$format" in
	ipk) opkg install --force-downgrade --force-reinstall "$old" ;;
	apk) apk add --allow-untrusted "$old" ;;
esac
assert_equal "$(cat /usr/share/gozarbin/version)" 5.8.21-r2 'Restored package version'
assert_equal "$(uci get gozarbin.main.tproxy_port)" 19234 'Configuration after rollback'
OPENWRT
