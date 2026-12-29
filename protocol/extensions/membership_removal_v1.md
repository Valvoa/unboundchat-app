# membership_removal_v1 — verifiable removal and durable self-departure

Status: additive round-3 review draft, 5. 11. 2026.; no runtime support is claimed.
MUST/SHALL are normative. [Rev-2](../spec.md) SignedList, Device, UCJ-1,
owner pin, hash chain, fresh survivor encryption keys and permanent retired
endpoint IDs are unchanged. This document is the specification hook for rev-2
§7 membership and §16 transport; the frozen base and all older extensions keep
their exact bytes. [Reference](../reference/ts/membership-removal.ts),
[vectors](../vectors/membership-removal-v1.json) and tests model constructions
and state transitions, not qualified platform persistence, erasure or sockets.

## 1. Problem, authority and negotiation

The inspected production paths are `relay/src/mailbox/auth.ts::endpointKey`,
`transport.ts::fetch` (challenge before upgrade), `mailbox.ts::lists` (session
required), `connector/src/e2e/membership.ts::leave`, and app
`hermes_e2e_runtime_membership.dart::requestMembershipLeave` plus
`e2e_binding_removal.dart::remove`. A removed endpoint cannot authenticate to
fetch lists. Today's local delete attempts leave within a short deadline and
then erases the authority needed to retry. HTTP 410 / `mailbox_deleted` is a
separate existing terminal mailbox-deletion rule; this extension does not
redefine it or allow a bare 403 to mean removal.

An app opts into `membership_removal_v1` AND existing `membership_leave_v1`
in encrypted `protocol.accept`. C (connector) advertises the former in
`protocol_result.capabilities` only when it implements this whole contract,
the existing all-peer `membership_leave_v1` condition holds, and R (relay)
has acknowledged the following on C's ordinary admitted current socket:

```ts
type Subscribe = {type:"membership_removal_subscribe",capability:"membership_removal_v1"};
type Ready = {type:"membership_removal_ready",capability:"membership_removal_v1"};
```

Both are at most 128 bytes; ACK deadline 15000 ms, no optional fields. The
socket's single reader owns these frames and the control frames in §4. No
bootstrap/app socket may subscribe. Reconnect/membership change invalidates
readiness; reauthenticate and repeat. Cache the encrypted capability decision
against protected account/Guest partition, binding generation, owner, endpoint
and relay origin. It authorizes creating a departure record while offline;
it grants no access. Never infer support from HTTP status or version numbers.

New apps MAY probe §3 after failed admission even without a cached capability:
revocation can predate negotiation. Old R returns 404/405/unknown operation,
old C omits the capability, old apps send no new operations. Without the cached
joint capability, local delete keeps today's bounded encrypted `membership_leave`
attempt and immediate erasure, with a diagnostic for the compatibility limit.
New R/C continue accepting today's negotiated encrypted leave unchanged. No
fallback opens a session, downgrades E2E, or expands membership authority.

## 2. Common wire, authentication and resource bounds

The new TLS-only route is `POST /e2e/v1/membership-removal`, no query, redirect,
cookies, bearer token or account credential. It is separate from `/e2e/v1`
bootstrap POST. Every request/response/control frame is canonical UCJ-1 UTF-8
JSON, exact keys recursively, no BOM/duplicates/coercions/unknown fields.
HTTP responses set `Content-Type: application/json`, `Cache-Control: no-store`
and `X-Content-Type-Options: nosniff`. Check length before decoding/crypto.
`gateway`, hex16/32/64 and uint use rev-2 definitions (no negative zero).
Epochs are 1..4096, matching current relay storage; hashes cover the complete
SignedList UCJ-1 bytes including signer/signature. Origin is the canonical
HTTPS origin, no path, credentials, query or fragment, at most 256 UTF-8 bytes.
An installation with a longer origin cannot advertise this extension.

Ordinary active-device Read signatures use the endpoint's Ed25519 signing key
from the already validated stored `anchor_epoch` / `anchor_hash`, never a
caller-chosen identity. Departing Read and all Leave signatures use only the
separate delegated key defined in §4. Both R and C verify the endpoint-signed
self-leave delegation against that same historical key. The anchor MUST include
the endpoint as an app device, not the connector, and be on the server's durable
committed chain. Binding and origin must equal the receiving route. The endpoint
can be absent from the current list. These proofs are accepted **only** by this
HTTPS route and C's explicitly allowlisted Delivery handler. They MUST NOT call
ordinary admission or create any mailbox/blob/push/session, publish/fetch/
register/erase authority, refresh idle expiry, obtain profiles, subscribe to other
control traffic, or retrieve ciphertext, grants or secrets. The delegation/key
is never an alternate ordinary endpoint identity, transport credential or key
proposal signer; no other route, verifier or App operation accepts it.

Each request has fresh random nonce hex16, local UTC `issued` and
`expires = issued + 60000` (shorten Leave at the delegation deadline as in §4).
R checks `now < expires` and `issued-now <= 60000`
(existing peer clock tolerance); no expiry grace. Nonces correlate responses,
not bearer credentials. Read replay is read-only; leave replay is idempotent.
Every replay spends quotas; it cannot extend a saved departure deadline.

| Resource | Hard bound (shared across sockets/restarts) |
|---|---|
| Request / non-page reply / control frame | 2048 / 2048 / 4096 bytes |
| Evidence page | 8 lists, each ≤32768 bytes; whole reply ≤270336 bytes |
| Evidence traversal | 512 pages, ≤128 MiB signed-list bytes (≤132 MiB wire) |
| Evidence rate | 16/min and 512/hour per binding+endpoint; 128/min and 1024/hour per binding; 60/min and 1024/hour per ingress IP |
| Leave rate | 4/hour per binding+endpoint; 32/hour per binding and per ingress IP |
| Concurrent work | evidence 2/binding; leave 1/endpoint, 8/binding; no unbounded waits |
| HTTP/control deadline | 15000 ms absolute, including queueing and signature checks |

