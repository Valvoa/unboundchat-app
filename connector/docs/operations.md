# Connector operations (Phase 10 groundwork)

These are free, local building blocks. They need no Cloud account or service.
They are exported by `src/ops/index.ts`. Nothing is wired into the existing CLI
or core lifecycle yet. The `update` CLI command still shows its old help text.

## Health heartbeat

`Heartbeat` signs a fixed payload with Ed25519 every 60 seconds. The only payload
fields are `bindingId`, `sequence`, `connectorVersion`, `agentState`, and
`maintenance`. The outer envelope adds only the signature. Signing bytes are
`unbound-heartbeat-v1\n` followed by the canonical JSON built by `heartbeatBytes`.
Do not sign a whole core status response. It contains extra private details.

`HeartbeatSink` is the transport boundary. `FileHeartbeatSink` atomically replaces
one private local file. A hosted watcher or loopback sink can implement the same
interface later. There is no outbound network client in these modules.

`FileHeartbeatSequence` persists a reservation before sending. A failed send
uses its number, so a restart cannot reuse it. Use one directory **per binding**,
outside all update/restore roots. Both a queue and an exclusive file lock protect
reservations. Do not rewind the sequence when restoring data. `stop()` cancels
the clock and joins pending sends. Slow sends do not pile up clock ticks.

Feed process/platform evidence into `AgentObservation`:

| Evidence | State |
| --- | --- |
| Running, no maintenance | `up` |
| Suspended, no maintenance | `asleep` |
| Confirmed process failure, including during maintenance | `agent_failed` |
| Planned or active maintenance without a confirmed failure | `maintenance` |

A dropped socket alone is not proof of process failure. Unknown evidence is
refused. The last file is only the last observation, not proof of current health.
A watcher must use its receive time and sequence, never a connector timestamp.
No watchdog, restart policy, push, or hosted alert is implemented here.

## Signed updates

`verifyManifest` accepts an Ed25519-signed, versioned matrix of tested pairs.
`manifestBytes` defines its signing format and domain. Each pair pins the
connector and Hermes/OpenClaw versions, platform, artifact hash/length, allowed
old data formats, new data format, and unchanged delivery/dedup format.
Manifests expire, cannot be future-dated, and have a maximum seven-day lifetime.
The engine persists the highest verified revision outside restored data. It
rejects older revisions and never resolves a `latest` tag.

The trusted public key is injected locally. There is no hosted matrix client,
download, general command runner, shell, SSH access, or package install.
Artifacts in tests are plain local fixture files. `LocalSlots` treats an artifact
as opaque bytes: hash/size check, a separate slot, then a flushed atomic active
pointer. A real local runtime adapter must bind that slot to the **exact** tested
connector/agent pair; an agent version string alone installs nothing.

`SafeUpdateEngine.apply` needs explicit `ownerOptIn: true`, a tested pair ID,
a local artifact path, and a trusted local `UpdatePlan`.

1. Verify the manifest, local platform, data compatibility, free disk space,
   and maintenance rights for every profile sharing the process.
2. Drain, close databases, and take a verified encrypted rollback snapshot.
3. Install a separate slot and atomically switch the active pointer.
4. Start under maintenance admission. Check handshake, profile routing, media,
   and durable delivery. Open normal admission only after all four pass.
5. On failure, stop and join writers first. Restore old data, preserve the newest
   delivery/dedup files, switch back to the old slot, start, then resume.

`UpdateRuntime` is a fixed local action interface. Its hooks must implement real
admission, drain, process start/stop, and probes. They must not interpret manifest
fields as commands. A timeout returns `unknown`, not `failed`. Rollback after an
unknown result still needs a joined stop; an unresolved writer blocks recovery.
No Promise race may abandon a running migration or probe.

### Why delivery files do not rewind

