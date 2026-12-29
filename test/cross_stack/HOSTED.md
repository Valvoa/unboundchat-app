# Hosted cross-stack check

Run from the repository root with installed Flutter, Bun, Wrangler, OpenSSL and
stock Hermes dependencies. The check never installs, downloads or deploys.

```bash
bash test/cross_stack/run.sh --hosted
bash test/cross_stack/run.sh --hosted --cases H_file_then_text
```

The full run requires all thirteen cases. A selected run qualifies only its explicit
subset. Failed assertions, missing cases or file subcases, unknowns/timeouts,
skips, `known_failure`, failed children and surviving owned processes all fail
the check. `H_title_then_text` must pass on the current base; there is no waiver.

| Case | Required evidence |
| --- | --- |
| `H_wake_latency` | Three requests at 0/300/900 ms phases plus a burst of ten sequential requests; publication, connector fetch start and stock handler entry for every request; each entry under 2 s, one effect, no reconnect |
| `H_pair_text` | Real account admission, manual pairing, hosted route, one text effect |
| `H_guest_pair_text` | Real Guest partition, proof-only admission with no account verification, manual pairing, hosted route, one text effect |
| `H_file_then_text` | Document and PNG bytes verified by stock Hermes; following text on each binding |
| `H_user_media_echo` | Durable user-file echo; zero connector reservations/PUTs; following text |
| `H_long_stream_then_next` | More than 128 real stored receipts; final stream and following text; no unexpected reconnect |
| `H_relay_rejection_recovers` | Real `invalid_envelope` rejection, classified diagnostic, retry and following text |
| `H_title_then_text` | Real rename transaction; distinct patch/action request IDs; settled journals; following text |
| `H_agent_file_to_app` | Real reservation receipt consumed by the production reader; uploaded bytes verified in the Dart vault; following text |
| `H_reconnect` | Actual connector WSS cut after an observed fetch batch; exactly one reconnect; advancing authenticated cursor and acknowledged send; exactly one effect |
| `H_restart_pending_send` | Queue and exact sealed request durable before database/runtime reopen; startup alone activates; orphan acceptance settles; exactly one effect |

## Gate task selectors

Run each command from the checkout root. Each invocation owns its Flutter
workspace, authorities, worlds, report and child process groups. Callers own
host admission/resource budgets; these commands do not start other tasks.
The existing whole-suite command above retains the same thirteen cases and both
file variants. Case ordering and transactions within each world are unchanged.

| Task | Exact command |
| --- | --- |
| `full_stack_hosted/admission` | `bash test/cross_stack/run.sh --hosted --cases H_pair_text,H_guest_pair_text,H_title_then_text` |
| `full_stack_hosted/media` | `bash test/cross_stack/run.sh --hosted --cases H_file_then_text,H_user_media_echo,H_agent_file_to_app` |
| `full_stack_hosted/transport` | `bash test/cross_stack/run.sh --hosted --cases H_long_stream_then_next,H_relay_rejection_recovers,H_reconnect,H_restart_pending_send,H_wake_latency` |
| `full_stack_hosted/readd` | `bash test/cross_stack/run.sh --hosted --cases H_readd_qa205,H_readd_local_remove_qr` |

`python3 -B test/cross_stack/hosted_groups.py` emits the exact command/argument
inventory as JSON and rejects any missing or duplicated case against the whole
suite's `IDS`. Python contracts also compare this inventory with Dart's case
branches. The planner can consume this manifest without starting services.
After all tasks finish, validate their four native reports (any order):

```bash
python3 -B test/cross_stack/hosted_groups.py --reports <admission-result.json> <media-result.json> <transport-result.json> <readd-result.json>
```

This requires each group exactly once, all thirteen strict receipts and both
`document`/`png` parts. Missing/duplicate/unknown cases, failed statuses, cleanup
errors and missing file parts fail. A group's `fullyQualified: false` correctly
means it proves only its subset; the aggregate command proves suite completeness.
Source revision and plan-hash validation remain the caller’s job.

