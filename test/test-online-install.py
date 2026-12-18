#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 dreamboxone
"""Check the documented installer against the release format."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'scripts/install-openwrt.sh'
source = SCRIPT.read_text()
subprocess.run(['sh', '-n', str(SCRIPT)], check=True)
key = (ROOT / 'openwrt/files/usr/share/gozarbin/release-public.pem').read_text().strip()
assert source.split("<<'PEM'\n", 1)[1].split('\nPEM\n', 1)[0] == key
assert 'scripts/install-openwrt.sh' in (ROOT / 'README.md').read_text()
assert source.index('openssl dgst -sha256 -verify') < source.index('name=$(awk')
assert source.index('[ "$actual" = "$digest" ]') < source.index('apk add --allow-untrusted')

selection = source.split('name=$(awk', 1)[1].split('\ndigest=', 1)[0]
selection = 'name=$(awk' + selection
with tempfile.TemporaryDirectory() as directory:
    work = Path(directory)
    (work / 'sums').write_text('\n'.join('a' * 64 + '  ' + name for name in [
        'gozarbin-openwrt-25.12.5-aarch64_cortex-a53.apk',
        'gozarbin-openwrt-25.12.5-aarch64_cortex-a53.apk.chunks.json',
        'gozarbin-openwrt-25.12.5-x86_64.apk',
        'gozarbin-openwrt-24.10.8-aarch64_cortex-a53.ipk',
        'gozarbin-openwrt-24.10.8-x86_64.ipk',
    ]) + '\n')
    for series, arch, ext, expected in [
        ('25.12', 'aarch64_cortex-a53', 'apk', 'gozarbin-openwrt-25.12.5-aarch64_cortex-a53.apk'),
        ('24.10', 'x86_64', 'ipk', 'gozarbin-openwrt-24.10.8-x86_64.ipk'),
        ('25.12', 'mips_24kc', 'apk', None),
    ]:
        result = subprocess.run(
            ['sh', '-ec', 'die() { exit 1; }; work=$1; series=$2; arch=$3; ext=$4;\n'
             + selection + '\nprintf "%s" "$name"', 'test', directory, series, arch, ext],
            capture_output=True, text=True)
        if expected is None:
            assert result.returncode != 0
        else:
            assert result.returncode == 0 and result.stdout == expected, result
print('PASS: installer syntax, signing key, verification order and package selection')
