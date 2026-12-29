# Icon model round 2

**A real model is bundled, but the accuracy target is unmet. It is not release-qualified.**

Generated 2026-10-22: 152,516 main rows across 31 locales and 394 icons, plus 2,868 independent generic training rows. Base model: google/gemini-2.5-flash-lite; repair/negative model: openai/gpt-4.1-mini. Exact prompts, per-language counts and reproduction are in [README.md](README.md); exact per-language/icon counts are in [counts.json](data/counts.json). Danish alone was regenerated for observed Norwegian language leakage. Training-only topic additions for en/ru/es did not alter the original held-out splits.

The asset is registered exactly once under Flutter assets. Search and project rows now pass conversation.emoji directly to their existing ConversationIconTile, matching projected rows. No layout or golden baseline changed.

## Final held-out results

Top-1 and top-3 below are exact catalog-label accuracy over **7,284 topical test titles before abstention**. Abstention includes all **8,811** final test titles (1,527 generic). Targets: overall top-3 >=85%, every language top-3 >=70%. Both targets fail; Greek, Japanese, Korean, Polish and Simplified Chinese are below 70%. Generic false acceptance is 5.50% on the final test, above the 5% calibration constraint. Calibration precision is an aggregate constraint, not a per-language guarantee.

| Locale | Topical N | Top-1 % | Top-3 % | Abstention % |
| --- | ---: | ---: | ---: | ---: |
| ar | 235 | 56.17 | 74.04 | 78.25 |
| cs | 235 | 57.87 | 71.91 | 71.93 |
| da | 235 | 67.23 | 82.55 | 68.07 |
| de | 236 | 60.17 | 75.42 | 72.03 |
| el | 233 | 54.51 | 68.24 | 83.33 |
| en | 235 | 62.98 | 74.04 | 62.19 |
| es | 235 | 65.53 | 83.40 | 68.77 |
| fa | 235 | 67.23 | 83.83 | 63.16 |
| fi | 235 | 55.74 | 74.04 | 78.60 |
| fr | 235 | 62.55 | 78.30 | 76.24 |
| he | 235 | 60.00 | 74.89 | 75.00 |
| hi | 235 | 67.66 | 80.85 | 63.86 |
| hu | 236 | 53.81 | 71.61 | 80.70 |
| id | 236 | 72.46 | 84.75 | 65.03 |
| it | 235 | 63.40 | 79.57 | 72.28 |
| ja | 235 | 48.51 | 62.13 | 82.81 |
| ko | 235 | 51.91 | 68.94 | 65.26 |
| ms | 235 | 71.91 | 84.26 | 60.42 |
| nb | 234 | 64.53 | 79.06 | 66.67 |
| nl | 235 | 72.34 | 82.55 | 66.67 |
| pl | 235 | 54.04 | 67.23 | 76.84 |
| pt | 234 | 63.25 | 79.06 | 72.08 |
| ro | 236 | 55.93 | 72.46 | 75.52 |
| ru | 234 | 64.53 | 74.79 | 71.13 |
| sv | 235 | 61.28 | 75.74 | 67.97 |
| th | 235 | 57.87 | 75.32 | 87.28 |
| tr | 235 | 60.43 | 74.89 | 76.06 |
| uk | 234 | 59.40 | 75.64 | 81.63 |
| vi | 236 | 59.32 | 79.66 | 71.33 |
| zh | 235 | 50.64 | 67.66 | 77.82 |
| zh_TW | 235 | 54.04 | 71.91 | 75.00 |
| **Overall** | **7284** | **60.56** | **75.77** | **72.70** |

Of 2321 accepted topical titles, **85.83%** have the exact correct label. Counting 84 false assignments to generic titles as errors, precision across all 2,405 assigned icons is **82.83%** (1,992 correct). The conservative threshold abstains on 72.70% of all test titles. Results are synthetic-data evidence only; they do not establish quality on real conversations. See [evaluation.json](data/evaluation.json).

## Size and performance

