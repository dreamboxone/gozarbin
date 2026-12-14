#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 dreamboxone
#
# The one long-lived background task this package owns. It keeps a running total
# of what has gone through the proxy, which the nftables counters cannot do on
# their own because they start again at zero with every firewall reload, and it
# lets the sing-box version check decide for itself when a day has passed.
#
# procd runs it, so it lives and dies with the service and nothing is written to
# anybody else's crontab.

run_dir=/var/run/gozarbin
lib=/usr/libexec/gozarbin
failures=0
last_check=
health=checking

listening() {
	netstat -ln 2>/dev/null | grep -q ":$1 "
}

config_value() {
	local value
	value=$(uci -q get "gozarbin.main.$1")
	printf '%s\n' "${value:-$2}"
}

redirect_up() { nft list chain inet gozarbin_proxy prerouting >/dev/null 2>&1; }
dns_up() { [ "$("$lib/dns.sh" state)" = on ]; }
tproxy_wanted() { [ "$(cat "$run_dir/wanted" 2>/dev/null)" = transparent ]; }

report_health() {
	[ "$(cat "$run_dir/tproxy-health" 2>/dev/null)" = "$1" ] && return 0
	logger -t gozarbin "TProxy tunnel health: $1"
	printf '%s\n' "$1" > "$run_dir/tproxy-health"
}

reconcile() {
	local tproxy socks dns policy probe checked now routing
	tproxy_wanted || return 0
	tproxy=$(config_value tproxy_port 1821)
	socks=$(config_value socks_port 1819)
	dns=$(config_value dns_port 1822)
	policy=$(config_value tunnel_outage direct)

	# Count each completed HTTP probe once, regardless of how often LuCI or
	# the monitor reads the cache. Missing listeners are also failures.
	if listening "$tproxy" && listening "$socks"; then
		probe=$("$lib/connectivity.sh" status)
		checked=$(printf '%s\n' "$probe" | jsonfilter -e '@.checked' 2>/dev/null)
		now=$(date +%s)
		if [ -z "$checked" ] || [ "$checked" -gt "$now" ] || [ $((now - checked)) -gt 60 ]; then
			# Allow time for the first probe. A previously healthy route must
			# still fail over if the monitor stops receiving fresh results.
			if [ "$health" = healthy ]; then failures=$((failures + 1)); fi
		elif [ "$checked" != "$last_check" ]; then
			last_check=$checked
			if [ "$(printf '%s\n' "$probe" | jsonfilter -e '@.reachable' 2>/dev/null)" = true ]; then
				failures=0
				health=healthy
			else
				failures=$((failures + 1))
			fi
		fi
	else
		failures=$((failures + 1))
	fi
	if [ "$failures" -ge 3 ]; then
		failures=3
		health=down
	fi
	tproxy_wanted || return 0

	routing=$health
	if [ "$health" = healthy ]; then
		{ redirect_up || "$lib/firewall.sh" start; } && "$lib/firewall.sh" unblock || routing=error
	elif [ "$policy" = block ]; then
		routing=blocked
		"$lib/firewall.sh" block || routing=error
	elif [ "$health" = down ]; then
		routing=direct
		if redirect_up; then "$lib/firewall.sh" accounting || routing=error; fi
	fi

	if ! tproxy_wanted; then
		"$lib/firewall.sh" stop
		return 0
	fi
	if [ -e "$run_dir/dns-wanted" ] && { [ "$policy" = block ] || [ "$routing" = healthy ]; } && listening "$dns"; then
		dns_up || "$lib/dns.sh" on
	elif { [ "$policy" != block ] || [ ! -e "$run_dir/dns-wanted" ]; } && dns_up; then
		"$lib/dns.sh" off
	fi
	if tproxy_wanted; then report_health "$routing"; fi
}

# "Iran direct" and the ad list are both rule sets that have to be downloaded,
# and until they are, neither does anything — silently. A fresh install has
# none. So once the tunnel is up (GitHub is often only reachable through it),
# the missing ones are fetched, at most once an hour so an unreachable mirror
# does not turn into a download loop. geo-update.sh reloads the service itself.
rule_sets_missing() {
	local geo=/etc/gozarbin/geo
	have() {
		[ ! -e "$geo/.$1.refresh" ] && { [ -s "$geo/$1.srs" ] || [ -s "$geo/$1.json" ]; }
	}
	if [ "$(uci -q get gozarbin.main.geo_enabled)" != 0 ]; then
		have geoip-ir && have geosite-ir || return 0
	fi
	if [ "$(uci -q get gozarbin.main.block_ads)" = 1 ]; then
		have geosite-ads || return 0
	fi
	return 1
}

fetch_rule_sets() {
	local stamp="$run_dir/geo-attempt" last now
	rule_sets_missing || return 0
	listening "$(config_value socks_port 1819)" || return 0
	now=$(date +%s)
	last=$(cat "$stamp" 2>/dev/null)
	[ -n "$last" ] && [ $((now - last)) -lt 3600 ] && return 0
	echo "$now" > "$stamp"
	logger -t gozarbin "rule sets need an update; downloading them"
	# Detached: the reload at the end of it restarts this very loop.
	setsid /usr/libexec/gozarbin/geo-update.sh >/dev/null 2>&1 &
}

# Ten seconds, not thirty: this loop is now what switches transparent mode on,
# and the wait between a working tunnel and a working LAN is this number.
ticks=0
while :; do
	reconcile
	fetch_rule_sets
	if [ $((ticks % 6)) -eq 0 ]; then
		/usr/libexec/gozarbin/history.sh sample >/dev/null 2>&1
	fi
	# The version check decides for itself when a day has passed; asking it every
	# twenty minutes costs nothing and keeps the traffic total current.
	if [ $((ticks % 120)) -eq 0 ]; then
		/usr/libexec/gozarbin/singbox.sh --sample >/dev/null 2>&1
		/usr/libexec/gozarbin/singbox.sh --check >/dev/null 2>&1
	fi
	ticks=$((ticks + 1))
	sleep 10
done
