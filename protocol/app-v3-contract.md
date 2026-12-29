> Phase 1 input snapshot with normative Phase 2 E2E amendments below.
> Source: `docs/hermes/app-protocol-v3.md`; the Phase 6 snapshot reconciliation
> adds the unconfirmed-delete and non-empty-rename rules without changing E2E bytes.
> Only the shapes and conversation semantics apply inside E2E. The old
> plaintext HTTP routes and preview credentials MUST NOT be used for E2E.

# Hermes app protocol v3 — Phase 1 frozen contract

This file freezes the Phase 1 contract. It does not enable v3 in the running app
or relay. URLs stay under `/v1/relay/`. The connector protocol and metadata
versions are separate from app `protocolVersion:3`.

## Identity

| Term | Meaning |
| --- | --- |
| `gatewayId` | Enrolled engine: one server plus Hermes profile; `gw-…`, not a UUID. |
| `channelId` | Physical root transport channel UUID. |
| `conversationId` | Stable relay conversation UUID; also `thread_id` for new threads. |
| `threadId` | Exact Hermes thread ID, null for a legacy root. |
| `legacyChannelId` | Migrated physical channel, otherwise null. |
| `storageScopeId` | Internal conversation/history identity; never proof of access. |

A conversation denotes a Hermes **route**, not its rotating internal session ID.
Existing roots retain their exact dm/group route. Existing children retain their
root and old child thread ID. Both migrate with `conversationId=legacyChannelId`.
New threads have `threadId=conversationId` and `legacyChannelId=null`.
Origins: `legacy`, `user`, `agent_thread`, `cron`. Lifecycle: `active`, `deleted`.
Every descriptor key is required, even when its value is null. A tombstone has
`title:null`, `jobId:null`; identity, times, origin and revision remain.

## Wire shapes

The following TypeScript ledger is normative. Phase 2 requires promptVersion
on prompt snapshots, answers and answer receipts. This is an E2E amendment,
not a claim that the frozen Phase 1 implementation already emits that field. `?` after a key means optional;
`| null` means a required nullable value. All objects have exact key sets.
`number` means a nonnegative safe integer unless a field needs a positive
sequence, revision, size, count or limit. Times are relay milliseconds.
UUID fields use the existing relay UUID grammar (versions 1–5, RFC variant).
Message/target IDs remain bounded opaque strings (1–200 scalars), not UUIDs.

