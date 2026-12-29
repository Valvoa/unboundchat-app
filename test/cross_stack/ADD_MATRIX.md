# Hosted add-device scenario matrix

Run from the checkout with the installed, read-only stock Hermes fixture:

```bash
bash test/cross_stack/run.sh --hosted --add-matrix
```

The normal `--hosted` selection and its 465-second deadline are unchanged.
The matrix has an independent 14400-second campaign budget, 1200 seconds per
cohort. M cohorts use at most two isolated relay/connector worlds, with one
Flutter process each. R/X cohorts use one world and separate owner/joiner
Flutter processes (three apps for racing/redeeming identities), each with
`--no-pub --concurrency=2`. It uses the existing stock fixture environment
variables (`UNBOUND_TEST_HERMES_UPSTREAM`, `UNBOUND_TEST_HERMES_PYTHON`); it never
installs dependencies. Campaigns use first attempts only; no automatic isolated retries run.
Run the complete selection twice into distinct output directories. Initial
failures remain failures, including the expected-red X03 compatibility case.
An interrupted campaign can resume with `--add-matrix-resume <campaign-directory>`;
completed initial receipts and existing isolated reruns are retained, duplicates
are rejected, and completed cohort time is charged against the same budget.
Paused wall time is excluded from the resumed active-wall total.

Select a whole case or a particular boundary:

```bash
bash test/cross_stack/run.sh --hosted --add-matrix --cases M05,M05b
bash test/cross_stack/run.sh --hosted --add-matrix --cases M14_joiner_receipt
```

`build/cross-stack-add-matrix/campaign-*/result.json` contains initial receipts,
isolated reruns, elapsed phase entry times (numbered when a phase repeats), controller states, active production
refresh timer counts, status-read allowances, membership counts and sanitized
app/relay/connector codes. The case tables below name the parent case; phase
variants have independent receipts and worlds. No result is skipped or xfailed.

| Case | Trigger and assertion |
| --- | --- |
| M01 | Typed fresh code, enrollment, chat from each app |
| M02 | `ubc-add:1:` scan payload with lowercase code, spaces and dashes through `decodeAddCodePayload` and `normalizeAddCodeInput` |
| M03 | Owner revokes enrolled endpoint, joiner re-adds |
| M04 | Joiner removes locally, re-adds while old remote membership still exists; duplicates are failures |
| M05 | Local removal followed by owner revoke, then re-add |
| M05b | Local removal plus revokes of two distinct members from independent foreground owners; require actual revision-conflict diagnostics before re-add |
| M06 | Owner cancel at showing/comparing/receipt boundary |
| M07 | Joiner cancel at showing/comparing/receipt boundary; peer notification bound 10 seconds |
| M08 | Three wrong codes followed by the right code |
| M09 | Real ten-minute offer expiry, then submission (no clock substitution) |
| M10 | Separate protected joiner identity redeems an already consumed code |
| M11 | Owner recovery at showing/comparing/receipt boundary |
| M12 | Joiner recovery at showing/comparing/receipt boundary |
| M13 | Kill and restart the real connector process against its durable store at each boundary |
| M14 | Close the owner's or joiner's actual relay socket at each boundary |
| M15 | `resumeOrReplace` after cancellation, success and mismatch failure |
| M16 | Owner mismatch: both refused, then new attempt |
| M17 | Two seconds of latency per relay HTTP request and socket request |

## Invariants and observation boundaries

The bootstrap is copied from the existing hosted test into a separate entrypoint;
its original cases and assertions remain untouched. Providers, controllers,
protocol code, protected storage adapter, database, relay worker and connector
are real. The deterministic stock handler echoes a unique private canary.

