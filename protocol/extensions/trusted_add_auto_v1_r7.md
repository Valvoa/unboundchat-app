# Trusted automatic add v1, revision 7

## 1. Status and authority

Capability: `trusted_add_auto_v1_r7`. Authenticated extension identifier:
`trusted_add_auto_v1`; bootstrap revision: `7`; confirmation: `bearer_v1`.
Review draft implementing the owner's decision of 4. 11. 2026.; independent
security review and cross-stack qualification are still required. This document
defines r7, separately from [r6](trusted_add_code_v1.md). It does not amend any
r6 exact-key schema, confirmation rule or frozen revision-2 wire construction.

A is a current workflow-admin device with the pinned owner signer; B is a new
`admin:false` endpoint; C is the connector; R is the ciphertext relay. R7 permits
only an existing-owner-requested add. Genesis, console pairing, recovery,
revocation and ungrouped legacy offers keep their existing rules. Cloud login,
entitlements, a connector signature or possession of the code alone cannot sign
a genuine successor list. C never receives the owner's signing secret.

Scanning the QR or submitting the typed code is B's enrollment intent. There is
no safety-code comparison in r7. A's Add action preauthorizes exactly one fresh
endpoint under a bounded local creation intent; after verifying the exact
proofs, A automatically signs acceptance-specific approval and the exact
successor. Neither endpoint may synthesize an r6 comparison or a legacy
human-confirmed flag. Proofs alone do not mean membership committed.

## 2. Encoding and domains

UCJ-1 `C`, `Device`, `Transcript`, `SignedList`, `gateway`, `hexN`, strict
canonical lowercase hex and safe nonnegative integer rules come from
[spec.md](../spec.md). `positive` means at least one. Intersections below are
flat exact-key objects; unknown/missing keys, unsupported mode/revision,
noncanonical bytes and invalid crypto inputs fail closed. MAC checks MUST use
constant-time comparison. Ed25519 is over bytes directly, not Ed25519ph.

```text
A7(label) = UTF8("UnboundChat/trusted_add_auto_v1/r7/" + label + U+0000)
H(object) = SHA256(C(object))                  // hex32 when serialized
Signed<T> = {body:T, signature:hex64}
signature(kind,body) = Ed25519(A7(kind) || C(body))
```

The final NUL is one byte. Hashes/MACs use SHA-256, records use AES-256-GCM,
and HPKE uses the frozen suite with fresh ephemeral keys and sequence zero.
R7 uses A7 for every new signature, commitment, KDF, role proof and HPKE context.
Embedded `TrustedInvitation`, signed lists, survivor proposals and encrypted
envelopes retain their existing signatures/domains; their *use* is bound by the
r7 offer/authorization. No r6 proof, ticket, comparison or approval is r7 evidence.

For schema tables, these exact components are expanded, never nested:

```ts
type P = {extension:"trusted_add_auto_v1",revision:7,
  confirmation:"bearer_v1",capability:"trusted_add_auto_v1_r7",group_id:hex16};
type RB = {origin:string,locator:string,record_id:hex16,record_salt:hex16};
type Window = {issued:uint,expires:uint};
type X = P & {binding:gateway,pair_id:hex16,offer_hash:hex32,
  transcript_hash:hex32,device:Device,predecessor_epoch:positive,
  predecessor_hash:hex32,expires:uint,label_hash:hex32};
type D = P & {binding:gateway,pair_id:hex16,transcript_hash:hex32,device:Device};
```