```ts
type ConversationAddress = {
  "channelId": string;
  "conversationId": string;
};
type ConversationDescriptor = {
  "channelId": string;
  "conversationId": string;
  "gatewayId": string;
  "threadId": string | null;
  "legacyChannelId": string | null;
  "parentConversationId": string | null;
  "title": string | null;
  "origin": "legacy" | "user" | "agent_thread" | "cron";
  "jobId": string | null;
  "lifecycle": "active" | "deleted";
  "createdAt": number;
  "updatedAt": number;
  "revision": number;
};
type SendTextAction = {
  "type": "send_text";
  "channelId": string;
  "conversationId": string;
  "clientMessageId": string;
  "text": string;
};
type SendReplyAction = {
  "type": "send_reply";
  "channelId": string;
  "conversationId": string;
  "clientMessageId": string;
  "text": string;
  "replyToMessageId": string;
};
type SendMediaAction = {
  "type": "send_media";
  "channelId": string;
  "conversationId": string;
  "clientMessageId": string;
  "mediaActionId": string;
  "mediaId": string;
  "mediaKind": "image" | "video" | "document" | "voice" | "audio";
  "caption": string;
  "replyToMessageId"?: string;
};
type StopRunAction = {
  "type": "stop_run";
  "channelId": string;
  "conversationId": string;
  "clientActionId": string;
};
type AnswerPromptAction = {
  "type": "answer_prompt";
  "channelId": string;
  "conversationId": string;
  "answerId": string;
  "promptMessageId": string;
  "promptId": string;
  "optionId": string;
  "promptVersion": string; // required hex32, immutable reviewed version
};
type MessageAccepted = {
  "protocolVersion": 3;
  "gatewayId": string;
  "channelId": string;
  "conversationId": string;
  "type": "message_accepted";
  "messageId": string;
  "bufferId": string;
  "eventId": string;
  "sequence": number;
};
type PromptAnswerAccepted = {
  "protocolVersion": 3;
  "gatewayId": string;
  "channelId": string;
  "conversationId": string;
  "type": "prompt_answer_accepted";
  "promptMessageId": string;
  "promptId": string;
  "answerId": string;
  "optionId": string;
  "state": "submitted";
  "bufferId": string;
  "eventId": string;
  "sequence": number;
  "promptVersion": string; // required hex32, immutable reviewed version
};
type StopRequested = {
  "protocolVersion": 3;
  "gatewayId": string;
  "channelId": string;
  "conversationId": string;
  "type": "stop_requested";
  "clientActionId": string;
  "state": "requested";
};
type PatchConversationRequest = {
  "channelId": string;
  "clientActionId": string;
  "expectedRevision": number;
  "title": string | null;
};
type DeleteConversationRequest = {
  "channelId": string;
  "clientActionId": string;
  "expectedRevision": number;
};
type ConversationListPage = {
  "protocolVersion": 3;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "topologyRevision": number;
  "conversations": readonly ConversationDescriptor[];
  "nextAfter": number | null;
};
type MissedConversationCount = {
  "channelId": string;
  "conversationId": string;
  "messageCount": number;
};
type HistoryGap = {
  "fromExclusive": number;
  "throughCursor": number;
  "reason": "history_unavailable";
  "countsComplete": boolean;
  "missed"?: readonly MissedConversationCount[];
};
type DurableEvent = {
  "eventId": string;
  "sequence": number;
  "createdAt": number;
  "type": "message_created" | "message_edited";
  "gatewayId": string;
  "channelId": string;
  "conversationId": string;
  "messageId": string;
  "direction": "app_to_hermes" | "hermes_to_app";
  "content": string;
  "metadata": BaseMetadata | RichMetadata | PromptMetadata | MediaMetadata;
  "conversation": ConversationDescriptor;
};
type EventPage = {
  "protocolVersion": 3;
  "kind": "events" | "empty" | "gap";
  "deviceGeneration": string;
  "events": readonly DurableEvent[];
  "gap"?: HistoryGap;
  "nextCursor": number;
};
type AckRequest = {
  "throughCursor": number;
  "mediaDispositions"?: readonly MediaDispositionInput[];
};
type AckResult = {
  "protocolVersion": 3;
  "deviceGeneration": string;
  "throughCursor": number;
  "mediaDispositions"?: readonly MediaDisposition[];
};
type MediaDisposition = {
  "eventId": string;
  "mediaId": string;
  "disposition": "saved" | "failed";
};
type MediaUploadIntent = {
  "accountGeneration": string;
  "gatewayGeneration": string;
  "deviceId": string;
  "deviceGeneration": string;
  "channelId": string;
  "conversationId": string;
  "clientMessageId": string;
  "direction": "app_to_hermes";
  "mediaKind": "image" | "video" | "document" | "voice" | "audio";
  "mime": string;
  "filename": string;
  "size": number;
  "declaredSha256": string;
};
type MediaActionStatus = {
  "protocolVersion": 3;
  "type": "media_action_status";
  "gatewayId": string;
  "mediaActionId": string;
  "mediaId": string | null;
  "state": "in_progress" | "outcome_unknown" | "cleanup_pending" | "retryable" | "ready" | "cancel_pending" | "cancelled" | "committed";
  "uploadIntent": MediaUploadIntent | null;
  "sendIntent": SendMediaAction | null;
  "verifiedSha256": string | null;
  "acceptedResult": MessageAccepted | null;
};
type TransientStatus = {
  "version": 2;
  "type": "transient_status";
  "channelId": string;
  "conversationId": string;
  "status": "typing" | "working";
  "expiresAt": number;
  // Omit when unavailable. An opaque, well-formed, nonempty string
  // of at most 200 UTF-16 code units.
  "turnId"?: string;
};
type TransientStatusClear = {
  "version": 2;
  "type": "transient_status_clear";
  "channelId": string;
  "conversationId": string;
};
type TransientStatusReset = {
  "version": 2;
  "type": "transient_status_reset";
};
type TopologyChanged = {
  "version": 2;
  "type": "topology_changed";
  "topologyRevision": number;
};
type LiveFrame = {
  "type": "live";
  "event": TransientStatus | TransientStatusClear | TransientStatusReset | TopologyChanged;
};
type DurableFrame = {
  "type": "event";
  "event": DurableEvent;
};
type DeviceRegistrationRequest = {
  "deviceId": string;
};
type DeviceRegistration = {
  "protocolVersion": 3;
  "deviceId": string;
  "createdAt": number;
  "deviceGeneration": string;
};
type CapabilityProfileRequest = {
  "deviceGeneration": string;
  "expectedRevision": number;
  "capabilities": readonly string[];
};
type CapabilityProfile = {
  "protocolVersion": 3;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "capabilities": readonly string[];
  "changed"?: boolean;
};
type ProtocolDescriptor = {
  "protocolVersion": 3;
  "capabilities": readonly string[];
  "actions": readonly string[];
  "eventTypes": readonly string[];
};
type ScopedQuery = {
  "protocolVersion": 3;
  "accept": string;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
};
type ConversationListQuery = {
  "protocolVersion": 3;
  "accept": string;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "after": number;
  "limit"?: number;
  "topologyRevision"?: number;
};
type EventsQuery = {
  "protocolVersion": 3;
  "accept": string;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "after": number;
  "limit"?: number;
};
type MediaDownloadQuery = {
  "protocolVersion": 3;
  "accept": string;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "eventId": string;
  "channelId": string;
  "conversationId": string;
};
type PreviewReadQuery = {
  "protocolVersion": 3;
  "accept": string;
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevision": number;
  "cursor": number;
  "eventId": string;
  "channelId": string;
  "conversationId": string;
};
type UploadHeaders = {
  "x-hermes-channel-id": string;
  "x-hermes-conversation-id": string;
  "x-client-message-id": string;
  "x-media-action-id": string;
  "x-media-kind": "image" | "video" | "document" | "voice" | "audio";
  "content-type": string;
  "content-length": string;
  "x-media-sha256": string;
  "x-media-filename-utf8": string;
};
type ConversationError = {
  "error": "conversation_not_found" | "conversation_deleted" | "revision_conflict" | "idempotency_conflict" | "topology_changed" | "conversation_quota_exceeded" | "conversation_identity_quota_exceeded";
};
type BaseMetadata = {
  "version": 1;
  "contentKind": "text";
  "textFormat": "plain";
};
type RichMetadata = {
  "version": 2;
  "contentKind": "text";
  "textFormat": "plain" | "markdown";
  "replyToMessageId"?: string | null;
  "reactions"?: readonly Reaction[];
};
type PromptMetadata = {
  "version": 2;
  "contentKind": "prompt";
  "textFormat": "plain";
  "prompt": PromptSnapshot;
};
type MediaMetadata = {
  "version": 3;
  "contentKind": "media";
  "textFormat": "plain";
  "media": MediaDescriptor;
  "recipient": MediaRecipient;
  "replyToMessageId"?: string | null;
  "reactions"?: readonly Reaction[];
};
type Reaction = {
  "actor": "hermes";
  "emoji": string;
};
type PromptSnapshot = {
  "version": 1;
  "body": string;
  "promptId": string;
  "kind": "approval" | "clarify";
  "options": readonly PromptOption[];
  "state": "open" | "submitted" | "acknowledged" | "response_window_closed" | "outdated" | "outcome_unknown";
  "ownerEvidence": "matching" | "unknown" | "different";
  "selectedOptionId": string | null;
  "promptVersion": string; // required hex32, immutable reviewed version
};
type PromptOption = {
  "id": string;
  "label": string;
  "style"?: "primary" | "danger";
};
type MediaDescriptor = {
  "mediaId": string;
  "kind": "image" | "video" | "document" | "voice" | "audio";
  "mime": string;
  "filename": string;
  "size": number;
  "sha256": string;
};
type MediaRecipient = {
  "deviceId": string;
  "deviceGeneration": string;
  "capabilityRevisionAtEvent": number;
  "responsibility": "fallback_only" | "media_required";
};
type MediaDispositionInput =
  | {eventId:string;mediaId:string;disposition:"saved";size:number;sha256:string}
  | {eventId:string;mediaId:string;disposition:"failed";reason:"user_declined"};
type ConversationAction = SendTextAction | SendReplyAction | SendMediaAction | StopRunAction | AnswerPromptAction;
type PatchConversationResult = ConversationDescriptor;
type DeleteConversationResult = ConversationDescriptor;
```

