# OpenClaw compatibility

Qualification target: local image `localhost/openclaw:2026.10.5`, package
`openclaw@2026.10.5`. The installed package's docs and `dist/*.mjs` are the
release authority. All seven live checks passed on 2026-10-21.
This note supersedes the source-only assumptions in `openclaw-mapping.md`.

Prerequisite: OpenClaw **2026.10.5** requires Node **`>=24.16 <25` or `>=26.1`**
on the Gateway host. Check `node --version` before installing or starting it.

Pinned source under `/usr/local/lib/node_modules/openclaw/` in that image:

- `dist/sessions-C1mmMImW.mjs`: frame and handshake schemas.
- `dist/sessions-create-DvBTTACa.mjs`: the create reply.
- `dist/exec-approval-DbnOAIQO.mjs`: pending approvals and decisions.
- `dist/user-turn-transcript.metadata-DkpposQT.mjs`,
  `dist/session-transcript-entry-message-DkvHXhP9.mjs` and
  `dist/transcript-events-n_8NCnSS.mjs`: history and run identity.
- `dist/run-delivery.runtime-Cl1v6j4U.mjs`: saved cron results.
- `dist/chat-attachment-policy-B0H4omOp.mjs` and `dist/src-yRoHchex.mjs`:
  attachment limits, artifact expiry, and cron request fields.

| Gateway | Operator wire protocol | Status |
| --- | --- | --- |
| 2026.10.5 | 4 | **Verified**: pairing, lost receipt/reconnect, history catch-up, approval, artifact, abort, cron |
| Older v3 releases, including 2026.3.8 | 3 | Unverified; rejected by this v4-only adapter |
| Other v4 releases | 4 | Unverified; equal protocol numbers do not prove RPC compatibility |

## Release fields

| Operation | Exact release fields |
| --- | --- |
| Challenge | `connect.challenge` with `nonce`, `ts`; use `ts` as `device.signedAt` |
| Event frame | `{type:"event",event,payload?,seq?,stateVersion?,recipientProfileId?}`; payload is optional in the outer frame |
| Starting Gateway | Connect can return `error.code:"UNAVAILABLE", retryable:true, retryAfterMs:500, details:{reason:...}` before readiness; retry connection only |
| Connect | `minProtocol:4`, `maxProtocol:4`, `client.id:"gateway-client"`, `client.mode:"backend"`, `role:"operator"` |
| Device proof | Ed25519; raw public key base64url; device ID is SHA-256 of the raw key; signature payload v3 is separate from wire protocol v4 |
| Grants | `operator.read`, `operator.write`, `operator.approvals`; pairing/admin remain owner actions |
| Pairing | `error.details.code:"PAIRING_REQUIRED"`, `error.details.requestId`; owner approves with `openclaw devices approve <requestId>` |
| Reconnect credential | `hello-ok.auth.deviceToken` saved privately, sent as `auth.deviceToken` |
| Session list | `{sessions:[{key,sessionId,agentId?,label?,...}],...}` |
| Create | Request `sessions.create`; response `{ok:true,key,sessionId,entry,resolved,...}`; there is no `session` wrapper |
| Subscribe | `sessions.subscribe {}` and `sessions.messages.subscribe {key,agentId?}`; newly created conversations are also subscribed |
| Send | `chat.send {sessionKey,agentId?,message,idempotencyKey}`; admission reply `{runId,status:"started"}` |
| Chat | `chat` payload `runId,sessionKey,seq,state`; `deltaText` appends, `replace:true` replaces; `message` is a full snapshot |
| History | `chat.history {sessionKey,agentId?,offset?,cursor?,limit?}`; response `messages,hasMore,nextOffset?,deltaCursor?`; offset and cursor cannot be combined; `sessionId` requires `messageId` and is omitted from ordinary pages |
| Stored message identity | `message.__openclaw.id`, `.runId`, `.idempotencyKey`, `.seq`; user idempotency is `<chat.send key>:user`; strip the suffix for the original phone ID |
| Pending approvals | `exec.approval.list {}` returns an array directly, without an `approvals` wrapper |
| Approval request | `exec.approval.requested` payload `{id,request:{sessionKey,command,allowedDecisions,...},expiresAtMs,...}` |
| Answer | `exec.approval.resolve {id,decision:"allow-once"}`; phone action uses the adapter's prompt IDs |
| Stop | `chat.abort {sessionKey,agentId?,runId}`; response includes `aborted`; `chat.history.sessionInfo.activeRunIds` and `.inFlightRun.runId` show active work before Stop and its absence afterward |
| Artifact list | `artifacts.list {sessionKey,agentId?,type:"image",limit?}`; response `artifacts` with `id` and `download.mode`; paging requires `type:"image"` |
| Download | `artifacts.download {artifactId,sessionKey,agentId?,runId?}`; `{artifact,encoding:"base64",data}` or `{artifact,url,expiresAt}` |
| Ticket expiry and URL | `expiresAt` is an ISO date string; managed media can return `/api/chat/media/outgoing/...?...`; resolve against the Gateway HTTP origin and preserve its proxy prefix |
| Upload limits | `hello-ok.policy.attachments.maxBytes`, `.maxImageBytes`; enforce these plus the adapter limits and encoded frame limit |
| Scheduled delivery | Owner creates `cron.add` with `sessionKey`, `sessionTarget:"current"`, `delivery:{mode:"announce"}`; `session.message` and history carry the reply |
| Saved scheduled result | `message.openclawAutomation:{kind:"cron",jobId,runId}` identifies its job even after every cron event was missed |

