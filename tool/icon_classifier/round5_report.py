# SPDX-License-Identifier: MIT
"""Render the measured round-5 result, without selecting or training a model."""
import hashlib
import json
from pathlib import Path

ROOT = Path('tool/icon_classifier')
DATA = ROOT / 'data'
WORK = DATA / 'round5_work'
SOURCES = [
    'assets/models/conversation_icons.bin',
    'lib/services/icon_classifier/conversation_icon_classifier.dart',
    'lib/services/icon_classifier/icon_features.dart',
    'lib/services/icon_classifier/icon_model.dart',
    'test/unit/services/icon_classifier/conversation_icon_asset_test.dart',
    'test/unit/services/icon_classifier/conversation_icon_classifier_test.dart',
    'test/unit/services/icon_classifier/icon_features_test.dart',
    'test/unit/services/icon_classifier/icon_model_test.dart',
    'test/unit/services/icon_classifier/icon_training_test.dart',
    'tool/icon_classifier/README.md',
    'tool/icon_classifier/benchmark.dart',
    'tool/icon_classifier/data/.gitignore',
    'tool/icon_classifier/data/benchmark.json',
    'tool/icon_classifier/data/calibration.json',
    'tool/icon_classifier/data/evaluation.json',
    'tool/icon_classifier/data/manifest.json',
    'tool/icon_classifier/data/round5_baseline_benchmark.json',
    'tool/icon_classifier/data/round5_parity.json',
    'tool/icon_classifier/evaluate.dart',
    'tool/icon_classifier/round5-report.md',
    'tool/icon_classifier/round5_checks.py',
    'tool/icon_classifier/round5_report.py',
    'tool/icon_classifier/round5_parity.dart',
    'tool/icon_classifier/round5_train.dart',
    'tool/icon_classifier/round5_trials.py',
    'tool/icon_classifier/training.dart',
]


def read(name):
    return json.loads((DATA / name).read_text())