Fixed windows never refill on process restart or backward clock changes; charge
before expensive work. Apply IP and binding limits before membership lookup,
endpoint limits before signature work. Invalid/nonexistent anchors share one
`unavailable` response and allocate no endpoint/challenge row. Rate state uses
bounded expiring buckets, maximum 128 endpoint buckets per binding, with a
shared overflow bucket, and ingress deployment-wide bounded IP limiter. Reject
new work on capacity; do not evict authority or reset budgets. R's existing
binding/list quotas remain. No new permanent per-probe state is required.
Commitment certificates are public
binding-lifetime authority records, at most one per stored list/epoch (4096),
not per requester. They share binding deletion erasure rules.
Missing retained history is unavailable, never removal evidence. R retains the
public chain for active binding lifetime under rev-2 §16; binding deletion
keeps its existing erasure/tombstone rules. No extra retention after deletion.

Closed error reply (≤128 bytes) is `{type:"membership_removal_error",code:C}`.
HTTP mapping: 400 `invalid_shape|invalid_encoding|limit_exceeded`, 401
`invalid_signature|request_expired|clock_skew`, 404 `unavailable`, 409
`cursor_mismatch`, 429 `quota_exceeded`, 503 `temporarily_unavailable`, 501
`unsupported_operation`. Old routes can return 404/405; treat as unsupported
only for departure compatibility, never as evidence. New R MUST return 501
`unsupported_operation` for unsupported Leave, reserving 404 `unavailable` for
missing history/binding. A canonical 404 `unavailable` is retryable, not an
unsupported decision. An old-route generic 404/405 remains the compatibility
limit. No arbitrary error text,
lists, identifiers or retry token in error bodies. Timeout is unknown.

## 3. Part A — evidence outside admission

```ts
type ReadBody = {v:1,origin:string,binding:gateway,endpoint:hex16,
  anchor_epoch:positive,anchor_hash:hex32,after_epoch:positive,after_hash:hex32,
  nonce:hex16,issued:uint,expires:uint};
type Read = {type:"membership_removal_read",body:ReadBody,
  delegation:Delegation|null,signature:hex64};
type Page = {type:"membership_removal_page",binding:gateway,endpoint:hex16,
  anchor_epoch:positive,anchor_hash:hex32,after_epoch:positive,after_hash:hex32,
  request_nonce:hex16,lists:SignedList[],more:boolean,commitment:Commitment|null};
type CommitmentBody = {v:1,binding:gateway,epoch:positive,
  list_hash:hex32,connector_id:hex16};
type Commitment = {body:CommitmentBody,signature:hex64};
type CommitmentPublication = {type:"membership_removal_commitment",commitment:Commitment};
type CommitmentRecorded = {type:"membership_removal_commitment_recorded",
  epoch:positive,list_hash:hex32};
```

Sign `D("membership-removal/read") || C(body)`, with rev-2 D. Active Read has
`delegation:null`; departing Read carries its immutable §4 Delegation and uses
that departure key, with the same fixed anchor and deadline. Read window is
exactly 60000 ms; within the final minute of a departure lease, skip Read and
attempt Leave with its shortened window instead (or expire). Initially anchor
and after identify the device's last durably verified list containing its own
endpoint and exact signing key. Subsequent requests keep the anchor and set
after to the last verified list, with `anchor_epoch <= after_epoch <= 4096`.
R checks both stored hashes and that the intervening prefix still contains the
endpoint. It returns HTTP 200 Page: contiguous lists strictly after `after`,
at most 8, ending at the **first committed list excluding that endpoint**, or
R's current head if still included. `more` is true exactly when the truncated
prefix has another list. Never return any list after the first exclusion.
If `after` already excludes the endpoint, return `cursor_mismatch`. No client
supplied list, relay assertion or connector claim substitutes for owner proof.
**Every nonempty page MUST carry a Commitment for its exact final list**, whether
that list contains or excludes the endpoint and whether `more` is true or false.
Only an empty page MUST carry `commitment:null`. An exclusion page additionally
requires `more:false`. Missing final-list commitment returns HTTP 503
`temporarily_unavailable`; R MUST NOT serve an uncertified nonempty page. The app
rejects missing/invalid commitment with no cursor or counter change. One final
certificate authenticates the entire verified predecessor-hash prefix; separate
certificates for intermediate lists in the same page are unnecessary.

**Durable commitment is additional to owner authorization.** C signs
`D("membership-removal/committed-list") || C(CommitmentBody)` only for the exact
full SignedList hash in its durable committed membership history, **after** the
base membership CAS transaction (list, terminal winner, staged-key activation)
has committed. A staging/recovery candidate, including one bearing a valid
owner signature, MUST NEVER obtain this signature. If cancellation wins at C,
the candidate is absent from committed history and has no certificate. No
receipt is emitted before durability; restart may regenerate the same certificate
from committed history. A losing candidate captured by R can neither retire
anyone nor advance their durable evidence cursor. In particular, a cancelled
candidate removing another device may still contain the requester; accepting it
without C commitment would persist a losing fork and block honest retrieval of
a different committed successor after restart.

C sends CommitmentPublication (≤4096 bytes) on its admitted ready control socket
**after** the existing list registration succeeds, repeating after reconnect if
needed. R accepts only certificates for an exact already registered list/hash
on its current committed chain; verifies C's signature and fixed signing identity,
and durably inserts idempotently by binding+epoch/hash. C signatures never
register/activate a list or alter admission. Changed hash under a saved epoch is
rejected. R returns CommitmentRecorded (≤256 bytes) only after durable storage,
including exact duplicates. C matches epoch/hash on the same admitted socket
before advancing its durable publication cursor. Lost ACK/timeouts (15000 ms)
keep publication pending for retry/reconnect; at most one publication in flight,
1 s initial backoff capped at 1 minute with 0..20% jitter, at most 4096 pending
certificates per binding. No per-attempt durable row. An ACK is scheduling only,
never removal evidence or proof of current membership. A malicious R can lie
about storage or withhold replies, matching the existing availability limitation. Backfill only from
C's verified committed history connected to its durable active head, never from
public recovery candidates or R's unsupported claim. If historical commitment
cannot be established, withhold the certificate and report unavailable. This
covers pre-extension historical revokes when C retains their committed chain;
it requires no online owner and makes no claim when that archive is missing.

