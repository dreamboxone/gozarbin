#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 dreamboxone
"""Check TProxy state transitions without changing host firewall or DNS."""
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
lib = root / 'openwrt/files/usr/libexec/gozarbin'
monitor = (lib / 'monitor.sh').read_text().split('# "Iran direct"')[0]
firewall = (lib / 'firewall.sh').read_bytes().decode('latin1')
rules = firewall[firewall.index('tproxy_rules()'):firewall.index('write_rules()')]

with tempfile.TemporaryDirectory(prefix='gozarbin-tproxy-health-') as directory:
    base = Path(directory)

    def executable(name, body):
        path = base / name
        path.write_text('#!/bin/sh\n' + body)
        path.chmod(0o755)

    executable('connectivity.sh', 'cat "$FIXTURE/probe"\n')
    executable('firewall.sh', '''
printf '%s\n' "$1" >> "$FIXTURE/actions"
case "$1" in
    start) [ ! -e "$FIXTURE/start-fails" ] && touch "$FIXTURE/redirect" ;;
    accounting) rm -f "$FIXTURE/redirect" ;;
    block) touch "$FIXTURE/guard" ;;
    unblock) rm -f "$FIXTURE/guard" ;;
esac
''')
    executable('dns.sh', '''
case "$1" in
    state) if [ -e "$FIXTURE/dns" ]; then echo on; else echo off; fi ;;
    on) touch "$FIXTURE/dns" ;;
    off) rm -f "$FIXTURE/dns" ;;
esac
''')
    executable('jsonfilter', '''
exec python3 -c 'import json, sys; value = json.load(sys.stdin).get(sys.argv[1][2:]); print(json.dumps(value)) if value is not None else None' "$2"
''')
    env = {**os.environ, 'FIXTURE': str(base), 'PATH': f'{base}:{os.environ["PATH"]}'}

    def run(script, scenario):
        subprocess.run(['sh', '-ec', script], env={**env, 'POLICY': scenario}, check=True, timeout=20)

    fixture = monitor + '''
run_dir=$FIXTURE
lib=$FIXTURE
logger() { :; }
date() { echo "${now:-10}"; }
listening() { [ ! -e "$run_dir/ports-down" ]; }
redirect_up() { [ -e "$run_dir/redirect" ]; }
config_value() { if [ "$1" = tunnel_outage ]; then echo "$POLICY"; else echo "$2"; fi; }
status_is() { [ "$(cat "$run_dir/tproxy-health")" = "$1" ]; }
probe() { printf '{"checked":%s,"reachable":%s}\n' "$1" "$2" > "$run_dir/probe"; reconcile; }
'''
    run(fixture + '''
echo transparent > "$run_dir/wanted"
touch "$run_dir/dns-wanted"
echo '{}' > "$run_dir/probe"
reconcile
status_is checking
[ ! -e "$run_dir/redirect" ]
probe 1 true
status_is healthy
[ -e "$run_dir/redirect" ] && [ -e "$run_dir/dns" ]
probe 2 false
reconcile
reconcile
status_is healthy
probe 3 false
probe 4 false
status_is direct
[ ! -e "$run_dir/redirect" ] && [ ! -e "$run_dir/dns" ]
probe 5 true
status_is healthy
touch "$run_dir/ports-down"
reconcile
reconcile
reconcile
status_is direct
rm "$run_dir/ports-down"
reconcile
status_is direct
probe 6 true
status_is healthy
now=80
reconcile
reconcile
reconcile
status_is direct
probe 80 true
status_is healthy
''', 'direct')
    print('PASS: only fresh observations count and TProxy recovers after a successful probe')

    for name in ('redirect', 'actions', 'dns'):
        (base / name).unlink()
    run(fixture + '''
echo '{}' > "$run_dir/probe"
reconcile
status_is blocked
[ -e "$run_dir/guard" ] && [ -e "$run_dir/dns" ]
touch "$run_dir/start-fails"
echo '{"checked":1,"reachable":true}' > "$run_dir/probe"
reconcile
status_is error
[ -e "$run_dir/guard" ]
rm "$run_dir/start-fails"
reconcile
status_is healthy
[ -e "$run_dir/redirect" ] && [ ! -e "$run_dir/guard" ]
for sample in 2 3 4; do
    printf '{"checked":%s,"reachable":false}\n' "$sample" > "$run_dir/probe"
    reconcile
done
status_is blocked
[ -e "$run_dir/guard" ] && [ -e "$run_dir/dns" ]
''', 'block')
    print('PASS: blocking protects startup and failed recovery without switching DNS to the ISP')

    run(rules + '''
mode=tproxy
guard_table=gozarbin_guard
lan_interfaces='"br-lan"'
mark=0x0aff
iran_ranges() { [ "$1" = 6 ] && echo '2001:db8:1::/48' || echo '192.0.2.0/24'; }
nft() { [ "$1" = -f ] || return 1; cat > "$FIXTURE/guard.nft"; }
block_rules
''', '')
    ruleset = (base / 'guard.nft').read_text()
    for rule in ('iifname != @lan_ifaces return', 'fib daddr type local return', 'ip daddr @bypass4 return',
                 'ip6 daddr @bypass6 return', '192.0.2.0/24', '2001:db8:1::/48', 'meta l4proto { tcp, udp } drop'):
        assert rule in ruleset
    print('PASS: the guard retains local access and IPv4/IPv6 firewall exemptions')