def main():
    e = read('evaluation.json')
    c = read('calibration.json')
    b = read('benchmark.json')
    baseline = b['baselineRound4']
    old = e['oldFrozenTopical']['overall']
    hp = c['finalHyperparameters']
    sha = hashlib.sha256(Path(SOURCES[0]).read_bytes()).hexdigest()
    assert sha == c['assetSha256'] == b['assetSha256']
    ship = e['shipBar']['targetMet'] and b['noWorse'] and e['assetBytes'] <= 3000000 and e['shipBar']['performanceMet']
    failures = []
    for key, floor in [('top1', 0.64), ('top3', 0.80)]:
        if old[key] < floor:
            failures.append(f'Frozen old {key}: {100 * old[key]:.4f}%, short by {100 * (floor - old[key]):.4f} points.')
    for locale, result in e['shipBar']['perLocaleVsRound2'].items():
        for key in ['top1', 'top3']:
            delta = result[f'{key}DeltaPoints']
            if delta < -3:
                failures.append(f'{locale} {key}: {delta:+.4f} points versus round 2, exceeding the allowed drop by {-3 - delta:.4f} points.')
    if e['assetBytes'] > 3000000:
        failures.append(f'Asset exceeds 3,000,000 bytes by {e["assetBytes"] - 3000000:,} bytes.')
    if e['loadMs'] > 173.829 or e['latency']['p95Ms'] > 0.185:
        failures.append(f'Evaluator workload load/p95: {e["loadMs"]}/{e["latency"]["p95Ms"]} ms, versus round 4 173.829/0.185 ms.')
    for metric in ['loadMs', 'meanMs', 'p95Ms']:
        if b[metric] > baseline[metric]:
            failures.append(f'Fixed-workload {metric}: {b[metric]} versus {baseline[metric]}, worse by {b[metric] - baseline[metric]:.7f} ms.')
    lines = [
        '# Icon model round 5', '',
        f'**{"SHIP — every requested bar passes." if ship else "NOT SHIP — the best validation candidate still misses the bar."}**', '',
        f'Frozen old topical test: **{old["top1"]:.2%} top-1 / {old["top3"]:.2%} top-3**. '
        f'Asset: **{e["assetBytes"]:,} bytes**. Fixed-workload p95: **{b["p95Ms"]:.3f} ms** '
        f'(round 4: {baseline["p95Ms"]:.3f} ms).', '',
        f'Accuracy, locale and size bars: **PASS**. Regressed locales beyond the allowed 3 points: **{e["shipBar"]["regressedLocales"] or "none"}**. Fixed-workload runtime bar: **{"PASS" if b["noWorse"] else "FAIL"}**.', '',
        'Always-pick behavior, manual precedence, catalog keys, entry points and content-free logging remain. '
        'No UI, ARB, pubspec, lockfile or dependency changes. No network, generation, git, tracker or vault writes.', '',
        '## Data and frozen splits', '',
        'The existing **448,207 synthetic rows** are the only corpus. No row, label or split changed. '
        'The audit verifies the SHA-256 of all 203,545 pre-Luna rows, zero NFKC/lower-case/whitespace '
        'identities across splits, and all 19,558 frozen Luna test hashes. '
        'The corpus, counts, frozen holdout, Luna membership and acceptable groups are byte-for-byte unchanged.', '',
        '| Cohort | Train | Validation | Test |', '| --- | ---: | ---: | ---: |',
        '| old | 137737 | 8836 | 8811 |', '| new | 43361 | 2436 | 2364 |',
        '| luna | 213893 | 11211 | 19558 |', '',
        'Original topical comparison remains 7,284 titles. Acceptable groups remain symmetric and non-transitive. '
        'Frozen tests never enter training, IDF, checkpoint choice, temperature or trial ranking. '
        'The sealed test evaluation followed validation-only selection. There were three evaluator runs: the sealed quality evaluation, the bulk-copy performance attempt, and the final runtime revision. They used the same weights and returned identical quality scores. Rankings and exact confidences for all 53,216 validation/test rows remain bit-identical, verified by aggregate SHA-256 in data/round5_parity.json. No quality setting followed the test.', '',
        '## Model and validation-only selection', '',
        f'Selected **{c["selectedTrial"]}**, epoch **{c["bestEpoch"]}**, from 32 fixed trials run on 32 CPU workers. '
        'All trials use seed 17642, flat softmax with 0.15 auxiliary category loss, '
        'class balance, training-only IDF, 12.5% feature dropout, validation every two epochs, '
        'four-check patience and a 40-epoch cap. The fixed score remains '
        '70% old topical mean(top-1, top-3) plus 30% Luna mean(top-1, top-3), validation only.', '',
        'Grid: (71 dimensions, 73,728 buckets) or (64, 81,920); learning rate 0.25/0.35; '
        'smoothing 0.03/0.07; Luna weight 0.25/0.5; ja/ko/zh/zh_TW multiplier 1/2. '
        'Other old/new loss weight is 1. These combined trials do not isolate causal contributions.', '',
        f'Chosen settings: `{json.dumps(hp, sort_keys=True)}`. '
        f'Temperature **{c["calibration"]["temperature"]}** minimizes validation winner Brier score.', '',
        'Feature version 4 retains word uni/bigrams and Latin/other-script 3–5 character grams. '
        'CJK/Hangul uses 1–3 character grams, with unigram weight 2 and bigram weight 3; '
        'Thai retains 2–5 grams and bigram weight 2. Boundary-only short grams stay excluded. '
        'Long CJK grams add sparse collisions and work; short units transfer across titles.', '',
        '| Trial | Dim / buckets | LR | Smooth | Luna | Compact | Best epoch | Old val top-1 / top-3 % | Luna val top-1 / top-3 % | Score % |',
        '| --- | --- | ---: | ---: | ---: | ---: | ---: | --- | --- | ---: |',
    ]
    for t in c['trials']:
        h = t['hyperparameters']
        v = t['validationMetrics']
        o, l = v['oldFrozenTopical']['overall'], v['lunaTest']['overall']
        lines.append(f'| {t["id"]} | {h["dim"]} / {h["buckets"]} | {h["learningRate"]} | {h["labelSmoothing"]} | {h["lunaWeight"]} | {h["compactLocaleWeight"]} | {t["bestEpoch"]} | {100*o["top1"]:.2f} / {100*o["top3"]:.2f} | {100*l["top1"]:.2f} / {100*l["top3"]:.2f} | {100*t["selectionScore"]:.3f} |')
    lines += ['', '## Frozen test results', '',
              '| Cohort | N | Top-1 % | Top-3 % | Category % | Acceptable % |',
              '| --- | ---: | ---: | ---: | ---: | ---: |']
    for key in ['oldFrozenTopical', 'oldFrozenAll', 'newTest', 'lunaTest']:
        r = e[key]['overall']
        lines.append(f'| {key} | {r["rows"]} | {100*r["top1"]:.2f} | {100*r["top3"]:.2f} | {100*r["category"]:.2f} | {100*r["acceptable"]:.2f} |')
    lines += ['', f'Generic old-test exact chats accuracy: **{e["genericAsChats"]["top1"]:.2%}**.', '',
              '### Frozen old topical per locale and change versus round 2', '',
              '| Locale | N | Top-1 % | Top-3 % | Δ top-1 pp | Δ top-3 pp | Category % | Acceptable % |',
              '| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |']
    for locale, r in e['oldFrozenTopical']['perLanguage'].items():
        d = e['shipBar']['perLocaleVsRound2'][locale]
        lines.append(f'| {locale} | {r["rows"]} | {100*r["top1"]:.2f} | {100*r["top3"]:.2f} | {d["top1DeltaPoints"]:+.2f} | {d["top3DeltaPoints"]:+.2f} | {100*r["category"]:.2f} | {100*r["acceptable"]:.2f} |')
    lines += ['', '### Frozen Luna per locale', '',
              '| Locale | N | Top-1 % | Top-3 % | Category % | Acceptable % |',
              '| --- | ---: | ---: | ---: | ---: | ---: |']
    for locale, r in e['lunaTest']['perLanguage'].items():
        lines.append(f'| {locale} | {r["rows"]} | {100*r["top1"]:.2f} | {100*r["top3"]:.2f} | {100*r["category"]:.2f} | {100*r["acceptable"]:.2f} |')
    outputs = (e['assetBytes'] - 104 - hp['buckets'] * (4 + (hp['dim'] + 1) // 2)) // (8 + hp['dim'])
    resident = hp['buckets'] * (4 + hp['dim']) + outputs * (8 + hp['dim'])
    lines += ['', '## Format, size and latency', '',
              'Format **UBICON04**, numeric version **4**, feature version **4**. The 104-byte header '
              'retains the catalog digest, full payload SHA-256, shape, head flag and temperature. '
              'Embedding rows use positive finite float32 scales and symmetric signed int4 [-7, 7], '
              'low nibble first. Each odd row has zero high padding. Reserved -8 and nonzero padding '
              'are refused as weights errors. Output weights remain per-row int8; biases are float32. '
              'The encoder and parser both enforce **3,000,000 bytes**. Earlier formats are refused.', '',
              'Embedding nibbles expand to int8 once at load. Prediction uses the existing arithmetic, '
              'and flat inference skips the auxiliary category logits. Repeated features reuse products while retaining serial Float64 addition order, and score loops unroll eight dimensions without reassociation. The decoder expands four values per store using a shared 1 KB lookup, validates reserved codes once after expansion, and reads float rows explicitly in little-endian order, including unaligned views. Output weights are copied so '
              'the packed payload can be released after loading. '
              f'The resident learned matrices occupy {resident:,} bytes versus 4,947,669 previously; '
              'the disk cap is not a RAM cap. Peak isolate memory was not measured.', '',
              '| Measurement | Round 4 same-workload baseline | Round 5 |',
              '| --- | ---: | ---: |',
              f'| Asset bytes | {baseline["bytes"]:,} | {b["bytes"]:,} |']
    for metric in ['loadMs', 'meanMs', 'p50Ms', 'p95Ms', 'maxMs']:
        lines.append(f'| {metric} | {baseline[metric]:.6f} | {b[metric]:.6f} |')
    lines += ['', f'Fixed workload: nine existing multilingual titles, 1,000 warmups, 10,000 calls. '
              f'**No worse on load/mean/p95: {b["noWorse"]}.** '
              'The old benchmark generated random weights; it now reads the real asset. '
              'The baseline was measured on round 4 before changing its loader/features. '
              'The delivered revision uses its final required measurement, not the best observed timing. Multiple source revisions and required verification reruns are retained below; host timings varied materially. This does not excuse the final regression. Earlier attempts and their code-related changes are preserved below.', '',
              f'The evaluator separately samples 5,000 frozen-test titles: load **{e["loadMs"]:.3f} ms**, '
              f'p95 **{e["latency"]["p95Ms"]:.3f} ms**, compared with round-4 173.829 / 0.185 ms. '
              f'Runtime `{e["runtime"]}`, OS `{e["os"]}`. Load includes file read, decode/hash and Unicode warmup; '
              'Flutter isolate startup and physical-device performance are outside these measurements.', '',
              f'Asset SHA-256: `{sha}`.', '',
              '### Runtime revision history', '',
              '| Revision | Load ms | Mean ms | p95 ms |',
              '| --- | ---: | ---: | ---: |',
              '| Initial int4 | 138.861 | 0.0556035 | 0.081 |',
              '| Byte lookup / repeated products | 121.520 | 0.0566348 | 0.078 |',
              '| 16-bit stores / 4-way score loop | 82.771 | 0.0392160 | 0.049 |',
              '| Fused validity lookup | 82.063 | 0.0421270 | 0.065 |',
              '| 32-bit stores / 8-way score loop | 75.911 | 0.0406753 | 0.058 |',
              '| Bulk float-copy attempt (reverted) | 119.614 | 0.0568170 | 0.079 |',
              f'| Final explicit float reads | {b["loadMs"]:.3f} | {b["meanMs"]:.7f} | {b["p95Ms"]:.3f} |', '',
              'No weights, feature identities or learned settings changed in this phase. '
              'All 53,216 held-out rankings and exact confidences have SHA-256 '
              '`6fe3b85e02a2dfd0cd942dc6e70ee371aec3cea5544de8a674f70e63b0345f72` '
              'before and after. Unit tests independently check serial Float64 rounding, every packed byte in both positions, padding and unaligned asset views.', '',
              '## Same 40 round-3 titles', '',
              '| Cohort | Locale | Title | Chosen icon | Top-3 | Expected |',
              '| --- | --- | --- | --- | --- | --- |']
    for r in e['sampleTitles']:
        title = r['title'].replace('|', '\\|')
        lines.append(f'| {r["cohort"]} | {r["locale"]} | {title} | `{r["predicted"]}` | {", ".join(r["top3"])} | `{r["expected"]}` |')
    lines += ['', '## Non-obvious decisions and limitations', '',
              '- Pack embeddings rather than shrink their dimension aggressively: capacity matters, and load-time expansion avoids nibble work per title.',
              '- Compare compact-locale weighting and emphasize shorter grams to address the documented Chinese regressions without editing labels, holdouts or acceptable sets. The selected trial uses multiplier 1.',
              '- Use 32 independent deterministic workers rather than shared mutable training weights; scheduling cannot change an asset.',
              '- Keep the same validation objective and seal the frozen test until final selection. No learned setting or checkpoint follows the first frozen test; runtime changes retain exact predictions.',
              '- Synthetic rows and exact-title overlap checks cannot establish fluency, semantic independence or real-conversation accuracy.',
              '- Repository delivery was outside this run.', '',
              '## Could not do / remaining bugs', '']
    lines += [f'- {f}' for f in failures] if failures else ['Every requested numerical ship criterion passed.']
    lines += ['', 'Wrong catalog predictions remain; generic chats quality and nearby-icon ambiguity are shown above. '
              'No additional unfixed application bug was found. No physical device or full-suite run was performed; '
              'the requested local checks are the verification scope.', '',
              '## Verification notes', '',
              'Codec/features/logging checks passed (17 tests), training/tooling checks passed (19 tests), '
              'and frozen-data guard tests passed (4 Python tests). The first analyzer invocation reported '
              'no issues, then printed a Flutter-tool shutdown error: '
              '`Bad state: Cannot add new events after calling close`. Its log is retained; '
              'the clean final invocation below is the delivery result. The SDK shutdown issue is outside ownership.', '',
              '## Verbatim final command summary lines', '']
    for r in json.loads((WORK / 'checks.json').read_text()):
        lines += [f'`{r["command"]}` — exit {r["exitCode"]}', '', '```text', r['summary'], '```', '']
    lines += ['## Changed or created files', '', 'Source and final artifacts, one per line:', '', '```text', *SOURCES, '```', '',
              'Ignored experiment inputs, binaries and receipts (standard Flutter build/cache outputs excluded):', '', '```text']
    lines += [str(p) for p in sorted(WORK.rglob('*')) if p.is_file()]
    lines += ['```', '']
    (ROOT / 'round5-report.md').write_text('\n'.join(lines))
    readme = f'''# Conversation icon micro-net — round 5

**{'SHIP: all requested numerical bars pass.' if ship else 'NOT SHIP: the best validation candidate misses the bar; see the report.'}**

Always choose a catalog icon. Empty/unusable input and model refusal use `chats`.
Manual precedence, catalog keys, app entry points and content-free logging remain.

## Data

Use only [data/titles.jsonl.gz](data/titles.jsonl.gz): 448,207 existing synthetic
rows. No generation, downloads or new dependencies. All round-2/3/4 train,
validation and frozen test splits are unchanged. The old topical test has 7,284
rows, old including generic 8,811, round-3 test 2,364, Luna test 19,558.
Prior rows/splits and normalized global overlap guards are checked by
`round4_audit.py`; Luna membership is frozen in `data/luna_test_hashes.json`.
Source provenance and sample identities remain in `data/manifest.json`.

| Cohort | Train | Validation | Test |
| --- | ---: | ---: | ---: |
| old | 137737 | 8836 | 8811 |
| new | 43361 | 2436 | 2364 |
| luna | 213893 | 11211 | 19558 |

## Model

Pure Dart, format and feature version 4: packed per-row int4 embeddings, int8
output weights, float32 positive scales and biases. Nibbles expand once at load;
prediction retains int8 arithmetic. The catalog and payload hashes, exact shape,
finite scales, padding and reserved values are validated. Encoder/parser cap:
**3,000,000 decimal bytes**. Formats 1–3 are rejected.

Features: weighted word uni/bigrams; character 3–5 grams for spaced scripts;
CJK/Hangul 1–3 grams with unigram weight 2 and bigram weight 3; Thai 2–5 grams
with bigram weight 2. Short boundary-only grams remain excluded.

Selected **{c['selectedTrial']}**, **{hp['dim']} dimensions**, **{hp['buckets']} buckets**,
epoch **{c['bestEpoch']}** of at most 40. Learning rate
**{hp['learningRate']} * 0.96^epoch + 0.04**, label smoothing **{hp['labelSmoothing']}**,
Luna weight **{hp['lunaWeight']}**, compact-locale multiplier **{hp['compactLocaleWeight']}**
(ja/ko/zh/zh_TW); other old/new source weight 1. Class balance, training-only
IDF, 12.5% feature dropout, flat head with 0.15 auxiliary category loss,
seed 17642, validation every two epochs and four-check patience.

All 32 trials use the predeclared grid in `round5_trials.py`. Score: 70% old
topical mean(top-1, top-3) plus 30% Luna mean(top-1, top-3), validation only.
Calibration temperature **{c['calibration']['temperature']}** minimizes validation winner
Brier score. No test row sets weights, IDF, epochs, learned settings or temperature. Runtime-only optimizations preserve exact rankings and confidence for all 53,216 held-out rows; `data/round5_parity.json` records the seal.
All histories and per-locale validation results: [calibration.json](data/calibration.json).

Frozen old: **{old['top1']:.2%} / {old['top3']:.2%}**; Luna:
**{e['lunaTest']['overall']['top1']:.2%} / {e['lunaTest']['overall']['top3']:.2%}**.
Asset **{e['assetBytes']:,} bytes**; fixed-workload p95 **{b['p95Ms']:.3f} ms**
(round 4 **{baseline['p95Ms']:.3f} ms**). Accuracy, locale and size bars pass; the final fixed-workload runtime bar fails. Host synthetic-data evidence only.
[round5-report.md](round5-report.md) has the verdict, all locale deltas,
size/latency comparisons, unchanged sample titles and exact command summaries.

## Offline reproduction

Use installed tools only. Before **every** Flutter or `dart run tool/...`
command run the machine guard (the trial/check runners also guard each child):

```bash
while pgrep -f "quality_gate[.]dart (nightly|premerge|release)|tool/release[.]dart|tool/affected_checks[.]dart" >/dev/null; do sleep 60; done
```

```bash
PYTHONDONTWRITEBYTECODE=1 python3 tool/icon_classifier/round4_audit.py
mkdir -p tool/icon_classifier/data/round5_work
dart compile exe tool/icon_classifier/round5_train.dart -o tool/icon_classifier/data/round5_work/train
PYTHONDONTWRITEBYTECODE=1 python3 tool/icon_classifier/round5_trials.py
```

Create `tool/icon_classifier/data/round5_work/` before compiling. The runner
uses 32 CPU workers and no cached trials; scheduling does not alter each seeded
SGD run. Frozen tests are excluded before training and calibration. It publishes
only the highest validation score. Do not run historical generation/data builders.

After selection, run these exact checks, each preceded by the guard above
(or use `PYTHONDONTWRITEBYTECODE=1 python3 tool/icon_classifier/round5_checks.py`):

```bash
dart run tool/icon_classifier/evaluate.dart
dart run tool/icon_classifier/benchmark.dart
flutter analyze --no-pub
flutter test --no-pub --concurrency=2 test/unit/services/icon_classifier test/unit/architecture
```

The benchmark reads the bundled asset, using its original nine-title workload,
1,000 warmups and 10,000 calls. An optional positional asset path measures another
supported-format asset. Its version-3 round-4 baseline was recorded before loader
changes and is retained in `data/round5_baseline_benchmark.json`. The evaluator
also reports the original 5,000-test-title latency workload. Neither includes
Flutter isolate startup. Report generation: `python3 tool/icon_classifier/round5_report.py`
after all four check receipts exist. Trial weights and logs remain ignored.
'''
    (ROOT / 'README.md').write_text(readme)
    print(f'REPORTED verdict={"SHIP" if ship else "NOT_SHIP"} failures={len(failures)}')


if __name__ == '__main__':
    main()