The app independently verifies exact schema/limits and echoed context/nonce,
every owner signature against its pinned owner, exact predecessor hash and
epoch+1, fixed binding/root, survivor signing identity and required encryption
rotation using rev-2 list verification. It starts from its protected verified
cursor, not from the response's anchor. Cursor must be a verified continuation
of the saved anchor. Reject a response containing trailing lists after an
exclusion. For **every nonempty page**, independently verify the final list's
Commitment against the anchor's pinned connector ID/signing key and exact
binding/epoch/SignedList hash BEFORE returning or persisting any new cursor,
traversal counters or terminal verdict. Persist verified cursor/hash and terminal
proof atomically with the binding generation before any removal callback.
Partial/unverified pages cannot advance pins; a containing-only page may advance
the evidence cursor only after this same commitment check, and cannot install
keys or authorize content. Empty pages cannot advance the cursor and MUST carry
no commitment. Do not advance ordinary App streams, ACKs, staged keys or runtime
membership from this side channel.

The only positive verdict is `verified_removed`: a nonempty verified successor
chain ends in absence of the old endpoint **and** the exact final SignedList
hash/epoch/binding is attested committed by the anchor's pinned connector ID and
Ed25519 signing key. Verify both signature domains independently. Missing/bad/
wrong-context/stale/relay-made commitment fails atomically with no pin advance.
A connector signature alone cannot authorize an exclusion; an owner signature
alone cannot establish its commitment. The connector signing key stays pinned
through this chain (base survivor signing-identity rule). Permanent retired IDs
make this terminal even if R withholds a later head. An empty/old/containing-only head,
including `more:false`, is **inconclusive**, never proof of current membership.
Rollback behind a durable cursor, forks and gaps fail. The relay can withhold
removal indefinitely; no signature scheme proves freshness through a malicious
relay. This design promises authentic removal, not a fresh liveness oracle.
Restored fully rolled-back local pins retain rev-2's global rollback limitation.

Privacy: historical possession is required; no public binding enumeration or
unauthenticated list download. Lists contain public IDs, admin flags and signing/
encryption keys, no names/platforms/activity. The requester necessarily learns
new public keys/IDs appearing in signed intermediate lists through its first
removal (including simultaneous add+remove). It learns no post-removal list,
profile/name, ciphertext or private key. R already knows these public lists.
A malicious R can disclose its stored public metadata; this route cannot make
R a trusted confidentiality boundary. An equivalent bespoke owner-signed
removal certificate would reduce key disclosure but would need additional
atomic owner signing/storage and migration for historical revokes. Owner-signed
chains plus historical C commitment attestation work for already
removed devices when durable committed history remains, without a new owner
signature. They preserve the existing owner signature requirement.

On admission refusal, socket invalidation/close or failed authenticated renewal,
mark the active server not connected and probe evidence (also on app start,
network regained and foreground). One worker per binding generation; at most
8 pages and 15000 ms total per activation, resume at verified cursor later.
After inconclusive/error, retry no earlier than 1 minute, exponential cap 1 hour,
0..20% additional jitter; lifecycle events do not bypass backoff. Background
platform execution is best effort. A visible online indicator requires ordinary
live admission; cached rows must not keep showing online after its failure.

On `verified_removed`, durably enter `revoked_notice`, save the terminal proof
and the §3.1 notice record, stop binding traffic and invalidate stale callbacks.
Then apply the exact approved presentation below and retire through the existing
local removal owner automatically, without confirmation. Preserve exactly what
that path currently preserves (including local conversations and retirement
fences); never delete the mailbox/cloud server, send a new leave, or affect a
re-paired generation. Cleanup failures retain a blocked retirement journal and
retry; crashes resume idempotently without restoring admission. 403, network
errors, timeout, socket close, forged/uncommitted evidence, and relay-only
refusal NEVER retire an active binding: not connected, diagnostic, bounded retry.

### 3.1. Approved app presentation

The following supplied design is normative; it applies ONLY after the app holds
the verified owner chain **and** pinned-C commitment proof above. Unverified
failures keep today's “not connected” state and nothing else.

- **Agents screen visible / foreground:** the server's existing agent card
  switches to a removed state in place. Status key `agentAccessRemovedStatus` =
  "Access removed from another device", in the existing warning/attention
  semantic text colour (no accent tint, no glow, no new container colour).
  Disable open/settings card actions. Semantics announces the new status once
  (live region). After **3 s**, or immediately on card tap, remove with the
  list's existing removal transition (reduced motion: instant) and retire via
  the EXISTING local removal path, no extra confirmation; keep exactly what
  local removal keeps today.
- **Not visible / background / app closed:** retire immediately through that
  path; store ONE one-shot notice per removal (dedup binding + evidence head,
  additionally fenced to partition and retired binding generation). On the next
  Agents screen or app agents entry, use the existing inline info banner/state
  component at the top of the list: `agentAccessRemovedNotice` =
  "{agent} was removed from this device because its access was revoked on another device."
  Reuse existing dismiss action ("OK"/close). Dismiss clears it permanently.
  `agent` is the locally saved server display name; absent name → "This server"
  (reuse an existing localized fallback or translate it in all locales).
  Several removals: one banner per server, newest first, at most 3 visible, rest
  collapsed under the existing "show more" pattern if one exists, otherwise
  stacked. Do not invent a new collapse interaction.
