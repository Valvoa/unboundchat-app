# Conversation icon micro-net — round 5

**NOT SHIP: the best validation candidate misses the bar; see the report.**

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

Selected **r5_04**, **71 dimensions**, **73728 buckets**,
epoch **16** of at most 40. Learning rate
**0.25 * 0.96^epoch + 0.04**, label smoothing **0.07**,
Luna weight **0.25**, compact-locale multiplier **1.0**
(ja/ko/zh/zh_TW); other old/new source weight 1. Class balance, training-only
IDF, 12.5% feature dropout, flat head with 0.15 auxiliary category loss,
seed 17642, validation every two epochs and four-check patience.

All 32 trials use the predeclared grid in `round5_trials.py`. Score: 70% old
topical mean(top-1, top-3) plus 30% Luna mean(top-1, top-3), validation only.
Calibration temperature **0.75** minimizes validation winner
Brier score. No test row sets weights, IDF, epochs, learned settings or temperature. Runtime-only optimizations preserve exact rankings and confidence for all 53,216 held-out rows; `data/round5_parity.json` records the seal.
All histories and per-locale validation results: [calibration.json](data/calibration.json).

Frozen old: **67.13% / 81.81%**; Luna:
**52.20% / 68.10%**.
Asset **2,981,693 bytes**; fixed-workload p95 **0.076 ms**
(round 4 **0.058 ms**). Accuracy, locale and size bars pass; the final fixed-workload runtime bar fails. Host synthetic-data evidence only.
The working report, not part of this copy, has the verdict, all locale deltas,
size/latency comparisons, unchanged sample titles and exact command summaries.

## Offline reproduction

Use installed tools only:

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