## Negotiation, routes and HTTP

Discovery: `GET /v1/relay/protocol?maxVersion=3&accept=<capability names>`.
Required v3 capabilities: `typed_text_actions`, `typed_text_events`,
`history_gaps`, `conversation_threads`. Optional reply, media, prompts and Stop
still require their own accepted capability. The common scoped query is:
`protocolVersion=3&accept=<names>&deviceId=<UUID>&deviceGeneration=<UUID>&capabilityRevision=<safe integer>`.
Query values are URL text; the shapes above describe parsed numeric values.
Reject duplicate/unknown query keys. The gateway stays in the URL.

All routes below are under `/v1/relay/gateways/:gatewayId`:

| Route | Query/body | Success |
| --- | --- | --- |
| `POST /actions` | ScopedQuery; ConversationAction | 201 MessageAccepted; 202 PromptAnswerAccepted or StopRequested. Receipt replay returns saved identity/result. |
| `GET /conversations` | ConversationListQuery | 200 ConversationListPage, including tombstones. |
| `PATCH /conversations/:conversationId` | ScopedQuery; PatchConversationRequest | 200 updated ConversationDescriptor. |
| `DELETE /conversations/:conversationId` | ScopedQuery; DeleteConversationRequest | 200 tombstone ConversationDescriptor; same-action replay returns saved result. |
| `GET /events` | EventsQuery | 200 EventPage, gateway-wide and unfiltered. |
| `POST /devices/:deviceId/ack` | ScopedQuery (device ID must match path); AckRequest | 200 AckResult. |
| `GET /live` (WebSocket) | ScopedQuery | LiveFrame or DurableFrame hints; paging is authoritative. |
| `POST /devices` | `protocolVersion=3&accept=<names>`; DeviceRegistrationRequest | 201 DeviceRegistration; no generation required before issuance. |
| `GET /devices/:deviceId/capability-profile` | `protocolVersion=3&accept=<names>&deviceGeneration=<UUID>` | 200 CapabilityProfile without changed. |
| `PUT /devices/:deviceId/capability-profile` | `protocolVersion=3&accept=<names>`; CapabilityProfileRequest | 200 CapabilityProfile with required changed. |
| `POST /media` | ScopedQuery, UploadHeaders, binary bytes | 201 MediaActionStatus for first upload; otherwise 200/202 by state. |
| `GET /media-actions/:mediaActionId` | ScopedQuery | 200 MediaActionStatus; 202 plus Retry-After:1 for in_progress/outcome_unknown/cleanup_pending/cancel_pending. |
| `GET /media/:mediaId` | MediaDownloadQuery | Verified binary response; event and address must match stored scope. |
| `GET /devices/:deviceId/notification-preview` | Existing HermesPreview credential; PreviewReadQuery | Existing private preview response; authenticate event/address. |

