# Selectable web regressions

Run from the repository root with the gate's existing prepared admin/website
packages and reviewed sandboxed Chromium inputs. No installation is performed
by this runner. The original whole-suite command still runs all nine checks:

```sh
bun run admin/test/browser/run-regressions.mjs
```

Each row is an independently schedulable task, including all ordered interactions
within that case. Independent callers may use these exact commands:

| Case | Command |
| --- | --- |
| Column chart | `bun run admin/test/browser/run-regressions.mjs --cases=chart-column` |
| Trend chart | `bun run admin/test/browser/run-regressions.mjs --cases=chart-trend` |
| Pager | `bun run admin/test/browser/run-regressions.mjs --cases=pager` |
| Drawer | `bun run admin/test/browser/run-regressions.mjs --cases=drawer` |
| Drawer variants | `bun run admin/test/browser/run-regressions.mjs --cases=drawer-variants` |
| Health | `bun run admin/test/browser/run-regressions.mjs --cases=health` |
| Exact log group | `bun run admin/test/browser/run-regressions.mjs --cases=logs-exact` |
| Invalid log group | `bun run admin/test/browser/run-regressions.mjs --cases=logs-invalid` |
| Website downloads | `bun run admin/test/browser/run-regressions.mjs --cases=website-download` |

Batching uses one comma-separated option, for example:

```sh
bun run admin/test/browser/run-regressions.mjs --cases=chart-column,chart-trend,pager
```

Cases execute in original suite order. Unknown, empty, duplicate selectors and
unknown options fail before setup. No argument means the complete suite.
`--source-red` retains the historical source comparison mode (which uses git);
normal selection and listing never invoke git.

Inspect inventory or selected inventory without packages, browser startup or
filesystem writes:

```sh
bun run admin/test/browser/run-regressions.mjs --list-cases
bun run admin/test/browser/run-regressions.mjs --list-cases --cases=health
```

Completeness and isolation check (also discovered by the existing admin Bun tests):

```sh
bun test admin/test/browser/selectors.test.mjs
```

This pins all nine original check names and IDs, compares the union of exact
selectors with the whole suite, checks batching and rejects invalid selectors.
It also holds/fails a health request while another live server responds, then
stops one server and verifies the other remains usable.

Each execution owns a unique `build/web-regressions-*` bundle/screenshot directory
and browser. Each case owns a port-zero server, mutable health handler, page and
browser context; closing one cannot reset another case's response. The runner
closes owned servers/pages and removes its own output even after a setup error.
Concurrent processes only read the prepared inputs. Each process repeats fixture
compilation/browser startup, so batch small cases to amortize setup. This adapter
does not change host admission, resource allocation or planner membership.

The final JSON retains the old source/browser/pass/fail fields and adds `cases`
with the exact executed IDs. Success requires every selected case to finish;
callers must still verify the union of successful task IDs against the selected
inventory and reject missing/duplicate evidence. No retries or skips were added.