`UpdatePlan.safetyFiles` must include the complete `connector/delivery.sqlite`
and each agent home's durable action/dedup ledger. New receipts, queued work,
ACK cursors, and action IDs must survive a failed update. Restoring a snapshot
cannot undo an email or another action already sent.

The engine carries those **latest closed files** into the restored old tree.
The matrix must keep their format compatible with the old binary. Updates that
change that format are blocked. Nonempty SQLite WAL or rollback journals are
refused after drain/stop. The adapter must prove the database is closed; a file
check alone cannot prove that. If an agent cannot supply a compatible durable
dedup ledger, do not enable safe updates for it.

Keep the ops journal, slots, heartbeat sequence, and local backup store separate
from connector state and agent homes. Preflight checks the involved disks with a
conservative staging/encryption reserve. Local roots must not overlap or contain
links, special files, or files hard-linked elsewhere.

### Interrupted updates

The private `update.json` journal records the old slot, snapshot, and root swap
paths before mutation. `recover()` runs before normal startup and completes a
rollback after a partial switch or root rename. Root replacement uses a flushed
journal and same-filesystem renames; a multi-root replacement is not one atomic
filesystem operation. Admission stays closed until all roots match the old slot.
Snapshots and prior trees are retained for owner cleanup, including on errors.
Never delete the last good backup to make room for a new one.

A live lock blocks a second updater. A hard-killed process leaves `update.lock`;
the operator must prove that updater and its writers have stopped before removing
that lock and calling `recover()`. Locks are not stolen based on elapsed time.
The same rule applies to a leftover heartbeat `sequence.lock`. This is a
fail-closed local recovery tool, not a qualified unattended OS updater.

## Encrypted snapshots and clean restore

`LocalSnapshots.capture(scope, boundary)` requires `SnapshotBoundary.withPaused`.
The boundary must pause both connector and configured agent-home writers, join
pending work, and close/checkpoint their databases until the callback settles.
Merely setting a boolean is not a consistent snapshot.

Use one binding per **portable** snapshot. `connectorState` must be a prepared,
profile-only export with no connector/device identity credentials. Do not pass
the shared core DB: it contains binding secrets and other profiles. The core
lane must supply that export and the real pause boundary. Agent homes come from
trusted per-binding local configuration. Maintainer rights do not grant access
to another profile's portable backup. Multi-profile snapshots are only for
local rollback under rights covering all affected profiles.

The archive streams bounded chunks and includes an encrypted header, directory
entries, file lengths/hashes, and a final count/byte receipt. It rejects traversal,
links, duplicate paths, oversized input, missing endings, and changed file sizes.
`BackupCipher` encrypts before `BackupStore.put` sees bytes. `LocalBackupStore`
uses random object IDs, private files, a byte limit, and a final atomic publish.
It never prunes an earlier backup. Capture re-reads and verifies the committed
object before returning its `SnapshotInfo` receipt. Keep that receipt privately.

`TestBackupCipher` is **TEST ONLY**. It uses authenticated AES-256-GCM chunks,
a random archive nonce prefix, sequence-bound authentication, and a mandatory
authenticated end marker. It is a symmetric test format, **not** the Phase 2 owner-key
backup envelope. Inject an ephemeral test key; do not use it for real backups.
The production cipher must generate a fresh data key, wrap it to the profile
owner's Phase 2 backup public key, and keep the private owner key off the
connector. R2 can later implement `BackupStore`; it adds no decryption rights.

`restore(info, target)` requires an absent target under an existing trusted
parent. It authenticates/decrypts into private staging, verifies binding, format,
roots, lengths, hashes, limits and completion, flushes it, then publishes it.
A failure removes staging and leaves the target absent. The caller selects an
accepted `dataFormat` in the receipt and must serialize access to the parent.
Output has `connector/` and one directory per configured agent-home ID. The
runtime maps those directories to new configured paths only after verification.
New-server trust and credential re-pairing still belong to Phase 2; portable
restore must never activate cloned connector/device credentials.