The identity and witness servers bind zero themselves and publish actual ports
in `idp-ready` and `witness.json` before their endpoints are consumed. External
Wrangler and connector CLI listeners require configured ports (connector config
rejects zero); their sockets remain reserved until immediately before spawning.
Their short socket handoff still uses run-owned health checks and the existing
single startup-address-collision retry, never a general test retry. Reservations
for unstarted children close during owned-world cleanup. There is no randomized
port scan or shared fixed-port pool.

## Scheduling, timing and isolation

Independent cases run concurrently in one Flutter test process with
`--concurrency=2`. Each world owns a real app partition, paired binding,
connector, stock adapter and Wrangler instance. The two independent file
transactions run on separate bindings; both strict receipts are required for
`H_file_then_text`. A missing part stays unknown. Each world's transactions
remain sequential. Media and stream cases start from real conversation drafts,
omitting unrelated seed turns. The runtime closes as soon as its case completes.

The native secure-storage adapter uses independent per-key files, avoiding the
old fixture's quadratic whole-store rewrites. Request waits subscribe to Drift
changes; diagnostic guards and process/HTTP readiness poll observed conditions,
never sleep for an assumed protocol interval. The stream sends 130 edits through
stock Hermes, omitting redundant typing traffic while still exceeding the
production 128-frame receipt queue. Production polling, clocks and work budgets
are unchanged.

Hosted mode snapshots `lib/`, assets, local packages, the two Dart fixture files,
resolved package configuration and native-assets dependency graph into
`build/cross-stack-hosted/<unique-run>/flutter/` (or `<--out>/flutter/`). Its generated output and warm compiler cache
are private to that invocation. The workspace lock lives beside its snapshot; selected groups never contend on a shared Flutter output directory. Explicit `--out` paths must differ between simultaneous invocations. The separate add-device matrix retains its campaign-local warm workspace. No source or build directory is linked back to
the main gate tree. The Worker fixture is also snapshotted, so editing harness
source cannot trigger Wrangler live reload during a measured run.

The required `full_stack_hosted` gate step follows connector tests in the side
lane for premerge, nightly and release. This placement reuses the already
prepared stock cache and avoids main-lane generated-output races. The command
has an eight-minute gate timeout; the runner reserves its last 15 seconds for
owned cleanup. Warm qualification must finish within five minutes for premerge
inclusion. `--hosted-serial` is a diagnostic schedule within the same watchdog,
not a way to waive missing cases or the time limit.

Every invocation creates a mode-0700 scratch parent under
`build/cross-stack-hosted/`. `--out` may choose a private path inside the checkout.
`result.json` records per-case phase/request waits, setup phases, effects,
operations, reconnects, wall time and cleanup verdict. Parallel durations
**overlap** and must not be summed as wall time. Disposable keys, databases and
child logs are deleted after the run. `CROSS_STACK_KEEP_PRIVATE=1` retains them
for local diagnosis; never upload that state. Receipts contain codes, counts,
IDs and digests, never contents or capabilities.

Configured listener ports come from a locked allocation set in 20000–31999,
excluding the kernel's `/proc/sys/net/ipv4/ip_local_port_range` (32768–60999
when that file is absent). Abstract Unix socket claims keep these assignments
exclusive across allocators, processes and worktrees through TCP handoff and
retries; claims are separate from TCP occupancy. Wrangler HTTPS and inspector,
connector and connector control ports are checked again immediately before
spawning their child. Child creation (including OpenSSL) and reservation
close/probe/spawn share a process-local lock: a concurrent fork can otherwise
inherit another world's reservation until exec, even with close-on-exec set,
and cause a false `port_preflight` collision after the parent closes its copy.
The lock ends when Popen returns, keeping service readiness concurrent.
HTTP clients therefore cannot consume a planned listener port from
the kernel's ephemeral pool. An external listener can still win a bind; an
observed startup `address_in_use` retries once with fresh worlds and ports.
The report and console record `startup_address_in_use_retry`. The shared Flutter
owner also restarts, since its in-memory URLs and pairing authority belong to
the original worlds. Both attempts share the original 465-second deadline;
cleanup failures prevent a retry, and a second collision stays red.
Retry evidence distinguishes `stage: port_preflight` (the harness detected an
occupied configured listener before spawning) from `stage: child_startup`
(an exited child reported a bind collision). Preflight evidence includes the
fixed endpoint name and port number; child output alone does not identify which
of Wrangler's listeners collided. A `select` case phase means pairing failed
after local selection; it does not establish that a previous attempt's inputs
were reused.

