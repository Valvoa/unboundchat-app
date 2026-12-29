# SPDX-License-Identifier: MIT
"""Offline, deterministic independent trials; 32 CPU workers, validation only."""
import concurrent.futures
import hashlib
import itertools
import json
from pathlib import Path
import shutil
import subprocess

from round4_audit import main as audit

ROOT = Path('tool/icon_classifier/data')
WORK = ROOT / 'round5_work'
GUARD = ('while pgrep -f "quality_gate[.]dart (nightly|premerge|release)|'
         'tool/release[.]dart|tool/affected_checks[.]dart" >/dev/null; '
         'do sleep 60; done')
# Freeze the grid and score before any trial; tests are excluded by the trainer.
GRID = list(itertools.product(
    [(71, 73728), (64, 81920)], [0.25, 0.35], [0.03, 0.07],
    [0.25, 0.5], [1, 2]))


def run(index_and_settings):
    index, (shape, rate, smoothing, luna, compact) = index_and_settings
    trial = (f'r5_{index:02d}', *shape, 40, rate, smoothing, luna, 'flat', compact)
    subprocess.run(['bash', '-c', GUARD], check=True)
    with (WORK / f'{trial[0]}.log').open('w') as stream:
        subprocess.run([str(WORK / 'train'), *map(str, trial)],
                       stdout=stream, stderr=subprocess.STDOUT, check=True)
    result = json.loads((WORK / f'{trial[0]}.json').read_text())
    print(f'TRIAL_DONE id={trial[0]} score={result["selectionScore"]}', flush=True)
    return result


def main():
    audit()
    with concurrent.futures.ThreadPoolExecutor(max_workers=32) as pool:
        results = list(pool.map(run, enumerate(GRID)))
    best = max(results, key=lambda r: r['selectionScore'])
    shutil.copyfile(WORK / f'{best["id"]}.bin', 'assets/models/conversation_icons.bin')
    calibration = {
        'round': 5, 'selectedTrial': best['id'], 'testRowsUsed': 0,
        'selectionRule': best['selectionRule'],
        'selectionScore': best['selectionScore'],
        'finalHyperparameters': best['hyperparameters'],
        'bestEpoch': best['bestEpoch'],
        'assetSha256': hashlib.sha256(Path('assets/models/conversation_icons.bin').read_bytes()).hexdigest(),
        'calibration': best['calibration'],
        'trials': results,
    }
    (ROOT / 'calibration.json').write_text(json.dumps(calibration, indent=2) + '\n')
    manifest = json.loads((ROOT / 'manifest.json').read_text())
    manifest.update(selectedTrial=best['id'], finalHyperparameters=best['hyperparameters'],
                    bestEpoch=best['bestEpoch'], assetSha256=calibration['assetSha256'])
    (ROOT / 'manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n')
    print(f'SELECTED trial={best["id"]} validationScore={best["selectionScore"]} bytes={best["assetBytes"]}', flush=True)


if __name__ == '__main__':
    main()