- **Never:** no OS/lock-screen notification, dialog, sound or red error styling.
  Names MUST NOT appear on lock screens. This is an expected outcome. Part B is
  unchanged visually: local delete disappears immediately as today; owner's
  Devices row stays normal, with no badge, until its connector processes leave.
- **Strings:** add these two ARB keys with real translations in all **31** ARB
  files matching each language's existing agent/device wording; preserve the
  `agent` placeholder. Reuse existing dismiss/OK keys.
- **Verification:** light/dark, phone/desktop widths, longest agent names
  (one-line status ellipsis; banner wraps), text scale **200 %**, reduced motion,
  screen reader announcement once. Goldens only for the two new states.

Atomically save a protected notice with partition, binding, **retired generation**,
verified evidence-head hash, local server display name/fallback, removal time,
and persisted `observed`/`dismissed` state before cleanup/UI publication. Keep no
keys or peer-supplied label in it. Preserve dedup tombstone/observation state so
replayed evidence, crash or restart never re-announces a consumed notice. Mark
observation durably before requesting its once-only Semantics announcement;
a crash between the write and rendering may omit that announcement but cannot
repeat it. An undismissed background banner remains eligible until dismissal.
If visibility changes before the 3 s card completes, retire immediately and
retain the banner if its card status was not observed. On restart retire any
pending generation immediately; show its banner if unobserved. A fresh pairing
has a separate generation; never attach an old removed state to its new card or
let notice dismissal/late timers erase it. Partition erasure removes its notices.

## 4. Part B — departure that survives offline deletion

Do not retain the endpoint's ordinary signing seed or encryption authority to
retry an encrypted App. A new independent, CSPRNG Ed25519 **departure key** has
only an endpoint-signed, expiring self-leave delegation; erase the ordinary
signing seed during local delete. This prevents journal compromise/device
transfer from yielding normal sessions, ciphertext/list fetch, or key proposals.
A separate key permits fresh short-window requests after offline periods, unlike
a pre-signed transport proof. It still cannot decrypt anything. The negotiated alternative carries the **same self-only
`membership_leave` intent** over a narrowly signed control path:

```ts
type LeaveBody = {v:1,origin:string,binding:gateway,endpoint:hex16,
  anchor_epoch:positive,anchor_hash:hex32,departure_id:hex16,
  created:uint,deadline:uint,nonce:hex16,issued:uint,expires:uint};
type DelegationBody = {v:1,origin:string,binding:gateway,endpoint:hex16,
  anchor_epoch:positive,anchor_hash:hex32,departure_id:hex16,
  created:uint,deadline:uint,departure_key:hex32};
type Delegation = {body:DelegationBody,signature:hex64};
type Leave = {type:"membership_leave_submit",body:LeaveBody,
  delegation:Delegation,signature:hex64};
type AcceptedBody = {v:1,binding:gateway,endpoint:hex16,departure_id:hex16,
  created:uint,deadline:uint,request_hash:hex32,connector_id:hex16,
  anchor_epoch:positive,anchor_hash:hex32};
type Accepted = {body:AcceptedBody,signature:hex64};
type LeaveResult = {type:"membership_leave_status",departure_id:hex16,
  request_nonce:hex16,status:"pending"|"unsupported"|"evidence_required",receipt:null}
  | {type:"membership_leave_status",departure_id:hex16,request_nonce:hex16,
     status:"accepted",receipt:Accepted};
type Delivery = {type:"membership_leave_delivery",request:Leave};
type Recorded = {type:"membership_leave_recorded",receipt:Accepted};
```

Before erasing ordinary authority, sign the immutable DelegationBody with the
historical endpoint signing key over
`D("membership-removal/self-leave-delegation") || C(DelegationBody)`.
`departure_key` MUST be independently generated (not derived from the ordinary
seed), distinct from all anchor endpoint/connector/owner signing keys, and never
installed as an endpoint identity or proposed encryption/signing key. There is
no delegation renewal/extension; create it once at the deletion intent. Both R
and C validate the exact closed delegation shape, historical endpoint signature,
origin/binding/endpoint/anchor equality, `deadline-created = 604800000`,
`created <= issued`, `expires <= deadline` and `now < deadline` with **no deadline
grace**. For Leave, departure_id/created/deadline MUST also exactly match its
body. Read accepts this delegation only for the same anchored evidence (§3).
An attacker holding the journal can at most read that limited public evidence
or request the already intended self-leave until expiry; it cannot renew the
endpoint signature or acquire ordinary authority. No general certificate chain,
delegation-of-delegation, caller-selected target or other use is accepted.

Leave signature by the **departure key** is
`D("membership-removal/leave") || C(body)`. `created` is
the original user-deletion time, `deadline = created + 604800000` (7 days),
`created <= issued < deadline`; expires still issued+60000, but MUST NOT exceed
deadline. For the last minute issue a shorter positive window. R and C both
check `now < deadline` (peer tolerance applies only to issued), max lifetime,
origin/binding/anchor/current membership, delegation signature and departure-key
request signature. A Leave without Delegation is invalid; an ordinary-key
request cannot substitute for the delegated-key signature. A removed
endpoint gets HTTP 200 `evidence_required`, not forwarded work. A current
endpoint's signing key must equal its historical anchor key. A self-leave never
names another endpoint, signs a list, rotates keys, cancels pairing, or deletes
the mailbox. Owner-key holders use existing owner/mailbox deletion and are not
eligible for this non-owner departure path; `admin` alone is not owner authority.

R forwards Delivery only to its ordinarily authenticated, current, ready C
socket, never another app/bootstrap socket. C independently verifies it against
its own stored owner-verified historical anchor and current list, refuses if
the anchor is missing or differs (retry after sync), and calls the existing
membership leave service with authenticated sender =
endpoint and body `{endpoint}`. This is a new explicitly allowlisted control
operation, not general out-of-stream App dispatch. C also checks the cached
per-sender negotiated capability and existing all-peer leave condition. A race
with list/capability change rechecks current membership, immutable signing
identity, sender opt-in and all-peer capability **inside the same intent
transaction**. A changed condition refuses before persistence/receipt.

