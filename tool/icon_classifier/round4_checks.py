# SPDX-License-Identifier: MIT
"""Exact requested local checks, guarded and recorded without network calls."""
import json
import hashlib
from pathlib import Path
import subprocess
import sys

from round4_trials import GUARD, WORK

COMMANDS = [
    'dart run tool/icon_classifier/evaluate.dart',
    'flutter test --no-pub --concurrency=2 test/unit/services/icon_classifier/ test/unit/tooling/icon_classifier/ test/unit/features/hermes/hermes_conversations_test.dart test/unit/services/chat/title_generation_service_test.dart test/widget/chat/hermes_icon_row_test.dart test/unit/features/chat/conversation_icon_catalog_test.dart test/unit/architecture/',
    'flutter analyze --no-pub',
    'dart format --set-exit-if-changed lib test tool',
    'dart run tool/check_thresholds.dart',
]


def source_fingerprint():
    digest = hashlib.sha256()
    for root in ('lib', 'test', 'tool'):
        for path in sorted(Path(root).rglob('*.dart')):
            digest.update(str(path).encode())
            digest.update(path.read_bytes())
    return digest.hexdigest()


def input_fingerprint(index, source):
    if index >= 2:
        return source
    digest = hashlib.sha256()
    digest.update((source if index == 1 else 'evaluation-v1').encode())
    paths = [Path('assets/models/conversation_icons.bin')]
    if index == 0:
        paths.extend(Path('lib/services/icon_classifier').glob('*.dart'))
        paths.extend(Path('tool/icon_classifier') / name for name in ('evaluate.dart', 'evaluation.dart', 'data.dart', 'round2-report.md'))
        paths.append(Path('lib/features/chat/domain/conversation_icon_catalog.dart'))
        paths.extend(Path('tool/icon_classifier/data') / name for name in ('titles.jsonl.gz', 'manifest.json', 'acceptable_icons.json', 'luna_test_hashes.json'))
    for path in sorted(paths):
        digest.update(str(path).encode())
        digest.update(path.read_bytes())
    return digest.hexdigest()


def main():
    receipt_path = WORK / 'checks.json'
    prior = json.loads(receipt_path.read_text()) if receipt_path.exists() else []
    receipts = {r['command']: r for r in prior}
    fingerprint = source_fingerprint()
    selected = COMMANDS[2:] if '--static-only' in sys.argv else [COMMANDS[1], *COMMANDS[2:], COMMANDS[0]]
    for command in selected:
        index = COMMANDS.index(command)
        expected = input_fingerprint(index, fingerprint)
        cached = receipts.get(command)
        if cached and not cached['exitCode'] and cached.get('inputFingerprint', cached.get('sourceFingerprint')) == expected:
            print(f'CHECK_REUSED {command}', flush=True)
            continue
        subprocess.run(['bash', '-c', GUARD], check=True)
        log = WORK / f'check_{index}.txt'
        with log.open('w') as stream:
            result = subprocess.run(command.split(), stdout=stream, stderr=subprocess.STDOUT)
        lines = log.read_text().splitlines()
        current_source = source_fingerprint()
        receipt = {'command': command, 'exitCode': result.returncode, 'summary': next(line for line in reversed(lines) if line.strip()), 'log': str(log), 'sourceFingerprint': current_source, 'inputFingerprint': input_fingerprint(index, current_source)}
        receipts[command] = receipt
        receipt_path.write_text(json.dumps([receipts[c] for c in COMMANDS if c in receipts], indent=2) + '\n')
        print(json.dumps(receipt), flush=True)
        # Fix a broken candidate before spending the one sealed evaluation.
        if result.returncode:
            break
    if any(r['exitCode'] for r in receipts.values()):
        raise SystemExit(1)


if __name__ == '__main__':
    main()
