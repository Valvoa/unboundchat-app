# Agent benchmark

The `device_parity` family uses only local fixture sites. Its self-test needs
Chromium and Node, but no model key:

```bash
UNBOUND_TEST_CHROMIUM=/snap/bin/chromium UNBOUND_TEST_NODE=$(command -v node) flutter test --no-pub test/bench/device_parity_selftest_test.dart
```

Run the model benchmark later with a real key:

```bash
BENCH_OPENROUTER_KEY=… UNBOUND_TEST_CHROMIUM=/snap/bin/chromium UNBOUND_TEST_NODE=$(command -v node) flutter test --no-pub test/bench/agent_benchmark_test.dart --dart-define=BENCH_FAMILY=device_parity
```

Each task starts with a fresh database and local sites. Browser navigation is
limited to that task's loopback port. A missing browser skips browser tasks.
`BENCH_FAMILY` selects one family; omit it to run every family. With no key,
model tasks skip. JSON scorecards go to `reports/agent_bench/`. Set
`BENCH_RUN_ID` for a stable file name, and `BENCH_BASELINE` to compare with an
earlier scorecard. The scorecard records mode, browser action count, simulated
approvals, and whether image output was stubbed.

The default model uses a small cost ceiling per task. The device family has
28 tasks. Browser tasks allow up to $1.50 each; other tasks allow $0.50 each.
The judge also uses a paid model and has no separate
ceiling. Check the model and key budget before a live run. Image output is a
local one-pixel PNG stub in this harness; its score measures tool and artifact
flow, not picture quality.

PDFs are read through the OCR tool (a vision model) today; local text-layer
extraction is a tracked gap. The receipt case accepts either tool and checks
the exact total.