Conversation list first page: `after=0`. Default limit 50, maximum 100.
`after` and `nextAfter` are opaque nonnegative integer offsets in the frozen
snapshot, not event cursors. `nextAfter:null` means complete. Later pages must
include the returned `topologyRevision`. A snapshot race returns
`409 {"error":"topology_changed"}`: discard all partial rows and restart.
Only a complete snapshot can mark absent conversations missing. Local drafts
survive reconciliation.

PATCH/DELETE use expectedRevision and a stable clientActionId. An unknown
conversation cannot be renamed or deleted. The conversation must belong to the
supplied root. Conflicting revisions fail; actions are fingerprinted with exact
route and payload. Reusing an action ID with changed input fails.

The app creates a new Hermes conversation only together with its first
message (`createConversationWithText`), so there is no persisted empty draft to
delete. A conversation whose first message the relay has not admitted cannot be
deleted under this contract: delete returns `rejected('conversation_not_confirmed')`,
keeps the content, and never sends anything merely to create a deletable
identity. Renaming requires a non-empty title, because stock `/title` cannot
clear a title.

| Error body code | HTTP status |
| --- | --- |
| `conversation_not_found` | 404 |
| `conversation_deleted` | 410 |
| `revision_conflict` | 409 |
| `idempotency_conflict` | 409 |
| `topology_changed` | 409 |
| `conversation_quota_exceeded` | 429 |
| `conversation_identity_quota_exceeded` | 429 |

Every new error body is exactly `{error:<code>}`. Existing auth, lifecycle,
capability, malformed request and media errors retain their current codes and
statuses: 400 malformed query/JSON where already used; 401 unauthenticated;
403 denied/stale authority; 404 unknown route/gateway; 405 wrong method;
406 unsupported negotiation; 413 payload too large; 415 unsupported media;
422 invalid shape/value; 429 rate/quota; 503 temporarily unavailable.
Errors and telemetry carry codes/counts only, never content.

## Admission and route authority

Drafts get a UUID locally. Only the first accepted send_text/send_media creates
a relay conversation. Creation, message, queue, event and receipt commit together.
Media upload may reserve a provisional intent, but cannot create a conversation.
Reply, prompt answer, Stop and rename never create unknown rows. Stock
thread_create can create an agent/cron conversation; arbitrary stock output
cannot. Unknown thread IDs are rejected.