* I1: actions have a 60-second ceiling; peer outcome observation has a 60-second
  ceiling (10 seconds for M07's cancellation probe; fresh attempts still use 60).
  Enrollment is also measured from the last consent
  action to the first observation of both terminal outcomes, before ancillary
  runtime activation and membership probes. Post-outcome activation/probing has
  its own 60-second stage; it cannot extend or retroactively fail the terminal
  response bound. Receipts retain the action and terminal-observation timestamps.
  M01/M02 additionally enforce final consent to both terminal states ≤5 seconds
  and submit to both terminal states ≤10 seconds, with a fixed 500-ms scheduling
  tolerance on each bound. Controller listeners timestamp the actual transitions
  even when the consent action is still awaiting runtime reconnect. Both initial
  and fresh enrollment must meet these bounds; `addTimings` retains each sample.
  Deliberate user comparison and the real M09 expiry wait are setup,
  outside that response bound. Waiting controllers must be busy or own an active
  real `AddCodeRefresh` timer. Timer identities are observed through a zone;
  their callbacks and durations are not replaced. The driver never calls
  `check()` to make a stalled production refresh appear healthy.
* I2: successful peers both confirm; refusal peers both have terminal refused
  outcomes. Unknown is never accepted as refusal or success.
* I3: revoke waits for the device controller to become idle, then gives real
  membership reconciliation up to 60 seconds; pending is never called revoked.
  Signed connector membership has exactly the expected count, unique endpoint
  IDs, and no endpoint recorded as revoked. Local removal also checks registry
  absence.
* I4: after each scenario, the same joiner completes another fresh offer and
  comparison. This recovery probe also runs after an earlier scenario failure;
  it cannot erase that failure. M03–M05 probe re-add before general cleanup.
* I5: after enrollment, each app creates a real conversation and receives exactly
  one echo through the connector and hosted relay. Reported chat counts count
  verified replies in that new conversation, never merely submitted messages or
  a late reply in an earlier conversation.
* I6: protected per-pair owner/joiner read allowances are captured at boundaries;
  their sum must stay at or below 64 per ten-minute window. Production budgets
  and timers stay enabled.
* I7: private chat canaries must be absent from app logs. The existing hosted
  scanner additionally examines all child logs and relay SQLite/WAL bytes.
  Reports include state codes/counts only, never raw input, SAS, credentials or
  endpoint keys.

M11/M12 close the selected controller, providers, runtime and database, reopen
that database, recreate the runtime/providers and recover from protected storage.
They explicitly zero only the selected peer's cached consent witness, located
by its durable creation ID (owner) or ticket hash (joiner), before reopening.
The existing deadline completion primitive removes consent without changing any
durable outcome or extending the offer. The other peer retains its witness.
This is the same component-recreation scope as `H_restart_pending_send`, **not a
separate Flutter OS-process restart**. These cases still run alone for comparable
receipts. M07/M12 showing boundaries require a durable joining ticket and sealed
redemption packet with no verified offer; missing that boundary is a setup
failure, so a failed initial fetch cannot masquerade as pending redemption.
M13 does kill and
restart the connector OS process. Its restart entrypoint retains the original
fixture observers but calls the production core with saved configuration and
keys; it never overwrites configuration or replays a consumed enrollment code.

Cancel and intercepted Back share `controller.reject(mismatch: false)` in
`add_code_page.dart`; M06/M07 exercise that production operation. No camera or
navigation widgets are substituted for the scan parser or controller actions.

The receipt boundary holds publication at the outer relay ingress immediately
before owner approval. It cannot decrypt frames and holds all publications at
that armed boundary, then releases their original signed bytes. Socket cuts and
latency are confined to `relay/test/cross-stack/hosted-worker.ts`.
The socket fixture arms a plain generation counter. Each socket observes it in
its own request context, since Workers prohibit cross-request access to I/O.
Overlapping status/mailbox sockets observe the same cut. If an endpoint is
between connections, it arms its next actual connection. Each M14 receipt
requires a measured cut-counter increase; an unexercised cut is a coverage
failure.

A first failed invariant ends that scenario's dependent steps; later recovery and
privacy/read-count probes still run. `checkedInvariants` describes measured
checks, not an assertion that dependent steps after a failure ran. Evidence
failures and missing conflict triggers must be reported as harness/coverage
failures, never as product regressions.


## Revision 7 and mixed-version qualification

The default selection contains all 33 M variants plus 57 R/X variants (90
receipts). M worlds explicitly compile the app flag OFF; relay and connector
creation flags are OFF. R worlds set relay `TRUSTED_ADD_AUTO_ENABLED=true`,
connector `UNBOUND_TRUSTED_ADD_AUTO_ENABLED=true`, and compile both apps with
`--dart-define=UNBOUND_TRUSTED_ADD_AUTO_ENABLED=true`. Existing r6 add-code
support remains enabled in every world.

R/X apps run as separate Flutter OS processes with separate compiler caches,
protected stores, database files and provider lifetimes. A restarted app is
SIGKILLed and starts against the same storage with bootstrap disabled. No test
helper reconstructs the lost monotonic consent witness. This differs from the
older M11/M12 component-recreation scope described above.

| Case | Trigger and assertion |
| --- | --- |
| R01 | Typed fresh code; both controllers added automatically, no SAS transition; warm submit-to-both-added target 5000 ms + 500 ms; bidirectional real chat |
| R02 | Real QR payload decoder and normalization; same automatic-flow and timing assertions as R01 |
| R03 | Automatic add, owner revoke, re-add with fresh code and bidirectional chat |
| R04 | Automatic add, local removal, automatic membership leave, re-add without duplicates |
| R05 | Owner OS-process restart at each owner durable boundary |
| R06 | Joiner OS-process restart at each joiner durable boundary |
| R07 | Connector SIGKILL and saved-config restart at every owner and joiner boundary |
| R08 | Owner cancel while joiner selection is durable, before its storage ACK |
| R09 | Joiner cancel at the same boundary; synchronous production fence precedes resumed positive work |
| R10 | Wait through the actual signed 120-second expiry, then submit the old code; require clean refusal and unchanged membership |
| R11 | Warm both independent joiner identities before issuing the code, then submit concurrently; exactly one confirmed, one clean terminal refusal, two members |
| R12 | A different joiner redeems the consumed code; clean terminal refusal and unchanged membership |
| R13 | Close every established app relay socket at each durable owner/joiner boundary; require measured cut-counter increases and honest outcomes |
| R14 | Inject 2000 ms per relay HTTP/socket request; record timings and require safe, honest terminal outcomes; a verified refusal is safe and grants no chat authority |
| X01 | Both new apps, connector environment switch OFF: real r6 SAS comparison and chat |
| X02 | Joiner compiled with switch OFF, owner/connector/relay ON: real r6 SAS comparison and chat |
| X03 | Owner compiled OFF, new joiner/connector/relay ON: empty v7 bucket must fall back to r6 SAS; retained as expected-red until product supports this rule |
| X04 | Enroll and retain one old survivor (app compiled OFF), then add a new joiner; require r6 SAS and three unique members |
| X05 | Save joiner proof, stop/restart relay with switch OFF against retained storage; reconnect and recover or terminalize honestly; availability must refuse new creation |

Owner durable boundaries: `creation`, `publication`, `stored`, `ready`,
`approval`, `plan`, `commit`. Joiner boundaries: `intent`, `selected`, `context`,
`chain`, `proof`, `commit`, `install`. Each R05/R06/R07/R13 boundary is an
independent receipt, e.g. `R07_joiner_proof`. The secure-storage method-channel
fixture persists the exact production record, signals the supervisor, then
holds only the native acknowledgement. It neither changes protected bytes nor
supplies protocol evidence. A missing target boundary is a coverage failure;
later cases still run.
The owner plan boundary recognizes both the foreground `addAuto.start` and
the runtime's authenticated `r7Survivors` start for the current group; an older
group's retained plan cannot trigger the cut.

R01/R02 phase evidence uses Python's monotonic clock. The supervisor observes
production journal milestones and controller transitions every 20 ms; timings
are conservative observation upper bounds. Report discovery/selection, ticket
context, chain verified, proof saved, approval saved, commit verified, owner
added and joiner added. A missing milestone stays unavailable. No wall-clock
value is used for the latency assertion. The intentional R10 wait uses the
signed expiry and actual elapsed time.

`actors` receipts contain only phase/outcome/flag values, transition times,
read counts and journal presence flags. Bearer command files, codes, SAS,
protocol bodies, keys and endpoint IDs stay in private run directories and are
removed after cleanup. Child diagnostics are reconstructed through the existing
allowlist. `expectedRed` annotates X03 without turning it into a pass.

The optional `origin/master` source check uses a read-only, standard-library
loose-object exporter (`origin_connector.py`), never a git command, network
access, or dependency installation. Missing packed objects are explicitly
reported as an unavailable optional source check; switch-OFF compatibility
cases remain mandatory.