C durably records the pending self-leave in the existing endpoint-keyed intent
store **before** signing Accepted with its pinned connector signing key over
`D("membership-removal/leave-accepted") || C(AcceptedBody)`. `request_hash`
is SHA-256(C(Leave)); all other receipt fields exactly echo the request and
anchor's connector ID. R correlates Recorded by exact request hash and returns
HTTP 200 accepted. The app checks the connector signature against its pinned
anchor connector signing key and every field/context before accepting success.
A relay-made accepted status is insufficient. Timeout/lost receipt is unknown;
retry the same departure_id/created/deadline with fresh time/nonce/signature.
Different IDs for the same member coalesce into the same endpoint intent;
changed immutable fields for a saved departure_id are `cursor_mismatch`.
Receipts may be regenerated for fresh authenticated retries; no permanent row
per nonce. Pending intents are ≤32/current binding, never expire merely because
the app erased keys after acceptance, and clear when owner-signed removal commits.

R returns HTTP 200 pending when C is offline/not ready or the 15000-ms HTTP/control
wait deadline expires without a correlated terminal frame; no durable relay
leave queue, no acceptance before C commit.
Unsupported C yields unsupported. Delayed Recorded after timeout cannot satisfy
a different request or resurrect work; exact receipt may only settle its saved
generation before local expiry. Relay restart loses waiters, not C's intent.
Relaying a valid self-leave can remove only the endpoint that already requested
local deletion. R cannot manufacture another device's intent.

### 4.0. Correlated C refusal and HTTP completion

C MUST answer each well-shaped Delivery on its current admitted ready socket
with exactly one Recorded or the following Refused. C bounds its handler by
15000 ms from Delivery reception and request expiry; R independently bounds the
whole HTTP operation by 15000 ms from ingress. There is no shared-clock or
unspecified deadline field: C may commit after R times out, which remains unknown
until a correlated retry/receipt. Refused is ≤512 bytes, not a generic error:

```ts
type Refused = {type:"membership_leave_refused",request_hash:hex32,
  status:"unsupported"|"retry"|"evidence_required",
  code:"capability_withdrawn"|"peer_unsupported"|"anchor_unavailable"|
       "intent_unavailable"|"membership_changed"|"invalid_request"|"request_expired"};
```

`request_hash = SHA256(C(complete Leave))`, including delegation and signatures.
Only the exact pairs in this table are valid. Neither frame grants access or
claims committed removal. Refused is authenticated by the ordinary C socket;
it needs no signature because it settles only this user's hidden deletion retry,
never an active binding. Accepted still requires its signed durable receipt.

| status | code / condition at C | R HTTP response |
|---|---|---|
| `unsupported` | `capability_withdrawn` (sender no longer opts in), `peer_unsupported` (all-peer leave condition fails) | 200 LeaveResult `unsupported`, receipt null |
| `retry` | `anchor_unavailable` (no identical committed anchor), `intent_unavailable` (storage/transaction failure or other unknown error) | 503 Error `temporarily_unavailable` |
| `evidence_required` | `membership_changed` (endpoint already absent) | 200 LeaveResult `evidence_required`, receipt null |
| `retry` | `invalid_request` (independent authentication/immutable identity fails) | 401 Error `invalid_signature` |
| `retry` | `request_expired` (time/delegation deadline invalid) | 401 Error `request_expired` |

R binds waiters to binding, current C connection/readiness generation and exact
request hash. Reject mismatched/unknown/duplicate/late frames; a response cannot
complete another simultaneous request. Return echoed departure_id/request_nonce
from that saved request, not caller-controlled fields in Refused. Membership/
readiness change or C disconnect invalidates outstanding waiters: return pending
(unknown), never unsupported by inference. Restart loses waiters, not C's saved
intent. Without a matching frame by the absolute deadline return 200 pending;
if R itself cannot respond, app timeout is equally unknown. No unbounded queue
or durable R retry. A malformed ingress frame is rejected before forwarding;
a well-shaped request that fails independent C authentication receives correlated
Refused. Generic control errors/HTTP strings never stand in for a correlated
Recorded/Refused. Known unsupported ends only the departing journal, not an active
binding; retry statuses/errors do not erase it except at local bounds.

### 4.1. Protected local journal and retry budget

Create the scoped delegation while ordinary signing authority is still available.
Before hiding/erasing, atomically persist the generation fence and a `departing`
record under the existing protected, partition-scoped secure-storage namespace.
If that durable write fails, surface/log the storage failure and keep the
existing binding available for retry; never claim deletion with a lost journal.
Once saved, hide the server immediately and run the existing local removal path,
transferring **only** the allowlisted material below to a separate worker record.
Disable ordinary runtime/content admission before asynchronous cleanup and erase
all ordinary signing-seed copies/handles, X25519 authority and decrypting sessions
through that existing removal path. Persist a cleanup-required tombstone so a
crash resumes erasure before any runtime admission. The departing worker may
load/use only its departure key after ordinary-key erasure completes; a storage
failure blocks it and is never reported as completed deletion. No
additional confirmation and no visible resurrection on restart. Invoke the
existing cleanup owner in cleanup-only mode: do not reconnect the normal
runtime or retain ordinary authority just to repeat its old encrypted leave.

Retain only: binding and canonical relay origin; partition/binding-generation
fences; endpoint ID; the **departure** Ed25519 private seed (32 bytes, or protected
nonexportable handle) and its immutable endpoint-signed Delegation; last
owner-verified SignedList anchor (≤32768 bytes,
including pinned owner and connector public signing key); cached capability
decision; departure_id (random hex16), created/deadline; attempt count,
next_attempt, last trusted elapsed/wall high-water witness, and cleanup stage.
No ordinary endpoint signing seed/handle, owner private key, X25519 private key,
pairing secret, account token, content, profile/name, outbox payload, media key or decrypting session is retained **by
this journal**. Existing preserved conversations remain governed by existing
local removal policy. The anchor is immutable (the Delegation binds its hash);
retain a separate public verified containing-only evidence cursor and traversal
counts if progress needs resuming, never replace the delegated anchor. Neither
record mints encryption authority. Never synchronize or back up this retry record.