Asset: **2,968,144 bytes** (decimal limit 3,000,000). Cold decode plus Unicode warmup: **140.522 ms**. Over 5,000 title predictions spanning the test languages: mean **0.109 ms**, p50 **0.106 ms**, p95 **0.141 ms**, max **2.023 ms**. Linux x64, Dart 3.12.2, 16 reported processors. This measures Dart decode/warmup, not end-to-end Flutter asset I/O or isolate startup. Four real Flutter fixture processes logged cold asset/worker/warmup loads of **184–390 ms**. The separate shape benchmark is explicitly untrained and is not accuracy evidence.

## Twenty multilingual test titles

Deterministically selected first topical test row for each listed language; no cherry-picking. “Abstain” means the app keeps its existing fallback instead of displaying the candidate.

| Locale | Title | Candidate icon | Expected label | Decision |
| --- | --- | --- | --- | --- |
| ar | تحديث سيرتي الذاتية | `clock` | `briefcase` | Abstain |
| cs | Jak funguje procesor | `cpu` | `cpu` | Use icon |
| de | Anschlussmöglichkeiten am Laptop | `laptop` | `laptop` | Abstain |
| el | Επιπλέον βάρη για μπάρα. | `barbell` | `barbell` | Abstain |
| en | Predicting tidal waves | `waves` | `waves` | Use icon |
| es | Equipo esencial para acampar | `tent` | `tent` | Use icon |
| fa | پل های تاریخی ایران | `mountains` | `bridge` | Abstain |
| fr | Les secrets de l'univers | `flying-saucer` | `moon-stars` | Abstain |
| he | שאלות לגבי תאורה | `lamp` | `lamp` | Abstain |
| hi | हील्स का स्टाइल | `high-heel` | `high-heel` | Use icon |
| id | Buku terlaris | `books` | `books` | Abstain |
| it | Fari come attrazioni turistiche | `lighthouse` | `lighthouse` | Abstain |
| ja | 鼻水の対処法 | `exam` | `drop` | Abstain |
| ko | 음악 관련 메모 | `notepad` | `note` | Use icon |
| pt | Custo de armazenamento em nuvem | `database` | `cloud` | Abstain |
| ru | Тренировка удара справа | `tennis-ball` | `tennis-ball` | Abstain |
| th | การสร้างความมั่นใจ | `handshake` | `person` | Abstain |
| uk | Як знайти спокій через молитву? | `hands-praying` | `hands-praying` | Abstain |
| zh | 制作地图 | `map-trifold` | `compass` | Abstain |
| zh_TW | 寬褲 | `motorcycle` | `pants` | Abstain |

## Data integrity

All 12,214 language/icon groups satisfy 10–15 examples; all 155,384 main and extra-negative titles are globally deduplicated; all original calibration/test rows are unchanged.

## Non-obvious decisions

- Kept the original calibration and final test immutable while replacing or adding training-only topic examples. Exact acceptance strings were excluded from those additions; the multilingual smoke tests were preserved. No training or threshold change followed the final test result.
- Added a learned topic gate using independent generic training, since a 394-class softmax necessarily chooses a class for vague titles. L2 normalization makes its int8 quantization practical.
- Used top-three support for decision confidence while retaining exact winner-precision and generic-rejection calibration constraints. This handles related catalog labels splitting probability without relaxing correctness checks.
- Compiled train.dart ahead of time to avoid slow JIT training. The same entrypoint and seed generated the delivered weights.
- Warmed the actual asset in widget fixtures outside the fake clock, preserving real predictions and golden comparisons.

## Could not complete

- Could not qualify the model against the stated accuracy goal: overall top-3 is 75.77%, below 85%, and five locales fall below 70%. Final generic false acceptance is 5.50%. The asset is present and usable, but should not be described as quality-approved for shipment.

## Bugs and remaining limitations

- Held-out topic misclassification remains, especially for compact scripts and nearby catalog concepts. The table shows unfiltered examples, including wrong candidates and abstentions. Aggregate accepted precision does not guarantee per-language precision (for example Korean is lower).
- The global threshold abstains on 72.70% of test titles. Quality improvement needs a new independent evaluation set before further tuning; reusing the opened test for selection would invalidate it.
- Measurements are Linux synthetic-data results, not device performance or real-conversation validation.
