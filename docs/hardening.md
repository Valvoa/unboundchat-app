# Local cross-stack hardening

Run from the repository root:

```bash
bash test/cross_stack/run.sh
```

The default command requires a full `GatewayRunner` turn. It probes the real
gateway and lazy tool-round imports first. Missing runtime packages produce
**BLOCKED (exit 2)** after the available local transport scenarios finish.
It never installs missing packages or calls a blocked gateway turn a pass.

To run only the available stock-adapter/protocol checks explicitly:

```bash
bash test/cross_stack/run.sh --transport-only
```

That command does not qualify a full gateway/model turn.
No installs, cloud calls, deployment, live account credentials, or phone are needed.
The runner uses the installed Bun, Flutter, OpenSSL and Wrangler. It requires
stock Hermes v0.22.2 at `$HOME/src/hermes-agent`, commit
`d923a5eb487a17c0a68801bba9ef0f56c81040a8`, and Python at
`$HOME/hermes-venv/bin/python`. It reads that checkout;
it does not run Git, alter Hermes, or install Python packages.
The three E2E vector copies must match the reviewed SHA-256 pinned in `run.py`.

The machine guard waits for a gate or release to finish before starting tests.
Flutter runs with `--no-pub --concurrency=2`.

## What runs

`run.sh` calls `run.py`. It starts a private local world:

1. Real relay `GatewayRelay` and `GatewayDirectory` Durable Objects under
   `wrangler dev --local`, with production `MailboxTransport`, `Mailbox`, and
   `SqlMailboxStorage`. All listeners bind `127.0.0.1`.
2. A separate local ledger witness. Its private signing key never reaches the
   connector. It keeps its head across connector restarts.
3. The real connector core with a test adapter at `CoreOptions.transport`.
   That adapter composes production pairing, E2E store, WSS client, application
   transport, encrypted media, action ledger and secure Hermes dispatch. It
   never enables `devPlaintext` or uses `LocalMailbox`.
4. Unmodified stock Hermes' relay adapter and clarify tool, driven by a small
   deterministic test handler. It counts incoming message IDs and answers.
   With full gateway dependencies present, the default mode instead sends text
   through stock `GatewayRunner` with a loopback scripted model and a registered
   counting tool. Auxiliary title requests receive a fixed title without
   executing the tool or increasing the primary model-request count.
5. A headless Flutter test using production Dart `PairingSession`, `PairingWire`,
   `SecureProtocolStore`, `ProtocolClient`, and media verification. All app
   transport uses real HTTPS/WSS. A private file replaces only the native
   secure-storage method channel, so state can be reopened locally.

The connector currently exposes only its embedded mailbox in its standard
runtime. The hosted relay has no public QR bootstrap transport. The test adapter
and the test-only opaque bootstrap spool bridge those missing deployment seams.
They live only in test folders. This is evidence about the real components
together, not evidence that a hosted connector CLI deployment is ready.

The dedicated Worker also adapts the connector's public `unbound-route` header
to the relay's `binding`/`endpoint` query contract. Device signatures still grant
access. An isolated local TLS certificate is trusted explicitly; certificate
checks are never disabled. Test hooks are absent from the production Worker
entry point and config. Never deploy `relay/test/cross-stack/wrangler.jsonc`.

Each run uses `build/cross-stack/run-*` with private permissions. Readiness
checks compare the run's random instance ID. Each child gets a new process group.
Cleanup stops only those groups, reaps children and deletes private state,
including keys and QR material, on success, failure, timeout or handled signal.
Hermes gets an isolated home and a socket audit hook that refuses external
connections. Wrangler runs with remote bindings, metrics and dotenv loading off.
Stock's Python audit hook also refuses writes outside its owned state and
blocks Git, package tools and download commands before execution. Its optional
Git provenance probes see an unavailable binary; the runner independently pins
the read-only source HEAD. No external model, push target or telemetry account
is configured. Cleanup errors cannot replace the original test failure.

The only retained receipt is `build/cross-stack/latest-result.json`. It contains
statuses, case IDs, public code/vector identities and counts. It contains no
message text, QR, private key, session token or endpoint state. A new run removes
the old receipt before checking inputs. A failed/incomplete run never retains
the previous run's pass counts. The receipt keeps local transport status
separate from full gateway status.

## Local checks

The live Dart test runs these cases through one paired binding. A test-only
relay WebSocket proxy changes real replies without changing signatures.
Every rejected admission compares protected state before and after, including
the inbox, stream progress, pins and pending ACK.