Check account/gateway/device generation, capability revision, root membership,
conversation revision and deletion before commit and again after awaits.
`clientMessageId` is stable across retries and unique across conversations under
a root because stock fallback dedupe omits thread_id. Same conversation, ID and
full action returns the saved receipt; changed action or conversation returns
idempotency_conflict. Prompt, Stop, media and stock request IDs retain their
existing gateway-wide identity rules. Reply/edit targets stay in their exact
conversation. Acceptance is not proof of exactly-once execution.

## Paging, gap and media rules

Events remain ordered, gateway-wide and unfiltered. Event pages hold a nonempty
contiguous prefix and nextCursor equals the last sequence. Empty pages keep the
request cursor. Gap pages have no events, nextCursor=gap.throughCursor, and retain
exact unavailable-history evidence. A gap is not an ACK target. ACK covers only
a safe contiguous prefix of the gateway feed, including media responsibility.
No conversation ID is added to ACK. Generation/cursor semantics stay unchanged. Saved media ACK input includes verified size and sha256; failed input includes reason:user_declined. ACK output returns only eventId, mediaId and disposition (saved or failed). Keep existing event/media evidence checks and replay fingerprints.

`countsComplete:false` means omit the entire `missed` list. Never present partial
counts as exact. A complete list is optional when counts are not requested;
when present it contains exact per-conversation counts. Keep at most 3,200
missed-count rows per gateway. Generic gaps survive if detail cannot fit.
Live status version 2 adds the exact root and conversation; clear uses both.
Reset clears only this gateway connection's hints. Expiry is relay time; existing
receive-time bounded hint lifetime remains applicable.

V3 preview uses the common scoped query, eventId, cursor and both address fields; v1/v2 keep their existing snake_case query unchanged. Preview credential generations and the authenticated event remain authoritative.

Upload headers above are the exact media-specific header set, in addition to
normal authorization/transport headers. x-media-filename-utf8 is canonical
unpadded base64url of UTF-8; reject legacy x-media-filename. Validate hash, actual
size, MIME/kind, filename and action/generation identity with existing media
rules. Size is 1–25 MiB; filename at most 255 scalars/1,024 UTF-8 bytes; MIME at
most 127 bytes; SHA256 is 64 lowercase hex digits. sendIntent, uploadIntent and
acceptedResult must agree on root/conversation, client message, media/action ID,
kind and verified hash. Uncertain media status remains unknown, never success.
Rich/prompt/media metadata key sets and versions are unchanged. Message text
and captions retain 4,096-scalar admission bounds; captions may be empty.
Retained event text keeps the existing 10,000-code-unit/32-KiB bound.
Preview and media reads resolve the authenticated event's scope; push fields
are hints only. Push channel_id remains an opaque storage-scope hint.

## Bounds, migration and compatibility

- 256 live conversations per gateway, including archived and legacy ones.
- 4,096 known identities per gateway, including tombstones until gateway deletion.
- 3,200 optional missed-count rows per gateway. Never lose generic gap evidence.
- Titles are null or nonempty strings of at most 120 Unicode scalars. Reject lone surrogates.
- Physical channels keep the existing 32 limit. New threads consume no channel row.
- History ceilings per conversation remain 10,000 events, 10,000 receipts, 16 MiB;
  gateway ceilings stay unchanged. New threads share root fairness/reservations;
  existing children keep their physical bucket. Round-robin buckets/conversations,
  FIFO within each conversation. New threads buy no extra reserved budget.
- Reserve relay SQL migration **19** and app Drift schema **67**. This contract
  adds neither migration nor behaviour.

Preserve every v1/v2 shape and proof byte. Old channel lists contain only
physical legacy channels. Old apps keep reading/writing roots and existing
children. Never flatten virtual threads into a root. Only devices accepting
conversation_threads owe virtual event/media debt. A new app on an old relay may
use existing chats; creation is visibly unavailable with no channel-allocation
or /new fallback. Socket attachments and proofs bind protocol/address for v3;
keep v2 proof bytes unchanged. Gateway/account controls gain no conversation fields.

## Archive, delete and native controls