The full open message body remains in private history/run state. Tool/system
history rows do not become empty chat messages. One exception is deliberate:
the exec tool's `approval-request-failed` result becomes one quiet row in the
chat, after the approval card ([A failed approval request](#a-failed-approval-request)).
Unknown blocks are not inserted into the frozen phone protocol.

## Recovery and limits

A lost send receipt is **unknown**, even if the Gateway accepted the run. The
adapter never blindly resends it. History's `__openclaw.idempotencyKey` maps the
saved user row back to the phone's original message ID. `__openclaw.runId` maps
the final assistant row back to its streamed row. Repeated catch-up does not
create extra rows. This is a local, live proof; it does not promise recovery
from lost Gateway storage or a general durable event replay stream.

The connector compacts its private OpenClaw journal after SQLite proves a
contiguous prefix through committed imports, existing receipts, or conversation
tombstones. The watermark records the last prefix checkpoint that pruned rows.
Compaction keeps the newest imported delivery of each message and every pending
delivery. Kept imported deliveries are saved with an empty `displayText`, so
their text is stored once, in the event. The version 1 file stores dense
positions and sparse offsets so 0.3.13 can append during a downgrade and an upgrade can recover the original order and
event IDs. Live finals can still commit to SQLite while the journal retries a
failed replacement or directory sync. If Gateway history regenerates a final
after restart with the same text and metadata as the current final, the connector
aliases its receipt when that final already queued an answer envelope. Each
delivery is offered after its commit, and compaction runs afterward. A failed
checkpoint leaves committed deliveries available for publication and retry.
A crash before a delta snapshot is renamed can leave the last few
characters missing until the Gateway supplies the full answer. A suffix-only
final can make that gap permanent. A delta whose snapshot finished writing
survives a restart even with empty Gateway history.

Approval claims are saved before sending. Duplicate phone answers reuse the
claim; a timeout remains unknown. Only choices offered by the Gateway can be
selected. The test approves one exact local command and checks its file counter.

Inline artifact bytes are decoded and bounded. URL tickets are handed to the
private media owner; the adapter does not fetch arbitrary URLs. HTTPS is
required except for the configured loopback Gateway's exact HTTP origin.
Relative `/api/` routes retain the configured proxy prefix. Cross-origin HTTP,
network-path references, credentials, fragments and escaping paths are refused.
Malformed URLs produce a fixed error code; native URL errors expose tickets.
The live proof fetches the Gateway's managed PNG ticket and checks exact bytes.
Inline base64 and unsafe/expired ticket cases also have deterministic fixtures.

Older v3 releases, plugin approvals, phone-node tools and executable widget
rendering are outside the live qualification.

## App event mapping

The adapter uses the binding's existing root channel. An app-created chat keeps
its requested conversation ID when `sessions.create` returns. Imported sessions
each get a stable conversation; a reset changes the transcript generation, not
the conversation address. Labels and derived display names update that chat.
Clearing a title sends `label:null` rather than inventing an empty title.

| Gateway data | Existing app event |
| --- | --- |
| User history / admitted send | `message_created`, `app_to_hermes`, silent |
| First assistant chunk | `message_created`, `hermes_to_app`, Markdown, silent |
| Later chunk / full snapshot | `message_edited` with the same message ID |
| Final reply | Existing delivery `notify_class:final` → E2E `answer` |
| Error / abort | Same interrupted-stream marker as Hermes; fixed error/abort log codes |
| Exec approval | Ordinary approval prompt; `needs_input` → E2E `attention` |
| Exec `approval-request-failed` result | Card edit with the same body, `response_window_closed`; then one `message_created`, `hermes_to_app`, plain text, silent |
| Image/audio/video/attachment display block | Ordinary private media event and E2E media manifest |
| Markdown / fenced `ui` blocks | Existing rich text; shared Hermes preview processing |
| Model thinking / tool arguments | Private raw snapshot only; never chat text |
| Unknown display block / widget | Private raw snapshot; `openclaw_rich_unmapped` log code |

`openclawDisplayContent` takes priority over model-facing `content`. Known media
blocks support inline bytes, `input_image` data URLs, voice-note attachments,
artifact IDs, and managed `/api/` URLs on the exact Gateway origin. Saved managed
URLs are resolved through `artifacts.download` to renew their private ticket.
Inline media is bounded and hashed. The core's existing media
owner stores the file and chooses a device with private-media support; the
existing E2E outbound hook creates its encrypted manifest. A media event is
silent because its parent final reply already wakes the phone. Repeated history
imports reuse the media event and file. Before a capable phone exists, media
stays pending with a fixed log code; binding sync retries when one appears.
Unicode filenames stay in private descriptors rather than Latin-1 HTTP headers.

The secure approval review retains the exact Gateway approval ID, request,
command context and offered decisions. The E2E transport owns its prompt
version and owner check. Nothing adds an OpenClaw key to the frozen app event
schema. Operational logs contain fixed codes, counts and error-type codes;
neither command text nor URLs enter those logs.

### Messages the app cannot represent

One message never blocks anything else. App event limits apply (text up to
10,000 characters, a prompt body up to 4,096, an ID up to 200):

- **Long answer.** A live answer that grows past the limit stays at its last
  text that fits. It has no marker, and that final sends no push. The run still
  ends: working clears, approvals settle, deferred title or model changes are
  sent, attachments arrive, and Stop succeeds. The log has
  `openclaw_message_unrepresentable` once per run, with the reason
  `openclaw_app_event_unrepresentable`.
- **History.** Recovery skips a message whose text or media the app cannot
  take (`openclaw_history_message_skipped` plus the reason). The run is still
  closed. Later messages, other chats, pending approvals and the history cursor
  continue. A skip is final and recorded, so a later full read neither logs nor
  settles that message again. RPC, page and unknown-outcome errors still abort
  recovery and keep the cursor.
  - A remote idempotency key over 200 characters is not a phone ID. That row
    uses its history ID and shows in full.
  - **A user row over 4,096 characters** (typed in OpenClaw's own UI or
    another channel) is skipped: the app admits at most 4,096 in a user row
    and would fail the whole page. The phone shows nothing in its place, with
    no marker; an agent row may still be up to 10,000.
  - An expired media ticket (`openclaw_artifact_expired`) depends on the clock,
    not the message, so it aborts and a later read retries it.
- **Conversation faults are never message-local.** A conversation the app
  cannot represent fails `openclaw_conversation_unrepresentable`, which aborts
  and keeps the cursor, so no message of that chat is skipped. The sources are
  bounded instead: a session label is cut to 120 well-formed characters (a lone
  surrogate becomes U+FFFD) and an empty one is no title; a cron job ID over 200
  characters becomes a stable `oc-job-<sha256>` (`openclaw_cron_job_id_bounded`).
- **Approval.** A command that does not fit a prompt body (over 4,096
  characters, a lone surrogate, or empty) is never shortened into something
  approvable. Only the command decides this; any other refusal throws and the
  card is retried on the next replay. The card shows, in plain text:
  "This request is too long to answer here. Answer it in OpenClaw.", the
  command's first 1,000 characters (cut at a character boundary) ending in "…",
  "N more characters are not shown." (with thousands separators; left out when
  nothing is hidden), "You can't answer this here. Answer it in OpenClaw." and
  "It waits there until it is answered or expires." The preview's budget is
  measured from that note, so the body always fits 4,096 characters and 10,000
  UTF-16 units. The card stays closed, and the connector refuses every answer
  to it in every state, with no RPC. Like every card, it keeps that body
  through expiry, an OpenClaw decision, a failed request and a repeat release
  ([A failed approval request](#a-failed-approval-request)). Such a card logs
  `openclaw_approval_unrepresentable` once.
  - **Downgrade:** connector 0.3.11 ignores `Approval.unrepresentable`; its
    answer guard is only `state !== "open"`. After a rollback, a crafted or
    replayed `answer_prompt` on such an approval that is still open in saved
    state would reach the resolve RPC. The app's closed card prevents this in
    normal use, but E2E `PromptApprovals.accept` does not check prompt state.
    Do not roll back below this release while such an approval is pending, or
    clear it in OpenClaw first.
- **No empty text.** The app refuses empty text, and that would fail its whole
  page. Instead, a Stop before the first token, a pre-token error, a media-only
  reply or a `replace` to empty text sends no text row. The run still ends
  (`openclaw_empty_text_skipped`).

### A failed approval request

OpenClaw can fail an approval's request after the card was shown. The exec tool
then returns `Exec denied (gateway id=…, approval-request-failed): …`.

- **The card's body never changes after it is first shown**, for every card.
  Each edit reuses the body that was shown; only the state and the selected
  option change. The app refuses an edit that changes a prompt's body, and on
  E2E a changed body is a changed review with a new prompt version, so a tap
  on the phone's card would fail as outdated.
- The card closes (`response_window_closed`). The recorded choice stays
  selected. Only an unanswered card had live buttons; an answered card kept
  its footer "An answer was received.". When Deny was selected, the footer
  reads "Permission denied".
- **The Gateway's denial text becomes one quiet row in the chat**, word for
  word, with its gateway id. The row is a new message at the end of the chat,
  not next to the card. Its ID is `messageId("approval-denial", <approval id>)`.
  It is silent, because the card's own push already reached the person. It is
  shown once: a refresh, a restart or a refused tap does not add another. A
  hidden approval or a deleted chat gets no row. When a repeat (B) fails while
  it stands in for the card the person answered (A), B's text, with B's gateway
  ID, is the row for A's card.
- This is a deliberate exception to "tool rows stay off the phone". Without
  it, the person never learns why a request they saw did not run.
- **Unknown outcome:** when the automatic resolve of a repeat has an unknown
  outcome, the repeat may have run. A's card closes with no row, because
  "denied" could be false.
- **Length:** a denial text over the row limit (10,000 characters or UTF-16
  units, 32 KiB) is cut at a character boundary and ends in "…"
  (`openclaw_approval_denial_shortened`). It is an error message, not a
  command, so the cut cannot approve anything unseen. A lone surrogate becomes
  U+FFFD. If the app event is still refused, the card stays closed and
  `openclaw_approval_denial_unrepresentable` is logged once. Logs never
  contain the text.
- **Cards from connectors 0.2.19 to 0.3.11 are not healed.** Those connectors
  put the denial text into the card itself. The app refused that edit and
  still shows the command with live buttons; a tap fails closed with
  `prompt_outdated`, so nothing runs. Their E2E review version was
  re-randomized, so no later edit is accepted for them either. This connector
  keeps the saved body for such a card and adds no row. One side effect is
  true and harmless: a 0.3.11 card that holds B's text can still get a row with
  A's text.

`connector pair` already uses the backend-neutral private console socket.
Tests in `test/openclaw/engines.test.ts` exercise the real console provider with
both binding kinds, and open actual E2E output for streams, final replies,
approval review and media manifests.

## One-command hosted installation

The app's existing installer command detects OpenClaw automatically. See
[install.md](install.md#hermes-or-openclaw-with-the-apps-command) for detection,
`--engine`, `--openclaw-url`, `--openclaw-token-file`, config precedence and the
private systemd `openclaw.env` file. The default config is
`~/.openclaw/openclaw.json`; Gateway settings are `gateway.port` (default 18789)
and `gateway.auth.{mode,token,password}`.

Hosted setup creates the OpenClaw binding under the app-reserved binding ID.
E2E pairing completes independently of Gateway readiness and device approval;
there is no Hermes enrollment or Hermes dependency on an OpenClaw-only host.
The regular engine manager discovers the binding from the store. Secure sends
and mutations use the existing secure acceptance, witness and dispatch guards.

After app pairing on an OpenClaw host, the installer waits up to about 20 seconds
for this installation's reserved binding to report its Gateway request ID. If
`openclaw` is on PATH, it runs `openclaw devices approve <requestId>` once for
that exact ID. It never lists or approves other pending devices and never
retries approval. A successful invocation prints “Approved this connector in
OpenClaw.” If the CLI is missing or approval fails, it prints the exact command
for the owner; the app shows the same command. If no unique request arrives
before the wait expires, run `unbound-connector status` again.

Both `status` and `doctor` print the exact approval command for pending bindings.
The install approval line in `status` is restricted to the binding reserved in
this installation's hosted config, so another binding cannot supply the ID.
Request IDs appear only in private local owner output and encrypted app metadata,
never in operational logs or telemetry. Doctor also reports Gateway TCP
reachability and whether auth is configured. A reachable TCP socket alone does
not establish protocol readiness or owner approval.

## Run the proof

Use already installed Bun, Podman and the local image. No image is pulled or
built:

```bash
cd connector
bun run typecheck
bun test --concurrency=2
UNBOUND_OPENCLAW_LIVE=1 bun test --concurrency=2 test/openclaw-live/live.test.ts
```

The live test is skipped by default. It starts a unique `p8map-*` container
with `--pull=never --network=none`, no host workspace mount, and no published
container ports. A loopback-only WebSocket bridge travels over `podman exec`
stdio. Its model broker allows only OpenRouter's `/api/v1/chat/completions`,
`openai/gpt-4o-mini`, no redirects, and at most 50 calls per run. All other
container network access is absent. The agent has only `exec`, `read`, `write`;
exec requires approval, and elevated execution is disabled.

The bridge uses the image's already installed `ws` package and a fixed
`Origin: http://p8live.local`, explicitly allowed in the test config.
This disables the release's shared-secret local-backend pairing exemption.
Otherwise a loopback backend can connect without creating a paired device,
even with `gateway.nodes.pairing.autoApproveLocal:false`. The CLI owner still
connects locally. The sidecar must receive manual approval and then reconnect
with its issued device token. No external request to that origin is made.
Approval policy uses `tools.exec.mode:"ask"`; do not create the legacy
`~/.openclaw/exec-approvals.json` on this release, which requires migration.

The current live harness uses scripted loopback model replies and needs no
OpenRouter credential. Tools that call OpenRouter read `OPENROUTER_API_KEY`
from the environment. Give that process your own key, for
example from the repository root:

```bash
dart run tool/icon_classifier/generate.dart --allow-openrouter
```

The command reads the key only from its environment.

The key must never be written into test config, logs or the repository, or
mounted into the container. The test deletes its private adapter state and
forcibly removes its container in `finally`.

The proof covers device pairing, a lost send receipt, history-only catch-up,
one approved exec, a produced PNG download and app media mapping, abort, and a
timer-driven reply. A nightly job can opt in with the same environment variable
and command above; the default suite never calls a model.

Final live result: `LIVE complete: 7 flows PASS; 5 OpenRouter calls`.
`Ran 1 test across 1 file. [70.86s]` — 1 pass, 0 fail, 27 assertions.
An earlier mapping qualification attempt timed out waiting for the scheduled
reply after six flows passed and eight model calls. Its cause is unresolved.
The next run passed all seven flows with five calls (13 total across both runs).
The harness now records fixed model HTTP outcomes, test phase, chat counts and
sanitized cron states on failure. The contract has no automatic retry and still
fails on a timeout; this result does not establish that cron timing is reliable.
Final local checks: `bun run typecheck` passed (`$ tsc --noEmit`);
`bun test --concurrency=2` reported 346 pass, 4 default live skips, 0 fail,
5008 assertions: `Ran 350 tests across 43 files. [39.92s]`.
The timer result was also verified in the creating conversation's saved history;
the test waits for that final commit, which follows the first live cron reply.
Stop was verified against an observed active run and checked again after cron
completed; there was no later successful reply from the aborted run.
Cleanup verified container removal, a closed loopback listener, bridge exit, and
removal of private sidecar test state. Bun 1.3 can keep `server.stop()` waiting
on dropped WebSocket contexts, so the harness checks that its port refuses new
connections and releases the listener reference after stopping it.
