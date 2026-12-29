# Stock Hermes task selectors

Run these exact commands from the repository root. The existing whole-suite
command remains `bash relay/test/run-stock-hermes.sh`; it runs lifecycle contracts,
the rich proof, linked controls, and public text/media in the original order.
The release/preparation flags remain supported separately.

| Task | Exact command | Dependencies |
| --- | --- | --- |
| lifecycle | `bash relay/test/run-stock-hermes.sh --cohort=lifecycle` | Python stdlib only |
| rich | `bash relay/test/run-stock-hermes.sh --cohort=rich` | Published pinned snapshot or supplied stock source/Python |
| linked | `bash relay/test/run-stock-hermes.sh --cohort=linked` | Same |
| public | `bash relay/test/run-stock-hermes.sh --cohort=public` | Same |

The three proof selectors automatically request read-only cache access. They
must not be combined with preparation or release flags. Each invocation starts
its own relay on port zero, private persistent storage, random stock-instance
identity, independently enrolled gateway/channel/device IDs and private SDK home.
Scenario-local message IDs are scoped by that private relay and gateway. Ordered
replay, ACK, prompt, archive and deletion transitions stay inside their scenario.
The linked/public selectors perform their own enrollment/channel/transport
bootstrap; they do not run the rich scenario as a hidden dependency.

`lifecycle` runs both `test_stock_cohorts.py` and the existing
`test_stock_fixture_lifecycle.py`, without preparing a cache or starting a relay.
The whole command also runs both contract files before the proof. Supply a
private `TMPDIR` as usual; failure artifacts remain private and run-owned.

Before freezing planner tasks, run:

```bash
python3 -B relay/test/stock-cohorts.py
python3 -B relay/test/stock-cohorts.py --check lifecycle rich linked public
```

The first command emits exact command/argument arrays. The second checks that
selected task IDs are exactly the complete inventory, rejecting missing,
duplicate and unknown selectors. The checker and contract tests also compare all
371 assertion AST identities (with multiplicity): the 362 original checks
(with two text-attempt calls adapted to the upstream API), six capacity-retry
checks and three timeout contracts, against the frozen inventory in
`stock-proof-assertions.json`. Scenario extraction retains the assertions;
intentional future proof changes must explicitly update this reviewed inventory.
The owning planner must require successful completion of **every** selected task;
a union check alone is not execution evidence. Proof selectors emit
`stock_cohort_complete` JSON only after owned cleanup and source re-verification.
Lifecycle completion is the successful exit of both unittest processes. The
whole-suite command retains the original aggregate PASS and expanded counts.

## Preparation and immutable inputs

Existing preparation commands are separate prerequisite tasks, never concurrent
writers for the same cache:

```bash
bash relay/test/run-stock-hermes.sh --prepare-pinned
bash relay/test/run-stock-hermes.sh --prepare-native
```

Preparation retains the frozen lock export, exact pin/dependency checks and
import smoke. It then verifies clean source including untracked files, copies
source and venv into a private staging directory, records content hashes, seals
write bits, and atomically publishes:

```text
<CACHE>/snapshots/<40-character-source-pin>/<sha256-of-venv-input-stamp>/
  source/
  venv/
  snapshot.json
```

`<CACHE>/.snapshot` atomically points to the selected publication. Existing
publications are verified and never replaced or repaired; different input
stamps get different directories. The final copied interpreter/source also pass
an isolated import smoke. A local `.prepare.lock` serializes publication even
outside the runner-cache wrapper; existing runner named-lock/admission ordering
is retained. Warm proof readers verify the published files/modes and bypass
mutable source/venv/requirements preparation. Missing publication returns 75;
integrity failure is a failure, never a repair/retry request.

Smoke scratch now lives under the private run root, including in read-only mode.
Wrangler receives `--port 0` and publishes its bound address; readiness reads that
address from the owned child log, then verifies the existing instance-bound
health response and live child. The parent receives the address through the
private `endpoint` file. Explicit `HERMES_STOCK_PORT` remains available. No
bind/close/rebind allocator remains.

Snapshots are machine-local inputs: interpreter links still depend on the
provisioned Python toolchain. Directory links must stay within the snapshot
(e.g. `lib64 -> lib`). Package files and linked interpreter bytes are verified.
Do not move a venv between hosts or prune a publication while readers use it.
Existing connector exports of mutable staging paths are unchanged; planner work
can consume the `.snapshot` source/interpreter paths or use these selectors,
which resolve the publication themselves. These selectors do not change CI
planning or connector behavior.