The modules emit only a fixed `OpsEvent` code. They never log raw errors, paths,
file contents, keys, profile names, or child process output.

## Core/CLI handoff

No existing core/CLI file was changed. Exact diffs to existing files: **none**.

The integration lane must supply the process evidence, owner opt-in and trusted
manifest key, profile export, all-profile maintenance proof, pause/drain/start/stop
hooks, real post-checks, complete compatible safety-file list, and the Phase 2
cipher. Then wire lifecycle calls into serve/update/backup commands. Do not treat
`RunningConnector.stop()` alone as an agent drain: it does not stop agent-home
writers or implement the maintenance admission policy.

Tests use local files, real SQLite delivery-store state, fake runtime actions,
and ephemeral keys. They do not qualify actual Hermes/OpenClaw process updates,
power-loss recovery, Windows directory flushing, a hosted watcher, or R2.

Run from `connector/` with the required machine guard before each test command:

```bash
bunx tsc --noEmit
bun test test/ops --concurrency=2
bun test --concurrency=2
```

## Long Hermes answers

A non-streamed stock Hermes answer longer than one event (10,000 UTF-16 units)
is split into consecutive bubbles of about 4,096 units with one notification
(`src/core/long-text.ts`; an overview is on the architecture page,
"Chats with an agent on your computer"). The limits, and what the
`logs` command shows for each:

| Answer | Outcome | Ops log |
| --- | --- | --- |
| ≤ 10,000 units | one bubble | `hermes_action_committed` |
| 10,001–120,000 units, ≤ 64 parts | N bubbles, one notification | `hermes_long_text_split` (count = N) |
| over 120,000 units or 64 parts | `invalid_content`; stock shows its plain-text fallback (first 3,500 characters) | `hermes_long_text_rejected` (count = units), `hermes_action_rejected` |
| stock frame over 1 MiB (about 174,700 non-Latin characters, 87,000 emoji or 1.04 M ASCII characters) | the Hermes socket is closed before any handler runs; nothing arrives for that answer | `hermes_socket_closed_oversize` (count = 1006) |
| over 4 MiB of frames queued on one socket | socket closed with 1008; the frames already queued still run and each fails `hello_required`; stock fails the frames in flight and redelivers those answers at +30 s with "♻️ Recovered reply" (a second copy of one that had already committed) | `hermes_socket_queue_overflow`, `hermes_socket_closed` (count = 1008), `hermes_frame_rejected` per queued frame |

Stock escapes every non-ASCII UTF-16 unit as six bytes, so the 1 MiB frame
limit is reached at about 174,700 units of non-Latin text: between 120,000
units and that point the answer is refused visibly, above it nothing arrives.
The oversize code needs both close code 1006 and uWS's "too big" reason; a
peer cannot send 1006, so it cannot claim the limit with its own reason.

Every Hermes socket close logs `hermes_socket_closed` with its close code.
An `edit` of a split answer is refused (`hermes_split_edit_rejected`); stock
edits only streamed messages, which are never split. A long send held for
crash recovery admits the event slots of all its parts, after those of the
output already held, so a hold that succeeds has its event slots at the
flush (unless other conversations fill the store first). Bytes are admitted
for that one answer alone, so the flush can still be refused for space. A
refusal raised while held output is flushed is logged after the flush rolls
back.

Whitespace after the last visible character of a split answer is dropped. A
long answer (more than 10,000 units) that is only whitespace, or holds a
whitespace run longer than one event that no line or word cut can drop (at
its very start, or a run of non-breaking spaces), has no representable part
and is refused (`invalid_content`).

If queueing the parts fails after the answer has committed (another process
holds the database past its 5 s lock wait, or the disk is full), the action
still succeeds and `transport_publish_failed` is logged: outbound replay
delivers every part once the lock clears or space frees, on replay's next
30 s pass or at the next start, and stock neither shows
its fallback nor resends the answer.