Every `Device` introduced by r7 is exact frozen Device with `admin:false`.
`origin` is a normalized HTTPS origin, no path, credentials, query or fragment,
at most 2048 characters. `locator` is two characters from
`ABCDEFGHJKLMNPQRSTUVWXYZ23456789`. IDs, salts and action IDs are independent
CSPRNG `hex16`, except newly issued adapter-qualified r7 ticket IDs use the
terminal-key commitment specified in [adapter §5.2](trusted_add_auto_v1_r7_adapter.md#52-authenticated-group-terminal-observation);
keys/secrets/nonces are independent random 32 bytes unless a
public key or deterministic hash. Original `issued` and `expires` are immutable:
`0 < expires-issued <= 120000`. C/A check their own issued times strictly;
peer-issued times tolerate at most 60000 ms future issuance. Always require
`now < expires` for live mutation, with no expiry grace. Use monotonic elapsed
time alongside persisted trusted deadlines across suspend/restart; rollback
cannot renew an offer. Preserve the actual issuance, never `expires-600000`.

## 3. Negotiation, siblings and downgrade boundaries

A and all current survivors explicitly accept `trusted_add_auto_v1_r7` in
authenticated encrypted `protocol.accept`; B explicitly accepts it in its signed
r7 ticket request, without ordinary member admission. C records acceptance
against the exact authenticated endpoint
signing identity and current predecessor list. C advertises it in encrypted
`protocol_result.capabilities` only with a complete r7 adapter and authenticated
R negotiation, and while **every current surviving endpoint, including C**, has
explicitly negotiated r7. Offline endpoints with no valid saved negotiation,
old peers, missing acknowledgements or changed signing identities disable new
r7 creation. Recheck this set at approval, preparation and commit; loss of
eligibility terminates the group rather than converting its selected mode.

R negotiation occurs on C's ordinarily authenticated connector socket. Its exact
request and acknowledgement are:

```ts
{type:"add_auto_subscribe",revision:7,confirmation:"bearer_v1",
 capability:"trusted_add_auto_v1_r7"}
{type:"add_auto_ready",revision:7,confirmation:"bearer_v1",
 capability:"trusted_add_auto_v1_r7",
 channels:["ticket","status","survivor_evidence"],grouped:true}
```

Only the authenticated C socket can subscribe. Accept only the exact reply,
including channel order and grouped support; repeats are idempotent. It is bound
to this TLS-authenticated relay origin/socket and C's admitted signing identity,
never accepted as an unsigned discovery flag. Reconnect renegotiates before new
group mutations. Wrong revision, malformed/mismatched reply, timeout or missing
support cannot enable r7. An older R's not_found/unknown_operation/
unsupported_operation means unavailable before selection, not fallback permission
for an already selected group. A connector cannot
advertise r7 merely because an HTTP route exists. Version comparisons and
unsigned flags MUST NOT enable r7. A feature flag can disable creation, never
grant authority. The owner-approved bearer mode is recorded in A's local intent
at Add; no additional comparison is required.

An eligible creation issues **two independent offers** under one `group_id` and
one typed code: an exact r6 offer on `/e2e/v6/add-code/*`, and an r7 offer on
`/e2e/v7/add-auto/*`. Both have the same original Window, at most 120 s. The r6
offer/request/invitation/record keeps every existing key and r6 byte rule; group
association is saved out of band by C from the owner-signed r7 request, never
inserted in an r6 object. Each sibling has independent pair ID, ticket ID/key,
salt, record ID, inner pairing secret, bootstrap key and connector nonce. R6
SAS and both human comparisons still apply when r6 wins reservation.

The shared code is exactly r6's 2-public/13-secret/1-checksum format,
normalization, checksum domain and `ubc-add:1:` QR payload. It contains **65
secret bits**, not a separate 256-bit QR secret. R7 deliberately reuses that
checksum so old B can read the same code; r7's record KDF is different (§5).
Never fuzzy-correct a mistype or disclose the checksum separately from the code.

R7-aware B tries v7 discovery first. An absent/unsupported v7 discovery or an
empty v7 locator bucket (`unavailable`) observed *before accepting an r7 context*
has the same fallback meaning: B MAY run r6 discovery. A prior successful v7
availability hint does not prohibit this fallback. R6 still requires the full
SAS procedure, including both human SAS comparisons; no comparison or approval
is synthesized. In particular, an old r6-only owner publishes no v7 record:
v7 availability may succeed, its locator bucket is empty, and B can discover
the owner's r6 offer and complete the ordinary r6 SAS path.

Non-empty buckets with only invalid, unauthenticatable or expired entries are
NOT empty: zero usable entries after local validation grants no fallback.
Malformed responses (including a successful `records:[]`), unexpected HTTP
status/body pairs and transport failures/timeouts are also NOT empty or evidence
of absent/unsupported discovery. B may retry v7 with bounded backoff within the
original code lifetime, or fail the attempt; at the deadline it fails discovery.
No such outcome authorizes silent r7 completion, renews the lifetime or proves
noncommit. The exact discovery response distinctions and retry/fail table are
[adapter §2.2](trusted_add_auto_v1_r7_adapter.md#22-joiner-discovery-and-fallback).

B accepts/selects an r7 context when it saves a structurally valid, successfully
decrypted r7 ticket and queues its first ticket request; it persists this mode
selection before network submission. Once accepted, no r6 fallback for that code
is permitted, including after restart, expiry, an empty/unsupported response or
authentication, shape, chain or proof failure. Authentication failures are not
evidence that v7 is unsupported. A selected r6 session **never becomes r7**; a
different mode requires a new owner action, group and code. Relay suppression
can cause SAS or denial before selection, never silent automatic completion of
an r6 session.

Old A/C/R or any old survivor creates only ungrouped r6 using its existing
lifetime. Old B with new A uses the r6 sibling. Capability-off rollback stops
new r7 creation while retaining pending-mode interpretation and receipt access.

## 4. Owner intent, publication and atomic reservation

Exact new signed objects (kind is also the A7 signature label):

| Kind | Exact body | Signer |
| --- | --- | --- |
| `offer-request` | `P & RB & Window & {binding:gateway,requester:hex16,action_id:hex16,predecessor_epoch:positive,predecessor_hash:hex32,owner_key:hex32,admin:false,r6_record:RB,r6_action_id:hex16}` | pinned owner |
| `offer` | `P & RB & Window & {requester:hex16,offer_action_id:hex16,request_hash:hex32,ticket_hash:hex32,invitation:TrustedInvitation,commitment:hex32}` | pinned C |
| `group-ready` | `P & Window & {binding:gateway,request_hash:hex32,r6_offer_hash:hex32,r7_offer_hash:hex32,published:true}` | pinned C |

The encrypted member App operation `trusted_add_auto_offer` has exact body
`P & {request:Signed<offer-request>,r6_request:Signed<R6OfferRequest>}`
(reference schema `group-create`). A submits these **together**, never first
sending the r6 request to the legacy creation operation. C validates and saves
both requests and group association in one creation transaction before issuing
either sibling. This prevents an ungrouped r6 offer from racing group creation.
The nested r6 OfferRequest is **unchanged** and separately owner-signed.
Requester must equal the authenticated current admin; both owner keys and
predecessor head match pins.
`r6_record` and `r6_action_id` select the exact legacy request. Origins/locators
match the r7 RB, while record IDs/salts/action IDs differ. C durably correlates
both requests before issuing either grouped offer, overrides no signed field,
and uses the owner-bound original Window in both invitations. The legacy
request's missing Window is not license to issue it with a longer deadline.

R7 `request_hash=H(Signed<offer-request>)`, `ticket_hash=H(Ticket)`, and
`offer_action_id=action_id`. The embedded frozen `TrustedInvitation` is
C-signed, `admin:false`, and exactly matches the pinned root/connector/binding,
predecessor epoch/hash and Window. C fixes its random connector nonce before B's
hello. With `OfferBase` the offer body **without** `commitment`:

```text
commitment = SHA256(A7("commitment") ||
                   C({offer:OfferBase,connector_nonce:hex32}))
offer_hash = H(Signed<offer>)
```

Capacity is reserved for both records/routes and durable group receipts before
admission. Both records consume today's two live binding slots; there is no
quota exemption. Public locator collisions remain bounded by four records.
One live creation group at most is exposed per A operation. C emits group-ready
only after both exact record hashes and both route/group associations have
durable, correlated R publication ACKs. A independently checks its hashes,
request and Window before displaying the code. A lost ACK is **unknown**:
recover exact bytes/associations or cancel the group, never generate another
secret/deadline under the same action. Publication deletion alone is not cancel.

C's atomic reservation transaction authenticates the ticket MAC, B signature,
Device, ticket scope and live original deadline **before** selecting a winner.
The first valid request stores `(group,selected_revision,Device,exact request
packet bytes/hash)`, fences both siblings and caches exactly one sealed result.
While live, an exact saved-packet retry returns that result; after termination
only historical evidence is available. Another endpoint, new packet,
revision or nonce fails `pair_used`. A hello fixes Device+device nonce once.
Invalid unauthenticated traffic cannot reserve, cancel, burn or terminalize a
group. An invalid proof from the already authenticated reserved endpoint burns
the group. Reservation, proof failure, cancel, expiry and commit fence **both**
siblings durably across restart, including r6 code paths. Two distinct successful
commits from one group are forbidden. Group reservation does not trust R's
one-use claims. R may also fence its routes, but C is authoritative.

## 5. Records and ticket retrieval

| Object | Exact shape |
| --- | --- |
| `RecordHeader` | `P & RB & Window` |
| `Ticket` | `RecordHeader & {ticket_id:hex16,ticket_key:hex32,bootstrap_enc:hex32}` |
| `Record` | `{header:RecordHeader,nonce:hex12,ciphertext:hex16400}` |
| `KdfContext` | `P & {origin:string,locator:string,record_salt:hex16}` |
| `HpkeHeader` | `P & {origin:string,ticket_id:hex16,request_id:hex16}` |
| `TicketPacket` | `{header:HpkeHeader,enc:hex32,ciphertext:string}` |
| `ticket-request` body | `P & Window & {origin:string,ticket_id:hex16,ticket_hash:hex32,request_id:hex16,device:Device}` |
| `ticket-result` body | `P & {request_id:hex16,ticket_hash:hex32,device:Device,offer:Signed<offer>,offer_request:Signed<offer-request>}` |

`TicketPacket.ciphertext` is canonical hex: 4112 bytes for a request, 32784 for
a result. All P/IDs, origin, ticket hash, Device and Window correlate exactly
between saved ticket, header, request, result and offer. Result MAC authenticates
both the returned offer and the complete owner-signed `offer_request` before
trusting the offer's connector key. C returns the exact saved signed request;
B needs no separate owner-request fetch. Before constructing/sending hello or
otherwise exposing its nonce, B MUST verify the result MAC, require
`offer.body.request_hash=H(result.body.offer_request)`, and verify the invitation
signature, complete genesis-to-head owner chain, exact head, admin role of A,
connector identity and r7 request/offer signatures. Verify all §4 request/offer
correlations against this delivered request and the saved ticket, including
group, RB, Window, action ID, owner key and predecessor. A missing, substituted
or invalid request fails closed before hello, even with a valid result MAC.
Pre-hello retrieval uses the closed reserved-Pair chain_request/chain_result
mapping in [adapter §8.2](trusted_add_auto_v1_r7_adapter.md#82-reserved-joiner-chain-transport-before-hello),
with no ordinary member admission. The code cannot authenticate a genuine owner
after disclosure (§11).

```text
salt = SHA256(A7("code-salt") || C(KdfContext))
key = HKDF-Expand(HKDF-Extract(salt, UTF8(13 canonical secret symbols)),
                  A7("code-key"), 32)
Record.ciphertext = AES-256-GCM(key,nonce,C(RecordHeader),pad(Ticket,16384))

ticket_proof = HMAC-SHA256(ticket_key,A7("ticket-redeem") || C(request body))
request signature input = A7("ticket-request") || C(request body) || raw(ticket_proof)
request plaintext = {body:request body,signature:hex64,proof:hex32}
result_mac = HMAC-SHA256(ticket_key,A7("ticket-result-mac") || C(result body))
result plaintext = {body:result body,mac:hex32}

request HPKE info = A7("ticket-request") || raw(H(Ticket))
result HPKE info  = A7("ticket-result")  || raw(H(Ticket))
both HPKE AAD = C(HpkeHeader)
```

Request seals `pad(plaintext,4096)` to saved ticket `bootstrap_enc`; result seals
`pad(plaintext,32768)` to exactly reserved B.enc_key. Record AAD is the exact
header, not a reconstructed subset. Ticket retrieval consumes no App authority.
R7 uses separate v7 routes; it cannot feed a v7 ticket into a v6 decoder.

## 6. Transcript, role proofs and automatic authorization

The exact r7 transcript is the flat frozen `Transcript` plus **only**:

```ts
{revision:7,confirmation:"bearer_v1",capability:"trusted_add_auto_v1_r7",
 group_id:hex16,offer_hash:hex32}
```

Thus it retains `v:1`, `mode:"e2e_v1"` and has no `extension` or secret field.
It copies every QR field except secret, exact pinned owner key, reserved Device,
B's saved fresh 256-bit nonce and C's precommitted nonce. Verify commitment
against the saved genuine offer before trusting the reveal. Connector/device
IDs and key IDs differ. No mutable r7 flag can change an accepted transcript.

```text
TH7 = SHA256(C(r7 transcript))
device_proof = HMAC-SHA256(pair_secret,A7("pair-device") || raw(TH7))
connector_proof = HMAC-SHA256(pair_secret,A7("pair-connector") || raw(TH7))
both endpoint signature inputs = A7("pair-transcript") || C(r7 transcript)
```

PairProof retains the exact structural fields `{transcript,device_proof,
connector_proof,device_signature,connector_signature}`, with r7 transcript and
r7 inputs. Challenge is exactly `{transcript,connector_proof,connector_signature}`.
Hello is exactly `P & {pair_id:hex16,offer_hash:hex32,device:Device,
device_nonce:hex32}`. Both travel in authenticated endpoint-encrypted bootstrap
envelopes. C sends its proof/signature first; B verifies it and sends complete
PairProof. C and A independently verify both MACs and both signatures against
the saved offer, exact Device/nonces and full chain. There is no SAS derivation,
display, readiness/displayed marker or comparison message in r7.

| Kind | Exact body | Signer |
| --- | --- | --- |
| `device-label` | `D & {name:string,platform:Platform}` | B |
| `auto-accept` | `X` | B |
| `auto-approve` | `X & {acceptance_hash:hex32}` | pinned owner |

`Platform` is `android|ios|macos|windows|linux`. Sanitize the self-asserted name
before signing: remove C0/C1 controls, trim surrounding whitespace, truncate to
64 Unicode code points, require 1–64. Verifiers reject unsanitized names and
unknown platforms; they never rewrite signed bytes. `label_hash` is
`H(Signed<device-label>)`. X's predecessor comes from the saved invitation;
its expiry is the original expiry, its offer hash/TH7/Device exactly saved.

After verifying C's challenge and chain, B durably saves its local scan/submit
intent, operation generation, immutable transcript, signed label and exact
signed acceptance before submitting proof+acceptance. An incoming object cannot
create or restore this local witness. C verifies the entire PairProof and
acceptance before requesting A authorization. A independently verifies this
evidence against **A's saved genuine offer**, owner request, complete chain,
unexpired local creation intent and unchanged generation, then automatically
owner-signs `auto-approve` with `acceptance_hash=H(Signed<auto-accept>)`.
Cancellation, replacement, lost or invalidated intent blocks **new** approval.
A saved exact approval retry is only usable while that intent remains valid.
C cannot prepare on B's acceptance alone or substitute its own signature.

## 7. Rotation, plan and commit

| Kind | Exact body | Signer |
| --- | --- | --- |
| `plan-start` | `X & {acceptance_hash:hex32,approval_hash:hex32,plan_id:hex16,next_epoch:positive}` | pinned C |
| `plan-binding` | `plan-start body & {plan_start_hash:hex32,list_hash:hex32}` | pinned C |
| `commit-receipt` | `X & {acceptance_hash:hex32,approval_hash:hex32,plan_id:hex16,plan_binding_hash:hex32,epoch:positive,list_hash:hex32,state:"committed"}` | pinned C |

`approval_hash=H(Signed<auto-approve>)`; `next_epoch=epoch=predecessor_epoch+1`;
`plan_start_hash=H(Signed<plan-start>)`;
`plan_binding_hash=H(Signed<plan-binding>)`; `list_hash=H(SignedList successor)`.
The two-phase plan avoids a circular hash: survivors need a fixed plan ID before
proposing fresh keys, while the successor hash exists only after proposals and
the owner's list signature. `plan-start` is immutable staging evidence;
`plan-binding` freezes the final signed successor before atomic commit. At most
one plan per group; exact retries reuse it, terminal plans cannot be replaced.

C MUST put `add_auto_start: Signed<plan-start>` in every r7-produced encrypted
`membership_plan` App body, using the same signed value as the separate
`plan_start` Notice. A verifies the pinned-C signature and exact binding, plan ID,
predecessor/next epoch, added Device and empty removal set, and saves that start
before staging. A present invalid/null member fails closed. The separate Notice
is idempotent before or after the plan. Absence of this member selects ordinary
QR/r6 verification immediately, independently of r7 negotiation; r6 bytes MUST
omit it. See spec §7 for the bounded test-build waiting-journal migration.
The connector envelope signature authenticates the complete encrypted body;
other members and intermediaries cannot change or strip this selection.

Existing ordinary authenticated membership prepare/proposal/commit operations
and predecessor CAS remain mandatory. Before staging, each survivor saves the
ordinary plan, signed plan-start/hash, predecessor identity, its own fresh
private key and signed proposal. Stage proposals from **every survivor including
C**. Offline survivors wait until the original expiry or explicit separate
owner action; never fabricate keys, reuse old keys, drop survivors or stretch
the deadline for a latency target. Owner signs only the exact immediate
successor: no removals, same survivor signing identities/admin roles, fresh
encryption keys/key IDs, exact added B with `admin:false`, same owner/binding.
A verifies every proposal and C verifies the resulting owner signature. Final
plan-binding and receipt must name that exact signed list hash.

Within the commit transaction recheck original deadline, nonterminal group,
reserved revision/Device/packet/TH7, current negotiation/authority, acceptance,
approval, local cancellation fences available to C, all proposals and head CAS.
Atomically install owner-signed successor and connector staged key, activate
proposals, consume **both siblings**, close mutation routes, erase both inner
secrets/ticket keys/code-bearing material, and store authorization, plan-start,
final plan, signed list, receipt, metadata and event/outbox. No plaintext content
is admitted before durability. A general stale-offer sweep first checks whether
this group's own commit won; it must not erase winning installation keys.

B independently verifies full chain, owner list, acceptance/approval and plan/
receipt correlations, exact keys/false role and its saved scan/submit witness.
In one transaction serialized with rejection, check the operation generation
and durable rejection fence, install verified pins/list/paired state, then open
content paths. A similarly verifies before showing `<Device> added` with Remove.
The receipt is historical enrollment evidence, never proof of current
connectivity or of membership surviving a later revoke. Later-revoke precedence
and current epoch/content admission remain mandatory.

## 8. State, cancellation and secret-free evidence

| State | Required transition |
| --- | --- |
| creating | Owner action + live intent → publishing; no exposed code yet |
| publishing | Both durable publications + verified group-ready → offered |
| offered | First authenticated valid ticket → reserved(selected revision) |
| reserved(7) | Complete verified pre-hello chain (§5), then one immutable B hello → challenged |
| challenged | Both role MACs/signatures and exact chain verify → proofs_verified |
| proofs_verified | Verified B auto-accept and local intent witness → auto_accepted |
| auto_accepted | Verified owner auto-approve → authorizing |
| authorizing | Plan-start, all survivor proposals, owner successor signature → committing |
| committing | Final plan-binding + atomic CAS/consume/erase/receipt → paired |
| any precommit | Authorized cancel/proof failure/expiry/head change → terminal noncommit |
| paired | Exact retry → historical saved receipt; never re-enroll |

There is no `comparing` state. Reserved r6 follows its original SAS state machine.
Only the winning C transaction determines whether commit or cancellation won.
State must not regress after verified terminal evidence, including on restart.

| Kind | Exact body | Signer |
| --- | --- | --- |
| `cancel` | `P & {binding:gateway,pair_id:hex16|null,transcript_hash:hex32|null,requester:hex16,request_id:hex16,reason:"user_cancelled"}` | saved A or reserved B endpoint |
| `terminal-receipt` | `P & {binding:gateway,selected_revision:6|7|null,pair_id:hex16|null,offer_hash:hex32|null,transcript_hash:hex32|null,predecessor_epoch:positive,predecessor_hash:hex32,plans:{plan_id:hex16,plan_start_hash:hex32}[],state:"cancelled"|"expired"|"stale"|"failed",reason:"user_cancelled"|"pair_expired"|"stale_epoch"|"invalid_proof"}` | pinned C |
| `evidence-request` | `P & {binding:gateway,pair_id:hex16|null,transcript_hash:hex32|null,device_id:hex16,request_id:hex16,recipient:"reserved"|"predecessor"|"proposal",plan_id:hex16|null,plan_start_hash:hex32|null,predecessor_epoch:positive,predecessor_hash:hex32}` | saved requesting endpoint |
| `evidence-result` | `P & {request:evidence-request body,state:"pending"|"committed"|"noncommitted"|"unavailable",missing_survivors:uint,acceptance:Signed<auto-accept>|null,approval:Signed<auto-approve>|null,start:Signed<plan-start>|null,plan:Signed<plan-binding>|null,list:SignedList|null,receipt:Signed<commit-receipt>|null,terminal:Signed<terminal-receipt>|null,label:Signed<device-label>|null,metadata:Signed<device-metadata>|null,event:Signed<device_added>|null}` | pinned C |

Terminal state/reason pairs match in the order listed above. `plans` has at most
one entry and names the saved plan-start; empty before staging. Selected pair/
offer are null only before reservation; TH7 is null only before saved proof.
For an r6-selected group, the group-level terminal can be r7 evidence for A,
while old B/survivors still receive **exact r6** receipts through r6 channels.
An r6-selected group terminal has an empty plans array; the r6 receipt names
its legacy plan. An unselected group has null pair/offer/TH and no plans; any
plan-start association requires selected revision 7 and a nonnull TH7.
Never interpret an r7 group receipt as satisfying r6 comparison/installation.

Local Back/Cancel first durably invalidates operation generation and journals
permanent rejection, erases local bearer material, then permits navigation.
Remote group cancellation/reconciliation continues independently, coalesced and
idempotent. A may cancel its whole group before reservation; reserved B may
cancel only its saved group/context. Verify the saved signing key, not an
in-message supplied key. Junk cannot burn either sibling. Secure-store failures
remain visible and diagnosed; navigation must not silently bypass persistence.

### Authoritative terminal transaction

Expiry, authenticated cancellation, stale head and authenticated terminal proof
failure invoke one authoritative terminal-transition transaction, carrying
forward [r6 §15](trusted_add_code_v1.md#15-cancellation-authoritative-termination-and-survivor-reconciliation):

1. Check the durable commit winner first. If committed, preserve active and
   installation keys and return the committed receipt; do not terminalize it.
2. Otherwise record the terminal state/reason and durably fence both siblings.
3. Retire every linked still-staging membership plan, including a selected r6
   sibling's plan under its unchanged r6 rules.
4. Release its predecessor lock only if still owned by that plan.
5. Erase connector private keys staged exclusively for that plan; never erase
   active keys or keys required by an installed committed successor.
6. Invalidate further prepare, proposal, acceptance, approval and commit on
   either sibling, including legacy comparison mutations.
7. Erase both siblings' ticket keys, inner pairing secrets, code-bearing
   material and plaintext invitation/result copies.
8. Persist the terminal receipt, saved signed plan-start/hash, any final
   plan-binding and evidence authorization records. Preserve the exact r6
   receipt/plan evidence when r6 was selected.
9. Stage durable survivor cleanup and result notifications for retry/reconcile.

Group termination, sibling fencing and linked-plan retirement MUST NOT commit
separately. Serialize prepare, lock acquisition, proposal staging and commit
against this transaction and recheck live, nonterminal authorization within
each mutation transaction. Retries, startup and cleanup replay check the durable
winner before deletion and preserve winning activation/installation keys. If
physical erasure requires a separate keystore operation, first persist an
idempotent deletion journal; do not reuse the stage while deletion is incomplete.
Unassociated invalid packets cannot invoke this transaction.

### Survivor cleanup and reconciliation

A survivor may clean up only after a verified notification or independently
retrieved §8 evidence carries the authoritative noncommit receipt. Verify the
pinned C signature and, for a fetched result, its signature and complete saved
request correlation. Before deleting staged material, additionally verify:

- Exact r7 mode/group, binding, selected revision 7, pair, offer hash and saved
  transcript hash; exact predecessor epoch/hash.
- Exact plan ID and plan_start_hash in the terminal receipt.
- Saved plan-start signature and H(Signed<plan-start>) against that hash, with
  all saved context matching. A final plan-binding is not required for cleanup
  before the successor exists; when present, verify its signature and binding
  to that same saved start.
- Its local proposal binding, plan ID, predecessor hash and next epoch against
  the saved ordinary plan and plan-start.
- The key is still staged exclusively for that operation/generation, not
  active or required by an installed committed successor.

Deletion is an atomic local compare-and-set transaction:

1. Recheck the exact staged-key association and generation.
2. Persist verified evidence or its durable validated reference.
3. Mark that staging generation terminal.
4. Remove only its unactivated staged private key and obsolete staging metadata.
5. Preserve active keys, other plans, pins and stream state.

A crash before this transaction leaves staging intact; after it, durable
terminal evidence prevents stage reuse. If physical erasure is separate,
persist a deletion journal first and replay it idempotently; the stage remains
unusable until deletion completes. Only then may a fresh otherwise authorized
plan stage new keys. Unknown plans, mismatched start hashes, pending/unavailable
results, local expiry, missing responses and relay assertions grant no cleanup
authority. R6-selected survivors use exact r6 §15 evidence and cleanup rules.

For committed evidence, verify acceptance/approval, plan-start, final
plan-binding, receipt and owner-signed immediate successor against the saved
predecessor and proposal. Preserve the required staged key until crash-safe
activation completes. Local expiry cannot erase it. If later verified
membership superseded the key, reconcile through that chain; historical evidence
must not roll back pins, reinstall authority or bypass stream recovery.

Local rejection still blocks content
when commit won. Resolve using the verified committed membership and existing
owner Remove/revoke with all-survivor rotation; a profile/UI deletion is not
revocation. Timeout, 404, transport ACK, advertised-record deletion and relay
closure are **unknown**, never proof of noncommit. Unknown does not discard
unresolved survivor staging or clear rejection.

Receipts are indexed by `(binding,group_id,selected pair_id,TH7)` plus the
saved plan association, **without the erased secret**. C retains group outcome,
accepted request hash, endpoint public identities, acceptance/approval, signed
plans, list and receipts for the binding lifetime. Rejection fences survive
restart/navigation; they cannot be reconstructed from network consent. No
receipt storage eviction to admit another group. Admission fails on capacity.

Evidence requests authenticate against the saved reserved B signing key or
saved predecessor survivor key; proposal recipients must additionally match
that plan's accepted proposal. Group-level A reads may use null pair/TH before
reservation; nonnull fields must match saved context. Null never weakens success
verification. Plan ID/start hash are both null or both exact. Historical reads
do not require current mutation-capability negotiation and cannot mutate,
reserve, confirm, prepare, commit or dispatch actions. Use saved predecessor or
accepted proposal encryption keys to return independent survivor evidence.

```text
evidence HPKE info = A7("evidence-response") || raw(H(Signed<evidence-request>))
evidence HPKE AAD  = C(evidence-request body)
evidence plaintext = pad(Signed<evidence-result>, next fitting frozen bucket)
```

Select the smallest power-of-two bucket from 1024 through 131072 bytes that
fits `4 + len(C(Signed<evidence-result>))`, including the four-byte length prefix.
For example, 11797 required bytes select 16384, never 32768. Zero padding and
the 16-byte HPKE tag follow the frozen rules; ciphertext length is bucket+16.

Results are correlated to the complete saved request and pinned C signature.
`committed` requires every success object including start/plan/list/label/metadata/event
nonnull, terminal null and missing_survivors zero. `noncommitted` requires the
terminal, optional saved start/final plan, all other evidence null and zero
missing. `pending`/`unavailable` have **all** evidence null; pending may report
0–33 missing survivors, unavailable reports zero. Cap result body at 65536 bytes
and padded encrypted results at 131072; no unbounded chain in a result. Other
crypto/state bodies cap at 32768 (the separate adapter chain_result page body
has a 49152-byte limit within the unchanged 65536 bootstrap bucket), invitations
at 12288, QR at 8192; r6 public packet,
verification and retained-evidence quotas remain independent and non-loosening.

R7 status access has the same `expires+600000` bootstrap read grace, never an
enrollment extension. Binding-lifetime independent survivor authorization and
ordinary current-member evidence retrieval remain after grace; bootstrap B
removed later has no promise of perpetual admission. After grace, stop expired
bootstrap polling, retain permanent unknown/rejection evidence and reconcile
on relevant wakes/backoff. The frozen recovery exchange stays add-free.

## 9. Encrypted metadata and all-device event

| Kind | Exact body | Signer |
| --- | --- | --- |
| `device-metadata` | `D & {name:string,platform:Platform,added_by:hex16,added_at:uint,label_hash:hex32,epoch:positive,list_hash:hex32}` | pinned C |
| `device_added` | `D & {epoch:positive,list_hash:hex32,added_at:uint,receipt_hash:hex32,metadata_hash:hex32}` | pinned C |

B signs the display label (§6); C's enrollment metadata copies that exact
name/platform and binds `label_hash`. `added_by` is saved authenticated A's
endpoint ID, **not** a B-asserted owner identity; `added_at` is C's actual durable
commit time, `issued <= added_at < expires`. Epoch/list hash match the receipt.
The two signed objects avoid claiming B can know the future commit time.
`receipt_hash=H(Signed<commit-receipt>)` and
`metadata_hash=H(Signed<device-metadata>)`. Every field, label and signature is
verified before naming a device; encrypted event delivery includes the label,
metadata and receipt, or their authenticated evidence-retrieval association.
Metadata never grants membership authority.

Commit saves exactly one logical event keyed by `(binding,group_id,epoch)` and
one metadata record and the original signed label in the same transaction.
The exact ordinary App operation, closed body, negotiation gate, deduplication
and offline delivery are [adapter §8.1](trusted_add_auto_v1_r7_adapter.md#81-ordinary-encrypted-device-added-delivery).
Durable encrypted outbox fanout
targets **every member of the committed successor**, with deduplication by that
key and offline catch-up. Later sends use current epoch authorization and only
still-authorized recipients; never encrypt new content under retired keys to
reach an offline/revoked endpoint. Persist delivery/catch-up state until each
eligible device has received the event; revocation removes that recipient.
C is the durable event origin; it also retains the logical event locally.

Names/platform/added_by/added_at, event and label are sent only inside endpoint
encryption and protected local state, never R plaintext, Supabase, logs,
Sentry or clear push payloads. Push uses only existing opaque wake hints; a
generic localized notification is permissible. A shows `<Device> added` and
Remove only after verified commit; Remove invokes genuine owner revoke and
rotation. Neither an event nor Remove can recall previously disclosed content.

## 10. Transport, latency and diagnostics invariants

This amendment fixes crypto/state objects and the exact relay negotiation.
The relay queue/control-frame adapter is specified in the separate
[r7 adapter contract](trusted_add_auto_v1_r7_adapter.md).
Creation-flag rollback and reconnect use its closed
[recovery-only readiness](trusted_add_auto_v1_r7_adapter.md#21-recovery-only-readiness)
and exhaustive recovery operation table (§6.1); this adds no keys to the
negotiation objects in §3 and never permits new enrollment authority.
V7 discovery/ticket/status/evidence paths and queues MUST remain separate from
v6. Existing frozen Pair/Envelope and App admission provide encryption; r7
bodies above use distinct negotiated operations. Hello/challenge/proof carry
only their exact schemas; signed bodies carry `Signed<T>`. The reference
implements byte constructions, not sockets, storage or full adapter routing.
No implementation may advertise support until that adapter contract's grouped
registration/publication, pre-hello complete-chain retrieval, result push/catch-up
and historical authorization, including its [authenticated admitted-loser
refusal](trusted_add_auto_v1_r7_adapter.md#51-authenticated-loser-refusal) and
[pre-admission group-terminal observation](trusted_add_auto_v1_r7_adapter.md#52-authenticated-group-terminal-observation), are
qualified end to end. The adapter refusal is distinct from the frozen successful
ticket-result body and group terminal receipt; it grants no second reservation.
The one-result rule in §4 counts successful invitations. The adapter bounds and
pre-seals refusal delivery for every admitted valid losing r7 request before
reservation, preserving immediate secret erasure; terminal loser seals alone
may survive connector closure until original expiry, never as an invitation.
The unchanged relay negotiation is augmented by the adapter's correlated
TerminalProbe/TerminalReady after WorkReady, mandatory before new advertisement
or grouped creation; no keys are added to §3's frozen ACK. Old R refusal disables
new r7 and preserves saved-mode recovery; recovery support never enables creation.
The adapter additionally requires a fresh terminal-only Ed25519 key committed
by newly issued r7 ticket IDs. C's winner-first cancelled/expired transaction
may prepare one signed no_admissions candidate/outbox only from its untouched,
irreversibly fenced no-packet-outcomes branch and immediately erases that key
with the original bootstrap/ticket/pair secrets. No byte/schema change or
backfill of frozen/previously issued tickets is implied. B saves an immutable
public recovery anchor before submission and may observe that notice through
original expires+600000 even if its packet was never admitted and no Context
exists, or after local rejection erased its bearer material. Release requires
the adapter's correlated empty lifetime TerminalFence/Fenced ACK across both
siblings; no keys are retained while awaiting it. The mandatory signed
no_admissions disposition and C's irreversible branch exclude every existing
or future packet outcome. Any admission/reservation/Context/result makes the
group ineligible, including a loser whose result R withholds until cancel or
expiry; its own result/status path remains authoritative. Broad Round-9 notices
are rejected. A verified eligible notice projects terminal cancelled/expired,
never unknown/pair_used or a fabricated winner/loser. It grants no membership
or survivor cleanup authority. With saved
Context, bounded signed terminal reads must precede chain/proof replay after
positive-work refusal/unknown; no positive work resumes after rejection/expiry.
This is an explicit independent-review boundary; reference
frame/vector conformance alone does not qualify an adapter implementation.

Preserve Pair route limits of 16 stored packets/1 MiB; separate ticket/status/
survivor queues, admission and cleanup budgets. Preserve 6 ticket attempts/min,
30/lifetime, 30 public fetches/IP/min and shared 64 status reads/pair/10 min.
Both sibling routes charge capacity, with group-wide attempt/read accounting
so v6+v7 cannot double the same creation's allowance. Retain independent cleanup
and recovery capacity. No elevated quota or hot polling to meet latency.

For a warm reachable binding, qualification targets are ≤1 s open→visible,
≤5 s accepted scan/submit→both verified added, and ≤0.5 s local cancel→exit
after durable local fence. Phase targets: retrieval/keys/full chain ≤1.5 s;
proof/approval/all-survivor rotation ≤2.5 s; commit/verified installation ≤1 s.
These are targets, not measured guarantees. Arbitrary typing/permissions,
offline survivors, withheld traffic, large chains and 2-s-per-request faults
must surface pending/unknown rather than bypass a security prerequisite.

Warm/precreate only bounded **unexposed** material; Add activates the owner's
creation intent. No enrollment before Add, stale-head reuse, long-lived offer
pool or reset expiry. Parallelize independent key/chain preparation and survivor
proposals; never reveal B nonce before authenticated committed offer. Use one
socket reader, correlated bounded queues, event-driven ticket/evidence delivery,
coalesced wakes, one active read per operation and reconnect replay. Timeout
fences a response consumer against late/mismatched ACKs. Durable commit result
delivery and verified added do not wait for general runtime/conversation warm-up.
Old rejected-history recovery cannot block a new foreground join.

Owning adapter boundaries emit structured codes/counts/durations for start,
mode selection, phase progress and terminal/unknown outcomes. Every new failure
has stable error code and diagnostic assertion. Never log code/checksum, hashes,
packets, names, keys, URLs or content. Reference failures propagate to that
boundary; there is no telemetry or I/O in pure cryptographic verification.

## 11. Threat model

| Property | R7 guarantee or limitation | Mitigation/boundary |
| --- | --- | --- |
| Unleaked code | Transcript-bound role MACs, endpoint signatures, chain/root checks and owner-only exact successor prevent substitution without bearer knowledge | Independent randomness, A verifies genuine saved offer; signatures alone are insufficient |
| Genuine enrollment | One reserved endpoint, exact immutable transcript, all-survivor rotation, owner approval/list signature and CAS | C-enforced atomic group fence, 120-s original Window, permanent receipts/rejection |
| Leaked live code | **Gives up SAS protection:** thief may win reservation and auto-join genuine binding | Single use, 120 s, encrypted all-device event and Remove detect/contain; cannot recall read plaintext |
| Counterfeit intended agent/root | Code holder, including malicious R learning it, can forge a fresh ticket/offer/root and claimed deadline for B | Code alone authenticates neither genuine root nor genuine deadline; genuine devices cannot notify about a counterfeit binding; expiry is not a cure |
| Offline guessing | Captured AES-GCM record/tag is an indefinite offline oracle; HKDF is fast; 13 secret symbols = 65 bits, average 2^64 guesses | Independent 128-bit salts block cross-offer precomputation, not per-target search; expiry stops genuine C admission only; checksum disclosure with locator reduces search to about 60 bits |
| Online guesses | Ideal q independent code guesses succeed with probability at most q/2^65 | Rate limits are abuse bounds; malicious R can bypass its own limits; C enforces deadlines/proofs/reservation |
| Mode stripping | Suppression may force SAS or denial before selection | No in-place r6→r7 upgrade, no fallback on r7 validation failure, mode-bound objects/domains |
| Mistype | Checksum rejects most errors; a valid attacker code can pair to attacker | No fuzzy correction; no intended-peer claim without SAS |
| Notifications/revocation | Verified event and genuine owner Remove help detect/limit future exposure | Encrypted durable delivery may be delayed; revocation is rotation, never retroactive secrecy |
| Availability/compromise | R can withhold; compromised endpoint/owner/C retains existing trust limits | No liveness guarantee, no claim this extension repairs stolen endpoint/owner keys |

Adopting this bearer threat model is intentional. A reviewed PAKE or more OOB
entropy is separate work if stronger guessing resistance is required. A true
256-bit OOB QR would strengthen guessing only; it would not protect a copied
secret. This extension changes neither code entropy nor the QR format.

## 12. Conformance and independent review

[TypeScript reference](../reference/ts/trusted-add-auto.ts) and
[public exact-byte vectors](../vectors/trusted-add-auto-v1-r7.json) cover the
new schemas, domains, record KDF/AEAD, commitment, transcript, role MACs,
signature inputs, ticket/evidence HPKE contexts, label, metadata, event and
secret-free receipt correlations. Fixed seeds are public test material only.
Existing r6/rev-2 vectors and implementations remain byte-for-byte unchanged.

Required adapter qualification, beyond this pure reference:

- Old/new A/B/C/R and every survivor combination; both sibling selection races;
  r6 SAS cannot auto-complete; no legacy-confirmation synthesis.
- Empty v7 bucket after a positive availability hint permits pre-context r6
  discovery, including old r6-only owner → full dual-comparison SAS. Non-empty
  invalid/expired buckets, malformed responses and transport errors never grant
  fallback; bounded retry/fail at original expiry. Persisted r7 selection blocks
  fallback for that code across restart and every later discovery outcome.
- Wrong revision/mode/group/Device/role/root/nonce/predecessor/acceptance/plan/
  list/event replay; invalid traffic cannot consume a group; exact packet retries
  survive restart; a different endpoint/packet/hello fails `pair_used`.
- Crash/power loss at publication, reservation, proof, local intent/rejection,
  approval, every proposal, CAS, consume/erase/receipt/metadata/event boundary;
  never two commits, no content before local gate, late receipt cannot clear reject.
- Expiry at 120000 ms, peer ±60000 ms, clock rollback/suspend, stale head,
  all-survivor rotation, quota exhaustion, disk-full and cleanup after commit-won.
- Cancel-vs-commit, unknown ACK/404/timeout, historical receipts without secret,
  rejected-history isolation, post-grace reads, later revoke and event catch-up.
- Timing cohorts: warm/cold, fresh/re-add, one/four rendezvous records, two/several
  survivors, 0/300-ms/1-s queue offsets, missed push/socket cut and prior rejects.
  Measure actual monotonic/frame boundaries; 2-s-per-request faults require safe
  unknown/recovery, not impossible five-second completion.
- Every failure diagnostic is asserted content-free; metadata/code sentinels
  never appear in R plaintext, logs, Sentry, Supabase or clear push.

Review must assess the complete bearer/counterfeit-root claim, the two-stage
plan, grouped legacy path atomicity and the transport adapter contract. TS byte
tests do not qualify native persistence, cross-language Dart, runtime transport,
deployed support or physical-device timing. Keep capability off until those
checks and independent security review pass.