`childDiagnostics` retains each exited child's name, exit code, world/case and
last 20 sanitized output lines in `result.json`, also printed as
`HOSTED CHILD`. This survives normal private-state deletion and any retry.
Output is reconstructed from fixed diagnostic codes and error types only;
unrecognized lines become `[REDACTED]`. Raw paths, URLs, keys, tokens, pairing
codes and arbitrary library messages are never copied. Stock's fixed startup
receipt is included when available. Fixed `codes` from the last 64 KiB survive
even if a stack pushes the cause outside the displayed tail. Readiness and
scenario monitoring include IdP and witness as well as the relay, connector,
stock adapter and Flutter owner.

If the Flutter child exits before any case receipt completes, `dartEarlyExit`
records `stage` (`compile`, `tool_startup`, `readiness`, or `runtime`),
`firstErrorType`, `exitCode`, `elapsedMs`, fixed `codes`, and `stderrTail`
(last 20 stderr lines, reconstructed from allowlisted codes/types). Flutter's
stdout and stderr are captured separately; the first error type comes from
stderr, falling back to stdout or `unclassified_error`. Both streams are scanned
with bounded memory so compiler codes and the first type survive long stacks.
At `tool_startup` only, `unclassifiedStderr` keeps the first five stderr lines
that `stderrTail` shows as `[REDACTED]` and that still say something after
masking, each at most 160 characters. Only short plain words and basic
punctuation survive: paths become `[PATH]`, URLs `[URL]`, and long or key-like
values `[REDACTED]`. A path, URL, `=` or credential word also masks the rest of
its line, and PEM blocks are skipped whole. The field is empty at every other
stage and never reads stdout; no other raw diagnostic text is retained.
`dartEarlyExits` preserves summaries across retries, printed as
`HOSTED DART EARLY EXIT` in gate output.
The elapsed time runs from child launch to observed exit, before cleanup.

Compiler diagnostics (including missing resolved packages), or the loading
reporter before a test starts, identify `compile`.
A started test or pairing marker identifies `readiness`; a runtime activation
receipt identifies `runtime`. Without that evidence the stage is
`tool_startup`, not an assertion that compilation succeeded. Fixed codes identify
missing tools, invalid Flutter snapshots, missing pub-cache packages, bind
collisions and timeouts without retaining paths or library messages.

The machine guard examines actual Dart process argv and excludes ancestors,
including the gate that owns this child. Unrelated running gates/releases still
block startup. Only owned child process groups are terminated or reaped.

## Prepared Hermes cache

Resolution follows the connector gate helper without executing its install path:

1. `UNBOUND_TEST_HERMES_UPSTREAM` and `UNBOUND_TEST_HERMES_PYTHON` override paths.
2. `UNBOUND_HERMES_STOCK` or `HERMES_STOCK_CACHE_ROOT` selects the prepared cache;
   `source` and `venv/bin/python` (or `connector-venv/bin/python`) are used.
3. The default is `${RUNNER_TOOL_CACHE}/unboundchat/hermes-stock`, matching the
   workflows (fallback tool-cache root: `/opt/hostedtoolcache`).

The base and desktop runners use the same resolver.