Key retention starts at the durable deletion intent and ends at the first of:
verified Accepted; known unsupported; verified Part A removal; 7 days;
32 attempted network activations; explicit partition/account erasure. Cap 32
records, each ≤72 KiB including anchor and optional public cursor; on overflow
expire/erase the oldest record before adding
another and log `departure_capacity`. Erasure/secret-store failure retains only
a blocked cleanup tombstone, never re-enables traffic; retry erasure and report.

One attempt per record, at most two departure workers globally. Persist the
incremented count and next retry **before** starting I/O, so crashes spend the
attempt. Attempt 1 is immediate after hiding. Delays after attempts 1..5 are
1 minute, 5 minutes, 15 minutes, 1 hour, 6 hours; subsequent delays are 6 hours,
plus 0..20% additional jitter. One activation has a total 15000-ms budget,
including evidence (maximum 8 pages). **Prioritize Leave:** submit the due Leave
before starting any evidence work; never let evidence delay, cancel or exhaust
the budget for that submission. After its outcome, evidence may use only the
remaining activation budget (notably after `evidence_required`); if none remains,
resume on a later due activation. No separate evidence allowance extends the
deadline or attempt count. Pending/transient/401/403/timeouts/invalid
receipts do not mean accepted; keep hidden and retry within the same budget.
At count 32 an in-flight verified receipt may settle; otherwise expire after
that activation. Evidence cursors can persist for the next activation.
No periodic background service is promised: app start, network regained and
foreground trigger due work, coalesced and respecting next_attempt. While the
app is suspended no private key may be used by notification extensions.

Deadline is never extended. Persist boot identity plus monotonic elapsed and
wall high-water witnesses; use elapsed time across process restarts on the same
boot. After reboot require a trustworthy nondecreasing clock witness, otherwise
expire conservatively. Wall high-water alone cannot detect a clock rolled back
to a value still above that mark and MUST NOT be presented as such a guarantee.
A backward/unavailable witness expires the record; do not renew the 7-day
lease. Sweep expired records before loading their private key and on
every lifecycle trigger. These are two distinct guarantees: (1) no protocol use
past the fixed deadline (R and C enforce it even for stolen journal material;
the app expires before key loading); (2) erasure is attempted when the app next
executes or an OS key lease deletes it. A dormant/uninstalled app or unavailable
secure store cannot promise physical flash erasure exactly at day seven. Keep
blocked cleanup state and retry erasure at next execution; do not claim the
lifecycle sweeper proves a seven-day physical-erasure guarantee. Secure storage
unavailability blocks workers and
ordinary binding resurrection. A fresh pairing uses a new generation/endpoint;
old workers and late receipts cannot erase it.

Accepted means C saved the leave request, **not** owner-signed removal. The
owner still sees the device paired in Devices until the ordinary owner workflow
processes that request and commits its signed removal with survivor rotation.
The connector alone gains no owner authority. An offline owner, last remaining
owner/device, unsupported peers, storage failure or expiry can therefore leave
the remote row paired; owner revoke remains the remedy. If the owner revokes
meanwhile, verified Part A evidence ends departing and erases its departure seed.

### 4.2. Additive closed encrypted App operation table

This table adds exactly these five operations to frozen rev-2 §13 for negotiated
`membership_leave_v1`; no base bytes change. All use the unchanged encrypted
`App {kind:"app_v3",operation,request_id:hex16,scope,body,preview:null}` envelope,
ordinary current membership, encryption, sequence, replay receipts and ACKs.
None is legal on HTTPS evidence, Pair/Bootstrap, or the control lane. The scoped
Delivery handler maps only authenticated self-intent into the same intent store;
it is NOT a way to dispatch an arbitrary App.

| operation | direction | exact body | scope / authority |
|---|---|---|---|
| `membership_leave` | app → C | `{endpoint:hex16}` | Required ScopedFence, exact current sender registry mapping; endpoint MUST equal authenticated sender, a current app device |
| `membership_leave_result` | C → apps | `{endpoint:hex16}` | null; originating request_id, pending self-intent durably stored; requesting app matches endpoint |
| `membership_leave_notice` | C → apps | `{endpoint:hex16}` | null; fresh random request_id per queued logical notice, no matching request required |
| `membership_leaves` | app → C | `{}` | Required ScopedFence, exact current sender registry mapping; sender is current admin device |
| `membership_leaves_result` | C → apps | `{endpoints:hex16[]}` | null; originating poll request_id; ≤32 unique, lexicographically ascending, current app endpoints with pending self-intents |

All schemas are exact recursively, plaintext App ≤4096 bytes. ScopedFence uses
base §13 keys/types/registry validation: `deviceId` and `deviceGeneration` MUST
each be a 36-character UUID with case-insensitive hexadecimal digits, hyphens
at the standard 8-4-4-4-12 positions, version 1–5 and RFC variant `[89ab]`.
No whitespace, compact form, opaque string or non-string is accepted.
`capabilityRevision` is a safe nonnegative integer (no negative zero). UUID
syntax never substitutes for the separate transactional authenticated endpoint
→ registry mapping comparison, including rechecks after awaits. C-origin frames
must authenticate as the current pinned connector. All result/notice endpoints
must be current in their publishing envelope's verified epoch. C broadcasts
under ordinary rev-2 recipient rules (no recipient filtering/sequence gaps);
only the initiating app resolves its pending request_id. Other apps may consume
results/notices as hints, never as authority to erase any binding or sign a list.
Owner-key holders alone process leaves into ordinary owner-signed removal.
An admin flag grants neither owner private key nor a new signing authority.

