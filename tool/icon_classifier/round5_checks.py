# SPDX-License-Identifier: MIT
"""Requested guarded checks; preserve exact summaries and actual exit codes."""
import hashlib
import json
from pathlib import Path
import subprocess

from round5_trials import GUARD, WORK

COMMANDS = [
    ['flutter', 'analyze', '--no-pub'],
    ['flutter', 'test', '--no-pub', '--concurrency=2',
     'test/unit/services/icon_classifier', 'test/unit/architecture'],
    ['dart', 'run', 'tool/icon_classifier/benchmark.dart'],
    ['dart', 'run', 'tool/icon_classifier/evaluate.dart'],
]


def source_fingerprint():
    digest = hashlib.sha256()
    for root in ('lib/services/icon_classifier', 'tool/icon_classifier',
                 'test/unit/services/icon_classifier', 'test/unit/architecture'):
        for path in sorted(Path(root).rglob('*.dart')):
            digest.update(str(path).encode())
            digest.update(path.read_bytes())
    return digest.hexdigest()


def main():
    receipts = []
    for index, command in enumerate(COMMANDS):
        subprocess.run(['bash', '-c', GUARD], check=True)
        log = WORK / f'check_{index}.log'
        with log.open('w') as stream:
            result = subprocess.run(command, stdout=stream,
                                    stderr=subprocess.STDOUT)
        lines = log.read_text().splitlines()
        receipt = {
            'command': ' '.join(command), 'exitCode': result.returncode,
            'summary': next(line for line in reversed(lines) if line.strip()),
            'log': str(log), 'sourceSha256': source_fingerprint(),
            'assetSha256': hashlib.sha256(Path('assets/models/conversation_icons.bin').read_bytes()).hexdigest(),
        }
        receipts.append(receipt)
        (WORK / 'checks.json').write_text(json.dumps(receipts, indent=2) + '\n')
        print(json.dumps(receipt), flush=True)
        if result.returncode:
            raise SystemExit(result.returncode)


if __name__ == '__main__':
    main()
