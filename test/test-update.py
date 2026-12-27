#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 dreamboxone
"""Run the actual update worker against isolated package managers and releases."""
import hashlib
import io
import json
import tarfile
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / 'openwrt/files/usr/libexec/gozarbin/update.sh').read_text()

with tempfile.TemporaryDirectory(prefix='gozarbin-update-test-') as temporary:
    base = Path(temporary)
    lib = base / 'lib'; lib.mkdir()
    binaries = base / 'bin'; binaries.mkdir()
    release = base / 'release'; release.mkdir()
    runtime = base / 'run'; runtime.mkdir()
    version = base / 'version'; version.write_text('2.2.1-r2\n')
    system = base / 'openwrt_release'; system.write_text("DISTRIB_RELEASE='24.10.8'\nDISTRIB_ARCH='arm_cortex-a7_neon-vfpv4'\n")
    key, public = base / 'key.pem', base / 'public.pem'
    subprocess.run(['openssl', 'genpkey', '-algorithm', 'RSA', '-pkeyopt', 'rsa_keygen_bits:2048',
                    '-out', str(key)], check=True, stderr=subprocess.DEVNULL)
    subprocess.run(['openssl', 'pkey', '-in', str(key), '-pubout', '-out', str(public)], check=True)

    def sign(directory, tag):
        payload = (tag + '\n').encode() + (directory / 'SHA256SUMS.txt').read_bytes()
        subprocess.run(['openssl', 'dgst', '-sha256', '-sign', str(key), '-out',
                        str(directory / 'SHA256SUMS.txt.sig')], input=payload, check=True)

    def bundle(openwrt, extension, unsafe=False):
        name = f'gozarbin-openwrt-{openwrt}-arm_cortex-a7_neon-vfpv4.tar.gz'
        folder = name.removesuffix('.tar.gz')
        with tarfile.open(release / name, 'w:gz') as tar:
            for prefix in ['gozarbin', 'luci-app-gozarbin']:
                filename = f'{prefix}_2.2.2-r1_all.ipk' if extension == 'ipk' else f'{prefix}-2.2.2-r1.apk'
                entry = tarfile.TarInfo(('../' if unsafe else folder + '/') + filename)
                data = b'package:' + filename.encode(); entry.size = len(data)
                tar.addfile(entry, io.BytesIO(data))
        sha = hashlib.sha256((release / name).read_bytes()).hexdigest()
        (release / 'SHA256SUMS.txt').write_text(sha + '  ' + name + '\n')
        return name
    archive = bundle('24.10.8', 'ipk')
    (release / 'latest').write_text('{"tag_name":"v2.2.2"}')
    (lib / 'fetch.sh').write_text('''fetch() {
case "$1" in */latest|*/releases?per_page=20) cp "$TEST_RELEASE/latest" "$2" ;;
*) asset=${1##*/}; tag=${1%/*}; tag=${tag##*/}
   if [ "$tag" = "$TEST_LATEST_TAG" ]; then path="$TEST_RELEASE/$asset"; else path="$TEST_RELEASE/$tag/$asset"; fi
   cp "$path" "$2" ;; esac
}
''')
    (lib / 'packages.sh').write_text('pkg_manager() { echo "${TEST_MANAGER:-opkg}"; }\npkg_installed() { [ "$1" = luci-app-gozarbin ] && [ "${TEST_LEGACY_UI:-0}" = 1 ]; }\n')
    (lib / 'releases.sh').write_text((ROOT / 'openwrt/files/usr/libexec/gozarbin/releases.sh').read_text())
    (lib / 'delta.sh').write_text('#!/bin/sh\necho "$1" >> "$TEST_DELTA_LOG"\nexit 2\n')
    (lib / 'delta.sh').chmod(0o755)
    (binaries / 'opkg').write_text('''#!/bin/sh
case "$1" in
print-architecture) echo 'arch all 1'; echo 'arch arm_cortex-a7_neon-vfpv4 10' ;;
compare-versions) dpkg --compare-versions "$2" gt "$4" ;;
install)
 shift; printf '%s\\n' "$@" >> "$TEST_INSTALL_LOG"
 case " $* " in *--force-downgrade*) echo "$TEST_PREVIOUS" ;; *) echo "${TEST_TARGET:-2.2.2-r1}" ;; esac > "$TEST_VERSION" ;;
esac
''')
    (binaries / 'apk').write_text('''#!/bin/sh
case "$1" in
--print-arch) echo armv7 ;;
version) echo '>' ;;
add)
 shift; printf '%s\\n' "$@" >> "$TEST_INSTALL_LOG"
 case " $* " in */previous/*) echo "$TEST_PREVIOUS" ;; *) echo "${TEST_TARGET:-2.2.2-r1}" ;; esac > "$TEST_VERSION" ;;
esac
''')
    (binaries / 'uci').write_text('#!/bin/sh\necho "${TEST_ENABLED:-0}"\n')
    (binaries / 'ubus').write_text('''#!/bin/sh
printf '{"gozarbin":{"instances":{"gozarbin":{"pid":%s},"transparent":{"pid":%s}}}}\\n' "$TEST_PID" "$TEST_PID"
''')
    (binaries / 'sleep').write_text('#!/bin/sh\nexit 0\n')
    (lib / 'connectivity.sh').write_text('''#!/bin/sh
if [ -e "$TEST_RESTART_LOG" ] && [ "${TEST_HEALTH_FAIL:-0}" = 1 ]; then
    echo '{"reachable":false}'
else
    echo '{"reachable":true}'
fi
''')
    (lib / 'connectivity.sh').chmod(0o755)
    service = base / 'service'
    service.write_text('#!/bin/sh\necho "$1" >> "$TEST_RESTART_LOG"\n')
    service.chmod(0o755)
    (binaries / 'jsonfilter').write_text(r'''#!/usr/bin/env python3
import json,re,sys
args=sys.argv
value=json.load(open(args[args.index('-i')+1]) if '-i' in args else sys.stdin)
expr=args[args.index('-e')+1][1:]
for key,index in re.findall(r'\.([\w]+)|\[(\d+)\]',expr): value=value[key] if key else value[int(index)]
print(json.dumps(value) if isinstance(value,(dict,list,bool)) else value)
''')
    for binary in binaries.iterdir(): binary.chmod(0o755)
    worker = base / 'update.sh'
    worker.write_text(source.replace('/etc/openwrt_release', str(system)).replace('/usr/share/gozarbin/version', str(version))
                      .replace('/usr/share/gozarbin/release-public.pem', str(public)).replace('/etc/init.d/gozarbin', str(service)))
    env = dict(os.environ, PATH=str(binaries) + ':' + os.environ['PATH'],
               GOZARBIN_LIB=str(lib), GOZARBIN_UPDATE_RUN=str(runtime),
               TEST_VERSION=str(version), TEST_RELEASE=str(release), TEST_INSTALL_LOG=str(base / 'installed'),
               TEST_DELTA_LOG=str(base / 'delta-log'), TEST_RESTART_LOG=str(base / 'restarted'), TEST_PID=str(os.getpid()))

    def run(action, signature=True, backup=True, metadata_archive=False):
        metadata = json.loads((release / 'latest').read_text())
        tag = metadata['tag_name'] if isinstance(metadata, dict) else next(r['tag_name'] for r in metadata if not r['draft'])
        sign(release, tag if signature else 'v0.0.0')
        if metadata_archive:
            with tarfile.open(release / 'gozarbin-update.tar.gz', 'w:gz') as tar:
                tar.add(release / 'SHA256SUMS.txt', arcname='packages')
                tar.add(release / 'SHA256SUMS.txt.sig', arcname='signature')
            (release / 'SHA256SUMS.txt.sig').unlink()

        previous = version.read_text().strip()
        old_tag = 'v' + previous.replace('-r', 'r')
        old = release / old_tag
        old.mkdir(exist_ok=True)
        platform = system.read_text().split("'")[1]
        extension = 'apk' if env.get('TEST_MANAGER') == 'apk' else 'ipk'
        old_name = f'gozarbin-openwrt-{platform}-arm_cortex-a7_neon-vfpv4.{extension}'
        old_data = b'previous package'
        (old / old_name).write_bytes(old_data)
        (old / 'SHA256SUMS.txt').write_text(hashlib.sha256(old_data).hexdigest() + '  ' + old_name + '\n')
        sign(old, old_tag if backup else 'v0.0.0')
        (runtime / 'lock').mkdir()
        return subprocess.run(['sh', str(worker), 'worker-' + action], capture_output=True, text=True,
                              env={**env, 'TEST_LATEST_TAG': tag, 'TEST_PREVIOUS': previous}, timeout=30)

    def state():
        import json
        return json.loads((runtime / 'state.json').read_text())['state']

    assert run('check').returncode == 0 and state() == 'available'
    assert not (base / 'installed').exists()
    print('PASS: compatible release check does not install packages')
    assert run('install', signature=False).returncode != 0
    assert json.loads((runtime / 'state.json').read_text())['detail'] == 'signature'
    assert not (base / 'installed').exists()
    assert run('install', backup=False).returncode != 0
    assert json.loads((runtime / 'state.json').read_text())['detail'] == 'backup'
    assert not (base / 'installed').exists()
    (base / 'delta-log').unlink()
    print('PASS: invalid release or rollback signatures prevent installation')
    result = run('install')
    assert result.returncode == 0, result.stderr
    assert state() == 'done'
    assert len((base / 'installed').read_text().splitlines()) == 2
    assert (base / 'delta-log').read_text().splitlines() == ['fetch', 'seed']
    print('PASS: failed delta falls back to verified full packages before opkg install')
    (base / 'installed').unlink()
    version.write_text('2.2.1-r2\n')
    (release / archive).write_bytes(b'corrupt')
    assert run('install').returncode != 0 and state() == 'error'
    assert not (base / 'installed').exists()
    print('PASS: corrupt bundle prevents installation of either package')
    version.write_text('2.2.2-r1\n')
    assert run('check').returncode == 0 and state() == 'current'
    version.write_text('2.3.0-r1\n')
    assert run('install').returncode == 0 and state() == 'current'
    print('PASS: current and newer installed versions are never downgraded')
    version.write_text('2.2.1-r2\n')
    system.write_text("DISTRIB_RELEASE='25.12.5'\nDISTRIB_ARCH='arm_cortex-a7_neon-vfpv4'\n")
    env['TEST_MANAGER'] = 'apk'
    bundle('25.12.5', 'apk')
    result = run('install')
    assert result.returncode == 0, result.stderr
    assert state() == 'done'
    installed = (base / 'installed').read_text()
    assert '--allow-untrusted' in installed and installed.count('.apk') == 2
    print('PASS: OpenWrt 25.12 unpacks the APK pair and uses apk add')
    (base / 'installed').unlink()
    version.write_text('2.2.1-r2\n')
    bundle('25.12.5', 'apk', unsafe=True)
    assert run('install').returncode != 0 and state() == 'error'
    assert not (base / 'installed').exists()
    print('PASS: unsafe archive paths are rejected before extraction or installation')

    env['TEST_MANAGER'] = 'opkg'
    env['TEST_TARGET'] = '5.7.29-r2'
    system.write_text("DISTRIB_RELEASE='24.10.8'\nDISTRIB_ARCH='arm_cortex-a7_neon-vfpv4'\n")
    version.write_text('5.7.29-r1\n')
    (release / 'latest').write_text('{"tag_name":"v5.7.29r2"}')
    bundle('24.10.8', 'ipk')
    assert run('check').returncode == 0 and state() == 'available'
    snapshot = json.loads((runtime / 'state.json').read_text())
    assert snapshot['current'] == '5.7.29r1' and snapshot['latest'] == '5.7.29r2'
    result = run('install')
    assert result.returncode == 0, result.stderr
    snapshot = json.loads((runtime / 'state.json').read_text())
    assert snapshot['final'] == '5.7.29r2' and snapshot['install_percent'] == 100
    assert snapshot['download_percent'] == 100
    print('PASS: same-day r2 upgrades r1 and reports the verified final installed version')

    original_fetch = (lib / 'fetch.sh').read_text()
    version.write_text('5.7.29-r1\n')
    (lib / 'fetch.sh').write_text('''fetch() {
case "$1" in
https://api.github.com/*) return 1 ;;
https://github.com/dreamboxone/gozarbin/releases)
printf '<meta property="og:url" content="https://github.com/dreamboxone/gozarbin/releases/tag/v5.7.29r2">' > "$2" ;;
*) asset=${1##*/}; tag=${1%/*}; tag=${tag##*/}
   if [ "$tag" = "$TEST_LATEST_TAG" ]; then path="$TEST_RELEASE/$asset"; else path="$TEST_RELEASE/$tag/$asset"; fi
   cp "$path" "$2" ;; esac
}
''')
    assert run('check').returncode == 0 and state() == 'available'
    assert run('install').returncode == 0 and state() == 'done'
    print('PASS: API outage falls back to GitHub page and installs verified bundle')
    (lib / 'fetch.sh').write_text('fetch() { return 1; }\n')
    assert run('check').returncode != 0
    snapshot = json.loads((runtime / 'state.json').read_text())
    assert snapshot['detail'] == 'network' and snapshot['latest'] == ''
    print('PASS: unavailable GitHub clears stale latest version and reports network failure')
    (lib / 'fetch.sh').write_text(original_fetch)

    (runtime / 'state.json').write_text('{"state":"downloading"}')
    partial = base / 'partial.tar.gz'
    (base / 'partial.tar.gz.delta').mkdir()
    (base / 'partial.tar.gz.delta/part').write_bytes(b'x' * 50)
    (runtime / 'download-path').write_text(str(partial))
    (runtime / 'progress').write_text('100 200 delta\n')
    result = subprocess.run(['sh', str(worker), 'status'], env=env, capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    snapshot = json.loads(result.stdout)
    assert snapshot['download_percent'] == 75 and snapshot['downloaded'] == 150
    print('PASS: live delta progress includes completed ranges and the active partial download')

    (release / 'latest').write_text(json.dumps([
        {'tag_name': 'v99.0.0', 'draft': True},
        {'tag_name': 'v5.7.29r2', 'draft': False, 'prerelease': True},
        {'tag_name': 'v5.7.29r1', 'draft': False, 'prerelease': False}]))
    version.write_text('5.7.29-r1\n')
    assert run('check').returncode == 0 and state() == 'available'
    assert json.loads((runtime / 'state.json').read_text())['prerelease'] is True
    (release / 'latest').write_text('{"tag_name":"v5.7.29r2"}')
    print('PASS: published app prereleases are offered and labelled; drafts are ignored')

    for manager, release_number, extension in [('opkg', '24.10.8', 'ipk'), ('apk', '25.12.5', 'apk')]:
        env['TEST_MANAGER'] = manager
        env['TEST_TARGET'] = '5.7.29-r2'
        system.write_text("DISTRIB_RELEASE='" + release_number + "'\nDISTRIB_ARCH='arm_cortex-a7_neon-vfpv4'\n")
        version.write_text('5.7.29-r1\n')
        if (base / 'installed').exists(): (base / 'installed').unlink()
        filename = f'luci_app_gozarbin_{extension}_arm_cortex-a7_neon-vfpv4.{extension}'
        data = b'unified core and LuCI package'
        (release / filename).write_bytes(data)
        (release / 'SHA256SUMS.txt').write_text(hashlib.sha256(data).hexdigest() + '  ' + filename + '\n')
        assert run('check', signature=False, metadata_archive=True).returncode != 0
        assert json.loads((runtime / 'state.json').read_text())['detail'] == 'signature'
        result = run('install', metadata_archive=True)
        assert result.returncode == 0 and state() == 'done', (result.stdout, result.stderr)
        installed = (base / 'installed').read_text()
        assert installed.count('.' + extension) == 1 and 'luci-app-gozarbin' not in installed
        print('PASS: unified ' + extension.upper() + ' installs as one package from signed metadata')

        version.write_text('5.7.29-r1\n')
        env.update(TEST_ENABLED='1', TEST_HEALTH_FAIL='1')
        result = run('install', metadata_archive=True)
        assert result.returncode != 0, result.stderr
        assert version.read_text().strip() == '5.7.29-r1'
        snapshot = json.loads((runtime / 'state.json').read_text())
        assert snapshot['detail'] == 'rolled_back', (snapshot, result.stdout, result.stderr)
        assert (base / 'restarted').read_text().splitlines() == ['restart', 'restart']
        (base / 'restarted').unlink()
        env.update(TEST_ENABLED='0', TEST_HEALTH_FAIL='0')
        print('PASS: ' + extension.upper() + ' restores the previous package when the restarted tunnel fails')

    # Model the constraint conflict observed on a router with a standalone
    # checksum-pinned interface. The same install must relax that constraint.
    env['TEST_LEGACY_UI'] = '1'
    (binaries / 'apk').write_text('''#!/bin/sh
case "$1" in
version) echo '>' ;;
add)
 case " $* " in *" luci-app-gozarbin ") ;; *) echo 'checksum-pinned interface blocks upgrade' >&2; exit 1 ;; esac
 echo "$TEST_TARGET" > "$TEST_VERSION"
 shift; printf '%s\\n' "$@" > "$TEST_INSTALL_LOG" ;;
esac
''')
    version.write_text('5.7.29-r1\n')
    result = run('install', metadata_archive=True)
    assert result.returncode == 0 and state() == 'done', (result.stdout, result.stderr)
    arguments = (base / 'installed').read_text().splitlines()
    assert arguments[-1] == 'luci-app-gozarbin' and sum(x.endswith('.apk') for x in arguments) == 1
    print('PASS: unified APK upgrade relaxes the pinned standalone LuCI constraint in the same transaction')

print('All update worker tests passed')