C records each sender's `protocol.accept` inclusion of `membership_leave_v1`,
advertises it in `protocol_result.capabilities` only if **every current app
device** opts in, and rechecks sender/all-peer acceptance in the same transaction
as intent persistence or poll read. Results/notices are emitted only while that
condition holds, so independently conforming old apps are never sent unknown
operations. The five operations require `membership_leave_v1`, not the newer
removal capability; ordinary encrypted leave remains interoperable with today's
peers. `membership_removal_v1` additionally requires the newer sender opt-in,
joint R readiness and this whole contract for the scoped control path.

An encrypted leave result means durable intent acceptance, not membership
removal. Idempotent leave/Delivery coalesce by authenticated endpoint, including
after restart; only one outstanding intent per current endpoint. Enqueue a notice
after storing the intent (duplicates may repeat the hint but never duplicate
removal). If notice delivery is lost/offline, owner polls on reconnect/foreground
using the ordinary bounded scheduler; poll returns the same pending set until
the owner commits removal. Pending entries disappear atomically with committed
removal; no device row is hidden on mere intent/notice/accepted receipt.
Already absent endpoints cannot create fresh intents. Non-owner apps may ignore
hints; the owner resumes existing in-progress prepare/commit before starting
another, preserving base cancellation/rotation rules. Unknown or unnegotiated
operations fail `unsupported_operation` using ordinary encrypted errors.

## 5. State and sequence

```mermaid
stateDiagram-v2
    connected --> disconnected: admission/renewal fails
    disconnected --> disconnected: inconclusive or unverified evidence
    disconnected --> revoked_notice: owner chain + C durable commitment exclude endpoint
    revoked_notice --> retired: existing local cleanup
    connected --> departing: durable local delete intent / hide
    disconnected --> departing: durable local delete intent / hide
    departing --> departing: pending / unknown / due retry
    departing --> retired: verified receipt or removal / unsupported / expiry
```

```mermaid
sequenceDiagram
    participant A as Device (active or departing)
    participant R as Relay
    participant C as Connector
    participant O as Owner app
    O->>C: existing owner-signed membership commit
    C->>C: durable CAS / terminal commit winner
    C->>R: existing register (removed A)
    C->>R: membership_removal_commitment (exact committed list hash)
    R-->>C: membership_removal_commitment_recorded (durable storage)
    A->>R: ordinary connect
    R-->>A: admission refusal (not evidence)
    A->>R: signed membership_removal_read (historical anchor)
    R-->>A: owner chain through first exclusion + pinned-C commitment
    A->>A: verify / notice if active / local retire
    Note over A: Alternative: local delete while offline → hidden durable departing
    A->>R: signed membership_leave_submit when due
    R->>C: membership_leave_delivery on admitted ready C socket
    C->>C: verify / durably save self-leave intent
    alt durable intent accepted
        C-->>R: membership_leave_recorded (connector-signed receipt)
    else refused after Delivery
        C-->>R: membership_leave_refused (exact request hash/status/code)
    end
    R-->>A: accepted receipt
    A->>A: verify receipt / erase retry key
    C-->>O: encrypted membership_leave_notice / membership_leaves_result (§4.2)
    O->>C: existing owner-signed removal when processed
```

## 6. Failure table and diagnostics

| Condition | Active binding | Departing record | Stable diagnostic code |
|---|---|---|---|
| Valid owner exclusion chain + pinned-C commitment | Notice, auto-retire | Erase retry key | `removal_verified` |
| Missing/bad/uncommitted C certificate | Not connected; no pin advance | Retain/retry | `commitment_required`, `commitment_invalid` |
| Empty/containing-only/stale head (nonempty page has valid final commitment) | Not connected, resume evidence | Retain/retry | `removal_inconclusive` |
| Bad schema/signature/context/gap/rollback | Not connected; no pin advance | Retain/retry | `invalid_shape`, `invalid_signature`, `cursor_mismatch`, `list_rollback` |
| HTTP 403/refusal/close, no evidence | Not connected | Retain/retry | `removal_unverified` |
| Timeout/lost reply / pending | Not connected | Unknown; same intent retry | `request_timed_out`, `departure_pending` |
| Old/unsupported peer | Today's behaviour | Erase retry record; today's limit | `removal_unsupported` |
| C correlated refusal | No effect | Unsupported → erase; retry → retain; absent → Part A | `removal_unsupported`, `temporarily_unavailable`, `removal_inconclusive` |
| C receipt signature/echo invalid | No effect | Retain/retry | `receipt_invalid` |
| Quota / history missing / unavailable | Not connected | Retain/retry | `quota_exceeded`, `unavailable`, `temporarily_unavailable` |
| Accepted durable C intent | No effect | Erase retry key | `departure_accepted` |
| Lifetime/attempt/clock/capacity bound | No effect | Erase retry key; remote row may remain | `departure_expired`, `departure_clock`, `departure_capacity` |
| Local journal / erasure failure | No false retirement | Blocked cleanup; retry | `departure_storage` |
| Old generation / account switch | No change to new generation | Cancel/erase old worker | `departure_fenced` |

Each boundary owner reports structured started and ok/degraded/blocked/timedOut/
failed outcomes, a local content-free operation ID, attempt/page/count/duration,
mode and fixed allowlisted errorCode/errorType. App evidence verifier owns
verification/visible-state diagnostics; departure journal owns retry/cleanup;
R owns ingress/quotas/forward timeouts; C owns intent persistence/receipt.
Propagate errors to these owners, do not log arbitrary exception text. Log modes
at startup/change. Export only codes/counts/durations/local operation IDs: never
origins, lists/hashes, endpoint keys, signatures, nonces, binding labels, device
names, request/response bytes or user content. Every failure row needs an event
assertion in its adapter tests; the reference exercises sanitized decision events.

## 7. Component qualification checklist