Archive is device-local for both engines; it hides a list row, does not stop
Hermes, close prompts or archive a physical transport channel. New content does
not silently unarchive it. Delete removes relay retained history plus local
copies across devices; retain a tombstone, stop admission, close pending prompts,
and drain media safely. Keep shared root channels. Late output cannot resurrect
it. Delete never erases Hermes sessions, files, memory, jobs or checkpoints.
Persist a delete mutation first; pending/unknown blocks sends. Clear local data
only after a confirmed tombstone. Hard rejection preserves saved history.

| Control | Wire/command | Submission state |
| --- | --- | --- |
| Stop | stop_run | requested; timeout unconfirmed; hard refusal failed. |
| Rename | durable PATCH, then one /title <name> | submitted only for command admission; timeout unconfirmed; refusal failed. PATCH saves list title only. |
| Branch | /branch --here <name> | submitted/unconfirmed/failed. Stock branches **in place**, no sibling row. |
| Rollback list | /rollback | submitted/unconfirmed/failed; show stock reply. |
| Rollback to | /rollback <number-or-hash> | submitted/unconfirmed/failed; never remove chat bubbles or add --force/--all. |
| Model override | /model <model> [--provider <provider>] --session | submitted/unconfirmed/failed; retain stock reply; no inferred execution from localized prose. |
| New conversation | fresh UUID, first normal send | submitted/unconfirmed/failed for that send; never /new. |
| Prompt answer | answer_prompt | submitted; existing acknowledged/unknown prompt state remains separate. |

submitted means relay admission, requested means Stop admission, unconfirmed
means an unknown outcome (including timeout), failed means a known rejection.
Rollback targets are positive list numbers or 4–64 hex characters, matching stock checkpoint validation. No native control state claims execution. Rename stages are metadataPending →
commandPending → submitted; durable identity prevents duplicate /title after crash.
The command builder returns one line. Branch, model and provider arguments reject
flag and command tokens; titles allow any printable text, because stock /title
takes the whole rest of the line and sanitizes it; only control and
line-breaking characters, padding and over-long titles are refused. Names
and descriptions come from hermes_command_catalog.dart where present.
Do not invent /model default or a clear-override command.

Cron conversations use only stock thread_create from a root-targeted
attach_to_session (or stock eligible mirror) handoff. jobId comes from
authenticated metadata.job_id. Wrapper parsing is display evidence only.
Flat deliveries and existing-origin-thread jobs stay on their true route.
Never fake a separate row whose reply goes to a different session.

## App seam

Feature callers pass local integer IDs. HermesConversationRepository resolves
HermesConversationAddress(gatewayId, rootChannelId, remoteConversationId).
It exposes createConversationDraft, loadConversationAddress,
applyConversationSnapshot, renameConversation and deleteConversation. Outcomes
are accepted, pending, rejected with code, or unknown; unknown is not failure.
A complete snapshot carries gateway, generation, capability/topology revisions
and all descriptors. No partial snapshot may mark rows missing.

EngineRef is HermesEngine(gatewayId) or ByokEngine(providerId, modelId).
Changing engine/gateway starts a new row and keeps the original transcript.
No OpenClaw variant. ConversationListItem has localConversationId, kind, title,
engineLabel, activityAt, preview, unread, archived, availability, origin and
pendingMutation. It projects from one store, ordered by activity and local-ID
tie-breaker; no separately sorted widget lists. Search remains local, can include
archived history, and preserves Favorites/folders/native-only Projects.

Fixtures: relay/test/fixtures/app-contract/v3-*.json use exactly keys/sample,
like the existing corpus. Tests map filenames to types and parse the same files. Existing v1/v2
contract tests remain isolated from v3. This contract alone makes no runtime,
real-stock or device success claim.
The `connector-produced/` subfolder holds samples the connector produces and
carries in encrypted payloads, and `relay-app-contract` checks relay-produced
shapes only.

A null PATCH title clears only the relay display title. This contract defines no stock command for clearing a Hermes title or model override.

## Phase 2 E2E amendment rules

`promptVersion` is the connector-minted random hex32 nonce for the exact
reviewed action/arguments, owner, route, displayed body and ordered options.
Any edit requires a new nonce, even with unchanged prompt/message/option IDs.
The phone answers with the version it rendered. The connector atomically checks
version+owner+live state before dispatch; mismatch is prompt_outdated. Duplicate
answer IDs still use lifetime action receipts. See spec §12 for the full rule.

The common App scope in spec §13 fences every request, including actions and
app_ack. E2E media_intent has an app-allocated mediaActionId, persisted before
first send; status/cancel/send reuse it. Legacy HTTP upload headers remain input
context only. Neither the HTTP routes nor old preview credentials are E2E auth.
