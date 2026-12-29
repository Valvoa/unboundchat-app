# UI block evaluation

Run from the repository root with resolved dependencies and Flutter on PATH.
The Dart CLI uses the app's real guidance renderer and generated catalog.
It runs the exact native parser in one Flutter test worker per evaluation,
because the callout parser imports Flutter through Markdown text handling.
This avoids copying validation rules or changing app code. No new packages
are needed. The worker uses `--no-pub --concurrency=1` and the machine guard;
it receives no API key. A worker error leaves `analysis-worker.log` in `out`.

```bash
# Have the caller inject OPENROUTER_API_KEY. Never put the key on the command line.
dart run tool/eval_ui_blocks.dart --models vendor/model-a,vendor/model-b --out /path/to/fresh-results

dart run tool/eval_ui_blocks.dart --mode relay-v3 --models vendor/model --out /path/to/fresh-results

dart run tool/eval_ui_blocks.dart --dry-run /path/to/results --out /path/to/reanalysis

# Offline: rewrite reports only. Use a COPY if keeping the old scores matters.
dart run tool/eval_ui_blocks.dart --rescore /path/to/results-copy

dart run tool/eval_ui_blocks.dart --compare /path/to/old-results /path/to/new-results
```

Follow the repository's machine guard before running either command.
`--help` lists all options. Defaults: 3 workers (maximum 3), 1800 output tokens,
0.3 temperature, one repeat, `tool/eval_ui_blocks_prompts.json`.
The 26 requests cover all 33 current types, with 13 Russian requests and three
plain-text controls. Some requests fit multiple types; `expect` means **any**
listed type is acceptable, not that all must be emitted. They supply data where
live lookup would otherwise be needed. The travel/image examples are labeled
teaching fixtures, not claims of live availability. No web tools are offered.

The system message contains a neutral assistant line, the exact native catalog
renderer and optional per-request `locale`. Modes are `direct` (default, v3),
`direct-fewer` (v3, Visuals Fewer), `relay-v3`, and `relay-v2`. Relay modes use
`relay: true`, including the one-message/4096-character transport rule. The v2
mode omits generation 3 types; it does not change prompt expectations. A wrong
type score on a generation 3 prompt in v2 is therefore expected.
`lang` records the language for analysis; it does not add an instruction by itself.
The request snapshot includes the full system prompt and guidance character count.
Reports show the **saved** mode and guidance count when reanalyzing. Older
snapshots infer mode from the saved system message; absent metadata is unknown,
and mixed runs show all saved counts without inventing a single count.
Replay always uses the **current** parser; save the tool/app revision alongside
results when comparing revisions. Results contain user prompts and model text.

Files:

- `raw/<URI-encoded-model>/<prompt>.json`: request metadata and complete response,
  without authorization. Slashes in model ids become `%2F`.
- Repeats after the first use `<prompt>.r2.json`, etc. Existing raw files are never
  overwritten; choose a fresh output directory for a new live run.
- `report.md`: summary, counts, per-prompt results and up to three common failure
  snippets per model/prompt (240 characters each).
- `report.json`: machine-readable scores, definitions, token totals and details.

A dry run accepts either the output root or its `raw/` directory. Each JSON must
have `model`, a complete `prompt` snapshot, `outcome` (`ok`, `failed`, `timedOut`),
and, for `ok`, an OpenRouter `response` with assistant content. Optional metadata:
`repeat`, `latencyMs`, `request.guidanceChars`. Malformed or duplicate records
stop the run. No API key is read and no sockets are opened in dry-run,
rescore or compare mode. Rescore defaults `--out` to its input directory and
replaces only `report.json` and `report.md`; raw files are never rewritten.
`--out` can instead preserve the source reports. Replay uses saved prompts,
not the possibly changed prompts file, and applies the current expectation file.
Live snapshots also save expectations; report details include the applied checks.
`--mode` is rejected in replay to avoid relabeling saved requests.

`--compare DIR_A DIR_B` reads finished `report.json` files and prints B minus A
for every numeric model metric, including nested type/reason counts, token totals,
and guidance characters. Percentage differences are percentage points. Missing
models or old metrics stay unknown (—), never zero. Mode names appear above the
table. Numeric display is rounded to six decimal places. Compare runs in plain Dart without the Flutter parser worker.

Scoring:

- Native validation uses `splitUiSegments` and `parseUiBlock`. Valid, invalid and
  alias percentages use all closed native block attempts as their denominator.
- Block-shaped `json` fences are reported separately, even if their schema is
  invalid. JSON-fence percentage uses closed native attempts plus these fences.
  Ordinary fenced examples shield nested fences, as in the app.
- Under-use means no **valid rendered** block on an expected-block reply. Invalid
  JSON, a wrong fence or an unfinished fence can therefore also be under-use.
- Wrong type means valid blocks exist, but none matches `expect`. Every valid
  type and each invalid reason is also counted. Extra types appear in JSON as
  `unexpectedTypes`, so a matching block cannot hide unrelated blocks.
- Over-use counts native attempts (including unfinished ones) and block-shaped
  JSON fences on plain-text controls. It can overlap an invalid-block count.
- Under-use and wrong-type percentages use successful expected-block replies;
  over-use uses successful plain-text replies; prose uses all successful replies.
- Prose is a heuristic: outside all fences, a letter-containing sentence ending
  in `.`, `!`, `?` (or full-width equivalents), or three words without punctuation.
  Headings, table rows, URLs and inline code are excluded; list markers are
  stripped. This detects prose presence; it does not prove that prose states every key fact.
- Unclosed fences include ordinary code fences and are shown in the main table.
- Finish reasons come from the scored first choice; complete raw responses keep
  every choice. `finish_reason` and `native_finish_reason` are retained separately.
  `length`, `max_tokens`, or `max_output_tokens` in either marks truncation.
  Truncated percentage uses successful replies with at least one known reason;
  missing reasons are unknown. Known-reason counts are shown. The existing
  closed-block validity score stays unchanged, even on a truncated reply.
- `tool/eval_ui_blocks_expectations.json` is keyed by prompt id, separately from
  the prompt set so another lane can add prompts safely. Missing ids mean no checks.
  `--expectations FILE` selects another file; `{}` disables these checks.
  `mustContain` and `mustNotContain` use case-sensitive exact substrings across
  the whole reply and decoded JSON string values (so Unicode escapes work).
  Accuracy fail % uses successful replies with at least one exact check. It is
  a lost-fact check, not semantic truth: harmless reformatting can fail, and a
  repeated number alone cannot prove that number is attached to the right fact.
  Missing/forbidden strings and applied expectations appear per reply.
- Each existing prompt has a language expectation. Only `ru` and `en` are
  supported: this is a script proxy, not a general language detector. Outside
  fences, URLs and inline code, at least 12 letters must be present; >=60% Russian
  Cyrillic means ru, >=60% ASCII Latin means en. Other/mixed/short text is unknown.
  Thus Spanish may look English, and blocks-only answers cannot pass language
  checking. Language mismatch % uses detected successful replies only; checked
  and unknown counts expose the missing samples. It does not alter prose %.
- Zero denominators show `—`/null. Exact-check counts are also shown.

Each HTTP attempt has a 120-second deadline. Up to four attempts are made for
429/5xx, with 1/2/4-second backoff or Retry-After capped at 30 seconds. Redirects
are refused. Timeouts are kept as `timedOut`, with no automatic resubmit (the
provider may already have billed the request). Latency includes retries/backoff.
The app's `bounded` helper imports Flutter logging; this plain-Dart CLI uses a
local deadline and forcibly closes its HttpClient instead. It keeps timeout as a
separate outcome. The app's HTTP-Referer and X-Title are preserved verbatim. The request enables
OpenRouter's `usage: {include: true}` accounting, as in `docs/llms-full.txt`.

Failures/timeouts stay out of response percentages. Returned usage is saved for
each attempt; cost is summed only when OpenRouter returns it, including retry
responses. Missing cost is unknown, not free. Known-cost call counts expose partial totals. Usage/cost for abandoned
attempts may be unavailable. Exit code: 0 complete, 2 reports written with failed
or timed-out calls, 64 invalid input, 74 file I/O error, 1 unexpected tool error.

Tests use canned replies and an injected transport. No network is needed:

```bash
flutter test --no-pub --concurrency=2 test/unit/tooling/eval_ui_blocks_test.dart test/unit/architecture/
```

Tests use the native parser; this tool never relaxes its verdict. When replaying
historical output, legacy score changes should be explained by parser changes,
not silently folded into the new metrics.