Premerge, nightly and release already install Bun and relay/connector deps and
prepare the pinned Hermes cache before this step. OpenSSL must be on PATH.
Missing prerequisites fail explicitly; no install or missing-fixture opt-out is
accepted by hosted qualification. Once prepared, all traffic is loopback-only.

## Fixture boundaries

The app uses `ManualPairingController`, `BootPairingActions`, real hosted
`HermesE2eRuntime`, Drift and the encrypted media vault. Native directory and
secure-storage plugins use file-backed adapters. TLS/WSS verification remains
real; all loopback worlds share one disposable certificate to avoid ambiguous
same-subject trust anchors.

Connector startup calls the production installer CLI and `createConnectorCore()`
with no `CoreOptions` override. Only systemd execution is substituted by owned
foreground processes. An observer captures the selected `HostedE2ERuntime` and
forwards startup unchanged. Another observer forwards the production WSS
`receive()` unchanged and counts consumed reservation receipts. Neither changes
transport scheduling, clocks, receipt classification or budgets.

Stock Hermes runs its unchanged relay adapter with a deterministic scripted
engine. Enrollment invokes stock `cmd_gateway_enroll` through an owned executable
shim, preserving real identity resolution, one-use token handling, HTTP enrollment
and credential writes. The adapter waits for enrollment to finish its writes.
This does not qualify a full model/GatewayRunner; the supplied interpreter lacks
its unrelated `rich` CLI dependency.

Account authentication uses a loopback identity provider; the real relay verifier,
boot admission, grants, allocation, directory and Durable Object mailbox execute
under Wrangler. There is no private provisioning/prepairing bypass. The Guest
case uses the production `BootAdmission` and partition `DeviceKeyStore`
without an account token. It requires successful device proofs and zero calls to
the loopback identity provider. Guest retains a separate world in serial mode.

The outer Worker observes actual WSS connections, receipts, reservations and blob
HTTP operations. Rejection corrupts one wire signature so the real relay returns
`invalid_envelope`; it fabricates no receipt. Reconnect closes the actual socket
after a real fetch batch. The media-echo engine republishes the original durable
user event through the observed production runtime. Rename uses the same real
repository transaction as the UI. Pending-send preparation persists the real
claim and sealed journal request without publishing, then closes and reopens
the database before `start()` alone must deliver and settle it.

Observers use one HTTP connection per snapshot, avoiding stale idle observer
sockets without changing the production clients' connection or time budgets.

## Sensitivity

Run serially while no other check uses this checkout's production source:

```bash
python3 test/cross_stack/sensitivity.py wake
python3 test/cross_stack/sensitivity.py wake-budget
python3 test/cross_stack/sensitivity.py epoch
python3 test/cross_stack/sensitivity.py receipts
python3 test/cross_stack/sensitivity.py inbound
python3 test/cross_stack/sensitivity.py rejection
python3 test/cross_stack/sensitivity.py restart
```

Each command checks its production file is clean, temporarily regresses one
seam, requires its strict case to fail for the intended observation, restores
original bytes in `finally`, proves `git diff --exit-code -- <file>` is empty,
and requires the restored case to pass. Evidence lives under the checkout's
private scratch parent. No production edit is retained.

Receipt suppression starts at the observed stream boundary, preserving normal
startup polling; its proof requires more than 128 stored receipts and the real
`hosted_reconnect_limit_exceeded` code. Rejection disables
`MailboxRejection.read` at its transport call site. Restart disables inactive
text-reply settlement: the proof requires the durable orphan, successful startup
activation and a missing orphan settlement, rather than accepting a timeout or
an unrelated startup failure.


The wake sensitivity uses only the localhost Worker snapshot: it answers the
optional subscription with `unknown_operation`, exercising unchanged 15-second
production fallback on the same socket. The red case completes the three phase
probes, then fails immediately on a measured burst entry that violates the
latency bound. A timeout or missing entry is not sensitivity evidence. The green case restores the normal fixture.
No production source is temporarily edited; a before/after `git diff --binary`
comparison proves the existing implementation diff is unchanged. Other
sensitivity modes retain their original clean-source requirement.