No component advertises support until all its checks and cross-stack cases pass.
Before advertisement benchmark worst-case **4095 owner signatures**, up to
**128 MiB** list bytes, plus final-list commitment verification on EVERY nonempty
page, on **low-end mobile devices**: elapsed
CPU/wall time, memory, battery and interrupted cursor progress. The 32×8-page
activation limit means a departing device can traverse only **256 pages** before
attempt expiry, below the 512-page absolute bound; long histories may never
settle in its lease. **Low-end mobile and shared-NAT measurements are required
before advertisement**, including legitimate devices plus abusive peers; IP
buckets must not let one NAT client monopolize others. Validate Leave-first
scheduling within departing activations: even long/slow/withheld evidence cannot
consume the budget before the Leave submission. Keep the 4/hour/endpoint and
shared binding/IP leave caps; lifecycle triggers do not bypass backoff or mint
new attempts. Publish measured limits
and this incomplete-progress risk; changes to bounds need a reviewed revision.

- **Relay:** bounded strict HTTP ingress; historical proof lookup outside session
  admission; root/chain/cursor checks; first-exclusion cutoff; fixed rate windows
  and overflow buckets; constant refusal shape; no idle touch/access grant;
  committed-certificate ingestion/verification/retention for every nonempty page's
  final list (including containing-only pages), no candidate activation;
  readiness/control forwarding on current C socket; closed Refused correlation
  and race checks. Test pre-upgrade refusal followed by evidence, 4095-transition paging,
  invalid anchor/proof/extra keys/limits, forged requester, quota restart, history
  gap/deletion, disconnect/hibernation/late Recorded, current-head races and
  absence of session/blob/push/content authority, including stolen departure keys.
  Test all Refused codes/HTTP mappings, concurrent hash mixups, unknown/late frames
  and timeout-to-pending, missing certificate on containing/excluding pages,
  empty-page null commitment, post-cancellation capture and shared-NAT fairness.
  Assert error diagnostics.
- **Connector:** independent leave authentication and all-peer negotiation;
  durable idempotent self-intent before receipt; same service as encrypted leave;
  owner-only commit unchanged; commit-only certificate signing/backfill/publication
  and exact App table §4.2. Test cancellation-wins candidate capture (no certificate),
  cancelled containing candidate → different committed successor (no losing-fork
  certificate), crash before/after commit and publication, delegated auth versus
  normal endpoint auth, expiration/target/anchor replacement, transactional capability rechecks,
  all five closed App bodies/directions/scopes/negotiation, valid UUID versions/
  variants and malformed scopes, independent transactional registry mismatch/
  revision rechecks after awaits, every Refused outcome;
  C offline/return, rotation before delivery,
  receipt loss/retry, changed departure_id fields, arbitrary target attempts,
  request_hash substitution, capability revocation, crash before/after intent
  commit, duplicate notice/poll coalescing, old app/owner and last-owner limits.
  Assert diagnostics; verify no general out-of-stream dispatch is possible.
- **App:** strict incremental chain/receipt verification against protected pins;
  not-connected status on admission loss; notice then existing local removal;
  scoped departure-key journal (ordinary signing seed erased) outside normal
  runtime, protected erasure and generation fencing; lifecycle scheduler/expiry. Test open Agents screen revoke,
  reopen after revoke, offline local delete → restart → network → accepted →
  owner commit, owner-revokes race, forged/stale evidence never retiring, no
  ordinary signing/decrypting authority survives completed local cleanup; a
  journal-derived proof fails normal session/list/ciphertext/key-proposal checks,
  all terminal erasures, crashes at every journal/cleanup boundary, storage locked/full, backward clock, cap/count/
  jitter bounds, new pairing versus late callback, all old-peer combinations.
  Prove cancelled containing candidate → different committed successor → restart
  → honest retrieval succeeds with unchanged protected cursor on candidate
  rejection; missing/forged/wrong-final commitment never advances any page state.
  Measure low-end traversal cost and Leave-first operation order under exhausted
  evidence budgets; test shared-NAT quota contention before advertisement.
  Assert notice and every failure event; implement **§3.1** exactly: both ARB keys in 31 locales, three-second/tap card,
  background one-shot banners, persisted generation/observation/dismissal, useful
  Semantics once, specified accessibility matrix and goldens for only two states.
  Native QA MUST cover backgrounding during the three-second interval, cleanup
  failure, and late timers against a newly paired generation; none may resurrect
  the retired binding, erase the new pairing, lose an unconsumed notice or
  re-announce a consumed one.
  Run native secure-store and real-device network/lifecycle tests in addition to pure reference tests.

## 8. Independent-review questions (not claimed resolved by vectors)

1. Is historical proof-gated public-list disclosure through first exclusion an
   acceptable privacy trade-off, including add+remove in the same commit? Would
   a future owner-signed minimal certificate justify its extra commit obligation?
2. Are the 7-day/32-attempt lease, 32 protected records and 512-page evidence
   ceiling appropriate on real mobile networks? Qualify mandatory low-end mobile/
   shared-NAT measurements and Leave-first scheduling before advertisement;
   malicious-relay withholding remains unsolvable here.
3. Audit secure-store transfer, power loss, ordinary-seed cleanup and physical
   erasure on every platform. Without a trustworthy post-reboot witness expire
   conservatively; validate use-expiry versus next-execution erasure guarantees
   separately. Can OS hardware key leases improve dormant physical erasure?
4. Independently review commit-certificate issuance/backfill, scoped delegation,
   the self-only control allowlist, closed App operations, correlated refusals and
   receipt key pinning, all-peer negotiation, transactional membership races and notice dedup against
   current runtime code. Reference state is not a storage/transaction attestation.
5. Validate the approved §3.1 design on native clients, including persisted
   observation/dismissal, background/visible transition, crash during the 3 s
   interval and fresh pairing versus old-generation notice/timer. Presentation
   is specified; translated runtime UI and live QA remain implementation work.