| Case | Check |
| --- | --- |
| QR + SAS | Both sides prove the QR transcript and compare the same SAS before owner-signed genesis commits. The QR secret is absent from each pairing packet. |
| Text + isolation | New conversations receive their own stock replies. Reusing an action ID does not add a stock test effect. |
| Prompt | A real clarify prompt accepts its exact saved version. Wrong and already-used versions return `prompt_outdated` with no extra ledger action. |
| File | Encrypted upload reaches stock; its reply downloads through signed HTTPS blob proofs. Full authenticated bytes and digest match. Damaged ciphertext raises `SecretBoxAuthenticationError` and returns no verified file. |
| M01 key substitution | A changed connector signing key in an already-pinned same-epoch list returns `list_rollback`. Pins stay fixed. |
| M02 replay | Exact current duplicate returns no new content. An earlier envelope after progress returns `replay_rejected`. Retrying the saved send action does not repeat its effect. |
| M03 reorder | Reversing the initial batch returns `sequence_gap` before any receive progress. Restoring the original order catches up. |
| M04 drop | An empty reply moves no receive or delivery state. Restoring traffic recovers the retained prefix. |
| M05 rollback/fork | Changed same-epoch encryption key returns `list_rollback`. The saved list hash and epoch stay fixed. |
| M06 device addition | An injected device in a same-epoch list returns `list_rollback`; membership stays at one app device. |
| M07 stale approval | Wrong-version and second-answer attempts return `prompt_outdated`; stock resolves one clarify answer. Executable stock approvals remain read-only by product policy. |
| M08 metadata | Changing `notify_class` returns `invalid_signature`, with no content or ACK commit. |
| M09 legacy | Changing envelope mode or sending an unsupported legacy transport frame returns `downgrade_refused`. A reopened Dart client stays `e2e_v1`. |
| Connector crash | A barrier holds a real mailbox-stored action before endpoint receive commit. The supervisor sends SIGKILL and reopens the same connector store. Exact bytes recover; the stock test effect occurs once. |
| Relay restart | Workerd/Wrangler restart using the same local state. A stored action and its reply recover over new sessions. |
| App offline | The app disconnects while an action runs, reopens its protected record and catches up once. The separate real DO SQL clock test advances mailbox time seven days and retains exact ciphertext. |
| Disk full | SQLite `max_page_count` forces real `SQLITE_FULL` on an owned database. The failed write leaves no allocated sender sequence or outgoing packet. A reopen can allocate the next sequence. The host disk is never filled. |
| Clock skew | QR parsing checks negative/future day shifts, ±5 minutes and the exact expiry boundary. A valid midpoint cannot extend expiry. The relay clock test also checks a backward jump cannot make an old identity new. |

The runner checks unique received event IDs, seven stock handler effects with
count one, one clarify answer, eight exact accepted action IDs in stock ACK
state, a real app-to-connector E2E ACK, and zero recorded stock errors. Mailbox `stored`
is kept separate from E2E ACKs and stock effects. The tests never interpret an
empty mailbox or a timeout as proof of delivery or execution.

Hosted SQLite/WAL files and child logs are scanned for synthetic message/file
markers and the actual disposable QR secret. This catches those leaks; it is
not a proof that arbitrary sensitive data can never leak.

Component checks, each after the machine guard:

```bash
(cd connector && bun test)
(cd relay && bun run test -- test/cross-stack/mutations.test.ts test/cross-stack/clock.test.ts)
flutter test --no-pub --concurrency=2 test/unit/services/e2e/
flutter test --no-pub --concurrency=2 test/unit/architecture/
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s test/cross_stack -p 'test_*.py'
```

The live Dart case is explicitly skipped in standalone component runs with no
`CROSS_STACK_INPUTS`. `run.sh` supplies those inputs; its live case cannot skip.

## Limits: this is not pilot qualification

The canonical Phase 6 plan is broader than this local lane. These checks do not
prove Android Doze, reboot before first unlock, native keystore security, iOS,
actual seven-day device sleep, power loss, connector upgrades, all named crash
boundaries, all 12 cross-family routes, membership rotation/revocation, all
signed-header mutations, parser floods, quota recovery, or off-host rollback
witness durability. A dependency-blocked transport run uses stock's real
adapter and clarify tool with a deterministic handler instead of a model.
A handler counter is a test effect, not a promise of exactly-once arbitrary
tool execution. The SQLite embedded-mailbox backend is not run in this harness.

