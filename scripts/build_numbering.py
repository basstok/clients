#!/usr/bin/env python3
"""Build the same bounded numbering component for an Apple SDK; no Engine linkage."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]


def run(command, timeout=3600):
    subprocess.run([str(part) for part in command], check=True, timeout=timeout)


def stage_source(source, cache):
    staged = cache / 'component'
    staged.mkdir(parents=True, exist_ok=True)
    if staged.is_symlink():
        raise RuntimeError('Numbering build source must be an owned directory')
    files = {path.name: path for path in source.iterdir()}
    if any(path.is_symlink() or not path.is_file() for path in files.values()):
        raise RuntimeError('Unexpected numbering component input')
    for previous in staged.iterdir():
        if previous.is_symlink() or not previous.is_file():
            raise RuntimeError('Unexpected numbering build source entry')
        if previous.name not in files:
            previous.unlink()
    for name, path in files.items():
        shutil.copy2(path, staged / name)
    return staged


def cache_directory(root, packages):
    cache = packages.resolve() / 'numbering'
    cache.mkdir(parents=True, exist_ok=True)
    local = root / '.cache/numbering'
    local.parent.mkdir(exist_ok=True)
    if local.resolve() != cache:
        if local.exists() or local.is_symlink():
            raise RuntimeError('Unexpected numbering cache location')
        local.symlink_to(cache, target_is_directory=True)
    return cache


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--target', choices=['ios-arm64', 'ios-simulator-arm64'], required=True)
    args = parser.parse_args()
    jobs = os.environ.get('BASSTOK_APPLE_MAX_JOBS', '2')
    if not jobs.isascii() or not jobs.isdecimal() or jobs.startswith('0'):
        parser.error('Apple build parallelism must be a positive integer')
    if os.uname().sysname != 'Darwin' or os.uname().machine != 'arm64':
        parser.error('Use the owned Apple worker')
    started = time.monotonic()
    dependencies = json.loads((ROOT / 'native/numbering/dependencies.json').read_text())
    sdk = 'iphonesimulator' if args.target == 'ios-simulator-arm64' else 'iphoneos'
    sdk_path = subprocess.check_output(['xcrun', '--sdk', sdk, '--show-sdk-path'], text=True).strip()
    cache = cache_directory(ROOT, Path(os.environ.get('BASSTOK_APPLE_PACKAGE_CACHE', ROOT / '.cache')))
    component = stage_source(ROOT / 'native/numbering', cache)
    directory = cache / args.target
    run(['cmake', '-S', component, '-B', directory, '-G', 'Ninja',
         '-DCMAKE_BUILD_TYPE=Release', '-DCMAKE_SYSTEM_NAME=iOS',
         '-DCMAKE_OSX_ARCHITECTURES=arm64', '-DCMAKE_OSX_DEPLOYMENT_TARGET=18.0',
         '-DCMAKE_OSX_SYSROOT=' + sdk_path, '-DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO',
         '-DFETCHCONTENT_BASE_DIR=' + str(cache / 'sources'),
         '-DBASSTOK_ICU_BUILD_JOBS=' + jobs,
         '-DBASSTOK_NUMBERING_HOST_ICU=' + str(cache / ('icu-host-' + dependencies['icu']['version'])),
         '-DCMAKE_MACOSX_BUNDLE=OFF'])
    # ICU's nested Make owns the job budget until both host and target ICU finish.
    run(['cmake', '--build', directory, '--target', 'numbering_icu_target', '--parallel', '1'])
    run(['cmake', '--build', directory, '--target', 'basstok_numbering', '--parallel', jobs])
    archives = [path for path in sorted(directory.rglob('*.a'))
                if 'icu-host' not in path.parts and 'icu-target' not in path.parts and
                path.name != 'libbasstok_numbering_bundle.a']
    archives.extend(directory / 'icu-target/installed/lib' / name
                    for name in ['libicui18n.a', 'libicuuc.a', 'libicudata.a'])
    if not archives or any(not path.is_file() for path in archives):
        raise RuntimeError('Missing numbering static libraries')
    bundle = directory / 'libbasstok_numbering_bundle.a'
    run(['xcrun', 'libtool', '-static', '-o', bundle, *archives])
    sources = {str(path.relative_to(ROOT)): hashlib.sha256(path.read_bytes()).hexdigest()
               for path in sorted((ROOT / 'native/numbering').glob('*')) if path.is_file()}
    sources['scripts/build_numbering.py'] = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    receipt = {'target': args.target, 'seconds': round(time.monotonic() - started, 3),
               'sha256': hashlib.sha256(bundle.read_bytes()).hexdigest(), 'sources': sources,
               'metadata': json.loads((directory / 'generated/metadata.json').read_text())}
    (directory / 'receipt.json').write_text(json.dumps(receipt, indent=2) + '\n')


if __name__ == '__main__':
    main()
