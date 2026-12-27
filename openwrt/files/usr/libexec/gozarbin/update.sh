#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 dreamboxone
set -eu
LIB="${GOZARBIN_LIB:-/usr/libexec/gozarbin}"
RUN="${GOZARBIN_UPDATE_RUN:-/var/run/gozarbin-update}"
BASE=https://github.com/dreamboxone/gozarbin/releases/download
RELEASE_KEY=/usr/share/gozarbin/release-public.pem
SERVICE=/etc/init.d/gozarbin
mkdir -p "$RUN"
MAINTENANCE=/var/run/gozarbin-maintenance.lock
release_guard() {
	[ "$(cat "$MAINTENANCE/owner" 2>/dev/null || true)" = "$RUN" ] || return 0
	rm -f "$MAINTENANCE/owner"
	rmdir "$MAINTENANCE" 2>/dev/null || true
}
claim_guard() {
	mkdir "$MAINTENANCE" 2>/dev/null || return 1
	printf '%s' "$RUN" > "$MAINTENANCE/owner"
}
download_percent=0
install_percent=0
emit_state() {
	local current latest prerelease final
	current=$(cat /usr/share/gozarbin/version 2>/dev/null || true)
	latest=$(cat "$RUN/latest" 2>/dev/null || true)
	prerelease=$(cat "$RUN/prerelease" 2>/dev/null || true)
	[ "$prerelease" = true ] || prerelease=false
	current=$(printf '%s' "$current" | sed 's/-r/r/')
	final=''
	[ "$1" != 'done' ] || final="$current"
	printf '{"state":"%s","detail":"%s","current":"%s","latest":"%s","final":"%s","download_percent":%s,"install_percent":%s,"downloaded":%s,"total":%s,"method":"%s","prerelease":%s}\n' \
		"$1" "${2:-}" "$current" "$latest" "$final" "$download_percent" "$install_percent" "${downloaded:-0}" "${total:-0}" "${method:-}" "$prerelease"
}
state() {
	emit_state "$1" "${2:-}" > "$RUN/state.new"
	mv "$RUN/state.new" "$RUN/state.json"
}
case "${1:-}" in
	status)
		if [ -d "$RUN/lock" ] && [ -s "$RUN/pid" ]; then
			pid=$(cat "$RUN/pid")
			if ! kill -0 "$pid" 2>/dev/null; then
				state error interrupted
				release_guard
				rm -f "$RUN/pid" "$RUN/worker.sh"
				rmdir "$RUN/lock" 2>/dev/null || true
			fi
		fi
		if [ -s "$RUN/state.json" ] && [ "$(jsonfilter -i "$RUN/state.json" -e '@.state')" = downloading ]; then
			if [ -s "$RUN/progress" ]; then
				read -r downloaded total method < "$RUN/progress"
				case "$method" in delta) part=$(cat "$RUN/download-path").delta/part ;; *) part=$(cat "$RUN/download-path").part ;; esac
				part_bytes=$(wc -c < "$part" 2>/dev/null || echo 0)
				downloaded=$((downloaded + part_bytes))
				if [ "$total" -gt 0 ]; then download_percent=$((downloaded * 100 / total)); fi
				[ "$download_percent" -le 100 ] || download_percent=100
			fi
			emit_state downloading
		else
			cat "$RUN/state.json" 2>/dev/null || emit_state idle
		fi
		exit 0 ;;
	check|install)
		[ ! -d /var/run/gozarbin-aether/lock ] || { echo 'A core operation is already running' >&2; exit 1; }
		[ ! -d /var/run/gozarbin-singbox/lock ] || { echo 'A core operation is already running' >&2; exit 1; }
		mkdir "$RUN/lock" 2>/dev/null || { echo 'An update is already running' >&2; exit 1; }
		claim_guard || { rmdir "$RUN/lock"; echo 'Another update is running' >&2; exit 1; }
		rm -f "$RUN/latest" "$RUN/prerelease"
		state starting
		rm -f "$RUN/progress" "$RUN/download-path"
		# Package installation replaces the installed updater. Keep the active
		# worker, including its recovery code, on a separate file.
		if ! cp "$0" "$RUN/worker.sh"; then
			state error failed
			release_guard
			rmdir "$RUN/lock"
			exit 1
		fi
		# rpcd terminates the request's process group; the worker needs its own.
		setsid /bin/sh "$RUN/worker.sh" "worker-$1" > "$RUN/log" 2>&1 < /dev/null &
		exit 0 ;;
	worker-check|worker-install) ;;
	*) exit 2 ;;