The `wake-budget` sensitivity leaves `mailbox_wake_v1` negotiated and wraps only
the test caller's pump callbacks to force the default 4/128/32 profile. The real
transport still performs admission, persisted accounting, crypto, leases and
backoff. No production source, clock or poll interval is changed. All ten burst
requests must have individual publication/fetch/stock-entry receipts in a passing
run. The control stops at the first measured entry violating the same 2-second
bound, rather than waiting through ten old-profile windows. The restored run
must pass with `connected_connector`. Profile switches never reset the shared
budget. A missing receipt or timeout cannot qualify this control.

The ten-request burst starts after observing a naturally available fixed window,
separately from the three phase probes. The observer only reads the real saved
monotonic remainder; it never clears counters, refills state or changes time.
There is no quota wait between burst requests. The next request is queued after
the previous stock handler entry, and all ten echoed replies are checked after
the burst. Receipts report the selected profile and total burst duration too.

## Wake failure evidence

`H_wake_latency` prints one `HOSTED WAKE` summary on success (maximum and
median burst latency). On failure it appends a numeric allowlisted block after
all other output, so the side lane's 12,000-character failure tail retains it.
The block is at most 19 lines and under 8 KiB: phase, three phase probes, up to
ten completed burst entries, pre-request budget observations, the observation
after a slow burst entry, and host samples. The complete receipt remains in
`result.json`. Unknown fields and nonnumeric values are discarded; phase names
use a closed grammar. No raw messages, child output or URLs enter this block.

`publishMs` is the existing outer relay ingress timestamp, not Dart queue time.
The private Worker snapshot adds `acceptedMs` at the existing real `stored`
receipt hook (receipt arrival, not the relay's internal commit instant). The
reported split uses this acceptance observation, the existing fetch start and
completion timestamps, and the stock engine-entry timestamp. Fetch start is
clamped to publication for overlapping fetches, as before. Acceptance-to-fetch
and completion-to-entry differences can be negative because observations on
separate sockets may overlap; they are not sequential CPU timings. No app queue
to relay ingress stage is claimed. Missing measurements are omitted.

The pre-request budget snapshot reuses the existing `/wake-observation` read
before queueing, hence before relay `publishMs`. No new await occurs between
publication and engine entry. The post-slow observation happens after the entry
and before the unchanged `< 2000` assertion. The added Worker hook is a
synchronous clock read; it neither waits nor changes scheduling or budgets.

Dart writes a clock marker at scenario start and immediately when a slow burst
entry is recognized (or on entry to the failure catch). The existing 100 ms
harness receipt poll samples `os.getloadavg()` once per marker and counts live
owned process-group/session members, including descendants, excluding zombies.
`observedAfterMs` exposes the sampling lag; this is an observation at failure,
not a claim that the host was sampled at the exact engine-entry instant.
Dart brackets each marker write with its clock; the harness reads the kernel
mtime in its own wall-clock domain. `dartMinusHarnessMinMs` and `MaxMs` estimate an interval for
the clock offset during that write, including millisecond rounding and write
time, without counting receipt polling delay as drift. Kernel filesystem mtime
can use a coarse clock, so these are offset estimates, not strict submillisecond
clock bounds. Start/failure estimates
allow clock movement to be distinguished from latency. The marker writes occur
outside the measured publish-to-entry intervals.

For a slow-entry proof without editing production code or invoking Git, set the
existing `CROSS_STACK_WAKE_DISABLED=1` fixture control and run the selected
hosted case. Validate the resulting receipt with
`sensitivity.wake_control_qualified('wake', result, exit_code)`; a timeout or
missing engine entry is not a qualifying failure. The ordinary sensitivity CLI
also checks Git diffs, so use the direct control when Git is outside lane scope.
