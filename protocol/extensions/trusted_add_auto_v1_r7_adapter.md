# Trusted automatic add r7 — relay and endpoint adapter contract

## 1. Authority and qualification

Review draft, 6. 11. 2026. This is the separate
adapter contract required by [r7 §10](trusted_add_auto_v1_r7.md#10-transport-latency-and-diagnostics-invariants).
MUST/SHALL are normative. A, B, C, R, P, Window, Signed, H, A7 and all named
r7 objects mean exactly [r7](trusted_add_auto_v1_r7.md); Device, Envelope,
SignedList, KeyProposal, UCJ-1 and ordinary admission mean [spec](../spec.md).
The crypto/state extension wins in any conflict. No r6/rev-2 object is widened.
Round 8 adds only the adapter refusal variant and admission fence in §5.1;
the frozen successful r7 ticket-result and exactly-one reservation stay intact.
Round 9 adds §5.2 group-terminal observation, including a terminal-key commitment
in **newly issued** r7 ticket IDs; frozen schemas/constructions/vectors stay intact.
Round 10 restricts that observation to the signed, irreversible no-admissions
branch below. It cannot coexist with any C-authenticated packet outcome, even
when R withholds a loser result. Broad Round-9 notices are not accepted.
Reference conformance does not qualify sockets, transactions, erasure or latency.
Advertisement remains blocked until the checklist in §12 is qualified end to end.

The transport baseline inspected is the wave 1–2 source in the `b220` checkout:
`relay/src/mailbox/{add-code,add-code-read,add-code-quota,transport}.ts`,
`relay/src/gateway-relay.ts`, `connector/src/e2e/{transport,trusted-add-code-channel}.ts`,
`lib/services/e2e/add_code_{relay,owner,joiner,joiner_receipts,joiner_rejection}.dart`
and `lib/services/hermes/hermes_e2e_gateway_add_code.dart`. Its correlated
`add_code_rpc`, `add_code_work_subscribe`, batched `add_code_offer_publish`,
terminal-first delivery and bounded bootstrap publication window are the model.
Its batch registers a route before delivering an encrypted offer; it does not
atomically publish two public records. Its queued work wake does not push a
cached ticket HTTP response to B. Those are additional r7 obligations below.

**2026-11-10 transport amendment:** The binding read WebSocket transport was removed; it was never implemented by any client. Binding reads use the HTTP status and evidence routes. Public `ticket/read` and ordinary member WebSockets are unchanged.

## 2. Encoding, paths and negotiation

All request/response/frame bytes are canonical UCJ-1 UTF-8, exact keys; no
duplicate/unknown keys, binary WSS, redirects or permissive decoders. `uint`
excludes negative zero and unsafe integers. Every ID is hex16, hash/key hex32,
signature hex64. Limits below are UTF-8 bytes, checked before crypto/allocation.
All paths require TLS and responses use `Cache-Control: no-store`. Public
endpoints never accept account login as proof of participation.

R creation flag is `TRUSTED_ADD_AUTO_ENABLED === "true"`. False stops new
discovery, group registration, publication and ticket admission with `not_found`,
before storage allocation for new work. It selects recovery-only negotiation
(§2.1), never refusal of the recovery handshake. Previously admitted exact
ticket retries may retrieve their saved result or reattach a bounded wait;
they cannot admit a different packet. Independent §5.2 terminal observation
also survives flag-off without prior packet admission. It MUST NOT disable saved
evidence reads, result delivery, cancellation or cleanup, or reinterpret a
pending selected mode. `TRUSTED_ADD_CODE_ENABLED` remains separately necessary
for creating the compatibility sibling; grouped r6 cleanup/read interpretation
must survive either creation flag going off. No flag grants crypto authority.

When its creation flag is on, C first sends the exact `add_auto_subscribe` in
r7 §3 on its ordinary admitted connector socket and accepts `add_auto_ready` or
the separate RecoveryReady below. The creation ACK promises **all** this
contract, including grouped admission, correlated RPCs, work wakes and result
waits. No optional subset or added ACK keys. C then sends work_subscribe (§6).
Creation readiness, WorkReady and §5.2 TerminalReady must all succeed before
advertisement; the probe follows WorkReady on the same correlated reader.
Reconnect repeats the applicable readiness handshake and WorkSubscribe, including
after DO eviction or retirement for an unknown RPC outcome. The socket
generation binds both ACKs; never reuse a previous socket's readiness.

A and every current survivor accept `trusted_add_auto_v1_r7` in encrypted
`protocol.accept`; saved acceptance binds signing identity and exact predecessor.
C includes the capability in encrypted `protocol_result.capabilities` only after
checking the whole set, its implementation completeness and R readiness. Recheck
at approval, prepare and commit. B's signed ticket-request is its acceptance.
Old A/C/R or an unnegotiated survivor means ungrouped r6 only. New A with old B
uses the exact r6 sibling and both SAS comparisons. B tries v7 first;
absent/unsupported discovery or an empty v7 locator bucket before r7 §3's
persisted selection boundary permits r6 discovery under §2.2. A positive v7
availability hint does not change that rule. Invalid/authentication failures
and selected-r7 failures do not grant fallback.

### 2.1. Recovery-only readiness

`UNBOUND_TRUSTED_ADD_AUTO_ENABLED === "true"` is C's creation flag. C keeps
its saved-work handlers, read decoders and journals running when it is false.
On each new ordinarily admitted C socket, it sends Subscribe if true, otherwise
RecoverySubscribe. These new frames are closed; **no key is added to either
frozen r7 negotiation object**:

```ts
type RecoverySubscribe = {type:"add_auto_recovery_subscribe",revision:7,
  confirmation:"bearer_v1",capability:"trusted_add_auto_v1_r7"};
type RecoveryReady = {type:"add_auto_recovery_ready",revision:7,
  confirmation:"bearer_v1",capability:"trusted_add_auto_v1_r7",
  channels:["ticket","status","survivor_evidence"],grouped:true};
```

Both requests and ACKs are ≤256 bytes. They use the same current-C identity,
ordinary admission, TLS origin, exact channel order and single socket reader as
Subscribe/Ready. No bootstrap, public or app socket can negotiate them. R does
not inspect whether saved work exists to choose an ACK: readiness leaks no group
existence and allocates only bounded socket attachment state, no group/route,
quota reservation or lifetime row. Since grouped creation requires an exact r6
sibling, R can return creation Ready only while **both** its r7 and r6 creation
flags are true. The deterministic response table is:

| C request | R r7/r6 creation flags | Exact successful ACK | Socket permission |
|---|---|---|---|
| Subscribe | both true | unchanged r7 Ready | creation and recovery |
| Subscribe | either false | RecoveryReady | recovery only |
| RecoverySubscribe | any combination | RecoveryReady | recovery only |

C accepts Ready only in reply to its Subscribe with its own flag still true;
RecoveryReady is a successful restricted result for either request. It then
sends the unchanged WorkSubscribe and requires the unchanged WorkReady with the
same request_id, in **both** modes. These two handshakes are sequential, each
with the existing 15000-ms absolute control deadline. No Rpc before WorkReady.
Neither ACK grants authority over a group. Repeating the same request on the
same socket returns the same ACK; switching request types is `forbidden`.
Readiness and work subscription are bound to that socket generation and admitted
C signing identity; clear both before reconnect. Restored hibernation attachments
must include the restricted mode and subscription or require fresh handshakes.
An unknown/malformed/mismatched/late ACK or timeout retires the socket and fences
pending consumers as in §6. An older R's not_found/unknown_operation/
unsupported_operation leaves saved work **unavailable/unknown**, retained for a
compatible R; it never authorizes raw RPCs, new work or selected-mode fallback.

Recovery-only is sticky for that socket. Turning a flag on requires a new socket
and both handshakes before creation advertisement. If R observes either creation flag turn
off on a creation socket, it fences creation at the operation's serialized
admission boundary (also after every cross-store await), sends TransportError
`{type:"error",code:"not_found"}` and closes 4400/`not_found`; an RPC already
being refused receives that error in its correlated RpcResult before close.
It never sends an unsolicited Ready/RecoveryReady. C clears readiness on this
error/close. If C's flag turns off, it first clears advertisement and fences local
creation, retires the socket, then uses RecoverySubscribe on reconnect. Any
in-flight mutation remains unknown until Inspect/evidence resolves its winner.
R enforces its flag even before C learns of the change; a stale creation ACK
cannot authorize a new relay allocation. Ordinary socket caps, live-session
exclusion, deletion fences, deadlines and all §10 budgets still apply.

On observing recovery-only, C serializes a local recovery fence with reservation,
approval, preparation and commit, using the durable generations in §6.2.
A saved committed winner is preserved. Every
other existing r7 group takes the existing capability-loss terminal transition
(`stale/stale_epoch`, local `upgrade_required`), including linked selected-r6
plan retirement; no new reservation, proof acceptance, approval, plan, proposal
or commit is made. Pending mode remains the selected revision, never r6 fallback.
This transition and erasure do not wait for R. C retains the exact saved public
snapshots/results/receipts and terminal/event outboxes; recovery may copy these,
but may not create a new participant, key slot or positive enrollment outcome.
A flag-off race may have a committed winner: transport refusal alone is never
proof that commit lost.

The exhaustive recovery operation table is §6.1. For A and B, creation-disabled
means no new offer, Put or discovery/ticket packet. Exact Register/Put replays
may return an already durable matching ACK **without writes or republishing**;
a partial registration journal may only be inspected/released, not completed
into a new live registration. Missing ACK/state remains unknown; cancel/expire
and obtain evidence. Previously admitted exact ticket retries/waits can retrieve
only the saved result until its existing deadline; no fingerprint/ordinal, ticket
selection or storage for new work is allocated. If only C's flag is off while R
is on, before R observes the socket retirement/recovery handshake it can still
receive in-flight opaque traffic under its last known permission; C MUST NOT
reserve it or generate a result. Once R observes restriction it refuses new
associated ticket fingerprints and omits that binding's records from discovery.
Exact admitted retries remain reads. Cleanup fences those groups.
No claim of instantaneous propagation between independent flags is made.
R also requires current C creation readiness for this binding/origin before new
Register/Put, record discovery or ticket fingerprint admission. RecoverySubscribe
serializes a restriction against the binding's existing origin associations;
R ACKs only after each saved origin coordinator enforces it. Use the existing
≤8 association rows and socket-generation journal, not a new group reservation.
During an unknown cross-store mode update, fail creation closed and reconcile
before ACK; recovery reads/cleanup stay independent. The binding has one active
r7 control generation: a later negotiation retires prior generation permissions,
so an old C socket or another A socket cannot publish through an obsolete lease.
Mode is reconstructed from authenticated socket attachments and these journals
across eviction; absent/unreconciled creation readiness permits recovery only. C flag loss is local immediately and remote when R observes the
retired socket/recovery handshake; an in-flight remote mutation is reconciled,
never asserted undone. A must obtain fresh creation eligibility before exposure.

**Apps and downgrade.** While C or either required R creation flag is disabled, or either
handshake is incomplete, C omits `trusted_add_auto_v1_r7` from every encrypted
protocol_result.capabilities it produces. It refreshes existing peers through
the ordinary protocol exchange; already sent capabilities are not a lease and
C rechecks creation on every request. No recovery capability is advertised to
apps and no field is added to protocol_result. A must not start a new r7 offer;
B with a persisted r7 selection must not rediscover or switch to r6. Both retain
read/cancel/reconciliation and local generation/rejection fences.

A creation-disabled app that retains the r7 implementation still sends its
identity/current-head-bound r7 protocol.accept: that acceptance proves decoder
support, not permission to create. C retains/refreshes it independently of its
own advertised creation capabilities. This permits §8.1 DeviceAdded outbox
fanout/catch-up, ordinary list/stream repair and DeliveryAck during rollback.
Saved evidence and cancellation do not depend on current r7 acceptance. A binary
downgrade must retain all r7 pending/evidence/cancel/event decoders, keys, intent
and dedup journals for a reused identity. An incompatible binary MUST NOT resume
that identity or provisional B; keep its protected state for a compatible binary,
or use ordinary owner removal and fresh enrollment. No decoder is invented for
an old app. If a current app withdraws acceptance, uncommitted work terminates;
DeviceAdded is deferred for the whole broadcast under §8.1, never dropped or sent
to an incompatible decoder. Already published envelopes keep their replay rules.
Ungrouped r6 creation, negotiation, SAS and wire bytes are unchanged. Saved
grouped r6 recovery uses §6.1, not an inferred exemption for ungrouped r6.

| Method/path | Exact request | Response | Limit/admission |
|---|---|---|---|
| GET `/e2e/v7/add-auto/availability` | no body/query | `{enabled:true}` (flag-off: not_found) | 128-byte response; discovery hint only |
| POST `/e2e/v7/add-auto/fetch` | `{locator:string}` | 200 `{records:Record[]}`; empty: 404 `{error:"unavailable"}`; absent/disabled: 404 `{error:"not_found"}` | 128-byte request; 1–4 r7 records, 160 KiB aggregate; §2.2 fallback only before context acceptance |
| POST `/e2e/v7/add-auto/ticket` | r7 TicketPacket request | `{pending:true}` or `{packet:TicketPacket}` | 10 KiB request / 80 KiB response; public ciphertext admission |
| POST `/e2e/v7/add-auto/ticket/wait` | `{packet:TicketPacket,wait_ms:uint}` | same ticket response | 11 KiB; wait_ms 0–25000 |
| POST `/e2e/v7/add-auto/ticket/terminal` | `{packet:TicketPacket,wait_ms:uint}` | 200 TicketTerminal or 200 TicketPending; errors §11 | 11 KiB request / 4096-byte response; observation only through original expires+600000 (§5.2) |
| GET `/e2e/v7/add-auto/ticket/read` (Upgrade) | no query/body | accepts `add_auto_ticket_wait` or `add_auto_ticket_terminal_wait` | origin-scoped public ticket-only WSS; one wait of either kind |
| POST `/e2e/v7/add-auto/status?binding=<gateway>` | EvidenceFetch | ReadPending or EvidenceResult | 2048-byte request / 270000-byte response; saved B or A |
| POST `/e2e/v7/add-auto/evidence?binding=<gateway>` | EvidenceFetch | same | same bounds; saved predecessor/proposal survivor |
| GET `/e2e/v1?binding=<gateway>&endpoint=<hex16>` (Upgrade) | frozen member admission | §3–§7 frames | existing ordinary member socket |
| GET `/e2e/v1?binding=<gateway>&endpoint=<hex16>&pair_id=<hex16>` (Upgrade) | saved grouped Pair route | frozen Pair frames, recipient-matched Notice | bootstrap-only; no App admission |

Origin-scoped paths accept no query keys. Binding paths require exactly one
`binding` and no other keys. Wrong method/query is `invalid_shape`. Origin is
the exact admitted HTTPS origin; v7 parsers never decode v6 objects. R6 HTTP routes
and schemas remain unchanged, including the old B POST/poll behavior.

### 2.2. Joiner discovery and fallback

Before accepting any r7 context, B MAY run r6 discovery on absent/unsupported
v7 discovery or an empty v7 locator bucket. Both have exactly the fallback
meaning in r7 §3. A prior 200 `{enabled:true}` is a discovery hint, not a promise
that this code has a v7 offer. Old r6-only owner → v7 availability succeeds →
v7 fetch is empty → r6 discovery → both human SAS comparisons is a supported
path. An old owner creates an ungrouped r6 offer; a new eligible owner supplies
the grouped r6 sibling. Both follow the unchanged full r6 SAS procedure.
Suppression can force SAS or denial, never silent completion.

These status/body pairs are exact, closed, content-free JSON schemas, using the
existing §11 ErrorCode set. Error bodies are at most 128 bytes here. The request
origin, method and path must match the pending TLS request; a response from
ticket/status/evidence or another request cannot be reinterpreted as discovery.

| Discovery response | Exact status/body | Meaning before context acceptance |
|---|---|---|
| Availability supported | 200 `{enabled:true}` | Continue to v7 fetch; no capability or completion authority |
| Non-empty fetch | 200 `{records:Record[]}`; 1–4 entries, existing size bounds | Validate the complete bounded response, then decrypt/check candidates; only a valid ticket can reach the persisted selection boundary |
| Empty fetch | 404 `{error:"unavailable"}` | No currently discoverable v7 records at this locator; MAY run r6 discovery |
| Absent/disabled discovery | 404 `{error:"not_found"}` on availability or fetch | MAY run r6 discovery |
| Unsupported discovery | 400 `{error:"unknown_operation"}` or 400 `{error:"unsupported_operation"}` on availability or fetch | MAY run r6 discovery |
| Other refusal | `{error:ErrorCode}` with its §11 HTTP mapping | Refusal, not empty/unsupported; bounded v7 retry or fail, never fallback from this response |

R MUST distinguish empty (`unavailable`) from absent/disabled (`not_found`),
including with both using HTTP 404. Empty means zero eligible published records
after the existing logical expiry/closure/creation-readiness filters, before any
client decryption. It does not identify why a record is absent. R never checks
the code or filters ciphertext based on whether B can open it. Storage errors,
missing ciphertext for an otherwise eligible saved record, partial/malformed
bucket state and quota refusal MUST NOT be encoded as empty: use the applicable
bounded error (storage inconsistency: `temporarily_unavailable`, 503).
Do not include locator, group, membership, counts, reasons or echoed inputs in
either empty or unsupported error bodies. No new route or wire error is added.

Non-empty buckets whose entries all fail authentication, code/scope checks or
expiry are **not empty**. B MUST retain that distinction when zero candidates
remain after validation. A malformed record/response, wrong status/body pair,
200 `{records:[]}`, bare 404, undecodable body, or `unavailable` on availability
also does not meet the exact empty-fetch rule. None grants fallback. More than
one usable ticket fails `protocol_conflict`; never select one arbitrarily.
One valid candidate among unrelated invalid/expired candidates may proceed only
after the whole response passes shape/size checks and the valid ticket passes
r7 verification. No invalid candidate supplies authority or extends a deadline.

For non-empty-with-no-usable-entry, malformed response, transport failure,
timeout or other refusal, B MAY retry v7 with bounded backoff within the original
code lifetime and local attempt budget, or fail the attempt. At the discovery
deadline it fails; no hot polling, lifetime reset or retry budget from a response.
A fresh exact empty/unsupported response before context acceptance may permit
fallback; a validation/transport failure itself never does. Where no authenticated
Window is known yet, retain the original local attempt deadline; never infer or
renew the owner's lifetime from an unavailable response or an invalid header.
Timeout is unknown; no discovery response proves noncommit or silently completes
r7. A failed discovery attempt has no r7 membership authority.

At r7 §3's boundary, save the valid decrypted ticket, immutable first request and
selected revision **before submission**, atomically with queueing that request.
Once an r7 context is accepted, B MUST NOT run r6 discovery for that code ever,
including after restart, expiry, subsequent empty/unsupported response, failure
or erased bearer. Only saved r7 retry/read/cancel/reconciliation remains. A
late discovery callback must recheck the durable selected mode/generation before
starting r6; failed persistence must block submission/fallback, not reset mode.
R6 selection likewise never upgrades; another mode needs a fresh owner action,
group and code. This rule does not add a wire field or weaken any crypto gate.

## 3. Exact schemas: grouped registration and publication

The following definitions are closed TypeScript-style schemas. Intersections
expand keys, not nested objects. `R6Header`, `R6Record`, `R6Offer`, `R6Ticket`
are exact r6 §19 objects; `RecordHeader`, `Record`, `Ticket`, `TicketPacket`
are exact r7 §5 objects. Every array below has a bound stated here; no `object`
placeholder is an extensible wire schema. Type names in code blocks are aliases,
not keys. Nullable keys are always present. Enum order in negotiation is fixed.

```ts
type Slot6 = {revision:6,ticket_id:hex16,pair_id:hex16,header:R6Header};
type Slot7 = {revision:7,ticket_id:hex16,pair_id:hex16,header:RecordHeader};
type GroupRoute = P & Window & {binding:gateway,request_hash:hex32,
  requester:Device,predecessor_epoch:positive,predecessor_hash:hex32,
  survivors:Device[],r6:Slot6,r7:Slot7};
type Register = {type:"add_auto_group_register",route:GroupRoute};
type Registered = {type:"add_auto_group_registered",group_id:hex16,route_hash:hex32};
type Put = {type:"add_auto_group_put",group_id:hex16,route_hash:hex32,
  r6_record:R6Record,r7_record:Record};
type Stored = {type:"add_auto_group_stored",group_id:hex16,route_hash:hex32,
  r6_record_hash:hex32,r7_record_hash:hex32};
type Inspect = {type:"add_auto_group_inspect",group_id:hex16,route_hash:hex32};
type Inspected = {type:"add_auto_group_state",group_id:hex16,route_hash:hex32,
  state:"registered"|"published"|"closed",
  r6_record_hash:hex32|null,r7_record_hash:hex32|null};
type Close = {type:"add_auto_group_close",group_id:hex16,route_hash:hex32,
  completed:boolean};
type Closed = {type:"add_auto_group_closed",group_id:hex16,route_hash:hex32};
```

`route_hash=H(GroupRoute)`. Both headers have the same origin, locator and exact
Window (maximum 120000 ms); r7 header group equals outer group. Ticket IDs,
pair IDs, record IDs and salts differ between siblings. `survivors` is the
complete ID-sorted predecessor app-device list (1–32), including A and excluding
C and B. `requester` is the exact current admin Device in it; predecessor equals
the admitted head. C verifies this against the owner-signed grouped request;
R verifies against the admitted public signed list. No owner secret, code,
invitation, label, acceptance or proof is clear relay metadata.

Only current C registers/closes; C and the registered original current admin A
may Inspect. Only that A puts. A's role/current signing identity is rechecked
after any await. A sends Put/Inspect directly on its admitted member socket;
C uses Rpc. Other new member frames are MemberFetch and WorkSubscribe, plus the
unchanged r7 negotiation. No bootstrap socket accepts these member commands.
Each registration reserves both live routes, two publication positions in the
shared locator bucket, both cleanup allowances, one binding-lifetime group
authorization row/receipt reservation and one possible plan slot. Registration
is not public discovery. Put compares exact registered headers, publisher,
route hash and both record hashes; it makes **both** records visible in one
origin transaction. Neither route accepts tickets before that transaction.
Registered state has both record hashes null; published has both nonnull;
closed retains either both saved hashes or both null. Closed never reopens.
Register/Put are bounded to 32768/85000 bytes; each record remains ≤40 KiB.

### Transaction boundary across origin and binding stores

R SHALL extend the **same origin coordinator that owns v6 admission**, using
separate v7 route/packet indexes and a private immutable group association for
the v6 slot. Separate independent origin objects cannot safely reserve the two
live binding slots, account budget or shared locator capacity. Do not implement
this as two successful legacy register/put calls with compensating deletion.

The binding DO first durably reserves the lifetime snapshot/plan capacity,
both Pair routes with the owner-bound original Window, and a registration
journal keyed by group/route_hash. Pair-route count still has the existing eight
live routes/binding ceiling; two siblings consume two. The origin coordinator
then atomically reserves both slots and records their shared group accounting.
An origin ACK permits finalizing the binding journal; Register ACK is sent only
after both records are durable. Origin reservations remain invisible and
nonredeemable until Put. A crash between stores is reconciled by exact Register
replay before any exposure; expiry drains orphan origin reservations. Binding
reservation is not released until origin closure/expiry is confirmed. A binding
deletion fence is rechecked after the cross-DO call; it prevents a late Put or
Register from resurrecting admission. C's own group/receipts are a separate
durable authority; the relay journal never claims enrollment atomicity.

Put's visible records and both ticket gates are one origin transaction. Binding
publication bookkeeping and the work wake are replayable notifications, never
prerequisites to C's authoritative reservation. C may redeem only a group for
which it has recovered an exact published origin state. All grouped r6 paths
check the private group gate/accounting; legacy registration/publication cannot
detach a sibling, change its deadline or obtain a third slot. Legacy deletion
may hide that advertisement but never cancels or frees its sibling reservation.

Grouped Pair admission is also gated by that saved association. The baseline
`PairingMailbox.publish` creates a route from an initial connector→A packet,
derives a ten-minute deadline and binds its device slot from the first bootstrap
packet. R7 MUST NOT inherit those defaults: registration creates both grouped
routes with the exact signed expiry, and ContextRegister fixes the selected
route's B slot only after C authenticated the ticket. An unassociated bootstrap
packet cannot claim that slot, close a route or mutate a group. Before Context,
only the saved C→A offer path is permitted; after selection only the selected
pair and saved B may exchange chain_request/chain_result before hello, then
hello/challenge/proof (§8.2). Both sibling Pair gates
obey C's group fences, and no bootstrap replay extends their original deadline.
This changes adapter admission for associated routes, never frozen Pair bytes.
Existing total bootstrap socket and per-pair socket ceilings also remain.

### Exposure, replay and unknown outcomes

1. A persists local intent, code, both signed requests and original Window;
   sends encrypted `trusted_add_auto_offer` with the existing group-create body.
2. C validates then atomically saves requests, association, both independently
   generated offers/tickets/secrets/nonces and exact outbound offer seal.
3. C completes Register; sends the encrypted offer_bundle (§8) to A. A verifies
   both offers/tickets against its requests, seals each record once and saves
   exact Put bytes before sending. The code is still unexposed.
4. A sends Put. C is woken, Inspect confirms exact hashes, and C durably saves
   its signed r7 group-ready plus exact notice. A verifies that signature,
   requests, offer hashes, Window, and its own exact Stored record hashes before
   exposing the shared code. Missing Stored is recovered by exact Put/Inspect.

An exact Register/Put retry returns its saved ACK without reallocating or
renewing time. Conflicting immutable bytes return `idempotency_conflict` with
no partial update. No fresh random material under the same action/group.
Capacity refusal before the origin commit publishes neither sibling. Timeout,
disconnect, malformed or mismatched ACK is **unknown**; fence the consumer,
reconnect, Inspect and replay identical bytes while live, or request C cancel.
After expiry never republish; obtain authoritative evidence. A new code requires
a new owner action after fencing the old intent. No automatic mode change.

## 4. Saved public authorization, before secret erasure

```ts
type Context = P & {binding:gateway,selected_revision:6|7,pair_id:hex16,
  offer_hash:hex32,packet_hash:hex32,joiner:Device,transcript_hash:hex32|null};
type ContextRegister = {type:"add_auto_context_register",context:Context};
type ContextRegistered = {type:"add_auto_context_registered",group_id:hex16,
  context_hash:hex32};
type PlanRoute = P & {binding:gateway,plan_id:hex16,plan_start_hash:hex32,
  pair_id:hex16,offer_hash:hex32,transcript_hash:hex32,
  predecessor_epoch:positive,predecessor_hash:hex32,
  survivors:{device:Device,proposal_key:hex32|null}[]};
type PlanRegister = {type:"add_auto_plan_register",route:PlanRoute};
type PlanRegistered = {type:"add_auto_plan_registered",group_id:hex16,
  plan_id:hex16,route_hash:hex32};
```

C only. Context (≤4096 bytes) requires the saved §5.1 TicketFenced snapshot
and an exact admitted entry in the selected revision; no other fingerprint
can become a Context. It is saved after C's atomic authenticated reservation
and before publishing its ticket result. Selected pair is the corresponding
registered sibling; joiner is distinct, nonmember, `admin:false`. Every field
is immutable except TH null→one fixed value. Context hashes ACK the complete
current snapshot, including that one-way update. R cannot select B from queued
ciphertext. Unauthenticated or invalid MAC/signature traffic cannot reserve or
terminalize. C's transaction fences both siblings before sending any result.

PlanRoute (≤16384 bytes) requires selected revision 7 and exact saved context,
nonnull TH, current predecessor and the complete sorted survivors from GroupRoute.
It is registered after durable plan preparation **before any connector or
survivor private key is staged**. It binds `H(Signed<plan-start>)`, not the later
plan-binding hash. At most one r7 plan per group. Proposal slots only advance
null→the accepted public encryption key; nothing else changes. Register each
accepted proposal durably before relying on its evidence recipient slot.
Exact snapshot retries and monotonic additions remain legal after offer expiry
and after head rotation; initial registration does not. Recovery-only further
restricts additions to already accepted public read slots under §6.1. Changed values conflict.
Historical replay never consults the current list to replace saved identities.

R retains GroupRoute, latest Context, PlanRoute, registration hashes and original
associations for the binding lifetime, not merely the bootstrap grace. A group
terminated before preparation still keeps A's authorization and its outcome
lookup. C retains actual signed outcome/evidence separately. Never evict either
store to admit a group. Saved public snapshots authorize only reads; authenticated
C registration does not prove a genuine commit to an endpoint.

R6 selection also registers Context and its **unchanged** r6 status/plan routes;
old B/survivors use exact r6 evidence and comparison rules. R7 PlanRoute is never
used to smuggle an r6 plan into an r7 result. A queries the r7 group outcome;
r6 success is delivered through its existing r6 status, not an invented r7 commit.
The creation-ready §6.1 bridge explicitly permits initial r6 StatusRoute and
EvidenceRoute registration under the original live r6 authorization checks,
within the group's shorter original Window. Recovery-only forbids either initial
plan registration or a new reservation; its read-snapshot repair is narrower.

## 5. Ticket delivery: push, long-poll and reconnect

```ts
type TicketWait = {type:"add_auto_ticket_wait",packet:TicketPacket,wait_ms:uint};
type TicketPending = {pending:true};
type TicketResult = {packet:TicketPacket}; // result ciphertext length 32784
type TicketPoll = {type:"add_auto_ticket_poll",group_id:hex16,after:uint,limit:uint};
type TicketPackets = {type:"add_auto_ticket_packets",group_id:hex16,
  after:uint,next:uint,more:boolean,packets:{admission:uint,
    revision:6|7,packet_hash:hex32,packet:R6TicketPacket|TicketPacket}[]};
type TicketStore = {type:"add_auto_ticket_result",group_id:hex16,
  packet_hash:hex32,packet:TicketPacket};
type TicketStored = {type:"add_auto_ticket_result_stored",group_id:hex16,
  packet_hash:hex32,request_id:hex16};
```

`R6TicketPacket` is exact r6 §19 request packet, not an r7 packet with revision
changed. TicketPackets is C-only, limit 1–8; revision selects the exact decoder.
Each item hash is H(request packet). In the shared origin admission transaction,
each **new fingerprint** receives an immutable group-wide `admission` ordinal
1–30 across both siblings. Exact retries keep that ordinal and fingerprint;
they still charge attempt budgets. Persist the ordinal/high-water mark through
DO eviction; never renumber, reuse or wrap it. Cursor fields are integers 0–30.
`after:0` starts a scan. A page returns the earliest ≤limit queued requests with
`admission > after`, strictly ascending, nonconsumingly, within 90000 bytes.
Response `after` echoes the request; `next` equals the last returned admission,
or `after` for an empty page. `more` is true iff additional queued entries exist
above `next` at that transaction snapshot; it requires a full, nonempty page.
A cursor above the saved group high-water mark is `invalid_shape`. C correlates
group, echoed cursor, increasing ordinals and count ≤ its requested limit before
advancing. The cursor is an observation position, never authorization or an ACK.

Invalid requests may remain queued. C caches refusals locally by packet hash
until original expiry, bounded by 30 group attempts, and advances through them
using `next` even when the entire page was refused. Poll never deletes a request,
refunds attempts or frees fingerprint capacity. C advances only after every
returned entry has a saved refusal or durable accepted reservation/result; a
crash before that point replays the page. Continue while `more`; a later wake
resumes from the last handled cursor, so requests admitted after the snapshot
are visible even if `more` was false. Reconnect may resume a durably saved cursor
or scan from zero with saved refusal deduplication; a cursor cannot transfer to
another group. Lost replies replay the same `after`; concurrent admissions may
extend the page but cannot reorder or replace an existing fingerprint. No hot
loop at a full refused first page. For example, eight invalid requests followed
by an honest ninth return admissions 1–8 with next=8/more=true, then admission 9
with next=9/more=false. Admission remains possible within 6/minute and 30/lifetime
by spreading the nine submissions across two minute windows.

An exact accepted packet returns the one already saved success seal while live.
A different valid admitted r7 packet gets §5.1’s authenticated terminal refusal,
never another successful result, Context or reservation. Invalid packets remain
local refusals only. Unadmitted late packets get a transport `pair_used`, which
is not authenticated terminal evidence. They independently observe §5.2; an
authenticated cancelled/expired notice ends the attempt with that group outcome,
never pair_used. Relay selection alone is insufficient.
A queued invalid packet never burns an honest group.

HTTP ticket admits once and returns immediately; ticket/wait and TicketWait
admit once then attach a bounded waiter to that same packet hash. `wait_ms`
0–25000, clipped to original expiry, never extends enrollment. One active wait
per packet/socket or HTTP request. Cached result returns immediately; otherwise
the socket sends `{pending:true}` only at wait expiry, or pushes `{packet:...}`
as soon as the durable result is stored, then removes that waiter. One WSS wait
at a time makes the unchanged pending response unambiguous. Resubmit after
pending with bounded backoff; no permanent public subscription or hot polling.
Each admission/retry counts the same group ticket budgets, even exact retries;
delivery and waiter attachment do not count a second attempt. C poll/result
frames are forbidden on the public ticket socket.

### Public ticket socket admission and deadlines

R enforces an **origin-wide ceiling of 64 ticket read sockets** and 16 per
origin/IP **at upgrade**, before any packet or wait attaches. Count every
accepted socket, including first-frame, idle, waiting and closing sockets,
independently of the 64/origin active-waiter ceiling. The origin coordinator
atomically reserves a slot before returning 101; capacity refusal is HTTP 429
`{error:"quota_exceeded"}` with no socket allocation. Reconstruct accounting from
live socket attachments across hibernation/eviction, including unfinished
upgrades, or refuse new upgrades until accounting is reconciled. IP rotation
cannot bypass the aggregate count. Release a reservation exactly once after
upgrade failure or actual socket close; an overdue but still open socket counts.
Bound upgrade completion itself to 5000 ms, releasing failed upgrade slots.

The first complete, valid TicketWait must be admitted within **5000 ms of
upgrade acceptance**. Partial frames, malformed packets, ping/pong, unrelated
frames and failed admission never renew a deadline. Invalid first/subsequent
frames receive TransportError when possible and close with 4400/`invalid_shape`;
quota/refused admission sends its exact TransportError then closes with
4408/`quota_exceeded` or 4400/that fixed ErrorCode, respectively. A successful
wait uses only min(admission time + wait_ms, original expiry), at most 25000 ms;
it suspends the inter-wait idle clock, never the original enrollment deadline.
Result or pending delivery releases the waiter and starts a **5000-ms idle
deadline** for the next valid TicketWait. When a wait expires, this idle deadline
starts at its scheduled expiry even if the callback runs late. A second wait
while one is active yields `request_in_flight` and closes; it cannot reset the
first wait or spend another waiter slot. Transport controls carry no new JSON
body beyond the defined TransportError and existing ticket result/pending.

At first-frame/idle deadline equality, close with 4408/`idle_timeout`; this is a
fixed close reason/local diagnostic, not a new ErrorCode or evidence of noncommit.
Only valid admitted waits change phase. Timer/alarm and every serving path enforce
deadlines using trusted monotonic elapsed time; backward wall time, hibernation
or timer delays cannot renew them. Expired waits enter idle with the original
scheduled deadline; after deadline+5000, close even if no timeout frame was sent.
First-frame/idle timers, close callbacks and upgrade/attach races are serialized
with admission. Logical deadlines are enforced before accepting new frames or
result delivery; a late result stays cached for exact reconnect retry. Socket
expiry marks the socket **closing**, rejects further waits/delivery, and requests
transport closure once. It MUST retain both origin and IP socket reservations
until the actual close callback; sending a close frame, running an expiry sweep
or awaiting a close is not closure. Repeated expiry sweeps cannot free or renew
this reservation. Socket closure releases any waiter once without deleting fingerprints, refunding
attempts, cancelling C's operation or changing its cached result. B preserves
its exact packet/mode and uses bounded HTTP wait or reconnect/backoff on closure.

C authenticates ticket scope/MAC/B signature and original deadline before its
atomic reservation. Under §5.1 it saves exactly one successful sealed r7 ticket result and Context,
plus the separate bounded per-admitted-ticket refusal outbox,
including the complete owner-signed request, before TicketStore. R requires
saved Context's selected revision 7, packet hash and ticket/request IDs matching
the queued request. Stored ACK follows durability; exact retries reuse ciphertext,
changed seals conflict. For revision 6 C uses unchanged `add_code_ticket_result`;
the common coordinator still applies the group fence and aggregate counters.

Connection loss never generates a fresh packet. B persists its packet and mode
before first submission and resends exact bytes on reconnect; the cache survives
DO eviction. C reconnect drains durable queues even if every wake was lost.
Result loss after expiry is reconciled by signed evidence once B has saved the
group/binding/predecessor and signing identity. Before obtaining that context,
B has no independent enrollment evidence: use §5.2 for cancelled/expired group
observation even without Context; otherwise preserve unknown, never fabricate
an offer/receipt or reconstruct secrets from relay data.

### 5.1. Authenticated loser refusal

A **loser** here is a different, valid r7 ticket request that R actually admitted
for the group before its admission fence, while exactly one request wins C’s
reservation. It may be another Device or another packet from the same Device.
It receives terminal **refused / pair_used** for its own request, not a group
terminal receipt. The winner can be r6 or r7. Exactly-one-winner authority is
unchanged: only C’s reservation transaction selects; R’s latch, ordinal, ACK or
error never selects or authenticates a winner. **winner cancellation never promotes a loser**:
the group stays consumed/reserved/terminal under r7, even if no commit occurs.
A retry/new join needs a new owner action, group and code.

The existing TicketStore is exclusively the successful winner’s packet. Add
these closed C-only inner Rpc operations (not public commands):

```ts
type TicketFence = {type:"add_auto_ticket_fence",group_id:hex16,route_hash:hex32};
type TicketFenced = {type:"add_auto_ticket_fenced",group_id:hex16,route_hash:hex32,
  through:uint,inbox_hash:hex32};
type TicketRefusalStore = {type:"add_auto_ticket_refusal",group_id:hex16,
  packet_hash:hex32,packet:TicketPacket};
type TicketRefusalStored = {type:"add_auto_ticket_refusal_stored",group_id:hex16,
  packet_hash:hex32,request_id:hex16};
type TicketRefusalBody = P & {request_id:hex16,ticket_hash:hex32,
  packet_hash:hex32,device:Device,state:"refused",reason:"pair_used"};
type TicketRefusal = {body:TicketRefusalBody,auth:hex32};
```

Fence/Fenced ≤512 bytes; through is 0–30. RefusalStore ≤81920 bytes;
RefusalStored ≤512; decrypted TicketRefusal ≤2048 before padding. Device is the
loser’s exact own nonadmin Device. Every field is mandatory; no nullable or
extensible payload, winner Device/name/key/fingerprint, selected revision,
offer/invitation, plan, transcript, list, receipt, metadata or explanation is
included. `packet_hash` is H(the loser’s exact request packet), not the winner.
The body is a **new adapter-only** result variant, never an added state/key in
r7’s frozen successful ticket-result or terminal-receipt. Public HTTP/WSS result
wrappers and TicketPacket header/length stay exactly §5; no new public route.
Decoder dispatch uses the decrypted exact body’s `state:"refused"` and then its
complete closed schema; absence of state invokes the unchanged success schema.
Unknown states, extra keys, mixed success/refusal fields and wrong auth fail
closed, never fallback. No enum/payload is introduced into r6.

**Admission fence and atomic selection.** On the first valid candidate, C saves
that candidate identity/hash in its protected pre-reservation journal and sends
TicketFence. This candidate is not yet a reservation, has no Pair admission or
result, and cannot advance hello, approval or commit. In the same origin
transaction domain as BOTH siblings’ ticket admissions, R sets an irreversible
no-new-fingerprint latch, hides both advertisements, snapshots the complete
inbox’s high-water mark and saves the exact Fenced ACK. No creation/quota refund,
row deletion, Pair closure or lifetime extension occurs. Existing request bytes,
ordinals and results remain. An admission racing this transaction is either in
the snapshot or is rejected without allocation with transport `pair_used`.
Exact admitted retries/waits remain reads with the existing attempt charges.
Reuse of `(ticket_id,request_id)` with different packet bytes conflicts before
allocating a new ordinal, including across HTTP/WSS and restart.

```text
inbox_hash = H([{admission:uint,revision:6|7,packet_hash:hex32}, ...])
```

The list contains **every** admitted entry in ascending contiguous ordinals
1..through, across r6+7, including invalid packets, with at most 30 entries.
Packet hashes are independently recomputed. Fenced binds group and route_hash;
an exact repeated Fence returns its saved ACK, including after Close within
metadata retention. It never recaptures a new snapshot or reopens admission.
Initial Fence requires creation-ready current C, published live group, original
expiry and current control generation. Recovery permits saved ACK replay only.
An absent/mismatched/unknown ACK forbids reservation: retire the consumer/socket,
reconnect and replay Fence, or terminate/reconcile at the original deadline.
Inspect alone cannot substitute for the Fenced commitment.

C re-scans from ordinal zero through the saved `through` using existing ≤8-entry
pages and verifies the complete commitment, with no omissions, gaps, duplicate
packet hashes or (ticket_id,request_id) identities, or entries beyond through. Its first authenticated candidate must still be the
first valid entry in its serialized handling order; freeze that order/candidate
in the journal, never race asynchronous crypto completions to choose another.
Every candidate receives the original revision-specific HPKE, scope, MAC,
signature, distinct-nonmember Device and live deadline checks. Invalid traffic
gets a bounded local invalid_proof journal entry only, not pair_used evidence.
A different valid r7 entry gets a refusal seal addressed to its **own** signed
Device.enc_key. Invalid r6 entries remain invalid; a losing r6 client keeps the
unchanged r6 refusal behavior and cannot decode the new r7 body. An r6 winner
still completes both human SAS comparisons, never automatic r7 consent.

C prepares all eligible r7 refusal seals while secrets are live. It then commits
**one atomic local transaction** containing the first valid reservation, immutable
frozen inbox/candidate/order, winning success seal, Context/public snapshot,
invalid-entry dispositions and every valid r7 loser’s exact refusal seal/outbox.
Recheck original deadline, current predecessor, creation/recovery/cancel
and socket generations in that transaction after all crypto awaits. On any seal,
capacity, persistence or fence validation failure, no reservation or result is
released. C may retry saved work while live or terminate; it cannot reserve
first and leave unauthenticated/unsealed losers for after erasure. Transient
candidate/crypto preparation never becomes enrollment authority.
C’s handled cursor advances only with these durable dispositions. Winner-result
delivery (including an `auto_ticket_delivered` marker) MUST NOT skip this scan
or discard the refusal outbox. All result stores use existing work budgets,
terminal-first scheduling and one reader/RPC deadline; no increased concurrency.

This ordering bounds the set of losers before any winner exists, so commit,
cancel, expiry or capability loss can erase all original secrets immediately
without waiting for R or losing a required refusal. If termination wins before
atomic reservation, there is **no selected winner/loser race outcome**: §5.2
provides authenticated cancelled/expired observation only for its fenced
no-admissions branch, without a Context; never invent pair_used. If any packet
was admitted before termination, preserve its existing result/status path;
absent evidence stays unknown. This is distinct from claiming an authenticated loser race outcome.
The admission latch alone can reduce availability; it cannot burn C’s group
cryptographic authority, choose a winner or justify a success/refusal.

**Authentication without a winning offer.** B already trusts its selected
Ticket.bootstrap_enc as the request recipient. Authenticate C’s possession of
that existing X25519 private key independently of the shared ticket_key. Let
skT be that original bootstrap private key; skB be the losing Device’s saved
independent encryption private key; TH be H(Ticket), PH be H(request packet).
These are raw hashes in the following byte constructions:

```text
Z = X25519(skT, B.enc_key) = X25519(skB, Ticket.bootstrap_enc)
salt = SHA256(A7("ticket-refusal-salt") || raw(TH))
Kref = HKDF-Expand(HKDF-Extract(salt,Z),
                  A7("ticket-refusal-key") || raw(PH),32)
auth = HMAC-SHA256(Kref,A7("ticket-refusal-auth") || C(TicketRefusalBody))
refusal plaintext = pad({body:TicketRefusalBody,auth:hex32},32768)
HPKE info = A7("ticket-result") || raw(TH)
HPKE AAD = C(the losing request's exact HpkeHeader)
```

Use the frozen HPKE base suite, fresh result ephemeral and sequence zero,
sealed to B.enc_key; enc is hex32 and ciphertext is hex32784 as for success.
No HPKE auth mode or changed frozen constructor. Reject invalid/all-zero DH
and compare auth in constant time. The three new refusal labels are disjoint
from all frozen signature/MAC/KDF labels. Delete Z/Kref/ephemeral preparation
material after the seal is safely saved or the attempt aborts; neither is a
new retained bearer. skT/ticket_key retain the existing commit/termination
erasure deadline; only exact ciphertext/public associations survive at C/R.

HPKE base mode alone is not sender authentication; a ticket_key-only MAC would
allow another code holder to forge refusal. The static DH authenticator lets
B, using its saved skB and ticket public key, verify C’s bootstrap-key possession
without receiving the winner’s offer, fetching a chain through the winner’s
Pair or revealing a nonce. This is ticket-relative designated-recipient
authentication: B itself can compute the tag; it is **not** a transferable signed
receipt, owner/root assurance, proof that the winner committed, membership or
historical authorization. The inherited counterfeit-ticket/root limitation
remains. A malicious relay can withhold or lie about its admission; it cannot
forge this tag for B without skT/skB. A competing code holder with only Ticket
and its own private keys cannot forge it for another B.

**Relay cache and catch-up.** R first requires current admitted C and the exact
saved group association, Fenced inbox and Context. The refusal’s packet_hash
must be an r7 entry in that frozen admitted inbox, different from Context’s
winning packet_hash (even if selected_revision=6); all outer/header group,
origin, ticket and request IDs must equal that losing request. R repeats checks
after cross-store awaits/deletion fences. It cannot inspect the encrypted
Device/auth/state: C owns those checks and the pre-reservation transaction.
No caller-supplied losing identity can register a Context, read slot or plan.
An unadmitted request, the winning hash, wrong sibling/header/group or missing
Context is refused without allocating a result. The slot accepts exactly one
immutable result kind and seal; exact retries return the same stored ACK,
changed kind/seal conflicts. A refusal can never replace the winner result,
and TicketStore still requires Context’s selected-r7 winning fingerprint.

Store and RefusalStored ACK follow durability, then wake attached HTTP/wait/WSS
clients with the exact existing `{packet:TicketPacket}`. Failure to push leaves
the cache and C’s outbox intact. Reconnect resends B’s saved identical request
packet, no fresh request ID/ephemeral; same attempt/IP/waiter budgets apply,
without a second admission ordinal. R returns only that packet’s own cached
result. It never returns the winning seal or winner metadata for another hash.
C reconnect replays unfinished exact refusal stores after snapshot repair,
including after winning delivery, Close, commit, cancellation, restart, flag-off
or secret erasure. No new refusal is generated in recovery. An older implementation that saved a
winner without this all-seals transaction cannot backfill after erasure: keep
that missing loser outcome unknown and fail qualification/advertisement. If Context mirroring
was interrupted, its pre-fence public snapshot is repaired under §§6.1–6.2;
missing authority remains unavailable, never synthesized.

Both Close forms fence new admission and may delete request ciphertext, but
retain refusal seals and their original per-slot public hashes/headers until
**original offer expiry**, no grace or renewal. Saved pre-erasure refusal stores
may still fill those reserved slots after Close until that same deadline.
R and C expire these transient seals/entries at original expiry; binding deletion
revokes immediately. The local B terminal evidence already verified before
expiry remains protected local history/rejection evidence. B may re-verify its
saved exact refusal locally after expiry; a newly received network response at
or after expiry is not a promise of fresh transport access. No historical
EvidenceFetch/MemberFetch/Pair authorization is granted to losers. A B which
misses all §5.1 delivery before expiry cannot be fabricated refused; absent
a valid §5.1 refusal it remains unknown/unavailable; §5.2 is cryptographically
disjoint from this admitted-packet branch and cannot replace that refusal; malicious withholding/offline time is no liveness guarantee.
Public `pair_used` for a genuinely unadmitted late packet is transport refusal
only; it cannot satisfy the clean authenticated-loser terminal condition.

**B projection.** After HPKE open, exact schema, static-DH auth, saved
Ticket/request/header/packet-hash/own Device correlations and local operation
generation checks, B atomically saves the verified refusal and terminal
`state:"refused",reason:"pair_used"` with its rejection/operation journal.
It then stops all ticket/status waits, blocks chain/hello/approval/install/content
and releases provisional secrets through the existing erasure journal. The UI
ends in the specified clean “this code was already used” state using localized
copy; this contract adds no layout. No owner/winner details are displayed.
Exact duplicates are idempotent; pending, timeout, transport pair_used, stale
callbacks and even a later winner cancellation cannot clear/regress refusal
or start r6 fallback. A different seal/kind for the same request conflicts;
retain refusal and diagnose. Persistence failure does not mark terminal or
expose content; preserve visible unknown/rejection and retry local persistence.

| Crash/failure boundary | Required restart/reconciliation |
|---|---|
| Before candidate save or initial Fence transaction | No reservation; ordinary bounded polling/cancel/expiry, no loser claim |
| After R latch, before ACK/candidate scan | Exact Fence replay gets same through/hash; no reopen or new fingerprint; original expiry/cancel/recovery may terminate with no winner |
| During frozen scan/crypto, missing packet, bad commitment, storage full | Restore saved candidate/order; complete exact snapshot or abort with no reservation/result; invalid entries never burn; no partial all-seals commit |
| At atomic reservation/all-seals transaction | Either no winner/results, or one winner plus every eligible refusal; partial transaction is forbidden |
| After transaction before Context ACK | Replay saved public Context then all exact stores; cancellation/expiry/flag loss can erase secrets immediately; no reseal |
| Before/after refusal store durability or ACK/push | Exact replay and cache return identical bytes; ACK before durability forbidden; attached waiter race serialized |
| Winner result delivered, then commit/cancel/Close/restart | Continue refusal outbox; original losing decisions/seals unchanged; no promotion, no second successor |
| B disconnect, timeout, malformed/forged result | Same saved packet with bounded backoff until original expiry; not terminal until authenticated; selected mode unchanged |
| B verification/local terminal transaction/erasure interrupted | No partial projection; durable refusal survives restart and duplicates; local journal drains erasure, no content |
| Original expiry/deletion/destroyed storage | No new §5.1 refusal result/delivery after deadline; independent §5.2 group observation may continue through grace; absent evidence unknown; verified local refusal stays terminal; bounded cleanup never restores authority |

```mermaid
sequenceDiagram
  participant W as Winning joiner
  participant R as Relay R
  participant C as Connector C
  participant L as Losing joiner
  W->>R: immutable ticket request
  L->>R: different valid ticket request (both admitted)
  R-->>C: wake, bounded pages
  C->>C: validate first candidate, save pre-reservation order
  C->>R: TicketFence
  R->>R: atomic both-version latch + complete inbox commitment
  R-->>C: TicketFenced (through, inbox_hash)
  C->>R: scan all frozen pages, including later tickets
  C->>C: validate all; atomic one reservation + winner seal + every r7 loser seal
  C->>R: ContextRegister
  C->>R: TicketRefusalStore (loser's own packet hash/seal)
  R->>R: durable per-admitted-slot refusal
  R-->>C: TicketRefusalStored
  R-->>L: existing result push / wait response
  L->>L: HPKE + bootstrap DH auth + own packet/generation, durable terminal refused
  C->>R: winning TicketStore (or frozen r6 bridge)
  R-->>W: only winner's success result
  Note over C,L: Winner cancel/commit/Close never changes refusal
  Note over R,L: Lost push reconnects with identical packet; cache until original expiry
```

```mermaid
stateDiagram-v2
  [*] --> Candidate: first valid candidate, no reservation
  Candidate --> FenceUnknown: fence ACK lost/mismatched
  FenceUnknown --> Frozen: exact saved ACK replay
  Candidate --> Frozen: durable matching fence
  Frozen --> Frozen: complete scan or restart same snapshot/order
  Candidate --> NoRaceOutcome: cancel/expiry/recovery wins
  FenceUnknown --> NoRaceOutcome: deadline/deletion, no authority
  Frozen --> NoRaceOutcome: incomplete/bad snapshot, capacity, cancel/expiry/recovery
  Frozen --> AllSealsDurable: atomic one reservation and all valid loser seals
  AllSealsDurable --> StorePending: Context repair then exact stores
  StorePending --> StorePending: offline/crash/unknown ACK, retain keyless outbox
  StorePending --> Cached: store durable, ACK then push
  Cached --> Cached: exact retries, missed push, Close or winner cancels
  Cached --> VerifiedRefused: B authenticates and commits own terminal journal
  Cached --> ExpiredUnknown: no B delivery before expiry/deletion
  StorePending --> ExpiredUnknown: expiry/deletion/missing store
  VerifiedRefused --> VerifiedRefused: restart/duplicate/later pending/winner cancellation
  Cached --> BBlocked: malformed/auth/hash/generation mismatch
  BBlocked --> Cached: exact bounded retry while live
  Cached --> BBlocked: local terminal persistence fails, no projection/content
  NoRaceOutcome --> [*]: signed group evidence or section 5.2 notice; absent evidence unknown, never inferred race
```

A new packet after Frozen is never admitted; transport pair_used may trigger
independent §5.2 terminal observation but is never its evidence;
that edge changes neither the diagram’s reservation nor an existing refusal.
Every edge above maps to §11’s fixed codes. C reports ticket progress at candidate,
fence, frozen-scan and all-seals-durable, and result-store progress with counts
only. B’s terminal projection emits `add_auto.ticket.blocked` / `pair_used`;
a duplicate only increments a count. Invalid refusal auth is blocked/invalid_proof;
timeout is timedOut/delivery_unknown; missing local save is failed/local_store_failed.
Report start/terminal with the existing local operation ordinal and durations.
Never log winner/loser IDs, fingerprints, tags, keys, packet bodies or exception
prose. Adapters must assert diagnostics/redaction for each boundary; pure
reference throws remain the boundary’s responsibility.

Qualification MUST record reached milestones (D5 against **R11**): both distinct
requests actually admitted, both valid at C, Fenced snapshot complete, one
reservation/all-seals durable, refusal durable at R, and loser authenticated plus
terminal projection durable. Also prove at most one committed successor. A
failure before the race is a **coverage failure**, not proof of either race
outcome; logs contain milestone enums/counts only. Fault schedules repeat each
boundary with winner cancellation before commit and after commit, one lost push,
C/R/B restart, flag rollback, stale socket generations and exhausted budgets.

### 5.2. Authenticated group-terminal observation

**The pre-admission case is a group outcome, not a winner/loser.** B may have
selected and persisted a genuine ticket/packet while owner cancellation or the
original expiry wins before R ever admits it, or while C has no reservation.
R's published-state guard then rejects positive work. A bare pair_used, expired
route, deleted record, timeout or owner UI state cannot authenticate noncommit.
This section supplies a bounded independently verifiable notice only for an
**atomically fenced no-admission/no-reservation branch**. Its signed
`disposition:"no_admissions"` is mandatory: C has irrevocably prohibited every
packet outcome, R has fenced both siblings with lifetime admission count zero,
and no packet under either sibling can ever acquire a winner/loser outcome.
A group with any admission, reservation, Context, winner result or loser seal
is ineligible, including when B has not yet received any of those facts.
The existing admitted-loser result and its clean refused/pair_used projection
remain exactly §5.1. Cancellation/expiry after reservation never issues this
notice and never substitutes it for a withheld/unverified loser refusal.

C's own durable branch is the security boundary, not R's assertion or the
unsigned per-packet wrapper. Before processing **any** admitted packet (including
invalid or r6 traffic), C irreversibly records `packet_outcomes` with its
cumulative admitted journal. That same transaction invalidates terminal
preparations and journals immediate skG erasure: the terminal signer is never
needed on the packet-outcomes branch. Do not release packet outcomes before
that irreversible fence/erasure journal is durable. Before durably saving or
releasing a terminal candidate C
instead atomically chooses `no_admissions` only from untouched `undecided`, with
zero locally observed admissions, no reservation, no Context, no prepared/saved
result and no pending packet-processing authority. The latter branch permanently
fences all delayed/asynchronous admission, validation, reservation, result and
Context commits. Every such commit rechecks this branch after awaits. Neither
restart, erasure, queue cleanup, cancellation nor expiry resets it. Prepared
crypto outside the transaction is never released. A malicious R can lie about
its own admissions, but cannot make C sign a terminal notice in a group where
C has issued, or can later issue, a packet outcome. Thus a B with a withheld
loser result cannot authenticate a substitute notice even with no local Context
or admission knowledge. No new trust in R is used to establish that disjointness.

The stricter rule has an explicit availability cost: if R admitted even one
packet which C never handled, or only invalid/r6 packets, the empty-fence gate
below fails and no notice is released. Ordinary status/result recovery remains;
pre-context B without its own authenticated evidence stays unresolved. Do not
relax the signed constraint to improve this case or call it a loser. Any future
post-admission terminal mechanism needs a separately reviewed C-authenticated
packet eligibility construction; it is outside this contract.

#### Terminal verifier bound before publication

At group creation C generates an independent CSPRNG 32-byte Ed25519 terminal
signing seed `skG`. It is used for this group's terminal notice only, never
transport, invitation, owner, membership, success or loser signatures. With
`pkG=Ed25519.public(skG)`, newly issued adapter-qualified r7 tickets MUST use:

```text
terminal_scope = P & {origin:string,verification_key:hex32} // verification_key=pkG
ticket_id = first 16 bytes of SHA256(A7("terminal-ticket-id") || C(terminal_scope))
notice signature = Ed25519(skG,A7("group-terminal") || C(GroupTerminalBody))
```

This is an explicit issuance exception to r7 §2's independently generated IDs:
the ticket ID is a pseudorandom 128-bit commitment from a fresh independent seed,
collision checked before any exposure, not a caller-selected ID. No existing
Ticket/Record/offer/request schema, HPKE/KDF/signature construction or frozen
byte/vector is changed. Every newly generated r7 offer/ticket-request naturally
hashes its actual new Ticket. R6 ticket issuance is unchanged. An old r7 ticket
whose ID has no saved corresponding terminal key cannot be upgraded/backfilled;
retain its old unknown/read behavior and fail current adapter qualification.
The frozen Ready/RecoveryReady objects gain no keys. To distinguish an old
Round-8 R, C additionally sends TerminalProbe as a correlated Rpc after WorkReady,
before advertisement or any new grouped Register/Put. Its disposition echo
distinguishes this contract from the unsafe broad Round-9 notice policy.
TerminalReady is mandatory
for **current adapter creation**, including discovery/ticket admission under that
C control generation; R enforces this on both siblings and A's Put path, after
cross-store awaits. Probe is read-only current-C negotiation, available with
either readiness mode and all creation flags off; it reveals no saved-work
existence and allocates no group/quota row. Its exact closed inner frames are:

```ts
type TerminalProbe = {type:"add_auto_terminal_probe",revision:7,
  disposition:"no_admissions"};
type TerminalReady = {type:"add_auto_terminal_ready",revision:7,
  disposition:"no_admissions"};
```

Both are ≤128 bytes. The invalid_shape compatibility rule applies only to
this exact probe and its correlated error, never discovery, packet validation
or an already selected group. R returns the exact Ready for an exact repeated probe on
that socket. Correlate Rpc request ID/type and current socket generation, with
the existing 15000-ms deadline/retirement rules. Probe success never promotes
RecoveryReady to creation. Discard the support bit at disconnect/retirement;
reconnect repeats the probe before new creation. No raw/public/app probe or
unsolicited Ready is accepted. Older R's correlated unknown_operation/
unsupported_operation/not_found, or a Round-9 R's correlated invalid_shape for
this exact disposition-bearing probe, means this adapter is unavailable for new
creation: C omits trusted_add_auto_v1_r7, new owner actions use ordinary r6, and
saved r7 work keeps its selected mode/read/recovery journals. Timeout or malformed
ACK retires the socket; neither is support. Missing probe support does not
prevent compatible older saved-work recovery through its existing operations;
new group-terminal outboxes remain unknown until a capable R is available.
Old/incomplete C with new R cannot create/publish a grouped offer without the
probe; ungrouped r6 is unchanged. Apps never infer support from version strings,
HTTP availability or the older Ready alone. A missing/wrong disposition echo
is malformed, not support. Old broad
Round-9 notices fail the new closed signed body; they cannot be retrofitted or
accepted via legacy decoding. No probe grants enrollment or allows an already
selected group to fall back.

The commitment prevents R or another code holder, who knows ticket_key and can
HPKE-seal arbitrary bytes to B, from substituting a terminal signer for B's
**already saved exact Ticket**. Authentication uses standard Ed25519 plus a
128-bit second-preimage commitment, not a ticket-key MAC, retained skT, or a new
signature scheme for X25519. It authenticates C's creation-time terminal-key
possession relative to that Ticket; the inherited counterfeit-ticket/root
limitation before selection remains. It supplies no genuine-root assurance.

#### Closed schemas and correlation

```ts
type GroupTerminalBody = P & Window & {origin:string,ticket_id:hex16,
  ticket_hash:hex32,disposition:"no_admissions",state:"cancelled"|"expired",
  reason:"user_cancelled"|"pair_expired"};
type GroupTerminal = {body:GroupTerminalBody,verification_key:hex32,
  signature:hex64};
type TerminalFence = {type:"add_auto_terminal_fence",group_id:hex16,
  route_hash:hex32};
type TerminalFenced = {type:"add_auto_terminal_fenced",group_id:hex16,
  route_hash:hex32,through:uint,inbox_hash:hex32};
type GroupTerminalStore = {type:"add_auto_group_terminal",group_id:hex16,
  route_hash:hex32,notice:GroupTerminal};
type GroupTerminalStored = {type:"add_auto_group_terminal_stored",group_id:hex16,
  route_hash:hex32,notice_hash:hex32};
type TerminalFetch = {packet:TicketPacket,wait_ms:uint}; // request packet, ≤11 KiB
type TerminalWait = {type:"add_auto_ticket_terminal_wait",packet:TicketPacket,
  wait_ms:uint};
type TicketTerminal = {type:"add_auto_ticket_terminal",packet_hash:hex32,
  header:HpkeHeader,notice:GroupTerminal};
type TerminalAnchor = {packet:TicketPacket,packet_hash:hex32,ticket_hash:hex32,
  issued:uint,expires:uint}; // protected local journal, not a public frame
```

Every key is mandatory, all objects/nested objects closed. Cancelled pairs only
with user_cancelled; expired only with pair_expired. The notice is ≤2048 bytes;
Store/Terminal ≤4096; Stored/Fence/Fenced ≤512; TerminalWait ≤11264.
TerminalFence/Fenced charge the existing C member-work budget and share the one
in-flight RPC slot/15000-ms deadline, terminal-first lane, original grace and
binding-deletion/generation fences; they consume no ticket attempts or cleanup
reserve and create no new row or endpoint quota identity. Bad shape/size uses
invalid_shape/limit_exceeded, missing association/grace uses unavailable,
wrong role forbidden, changed saved route/ACK idempotency_conflict, and work
exhaustion quota_exceeded. All refusals are correlated TransportError; pending
or failed fencing proves no outcome. The lifetime summary/ACK occupies its
pre-reserved ≤512-byte slot; no packet ciphertext is retained for it.
TerminalFenced.through is 0–30 and inbox_hash is the §5.1 lifetime ordinal
commitment, across both siblings. Only through=0 and inbox_hash=H([]) permit
release; no current queue length or absence of Context substitutes for them.
`ticket_hash=H(Ticket)`;
notice group/origin/ticket ID/Window equal the actual creation Ticket and saved
GroupRoute. `route_hash=H(GroupRoute)`, `notice_hash=H(GroupTerminal)`.
No request ID, Device/key, binding name, offer, nonce, selected revision, winner,
loser, plan, list, receipt, label, metadata or arbitrary text is included in the
signed group body. It is intentionally public content-free group evidence;
there is **no sealed per-packet body** to synthesize after erasure. R already
has the opaque group/route association; the notice reveals only its fixed
cancelled/expired outcome and constant no-packet-outcomes policy. No secret or signing seed is sent to R.

R derives `packet_hash=H(exact submitted request packet)` and echoes its exact
HpkeHeader in TicketTerminal. This outer wrapper is correlation, **not a C-signed
assertion about admission or that packet's plaintext**. B requires exact PH/header
against its saved TerminalAnchor, then checks signed notice TH/Window/group/
origin/ticket ID, recomputes ticket_id from verification_key and verifies the
Ed25519 signature/domain. A changed request/header/hash, substituted signer,
wrong TH/Window, invalid signature, unsupported state or extra field fails
closed. The notice applies to every attempt under that exact saved Ticket;
R cannot turn it into a packet-specific winner/loser claim. B also requires
the signed no_admissions disposition. A genuine broad cancellation notice
without that field cannot verify as this object, even under the same key.

#### C transaction, erasure and relay mirror

Reserve one terminal key/journal, one ≤2048-byte notice/outbox and one
≤512-byte fence ACK/summary slot in the existing group row **before
registration**, never on a late public request. C prepares a cancelled candidate
while live after authenticating owner cancel, or an expired candidate at
original expiry. Preparation releases nothing. After all crypto awaits, its
serialized terminal transaction rechecks durable commit winner first,
group/intent/control/socket generations, trusted time and its complete local
admission/packet-outcome journals. If commit won, preserve committed authority
and installation keys and emit no GroupTerminal. If any admission/packet branch,
reservation, Context or result exists, perform ordinary authoritative
noncommit/retirement/erasure only, preserve all exact §5.1 seals/outboxes, and
emit **no candidate or notice**. A missing/legacy disposition journal is
ineligible; never infer eligibility from an empty transient queue.

Only untouched undecided may atomically choose no_admissions, save the ordinary
terminal receipt, exact signed **unreleased candidate** and keyless outbox,
fence all positive/packet work under both siblings, retire staging, and persist
immediate erasure journals for skG, skT, both ticket keys, pair/code material and
obsolete secrets. A failed local transaction releases nothing. The candidate
is not yet a deliverable outcome: persist it privately at C, never send it to
R/B in Store, push, diagnostics, or any other frame before the empty-fence ACK
below. Crash replay is either the old live operation or this exact terminal
branch/candidate; startup runs expiry before positive work. Cancellation first
means cancelled forever; expiry first means expired. Other terminal reasons
use existing evidence. Physical erasure journals block all reuse. Commit and
other terminal reasons erase skG without signing this notice. No signature is
generated on recovery. **R availability cannot delay local terminal fencing or
secret erasure**: all remaining fence/release/mirror work uses public bytes.

After local terminal fencing, C sends TerminalFence via correlated Rpc under
either readiness mode plus WorkReady. It requires current admitted C and the
saved original group/route, not creation, publication, Context, skG, a live
code or current membership of B. Initial terminal fencing is allowed for saved
registered/published/closed groups until exclusive original expires+600000,
including flag-off/expiry; deletion and generation checks still apply. It is a
separate operation, not a relaxation of §5.1 initial TicketFence authority.

R serializes TerminalFence in the **same transaction domain as both siblings'
admissions**. It irreversibly sets the no-new-fingerprint latch, hides both
advertisements, snapshots/saves TerminalFenced, then ACKs durability. Admission
races are either included in the snapshot or refused without allocation.
The count/hash are the cumulative §5.1 lifetime high-water/commitment, not the
remaining queue: retain them and the exact ACK through the original grace even
after ciphertext/result expiry, Close, cleanup, DO eviction or restart. Never
reset an ordinal/count to zero. If TicketFence already captured a snapshot,
use that identical through/hash; the new ACK has its own exact type. Repeated
TerminalFence returns the same bytes, never a new snapshot. Nonzero is a valid
ACK meaning **ineligible**, not an error or an authenticated loser outcome.

C correlates request ID, exact response type, group, route hash and current
socket/recovery generation. Only a durably saved through=0, inbox_hash=H([])
ACK, plus rechecked no_admissions local branch and no packet outcomes, permits
an atomic release marker and GroupTerminalStore. Missing/unknown/mismatched
ACK retires the consumer/socket and replays the same fence under existing
bounded recovery; candidate stays private and no keys are retained. Nonzero
permanently suppresses candidate release, keeps ordinary terminal fences, and
never manufactures pair_used. No new fence deadline, quota refund or grace
renewal is allowed. If R lies empty, C's irreversible local branch still makes
any C-authenticated competing packet outcome impossible.

C sends GroupTerminalStore through the same terminal-first single-reader Rpc
lane after either readiness mode and WorkReady, independently of any Context,
admitted fingerprint or live publication, but **only after the
matching empty TerminalFenced ACK and C release transaction**. R requires
current admitted C, saved original group/route association and reserved capacity;
it verifies shape, signature/key-ID commitment, group/origin/ticket/Window and
route hash, signed disposition and its own durable TerminalFence ACK with
through=0/inbox_hash=H([]). In the same serialized store transaction, recheck
that the lifetime admission count is still zero and no Context, reservation,
result/refusal or positive-source journal exists. Missing/nonempty fence or
packet-outcome conflict refuses Store with idempotency_conflict; no candidate
is cached or pushed. All later Context/packet/result/legacy-bridge mutations
are forbidden on the no-admissions branch, including purported snapshot repair.
Expired notice admission requires now≥original expiry; cancelled
notice originates strictly before expiry. C owns proof of the terminal winner:
R's missing Context or local route expiry does not establish it. Both recheck
deletion/generations after awaits. R stores exactly one immutable notice in the
existing group journal, ACKs only after durability, then wakes terminal waiters.
Exact Store replay returns the same ACK; changed notice/kind/route conflicts.
Close before/after Store, lost ACK, C/R restart, flag-off and eviction do not
delete it or require reconstructing secrets. Store may fill its reserved slot
until **original expires+600000**, inclusive expiry itself, exclusive grace end.
Mirror loss means pending/unknown, never a fabricated terminal; C retries its
exact keyless outbox under existing work/deletion fences. Committed groups
produce only existing committed evidence, never this noncommit notice.

New Store failures use the existing closed transport errors: bad shape/size
maps to invalid_shape/limit_exceeded (400), invalid signature/key proof to
invalid_envelope (400), absent/wrong group/route or expired read grace to
unavailable (404), wrong socket role to forbidden (403), changed durable bytes
to idempotency_conflict (409), and exhausted existing work to quota_exceeded
(429). RpcResult correlates each refusal before close; invalid_signature and
scope_mismatch stay local diagnostics, never new wire codes. A failed store
never ACKs, allocates another notice or changes an existing terminal winner.

#### Public retrieval without enrollment admission

POST `/e2e/v7/add-auto/ticket/terminal` accepts TerminalFetch; the ticket-read
WSS accepts TerminalWait. Both use the exact original opaque request packet,
including after Close, original expiry, creation-flag rollback and B erasure.
Lookup resolves the saved origin/group/ticket association and validates request
shape/header/size **before** any published/live/new-fingerprint admission guard.
It allocates no ordinal, Context, key slot, Pair route, ticket queue, creation
intent, crypto verification job or persistent per-packet cache. Retrieval does
not create a terminal fence or choose eligibility; only C release and the saved
R empty-fence transaction do. It never calls the positive ticket/chain/proof path and cannot reopen a sibling. A group notice
may serve a packet R never saw only under this signed no-admissions branch.
There cannot be a genuine cached notice for a group with an admitted result;
rewrapping a notice cannot bypass its signed disposition/creation-time key.

For a matching saved association before grace, return 200 TicketTerminal
immediately if cached; otherwise attach one bounded observation waiter and
return 200 `{pending:true}` at its deadline. wait_ms is 0–25000, clipped to
original expires+600000, not original expiry. Cached notice store pushes the
same TicketTerminal immediately to a current HTTP/WSS waiter. Reconnect repeats
the identical packet/TerminalFetch; the same notice is wrapped for that hash,
with no new signature/seal, fingerprint or persistent result. Missing association,
binding deletion or grace end is generic 404 `{error:"unavailable"}`; quota and
malformed requests use §11. These are not authenticated outcomes. A committed
group with no cancelled/expired notice remains pending here; an already reserved
B must use its saved signed status read for the committed outcome.

Ordinary ticket/ticket-wait retain their original success/refusal wrappers,
attempt rules and original expiry. They do not implicitly admit terminal reads
or learn a new success variant. A refusal/unknown there schedules this separate
observation. No query/body/redirect relaxation is allowed. The public WSS accepts
only the two enumerated waits, never Store/Poll/Rpc. Count admission of either
wait kind as one valid first/next frame; use all existing 64/origin,16/IP socket
caps, 5000-ms deadlines, close-callback reservations, and one active wait of
either kind. Grace only bounds terminal observation, never enrollment.

Terminal reads charge the **existing shared 64/group/10-minute status budget**,
30/IP/minute and 300/IP/hour ticket ingress, existing observation/work/verification
ceilings and the same aggregate waiter caps (64/origin,16/binding,one/packet).
Failed lookups charge existing IP/pre-auth budgets before returning unavailable.
No new per-endpoint quota identity is accepted from encrypted packet contents.
These are observation reads, not admissions: no increment/refund/reset of the
6/minute,30/lifetime ticket attempts, no 31st fingerprint and no v6/v7 doubled
budget. Exhausted attempts therefore cannot permanently starve terminal reads;
exhausted status/IP/work budgets back off until their existing window permits.
No extra queue/allowance, packet ciphertext retention after expiry or cleanup-budget spend.
The one notice and ≤512-byte terminal fence summary/ACK occupy their
pre-reserved group row; terminal waiters are
transient existing waiters, not new durable read jobs. Delete the relay notice
at grace (Close does not delete it); binding deletion wins immediately. C may
retain public notice as binding-lifetime history with its ordinary receipt.

#### B recovery and specified projection

At persisted r7 selection, atomically save TerminalAnchor with mode, first
queued packet and operation generation, before network submission. Hashes and
Window come from the locally decrypted validated Ticket; never learn or rewrite
them from a terminal response. The protected anchor has no code, ticket_key,
bootstrap private key, B encryption/signing private key or pairing nonce/secret.
Its exact opaque packet is usable **only** on the terminal observation surface
after rejection/expiry. Preserve this public anchor even when local rejection
erases positive-work secrets. If Context already exists, additionally retain
the immutable signed evidence request, saved signing/read authority and required
protected read keys for narrow status/cancel reconciliation under §§7–9; those
cannot authorize a new hello, proof, acceptance, approval or installation. Already authorized exact status/cancel requests and their
read-only recovery keys may survive the rejection erasure journal; never create
B cancellation authority before C reserved B. A retains its ordinary signing
identity and group-level evidence request (null pair/TH before reservation)
independently of code erasure and observes terminal evidence before replaying
refused/unknown publication. Owner reads do not depend on a joiner context.

After a positive-work refusal or unknown, **terminal observation MUST precede positive replay**.
With saved Context, try one bounded signed status read before any chain/proof
retry; without Context, try one bounded TerminalFetch, without requiring
op.request, chain, nonce, proof or successful ticket redemption. Schedule this
even when chain/proof throws and from rejected-history recovery. One active
read/operation, existing backoff/coalescing and generation fences apply. A read
started after rejection binds the current **recovery/rejection generation** to
the immutable original anchor, not the invalidated positive-work generation;
this admits safe new observations while rejecting stale pre-rejection callbacks.
Rejection
or expiry never resumes positive work; a still-live unrejected operation may
resume only after observation yields no terminal and all original live authority
checks pass. Pending/timeouts/backoff do not clear saved context or fences.

After successful notice verification, B rechecks its durable packet disposition
inside the atomic local generation/fence-checked evidence/operation transaction.
Only unresolved/no-known-admission may project a no_admissions notice. A known
admission, saved Context/reservation, verified refusal or commit blocks group
projection with packet_outcome_exists, preserves its own result/status path,
and never erases that path's read/provisional keys because of the notice. Missing
Context alone is not proof of eligibility: the signed branch is mandatory
even for an unresolved B whose result is withheld. B then projects **terminal cancelled** / user_cancelled
or **terminal expired** / pair_expired, never unknown or pair_used for that
verified notice. Use the existing localized cancellation/expiry presentation;
no layout or copy placement is added. Stop ticket/chain/proof/status waits for
this attempt, retain terminal evidence/fences, drain erasure idempotently and
expose no membership/content. Local persistence failure cannot mark terminal;
keep visible unresolved/rejected state and retry that local save. Exact duplicates
are idempotent; late pending/errors/success or old-generation callbacks cannot
regress terminal or clear a newer rejection. A prior verified loser refusal
keeps refused/pair_used. A previously verified commit conflicts with a terminal
notice: preserve committed authority, block conflicting projection and diagnose;
local rejection still blocks content. This notice cannot authorize survivor
staged-key cleanup, revoke a member, prove participation or replace signed plan
receipts. Missed notice, destroyed storage, offline beyond grace or malicious
withholding remains unknown/unavailable; there is no unconditional liveness claim.
Already saved verified public evidence may be reverified locally after grace.

| Boundary/failure | Required sequence |
|---|---|
| Cancel/expiry before any admission in either sibling | C irrevocable no_admissions terminal candidate+erasure; R empty lifetime fence; C release; B verifies signed disposition and saved anchor, projects cancelled/expired |
| Any admission, reserved winner or withheld loser result → cancel/expiry | No candidate/release at C; nonzero R fence cannot release/store; keep own result/status path even without B Context; loser remains refused/pair_used only after §5.1 verification |
| Empty fence ACK missing/late/mismatched, Close/cleanup or queue emptied | Candidate private; keyless exact fence replay, cumulative high-water never reset; unknown does not permit Store or projection |
| Crypto preparation races admission/reservation/commit/cancel/expiry/generation | Recheck irreversible disposition and complete packet journals inside C transaction; committed winner means no notice; first terminal immutable; no partial outbox or erased-key resealing |
| Local C store fails or crashes | No notice released before durable terminal/outbox; replay winner/expiry sweep, no positive work while erasure incomplete |
| Close before mirror, unknown ACK, push loss, C/R restart or flags off | Exact keyless Store replay; same notice served after Close/expiry within grace; independent of ticket admission/Context |
| B proof/chain throws with saved Context | Signed terminal read before any replay; no starvation from positive phase |
| B rejects before Context and erases secrets | Saved public anchor permits terminal read; rejection fences permanently forbid positive work |
| Broad/incorrect disposition, known packet outcome, notice/hash/header/key/Window/TH mismatch, malformed or bad signature | Block terminal projection; content-free diagnostic, retain anchor/mode/fences; no transport-error conversion |
| Attempts exhausted / read quota full / disconnect | Attempts unchanged; observation uses existing status/IP/work caps; bounded backoff/reconnect, no hot polling |
| B crashes before/after local evidence save or gets stale callback | Transactional projection only; exact duplicate/restart stable; no newer-generation overwrite |
| Grace end, deletion, old ticket lacks committed signer, destroyed store | No network terminal guarantee; retain local verified history or unresolved fence; no new signer/authority/fallback |

```mermaid
sequenceDiagram
  participant B as Joiner B
  participant R as Relay R
  participant C as Connector C
  participant A as Owner A
  C->>C: fresh terminal key, ticket ID commitment; reserve notice slot
  B->>B: decrypt Ticket; persist packet + public TerminalAnchor + mode
  alt owner cancel before packet admission
    A->>C: authenticated owner cancel
  else original expiry before packet admission
    C->>C: trusted original deadline
  end
  C->>C: winner-first + untouched check; no_admissions receipt + private candidate + erasure
  C->>R: Rpc TerminalFence (keyless, also after Close/expiry)
  R->>R: atomic both-sibling admission latch + lifetime snapshot
  R-->>C: TerminalFenced (through=0, inbox_hash=H([]))
  C->>C: recheck disposition/generation; save release marker
  Note over C,R: nonzero/unknown ACK never releases; no keys retained
  B->>R: ordinary ticket (exact packet never admitted)
  R-->>B: transport refusal only, no ordinal or Context
  B->>R: TerminalFetch / TerminalWait (same exact packet, no live gate)
  opt mirror has not arrived
    R-->>B: pending at bounded wait deadline
    B->>R: paced identical observation, even after local rejection/erasure
  end
  C->>R: Rpc GroupTerminalStore (also after Close/recovery/restart)
  R->>R: verify signed disposition + own empty fence; durable one notice
  R-->>C: correlated GroupTerminalStored (lost ACK replays exact Store)
  R-->>B: push TicketTerminal; reconnect retrieves same notice
  B->>B: verify signed disposition + PH/header/TH/Window/ID commitment/signature
  B->>B: atomic evidence + terminal cancelled/expired; no enrollment
```

```mermaid
sequenceDiagram
  participant B as Losing B (no Context or refusal yet)
  participant R as Relay R
  participant C as Connector C
  participant A as Owner A
  B->>R: genuine request admitted with another valid request
  R->>C: frozen inbox with both requests
  C->>C: irreversible packet_outcomes; atomic winner + all loser seals
  C->>R: exact saved loser refusal
  R->>R: withhold loser result from B
  alt owner cancels winner before commit
    A->>C: authenticated cancel
  else original expiry wins before commit
    C->>C: expiry transaction
  end
  C->>C: ordinary terminal + erasure; preserve seals; NO group notice
  B->>R: terminal observation with saved losing packet
  R-->>B: pending / unavailable, never an authenticated substitute
  opt malicious broad or other-group notice
    R-->>B: unsigned rewrapper with genuine but ineligible notice
    B->>B: reject signed disposition or saved key/scope mismatch; preserve own path
  end
  opt original refusal received before expiry or already saved locally
    R-->>B: original exact loser result (no fresh network access after expiry)
    B->>B: verify own refusal; terminal refused/pair_used only
  end
  Note over B,C: missed refusal beyond access bound stays unknown; never group cancelled/expired
```

```mermaid
stateDiagram-v2
  [*] --> SelectedAnchor: save before submission
  SelectedAnchor --> ObserveTerminal: no Context; refused/unknown/expiry/rejection
  SelectedAnchor --> ObserveStatus: saved Context; positive chain/proof refusal
  ObserveTerminal --> ObserveTerminal: pending/timeout/quota/push loss; paced retry within grace
  ObserveStatus --> ObserveStatus: bounded signed read; no positive starvation
  ObserveTerminal --> Blocked: bad notice/correlation/signature or local store failure
  Blocked --> ObserveTerminal: preserve immutable anchor/fences; bounded recovery
  ObserveTerminal --> Cancelled: verify no_admissions + unresolved disposition + atomic local save
  ObserveTerminal --> Expired: verify no_admissions + unresolved disposition + atomic local save
  ObserveTerminal --> OwnPacketOutcome: known admission/reservation/refusal/commit; block notice
  OwnPacketOutcome --> OwnPacketOutcome: own result/status only; withheld evidence stays unknown
  ObserveStatus --> Cancelled: verified signed cancelled evidence
  ObserveStatus --> Expired: verified signed expired evidence
  ObserveStatus --> CommitReconcile: commit won; rejection still blocks content
  ObserveTerminal --> Unresolved: grace/deletion/destroyed store/no valid signer
  Cancelled --> Cancelled: restart/duplicate/late pending, never positive replay
  Expired --> Expired: restart/duplicate/late pending, never positive replay
  Unresolved --> Unresolved: permanent unknown/rejection; no invented noncommit
```

```mermaid
stateDiagram-v2
  [*] --> Created: independent signer + committed Ticket, reserved notice slot
  Created --> Prepared: authenticated cancel or trusted expiry
  Prepared --> LiveUnreleased: crypto/local persistence failure or stale generation
  LiveUnreleased --> Prepared: restore journal; recheck expiry and authority
  Prepared --> CommittedNoNotice: commit winner observed inside transaction
  Created --> CommittedNoNotice: commit wins first; erase terminal signer
  Prepared --> PacketBranchNoNotice: any admission/reservation/Context/result; no candidate
  Created --> PacketBranchNoNotice: first C admission irreversibly chooses packet_outcomes
  Prepared --> TerminalDurable: untouched only; no_admissions + private candidate + receipt + erasure
  TerminalDurable --> FencePending: keyless TerminalFence; candidate private
  FencePending --> FencePending: unknown ACK/restart/Close; exact bounded replay
  FencePending --> PacketBranchNoNotice: lifetime through greater than zero; suppress release
  FencePending --> Released: empty ACK + local disposition/generation release transaction
  Released --> MirrorPending: Store, offline R or restart
  PacketBranchNoNotice --> OwnPacketEvidence: original winner status or loser seal only
  OwnPacketEvidence --> [*]: withheld loser never becomes group cancelled/expired
  MirrorPending --> MirrorPending: exact keyless replay; unknown ACK retires socket
  MirrorPending --> RelayCached: signed no_admissions + saved empty fence; durable Store then ACK
  MirrorPending --> StoreBlocked: bad scope/key/signature or changed bytes
  StoreBlocked --> MirrorPending: repair exact saved association only, no signer/backfill
  RelayCached --> RelayCached: lost ACK/push, Close, eviction, exact replay
  RelayCached --> BObserved: bounded terminal waiter or reconnect catch-up
  MirrorPending --> AccessEnded: grace end or binding deletion
  RelayCached --> AccessEnded: grace end or binding deletion
  CommittedNoNotice --> [*]: existing committed evidence only
  BObserved --> [*]: verified local terminal; no packet race claim
  AccessEnded --> [*]: local verified history or unresolved fence
```

Qualification **R12** must separately reach cancel-before-admission and
expiry-before-admission with a real saved Ticket/packet, **zero admission
ordinal across BOTH siblings, no Context/reservation/result**, C no_admissions
branch and notice durably saved, empty fence/release durable and keys
erased, R notice mirrored, and B verified terminal projection durable. Repeat
with Close before Store, missed push/reconnect, expiry itself, flags off,
C/R/B crash, exhausted attempts, read quota backoff, and B rejection before
Context erasing its secrets. Separately reach saved-Context chain/proof refusal
and prove a terminal status read occurs before replay. Record milestones/enums/
counts only. Also repeat R11's genuine two-admitted valid requests with one
durable winner+loser seal: withhold the loser result until owner cancel, and
separately until expiry. B has no Context/refusal knowledge. C must emit no
group notice; a fabricated/replayed broad notice must fail signed disposition,
and known packet dispositions must block projection. Deliver the original
refusal within its access bound or reverify saved local bytes: only refused/
pair_used results, never cancelled/expired. Test admission racing terminal
fencing, nonzero lifetime after queue cleanup, r6-only admission, stale candidate
completion, lying-empty R ACK, restart between C branch/erasure/fence/release/
Store, and failure diagnostics. R12 is not R11's race qualification; neither
pure reference boolean decisions nor vectors prove hosted atomicity.

## 6. Connector RPC and queues

```ts
type WorkSubscribe = {type:"add_auto_work_subscribe",request_id:hex16};
type WorkReady = {type:"add_auto_work_ready",request_id:hex16};
type WorkAvailable = {type:"add_auto_work_available",request_id:hex16};
type Rpc = {type:"add_auto_rpc",request_id:hex16,frame:ConnectorRequest};
type RpcResult = {type:"add_auto_rpc_result",request_id:hex16,
  response:ConnectorResponse|TransportError};
type TransportError = {type:"error",code:ErrorCode};
type ConnectorRequest = Register|Inspect|Close|ContextRegister|PlanRegister|
  TicketPoll|TicketFence|TicketStore|TicketRefusalStore|TerminalProbe|
  TerminalFence|GroupTerminalStore|ReadPoll|ReadStore|Notice|LegacyRecover;
type ConnectorResponse = Registered|Inspected|Closed|ContextRegistered|
  PlanRegistered|TicketPackets|TicketFenced|TicketStored|TicketRefusalStored|
  TerminalReady|TerminalFenced|GroupTerminalStored|ReadRequests|ReadStored|
  NoticeStored|LegacyRecovered;
```

WorkSubscribe is C-only after Ready or RecoveryReady, regardless of either
creation flag; ACK echoes the subscription ID. WorkReady does not widen the
readiness mode. This exception is scoped to saved work, not creation.
WorkAvailable echoes that ID and carries no packet, counts, label or hashes.
At most one coalesced wake per connector socket is outstanding; subscription
and reconnect always mark work dirty and trigger a drain. Publication, ticket
and read admission wake the pump after durable admission. A wake failure cannot
undo that admission or synthesize refusal. Wake versions prevent a wake arriving
during a drain from being cleared by that drain's completion. Ticket drains
advance §5's cursor through refused pages while `more`; a wake during that scan
keeps it dirty even after a response with `more:false`. Read drains retain the
nonconsuming read-job rules below.

Every C command uses Rpc after WorkReady in either readiness mode; inner frames
are not recursive and exclude Put, public requests and ordinary App frames. Outer bound 280000 bytes;
ReadStore and a bounded LegacyRecover read response may approach it. Replies MUST match socket generation, request ID,
expected response type and all operation hashes/IDs. Errors are correlated too;
no optional quota strings in this schema. One connector reader demultiplexes
Apps, Pair, notices, wakes and RPC receipts. One extension mutation RPC in flight,
15-second absolute deadline; independent ordinary bootstrap publications may
retain the existing bounded window of eight. Timeout/malformed/mismatched ACK
retires the socket and pending consumers before reconnect; no later App or RPC
may consume its late reply. Do not start a competing reader or interval timer.

Separate durable local lanes: group publication journal; ticket requests/results;
live status jobs; historical survivor jobs; authorization/plan notices; terminal
receipts (including the private terminal candidate, fence/release journal and
one group-terminal notice/outbox reserved at creation);
cleanup; ordinary all-device event outbox. Bound transient connector
ticket fingerprints to 30/group, read pages to eight, pending RPCs to one and
outbound cached notices to §10. Durable records reserve capacity before admission.
Persist each ticket group's handled cursor with its refusal/reservation journal;
the cursor is not an independent permission to skip unhandled entries on restart.
Terminal receipts, keyless terminal fencing/release and admission metadata are serviced first, then live foreground
authorization/plan work, ordinary bootstrap publication, then at most two jobs
from an eight-read page before yielding. Historical reads are fair within their
lane, cannot monopolize foreground join/startup, and do not consume cleanup's
reserved capacity. Do not drop durable work when a transient lane is full.

Fallback queue inspection is at most once per five seconds and only while work
remains unresolved; wakes trigger immediate bounded drains under the same work
budgets. Empty acknowledged drains do not start polling. Backoff/coalesce on
quota refusal/offline; never raise ceilings for latency. Only a completely accounted frozen inbox and durable refusal outbox remove the
group from active ticket polling (§5.1); winner result delivery alone cannot do so. Inspect publication before ticket processing.

### 6.1. Recovery operation admission (exhaustive)

The full-readiness path keeps all existing checks. RecoveryReady+WorkReady permits
only the following inner Rpc operations. R resolves the group from its saved
binding/origin association, never from caller claims; C independently checks its
durable authoritative journals. A valid Rpc for forbidden new work receives
RpcResult with `{type:"error",code:"not_found"}`, without allocation. Unknown
operations remain `unknown_operation`; changed saved bytes remain
`idempotency_conflict`; unauthorized/missing historical context is `unavailable`.
Handshake/readiness errors before Rpc are TransportError, never uncorrelated
errors for an admitted Rpc. No operation bypasses original expiry/grace/deletion.

| Inner operation | Recovery-only permission and additional predicate |
|---|---|
| TerminalProbe | Read-only support negotiation on this admitted C socket, no group existence test or allocation; ACK does not promote recovery readiness (§5.2) |
| Register | Only return a completely durable exact saved Registered ACK; no initial admission, cross-store completion or reallocation |
| Inspect | Read an existing group/journal and hashes; missing or partially irreconcilable state is unavailable, never fabricated publication |
| Close | Existing full/partial group journal only; release both reserved siblings and origin orphan state, monotonic completed flag; first cleanup uses its reserve |
| ContextRegister | Exact saved snapshot replay or §9 interrupted read-snapshot repair from C's frozen durable reservation; no ticket selection, TH generation or Pair admission |
| PlanRegister | Exact saved plan replay or copy of public proposal slots already durably accepted by C before its recovery fence, for an already registered plan only; never initial plan registration/new proposal acceptance |
| TicketPoll | Nonconsuming existing-group queue traversal only; C may reconcile saved refusals/results, never reserve any unselected entry |
| TicketFence | Exact saved Fenced ACK only; never establish a new latch or selection in recovery |
| TicketStore | Original admitted winning fingerprint and exact successful seal saved by C before its recovery fence; saved matching Context required, original live result deadline; cannot create/reseal a result or reopen a closed route |
| TicketRefusalStore | Exact losing r7 fingerprint admitted before the ticket fence, different from the saved Context packet; C-saved pre-recovery refusal seal only; original expiry, no resealing or new participant; legal after Close for this cache only (§5.1) |
| TerminalFence | Existing saved group/original route only, both-sibling irreversible latch and cumulative lifetime through/hash; initial terminal fence or exact saved ACK replay through original grace, no creation/reservation/Context (§5.2) |
| GroupTerminalStore | Exact no_admissions candidate durably saved by C in its terminal transaction, released only after empty TerminalFenced ACK; R independently requires saved zero lifetime fence and no packet outcome/Context; copy only through original grace, no new signature (§5.2) |
| ReadPoll | Existing authorized status/survivor jobs only, including fresh read-only observations of already admitted groups; no ticket admission |
| ReadStore | Exact queued authorized job and recipient; may seal a fresh observation from saved outcome after erasure; fixed cache deadline, no result replacement |
| Notice | Saved group's authorized recipient only; C may replay saved notices or seal terminal evidence/status_changed for saved outcomes; no new offer_bundle/group_ready/authorization/plan advancement; existing notice bound/grace |
| LegacyRecover | Only the recovery column of the group-scoped r6 bridge below; cannot reach ungrouped records or create enrollment authority |

Read-snapshot repair copies authority **already established by C**, whose
reservation/accepted-proposal transaction is the authority in r7. R never asserts
that the snapshot proves a commit. R requires the preexisting GroupRoute and
capacity reservation, original packet fingerprint/selected sibling for Context,
immutable snapshot correlation and one-way replay rules (§4). A missing Context
may be copied solely for historical reads; R MUST NOT open its Pair/ticket
admission gates in recovery. The authenticated current C is responsible for
proving against its own frozen journal that Device/TH/proposal bytes predate its
recovery fence. An unselected queued packet is insufficient. No caller-supplied
key or unsigned endpoint assertion can repair a snapshot. A completely missing
GroupRoute or plan cannot be reconstructed by Register/PlanRegister in recovery;
retain unknown and release the original journal if present. These repairs spend
only the original reserved row/slot capacity, never new group/plan reservations.

**Grouped r6 bridge.** The frozen v6 creation flag/negotiation path cannot carry
recovery when disabled. Use these v7-only closed wrappers inside Rpc, after
either readiness mode; they do not alter any r6 frame or public route schema:

```ts
type LegacyRecover = {type:"add_auto_legacy_recover",group_id:hex16,
  frame:LegacyRecoveryRequest};
type LegacyRecovered = {type:"add_auto_legacy_recovered",group_id:hex16,
  response:LegacyRecoveryResponse|TransportError};
```

LegacyRecoveryRequest/Response are **exactly** the following frozen r6 §19
frames (not arbitrary objects); each request maps only to its listed response.
Despite the wrapper's name, it is the grouped-r6 dispatch in **both** readiness
modes. Ready+WorkReady permits the creation column only while C and both R
creation flags and all live authorization checks still pass. RecoveryReady+
WorkReady permits only the recovery column. No alternate raw-v6 dispatch is
required to initialize a healthy grouped-r6 plan:

| Legacy request type | Response type | Creation-ready permission | Recovery-only permission |
|---|---|---|---|
| add_code_status_register | add_code_status_registered | Initial saved selected-r6 StatusRoute and its null→fixed TH update under original live r6 §19 checks; exact replay/read repair also allowed | Copy C's pre-fence selected-r6 status only, correlated to Context/GroupRoute; historical repair only, never a new reservation/TH |
| add_code_plan_register | add_code_plan_registered | **Initial** EvidenceRoute under original live r6 §19 plan authorization; then exact replay and durably accepted proposal-slot additions | Existing registered plan and pre-fence accepted proposal repair only; **no initial plan** |
| add_code_ticket_result | add_code_ticket_result_stored | Admitted fingerprint and C-saved exact seal, matching Context/status and original IDs/deadline | Same bounds, seal saved before C's recovery fence; no selection/resealing |
| add_code_read_poll | add_code_read_requests | Filter **before** limit to this group's authorized jobs; limit 1–8, closed originating request union | Same read-only permission |
| add_code_read_result | add_code_read_result_stored | Exact authorized queued job of this group; existing r6 HPKE/body/signature/deadline | Same read-only permission |
| add_code_notice | add_code_notice_stored | Exact wave-2 `{type,pair_id,envelope}` / `{type,pair_id,id}`; frozen bootstrap Envelope, existing r6 recipient/outcome/phase rules | Saved notices or terminal/status delivery only; no new comparison, approval or plan advancement |

Initial creation-ready status admission requires the ordinarily authenticated
current C, a live saved selected-r6 Context/reservation, original current admin A,
distinct nonmember B with admin:false, exact sibling pair/offer, original group
Window and no deletion/terminal fence. Initial creation-ready plan admission
additionally requires the matching live r6 status route with fixed verified TH,
exact current predecessor epoch/hash, the complete sorted predecessor survivor
list excluding B, and no different saved plan. C must have durably prepared the
ordinary r6 plan after both human comparisons and verified owner approval,
and verified its signed PlanBinding. Complete relay plan registration before
staging any private keys; accept public proposal-slot updates only from C's
durably accepted exact-plan proposals. Both R and C recheck their own live
authorization after every await and at serialized admission. Initial registration
is forbidden at expiry; unchanged exact replay and monotonic public-slot copies
retain r6 §19's historical permissions. These checks grant no automatic r7
consent to an r6 B. The one plan slot reserved with GroupRoute serves the
selected-r6 plan too; there is no extra reservation or quota allowance.

R6 StatusRoute, EvidenceRoute, ReadResult and originating status/join/terminal
frames expand exactly as r6 §19; read-poll entries' `request` is the discriminated
closed originating frame there, never an open `object`. Request/response ≤160000
bytes inside wrapper; Rpc stays ≤280000. Correlate outer group, selected revision
6, saved pair/plan/request/packet IDs, response kind and every nested request_id.
No nested Rpc/LegacyRecover, register-ticket, Put, offer publication or arbitrary
r6 operation is accepted. R requires a saved r7 group association and selected-r6
Context, even when both creation flags are on. C mirrors an interrupted Context
before legacy status repair; neither command selects a queued B. In recovery,
legacy notices are likewise restricted to saved notices and terminal/status
delivery, never new comparison, approval or plan advancement. Work wakes cover
these group jobs under the same subscription and budgets. R6 ticket polling uses the combined
TicketPoll, and cleanup uses Close for both siblings; neither needs an r6 handshake.

For a saved associated r6 group only, v6 exact packet result retries, signed
join/terminal reads, ordinarily admitted status reads and existing signed
cancellation continue under their original bytes/authorization/deadlines when
either creation flag is off. Dispatch first resolves the immutable association,
then applies these recovery checks **before** the ungrouped v6 creation guard.
This is no exemption for new v6 registration, publication, discovery or ticket
admission. Unassociated v6 paths keep r6 §19 behavior. No old B learns a new
schema or acquires r7 automatic consent. Terminal-before-status repair leaves
old B unknown until C mirrors its saved status; no invented r7 success is used.

### 6.2. Transactional recovery and socket generations

Each C binding SHALL persist a monotonically increasing recovery-fence generation
and its creation/recovery state in protected durable storage. Record a fence
transaction on recovery-only observation or local creation disable; restore and
reconcile that journal on restart before accepting positive work. Restart never
infers permission from a saved ACK.
Serialize the fence with reservation, proof/TH acceptance, owner approval, plan
preparation, proposal acceptance and commit in the same authoritative transaction
domain. Every such record, exact sealed ticket result and public snapshot/outbox
item carries the generation in which its authority was durably established.
Only an operation whose captured generation still equals the durable active
creation generation may establish new authority. Compare again after every await
and in the transaction that accepts or commits it. Record snapshot bytes and their
source authority/generation atomically with the reservation/proposal they mirror;
a late mirror ACK cannot certify when those bytes were accepted.

The recovery fence transaction first resolves any committed winner, then records
the fence generation and terminalizes every other unfinished group, atomically
retiring linked r6/r7 plans and enqueueing erasure/terminal delivery. Erasure may
drain idempotently, but fenced stage material is unusable immediately. A committed
winner, its exact receipts and event outbox remain immutable. Public read repair
and TicketStore/TicketRefusalStore replay must be traceable to the exact reservation/TH/proposal or
seal established **before that fence**, not merely to a row that exists now or
to the current C transport signature. Terminal/read-only observations may be
created after the fence from saved outcomes; they establish no enrollment
authority. A later creation-enabled generation needs fresh readiness and cannot
reopen an old terminal group or rewrite a record's establishment generation.
If journal integrity or generation ordering cannot be proved after a crash,
refuse repair/new authority and retain unknown; never reconstruct it from traffic.

R SHALL transactionally record its binding control generation, restricted mode,
origin-propagation journal and each operation's captured socket generation, as
required by §2.1. The binding/origin stores compare that generation and deletion
fences before and after cross-store awaits and before final writes/ACKs. A stale
socket, delayed ACK or resumed callback cannot register, publish, admit a ticket,
accept a new slot or restore a creation lease after restriction. Reconciliation
under restriction or a stale generation may only complete an already authorized
saved observation/ACK or release its
original reservation; an unknown propagation blocks creation. R checks immutable
association, capacity and public correlation. C's authenticated claim alone is
not evidence of pre-fence storage: C must enforce its protected generation
journal independently. These generations are internal records, **not new wire
keys**, and neither changes frozen r6/r7 bodies nor proves commit to an endpoint.

The crash schedules in §12 are mandatory qualification. Boolean reference facts
model already verified admission predicates only; they do not establish these
transaction, persistence or generation-ordering guarantees.

## 7. Read jobs and historical authorization

```ts
type EvidenceFetch = {type:"add_auto_evidence_fetch",
  request:Signed<evidence-request>,wait_ms:uint};
type MemberFetch = {type:"add_auto_member_fetch",request:Signed<evidence-request>,
  wait_ms:uint};
type ReadPending = {type:"add_auto_read_pending",request_id:hex16};
type EvidenceResult = {type:"add_auto_evidence_result",request_id:hex16,
  enc:hex32,ciphertext:string};
type ReadPoll = {type:"add_auto_read_poll",channel:"status"|"survivor_evidence",
  limit:uint};
type ReadRequests = {type:"add_auto_read_requests",channel:"status"|"survivor_evidence",
  requests:{endpoint:hex16,admission:"historical"|"member",
    request:Signed<evidence-request>}[]};
type ReadStore = {type:"add_auto_read_result",group_id:hex16,request_id:hex16,
  response:EvidenceResult};
type ReadStored = {type:"add_auto_read_result_stored",group_id:hex16,
  request_id:hex16};
```

wait_ms is 0–25000. Requests ≤2048 bytes. Limit is 1–8; ReadRequests ≤20000 bytes.
Status channel means A group-level or B reserved reads; survivor_evidence means
plan-specific predecessor/proposal reads. Queues/indexes remain separate from
ticket, frozen Pair and v6 jobs, with shared capacity/budgets (§10). A plan-specific
A read goes to the survivor lane. Endpoint/request IDs in a poll entry are hints:
C repeats saved-key authorization and exact correlation, including member
admission against its own current signed list. Relay acceptance is not authority.

Historical signature is the existing `A7("evidence-request") || C(body)`, with
**no bearer key** and no caller-supplied public key. R and C independently load
the same saved binding/group snapshot. The authorization algorithm is:

1. Require exact mode/group/binding/predecessor epoch/hash. Unknown, deleted,
   mismatched context/key or invalid signature yields generic `unavailable`.
2. `reserved`: require selected revision 7, exact saved B ID, pair and either
   null TH (before B's saved challenge) or exact saved TH; plan/start are both
   null or both exactly match the saved r7 plan;
   verify saved B signing key, seal only to saved B encryption key. Historical
   bootstrap admission requires `now < expires+600000`, never enrollment grace.
3. `predecessor` with null plan/start: only original A may read its group, using
   its saved predecessor signing/encryption keys. Pair/TH may be null for A's
   pre-reservation lookup; any nonnull value must match the saved selected
   context. This group-level A authorization lasts for the binding lifetime,
   including terminal-before-plan. It cannot authorize new approval without A's
   still-valid local intent and ordinary current mutation admission.
4. `predecessor`/`proposal` with plan/start: require selected revision 7, exact
   saved plan/start hash, pair, nonnull TH and affected survivor. Verify its
   saved predecessor signing key. Select its saved predecessor encryption key
   or that plan's already accepted nonnull proposal key, respectively. This
   authorization lasts for the binding lifetime even after removal/rotation,
   missing Apps and offer grace. Proposal never replaces the signing key.
5. MemberFetch additionally requires ordinary current admission, same endpoint
   and saved participation; C checks the endpoint is current too. It uses the
   connector-saved **current** encryption key instead of the historical key.
   It permits reserved B after grace while still current, but never grants a
   removed bootstrap B lifetime access. No caller-supplied key is accepted.

Historical signatures may be replayed to obtain only ciphertext for the saved
recipient; they grant no new membership, App admission, cursor advancement,
mutation, cancellation or action dispatch. Keep unresolved staged/private read
keys until verified reconciliation; local expiry cannot justify their deletion.
Reserved B removed after bootstrap grace has no perpetual read promise. A and
affected survivors retain their narrow historical evidence right.

Job identity is `(binding,group,endpoint,request_id,admission)` and exact signed
request bytes. A colliding live request ID with different context/bytes returns
`idempotency_conflict`; there is one pending read per endpoint across r6/r7 and
plans. Member and historical modes cannot share a cached seal. Cache the exact
HPKE response for that job; changed ciphertext conflicts. On member head/key
change invalidate delivery and require a fresh request ID; never serve a current
key result to an endpoint that has since been removed.

Use r7 §8's existing evidence HPKE info, AAD, signed evidence-result and smallest
fitting bucket, 1024–131072 bytes; ciphertext is bucket+16 bytes, lowercase hex.
Result frame ≤270000 bytes; result body ≤65536. It contains no plaintext receipt
or label. C seals to the selected saved/current key. `committed` requires every
success object; `noncommitted` requires authoritative terminal; pending/unavailable
has all evidence null. For r6-selected groups A receives pending before a winner,
noncommitted r7 group evidence after termination, or unavailable on this r7
success channel when r6 committed. R6 committed status is read using the
unchanged r6 channel and saved sibling/legacy plan associations.
No fake r7 success is synthesized.

A wait subscribes to **one read observation**, not indefinitely to state changes.
Durable ReadStore returns the exact result to waiting HTTP or ordinary member
requests, then ends the wait. Timeout returns ReadPending, not a receipt. Queue/cache expires at
`min(firstAdmission+60000,expires+600000)` for historical B and at
firstAdmission+60000 otherwise. Retry/poll/response never renews it. Reconnect
resends the same signed request to catch up during that cache interval. After
expiry or a verified pending observation, sign a fresh request ID for a new
observation, respecting shared budgets/backoff. One active read per operation;
transitions wake/coalesce a refresh rather than create parallel polls.

## 8. Encrypted operations and owner push

```ts
type ChainScope = P & {binding:gateway,pair_id:hex16,offer_hash:hex32,
  invitation_hash:hex32};
type ChainRequest = ChainScope & {request_id:hex16,device:Device,after_epoch:uint};
type ChainResult = ChainScope & {request_id:hex16,after_epoch:uint,lists:SignedList[],more:boolean,
  error:null|"unavailable"|"limit_exceeded"|"quota_exceeded"|"pair_expired"};
type Bootstrap = {kind:"trusted_add_auto_v1",revision:7,
  operation:BootstrapOperation,body:BootstrapBody};
type OfferBundle = {request:Signed<offer-request>,r6_request:Signed<R6OfferRequest>,
  offer:Signed<offer>,ticket:Ticket,r6_offer:R6Offer,r6_ticket:R6Ticket,
  route_hash:hex32};
type Authorization = P & {binding:gateway,offer_request:Signed<offer-request>,
  offer:Signed<offer>,proof:PairProof,label:Signed<device-label>,
  acceptance:Signed<auto-accept>};
type Submission = {proof:PairProof,label:Signed<device-label>,
  acceptance:Signed<auto-accept>};
type Notice = {type:"add_auto_notice",group_id:hex16,envelope:Envelope};
type NoticeStored = {type:"add_auto_notice_stored",group_id:hex16,id:hex16};
```

Bootstrap operation determines the **exact** body:

| Operation | Body | Direction/channel |
|---|---|---|
| `offer_bundle` | OfferBundle | C→A Notice, before code exposure |
| `group_ready` | Signed<group-ready> | C→A Notice |
| `chain_request` | ChainRequest | B→C frozen Pair, before hello |
| `chain_result` | ChainResult | C→B frozen Pair, before hello |
| `hello` | r7 Hello | B→C frozen Pair |
| `challenge` | r7 Challenge | C→B frozen Pair |
| `accept` | Submission | B→C frozen Pair, one packet for proof+acceptance |
| `authorization` | Authorization | C→A Notice |
| `plan_start` | Signed<plan-start> | C→affected survivors Notice |
| `plan_binding` | Signed<plan-binding> | C→A/B/survivors Notice |
| `status_changed` | P & `{binding:gateway}` | C→A/B/survivors Notice; wake only, no outcome authority |
| `evidence` | Signed<evidence-result> | C→A/B/survivor Notice; correlated to recipient's saved signed request |
| `cancel` | Signed<cancel> | reserved B→C frozen Pair while live |

No `comparison`, `confirmed`, SAS marker or arbitrary operation is legal.
Pair keeps exact outer `{type:"pair",pair_id:hex16,envelope:Envelope}` and
16 packets/1 MiB;
only chain_request/chain_result/hello/challenge/accept/cancel consume it.
Notice has its own capacity. Notice envelopes retain frozen signature/HPKE construction,
epoch=seq=1, silent, one recipient and one wrap. Use the smallest fitting bucket
1024–65536 for non-evidence notices; evidence uses EvidenceResult (§7), with
Notice evidence allowed only when it fits the unchanged 65536 Pair-envelope
bucket. Larger evidence is delivered through §7, with a coalesced opaque wake.
Notice wire ≤150000 bytes. Bootstrap bodies other than evidence and
chain_result ≤32768;
ChainRequest ≤2048 and ChainResult ≤49152, including all scope fields (§8.2).

R verifies current C's envelope signature and public recipient authorization
from the saved group/context/plan. Recipient key_id must match the saved Device
or an accepted proposal with matching current public successor Device. C repeats
selected-key checks; no arbitrary recipient supplied by a notice. NoticeStored
means only durable ciphertext caching. R pushes exact Notice to connected
matching member/Pair recipients; duplicates are harmless. It advances no App
sequence/cursor. Endpoint verifies pinned C, complete plaintext context and local
generation before consuming. Wrong-context/late notifications grant no authority.

A's evidence needed to approve is Authorization, **not** pending evidence-result
(whose evidence fields are all null). Verify full pair proofs/MACs, chain, saved
genuine offer/request, label/acceptance and live local intent before owner signing.
The ordinary App operations are listed below; offer and authorization replies
also recover missed notices. App-v3 envelope/replay rules and the existing error
body remain unchanged:

| App operation | Exact body | Result operation/body |
|---|---|---|
| `trusted_add_auto_offer` | existing r7 group-create; creation readiness only (recovery permits saved result only) | `trusted_add_auto_offer_result` / OfferBundle; also pushed in Notice |
| `trusted_add_auto_authorization_get` | P & `{binding:gateway}`; saved read allowed in recovery, never new approval | `trusted_add_auto_authorization_result` / `{authorization:Authorization|null}` |
| `trusted_add_auto_approve` | Signed<auto-approve>; forbidden in recovery, reconcile saved winner | `trusted_add_auto_approve_result` / `{approval_hash:hex32}` |
| `trusted_add_auto_cancel` | Signed<cancel>; recovery allowed under saved authorization | `trusted_add_auto_cancel_result` / `{group_id:hex16}`; transport acceptance only; fetch signed winner |
| `trusted_add_auto_device_added` | DeviceAdded (§8.1); committed outbox/recovery allowed with decoder acceptances | C→all current devices event; no App result; ordinary DeliveryAck (§11 of spec) |

Only original current A can retrieve Authorization or approve, with its saved
local intent. Null authorization grants nothing. Exact offer/approval retries
reuse saved objects and original deadlines; after erasure an offer retry cannot
recreate bearer material and returns `unavailable`, followed by evidence lookup.
After approval use ordinary membership prepare/key_proposal/commit, bound by
signed r7 plan-start/plan-binding and all-survivor proposals. No new recovery
mutation is added. Cancel remains available to saved authorized A/B independent
of mutation-capability rollback; verify saved signing identity, serialize with
commit, fetch the durable winner. A body ACK is never noncommit evidence.

A/B save a signed evidence request when context becomes known; C's durable
outbox pushes terminal evidence correlated to that request first, before epoch
registration invalidates predecessor sockets and before runtime warm-up. If its
cached observation was pending, a fresh request is required for terminal state;
never overwrite a cached response. C coalesces an encrypted `status_changed`
notice per recipient/transition to trigger that fresh signed request. It has
no receipt/cleanup authority. Prefer holding live status jobs transport-pending
until terminal evidence is available; nonterminal progress uses authorization
and plan notices. C retains the terminal outcome independently and wakes catch-up.
A similarly catches up via MemberFetch or lifetime historical
A proof after reconnect. Failed terminal delivery leaves the outbox and outcome
intact. New-epoch ordinary device_added event fanout uses §8.1 and r7 §9;
receipt installation never waits for conversation load.

### 8.1. Ordinary encrypted device-added delivery

The exact App operation is `trusted_add_auto_device_added`, distinct from the
signed object's kind `device_added` and the conversation ledger's `event`.
It is an unsolicited **C→devices** App, never a device-originated request,
Bootstrap operation, Notice, public relay frame or new conversation event type.
Only a selected-r7 committed group produces it; an r6 winner uses unchanged
r6 delivery and never a fabricated r7 receipt/event. Its complete closed
plaintext and nested body are:

```ts
type DeviceAdded = {request:Signed<offer-request>,event:Signed<device_added>,
  label:Signed<device-label>,metadata:Signed<device-metadata>,
  receipt:Signed<commit-receipt>};
type DeviceAddedApp = {kind:"app_v3",operation:"trusted_add_auto_device_added",
  request_id:hex16,scope:null,body:DeviceAdded,preview:null};
```

All five nested signed objects are mandatory exact r7 objects; no nullable or
additional keys. Body ≤32768 bytes. `request` is the original owner-signed r7
offer-request, containing only public creation context, never the code, ticket,
invitation or erased secret. The immediate successor is identified exactly by
receipt/event `epoch,list_hash`; obtain it and any missing predecessor through
ordinary paginated ListFetch/ListBatch (§16 of spec). These public lists are
verified against existing pins, never trusted because R returned them. No list
chain or arbitrary retrieval URL is embedded in this body. This authenticated
association avoids a body containing a maximum-size list plus other evidence.

C saves this exact body and one independent random `request_id` in its commit
transaction, with the logical event key `(binding,group_id,epoch)` where epoch
is the **committed successor** epoch. It retains both for the binding lifetime.
Only C's pinned signing identity may originate the App; devices cannot forward
it as their own operation. It uses ordinary `publish`/`stored`, `fetch`/`batch`
and DeliveryAck with their unchanged schemas, current-epoch Envelope signature,
all current device wraps, `notify_class:"silent"`, and the smallest fitting
ordinary bucket. It occupies the ordinary ordered connector stream. It never
advances the conversation event cursor or uses app_ack as its receipt. New epoch
membership_result comes first, followed by existing device_scope/snapshot repair;
this event cannot substitute for membership_result or receipt installation.

**Negotiation and mixed membership.** R7 acceptance explicitly includes this
operation. Immediately before sealing/queueing, C requires authenticated saved
`protocol.accept` of `trusted_add_auto_v1_r7` from **every current app device**,
bound to that endpoint's signing identity and the exact current list hash.
After a list change, refresh those acceptances using the existing `protocol`
operation; membership_result/device_scope/protocol_result remain available before
event delivery. B's earlier signed ticket acceptance permits enrollment only;
it does not bypass this ordinary-stream broadcast check. Recheck head and all
acceptances after awaits and in publication admission. An old, unnegotiated or
capability-withdrawing app MUST NOT be sent the operation, even encrypted.
Spec §8 requires all current recipients; therefore mixed membership **defers the
whole broadcast**, retains pending delivery and logs `upgrade_required`.
Never send a subset, change a frozen recipient rule, relabel it as conversation
`event`, send an unknown no-op to old apps, or reserve a stream sequence before
this gate passes. Capability withdrawal takes effect before any new seal;
already published authenticated envelopes retain their exact replay semantics.
An endpoint that accepted r7 MUST retain its event decoder and dedup records
for that identity, including creation-flag rollback and application downgrade.
An incompatible old binary cannot resume an r7-accepting identity/keys: owner
removal and fresh enrollment are required. C cannot retract already published
ciphertext or make an old decoder understand it; no relay plaintext operation
filter is introduced. A newly enrolled old app has no saved r7 acceptance and
blocks new broadcasts. Creation flag rollback cannot discard pending history.

**Receiver verification.** After ordinary current-list envelope authentication,
capability check and stream ordering, and before names or event state are exposed:

1. Require C sender, exact App wrapper, null scope/preview and exact body. Verify
   the original request's owner signature against the pinned owner root, exact
   group/binding, predecessor epoch/hash and owner key. Requester must be a
   workflow-admin in that verified predecessor, and request Window is the original
   ≤120000-ms Window. Historical delivery does not require `now < expires`.
2. Verify the immediate successor's owner signature and contiguous chain through
   that predecessor. Its epoch is predecessor+1 and its hash equals the receipt
   and event list_hash. It adds exactly the receipt's `admin:false` Device,
   preserves C and every survivor's signing identity/role, and rotates every
   survivor's encryption key/key_id. The recipient also verifies the chain to
   its **current** pinned head before admitting this current-epoch envelope.
3. Verify C's receipt, metadata and event signatures using pinned C, and B's
   label signature using the exact added Device.sign_key. Correlate every shared
   mode/group/binding/pair/transcript/Device field; receipt predecessor and expiry
   equal request; receipt epoch/list_hash equal the immediate successor; receipt
   state is committed. Require label_hash=H(label), receipt_hash=H(receipt),
   metadata_hash=H(metadata), exact label name/platform in metadata,
   added_by=request.requester, event/metadata added_at equal and
   request.issued ≤ added_at < request.expires. No in-message signer grants trust.
4. Atomically save the verified body, H(Signed<device_added>) and H(DeviceAdded) under
   `(binding,group_id,epoch)` with
   ordinary stream receipts and event projection. An existing exact body is a
   no-op; changed bytes under that key are `idempotency_conflict`, never another
   added notification. Keep this dedup receipt for the binding lifetime across
   restarts, key rotations, conversation pruning and receipt-first installation.
   The receipt/evidence installer uses the same event key and signed-event hash
   when projecting an event, so later ordinary delivery cannot produce a second
   notification. It leaves the ordinary body hash null until the first verified
   DeviceAdded arrives; that arrival fills the hash without another projection.
   Later ordinary retries must match both saved hashes.
5. Only after that durable transaction schedule the existing DeliveryAck.
   Background cache-only actors still cannot advance streams or ACK. Historical
   event verification cannot install pins/keys, clear rejection, undo later
   removal or authorize actions. A/B enrollment still requires all r7 §7 local
   witness, acceptance/approval, plan and receipt checks independently.

**Offline catch-up, replay and delivery accounting.** Commit initializes one
pending delivery entry per device in the immediate successor; C retains the
logical event locally too. Each entry is tied to that endpoint signing identity,
not an encryption-key generation. Map every saved event envelope's epoch/seq/ID/
hash to the event key and its recipients. Only a verified DeliveryAck covering
that envelope under the ordinary contiguous-ACK rules marks the acknowledging
endpoint delivered; stored, wake, TCP success and other endpoints' ACKs do not.
A crash after receive-commit before ACK is an exact no-op replay and ACK retry.
Lost ACK or unknown publish never creates another logical event or request_id.

Reconnect, successful current-head protocol negotiation and key rotation mark
this outbox dirty. Drain at most two logical events per turn under the ordinary
transport budgets, then yield to foreground work. While the saved envelope is
usable in the current epoch, retry **identical** bytes and recover missing stream
prefixes normally. After epoch retirement or stream retention loss, reconcile
membership/stream recovery first, then seal the same saved DeviceAddedApp under
the current epoch with fresh envelope ID/sequence/nonce/content/wrap keys.
Never reset an ordered cursor, reuse an envelope ID at a new sequence or encrypt
under retired keys. A repair broadcast again wraps **every current device**;
already delivered recipients dedup it. Later-added current devices can see this
binding-wide historical event too; no historical media key grant is implied.
The original pending recipients that remain current must still ACK; removed
recipients are retired, not delivered, and never regain access through this
outbox. No App event fetch or new ACK operation is needed: pending connector
outbox plus ordinary fetch/replay and DeliveryAck provide catch-up. A stream gap
uses existing owner-approved recovery; it grants no event or membership bypass.

Reserve at creation one lifetime event body/request_id and at most 32 recipient
states within the existing group capacity (§10); later repair broadcasts need
no unbounded per-attempt history. Coalesce one active event envelope per logical
event/current epoch; retain ordinary stream receipts per spec. Notification cache
expiry and hosted 28-day envelope retention cannot evict pending event content,
dedup receipts or delivery state at C. Exhaustion blocks new groups, never drops
an existing event. Binding deletion ends delivery and erases protected event
state under the existing deletion bound. Diagnostics use the existing `notice`
operation with `phase` values `event_pending|event_deferred|event_replay|event_ok`;
failures use existing codes `invalid_shape|invalid_signature|scope_mismatch|idempotency_conflict|upgrade_required|delivery_unknown|local_store_failed`.
These are local fixed codes, never event bodies or hashes in telemetry.

### 8.2. Reserved joiner chain transport before hello

This is the complete pre-hello mapping required by r7 §5. It explicitly extends
the closed Bootstrap table above; it does not grant B ordinary ListFetch, Apps,
Register, or current-member admission. Ordinary ListFetch/ListBatch remains for
admitted members (including A and survivors). The existing trusted-add page
algorithm is reused with the **r7 ChainScope and closed bodies above**, never
an r6 plaintext or a widened frozen SignedList.

**Order and provisional trust.** B first opens its saved ticket result, verifies
its MAC and every saved ticket/request/Device/mode/Window correlation, and
requires offer.request_hash=H(delivered owner request). Before chain transport,
it validates the bounded invitation structure/signature and offer and owner
request signatures against the provisional keys delivered in that MAC-bound
context, including exact predecessor epoch/hash and admin:false. These checks
authorize only provisional chain retrieval, not genuine intended-owner trust,
nonce generation, installation, content, or actions. B uses its already saved
ticket Device/key pairs; it creates no device_nonce or reusable nonce substitute
for chain traffic. Envelope IDs, AEAD nonces and ephemeral wrap keys retain
normal independent randomness and MUST NOT be derived from a pairing nonce.

**Route and authentication.** ContextRegister with selected_revision=7 and
transcript_hash=null completes before ticket-result delivery. B opens the §2
bootstrap-only WSS with that binding, saved B ID and selected r7 pair_id. R
requires this exact saved Context and live grouped route; it never learns B from
a first packet or admits the r6 sibling. A bare upgrade/endpoint query grants
no authority. R verifies every B envelope signature using Context.joiner.sign_key,
exact sender, C recipient/key_id from the saved predecessor, binding, and frozen
bootstrap shape; only recipient-matched ciphertext is replayed. C receives Pair
through its **one ordinary authenticated connector socket reader**. It decrypts
and independently verifies the same saved B signature and exact Bootstrap and
ChainRequest, including equality of the complete Device to Context.joiner.
A self-supplied signing key never replaces that saved key. C is the only chain
server, using its protected local canonical signed-list archive, not a relay
claim or data supplied by B. C checks H(saved offer), H(embedded invitation),
group/binding/pair, current head still equal to the offer predecessor and live
original expiry before serving and again after awaits. C replies through frozen
Pair to the saved B encryption key/key_id, with its pinned signature. R checks
the saved predecessor C signature/sender and exact saved B recipient/key_id
before caching/forwarding a reply; neither role accepts caller-selected keys.
B verifies C, the wrap recipient, AEAD, request ID, scope and cursor before
accepting a page. R cannot
inspect the encrypted operation; C's closed Bootstrap decoder enforces phase.
No chain operation is legal on Notice, public ticket/read sockets or App.

**Exact pagination and verification.** Scope is copied from the saved offer,
never from an arbitrary caller URL/key: offer_hash=H(Signed<offer>),
invitation_hash=H(offer.body.invitation); binding and pair_id are that invitation's
QR. request_id is the independent random ID of B's saved request Envelope
(header.id); ChainResult echoes it and uses its own fresh response Envelope ID.
R need not decrypt to check this: C checks the body/header equality; B checks
the echoed ID before consuming either a page or refusal. after_epoch is 0–1023
and strictly below the invitation head (1–1024).
B starts at zero with an empty provisional prefix. C packs the largest contiguous
prefix after that cursor, at most 32 SignedLists and 49152 canonical ChainResult
body bytes, including scope/error/more. Every SignedList retains its exact
frozen schema and ≤32768 bytes. Successful result has error=null, 1–32 lists,
list epochs after_epoch+1 onward, never beyond the fixed invitation head, and
more=(after_epoch+lists.length < head). It cannot follow a newer current head.
If even one list cannot fit, return limit_exceeded, never an empty success.

B accepts a result only for its one saved outstanding request and current local
generation. It verifies each owner signature, binding, contiguous epoch and
previous=H(previous SignedList), zero genesis previous, exact pinned/provisional
owner root and connector signing identity and every survivor key/key_id rotation.
Validate the whole page before atomically appending it to protected provisional
storage with the request/result fingerprints; never retain half a failed page.
Next after_epoch equals the last **verified** epoch. more must match the fixed
head; it cannot select a head or authorize early completion. On the final page
B independently verifies the complete genesis-to-head chain, exact head hash,
connector identity/encryption key/key_id, requester's admin role, and all r7 §5
request/offer/ticket checks (including existing local pins). Only after that
verification and a durable live-generation/rejection check may it generate and
save its fresh 256-bit device_nonce and construct hello. C also requires its
saved served-through cursor to equal the fixed head before accepting hello;
serving bytes is never proof B verified them.

**Replay, cache and bounded resources.** One chain request is outstanding per
group. C accepts only after_epoch=served_through, initially zero, or an exact
previously served request. It durably saves canonical request bytes/fingerprint,
exact sealed response, next served-through cursor and Pair counters together
before sending. B saves its exact sealed request before first send. A retry,
including reconnect or lost Pair delivery, uses the same envelope ID and exact
bytes on both sides; R's stored Pair replay and C's journal consume no additional
packet/byte capacity. Changed bytes under an existing ID or changed request at a
served cursor conflict; never reseal a response or reset a cursor on reconnect.
B discards already verified identical pages without appending or regressing;
changed replay, wrong cursor/scope, skipped/overlapping lists, signatures or
rotations block progress and nonce. No new chain requests after hello; exact
stored ciphertext may replay while the route remains live without re-running
any mutation. Erased/expired/terminal context cannot recreate a chain session.

Chain requests and replies consume the selected route's **same** 16 stored Pair
packets/1048576 canonical outer-frame bytes, never Notice/evidence queues. Reserve
four slots and 600000 bytes (four maximum 150000-byte Pair frames) for
hello/challenge/accept/cancel. At most six request/result page pairs may be
stored. Each request Pair frame is ≤10000 bytes and each result ≤150000; use the
smallest fitting 1024–65536 bucket with the four-byte prefix, epoch=seq=1,
silent, one recipient/wrap. Before the first page, C computes the deterministic
page partition and exact response-frame sizes (fixed-size cryptographic fields,
using maximum safe-integer time width), reserves 10000 request bytes per page,
and checks these plus existing route usage plus the four-slot/600000-byte reserve
fit, without double-charging the first admitted request. Recheck remaining
planned pages, completed exchanges and the reserve before each new response;
transient refusals spend the same capacity and may leave too little for
completion. Too long/large, missing archive entries or invalid archive fails closed
before beginning transfer. No 1024-epoch capacity promise; never raise limits,
drop genesis or substitute a truncated chain. An error reply also consumes Pair
capacity; do not emit one if that would consume reserved handshake capacity.

All ingress/verification, shared binding/IP work and observation-reserve rules
in §10 apply to chain requests **including retries** across both siblings. Each
new response consumes normal outbound Pair work; exact seal replay does not
allocate capacity but still charges transport work. No new ticket attempt,
public fetch, status/evidence quota exemption or per-version quota table exists.
C services at most two chain requests per pump turn, then yields to terminal
receipts/foreground work; no new polling loop or chain RPC/relay queue. At most
six cached exchanges/group, stored under the existing group/Pair reservation;
C erases chain transport caches at original expiry or authoritative terminal;
R fences and erases them on completed:true Close or original expiry, whichever
it observes first. Relay cleanup cannot delay C termination. Binding deletion
revokes serving immediately and uses §9's physical deletion bound. This cache never
replaces lifetime outcome/auth snapshots or the canonical membership archive.
B erases failed provisional chain transport state on local rejection/expiry,
retaining its independent outcome/rejection evidence. Successful installation
keeps the verified membership chain under ordinary protected membership retention.

**Refusal and unknown.** An authenticated in-scope request can receive ChainResult
with error=unavailable|limit_exceeded|quota_exceeded|pair_expired, lists=[] and
more=false; no other error string or partial list is legal. Such a response is
authenticated retrieval refusal, never signed noncommit or fallback permission.
After a verified quota/unavailable refusal, B backs off within the original
deadline, then may send a **new request at the same unadvanced cursor with a
fresh request_id and matching Envelope ID**. Until a refusal is authenticated,
retry only the identical saved request. C never replaces a cached refusal's
response; the new ID identifies a new observation. C caches each refusal seal
by request ID and admits at most six total exchanges, including refusals, under the same
Pair reserve. A successful served cursor's request/result remain immutable.
Timeout/disconnect/missing response remains unknown: reconnect and replay exact
bytes, reverify saved prefix, never invent a page or generate nonce. Oversize or
bad pages block enrollment; stale head/expiry/cancel follows C's authoritative
r7 termination and independent evidence path. An unknown/unauthenticated endpoint
gets no chain response or reservation change. Diagnostics are add_auto.chain.*
with fixed codes only; verification failures use invalid_shape, invalid_signature,
list_rollback, rotation_required, scope_mismatch or untrusted_signer locally.
Every refusal/timeout/local-store failure leaves nonce/content blocked. Only a
verified signed terminal or committed outcome resolves enrollment.

## 9. Cleanup and terminal outcomes

C's authoritative commit/terminal transaction is r7 §§7–8, including the
selected-r6 plan retirement, both sibling fences, staged-key deletion journal,
secret erasure and durable receipt/outboxes. Save public read snapshots and their
replay journal at C before erasure; complete R plan registration before staging.
Relay unavailability MUST NOT delay authoritative termination or secret erasure.
An interrupted Context registration is replayed from C's saved public snapshot
even after expiry or creation-flag loss, through recovery Rpc (§6.1), solely for
historical reads under the original grace. Its
joiner exclusion is checked against the saved predecessor, not a later list.
This repair cannot admit ticket/Pair mutations or a new plan. C must complete
Context registration before result publication and plan registration before
staging, so any committed group already has independent read admission at R.
R cleanup cannot substitute for the authoritative C transaction.

Close follows C's saved group winner. `completed:false` removes public records
and pending request ciphertext but may retain the one accepted successful
sealed offer until original expiry to recover a lost precommit result.
`completed:true` removes that successful seal too, after C has a durable
terminal/committed outcome and independent status route. **Both Close forms
preserve §5.1 refusal seals, their frozen admission metadata and unfinished
refusal stores until original expiry.** Saved refusals may be stored/replayed
after Close without recreating request ciphertext, discovery or Pair admission.
They are terminal ticket evidence, not a second invitation or lifetime receipt. False→true is monotonic; true→false conflicts.
Both public/ticket admission gates are fenced atomically; repeated Close is
idempotent and never reopens them. completed:false does not terminate the
already selected live Pair exchange: saved B may still fetch the §8.2 chain
and complete hello/proof before original expiry. completed:true fences Pair
mutation traffic and erases its chain cache too; independent Notice/evidence
read authorization remains. Record deletion alone is advertisement cleanup. On terminal/commit C
queues completed:true closure and continues evidence delivery independently.
Both Close forms also preserve the separate §5.2 group-terminal notice slot,
cumulative lifetime through/hash and exact TerminalFenced ACK through original
expires+600000, including a not-yet-mirrored notice. This
explicit exception retains no ticket/record ciphertext or secret. Terminal
observation never requires published state, Context or a live ticket gate.

Offer expiry erases rendezvous/ticket ciphertext at original expiry, without
grace. Origin retry/journal/route metadata, including group admission ordinals
and high-water mark, lasts at most expires+600000. Reserved
bootstrap status access and notice cache end at exactly that grace deadline.
Physical cleanup is alarm-driven in batches ≤256, at most a minute apart while
rows remain; reads enforce logical expiry first. Binding deletion revokes all
access immediately and drains lifetime public snapshots/outcomes/ciphertext per
the frozen ≤24 h bound; no late callback may resurrect them. Deletion fences
retain the existing 660000-ms bound; capacity exhaustion pauses admission for
that interval. Lifetime snapshots/receipts otherwise have no TTL or eviction.
Offline/destroyed connector storage gives unknown/unavailable, never noncommit.

## 10. Capacity and accounting

All r6 §19 budgets remain independent and non-loosening. The following clarify
the shared accounting; implementing independent v6 and v7 counters is forbidden.

| Resource | Ceiling and group rule |
|---|---|
| Live slots | 2/binding, 8/account, both siblings charged; one live exposed group per A operation |
| Locator positions | 4 across versions, including reserved unpublished positions; group reserves two atomically |
| Creation | 20/account or signing principal/day; 60/publication IP/hour; each sibling charges one (a group charges two) |
| Ticket attempts | 6/group/minute, 30/group/original lifetime across v6+v7, plus 30/IP/minute and 300/IP/hour |
| Group-terminal observation | One ≤2048-byte public notice in the pre-reserved group journal, ≤4096-byte response; no per-packet cache, ordinal or durable read job; existing 64/group/10-minute status, 30/IP/minute/300/hour ingress, verification/work/observation/socket/waiter caps; logical retention expires+600000; no extra attempts or allowance (§5.2) |
| Ticket queue | 30 combined request fingerprints/group; immutable admission ordinals 1–30; cursor traversal never frees a fingerprint or refunds an attempt; exact retry still charges attempt; frozen inbox commitment ≤30 entries; at most one successful result and 29 r7 refusal seals in these same slots (≤30 × 80 KiB result-packet bytes/group), no extra queue/allowance |
| Fetch | 30/IP and verified account/minute, 300/hour; locator 120/minute, 600/10 min across both versions |
| Status | A+B combined 64/group/10 min across both pairs/modes; exact request retries charged |
| Survivor evidence | 6/verified endpoint/minute, 64/authorized plan/10 min; one pending endpoint read across plans/versions |
| Verification | 30/IP/minute; 120/binding/minute and 600/binding/10 min; misses/bad signatures charged; pre-auth ingress 120/IP/minute |
| Origin work | 120/binding/minute, 600/hour; 240/IP/minute, 1200/hour; ticket poll also 60/binding/minute |
| Binding read work | 120/binding/minute, 600/10 min; 240/IP/minute, 1200/10 min |
| Observation reserve | As wave 1–2: observation cannot spend final third of shared work ceiling; mutation/result/recovery uses full ceiling |
| Binding transport rows | 64 bootstrap groups/status rows and 64 total queued/cached read jobs across versions; 2048 quota rows |
| Lifetime authorization | 4096 total group/legacy plan capacity reservations; an r7 group's initial reservation includes its one possible plan; no double-charge on plan promotion, no eviction |
| Origin coordination | 3840 live slot admission ceiling, 8192 route rows, 8192 quota rows, 8192 revocation rows; group journal keyed to its two reserved route rows, no extra unbounded table |
| Cleanup | separate 8192 quota rows, 120/binding/minute, 600/hour; 240/IP/minute, 1200/hour; first authorized deletion+closure for both siblings pre-reserved, independent of exhausted read/work budgets |
| Pre-hello chain | Same 16 Pair packets/1 MiB; ≤6 total page/refusal exchanges/group; four slots/600000 bytes reserved for hello/challenge/accept/cancel; request/result body 2048/49152 bytes; existing binding/IP verification/work ceilings, two requests/pump turn; no new queue |
| Ordinary event | One immutable body/request_id and ≤32 recipient states/group, lifetime at C; existing 4096 group reservations; ordinary envelope/work budgets and 28-day hosted retention; at most two events/drain turn |
| Notices | 64 cached notices / 1 MiB per group across both pairs; creation 120/binding/minute, 600/10 min; exact seal retries do not allocate/charge creation again |
| Sockets/waiters | 64 total mailbox sockets/binding; 64 total ticket read sockets/origin and 16/origin/IP at upgrade, including idle and closing sockets until actual close callback; 5000-ms first-frame/idle deadlines (§5); 64 live ticket waiters/origin and 16/binding, one/packet; 16 evidence waits/binding; count HTTP waits too |
| Origins | 8 associations/binding shared across versions |

R performs group capacity and quota changes in the coordinator transaction;
concurrent siblings cannot overspend independently. Persist sliding windows;
recreation/backward clock never refills. Reject new work when durable outcome or
authorization storage cannot be guaranteed. Lifetime public snapshots and C's
receipt/list/approval/acceptance/proposal records are reserved before admission;
notification cache exhaustion cannot discard an authoritative outcome. First
cleanup remains possible when quota tables/evidence waits/notice caches are full.
Bootstrap waits count as observation and cannot crowd out cleanup/recovery.
No increase of Pair, verification, evidence or attempt limits for latency.

## 11. Failure sequences and diagnostics

Happy path (ordinary membership messages remain independently authenticated):

```mermaid
sequenceDiagram
  participant A as Owner A
  participant C as Connector C
  participant R as Relay R
  participant B as Joiner B
  C->>R: Subscribe (creation enabled)
  R-->>C: Ready
  C->>R: WorkSubscribe
  R-->>C: WorkReady
  C->>R: Rpc TerminalProbe
  R-->>C: correlated TerminalReady; only now advertise current r7
  A->>C: encrypted grouped owner requests
  C->>R: RPC Register (binding journal + atomic origin slots)
  R-->>C: Registered exact route hash
  C-->>A: encrypted OfferBundle
  A->>R: Put both exact sealed records
  R-->>A: Stored both record hashes
  R-->>C: work wake
  C->>R: Inspect
  R-->>C: published exact hashes
  C-->>A: signed group-ready (encrypted)
  A->>B: shared code, only now exposed
  B->>R: v7 availability then fetch locator
  R-->>B: non-empty bounded r7 records
  B->>B: validate/decrypt; persist r7 ticket + selected mode + first queued request
  B->>R: saved v7 packet + bounded wait
  R-->>C: work wake
  C->>R: TicketPoll after=0, limit=8
  loop More queued tickets, including refused pages
    R-->>C: TicketPackets (echo after, next, more, admission ordinals)
    C->>C: save refusals, advance handled cursor without consuming fingerprints
    C->>R: TicketPoll after=next while more
  end
  C->>C: authenticate first candidate, no reservation yet
  C->>R: TicketFence (both sibling admission gates)
  R-->>C: TicketFenced (through, inbox_hash)
  C->>R: bounded complete TicketPoll scan through frozen high-water
  C->>C: authenticate all; atomic one reservation + winner seal + all loser seals
  C->>R: ContextRegister then TicketRefusalStore(s), TicketStore
  R-->>B: push sealed ticket result
  B->>B: MAC and provisional owner request/invitation verification, no nonce
  loop Until complete fixed genesis-to-head chain verified
    B->>R: Pair chain_request (saved B, request ID, scope, verified after_epoch)
    R->>C: selected-route authenticated Pair, existing connector reader
    C->>C: live head check, bounded archive page + durable exact seal/cursor
    C-->>R: Pair chain_result (echo request ID/scope/cursor, lists, more, error=null)
    R-->>B: push or reconnect replay of exact Pair ciphertext
    B->>B: verify entire page and persist prefix atomically
  end
  B->>B: full chain + exact head + r7 offer checks, then save fresh nonce
  B->>C: encrypted Hello
  C-->>B: committed-nonce Challenge
  B->>C: encrypted proof + label + auto-accept
  C-->>A: encrypted Authorization (catch-up App available)
  A->>C: exact owner auto-approve
  C->>R: PlanRegister before any key staging
  C-->>A: signed plan-start, all-survivor rotation
  A->>C: owner-signed successor
  C->>C: atomic CAS + consume + erase + receipts + outboxes
  C-->>A: terminal evidence first (before epoch replacement)
  C-->>B: terminal evidence first
  A->>A: verify receipt, local generation, added
  B->>B: verify receipt, local witness/fence, install atomically
  C->>R: completed Close + register successor
  A->>C: current-head protocol.accept r7 (B and all other devices too)
  C->>R: ordinary publish DeviceAddedApp, all current wraps
  R-->>A: batch (B and all current devices too)
  A->>A: verify historical list/receipt + atomically dedup event
  A->>C: existing encrypted DeliveryAck (each recipient independently)
```

Discovery has a separate pre-context branch, including the old-owner case:

```mermaid
stateDiagram-v2
  [*] --> Discover7
  Discover7 --> Discover7: enabled hint, then fetch
  Discover7 --> Discover6: exact empty fetch or absent/unsupported, MAY fallback
  Discover6 --> SAS6: valid r6 offer, including old r6-only owner
  SAS6 --> R6Outcome: both human SAS comparisons and unchanged r6 commit gates
  Discover7 --> Retry7: non-empty invalid/expired only, malformed, refusal, transport failure
  Retry7 --> Discover7: bounded backoff before original deadline, same local attempt
  Retry7 --> DiscoveryFailed: stop or original deadline reached
  Discover7 --> DiscoveryFailed: conflicting usable tickets or local persistence failure
  Discover7 --> Selected7: valid ticket plus durable first-request queue and mode
  Selected7 --> R7Flow: saved request only
  Selected7 --> Reconcile7: restart, empty/unsupported callback, failure or expiry
  Reconcile7 --> Reconcile7: saved r7 retry/read/cancel, never Discover6
```

The fallback arrow never bypasses SAS6; no discovery state completes r7.
An r7 selection racing a discovery callback wins the durable mode/generation
check before that callback could start r6. DiscoveryFailed is a local attempt
outcome, not a signed terminal receipt or proof of noncommit.

Every failure class follows the state diagram and table; an implementation
exception must map to a listed class, never an ad hoc terminal receipt:

```mermaid
stateDiagram-v2
  [*] --> Creating
  Creating --> R6Only: negotiation unavailable before new work
  Creating --> Recovery: RecoveryReady or local creation flag off
  Recovery --> Reconcile: saved winner first, otherwise capability-loss terminal
  Publishing --> Recovery: flag loss or reconnect recovery-only
  Reserved6 --> Recovery: flag loss retires linked r6 plan
  Chain --> Recovery: flag loss, no fresh nonce/proof
  Staging --> Recovery: flag loss serialized with commit
  Committed --> Recovery: read/outbox/cleanup only, preserve winner
  Creating --> Publishing: all authenticated acceptances
  Publishing --> Publishing: lost ACK, exact inspect/replay while live
  Publishing --> Offered: both stored + verified group-ready
  Offered --> TicketFreezing: first valid candidate, no reservation
  TicketFreezing --> TicketFreezing: exact fence replay and complete frozen scan
  TicketFreezing --> Terminal: cancel/expiry/stale/recovery, no reservation
  TicketFreezing --> Reserved6: atomic first valid r6 reservation and all r7 refusal seals
  TicketFreezing --> Reserved7: atomic first valid r7 reservation and all r7 refusal seals
  Reserved6 --> R6SAS: creation-ready bridge initializes saved r6 status
  R6SAS --> R6Plan: dual human consent and live initial r6 plan registration
  Reserved7 --> Chain: authenticated selected Pair, no device nonce
  Chain --> Chain: bounded next page or exact reconnect replay
  Chain --> NonceReady: complete verified genesis-to-fixed-head chain
  NonceReady --> Proofs: saved fresh nonce, hello, verified challenge and proofs
  Chain --> Reconcile: invalid page, size cap, refusal or local rejection
  Chain --> Terminal: authoritative cancel/expiry/stale head
  Proofs --> Approval: verified acceptance + live owner intent
  Approval --> Staging: plan snapshot before fresh keys
  Staging --> Committed: all proposals + owner list + atomic CAS
  R6Plan --> Committed: accepted r6 proposals, rotation + CAS
  R6Plan --> Recovery: flag loss, existing-plan repair only
  R6Plan --> Terminal: authoritative r6 plan retirement
  Offered --> Offered: invalid unauthenticated traffic
  Offered --> Offered: refused ticket page, advance cursor to reach later valid work
  Publishing --> Terminal: authoritative expiry/cancel/stale
  Offered --> Terminal: authoritative expiry/cancel/stale
  Reserved6 --> Terminal: authoritative r6 termination fences group
  Reserved7 --> Terminal: authenticated bad proof/cancel/expiry/stale
  Proofs --> Terminal: intent invalidated or authoritative termination
  Approval --> Terminal: capability/head loss or termination
  Staging --> Terminal: authoritative plan retirement, commit did not win
  Committed --> Reconcile: lost delivery, reconnect, local rejection
  Terminal --> Reconcile: lost delivery or unresolved survivor stage
  Reconcile --> Verified: signed exact winner + local verification
  Reconcile --> Reconcile: timeout, pending, unavailable, quota, destroyed store
  Verified --> [*]
```

Pre-hello chain failures (no response grants terminal or member authority):

```mermaid
stateDiagram-v2
  [*] --> ChainWaiting: save exact request, nonce absent
  ChainWaiting --> ChainWaiting: lost reply, reconnect identical request/seal
  ChainWaiting --> PageVerified: matching request ID/scope/cursor and all list checks
  PageVerified --> ChainWaiting: more=true, save next request at verified cursor
  PageVerified --> HelloReady: full chain and final r7 gate, persist nonce
  ChainWaiting --> ChainBackoff: authenticated quota/unavailable refusal
  ChainBackoff --> ChainWaiting: same cursor, fresh ID only after known refusal
  ChainWaiting --> ChainBlocked: bad page, capacity, local store, changed replay
  ChainBlocked --> OutcomeRead: retain rejection/unknown, no nonce/content
  ChainWaiting --> OutcomeRead: expiry/cancel/stale/deletion, no fallback
  ChainBackoff --> OutcomeRead: original deadline, no renewal
  OutcomeRead --> OutcomeRead: missing evidence remains unknown
  OutcomeRead --> [*]: verified authoritative winner and local fences
```

Flag/rollback/reconnect sequences (same one reader and deadlines in each branch):

```mermaid
sequenceDiagram
  participant App as A/B apps
  participant C as Connector C
  participant R as Relay R
  Note over C,R: disconnect, eviction or retirement; saved journals remain
  C->>R: ordinary current-C admission
  alt C creation flag on, either required R flag off
    C->>R: Subscribe
    R-->>C: RecoveryReady (exact closed ACK)
  else C creation flag off, either R flag
    C->>R: RecoverySubscribe
    R-->>C: RecoveryReady (exact closed ACK)
  else all required creation flags on
    C->>R: Subscribe
    R-->>C: Ready (unchanged)
  end
  alt readiness ACK missing, invalid, unsupported or timed out
    C->>C: retire socket, retain unknown work, bounded backoff
  else valid readiness ACK
    C->>R: WorkSubscribe (fresh request_id)
    R-->>C: WorkReady (same request_id)
    alt WorkReady missing, invalid or timed out
      C->>C: retire socket, retain unknown work, bounded backoff
    else recovery-only and WorkReady verified
      C-->>App: protocol_result omits creation capability
      C->>C: atomic recovery fence; preserve commit or terminalize/erase
      C->>R: Rpc Inspect / saved snapshot repair / ReadPoll
      R-->>C: correlated saved state / authorized read jobs
      C->>R: Rpc ReadStore / terminal Notice / grouped LegacyRecover
      R-->>App: push or exact wait/read catch-up under original deadlines
      App->>C: saved authorized cancel, or signed evidence observation
      C-->>App: durable winner; no new authority or mode conversion
      C->>R: Rpc completed Close (both siblings, reserved cleanup)
      App->>C: retained decoder protocol.accept at current head
      C->>R: ordinary committed DeviceAdded publish/repair
      R-->>App: ordinary batch, local dedup then DeliveryAck
    else creation-ready and all eligibility checks pass
      C-->>App: ordinary protocol_result may advertise creation capability
    end
  end
  Note over C,R: flag-on never promotes recovery socket; reconnect and both ACKs
  Note over App,C: incompatible downgrade retains state, cannot reuse identity
```

Grouped-r6 initialization and recovery share the same closed bridge:

```mermaid
sequenceDiagram
  participant C as Connector C
  participant R as Relay R
  participant B as Old joiner B / survivors
  Note over C,R: Ready + WorkReady, both creation flags on
  C->>R: Register group, atomic Put by A, combined TicketPoll
  B->>C: exact r6 ticket request, authenticated reservation at C
  C->>R: selected-r6 ContextRegister
  C->>R: LegacyRecover status_register (initial live r6 checks)
  R-->>C: LegacyRecovered status_registered
  C->>R: LegacyRecover saved ticket_result
  R-->>B: exact frozen r6 sealed result, retry/catch-up
  B->>C: r6 proof/readiness/comparison, A explicit owner approval
  C->>R: fixed TH Context/status update
  C->>C: durable ordinary r6 plan and signed PlanBinding
  C->>R: LegacyRecover plan_register (initial live r6 checks)
  alt not creation-ready, expired, stale head or unauthorized
    R-->>C: correlated refusal, no new plan/slot
    C->>C: no key staging; terminate/reconcile, retain unknown if no evidence
  else exact initial plan registered
    R-->>C: LegacyRecovered plan_registered
    C->>C: stage and durably accept signed survivor proposals
    C->>R: LegacyRecover plan_register (accepted public slots)
    C->>C: owner successor + atomic r6 commit/receipt, fence both siblings
    C->>R: completed Close, preserve lifetime plan/status association
    Note over C,R: reconnect with RecoveryReady + WorkReady
    C->>R: LegacyRecover exact existing plan replay / authorized read_poll
    R-->>C: grouped authorized frozen r6 read request
    C->>R: LegacyRecover sealed read_result from saved receipt
    R-->>B: exact r6 evidence catch-up, no erased secret
  end
  Note over C,R: Lost ACK uses identical bytes/Inspect, never a new plan
  Note over C,R: Recovery cannot initialize a missing plan, even with current C auth
```

Public ticket socket failures leave the enrollment state above unchanged:

```mermaid
stateDiagram-v2
  [*] --> Upgrade
  Upgrade --> Refused: origin/IP cap full, HTTP 429, no socket
  Upgrade --> FirstFrame: atomic reservation then 101
  Upgrade --> Closed: upgrade fails or 5000-ms completion timeout
  FirstFrame --> Waiting: valid admitted TicketWait before 5000 ms
  FirstFrame --> Closing: deadline, invalid/refused frame
  FirstFrame --> Closed: actual disconnect/close callback
  Waiting --> Idle: result or scheduled wait expiry, release waiter
  Waiting --> Closing: invalid/concurrent frame
  Waiting --> Closed: actual disconnect/close callback
  Idle --> Waiting: next valid admitted TicketWait before 5000 ms
  Idle --> Closing: idle deadline or invalid/refused frame
  Idle --> Closed: actual disconnect/close callback
  Closing --> Closing: retain origin/IP reservation, refuse upgrades at cap
  Closing --> Closed: actual close callback only
  Closed --> Retry: release socket/waiter once, exact packet retained
  Refused --> Retry: bounded backoff
  Retry --> Upgrade: reconnect same packet/mode
  Retry --> HTTPWait: bounded long-poll same packet/mode
  HTTPWait --> Retry: pending, timeout or transport loss remains unknown
```

Event delivery failures preserve the committed winner:

```mermaid
stateDiagram-v2
  [*] --> EventPending: atomic commit saves body, request_id and recipient states
  EventPending --> EventDeferred: any current device has not negotiated r7
  EventDeferred --> EventPending: all current-head acceptances available
  EventPending --> EventSent: gate passes, durable ordinary seal and publish
  EventSent --> EventSent: lost publish ACK, exact seal replay
  EventSent --> EventVerified: current envelope + historical list/receipt verify
  EventSent --> EventBlocked: invalid schema/signature/context or stream gap
  EventBlocked --> EventPending: chain/prefix repaired, reverify the exact saved body
  EventSent --> EventBlocked: local event transaction fails, no projection or ACK
  EventBlocked --> EventPending: local store recovered, exact retry
  EventVerified --> EventVerified: receive-commit crash or lost ACK, exact body dedup
  EventVerified --> EventSettled: each remaining original recipient DeliveryAck
  EventSent --> EventPending: epoch retired, keep body and allocate fresh envelope
  EventSent --> EventPending: retention lost, repair stream before resealing
  EventPending --> EventPending: recipient revoked, retire only that recipient
  EventDeferred --> EventPending: incompatible recipient removed by owner rotation
  EventSettled --> [*]
```

| Failure path | Required sequence/outcome | Stable error code |
|---|---|---|
| Unsupported creation capability before new owner action | record disabled → ungrouped r6 only under its own rules; saved selected mode retained | `upgrade_required` |
| Empty v7 fetch before any accepted r7 context, including after positive availability / old r6-only owner | exact 404 unavailable → MAY discover r6; grouped sibling or old owner's ungrouped r6 → full SAS with both human comparisons | `unavailable` |
| Absent/unsupported v7 discovery before context acceptance | exact §2.2 not_found/unknown_operation/unsupported_operation → MAY discover r6 with full SAS; no automatic approval | `not_found`, `unknown_operation`, `unsupported_operation` |
| Non-empty v7 bucket, no usable entries | preserve non-empty classification, no fallback from validation failure → bounded v7 retry within original lifetime or fail | `unavailable` |
| Malformed discovery / unexpected status-body pair / 200 empty array | not empty or unsupported → bounded v7 retry or fail, no fallback from this response | `invalid_shape`, `invalid_encoding`, `limit_exceeded` |
| Discovery transport failure / timeout / other refusal | unknown or refused, never empty → bounded v7 backoff or fail at original deadline; no silent completion | `temporarily_unavailable`, `delivery_unknown`, applicable wire code |
| Multiple usable v7 tickets | fail discovery, no arbitrary selection or fallback | `protocol_conflict` |
| Empty/unsupported/failure after accepted r7 context, including late callback or restart | recheck durable selection/generation → saved r7 reconciliation only, never r6 for that code | `unavailable`, `upgrade_required`, `delivery_unknown` |
| R flag off + reconnect/eviction | Subscribe → RecoveryReady → WorkSubscribe/WorkReady → scoped recovery Rpc, never creation; exact saved result/read/cancel/outbox/cleanup | `upgrade_required` |
| C flag off, including with R on | fence creation/advertisement → retire → RecoverySubscribe/RecoveryReady + WorkReady → same saved-work drain | `upgrade_required` |
| Live flag loss / in-flight unknown | transactional R/C generation fences (§6.2) + correlated not_found/close → clear both ACKs → recovery handshake → Inspect/evidence; C winner-first terminal transition | `delivery_unknown`, `upgrade_required` |
| Crash or stale socket/callback at generation fence | restore protected generations and source-authority journal → refuse obsolete positive writes/ACKs or unprovable repair → preserve saved winner/unknown, reconcile/release original reservation only | `delivery_unknown`, `unavailable` |
| Recovery tries fresh group/Put/ticket/plan or changed replay | no new allocation/authority → not_found or idempotency_conflict; partial journal only released | `not_found`, `idempotency_conflict` |
| Recovery handshake refused by older R / lost WorkReady | no raw RPC or late ACK reuse → retire, preserve journals/unknown, bounded backoff until compatible service | `upgrade_required`, `delivery_unknown` |
| App downgrade/acceptance withdrawal | retain compatible decoders/keys/fences; incompatible binary cannot reuse identity; whole event broadcast deferred; signed evidence/cancel remains | `upgrade_required` |
| Flag-on after recovery | keep restricted socket → new socket and both ACKs before new advertisement, never reopen terminated group | `upgrade_required` |
| Grouped r6 recovery while either creation flag off | resolve saved association → r7 work readiness + LegacyRecover for old signed read/result/notice bytes; no ungrouped exemption | `delivery_unknown` |
| Initial grouped-r6 plan/status attempted in wrong mode or without live authority | creation-ready bridge repeats original live authorization before initial registration; recovery refuses initial plan without allocation, only saved status/plan repair; no staging before ACK | `not_found`, `pair_expired`, `unavailable` |
| Malformed bytes, size, crypto version | bounded reject → diagnose; no reservation or fallback after selection | `invalid_shape`, `invalid_encoding`, `limit_exceeded`, `unsupported_version` |
| Register/Put capacity or locator conflict | atomic refusal → no partial publication → cancel/reconcile; fresh action only | `quota_exceeded`, `locator_capacity` |
| Immutable replay changed | reject without mutation → fence suspect consumer | `idempotency_conflict` |
| Lost ACK/storage exception/disconnect/late mismatched RPC | retain exact journal → retire socket → inspect/replay → unknown until winner | `outcome_unknown`, `receipt_mismatch`, `temporarily_unavailable` |
| Invalid unassociated ticket/MAC/signature | charge bounded attempts → no reservation/termination → continue honest work | `invalid_proof` |
| Entire ticket page refused | save refusals → advance echoed stable cursor → next page/new wake; no deletion, refund or new admission ordinal on retry | `invalid_proof` |
| Competing valid admitted r7 packet (including changed packet from same Device) | §5.1 frozen inbox → authenticate → atomic one winner plus per-loser refusal seals → Context then refusal store → push/wait/reconnect → B terminal refused; no second success/plan/commit | `pair_used` |
| New packet after ticket fence / invalid queued packet | No new ordinal after fence; transport pair_used or local invalid_proof is not terminal evidence; exact admitted retries remain eligible under budget; independently observe §5.2 for authenticated group cancelled/expired | `pair_used`, `invalid_proof` |
| Cancel/expiry before any admission/Context for B | §5.2 C winner-first notice+erasure, keyless Store before/after Close; B independent TerminalFetch/Wait → verify committed terminal key + immutable packet/TH/header → durable terminal cancelled/expired; no winner/loser | `user_cancelled`, `pair_expired` |
| Group-terminal mirror absent / reconnect / flags off / attempts exhausted | Observation before published-state guard, existing status/IP/work quotas; pending/backoff until exact outbox replay, no new fingerprint or ticket attempt, no secret retention | `delivery_unknown`, `quota_exceeded` |
| Group-terminal bad key/signature/scope/packet/Window or changed Store | No projection/replacement; preserve evidence/fences, diagnose and bounded read retry; no fallback | `invalid_signature`, `scope_mismatch`, `idempotency_conflict` |
| Saved Context but chain/proof refuses or throws | B must observe signed status before positive replay; rejected/expired state never resumes positive work | `delivery_unknown`, applicable proof code |
| Rejected B before Context erases positive secrets | Preserve immutable public TerminalAnchor and use only narrow terminal observation; never feed opaque packet into positive ticket route | `user_cancelled`, `delivery_unknown` |
| Ticket fence ACK/page missing, changed, partial or stale | Retain candidate only, no reservation/result; exact fence replay + complete scan, or authoritative termination/unknown at deadline | `delivery_unknown`, `scope_mismatch`, `idempotency_conflict` |
| Crash before/after atomic reservation and refusal outbox, lost refusal store/push, Close/commit/cancel/flag loss | §5.1 boundary table; pre-reservation may abort; post-reservation keyless exact seal replay until original expiry, loser never promoted; no erasure delay for R | `delivery_unknown`, `pair_used` |
| Bad refusal auth/header/hash/Device, stale generation or local refusal save failure | Block projection/content; exact retry or visible unknown/rejection; no hello/fallback/install, no generic transport-error-to-terminal conversion | `invalid_proof`, `scope_mismatch`, `receipt_mismatch`, `local_store_failed` |
| Chain endpoint/key/scope mismatch | reject before serving; no first-packet identity binding, reservation change or termination from unauthenticated traffic | `unavailable`, `scope_mismatch`, `untrusted_signer` |
| Chain page missing/skipped/reordered/wrong head/root/rotation or changed replay | B blocks nonce/hello/content → diagnose → preserve unknown/rejection, no r6 fallback | `list_rollback`, `invalid_signature`, `rotation_required`, `idempotency_conflict` |
| Chain capacity/archive missing or invalid | C preflight refuses within same Pair budget → no truncated chain/nonce → signed outcome reconciliation | `limit_exceeded`, `unavailable` |
| Chain timeout/lost response/reconnect | keep exact request/seal and verified cursor → bounded identical retry before expiry; no renewed deadline | `delivery_unknown` |
| Chain quota/transient refusal or local prefix persistence failure | backoff; fresh request ID only after authenticated transient refusal; local store failure never advances cursor or creates nonce | `quota_exceeded`, `local_store_failed` |
| Chain head/expiry/cancel/deletion changes during await | fence serving/hello, follow authoritative termination/evidence; stale ciphertext cannot enable hello | `stale_epoch`, `pair_expired`, `user_cancelled`, `unavailable` |
| Bad reserved proof/acceptance | no approval → C authoritative failed transition → erase/fence both → signed terminal | `invalid_proof` |
| A intent/generation lost or local persistence fails | block approval/content → journal rejection or keep visible unresolved state → remote reconciliation | `intent_invalidated`, `local_store_failed` |
| Cancel/expiry/head/capability loss races commit | serialized winner check → committed receipt OR group terminal + plan retirement/erasure → push/catch-up | `user_cancelled`, `pair_expired`, `stale_epoch`, `upgrade_required` |
| Offline survivor/missing proposal/App gap | pending missing count → independent evidence/ordinary plan channel → no skipped rotation | `survivor_pending` |
| Invalid historical key/correlation/missing snapshot | generic unavailable, no alternate plan/keys → retain staged/unknown | `unavailable` |
| Read/wait/socket/work quota full | bounded refusal/backoff → preserve outcome and independent cleanup capacity | `quota_exceeded`, `request_in_flight` |
| Ticket upgrade/first-frame/idle deadline | release failed upgrade, or mark accepted socket closing and retain origin/IP reservation until actual close callback → exact packet retry/backoff or HTTP wait; no group cancellation | `idle_timeout`, `delivery_unknown` |
| Missed wake/push or DO restart | subscribe marks dirty → nonconsuming drain → saved read retry/new observation | `delivery_unknown` |
| Terminal delivery before/after epoch reconnect fails | keep exact outbox → evidence catch-up → runtime startup proceeds fairly | `delivery_unknown` |
| Event recipient lacks current-head negotiation | defer whole broadcast before sequence allocation → keep outbox → retry on negotiation/head wake | `upgrade_required` |
| Event signature/list/body mismatch or changed logical replay | block exposure/ACK → diagnose → verified chain/stream reconciliation; never install from event | `invalid_signature`, `scope_mismatch`, `idempotency_conflict` |
| Event offline/lost ACK/retired epoch/expired envelope | keep per-recipient pending → identical current seal replay OR stream repair and fresh current-epoch seal with same body/request_id → dedup and ACK | `delivery_unknown` |
| Event local persistence fails | no projection/stream commit/ACK → keep pending → bounded retry after store recovery | `local_store_failed` |
| Receipt valid but rejection or later revoke exists | retain historical evidence; block content; reconcile through current owner rotation, never reinstall old authority | `local_rejected`, `membership_superseded` |
| Keystore erasure interrupted | persisted deletion journal → unusable stage → idempotent restart drain, preserve active/winning keys | `erasure_pending` |
| Binding deleted / store destroyed | stop serving, drain bounded cleanup; missing evidence remains unknown | `unavailable` |

Wire HTTP failures are exactly `{error:ErrorCode}` and WSS TransportError;
RpcResult wraps errors. Use r6 §19's HTTP mapping for existing codes; adapter
`outcome_unknown`, `receipt_mismatch`, `delivery_unknown`, `intent_invalidated`,
`local_store_failed`, `survivor_pending`, `local_rejected`, `membership_superseded`,
`erasure_pending`, `idle_timeout`, `scope_mismatch`, `list_rollback`,
`rotation_required`, `untrusted_signer`, `protocol_conflict`, `invalid_signature`,
`outcome_committed` are **local diagnostic codes only**, never relay assertions.
An invalid authorized cancellation is refused, not converted to terminal proof
failure. Capability loss maps the authoritative noncommit receipt to r7's
`stale/stale_epoch` (local diagnostic `upgrade_required`), not a new receipt enum.

Each owning boundary emits `add_auto.<operation>.<outcome>` with registered
operation from `negotiate|discover|publish|ticket|chain|proof|authorize|plan|commit|read|notice|cancel|cleanup|install`,
outcome `started|progress|ok|degraded|blocked|cancelled|timedOut|failed`.
Allowlist fields: locally generated operation ordinal, side enum, mode enum,
phase enum, count, duration, queue duration, retry count, fixed errorType and
errorCode. No code/checksum, IDs derived from secrets, hashes, body/frame,
names/platform labels, keys, URLs, IPs or exception prose in exported telemetry.
Log both creation flags and readiness mode (`creation|recovery|unavailable`) at
startup/change. RecoveryReady is add_auto.negotiate.degraded with
`upgrade_required`; creation attempted in recovery is blocked/not_found;
unknown reconnect is timedOut/delivery_unknown. Retained work and deferred event
counts are counts only. Timeouts are timedOut/unknown, not failed.
Group-terminal production/mirror/read uses existing cancel/ticket/read operations,
with phase enums terminal_prepared|terminal_durable|terminal_mirrored|terminal_observed.
C reports cancel.cancelled/user_cancelled or cleanup.ok/pair_expired only after
its terminal transaction; R reports notice.ok after mirror durability and
read.ok after serving; B reports ticket.cancelled/user_cancelled or
ticket.ok/pair_expired only after verified local terminal persistence. Each is
prefixed add_auto. Bad signatures are read.blocked/invalid_signature, scope
mismatches read.blocked/scope_mismatch, changed cache notice.blocked/
idempotency_conflict, local saves failed/local_store_failed; pending is progress,
timeout timedOut/delivery_unknown. No notice/key/hash/packet, admission inference
or raw exception is logged. Round 10 adds read.blocked/packet_outcome_exists
for a known packet disposition conflicting with group projection, ticket.blocked/
packet_outcome_exists for ineligible fence/release, and ticket.progress for the
private-candidate → empty-fence → released milestones. These are local diagnostic
codes only; wire conflicts remain idempotency_conflict. Assert both cancellation
and expiry withheld-loser paths preserve the original refusal and report the
blocked branch without identifiers, hashes, keys or content. The R12 phase/milestone evidence must distinguish
pre-admission observation from R11 loser refusal and post-Context status reads.
Each table row requires an event assertion and synthetic sentinel redaction
test at its reporting boundary; propagated errors name that boundary to avoid
duplicate reports. Reference functions have no logs/I/O; adapters own reporting.
Discovery fallback emits `add_auto.discover.degraded` with the triggering fixed
wire code and discovery mode 6 before r6 discovery; this grants no human consent
and does not persist r6 selection before the r6 selection boundary.
No-usable-entry is degraded/unavailable; malformed is blocked with its validation
code; transport failure is degraded/temporarily_unavailable; timeout is
timedOut/delivery_unknown. Discovery deadline is timedOut/pair_expired; conflicting
tickets are blocked/protocol_conflict. A suppressed late fallback after selection
is blocked/upgrade_required. Emit started/ok for discovery start/valid ticket;
never log candidate bytes or exception text. Exported logs must distinguish
fallback, invalid-bucket retry and unknown transport using codes/modes only.

## 12. Component implementation and qualification checklist

This is required future implementation work, not evidence supplied by this draft.

| Component | Implementation | Required tests |
|---|---|---|
| Relay | Separate v7 routes/validators/queues; shared origin transaction/counters; binding journal/capacity reservation; signed historical admission; correlated RPCs/wakes; bounded waits/push; alarms/rollback reads; selected Context-authenticated pre-hello Pair forwarding/replay | Pre-hello only selected B signature/sender/C-recipient admitted; unassociated endpoint cannot claim route, C reply only to saved B; Pair counters/reserves include chain and exact replay; original expiry/deletion/eviction fences; Concurrent r6+r7 Register/Put capacity races; fault injection at every cross-DO journal step; neither sibling redeemable early; exact replay vs changed bytes; v6 attempts/read budgets drain same group allowance; old B SAS; terminal/deletion fences across eviction; flags off preserves reads/cleanup; wait attach/store/disconnect race; 65 idle upgrades across distinct IPs refuse at origin cap; per-IP cap, failed upgrade release, first-frame/idle boundary, ping/partial-frame nonrenewal, active-wait expiry and hibernation/close races; cursor pages across r6+r7, duplicate retries keep ordinals/attempt charges, eight invalid then honest ninth, concurrent admission/eviction/replay; invalid historical signatures/keys/null contexts; member revoke/key change during wait; original deadlines; full capacity still permits first cleanup; ordinary event publish/fetch retains only opaque ciphertext and exact current wraps, revoked fetch denied, hosted retention expiry leaves C catch-up intact; every failure diagnostic/redaction |
| Connector | Complete r7 capability gate and identity-bound acceptances; durable grouped creation/reservation/outcomes; one socket reader/RPC fence; replayable saved seals; public snapshots before staging/erasure; terminal-first outboxes; fair bounded queues; §8.2 archive paging/preflight and exact seal/cursor journal before hello | Chain multi-page genesis-to-fixed-head with old/new head races; no new keys/nonce in chain; no hello until served-through=head; missing/invalid archive, worst-case size/packet reserve, refused requests count toward six exchanges, no nonce on limit; request/header ID equality, stale refusal cannot answer a fresh request at the same cursor, same ID changed bytes/cursor conflict, lost reply/restart returns identical seal without capacity allocation; two-chain-request fairness and all chain diagnostics/redaction; Same packet exact result, two endpoints/two revisions race yields one winner; no junk burn; eight refused requests cannot starve honest ninth, cursor/refusal journal restart and wake-after-more=false; restart after reservation before Context ACK/result publication; lost Put ACK Inspect; cancel/expiry/stale/commit races retire linked r6/r7 plans; incomplete survivor negotiation; invalid acceptance/approval/hash/chain; independent saved-key verification; timeout/late RPC cannot reach App reader; wake while draining; eight-page/two-job fairness; storage exhaustion; keystore journal crash; event outbox exactly one logical event; all-current identity/head negotiation gate, old app receives no unknown operation or sequence hole, two-event drain fairness, per-recipient DeliveryAck correlation, restart/lost ACK/28-day retention/rotation reseal with same body/request_id, revoke during await; all failure diagnostics |
| App joiner | v7-first discovery/selection pin; saved packet/key/context/intent; wait/push/catch-up; exact owner-request and full-chain checks before nonce via §8.2 selected Pair chain_request/result; one proof+acceptance; signed evidence request; atomic generation/fence-checked installation | r7→r6 only before selection; corrupt ticket/owner request/MAC/chain never fallback; no nonce/hello before all pages, owner signatures, head, rotations and existing pins verify; skipped/empty/partial/wrong-scope pages, false more, wrong Device and changed replay rejected; request/header ID equality, late old refusal cannot answer a fresh ID, exact request/prefix survives reconnect without double append, known transient refusal vs unknown retry, packet/byte saturation and original expiry; failed prefix save blocks nonce; lost ticket result exact replay; restart at every save/send/install boundary; terminal push before runtime; long-poll timeout unknown; socket quota/idle close keeps packet and mode for bounded HTTP/reconnect catch-up; late receipt after Back/replacement cannot expose agent; later revoke wins; erased bearer still reads saved evidence within grace/current admission; grace ends exactly; foreground join not blocked by rejected history; ordinary device-added closed App validation, shared receipt-first dedup, historical list fetch before projection, local commit-before-ACK, late history cannot clear rejection/revoke; secure-store failure and diagnostics/redaction |
| App owner (and survivor) | grouped owner requests; save exact two seals/Put; code exposure after verified Stored+group-ready; Authorization push + App catch-up; local-intent-gated owner signature; ordinary rotation; pre-hello chain requires no new owner or member-admission operation; lifetime historical reads and staged-key preservation | B chain unavailable/invalid never authorizes A approval; full historical chain obtained through current-member lists only after ordinary admission, not an invented bootstrap ListFetch; Partial/missing/mismatched publication never exposes code; unknown ACK survives restart with identical bytes/deadline; immutable action retry; pushed vs fetched authorization identical verification; no approval after cancelled/lost intent; predecessor/proposal evidence without current membership or erased secret; terminal-before-plan A reads; staged-key cleanup requires exact plan-start hash; commit-won preserves keys; offline later epoch never rolls pins back; all-device event dedup/catch-up across epoch and conversation pruning; changed logical event refused; missing chain/signature/label/hash mismatch blocks exposure and ACK; current-head negotiation, old/mixed peers, offline receive-commit/ACK crash; event cannot install membership; all failure diagnostics/redaction |

Round-5 requirements supplement every component row above:

| Component | Recovery implementation | Required additional tests |
|---|---|---|
| Relay | Deterministic readiness table, restricted attachment across hibernation; WorkSubscribe independent of creation guard; serialized no-allocation gate; §6.1 group predicates/legacy bridge | Each flag combination with/without saved work; exact closed ACK/canonical bytes, forbidden request switching; no state-existence leak; no new rows/fingerprints/reservations/publication on refused work; live flag loss at every cross-DO await; recovery-handshake origin propagation failure, multiple control generations and stale A Put/locator/ticket admission; partial Register released without publication; snapshot repair read-only, immutable keys; grouped r6 reads/result/notice with both flags off and ungrouped r6 unchanged; reconnect/eviction/socket retirement; unchanged quotas/caps/deadlines/deletion and first cleanup reserve; diagnostic/redaction assertions |
| Connector | Keep recovery handlers when local flag off; recovery handshake + WorkReady on one reader; local winner-first recovery fence; creation capability omitted; retained decoder acceptances independent | Round-4 regression: R off after admission then reconnect and drain saved terminal/results/reads/cleanup; C off with R on/off; no RPC before both ACKs; ACK timeout/late generation/unknown errors; no new selection/approval/plan/proposal/commit; saved commit race and terminal erase; interrupted Context/proposal mirror from journal only; no empty-drain polling; r6 bridge response/group correlation; terminal-first fair drain plus DeviceAdded catch-up/ACK while omitted creation capability; flag-on requires fresh handshake; diagnostics/redaction |
| App owner/survivor | Omit new creation when C lacks advertised capability; retain r7 read/cancel/event decoders and durable local intent/rejection/key/dedup state across rollback/downgrade | Published/partial/unknown Put during flag-off cannot expose code or republish; signed A lifetime/group and predecessor/proposal reads after eviction/rotation/grace; cancellation racing committed winner; no new approval after disable; retained current-head decoder acceptance enables event catch-up; withdrawn acceptance defers broadcast; incompatible downgrade cannot reuse identity; diagnostics/redaction |
| App joiner | Persist selected mode and exact packet; recovery uses saved result/read/wait under original bounds; compatible downgrade preserves provisional keys/local witness and fences | Ticket admitted vs not admitted at flag-off; lost result, existing wait, reconnect, idle close, long-poll/cache/grace boundaries; no rediscovery/r6 fallback/new packet/nonce/proof on capability loss; terminal/committed winner verification and late rejection fences; compatible rollback event dedup/ACK after receipt-first; incompatible downgrade blocks identity reuse and retains state; diagnostics/redaction |

Cross-stack qualification must run A/B/other survivor/C/R with legacy B and mixed
flags, process kills and DO eviction between every persisted transition, all
failure-table paths, 2-second-per-request faults, original expiry boundaries,
offline survivors and saturated budgets. Measure warm open→visible ≤1 s,
accepted scan/submit→both verified added ≤5 s, durable local cancel→exit ≤0.5 s
and r7 phase targets; record actual percentiles and pending/unknown behavior.
Passing vectors alone does not satisfy any of these runtime claims.

Round-6 requirements supplement the component rows and are mandatory:

| Component | Implementation | Additional qualification tests |
|---|---|---|
| Relay | §5 closing sockets retain aggregate/IP reservations until actual closure; §6.1 mode-specific grouped-r6 bridge; §6.2 durable control/socket generations and cross-store fence journal; §14.2 exact conformance inventory | Fill 64 sockets across IPs, expire all without close callbacks, refuse the 65th; repeated sweep/late wait/result cannot renew or release; one actual close frees exactly one slot; repeat at 16/IP and across hibernation. Coherent grouped-r6 Register/Put→Context/status→dual consent→initial plan→accepted public slots→result/Close→read catch-up in each flag combination; creation initial plan succeeds only under original live checks, recovery initial plan refuses without allocation. Crash before/after binding and origin reservation/finalization, snapshot mirror write and ACK, proposal-slot mirroring, commit notification/cleanup and restriction propagation; old socket generation resumes at each await after a newer restriction, cannot allocate/publish/admit/restore slots; quota/capacity/deletion persist and committed read associations survive. Exact allow-list positive/negative dispatch for every §14.2 entry; unknown and prefix/suffix lookalikes rejected; failure diagnostic/redaction assertions |
| Connector | §6.2 protected establishment generations, atomic winner-first recovery fence, exact source-authority/snapshot/outbox journal; explicit initial grouped-r6 bridge permission; keep live consent separate from saved-work predicates | Kill/restart immediately before/after reservation plus exact result/snapshot save, proof/TH/approval/plan acceptance, each proposal acceptance and its snapshot mirror, and predecessor CAS/receipt/outbox commit; race each with recovery fence. Mirror ACK lost/late or stored after fence proves only transport completion: restore only exact pre-fence public authority, never a new key/participant/seal. Old socket reader/RPC generation resumes after new readiness/restriction: reject stale authority and late ACKs, retain winner/unknown. Committed-before-fence wins; fence-before-commit forbids CAS, atomically retires both sibling plans and journals erasure. Corrupt/missing generation journal fails closed. Exercise the coherent grouped-r6 vector with actual durable sockets/storage and both human confirmations; every §14.2 decoder and unknown/prefix rejection; all diagnostics/redaction |
| App joiner | Preserve exact r6 sibling decoding/dual human consent alongside r7; closing/transport refusal and mode restrictions are not outcomes | Legacy B completes grouped-r6 result/cleanup without any r7 body or automatic consent; reconnect after closing/flag loss preserves exact selected packet and local fences; only verified frozen r6 evidence resolves result; no fallback from selected r7; unknown/prefix App/Bootstrap operations rejected |
| App owner/survivor | Preserve original r6 comparison/owner approval and saved plan participation; adapter App inventory remains exact | Grouped-r6 live initial plan→accepted proposal→result/cleanup, then historical read after secret erasure and reconnect; recovery never signs new approval or stages a new plan; stale generation cannot activate erased/retired stage; unknown/prefix operations rejected |

Round-7 discovery requirements supplement every component row above:

| Component | Implementation | Additional qualification tests |
|---|---|---|
| Relay | §2.2 route-specific exact HTTP status/body pairs; distinguish empty unavailable from absent/disabled not_found and unsupported; no content in either error | Positive availability then empty fetch; old r6-only owner with v7-capable R; expiry/closed/restricted record filtering; empty vs unsupported body/status distinction, no echoed locator/reason/count; eligible row with missing ciphertext or storage failure returns 503, never empty; malformed/quota/oversize paths never masquerade as empty; all discovery diagnostic/redaction assertions |
| Connector | Preserve ungrouped old-owner r6 and grouped sibling selection/reservation gates; discovery hints do not grant r7 capability, approval or human consent | R7-aware B selects r6 after empty v7 bucket and completes existing r6 dual-consent path; no synthetic comparison, no auto-approval; suppression races both revisions still yield at most one group commit; all relevant diagnostics |
| App joiner | §2.2 MAY fallback only from exact empty/absent/unsupported before accepted context; validate whole response before candidate filtering; atomic saved mode/ticket/first queue; recheck mode/generation in late callbacks | Positive availability → empty → old-owner ungrouped r6 discovery with both SAS comparisons; grouped-r6 counterpart; non-empty all invalid, bad tag, expired and wrong-scope entries never become empty; valid candidate among unrelated invalid entries; malformed/empty success array, bare 404, wrong status, unavailable on availability, unknown/extra error keys, decoding and transport failures/timeouts never grant fallback; bounded retry/fail and exact deadline, no renewal; ambiguous valid candidates fail; accepted r7 then empty/unsupported/expiry/transport failure never fallback, including restart/erasure/late callback; mode save/queue failure blocks send; exported logs distinguish every failure/fallback without sentinel content |
| App owner/survivor | Preserve full r6 SAS on old-owner and grouped compatibility paths; never infer approval from B's fallback or R's discovery status | Old-owner r6 enrollment reaches genuine signed comparison/approval; no new r7 owner action or consent synthesis; new-owner grouped fallback still honors live intent, original deadline and sibling fence; diagnostics/redaction |

Round-8 loser-refusal requirements supplement every component row above:

| Component | Implementation | Additional qualification tests |
|---|---|---|
| Relay | Atomic TicketFence on the shared origin admission transaction; immutable high-water/inbox hash; per-admitted-slot refusal cache distinct from winner result; preserve on both Close forms until expiry; same ticket HTTP/wait/WSS delivery | Two valid requests both admitted before fence, same/different Device, r6 winner with r7 loser; late new packet rejected without ordinal and exact duplicate still retrieves; reject nonadmitted, winning fingerprint, wrong group/header/IDs or changed seal; no Context/key slot for losers; push/store/attach/disconnect and retry races, eviction at every fence/store/Close boundary; 30 combined fingerprints/≤29 refusals, no per-version quota reset, quota full and first cleanup reserve; ciphertext expires exactly, deletion wins; all diagnostics and winner sentinels absent |
| Connector | First valid candidate → ticket fence → complete frozen scan → atomic single reservation plus winner and all valid r7 loser seals; continue result outbox after winner delivered/Close/recovery/erasure | Actual decrypt/MAC/signature/scope/lifetime for every eligible packet; junk cannot win or receive pair_used evidence; mixed r6/r7 selection with original dual SAS; incomplete/missing/changed fence pages never reserve; no packet omitted at page/wake races; fault before/after every §5.1 durable boundary, cancellation/expiry/recovery/head loss at every await; atomic rollback on refusal seal or storage failure; no second winner after cancellation; all refused seals exist before erasure, exact keyless restart replay; unknown RPC retires reader; bounded foreground/cleanup fairness and diagnostic assertions |
| App joiner | Closed refusal variant in existing result packet decoder; verify static-bootstrap DH auth, request/header/packet/Device and local generation; commit evidence with terminal refused/pair_used; stop waits, no chain/hello/content or fallback | Actual HPKE+auth positive and wrong bootstrap/B key, forged or ticket-key-only MAC, cross-ticket/group/request/packet/Device, extra/missing fields and padding/tag failure; push/HTTP/long-poll identical authenticated refusal; reconnect/restart before decrypt/verify/local commit, expired delivery replay versus historical local evidence, duplicate refusal idempotent, later pending/transport error never regresses refused; bare pair_used never terminal; winner later cancels, loser stays refused; stale callback cannot alter new operation; secure-store failure preserves unknown/rejection; refusal diagnosable from exported logs alone, no winner metadata |
| App owner/survivor | No new approval, plan, read slot or event for a loser; ordinary chosen winner path unchanged | Exactly one successor and event or genuine cancellation; losing refusal never presented as group noncommit; R11 milestones prove both requests reached the race and the loser actually authenticated/projection committed |

### Round 9 terminal-observation additions, restricted by Round 10 (mandatory)

These augment every earlier checklist and do not close R11 by proxy.

| Component | Implementation | Tests and required qualification |
|---|---|---|
| Relay | TerminalFence/Fenced serializes both siblings with retained lifetime high-water/hash through grace; zero-only Store guard and permanent no-Context/result latch. Separate terminal HTTP/WSS observation dispatch before published/live admission; current-generation TerminalProbe gate before new grouped mutations/discovery/admission; one reserved group notice/fence slot, key-ID/signature/scope/disposition checks; C-only correlated immutable Store/ACK; Close/flag-off/expiry read independence, exact packet wrapper; no new ordinal/Context/queue | Old R probe refusal/timeout/malformed ACK disables new r7, old C missing probe cannot Register/Put/discover, flag-off probe never promotes recovery; real nonadmitted packet before/after owner cancel and expiry, zero ticket admission/Context; missing notice pending then Store push, Close before Store, dropped ACK/push, restart/eviction and exact catch-up; bad signature/key/route/header/TH, changed replay; no data/key/Device in notice; original grace equality/deletion fences; exhausted 30 attempts still allows status-budget observation, status/IP/work/window backoff, shared waiter/socket caps including closing reservations; new fingerprints never accepted via terminal route; nonzero lifetime after cleanup/Close/expiry and r6-only admission refuse release/Store, no new Context/result repair after empty fence, both admission-race orderings, missing/changed/late fence ACK and replay across restart, old Round-9 probe rejected; every failure event/redaction |
| Connector | Mandatory signed no_admissions disposition; irreversible undecided→packet_outcomes before any packet processing or undecided→no_admissions at terminal transaction; private candidate+immediate erasure, keyless empty-fence/release journal. TerminalProbe after WorkReady before creation advertisement; fresh independent terminal signer and committed ticket ID at creation; reserve public notice/fence capacity; winner-first atomic terminal receipt+private candidate/outbox+fences+plan retirement+key erasure; terminal-first keyless mirror in both readiness modes, no dependence on R/Context/packet decrypt | Probe request/ACK ID/type/generation and reconnect/retirement, r6-only creation when absent while saved r7 recovery remains; actual derived ticket → code record → saved B packet → cancel or expiry before admission → signed notice → exact Store after erasure/restart; CAS commit wins emits no notice, cancellation-vs-expiry immutable first winner, stale generation/crypto-await races; disk-full/partial transaction cannot release notice; no skG/skT/ticket/pair secrets after terminal journal drains, no resealing/backfill for old tickets; at most one commit/event, original quotas and cleanup fairness; withheld loser→cancel and →expiry emit no candidate/notice even when B has no Context; invalid/r6 admission also denies branch, lying-empty R ACK cannot override C journal, stale positive callbacks and restart cannot cross dispositions, no secret retained while fence unavailable; diagnostic/redaction assertions |
| App joiner | Require signed no_admissions (reject broad old notices); atomic durable packet-disposition guard before group projection/erasure. Atomically save public TerminalAnchor before first submission, preserve it across rejection/erasure; narrow terminal HTTP/WSS catch-up without op.request or Context; signed status observation before chain/proof replay with Context; verified cancelled/expired projection with local generation/fence transaction | R12 cancel-before-admission and expiry-before-admission reach terminal cancelled/expired, never unknown/pair_used once notice verified; reject code-holder/relay forged notices, bad commitment/signature/TH/Window/PH/header, stale callbacks, mixed success fields; local rejection erases all bearer/private material but exact observation succeeds; lost push/reconnect, quota backoff and grace end; injected chain/proof throw still performs status read before any retry; no positive work after rejection/expiry, no no-context early return starvation; save/erasure crash, duplicate terminal stable, withheld/unverified loser cannot authenticate a substitute group notice after cancel or expiry; known admission/Context/refusal/commit blocks group projection and preserves keys/own result path; verified loser remains refused, commit conflict preserves authority; each failure event/redaction |
| App owner/survivor | Existing authenticated cancel and status evidence only; no extra approval or cleanup permission from group notice | A cancel before any B context resolves via its ordinary saved signed evidence; group notice never retires survivor stages or fabricates a plan, winner or loser; commit-won cancellation preserves installed keys and genuine removal flow |

## 13. Independent review questions

The executable [adapter reference](../reference/ts/trusted-add-auto-adapter.ts)
checks closed schemas, publication/snapshot correlation, monotonic replay,
saved-key evidence authorization, stable ticket pages, socket admission/deadlines
and pre-hello chain admission, pagination, cursor replay, complete-chain and
Pair budget checks, plus recovery negotiation/operation admission and the closed
grouped-r6 recovery bridge. Round 7 adds pure route-specific discovery response
classification, actual record decryption and pre-context fallback decisions in
[the discovery reference](../reference/ts/trusted-add-auto-discovery.ts).
The [shared vectors](../vectors/trusted-add-auto-v1-r7-adapter.json)
include exact canonical bytes/hashes for every new frame, Bootstrap operation,
App body and HTTP body, a genuinely encrypted all-recipient DeviceAddedApp and
shared event negatives, historical reads, genuine pre-hello chain Pair
ciphertext, a 33-epoch multi-page archive, chain negatives and a compact
nine-request ticket pagination regression (eight invalid HPKE packets, then
the honest frozen request, within the unchanged time/attempt budgets). One
`grouped_r6_lifecycle` executes the actual grouped sibling: registration and
publication, authenticated r6 ticket/Context/status, both signed comparisons,
initial plan, signed proposals, committed successor/receipt, cleanup, reconnect
and genuinely sealed historical result, with canonical frame bytes/hashes.
Round 8 adds `loser_refusal`: two genuine admitted requests, a frozen inbox
commitment, exact new frame bytes and a genuinely sealed/bootstrap-authenticated
loser refusal. It records reference milestones explicitly, not hosted completion.
Round 9 adds `group_terminal`: a fresh terminal-key-committed Ticket using
unchanged record/request crypto, counterfactual cancelled/expired journals,
public notices/Store/ACK/wait/result bytes, independent signature inputs and
post-erasure public-anchor verification. Round 10 adds the signed no_admissions
disposition and TerminalFence/Fenced bytes to that section. These scenarios
are separate outcomes,
never both terminal decisions in one journal. The pure reference decisions do
not simulate Cloudflare storage, hosted admission, app UI or physical erasure.
Regenerate only these fixtures with
`bun protocol/reference/ts/generate-trusted-add-auto-adapter.ts`; run
`cd protocol/reference/ts && bun test` under the machine guard. The standalone
Notice and `recovery.legacy_pairs` samples remain shape-only; the separate
grouped-r6 lifecycle is cryptographically coherent. All fixture seeds are public;
the new execution uses unchanged r6 constructors and the frozen sibling, without
rewriting existing crypto vectors. Reference facts still claim no durable
transaction, physical socket closure, local human action or erasure proof.

1. Audit the cross-DO journal/admission protocol against the actual Cloudflare
   transaction/yield boundaries, including binding deletion during origin Put.
   Is every legacy v6 path forced through the immutable group association?
2. Confirm lifetime A group-level reads before any plan and 4096 shared lifetime
   reservations are acceptable storage/privacy policy. No eviction is allowed;
   a high-churn binding eventually refuses new groups.
3. Review MemberFetch current-key selection and invalidation during epoch change,
   versus historical predecessor/proposal-key selection, for confused-deputy
   or cache-key collisions. Removed B has only its bounded bootstrap access.
4. Validate atomic origin-wide upgrade reservations, idle/first-frame deadlines,
   hibernation reconstruction, waiter caps and observation-reserved work with hosted
   tests. The warm latency targets are unmeasured; no security check may be
   weakened to reach them.
5. Confirm the frozen bootstrap Envelope limits cover all non-evidence bundles
   at maximum list size; pre-hello chains use the closed §8.2 Pair mapping,
   including refusal caching and conservative handshake reserve. Audit the
   unsupported long-chain boundary and budget/phase gates at hosted maximum
   sizes; never an unbounded field in Authorization/evidence. Oversize fails
   closed; independent evidence handles the 131072-byte bucket. Confirm that
   request-ID-bound refusals, six-exchange accounting and conservative reserved
   capacity behave correctly across crash/reconnect without resetting the window.
6. Re-review the inherited bearer-code/counterfeit-root limitations in r7 §11.
   This adapter improves delivery and atomicity, not intended-agent assurance.
7. Audit cursor persistence with refusal/reservation journals, grouped legacy
   admission and concurrent wake/reconnect races. The ninth-request regression
   proves reference traversal and genuine ticket validation; adapter tests must
   prove durable ordinal/attempt accounting without page consumption or refunds.

8. Review ordinary event catch-up gating against the frozen all-device connector
   stream: a later old app defers the whole event broadcast until authenticated
   current-head r7 negotiation or owner removal. Confirm this availability limit
   is acceptable, and enforce decoder retention/no incompatible identity reuse
   on app downgrade; no subset routing or unknown-operation delivery is authorized.
   Audit atomic event/stream projection, per-recipient DeliveryAck and repair
   resealing with hosted lifecycle tests. Reference policy is not storage proof.
9. The existing r6 §19 App table also names operations absent from the base
   spec §13 table (for example `trusted_add_status`). **Proposed resolution from
   independent review:** the accepted operation set is the explicit union of the
   base table and the applicable authenticated negotiated extension tables, with
   a conformance inventory for **each** extension. Every entry keeps its exact
   body, direction, phase and authorization; unknown operations still fail closed,
   without prefix matching. §14.2 supplies this adapter's inventory without
   changing frozen r6/base text or bytes. Remaining question: independently approve
   and inventory the other extensions/base integration before relying on that
   union as a complete inherited operation inventory.

10. §6.2 now requires transactionally recorded fence/control/socket generations
    and exact pre-fence source-authority journals; §12 requires crash schedules
    around reservation, proposal acceptance, snapshot mirroring, commit and stale
    socket generations. Residual question: does the actual hosted/native storage
    implementation satisfy those transactions and cross-DO reconciliation under
    process kill, eviction and flag-change races? R's correlation checks and C
    authentication cannot prove that storage property. Neither boolean reference
    facts nor vectors qualify it or supply endpoint commit evidence.

11. Audit §2.2's empty/unsupported vs invalid/malformed/transport distinctions
    in actual HTTP/client error conversion. Can any generic boolean availability
    helper, filtered candidate list, missing stored ciphertext or late callback
    erase the distinction or bypass durable mode/generation? Confirm the
    positive-v7-hint → empty → old-owner r6 dual-SAS path end to end and prove
    suppression cannot silently complete r6. Owner policy is decided; native
    crash persistence, response mapping and content-free diagnostic assertions
    still need independent implementation review/qualification. Pre-context B
    cannot learn genuine owner expiry from absence; retry budgets must remain
    locally bounded without claiming counterfeit-root/deadline assurance.

12. Independently review the new §5.1 static-bootstrap DH/HKDF refusal authenticator,
    its three A7 domains, key separation, all-zero rejection and ticket-relative
    authority. B can authenticate C's bootstrap private-key possession without
    a winning offer/chain, but this is not a transferable signed receipt or
    genuine-root assurance. Confirm Dart and TS exact bytes, keystore support,
    pre-reservation all-seals transaction and keyless delivery after erasure.
    Audit the pre-reservation fence’s availability/latency cost (≤30 entries)
    and strict no-resurrection semantics on crash/expiry/recovery. A malicious R
    can lie about its own admission; authenticated R receipts do not remove that
    inherited availability trust. Qualification MUST include D5/R11’s reached
    milestones: a failure before both valid requests are admitted is coverage
    failure, never evidence of a winning/losing race outcome. Hosted qualification
    and independent review remain open; these reference tests do not close D5.

13. Independently review §5.2's new issuance constraint: ticket_id commits to a
    fresh terminal-only Ed25519 key via a domain-separated truncated SHA-256.
    Is 128-bit targeted second-preimage security and collision-checked issuance
    acceptable, including the lack of retrofitting for old random-ID tickets?
    Confirm original r7 schemas and all frozen crypto vector bytes remain exact;
    this is an additional issuance/qualification rule, not claimed compatibility
    for previously issued adapter groups. No secret is retained for late reads.
14. Audit the content-free no_admissions group notice and observation quotas:
    it reveals only an already registered group's fixed cancellation/expiry plus
    the no-packet-outcomes branch, proves no packet participation and grants no historical member/plan authority. Confirm
    exhausted lifetime attempts cannot starve independent status-budget reads,
    while public observation cannot evade ingress/work caps or exhaust cleanup.
    Verify original grace/Close/deletion races and signed terminal-before-positive
    scheduling after rejection/erasure in hosted R12. Pure reference transaction
    decisions cannot establish real native erasure, storage atomicity or UI logs.

15. Round 10 closes the withheld-loser substitution by signed disposition plus
    irreversible C branch and R empty lifetime fence. Independently audit that
    **every** source of admission, Context, r6/r7 result and reservation records
    packet_outcomes before work and rechecks it at commit; no old/missing journal,
    async candidate, repair path or restart may default to untouched. Confirm
    the availability cost for any admitted-but-unprocessed/invalid/r6 packet is
    acceptable. Qualify private-candidate/erasure/fence/release transactions and
    retained lifetime summaries across real storage eviction/cleanup; a relay
    check or a B already knowing its loser status cannot substitute for C's
    invariant. The new signed field/probe echo are incompatible with broad
    Round-9 notices; independently verify roll-forward handling for saved work.

## 14. Closed-operation dependency audit (Round 4)

The complete r7 extension and this adapter were checked for data dependencies.
Each step below has an explicitly listed producer/transport; none assumes
pre-hello ordinary membership. This inventory is normative routing guidance,
not additional operations or authority.

| Data needed / consumer | Listed producer or permitted local source |
|---|---|
| R readiness / C | §2 Subscribe/Ready or §2.1 RecoverySubscribe/RecoveryReady; §6 WorkSubscribe/WorkReady in either mode |
| Current peer capabilities / C | spec §13 protocol/protocol_result, identity/head-bound protocol.accept |
| Owner creation context / C | §8 App trusted_add_auto_offer, existing local verified predecessor |
| Both records and publication proof / A,C | §3 Register/Registered, Put/Stored, Inspect/Inspected; §8 offer_bundle/group_ready and App offer_result |
| Ticket/bootstrap keys / B | §2 fetch; exact sealed record opened locally from code |
| Owner request, offer, invitation / B | §5 ticket/wait result, MAC-bound complete request; no separate owner-request fetch |
| Losing ticket outcome / B without winner context | §5.1 C-generated bootstrap-authenticated refusal in existing result packet; saved B key/packet, no Pair or chain access |
| Complete predecessor chain / B before hello | §8.2 closed chain_request/chain_result over selected reserved Pair; C local signed-list archive |
| Nonces, transcript, role proofs / B,C,A | local independent RNG only after B chain gate; §8 hello/challenge/accept; Authorization carries exact proof |
| Label and acceptance / C,A | §8 accept Submission, then authorization Notice or authorization_get/result App |
| Owner approval / C | §8 trusted_add_auto_approve/result, A local live intent and verified chain |
| Plan, survivor public proposals, owner successor / A,C,survivors | spec §13 membership_prepare/membership_plan/key_proposal/membership_commit/membership_result under current-member admission; §8 plan_start/plan_binding Notices; C registers §4 public read snapshots |
| Final successor, approval, start/plan, receipt, label, metadata, event / B installation | §7 signed evidence-request/result (Notice only if it fits); C durable commit/outbox, not a B membership_result App before admission |
| Terminal outcome / A,B,survivors | §7 MemberFetch or saved-key EvidenceFetch, §8 evidence Notice; pre-admission B additionally §5.2 signed no_admissions notice after empty terminal fence/release; status_changed only wakes a fresh read |
| Reconnect without erased secret / A,B,survivors | §2.1 restricted readiness + §6.1 recovery Rpc, §4 saved public snapshots + §7 signed reads; ordinary member admission only when current; no secret reconstruction |
| Cancellation winner / A,B | §8 trusted_add_auto_cancel App or reserved B cancel Pair, then §7 signed outcome; ACK alone insufficient |
| Historical event lists / admitted devices | spec §16 lists/list_batch after normal admission; §8.1 all-device App + ordinary publish/fetch/DeliveryAck |
| Subsequent head and missing streams / current/returning survivors | spec §16 lists/list_batch and fetch/batch under stable-key returning-survivor admission; existing recovery for gaps; historical reads alone cannot admit Apps |
| Cleanup, expiry, erasure and local fences | C authoritative transaction/journals/local trusted clock, §3 Close; no new remote data required |

No additional missing operation was found in this pass. The inherited r6 base
App-table ambiguity remains the separate review question §13.9; this document
does not revise frozen r6 or revision-2 bytes.

### 14.1. Flag/rollback/downgrade/reconnect closure scan (Round 5)

Each path below was rechecked against the permitting operation. This scan adds no
creation authority and leaves the inherited §13.9 question untouched.

| Checked path | Recovery producer/operation and remaining bound |
|---|---|
| R off + reconnect, DO eviction, RPC/socket retirement | Subscribe→RecoveryReady→WorkSubscribe/WorkReady; saved-state Rpc, generation fence, existing deadlines |
| C off with R on or off; startup with saved work | RecoverySubscribe→RecoveryReady→WorkReady; handlers remain attached, no local reservation/new result |
| Both flags on after restricted socket; live R/C flag loss | No socket promotion; serialized fence/retirement and fresh handshake; Inspect/evidence resolves unknown winner |
| Missing/old/malformed readiness or WorkReady | No legal RPC; preserve unknown and retry compatible service, never bypass authentication or fall back selected mode |
| Partial Register, lost Registered/Stored, unpublished Put | Inspect/exact durable ACK-only replay; Close releases original partial journal; cannot complete registration/publication while disabled |
| Already admitted ticket, pending wait, lost push, saved result not yet stored | Exact packet retry/wait, saved Context repair + TicketStore within original expiry; no new fingerprint/selection or regenerated seal |
| Unselected queued ticket and pre-hello chain/hello/proof reconnect | No new selection/proof/nonce; capability-loss terminal and signed outcome read; original Pair limits remain, selected revision retained |
| No B Context/admission after cancellation/expiry or B local rejection | §5.2 signed no_admissions notice only after C irreversible branch and empty lifetime TerminalFence/Fenced+release; exact TerminalFetch/Wait with saved anchor/current recovery generation; keyless replay, no creation/live gate; admitted branch retains own evidence path |
| Interrupted Context registration / missing TH at R | ContextRegister read-only repair from C's frozen reservation; existing group/fingerprint capacity, original B grace; no Pair admission |
| Existing plan proposal slot absent at R / staged survivor after rotation | PlanRegister only for existing plan/preaccepted saved public slot; signed predecessor/proposal read, lifetime authorization, exact staged-key hash |
| Pending Authorization, approval or membership prepare/commit at flag loss | Saved authorization read/cancel allowed, no new positive mutation; winner-first terminal transaction/plan retirement then evidence |
| A/B evidence push lost or cache observation expires | ReadPoll/ReadStore/Notice; fresh signed observation allowed for existing group, no cache renewal; B grace/current membership, A lifetime |
| R r7 on/r6 off at negotiation or during creation | RecoveryReady and WorkReady, omit new creation capability, no sibling registration; existing groups use winner-first recovery, ungrouped r6 flag semantics unchanged |
| Group selected r6, r6 creation flag off (and r7 on/off) | Associated frozen v6 read/result bytes + group-scoped LegacyRecover over r7 readiness; combined TicketPoll and Close; no ungrouped v6 exemption |
| C terminal-first outbox, cleanup saturated, runtime restart | Recovery Rpc Notice/read result/Close, independent first-cleanup reserve, fair terminal-first queues; no dependency on creation |
| Committed DeviceAdded, omitted creation capability, offline app, stream/epoch repair | Retained identity/current-head decoder protocol.accept, ordinary publish/fetch/list repair/DeliveryAck; saved immutable outbox, no creation gate |
| Compatible app flag rollback/binary downgrade | Retained decoders, keys, intent/rejection/dedup journals and decoder acceptance; evidence/cancel continue independently |
| Incompatible app downgrade or capability withdrawal | Prohibit identity/provisional-state reuse; retain protected state for compatible binary or owner remove/re-enroll; defer whole event broadcast |
| Expiry, bootstrap grace equality, removed B, binding deletion/destroyed store | Existing logical deadlines/deletion win; allowed reads never reopen expired access; unavailable remains unknown, no fabricated noncommit |

No further operation dependency was found in this scan. Recovery-capable binaries
and intact admitted storage remain availability prerequisites, not bypassable gates.

### 14.2. Adapter operation conformance inventory (Round 6)

This is the complete inventory of **this adapter's** closed decoder surfaces;
it is not an inventory of all other extensions. A name is accepted only in its
listed surface, with its exact schema, direction, readiness, selected revision,
phase and authorization from the referenced section. Negotiation never grants
arbitrary operation dispatch. Implementations SHALL test every listed name and
reject unknown names and prefix/suffix lookalikes; no permissive prefix matching.
App admission still uses ordinary authenticated scope/stream rules. Retained
read/cancel/event permissions during rollback remain exactly §§2.1, 6.1 and 8.1.
The proposed cross-extension union rule is recorded at §13.9; this inventory
changes no frozen base or r6 allow-list text or object bytes.

| Decoder surface | Exact names | Schema / admission |
|---|---|---|
| Frame | `add_auto_subscribe`, `add_auto_ready`, `add_auto_recovery_subscribe`, `add_auto_recovery_ready` | r7 §3 and §2.1; current C socket, exact ACK and generation |
| Frame | `add_auto_group_register`, `add_auto_group_registered`, `add_auto_group_put`, `add_auto_group_stored`, `add_auto_group_inspect`, `add_auto_group_state`, `add_auto_group_close`, `add_auto_group_closed` | §3; current C RPC / original current A Put/Inspect; recovery §6.1 |
| Frame | `add_auto_context_register`, `add_auto_context_registered`, `add_auto_plan_register`, `add_auto_plan_registered` | §4; C RPC, selected mode and saved snapshot correlation |
| Frame | `add_auto_ticket_fence`, `add_auto_ticket_fenced`, `add_auto_ticket_refusal`, `add_auto_ticket_refusal_stored` | §5.1; C-only correlated fence/refusal RPC, immutable admitted losing slot, no second Context |
| Frame | `add_auto_terminal_probe`, `add_auto_terminal_ready` | §5.2; exact no_admissions policy echo, current-C-only correlated support after WorkReady, required for current creation, no recovery promotion |
| Frame | `add_auto_terminal_fence`, `add_auto_terminal_fenced` | §5.2; current-C-only correlated recovery RPC on saved group through grace; irreversible both-sibling latch and lifetime summary; only zero permits C release/Store |
| Frame | `add_auto_group_terminal`, `add_auto_group_terminal_stored`, `add_auto_ticket_terminal_wait`, `add_auto_ticket_terminal` | §5.2; C-only Store RPC versus public read-only wait/result; committed verifier, no admission/Context, original grace |
| Frame | `add_auto_ticket_wait`, `add_auto_ticket_poll`, `add_auto_ticket_packets`, `add_auto_ticket_result`, `add_auto_ticket_result_stored` | §5; public Wait versus C RPC; immutable grouped cursor/result |
| Frame | `add_auto_work_subscribe`, `add_auto_work_ready`, `add_auto_work_available`, `add_auto_rpc`, `add_auto_rpc_result` | §6; one current C reader, two ACKs, closed inner union, generation/ID correlation |
| Frame | `add_auto_legacy_recover`, `add_auto_legacy_recovered` | §6.1; selected-r6 grouped bridge, mode-specific permissions, frozen inner bodies |
| Frame | `add_auto_evidence_fetch`, `add_auto_member_fetch`, `add_auto_read_pending`, `add_auto_evidence_result`, `add_auto_read_poll`, `add_auto_read_requests`, `add_auto_read_result`, `add_auto_read_result_stored` | §7; signed saved-key read or ordinary member proof; C RPC read jobs/results |
| Frame | `add_auto_notice`, `add_auto_notice_stored` | §8; C RPC, one saved authorized recipient, independent cache |
| Legacy request | `add_code_status_register`, `add_code_plan_register`, `add_code_ticket_result`, `add_code_read_poll`, `add_code_read_result`, `add_code_notice` | Exact §6.1 bridge union only; no raw legacy creation bypass |
| Legacy response | `add_code_status_registered`, `add_code_plan_registered`, `add_code_ticket_result_stored`, `add_code_read_requests`, `add_code_read_result_stored`, `add_code_notice_stored` | Each maps only to its listed request (§6.1); errors remain TransportError |
| Bootstrap | `offer_bundle`, `group_ready`, `chain_request`, `chain_result`, `hello`, `challenge`, `accept`, `authorization`, `plan_start`, `plan_binding`, `status_changed`, `evidence`, `cancel` | §8 exact operation/body/direction table; §8.2 pre-hello gate; Pair and Notice are distinct admission surfaces |
| App | `trusted_add_auto_offer`, `trusted_add_auto_offer_result`, `trusted_add_auto_authorization_get`, `trusted_add_auto_authorization_result`, `trusted_add_auto_approve`, `trusted_add_auto_approve_result`, `trusted_add_auto_cancel`, `trusted_add_auto_cancel_result`, `trusted_add_auto_device_added` | §§8–8.1 exact bodies, requests/results and C-only all-device event; negotiated decoder and retained saved participation |
| Ticket plaintext | `TicketRefusal` | §5.1 exact adapter-only decrypted refusal; successful r7 ticket-result stays frozen; not a public frame selector |
| HTTP body | `availability`, `fetch`, `records`, `ticket`, `ticket_wait`, `ticket_pending`, `ticket_result`, `terminal_wait`, `terminal_result`, `error` | §2 method/path plus §§3, 5, 11; these are reference body selectors, not extra wire keys/operations |
| Transport error | `error` | §11 exact TransportError/HTTP error, fixed ErrorCode only; no outcome authority |

Ordinary dependencies keep their existing separate decoders and schemas:
current-member admission, Pair/Envelope, Register/SignedList, publish/stored,
fetch/batch, ListFetch/ListBatch, DeliveryAck and the §14 membership/protocol App
operations. Their use grants no extra adapter entry. Conformance compares the
inventory above to the reference registries and checks closed nested objects;
product qualification must additionally exercise actual dispatcher permissions,
including creation-ready initial r6 registration and recovery-only refusal.


## 15. Round 11: exact-packet closure and withdrawal (2026-11-06)

Owner-authorized additive extension; **independently reviewed** (2026-11-06: first review
required four changes, all fixed; follow-up review approved with no findings). This section
supersedes §5.2's unresolved-only availability restriction for the NEW objects
below. No existing object, constructor, signature domain, vector or fixture is
changed. In particular, `no_admissions` and its empty lifetime fence remain
unchanged, and known losers still require their original refusal. New
negative-only packet certificates do not create positive packet-processing
authority in the irreversible no_admissions branch.

### 15.1 Packet closure authority

At issuance, before exposure, skG signs a public `PacketAuthority` certificate:

```text
Scope = {extension:"trusted_add_auto_v1",revision:7,confirmation:"bearer_v1",
         capability:"trusted_add_auto_v1_r7",group_id,origin,ticket_id,
         ticket_hash,issued,expires}
PacketAuthority = {body: Scope & {delegate_sign:hex32},
                   verification_key:hex32,signature:hex64}
signature = Ed25519(skG,A7("packet-authority") || C(body))
```

`verification_key` is pkG, checked against the EXISTING terminal-ticket-id
constructor. Derive a group-scoped negative-only seed from C's already retained
identity signing seed (all below are NEW constructors):

```text
skP = HMAC-SHA256(C.identity_seed,A7("packet-terminal-key") || C(Scope))
delegate_sign = Ed25519.public(skP)
```

Recompute skP only while signing, then zero its temporary buffer. Never expose
C's stable identity key in this public proof or persist skP. The certificate delegates ONLY the new `packet-terminal` domain, never ticket,
reservation, membership, group notice or success authority. Persist it and Scope
as public bytes before exposure. Erase skG at first packet processing exactly as
before; no new retained private key, delayed erasure or bearer retention is
introduced.
Legacy journals without this certificate cannot be backfilled after erasure.

When C's winner-first transaction has durably chosen cancelled/expired, it may
sign this separate result for an admitted r7 packet's exact header/hash:

```text
PacketTerminal = {type:"add_auto_packet_terminal",authority:PacketAuthority,
 body: Scope & {header:HpkeHeader,packet_hash:hex32,
   disposition:"packet_noncommitted",state:"cancelled"|"expired",
   reason:"user_cancelled"|"pair_expired"},signature:hex64}
signature = Ed25519(skP,A7("packet-terminal") || C(body))
```

The reason must match the state. C checks the current durable group, certificate,
original lifetime, header scope and absence of commit inside that transaction.
It never signs for a known invalid packet or known loser. If Context exists,
only its exact accepted packet is eligible: a cancelled reserved packet remains
reserved history, with its ordinary noncommit evidence available. This closure
is a distinct packet noncommit assertion, not a fabricated winner/loser. A
committed group issues none, including after restart or delayed work. Persist
at most 30 immutable results, one per hash, and replay exact bytes.

B verifies both signatures, existing ticket-ID commitment, immutable local
anchor's ticket hash/window, exact header, and SHA256(C(anchor.packet)). No
private key, Ticket bearer, Context or clock witness is needed. In a generation-
checked atomic evidence/erasure transaction, unresolved/admitted B may project
refused using the existing cancelled/expired presentation. A saved loser or
commit blocks substitution. A B with saved Context continues its status path.
No new presentation is authorized. Public no_admissions projection stays strict.

### 15.2 Authenticated withdrawal and reservation ordering

Before erasing local keys, B durably saves a negative-only request:

```text
Withdrawal = {packet:HpkeRequestPacket,signature:hex64}
withdrawal body = {header:packet.header,packet_hash:SHA256(C(packet))}
signature = Ed25519(B.device,A7("packet-withdrawal") || C(withdrawal body))
```

The signing public key is ALREADY committed in the original encrypted signed
TicketRequest. C decrypts/verifies the original packet and ticket proof, or uses
its durably validated request/Context for the exact same hash. A public claimed
key is never accepted. The code itself does not authenticate withdrawal.
C commits applicable ticket-verification debits independently of the withdrawal
transaction, before doing uncached verification work. The existing 6/group/minute,
30/group/lifetime and global ticket-verification limits are not refunded by a bad
withdrawal signature, failed candidate selection or failed terminal write; their
records survive restart. Durably validated exact requests may reuse their cache
without a new ticket-verification debit. The separate negative-signature/work
budget still applies on each withdrawal attempt. Validation/cache/refusal writes
confer no candidate or cancellation authority. After synchronous verification,
withdrawn-hash insertion, candidate journaling and the reservation/terminal decision
serialize in C's existing SQLite transaction. Every candidate/select/reserve path
rejects a withdrawn hash. Invalid signatures mutate no cancellation/reservation state.

If no reservation exists, C durably journals its candidate before accepting
its withdrawal. C chooses the first valid nonwithdrawn packet under
its existing ordered admission/freeze rules. A withdrawal of C's saved candidate
ends A's group as cancelled; if selection has not happened, the first valid
packet in the frozen admission-order prefix is that candidate. C MUST preserve
all admission entries, including `packet:null`. Without an existing durable
candidate/reservation, C MUST NOT select past an earlier entry whose packet it
cannot validate or conclusively exclude. A missing ciphertext is not an invalid
packet: only durable exact validation, refusal or withdrawn evidence can resolve
that entry without ciphertext. An unresolved prefix may accept the authenticated
later packet's own withdrawal tombstone, but creates no candidate or group
terminal; diagnose the blocked prefix and retain the earlier packet's authority.
Withdrawal of any other packet removes ONLY that packet. The selected author can already
consume that one-shot selection and prevent this attempt from completing; the
extension makes that refusal timely and authenticated, granting no third party
or unrelated code holder cancellation authority.

If the exact packet is already reserved, withdrawal does NOT undo reservation
or select another B: its verified author is the reserved B and the request is
processed as that B's ordinary user cancellation, preserving Context and all
winner-first membership/terminal checks. If commit won, it remains committed.
A withdrawal of another hash cannot cancel the reserved group. Duplicates are
idempotent. Persist withdrawn hashes (at most 30) across restart until ordinary
group retirement; do not reset/refund admission counters or reopen a fence.

### 15.3 Additive transports and bounds

On the EXISTING public ticket/read WSS, add this closed negative-only frame:
`{type:"add_auto_packet_withdraw",packet,signature,wait_ms:0}` (<=11264 bytes).
Return `{pending:true}` or a PacketTerminal. R admits a previously unsubmitted
exact packet through the unchanged 6/minute and 30/lifetime positive admission
checks; queueing its withdrawal occurs in that same synchronous admission
transaction, before wake. An existing association uses status/ingress budgets,
not a second positive admission. R cannot validate the encrypted signer: store
one pending signature per admitted packet, replaceable on retransmission, with
no new fingerprint. C validates each under existing verification/work budgets;
invalid signatures are diagnosed and cannot become terminal evidence.

Add C-only recovery RPCs (current binding lease, existing work budgets):
`{type:"add_auto_packet_poll",group_id,after:0..30,limit:1..8}` returns
`{type:"add_auto_packet_jobs",group_id,after,next,more,jobs:[{admission,revision:6|7,
packet_hash,header,packet:HpkeRequestPacket|null,withdrawal:hex64|null}]}`.
Return both sibling revisions in admission order, so an earlier valid r6
candidate cannot be displaced by an r7 withdrawal. Only r7 entries carry a
withdrawal or receive PacketTerminal. Preserve the original admission cursor; original
packet ciphertext disappears at original expiry, while header/hash metadata
survives to original expires+600000. No positive authority is restored.
`{type:"add_auto_packet_terminal_store",group_id,route_hash,result:PacketTerminal}`
returns `{type:"add_auto_packet_terminal_stored",group_id,packet_hash}`.
Store/result maximum 4096 bytes. R verifies both signatures, route scope and
existing exact admitted hash/header, and caches at most 30 public results in the
existing bounded group row through grace. C polls negative work before positive
selection; terminal replay also runs with creation disabled. Original terminal
HTTP/WSS observation can return the NEW PacketTerminal variant for that exact
association. An already active ordinary TicketWait is also settled immediately
with this NEW negative object when that exact packet closes; B verifies its
anchor and completes erasure before any result decryption/positive work. This
avoids waiting for the old 25-second positive-read timeout. This is an added
negative variant, not a new success form; existing result/notice schemas remain
unchanged. All reads share
the existing 64/group/10-minute status budget, ingress, waiter and work limits.
Close never clears metadata/results, original grace/binding deletion wins.

### 15.4 Security argument — independently reviewed (2026-11-06)

A gains no authority. B gains exact-packet withdrawal before reservation; only
the selected author can end A's attempt. Reserved B uses its existing cancel
rights; neither branch grants membership, approval or replacement selection.
C gains a narrowly delegated packet-terminal signer that survives bearer/key
erasure through a scoped derivation from its existing identity secret, with no
new retained private material. Distinct ticket scopes derive unrelated public
keys; public proof does not expose C's stable identity key. Compromise of that
existing identity secret also compromises these scoped terminal signers. C must be
trusted for terminal transaction correctness, as for all existing outcomes.
R gains only bounded opaque negative-work storage and public proof caching;
it cannot forge either certificate, packet proof or B signature. Its invented
hashes cannot pass B's immutable exact anchor, invented losses cannot override
a commit, and its lies cannot make honest C sign over known loser/commit state.
Suppression, reordering and invalid-signature replacement can delay or deny
availability, never authorize a wrong terminal. A third code holder can create
its own admitted packet within existing limits, but cannot withdraw someone
else's packet or replace the selected author. Admission order remains the
existing fairness limit; denial of service is not a membership right.

All replay scopes include ticket commitment and exact request header/hash.
Transactions save terminal bytes and erasure intent before release; restarts
reuse public cert/results and withdrawn tombstones. Delayed positive work
rechecks terminal/withdrawn state. B signs once before erasure, preserves only
that exact negative packet and public anchor, and never resumes positive work.
The old public notice is unchanged. A packet proof reveals group/ticket scope,
window, exact packet hash/header, group-scoped delegate key and cancelled/expired state,
but no code, device identity, decrypted request, winner/loser identity or member
content. Public metadata is accessible only via the existing exact-packet
association. Liveness still requires honest reachable C/R and available budgets
within grace; timeouts remain unknown. Hosted R08/R09 target <=5s (limit 60s).

#### Round-11 qualification and closed inventory additions

After TerminalReady, C MUST correlate a separate <=128-byte
`{type:"add_auto_packet_probe",revision:7}` RPC with
`{type:"add_auto_packet_ready",revision:7}` on the same socket, before advertising
or creating round-11 work. An explicit unsupported/unknown/not_found/invalid_shape refusal means recovery
only; a timeout, malformed or mismatched ACK retires the socket. Repeat at reconnect.
This read-only probe allocates no group or quota row and works with flags off.
It does not change the round-10 probe or any frozen readiness object. Old saved
work lacking PacketAuthority cannot be upgraded after skG erasure. C may still
observe ordinary signed status/results from an older R; it must not send the
new work operations to an R lacking PacketReady.

The §14 inventory gains only these closed variants (all existing rows remain):

| Surface | Name | Authority |
|---|---|---|
| Frame | `add_auto_packet_probe` | C current correlated RPC, either mode |
| Frame | `add_auto_packet_ready` | R correlated reply only |
| Frame | `add_auto_packet_poll` | C current correlated RPC, saved group through grace |
| Frame | `add_auto_packet_jobs` | R correlated reply, <=8 jobs, <=90000 bytes |
| Frame | `add_auto_packet_terminal_store` | C current correlated RPC, saved exact proof |
| Frame | `add_auto_packet_terminal_stored` | R correlated reply only, <=512 bytes |
| Frame | `add_auto_packet_withdraw` | B public read WSS, exact negative intent |
| Frame | `add_auto_packet_terminal` | R public read reply, independently verified by B |

Packet polling uses the existing member/poll budgets; public withdrawal of an
already admitted packet shares the existing status budget. Store outer size is
<=4608 bytes (its result remains <=4096); poll <=512. Every page is contiguous
in the retained lifetime admission journal, includes both revisions and echoes
the exact requested cursor. Prefix completeness includes ciphertext/validation
availability, not only contiguous metadata ordinals. Incomplete prefixes cannot
select a withdrawal candidate; `packet:null` entries MUST NOT be filtered out. A withdrawn nonselected packet is excluded from validation/reservation
and from loser-seal issuance; its own removal is not a group terminal. Its
public terminal read remains pending unless a later eligible group terminal is
verified. No positive admission is refunded. Delayed positive polling and cursor
advance must skip withdrawn hashes without starving other candidates.