esac
work=$(mktemp -d "$RUN/work.XXXXXX")
echo "$$" > "$RUN/pid"
success=0
rollback_pending=0
cleanup() {
	if [ "$rollback_pending" = 1 ]; then restore_previous; fi
	release_guard
	[ "$success" = 1 ] || state error failed
	rm -rf "$work"
	rm -f "$RUN/pid" "$RUN/worker.sh"
	rmdir "$RUN/lock"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
. "$LIB/fetch.sh"
. "$LIB/releases.sh"
. "$LIB/packages.sh"
manager=$(pkg_manager)
. /etc/openwrt_release
case "$manager" in
	opkg) arch=$(opkg print-architecture | sort -nk3 | tail -n1 | awk '{print $2}') ;;
	apk) arch=${DISTRIB_ARCH:-$(cat /etc/apk/arch 2>/dev/null || apk --print-arch)} ;;
	*) exit 1 ;;
esac
case "$arch" in ''|*[!A-Za-z0-9_-]*) exit 1 ;; esac
series=$(printf '%s' "$DISTRIB_RELEASE" | cut -d. -f1,2)
case "$series" in *[!0-9.]*|'') exit 1 ;; esac
state checking
tag=''
valid_tag() { printf '%s\n' "$1" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(r[1-9][0-9]*)?$'; }
signed_sums() {
	local release=$1 sums=$2
	if fetch "$BASE/$release/gozarbin-update.tar.gz" "$sums.tar.gz" 60; then
		tar -xOzf "$sums.tar.gz" packages > "$sums" || return 1
		tar -xOzf "$sums.tar.gz" signature > "$sums.sig" || return 1
	else
		fetch "$BASE/$release/SHA256SUMS.txt" "$sums" 60 &&
			fetch "$BASE/$release/SHA256SUMS.txt.sig" "$sums.sig" 60 || return 1
	fi
	{ printf '%s\n' "$release"; cat "$sums"; } |
		openssl dgst -sha256 -verify "$RELEASE_KEY" -signature "$sums.sig" >/dev/null
}
asset_name() {
	local name
	case "$series:$2" in
		25.12:apk|24.10:ipk)
			name="luci_app_gozarbin_${2}_${arch}.$2"
			if asset_digest "$1" "$name" >/dev/null; then
				printf '%s\n' "$name"
				return
			fi
			;;
	esac
	awk '{print $2}' "$1" | grep -E "^gozarbin-openwrt-${series%.*}[.]${series#*.}[.][0-9]+-${arch}[.]$2$" || true
}
asset_digest() {
	local digest
	digest=$(awk -v name="$2" '$2 == name {print $1}' "$1")
	printf '%s\n' "$digest" | grep -Eq '^[0-9a-f]{64}$' || return 1
	[ "${#digest}" = 64 ] || return 1
	printf '%s\n' "$digest"
}
matches_digest() { [ "$(sha256sum "$1" | awk '{print $1}')" = "$2" ]; }
fail_update() { state error "$1"; success=1; exit 1; }
rm -f "$RUN/prerelease"
if fetch 'https://api.github.com/repos/dreamboxone/gozarbin/releases?per_page=20' "$work/release.json" 45; then
	tag=$(select_release "$work/release.json" || true)
fi
if ! valid_tag "$tag"; then
	if fetch https://github.com/dreamboxone/gozarbin/releases "$work/release.html" 45; then
		tag=$(grep -o 'https://github.com/dreamboxone/gozarbin/releases/tag/v[0-9][0-9.r]*' "$work/release.html" | head -n1 | sed 's|.*/||')
	fi