The seven-day jump uses the production SQL storage and mailbox with injected
clocks in a separate DO test. The live app gap is short. It does not age all
three live processes by seven days. No host clock changes are made. Rate-budget
and wake scheduling are component responsibilities; the test adapter polls the
mailbox directly and admits envelopes via production `receiveLive`.

For a later Android run, add a device test that records accepted IDs, endpoint
ACKs and effect receipts, then use the required diagnostic entry point:

```bash
dart run tool/run_android_diagnostics.dart --device "$serial" integration_test/hermes_e2e_background_test.dart
```

That device test file is still proposed, not supplied by this lane. Use a
dedicated test device. The host controller should keep its receipts while the
device goes offline, enters Doze, reboots locked, unlocks and reconnects. Run
the machine guard first. Record device/OS/build, delivery state before unlock,
generic wake content, catch-up IDs and effect counts. Run a real seven-day soak
after the short fault cases. iOS needs its own physical-device key protection,
background delivery and extension checks before any iOS pilot claim.

Use these host-side steps only on that dedicated Android device, while the
future diagnostic test keeps its receipt collector running:

```bash
# Offline gap. Restore both radios after the test.
adb -s "$serial" shell svc wifi disable
adb -s "$serial" shell svc data disable
adb -s "$serial" shell svc wifi enable
adb -s "$serial" shell svc data enable

# Doze. Send work while idle, then restore the device.
adb -s "$serial" shell dumpsys battery unplug
adb -s "$serial" shell dumpsys deviceidle force-idle
adb -s "$serial" shell dumpsys deviceidle unforce
adb -s "$serial" shell dumpsys battery reset

# Set a test lock in the device UI first. Deliver before first unlock,
# then unlock once, lock again, and deliver a second item.
adb -s "$serial" reboot
```

For every case, compare accepted IDs with committed IDs after catch-up, check
each tool effect count is at most one, and confirm missing evidence remains
pending or unknown. Before first unlock, check that wakes stay generic and no
plaintext or raw device seed appears in pre-unlock storage. Restore radios,
Doze and battery state even when a device test fails.

## Verification on this worktree

The machine guard ran before every Flutter, Bun and relay test command.
Round 2 reproduced the real GatewayRunner failure, then isolated one stock
agent turn. Model requests offered the counting tool correctly, but stock
failed before dispatching it:

- `agent/turn_tool_round.py:92` imports `agent.tool_call_batches`.
- `agent/tool_call_batches.py:10` imports `tools.tool_search_catalog`.
- `tools/tool_search_catalog.py:14` imports missing `snowballstemmer`.
- `pyproject.toml:80` requires `snowballstemmer==3.1.1` only on Python 3.14+.
  The supplied venv uses Python 3.12. Installing the declared dependency list
  on that interpreter therefore omits this runtime dependency.

This is a stock Hermes dependency defect, not an app/connector/relay failure.
No Hermes source, installed package, manifest or lockfile was changed. The
harness now probes that actual lazy import under its existing write/socket
guard. It does not replace the stock agent or bypass tool execution. The local
model also accepts stock's tool-free title requests; previously those returned
422 because the model expected the counting tool on every request.

The architecture test was stale after the merged relay mailbox changes.
`relay/src/fcm.ts:139` selects either the E2E mailbox wake or the legacy wake.
The test searched for the old `data: {` spelling, then called
`indexOf('},', -1)` and crashed. It now checks the exact allowed keys of both
branches and keeps the content-field bans on both. No push product code changed.

```text
bash test/cross_stack/run.sh
CROSS_STACK BLOCKED: full GatewayRunner needs installed snowballstemmer; local transport scenarios passed
exit 2; full gateway not qualified

flutter test --no-pub --concurrency=2 test/unit/architecture/
00:40 +74: All tests passed!

PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s test/cross_stack -p 'test_*.py'
Ran 12 tests in 0.066s
OK
```

The twelve Python tests cover owned child/grandchild cleanup, privacy scan
scope, machine guard waiting, blocked verdicts, content-free report status,
lazy dependency detection, title requests, current-action tool results and
refusal of unowned actions or missing offered tools. Physical-device tests
were not run. The earlier connector challenge-clock fix remains in the branch;
round 2 adds no product code changes. No install or
deployment was performed.
