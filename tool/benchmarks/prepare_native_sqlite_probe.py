# SPDX-License-Identifier: MIT
"""Prepare a diagnostic SQLite extension; never install an app dependency.

Run with one new output directory. Official public-domain headers are checked
against the exact archive and header digests before the local C compiler runs.
The extension takes its function table from the live SQLCipher connection; it
does not link another SQLite library or borrow a foreign connection handle.
"""
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import urllib.request
import zipfile

ARCHIVE = 'https://www.sqlite.org/2026/sqlite-amalgamation-3530300.zip'
ARCHIVE_SHA = '646421e12aac110282ef8cc68f1a62d4bb15fc7b8f09da0b53e29ee690500431'
ARCHIVE_BYTES = 2945929
HEADERS = {
    'sqlite3.h': '4ff81af4849acabc76fc8349abb926814395072617ca18e08800abf734ab7612',
    'sqlite3ext.h': 'ac9645e5c9ff0cf176efdd6e75cb5e98f46295d38e02db5c4d208826a39ab4be',
}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def main():
    output = Path(sys.argv[1]).resolve()
    output.mkdir(mode=0o700, exist_ok=False)
    request = urllib.request.Request(ARCHIVE, method='GET')
    with urllib.request.urlopen(request, timeout=30) as response:
        if response.geturl() != ARCHIVE or response.status != 200:
            raise RuntimeError('Unexpected official header response')
        data = response.read(ARCHIVE_BYTES + 1)
    if len(data) != ARCHIVE_BYTES or digest(data) != ARCHIVE_SHA:
        raise RuntimeError('Pinned official header archive mismatch')
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        for name, expected in HEADERS.items():
            selected = archive.read('sqlite-amalgamation-3530300/' + name)
            if digest(selected) != expected:
                raise RuntimeError('Pinned public-domain header mismatch')
            (output / name).write_bytes(selected)
    source = Path(__file__).with_name('native_sqlite_stmt_probe.c')
    library = output / 'libunbound_stmt_probe.so'
    command = ['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-O2', '-fPIC',
               '-shared', '-I', str(output), str(source), '-o', str(library)]
    subprocess.run(command, check=True, timeout=60)
    receipt = {'officialArchive': ARCHIVE, 'archiveSHA256': ARCHIVE_SHA,
               'headerSHA256': HEADERS, 'sourceSHA256': digest(source.read_bytes()),
               'command': command, 'library': str(library),
               'librarySHA256': digest(library.read_bytes()),
               'globalInstallation': False, 'applicationDependencyChange': False}
    (output / 'receipt.json').write_text(json.dumps(receipt, indent=2) + '\n')
    print(json.dumps(receipt))


if __name__ == '__main__':
    main()