fi
if ! valid_tag "$tag"; then
	rm -f "$RUN/latest"
	state error network; success=1; exit 1
fi
printf '%s' "${tag#v}" > "$RUN/latest"
target=${tag#v}
case "$target" in *r*) target=$(printf '%s' "$target" | sed 's/r/-r/') ;; *) target="$target-r1" ;; esac
current=$(cat /usr/share/gozarbin/version)
if [ "$current" = "$target" ]; then
	state current "$tag"; success=1; exit 0
fi
# Do not downgrade when a development build or a newer release is installed.
if [ "$manager" = opkg ]; then
	opkg compare-versions "$target" '>' "$current" || { state current "$tag"; success=1; exit 0; }
else
	[ "$(apk version -t "$target" "$current")" = '>' ] || { state current "$tag"; success=1; exit 0; }
fi
signed_sums "$tag" "$work/sums" || fail_update signature
case "$manager" in opkg) ext=ipk ;; apk) ext=apk ;; esac
name=$(asset_name "$work/sums" "$ext")
[ -n "$name" ] || name=$(asset_name "$work/sums" 'tar[.]gz')
[ "$(printf '%s\n' "$name" | wc -l)" -eq 1 ] && [ -n "$name" ] || exit 1
if [ "$1" = worker-check ]; then state available "$tag"; success=1; exit 0; fi
free=$(df -Pk "$RUN" | awk 'END {print $4}')
[ "$free" -gt 131072 ] || { state error space; success=1; exit 1; }
expected=$(asset_digest "$work/sums" "$name")
state downloading bundle
export GOZARBIN_PROGRESS="$RUN/progress"
printf '%s' "$work/$name" > "$RUN/download-path"
if ! "$LIB/delta.sh" fetch "$BASE/$tag/$name" "$work/$name" "$expected" "$work/sums" main; then
	total=$(jsonfilter -i "$work/release.json" -e "@.assets[@.name=\"$name\"].size" 2>/dev/null || true)
	case "$total" in ''|*[!0-9]*) total=0 ;; esac
	printf '0 %s full\n' "$total" > "$RUN/progress"
	fetch "$BASE/$tag/$name" "$work/$name" 600
fi
matches_digest "$work/$name" "$expected" || exit 1
download_percent=100
if [ -s "$RUN/progress" ]; then
	read -r downloaded total method < "$RUN/progress"
	downloaded=$total
fi
# New releases are one architecture package including LuCI. Older verified
# two-package archives remain installable during the transition.
case "$name" in
	*."$ext") set -- "$work/$name" ;;
	*.tar.gz)
		folder=${name%.tar.gz}
		folder_pattern=$(printf '%s' "$folder" | sed 's/[.]/[.]/g')
		tar -tzf "$work/$name" > "$work/entries"
		[ "$(wc -l < "$work/entries")" -eq 2 ] || exit 1
		for prefix in gozarbin luci-app-gozarbin; do
			count=$(grep -Ec "^$folder_pattern/${prefix}[-_][0-9][A-Za-z0-9_.+-]*[.]$ext$" "$work/entries" || true)
			[ "$count" = 1 ] || exit 1
		done
		tar -tvzf "$work/$name" > "$work/types"
		[ "$(grep -c '^-' "$work/types")" -eq 2 ] || exit 1
		mkdir "$work/packages"
		tar -xzf "$work/$name" -C "$work/packages"
		set -- "$work/packages/$folder/"*."$ext"
		;;
	*) exit 1 ;;
