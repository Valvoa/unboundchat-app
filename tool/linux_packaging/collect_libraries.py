#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Collect AppImage shared libraries inside the same offline Ubuntu toolchain."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess

# glibc and the host's graphics drivers must stay paired with their loader/kernel.
# Wayland, GBM and DRM belong to that stack: the host's EGL driver (Mesa or
# Nvidia) links them and needs its own build. Fedora 44's Mesa needs
# wl_fixes_interface, which the bundled Ubuntu libwayland 1.22 lacks.
HOST_LIBRARIES = re.compile(
    r'^(ld-linux.*|lib(c|m|pthread|dl|rt|resolv|nss_.*)\.so\..*|'
    r'lib(EGL|GL|GLX|GLdispatch|OpenGL|vulkan)\.so\..*|'
    r'lib(wayland-(client|cursor|egl|server)|gbm|drm|drm_[a-z0-9]+)\.so\..*)$')


def library_paths(ldd_output):
    if '=> not found' in ldd_output:
        raise ValueError('Unresolved AppImage runtime library.')
    return set(re.findall(r'(?:=>\s+|^\s*)(/[^\s]+)\s+\(', ldd_output, re.M))


def collect(bundle, output):
    output.mkdir(parents=True)
    libraries = set()
    packages = set()
    for path in bundle.rglob('*'):
        if not path.is_file():
            continue
        with path.open('rb') as stream:
            if stream.read(4) != b'\x7fELF':
                continue
        result = subprocess.run(['ldd', str(path)], capture_output=True, text=True,
                                env={**os.environ, 'LD_LIBRARY_PATH': str(bundle / 'lib')})
        if result.returncode and 'not a dynamic executable' not in result.stderr:
            raise ValueError(f'Cannot inspect bundled ELF: {path.name}')
        try:
            libraries.update(library_paths(result.stdout))
        except ValueError as error:
            missing = re.findall(r'^\s*(\S+) => not found', result.stdout, re.M)
            raise ValueError(f'{path.name}: unresolved libraries {missing}') from error
    for value in sorted(libraries):
        path = Path(value)
        if path.is_relative_to(bundle) or HOST_LIBRARIES.fullmatch(path.name):
            continue
        destination = output / path.name
        if destination.exists() and destination.read_bytes() != path.read_bytes():
            raise ValueError(f'Conflicting AppImage library: {path.name}')
        shutil.copyfile(path, destination)
        destination.chmod(0o644)
        # Debian's machine-readable copyright carries the redistributed library
        # licenses. Preserve it with the AppImage rather than dropping notices.
        owner = subprocess.run(['dpkg-query', '-S', str(path)],
                               capture_output=True, text=True)
        if owner.returncode:
            owner = subprocess.run(['dpkg-query', '-S', str(path.resolve())],
                                   capture_output=True, text=True)
        if owner.returncode:
            raise ValueError(f'Cannot identify library license owner: {path.name}')
        packages.add(owner.stdout.split(': ', 1)[0].split(':', 1)[0])
    notices = output / 'licenses'
    notices.mkdir()
    for package in sorted(packages):
        source = Path('/usr/share/doc') / package / 'copyright'
        if not source.is_file():
            raise ValueError(f'Missing redistributed library copyright: {package}')
        shutil.copyfile(source, notices / f'{package}.copyright')
    print(f"Collected {len(list(output.glob('*.so*')))} AppImage runtime libraries")


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    args = parser.parse_args()
    collect(args.bundle.resolve(), args.output.resolve())
