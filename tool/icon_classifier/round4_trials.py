# SPDX-License-Identifier: MIT
"""At most two guarded validation trials. No network and no test evaluation."""
import concurrent.futures
import hashlib
import json
from pathlib import Path
import shutil
import subprocess

ROOT = Path('tool/icon_classifier/data')
WORK = ROOT / 'round4_work'
GUARD = 'while pgrep -f "quality_gate[.]dart (nightly|premerge|release)|tool/release[.]dart" >/dev/null; do sleep 60; done'
FIXED = [
    ('a_hier', 64, 65536, 24, 0.65, 0, 1, 'hierarchical'),
    ('b_flat', 64, 65536, 32, 0.65, 0, 1, 'flat'),
    ('c_dim48', 48, 65536, 32, 0.65, 0, 1, 'flat'),
    ('d_buckets', 44, 98304, 32, 0.65, 0, 1, 'flat'),
]


def report(trial):
    return json.loads((WORK / f'{trial[0]}.json').read_text())


def run(trial):
    if (WORK / f'{trial[0]}.json').exists():
        return report(trial)
    subprocess.run(['bash', '-c', GUARD], check=True)
    with (WORK / f'{trial[0]}.txt').open('w') as stream:
        subprocess.run([str(WORK / 'train'), *map(str, trial)], stdout=stream, stderr=subprocess.STDOUT, check=True)
    result = report(trial)
    print(f'TRIAL_DONE id={trial[0]} score={result["selectionScore"]}', flush=True)
    return result


def main():
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(run, FIXED))
    base = max(results, key=lambda r: r['selectionScore'])['hyperparameters']
    adaptive = [
        ('e_smooth_old', base['dim'], base['buckets'], 48, 0.35, 0.03, 0.5, 'hierarchical' if base['head'] == 'hierarchical' else 'flat'),
        ('f_smooth_luna', base['dim'], base['buckets'], 48, 0.45, 0.01, 1.5, 'hierarchical' if base['head'] == 'hierarchical' else 'flat'),
    ]
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        results.extend(pool.map(run, adaptive))
    best = max(results, key=lambda r: r['selectionScore'])
    old = best['validationMetrics']['oldFrozenTopical']['overall']
    if old['top1'] < 0.64 or old['top3'] < 0.80:
        # Use the remaining size budget once if validation still misses the
        # desired range. This branch never reads either test's predictions.
        shape = (32, 131072) if results[3]['selectionScore'] > results[1]['selectionScore'] else (71, 65536)
        hp = best['hyperparameters']
        results.append(run(('g_capacity', *shape, 48, hp['learningRate'], hp['labelSmoothing'], hp['lunaWeight'], 'flat')))
        best = max(results, key=lambda r: r['selectionScore'])
    shutil.copyfile(WORK / f'{best["id"]}.bin', Path('assets/models/conversation_icons.bin'))
    asset_sha = hashlib.sha256(Path('assets/models/conversation_icons.bin').read_bytes()).hexdigest()
    calibration = best['calibration'] | {
        'selectedTrial': best['id'], 'finalHyperparameters': best['hyperparameters'],
        'bestEpoch': best['bestEpoch'], 'testRowsUsed': 0,
        'assetSha256': asset_sha,
        'selectionRule': best['selectionRule'], 'selectionScore': best['selectionScore'],
        'trials': [{k: r[k] for k in ('id', 'hyperparameters', 'bestEpoch', 'epochsRun', 'selectionScore', 'assetBytes', 'calibration', 'validationMetrics', 'history', 'elapsedSeconds')} for r in results],
    }
    (ROOT / 'calibration.json').write_text(json.dumps(calibration, ensure_ascii=False, indent=2) + '\n')
    manifest = json.loads((ROOT / 'manifest.json').read_text())
    manifest.update(selectedTrial=best['id'], finalHyperparameters=best['hyperparameters'], bestEpoch=best['bestEpoch'], assetSha256=asset_sha)
    (ROOT / 'manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n')
    print(f'SELECTED trial={best["id"]} validationScore={best["selectionScore"]} bytes={best["assetBytes"]}', flush=True)


if __name__ == '__main__':
    main()