esac
stage_previous() {
	local release old_name digest cache
	release=v$(printf '%s' "$previous_version" | sed 's/-r/r/')
	valid_tag "$release" || return 1
	if ! signed_sums "$release" "$work/previous.sums"; then
		case "$release" in *r1) release=${release%r1} ;; *) return 1 ;; esac
		signed_sums "$release" "$work/previous.sums" || return 1
	fi
	old_name=$(asset_name "$work/previous.sums" "$ext")
	digest=$(asset_digest "$work/previous.sums" "$old_name") || return 1
	mkdir "$work/previous" || return 1
	previous_package="$work/previous/$old_name"
	cache=${GOZARBIN_DELTA_CACHE:-/etc/gozarbin/update-cache}/main.package
	if [ -s "$cache" ] && matches_digest "$cache" "$digest"; then
		cp "$cache" "$previous_package" || return 1
	else
		fetch "$BASE/$release/$old_name" "$previous_package" 600 || return 1
	fi
	matches_digest "$previous_package" "$digest"
}
instance_running() {
	local pid
	pid=$(ubus call service list '{"name":"gozarbin"}' 2>/dev/null |
		jsonfilter -e "@.gozarbin.instances.$1.pid" 2>/dev/null || true)
	case "$pid" in ''|*[!0-9]*|0) return 1 ;; esac
	kill -0 "$pid" 2>/dev/null
}
tunnel_reachable() {
	[ "$("$LIB/connectivity.sh" status | jsonfilter -e '@.reachable' 2>/dev/null)" = true ]
}
dns_ready() {
	local port
	[ "$("$LIB/dns.sh" state 2>/dev/null)" = on ] || return 1
	port=$(uci -q get gozarbin.main.dns_port || true)
	netstat -ln | grep -q ":${port:-1822} "
}
wait_for_service() {
	local remaining=$1 online=$2
	while [ "$remaining" -gt 0 ]; do
		if instance_running gozarbin && { [ "$had_transparent" = 0 ] || instance_running transparent; } &&
			{ [ "$had_dns" = 0 ] || dns_ready; } &&
			{ [ "$online" = 0 ] || tunnel_reachable; }; then return 0; fi
		remaining=$((remaining - 1))
		sleep 5
	done
	return 1
}
restore_previous() {
	local result=rollback_failed
	state installing rollback
	if { [ "$manager" = apk ] && apk add --allow-untrusted "$previous_package"; } ||
		{ [ "$manager" = opkg ] && opkg install --force-downgrade --force-reinstall "$previous_package"; }; then
		if [ "$(cat /usr/share/gozarbin/version 2>/dev/null)" = "$previous_version" ]; then
			result=rolled_back
			if [ "$was_enabled" = 1 ] && { ! "$SERVICE" restart || ! wait_for_service 12 0; }; then
				result=rollback_service
			fi
		fi
	fi
	state error "$result"
	success=1
}
previous_version=$current
was_enabled=0
had_transparent=0
had_tunnel=0
had_dns=0
if [ "$(uci -q get gozarbin.main.enabled)" = 1 ]; then
	was_enabled=1
	if instance_running transparent; then had_transparent=1; fi
	if dns_ready; then had_dns=1; fi
	if tunnel_reachable; then had_tunnel=1; fi
fi
state installing preparing_backup
stage_previous || fail_update backup
state installing
rollback_pending=1
# The package manager keeps conffiles and owns all installed paths.
case "$manager" in
	opkg) opkg install "$@" ;;
	apk)
		# Updating the explicit constraint lets APK replace a checksum-pinned
		# standalone interface with the provider in the unified package.
		if [ "$#" -eq 1 ] && pkg_installed luci-app-gozarbin; then
			set -- "$@" luci-app-gozarbin
		fi
		apk add --allow-untrusted "$@" ;;
esac
install_percent=80
state installing package
installed=$(cat /usr/share/gozarbin/version)
[ "$installed" = "$target" ] || exit 1
install_percent=90
state installing verifying
if [ "$was_enabled" = 1 ]; then
	"$SERVICE" restart && wait_for_service 36 "$had_tunnel" || exit 1
fi
rollback_pending=0
case "$name" in
	luci_app_gozarbin_*)
		# Keep the verified package for the next update's rollback.
		"$LIB/delta.sh" seed-package "$BASE/$tag/$name" "$work/$name" "$expected" "$work/sums" main || true
		;;
	*) "$LIB/delta.sh" seed "$BASE/$tag/$name" "$work/$name" "$expected" "$work/sums" main || true ;;
esac
install_percent=100
state 'done' "$tag"
success=1
