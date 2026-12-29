# Trusted add by code v1

## 1. Status, notation and scope

**Name:** `trusted_add_code_v1`  
**Bootstrap revision:** `6`  
**Status:** reviewed amendment with required changes incorporated; implementation and release qualification remain required. Frozen revision-2 wire bytes are unchanged.

This extension transfers a one-use invitation-retrieval capability by typed code. Enrollment requires:

1. B’s explicit comparison against intended A’s trusted display.
2. A’s explicit comparison against intended B’s trusted display and owner approval.
3. Fresh survivor rotation.
4. An atomic owner-authorized membership commit.
5. Local verification of the committed result before agent access.

Both comparisons bind the same transcript. The approved product contract includes B’s explicit comparison. B does more than display the SAS: B confirms first, then A compares and approves. Connector-console interaction is unnecessary.

Revision 6 changes bootstrap messages and acceptance requirements. It MUST be explicitly negotiated. It MUST NOT be accepted as an unchanged revision-2, revision-3, revision-4 or revision-5 exchange.

`C`, `Device`, `QR`, `Transcript`, `SignedList`, `hexN`, `gateway`, integer encodings and UCJ-1 retain their definitions in `protocol/spec.md`. `TrustedInvitation` retains its signed shape from `protocol/extensions/trusted_add_v1.md`.

Define:

```text
E(label) =
  UTF8("UnboundChat/trusted_add_code_v1/r6/" + label + U+0000)
```

The final NUL is one byte.

Unless specified otherwise:

- Hashes and HMACs use SHA-256.
- Signatures use Ed25519 over the specified bytes.
- HPKE uses the frozen protocol suite, fresh ephemeral sealing keys and sequence zero.
- Record encryption uses AES-256-GCM.
- Hex encodings are canonical lowercase.
- Shapes have exact keys.
- Unknown fields, unsupported revisions, noncanonical encoding, invalid keys and invalid sizes fail closed.
- Signature and cryptographic-input validation follow the frozen protocol’s strict rules.

Type intersections describe flat objects containing exactly the union of their listed fields.

The existing Pair-route limits remain **16 stored packets and 1 MiB**. Rendezvous, ticket, status and survivor-evidence channels have separate bounds and cannot carry application actions.

## 2. Capability and authority

A is the existing requesting endpoint. B is the joining endpoint.

A MUST:

1. Be a current member and workflow admin.
2. Possess the owner signer matching the pinned owner root.
3. Use the pinned binding and connector signing identity.
4. Negotiate explicit revision-6 support.

B receives no owner secret and MUST join with `admin:false`.

The revision-6 accept/capabilities token is `trusted_add_code_v1_r6`.

The connector advertises revision 6 only when the complete offer, ticket, commitment, proof, readiness, dual-comparison, approval, persistence, membership, cleanup and evidence-retrieval contract is implemented.

The proposed release floor remains connector `0.3.0`, subject to release-owner allocation. Version comparison never substitutes for negotiated support and a valid revision-6 offer.

Missing support produces upgrade-required. There is no automatic console, QR, account, plaintext or older-revision fallback.

Revision-6 sessions reject console approval and legacy confirmation messages as substitutes for either required confirmation. Older-revision sessions retain their own rules.

Supabase, account recovery, admission credentials and entitlement checks cannot authorize membership, replace owner signatures or reset existing pins.

## 3. Owner-proved offer request and commitment

Before requesting an offer, A allocates independent CSPRNG values:

```ts
type RecordBinding = {
  origin:string,
  locator:string,
  record_id:hex16,
  record_salt:hex16
};
```

`record_salt` is an independently random **128-bit public salt**, independent of the code secret, locator, record ID, ticket keys and pairing nonces.

A sends encrypted App operation `trusted_add_offer`:

```ts
type OfferRequest = RecordBinding & {
  extension:"trusted_add_code_v1",
  revision:6,
  binding:gateway,
  requester:hex16,
  clientActionId:hex16,
  epoch:positive,
  list_hash:hex32,
  owner_key:hex32,
  admin:false
};

type OfferRequestBody = {
  request:OfferRequest,
  owner_signature:hex64
};
```

The owner signs:

```text
E("offer-request") || C(request)
```

`origin` is the canonical HTTPS origin corresponding to A’s pinned mailbox URL, mapping WSS to HTTPS. It contains no credentials, query, fragment or path, including a trailing slash. Use lowercase scheme/host and omit the default port; WSS-to-HTTPS mapping uses the URL origin, not its mailbox path.

The connector verifies negotiated revision, authenticated sender and scope, current admin membership, owner signature, binding, owner root, exact current predecessor epoch/hash, false role, configured origin, two-symbol locator and sizes.

It durably fingerprints the complete request. Exact retries return the same offer. Changed parameters under the same action identity fail `idempotency_conflict`.

The connector creates the ordinary one-use QR and TrustedInvitation with the requested owner, predecessor and false role. It independently generates:

- A random 256-bit ticket authentication key.
- A random 128-bit ticket ID.
- A per-ticket X25519 bootstrap key pair.
- A random **256-bit connector nonce**.

The connector nonce MUST be generated and durably fixed **before CodeOffer issuance**. It remains undisclosed to the joining endpoint until that endpoint’s complete hello is durably fixed.

```ts
type CodeTicket = RecordBinding & {
  extension:"trusted_add_code_v1",
  revision:6,
  ticket_id:hex16,
  ticket_key:hex32,
  bootstrap_enc:hex32,
  issued:uint,
  expires:uint
};
```

Ticket times equal QR times. IDs, keys, salt and nonce cannot be reused for another offer.

Define:

```text
TKH = SHA256(C(CodeTicket))
IH  = SHA256(C(TrustedInvitation))
```

```ts
type CodeOfferBase = RecordBinding & {
  extension:"trusted_add_code_v1",
  revision:6,
  requester:hex16,
  offer_action_id:hex16,
  ticket_hash:hex32,
  invitation:TrustedInvitation
};
```

The commitment is:

```text
SC = SHA256(
  E("sas-commit") ||
  C({
    offer:CodeOfferBase,
    connector_nonce:connector_nonce
  })
)
```

It covers the complete offer base, including the invitation’s pairing secret, connector keys, owner root, binding, pair ID, role, times and predecessor, together with the connector nonce.

```ts
type CodeOfferBody = CodeOfferBase & {
  sas_commitment:hex32
};

type CodeOffer = {
  body:CodeOfferBody,
  signature:hex64
};
```

The connector signs:

```text
E("offer") || C(CodeOffer.body)
```

Define:

```text
OH = SHA256(C(CodeOffer))
```

The private offer response is a connector-signed bootstrap envelope, HPKE-wrapped exclusively to A:

```ts
{
  kind:"trusted_add_code_v1",
  revision:6,
  operation:"offer",
  body:{offer:CodeOffer,ticket:CodeTicket}
}
```

It does not disclose the connector nonce.

A verifies the signature, every request correlation, TKH, invitation signature, pins, role, predecessor, origin and lifetime. A durably saves the exact offer, ticket and request before publication.

Before returning the offer, the connector durably saves its exact bytes, commitment, nonce, request fingerprint, OH, IH, TKH, pair ID, predecessor, expiry and cancellation handle.

Committed values are immutable. A replacement requires a new action identity and fresh cryptographic material.

The full CodeOffer and TrustedInvitation MUST NOT appear in the code-encrypted rendezvous plaintext.

## 4. Typed code

Alphabet:

```text
ABCDEFGHJKLMNPQRSTUVWXYZ23456789
```

Symbols encode indices 0–31 in that order.

The canonical sixteen-symbol code contains:

1. Two uniformly random locator symbols.
2. Thirteen uniformly random secret symbols.
3. One checksum symbol.

The secret supplies **65 random bits**, independently of the public locator.

For the fifteen locator-plus-secret symbols `data`:

```text
checksum_bits =
  first 5 bits of SHA256(E("checksum") || ASCII(data))
```

Encode those bits as the final alphabet symbol.

Display:

```text
XXXX-XXXX-XXXX-XXXX
```

Presentation groups do not delimit components.

Normalization accepts ASCII lowercase and removes ASCII spaces and hyphens. Reject all other characters and normalized lengths other than sixteen. Do not perform Unicode normalization, ambiguity substitution or guessed correction.

Validate syntax and checksum before network or KDF work. Random erroneous input passes the checksum approximately `1/32` of the time. The checksum provides neither authentication nor entropy.

The checksum MUST NOT be published separately. Given a known locator, a disclosed checksum filters candidate secrets by approximately 32, leaving approximately 60 bits.

## 5. Code KDF and sealed record

For every candidate record separately:

```text
context = C({
  origin,
  locator,
  revision:6,
  record_salt
})

salt = SHA256(E("code-salt") || context)

PRK = HKDF-Extract-SHA256(
  salt = salt,
  IKM = ASCII(thirteen canonical secret symbols)
)

K = HKDF-Expand-SHA256(
  PRK = PRK,
  info = E("code-key"),
  L = 32 bytes
)
```

HKDF follows RFC 5869. IKM excludes locator, checksum and presentation separators.

The pure Dart configuration is:

```dart
DartHkdf(
  hmac: DartHmac(DartSha256()),
  outputLength: 32,
)
```

Use the thirteen-symbol secret as `secretKey`, the computed salt as `nonce`, and `E("code-key")` as `info`.

This construction is fixed. Received records cannot select algorithms or work factors. There is no KDF negotiation, older-revision fallback, Argon2 substitution or PBKDF2 substitution.

HKDF does not stretch the secret. Code possession grants invitation retrieval, never enrollment or permission to release content. The construction requires the independent comparison and owner-authorization gates even when the attacker knows the full code.

```ts
type RecordHeader = RecordBinding & {
  extension:"trusted_add_code_v1",
  revision:6,
  issued:uint,
  expires:uint
};

type RendezvousRecord = {
  header:RecordHeader,
  nonce:hex12,
  ciphertext:string
};
```

Header times equal ticket and QR times. Record fields equal the owner-requested signed-offer fields.

A generates a fresh random 96-bit AEAD nonce.

Let `P = C(CodeTicket)`, with maximum length 15,000 bytes. Encode:

```text
I2OSP(length(P),4) || P || zero-padding
```

to exactly 16,384 bytes.

Encrypt using AES-256-GCM with K, the nonce and `C(header)` as AAD. Append the sixteen-byte tag and encode as lowercase hex. Maximum record wire size is 40 KiB.

Before derivation, B checks shape, bounds, fixed revision, origin, locator, salt size and ciphertext length. After authentication, B checks canonical plaintext, zero padding and all header/ticket correlations. Failure releases no partial plaintext.

The public salt is authenticated by AAD and subsequently correlated with the ticket and signed offer. Changing the salt cannot produce an accepted original record.

Every new offer has a fresh salt. Exact publication retries preserve salt, nonce and complete record bytes.

KDF and record processing run away from the UI isolate, with one derivation in flight. Cancellation and operation-generation fences prevent late work from advancing a cancelled or replaced operation.

Targets remain **≤1 second normal one-record** and **≤3 seconds full four-record bucket**, including derivation. Physical low-end Android qualification is required. Measure the automated path, including network and required subsequent cryptographic work, separately from human comparison and offline-survivor waits.

Missing the targets requires revisiting implementation or construction and renewed review, never an unreviewed parameter fallback.

## 6. Rendezvous transport, collisions and capacity

A publishes through its authenticated mailbox WSS session:

```ts
{type:"add_code_put",record:RendezvousRecord}
```

The relay permits only a current workflow-admin publisher for that session’s binding. This controls abuse; owner-signature verification remains authoritative.

Response:

```ts
{
  type:"add_code_stored",
  locator:string,
  record_hash:hex32
}
```

where:

```text
record_hash = SHA256(C(record))
```

A displays the code only after verifying acknowledgment or reconciling uncertain publication against the exact saved record.

Creation is atomic and immutable:

- At most four live records per locator.
- Ordinary collisions append distinct records.
- Same-publisher, same-ID, same-byte retries return the same acknowledgment.
- Changed bytes for an existing identity conflict.
- A full bucket returns an explicit capacity outcome.
- Overflow requires a new random locator, fresh owner-proved action, salt, secret and sealing.
- The prior offer must be authoritatively terminal before replacement.
- Uncertain publication requires reconciliation.
- At most eight locator attempts per user creation operation.
- Retries never extend lifetime.

B sends TLS POST to the configured origin:

```text
/e2e/v6/add-code/fetch
```

Exact body:

```ts
{locator:string}
```

The full code, secret and checksum never leave B.

Response:

```ts
{records:RendezvousRecord[]}
```

Return the complete live bucket: at most four distinct record IDs and **160 KiB** total record wire data. Reject oversized, duplicate or malformed responses before derivation; never truncate.

B sequentially derives a distinct key for every candidate salt and checks all candidates:

- Zero authenticated valid records: invalid/unavailable.
- Exactly one: continue.
- Multiple: protocol conflict.

Array order cannot select a winner. Finding one match does not bypass remaining conflict checks.

Fetch is repeatable and non-destructive. It never reserves or consumes an offer. Missing, deleted and expired buckets use one unavailable response.

There are **1,024 locators**, giving at most **4,096 simultaneous live records per origin**. Tombstones and status storage have independent bounds.

Deployment must maintain admission headroom. Quotas and locator entropy cannot guarantee availability against malicious publication or relay behavior.

Use the configured hosted origin or an already configured trusted self-host origin. The code contains no hostname and cannot discover arbitrary self-hosting.

Responses use `Cache-Control: no-store`. Clients follow no redirects.

The relay stores ciphertext records, public routing/publisher associations, record hashes and bounded quota metadata. Bucket responses omit publisher and binding associations.

## 7. One-use private invitation retrieval

The ticket grants invitation retrieval only: no membership, owner authority or content key.

Before retrieval, B generates and persists fresh endpoint signing/encryption keys and a complete Device with `admin:false`. These keys are independent of the code and ticket.

B does not yet generate or disclose its pairing device nonce. Ticket, chain and other pre-offer traffic contain no such nonce or reusable substitute.

```ts
type TicketRequestBody = {
  extension:"trusted_add_code_v1",
  revision:6,
  origin:string,
  ticket_id:hex16,
  ticket_hash:hex32,
  request_id:hex16,
  device:Device,
  issued:uint,
  expires:uint
};

type TicketRequest = {
  body:TicketRequestBody,
  proof:hex32,
  signature:hex64
};
```

B copies TKH and ticket times, and allocates a fresh request ID.

```text
proof =
  HMAC-SHA256(ticket_key, E("ticket-redeem") || C(body))

signature input =
  E("ticket-redeem-signature") || C(body) || raw(proof)
```

```ts
type TicketRouteHeader = {
  extension:"trusted_add_code_v1",
  revision:6,
  origin:string,
  ticket_id:hex16,
  request_id:hex16
};
```

HPKE-seal the canonical request to `bootstrap_enc`:

```text
info = E("ticket-request") || raw(TKH)
aad  = C(TicketRouteHeader)
```

Use a four-byte length prefix and zero padding to 4,096 bytes.

Outer packet:

```ts
{
  header:TicketRouteHeader,
  enc:hex32,
  ciphertext:string
}
```

Ciphertext includes the tag and uses lowercase hex. Request wire limit: 10 KiB.

The connector registers the opaque ticket route through its authenticated mailbox session. The relay sees the association and encrypted packet.

Before reservation, the connector verifies:

- Packet bounds and HPKE authentication.
- Header, request, ticket, TKH and time correlations.
- Nonterminal state and unchanged predecessor.
- Complete Device validity and false role.
- Constant-time ticket-HMAC verification.
- B’s request signature.
- Absence of a conflicting accepted request.

Invalid packets cannot reserve, cancel or replace an offer.

The first valid request atomically:

1. Reserves ticket and pair for the exact complete Device.
2. Saves the accepted packet fingerprint.
3. Creates and saves the response encrypted exclusively to B.
4. Erases ticket authentication and per-ticket HPKE private keys.

```ts
type TicketResultBody = {
  request_id:hex16,
  ticket_hash:hex32,
  device:Device,
  offer:CodeOffer
};

type TicketResult = {
  body:TicketResultBody,
  mac:hex32
};
```

Before ticket-key erasure:

```text
mac =
  HMAC-SHA256(ticket_key, E("ticket-result-mac") || C(body))
```

HPKE-seal to B’s saved `device.enc_key`:

```text
info = E("ticket-result") || raw(TKH)
aad  = C(TicketRouteHeader)
```

Use a four-byte length prefix and zero padding to 32,768 bytes. Use the same outer packet keys, fresh HPKE encapsulation and an 80-KiB wire limit.

Reservation, cached response and logical key erasure commit together before release. Recovery yields either unreserved state or the complete reservation and recoverable response.

B saves its exact outgoing packet. Exact live retries return only the cached B-encrypted response, without retaining ticket private keys. Changed packets and other endpoints cannot retrieve another response.

B verifies HPKE, response MAC, complete Device, request, ticket and offer correlations.

Delete each HPKE ephemeral sealing private key after sealing. Exclude ticket private keys and plaintext secrets from recoverable backups and persistent copies. Transactional consistency does not prove forensic erasure.

Ticket storage/work is independently bounded and does not enlarge the Pair budget.

After redemption, another endpoint cannot retrieve the invitation with the old ticket. Terminal operations release no new invitation response. Postcommit recovery uses status and receipts.

## 8. Time, quotas and retention

The signed QR lifetime satisfies:

```text
expires > issued
expires - issued <= 600000 ms
now < expires
```

Peer-issued times may be at most 60,000 ms ahead; greater skew is `clock_skew`. Expiry has no grace. Issuer-owned checks retain strict local-time rules.

The record, ticket, B confirmation, A approval and membership commit cannot acquire a lifetime beyond the original offer.

Connector deadline rules:

- Enforce a monotonic elapsed-time deadline capped by the original lifetime.
- Wall-clock adjustment cannot extend it.
- Wall-clock expiry may terminate earlier.
- Resume pending work after restart only with trusted recovery of the remaining budget.
- Uncertain time recovery atomically expires precommit operations.
- Check durable committed state first; uncertainty cannot erase winning keys or receipts.
- Qualification must cover suspend/resume behavior so suspension cannot restart the budget.

Clients preserve their original operation deadlines. Reconnection and relay timestamps never create a new lifetime.

Initial honest-relay quotas remain:

| Operation | Limit |
|---|---|
| Live records | 2/binding; 8/account when present |
| Locator live records | 4 |
| Creations | 20/account/day; equivalent authenticated endpoint principal without an account |
| Creations by IP | 60/hour |
| Locator fetches | 120/minute; 600/sliding ten minutes |
| Fetches by IP | 30/minute; 300/hour |
| Fetches by authenticated account | 30/minute; 300/hour |
| Ticket attempts | 6/minute; 30/original ticket lifetime |
| B submissions | 5/minute locally; one in flight |
| Local pause | After three completed unsuccessful submissions for one locator, pause sixty seconds |
| Pair status | 64/pair/ten minutes, plus bounded binding/IP budgets |

Candidate authentication failures count as one submission failure, not one per record.

Survivor evidence retrieval has its own budget:

- One in-flight request per endpoint.
- Six requests/minute per authenticated endpoint.
- At most 64 requests/plan/ten minutes.
- Thirty requests/minute per IP.
- Separate bounded binding-wide work and verification budgets.
- Invalid and unauthorized requests consume verification/abuse budgets.

Evidence quota windows are independent of offer expiry. Exhaustion cannot terminate an operation or establish noncommit.

Bound miss accounting, verification work and quota storage. Restart or rollback cannot refill budgets early.

Honest-host retention:

- Rendezvous records expire at original expiry or authenticated earlier deletion.
- Ticket routes and cached invitation responses expire at original expiry or earlier termination.
- Pair storage is not durable result storage.
- Dedicated bootstrap terminal-status routes and sealed responses expire no later than original expiry plus ten minutes.
- Publication retry metadata need not outlive expiry plus terminal grace; expired publication cannot be recreated.
- Sliding quota metadata expires after its accounting window.
- Commit receipts, terminal receipts, plan bindings and terminal-evidence authorization records persist for the binding lifetime.
- Survivor evidence retrieval remains available after bootstrap grace, independently of ordinary App streams.
- Normal committed-device admission is independent of bootstrap routes.

Receipt storage must have reserved capacity. Admission of new offers/plans fails safely before storage exhaustion would threaten existing receipts or terminal cleanup. Lifetime evidence cannot be evicted merely to admit more pairing work.

A binding’s deletion ends this availability promise. A missing or destroyed store is unavailable evidence, never proof of noncommit.

Malicious hosts can retain ciphertext and metadata indefinitely. TTLs do not prove cryptographic deletion.

## 9. Invitation verification and endpoint reservation

B verifies:

1. Code syntax and checksum.
2. Record AEAD, canonical payload and header/ticket correlation.
3. Ticket-result HPKE, MAC and request correlation.
4. Revision, origin, locator, record ID, salt and times.
5. CodeOffer signature.
6. TrustedInvitation signature and structure.
7. Exact false role and invitation predecessor.
8. No replacement or weakening of existing local pins.

The ticket handoff supplies **provisional** initial connector and owner pins for a new binding. Code disclosure can allow substitution of that entire context.

These pins, their signatures and a chain rooted in them do not independently authenticate intended A. B MUST NOT install the agent, report pairing success, send application content, dispatch agent actions, synchronize content, upload attachments or release any content key until §14’s complete local acceptance gate succeeds.

B fetches and verifies the full signed chain through revision-6 extension envelopes using the trusted-add chain schemas. Each response binds IH and its request cursor.

The chain-request Device must equal the ticket-reserved Device. Another endpoint fails `pair_used` without replacing or cancelling the reservation.

Exact retries are idempotent. Changed bytes under an accepted envelope ID conflict.

Before hello, B verifies genesis through the exact invitation head: owner signatures, binding, epochs, predecessor hashes and required rotations. Missing pages, skipped epochs, alternate roots and truncated-chain fallbacks fail closed.

The epoch-1024 guard does not promise that the chain fits the unchanged sixteen-packet/1-MiB Pair budget. Capacity exhaustion is `limit_exceeded`.

Provisional state remains outside installed-agent state. A valid-looking receipt received before B’s local comparison cannot bypass that boundary.

## 10. Commitment reveal, proof, readiness and SAS

Only after saving and verifying the exact offer, SC, invitation and complete chain does B generate its fresh unpredictable **256-bit device nonce**.

B persists it with its Device and immutable offer context before hello. Replacement offers cannot reuse it.

The signed, sealed revision-6 hello body is:

```ts
{
  pair_id:hex16,
  offer_hash:hex32,
  invitation_hash:hex32,
  sas_commitment:hex32,
  device:Device,
  device_nonce:hex32
}
```

The connector verifies all correlations and the reserved Device. It durably fixes the complete hello before revealing its nonce.

Exact retries preserve Device, device nonce, commitment and challenge. Conflicting hello cannot replace accepted hello. Restart cannot select a new connector nonce or permit a new hello nonce.

Construct the frozen Transcript exactly from the saved invitation, committed connector nonce and accepted hello. Every field except Device and device nonce was fixed by the committed offer and nonce. Device has `admin:false`.

```ts
type CodeTranscript = {
  extension:"trusted_add_code_v1",
  revision:6,
  offer_hash:hex32,
  invitation_hash:hex32,
  sas_commitment:hex32,
  transcript:Transcript
};

type CodePairProof = {
  transcript:CodeTranscript,
  device_proof:hex32,
  connector_proof:hex32,
  device_signature:hex64,
  connector_signature:hex64
};
```

Define:

```text
TH = SHA256(C(CodeTranscript))

device_proof =
  HMAC-SHA256(pair_secret, E("pair-device") || raw(TH))

connector_proof =
  HMAC-SHA256(pair_secret, E("pair-connector") || raw(TH))

both endpoint signature inputs =
  E("pair-transcript") || C(CodeTranscript)

SAS =
  HKDF-Expand(
    HKDF-Extract(raw(TH), pair_secret),
    E("sas") || raw(TH),
    6
  )
```

`pair_secret` is the raw 32-byte QR secret.

Challenge:

```ts
{
  transcript:CodeTranscript,
  connector_proof:hex32,
  connector_signature:hex64
}
```

The embedded connector nonce is the reveal. No additional connector-selected SAS input appears after hello.

Before accepting it, B:

1. Requires saved OH, IH and SC.
2. Reconstructs its saved CodeOfferBase.
3. Recomputes SC with the revealed nonce.
4. Checks every frozen transcript field against the invitation.
5. Checks its complete Device and saved nonce.
6. Verifies connector role proof and signature.

B sends complete CodePairProof. The connector verifies both role proofs and endpoint signatures and durably records the single immutable TH.

Before displaying comparison or approving, A independently verifies the commitment against **A’s saved genuine offer**, every transcript correlation, both proofs and both signatures.

Both apps derive SAS locally. Relay-, connector- or status-supplied SAS strings are prohibited.

Display all six bytes as twelve lowercase hexadecimal digits:

```text
xxxx-xxxx-xxxx
```

Compare all groups. The entry code has four groups; the SAS has three.

After B verifies the challenge, sends complete proof and actually presents the SAS, it sends:

```ts
type ReadyBody = {
  extension:"trusted_add_code_v1",
  revision:6,
  pair_id:hex16,
  offer_hash:hex32,
  transcript_hash:hex32,
  device_id:hex16,
  displayed:true
};

type SignedReady = {
  body:ReadyBody,
  signature:hex64
};
```

Signature input:

```text
E("ready") || C(body)
```

The sealed operation is `ready`, addressed to the connector.

The connector accepts readiness only from the reserved endpoint after complete proof. Exact retries are no-ops. A verifies the actual SignedReady.

A requests status through encrypted App operation:

```ts
trusted_add_status {
  clientActionId:hex16,
  pair_id:hex16,
  offer_hash:hex32
}
```

Only the original current requesting endpoint may request A-side status.

Authenticated result:

```ts
{
  pair_id:hex16,
  offer_hash:hex32,
  state:State,
  proof:CodePairProof|null,
  readiness:SignedReady|null,
  comparison:SignedComparison|null,
  approval:Approval|null,
  approval_hash:hex32|null,
  plan_id:hex16|null,
  plan_binding:PlanBinding|null,
  missing_survivors:hex16[],
  list:SignedList|null,
  receipt:CommitReceipt|null,
  terminal:TerminalReceipt|null
}
```

Connector states:

```text
offered, joining, comparing, joiner_confirmed,
approved, staging, committed,
cancelled, expired, stale, failed
```

Readiness asserts presentation; it does not assert comparison or physical identity. SignedComparison asserts B’s confirmation; A must still perform its own comparison.

## 11. Commitment argument and its limits

The argument assumes honest apps and genuine connector, unpredictable nonces, binding/hiding commitment behavior, strict encoding, and ordinary hash/HKDF security assumptions.

For a stolen-code attacker redeeming the genuine invitation as E:

1. E must fix its complete Device and nonce before learning the genuine connector nonce.
2. The genuine connector’s nonce and offer were already committed.
3. In a substituted B session, B saves the complete fake offer and commitment before generating its nonce.
4. After B reveals its nonce, the fake connector cannot change nonce, secret, keys, root, times or offer while retaining B’s saved commitment and context.
5. Thus the inspected attack does not provide an adjustable post-nonce field for an offline SAS grind.

The reverse ordering does not simply move grinding to E’s nonce: the genuine connector hides its committed random nonce until E’s hello is fixed.

Forwarding the genuine offer and genuine B transcript authenticates B’s exact Device. Replacing B with E changes TH and SAS. A never adopts a substituted offer or root from B or the relay.

Replacement offers are explicit fresh operations, not retries that reopen nonce selection.

This argument protects the comparison construction. **It does not make ticket-supplied pins independently trustworthy.** B’s local comparison gate is separately necessary.

For a fixed substituted comparison, accidental matching is modeled at approximately `2^-48`, with aggregate accounting across attempts. Two confirmation taps do not make the bound `2^-96`. Human comparison errors, concurrent sessions and the precise aggregate bound remain qualification limits; the independent design review is not a formal concurrent-session proof.

## 12. B comparison, A approval and immutable UI binding

### Immutable comparison context

Each device’s rendered SAS and confirmation callback reference one immutable context containing:

- Binding, owner root and connector signing identity.
- Original offer action, complete offer, OH, IH, SC, pair ID and original expiry.
- Verified proof, commitment reveal and TH.
- Complete reserved B Device.
- Exact predecessor epoch/hash.
- Verified SignedReady.
- Current local operation generation.

A uses its pre-existing pins and genuine saved offer. B uses its saved provisional context, which becomes authenticated only through the human comparison.

Each app derives its displayed SAS locally. After asynchronous waits and immediately before recording consent or signing, it revalidates its context, lifetime, operation generation and applicable authority. Stale callbacks cannot act on replacement state.

### Required ordering

**B confirms first. A’s approval action remains disabled until B’s signed confirmation verifies.** This is the approved B-side explicit-comparison product contract; a display-only B flow is not revision 6.

1. B presents its SAS and explicit `Codes match` and `Codes don't match` actions.
2. A independently verifies proof/readiness and presents its own SAS. Until B confirms, A is waiting for B’s confirmation; A may reject but cannot approve.
3. B compares every SAS digit against intended A’s trusted display. Network material cannot substitute for that display.
4. B’s `Codes match` action durably saves and signs the confirmation below before sending it.
5. B remains on the same immutable comparison context, waiting for A’s comparison and approval. It remains unpaired and content-blocked.
6. A verifies B’s SignedComparison and then compares every digit against intended B’s trusted display.
7. A’s explicit comparison-and-approval action durably saves and signs Approval.
8. Membership preparation begins only after both signed confirmations have been accepted.
9. During staging, both sides wait for the committed result. Neither presents pairing success from approval alone.
10. B accepts only through §14’s local gate.

A may inspect and compare the displayed digits earlier, but cannot submit approval before B’s confirmation. No pre-recorded A consent is automatically submitted when B’s packet arrives.

```ts
type ComparisonBody = {
  extension:"trusted_add_code_v1",
  revision:6,
  binding:gateway,
  pair_id:hex16,
  offer_action_id:hex16,
  confirmation_action_id:hex16,
  requester:hex16,
  offer_hash:hex32,
  invitation_hash:hex32,
  sas_commitment:hex32,
  transcript_hash:hex32,
  device:Device,
  owner_key:hex32,
  epoch:positive,
  list_hash:hex32,
  expires:uint,
  confirmed:true
};

type SignedComparison = {
  body:ComparisonBody,
  signature:hex64
};
```

B signs with its reserved endpoint signing key:

```text
E("joiner-comparison") || C(body)

BCH = SHA256(C(SignedComparison))
```

The sealed extension operation is `comparison`, addressed to the connector.

The connector verifies the exact reserved key, immutable context, proof, readiness, nonterminal state and original deadline. It accepts at most one immutable comparison. Exact retries return saved state; changed bytes under the same action identity conflict.

B retains the exact SignedComparison and a durable local consent record. Receiving this object from the network cannot create local consent.

A’s owner approval retains round 5’s fields and adds BCH:

```ts
type ApprovalBody = {
  extension:"trusted_add_code_v1",
  revision:6,
  binding:gateway,
  pair_id:hex16,
  offer_action_id:hex16,
  approval_action_id:hex16,
  requester:hex16,
  offer_hash:hex32,
  invitation_hash:hex32,
  transcript_hash:hex32,
  b_confirmation_hash:hex32,
  device:Device,
  owner_key:hex32,
  epoch:positive,
  list_hash:hex32,
  issued:uint,
  expires:uint,
  confirmed:true
};

type Approval = {
  body:ApprovalBody,
  signature:hex64
};
```

Owner signature:

```text
E("approve") || C(body)
```

Encrypted operation:

```ts
trusted_add_approve {
  clientActionId:hex16,
  approval:Approval
}
```

`clientActionId` equals `approval_action_id`.

Acceptance atomically verifies:

- Authenticated sender is the original requester and remains a current admin.
- Owner signature matches the pinned root.
- Revision, binding, offer action, OH, IH, pair and expiry match.
- TH and complete Device equal the reserved verified transcript.
- Commitment, proof and exact readiness verify.
- The accepted SignedComparison verifies and hashes to BCH.
- Both confirmations bind the same context and predecessor.
- Role remains false.
- Owner and predecessor match invitation and current head.
- Issuance is valid and original expiry has not elapsed.
- No conflicting terminal result or approval has won.

Persist:

```text
AH = SHA256(C(Approval))
```

Exact retries return accepted or terminal state. Changed bytes conflict.

The successor signature is restricted to this exact B, predecessor, approval and comparison.

### Negative comparison and cancellation

A `Codes don't match` action or user cancellation on either side:

1. Immediately blocks local acceptance/content and positive callbacks.
2. Durably persists rejection/cancellation intent, the exact operation and
   immutable comparison context, the fixed reason, and the invalidated local
   consent generation before sending cancellation or permitting navigation to
   discard the active operation. The fence is monotonic for that operation.
3. Atomically invalidates that generation’s positive consent. Receipt
   installation and content admission serialize against the same durable fence;
   an in-flight callback or receipt cannot pass the fence after rejection wins.
4. Sends authenticated cancellation using §15, with reason `sas_mismatch` for
   negative comparison or `user_cancelled` for cancellation.
5. Requires a fresh offer for another comparison. A fresh operation does not
   clear the old operation’s fence.

If fence persistence is uncertain or fails, remain content-blocked and fail
closed on recovery; do not restore earlier positive consent as valid. A durable
intent/journal must let recovery finish the invalidation before any receipt
installation or content admission. This is a local acceptance rule, independent
of delivery of the remote abort.

An unconfirmed B never emits SignedComparison after rejection. A never emits Approval after rejection.

With an honest connector, an accepted negative comparison before commit atomically terminates the offer and linked plan; both endpoints obtain the same terminal receipt. A peer receiving that receipt leaves comparison/staging state and records the terminal outcome. The connector retries durable notification; disconnected peers reconcile through status.

A local timeout or withheld response cannot establish that the peer received cancellation. The rejecting side remains blocked while cancellation is unresolved.

A rejection racing an already authorized commit follows the shared durable winner rule. If commit won first, cancellation cannot rewrite history as noncommit. Return the commit receipt, preserve committed keys and retain the rejecting endpoint’s durable rejection fence and local content block, including after restart. Returning or saving a commit-won receipt MUST NOT clear the fence. Clearing it requires an explicit resolution; removal, if needed, uses the ordinary owner-authorized membership process. No automatic revocation or rollback is invented here.

### Deadline and crash behavior

Neither confirmation extends expiry.

- Before B confirms: expiry disables confirmation; no late tap can authorize the expired operation.
- After B confirms but before A approves: wait only within the original deadline.
- After A approves: expiry races commit through the authoritative transaction.
- A client deadline or request timeout stops advancement and triggers reconciliation. It does not prove noncommit.
- A valid receipt may prove a commit that occurred before expiry, even when delivered afterward.
- No confirmation may be created retroactively to accept such a receipt.

If B crashes before durable local confirmation, it requires another explicit comparison while still unexpired. After durable confirmation, recovery may resume only the exact saved scope and consent generation after checking durable rejection/cancellation intent. A later rejection invalidates that positive consent permanently for the operation.

The same rule applies to A’s approval. A restored screen, readiness packet, reconnection, navigation or focus event cannot create consent or clear a rejection fence. Restart and restored state MUST load and reconcile durable rejection/cancellation intent before resuming positive consent, installing a receipt or admitting content. An uncertain fence or consent-generation recovery remains blocked.

A must compare against the actual intended B display. A readiness packet does not prove that the display remains visible after a crash.

No static invitation hash, shortened SAS, previous consent, account identity, admin flag, console flag or network success can substitute for either comparison.

These are required state transitions and security bindings. Layout, final copy, placement and goldens remain Opus-owned.

## 13. Membership preparation and atomic commit

After both confirmations and accepted Approval, use existing encrypted membership operations and shared predecessor CAS, augmented by this extension’s authorization and terminal checks.

A may continue automatically only for:

- The exact confirmed B.
- No removals.
- The exact approved predecessor.
- Fresh verified proposals from every survivor.
- Unchanged survivor signing identities and roles.

A validates that scope before signing the immediate successor.

Each offer has at most one linked membership plan. Exact prepare retries reuse it. A terminal plan cannot be replaced under the same offer; another attempt requires a fresh offer.

The connector creates an immutable signed plan binding:

```ts
type PlanBindingBody = {
  extension:"trusted_add_code_v1",
  revision:6,
  binding:gateway,
  plan_id:hex16,
  pair_id:hex16,
  offer_hash:hex32,
  invitation_hash:hex32,
  transcript_hash:hex32,
  approval_hash:hex32,
  b_confirmation_hash:hex32,
  predecessor_epoch:positive,
  predecessor_hash:hex32,
  next_epoch:positive,
  device:Device,
  expires:uint
};

type PlanBinding = {
  body:PlanBindingBody,
  signature:hex64
};
```

Connector signature:

```text
E("plan-binding") || C(body)

PBH = SHA256(C(PlanBinding))
```

`next_epoch` is predecessor epoch plus one. Device is exactly approved B; expiry is original offer expiry.

Deliver this as a signed, sealed revision-6 extension envelope with operation `plan_binding`, alongside the ordinary authenticated membership plan. It contains no bearer secret.

Before persisting or publishing a proposal, each survivor verifies and durably saves:

- PlanBinding and PBH.
- Matching ordinary membership plan.
- Exact predecessor SignedList and pinned connector identity.
- Its predecessor Device.
- Its own fresh staged private key and signed KeyProposal.
- Exact plan, pair, predecessor and next-epoch association.

PlanBinding alone cannot stage keys, prepare membership or authorize additions. The ordinary authenticated plan and existing authorization rules remain required. An App-stream gap before staging does not gain an add-capable recovery mutation path.

Plan creation, lock acquisition and staging recheck nonterminal state, both confirmations, approval and original expiry within their transaction.

The connector durably retains the predecessor survivor set and each survivor’s predecessor signing/encryption keys for §14’s restricted evidence authorization. Accepted proposals are retained with that plan’s reconciliation record.

Before commit, recheck complete authorization, requester authority, all proposals, exact successor, predecessor CAS, nonterminal state and deadline.

Offline survivors delay completion until expiry. Never fabricate proposals, reuse old rotation keys, silently remove survivors or extend the deadline.

Successful commit atomically:

1. Installs the owner-signed immediate successor.
2. Promotes connector staged key material into active identity.
3. Records activation of approved survivor proposals.
4. Marks the linked plan committed.
5. Releases only its predecessor lock.
6. Consumes the pair.
7. Erases invitation/ticket bearer material.
8. Saves OH, IH, TH, BCH, AH, PlanBinding, signed list and receipt.
9. Stages durable result delivery.

Only afterward may new-epoch content be admitted. B’s additional local acceptance gate still applies.

A competing head change makes the precommit offer stale and invokes complete terminal cleanup. Approval cannot transfer to another head.

The offer’s own winning commit is recorded before general retirement examines it.

Every commit, startup and cleanup path checks the durable winner before deletion. A winning commit’s active or installation keys cannot be discarded as abandoned staging.

The frozen recovery exchange remains add-free. Its `added:null` schema is unchanged.

## 14. Commit receipt, joining status and survivor terminal evidence

### Commit receipt

```ts
type CommitReceiptBody = {
  extension:"trusted_add_code_v1",
  revision:6,
  binding:gateway,
  pair_id:hex16,
  offer_hash:hex32,
  invitation_hash:hex32,
  transcript_hash:hex32,
  b_confirmation_hash:hex32,
  approval_hash:hex32,
  plan_id:hex16,
  plan_binding_hash:hex32,
  predecessor_epoch:positive,
  predecessor_hash:hex32,
  device_id:hex16,
  epoch:positive,
  list_hash:hex32,
  state:"committed"
};

type CommitReceipt = {
  body:CommitReceiptBody,
  signature:hex64
};
```

The connector signs:

```text
E("commit-receipt") || C(body)
```

Only the successful transaction creates it. Retain it, Approval, PlanBinding and the signed successor for the binding lifetime.

### Joining status

B durably retains endpoint keys, provisional pins, immutable offer context, verified TH and any locally confirmed SignedComparison. A request timeout does not cancel the session.

```ts
type JoinStatusBody = {
  extension:"trusted_add_code_v1",
  revision:6,
  binding:gateway,
  pair_id:hex16,
  offer_hash:hex32,
  transcript_hash:hex32|null,
  device_id:hex16,
  request_id:hex16
};

type JoinStatusRequest = {
  body:JoinStatusBody,
  signature:hex64
};
```

B signs:

```text
E("join-status") || C(body)
```

TH is null only before a verified saved challenge. Null never relaxes success verification.

The separate status channel accepts requests of at most 1 KiB. Verify against the **saved reserved endpoint key**, never a caller-supplied key.

Status cannot reserve, confirm, approve, prepare, commit, reopen or otherwise mutate enrollment.

The joining-status body is:

```ts
{
    request_id:hex16,
    offer_hash:hex32,
    transcript_hash:hex32|null,
    state:State,
    missing_survivors:uint,
    approval:Approval|null,
    plan_binding:PlanBinding|null,
    list:SignedList|null,
    receipt:CommitReceipt|null,
    terminal:TerminalReceipt|null
}
```

The separate relay status channel returns this body as the signed, padded HPKE
`add_code_status_result` defined in §19; it does not nest a bootstrap Envelope.
For a Pair response or the ordinarily admitted encrypted App
`trusted_add_join_status` operation, the same body is carried in the existing
connector-signed bootstrap Envelope with sealed plaintext
`{kind:"trusted_add_code_v1",revision:6,operation:"join_status",body}`.
Both wrappers seal exclusively to saved B and have their distinct, explicit
transport contexts; neither grants ordinary membership to bootstrap B.

No SAS or bearer secret is returned.

Responses authenticate with the pinned stable connector signing identity and encrypt to B’s saved key. Requests do not depend on the retired connector encryption key.

The relay’s terminal-grace route grants status access only. After grace, committed B may use ordinary device-key admission and the durable receipt store, subject to subsequent membership changes. A later-removed device is not promised ordinary admission.

### B’s mandatory local acceptance gate

B accepts pairing only after all of these verify:

- A durable **local** positive comparison exists for this exact operation.
- Its saved SignedComparison verifies under B’s own key and yields BCH.
- No durable local rejection/cancellation intent or replacement fence invalidates this consent generation. Check the saved operation/context and generation, including after restart and restored navigation; a network object cannot recreate or restore invalidated consent.
- Envelope, PlanBinding, Approval and receipt signatures verify.
- Request, OH, IH, SC, TH, BCH and AH correlate.
- Owner, connector, binding, pair, action and predecessor match the compared context.
- Approval references B’s exact confirmation and Device.
- PlanBinding references the same approval, comparison and predecessor.
- Receipt references that exact plan/PBH, approval and comparison.
- Complete chain and owner-signed immediate successor verify.
- B’s exact endpoint keys and false role appear.
- Receipt epoch and signed-list hash match that successor.

A receipt under provisional pins, even accompanied by valid-looking owner approval, cannot create B’s local comparison record.

The approved B-side explicit comparison is a local prerequisite even when all network signatures verify. Before opening content paths, atomically recheck the durable rejection/cancellation fence and consent generation while installing verified chain, result, authenticated pins and paired state. Serialize this transaction and subsequent content admission with rejection persistence. A commit-won receipt may be retained as historical evidence while the durable fence continues to block access; only explicit resolution can clear it. A crash cannot expose an agent from partially installed provisional state.

A similarly verifies the receipt against its saved approval and comparison before reporting completion.

Receipt validity is not current connectivity. Historical enrollment is not proof that later revocation never occurred. Ordinary current-membership and content-admission rules remain required.

Expiry does not invalidate proof of an earlier commit. Missing responses or receipts mean outcome unknown. Verified terminal results cannot regress to pending.

### Independent survivor evidence retrieval

An affected survivor is an endpoint in the saved predecessor list that the exact linked plan retains. B is not a survivor for this authorization.

Evidence retrieval is a distinct read-only channel. It remains usable when:

- A is unavailable.
- Bootstrap status grace has expired.
- The survivor has an unrecoverable App/management-stream gap.
- The survivor is no longer a current member but possesses its saved predecessor signing key.

Historical authorization grants only the exact saved evidence, never current membership, App admission or mutation.

```ts
type SurvivorEvidenceBody = {
  extension:"trusted_add_code_v1",
  revision:6,
  binding:gateway,
  pair_id:hex16,
  offer_hash:hex32,
  plan_id:hex16,
  plan_binding_hash:hex32,
  predecessor_epoch:positive,
  predecessor_hash:hex32,
  device_id:hex16,
  request_id:hex16,
  recipient:"predecessor"|"proposal"
};

type SurvivorEvidenceRequest = {
  body:SurvivorEvidenceBody,
  signature:hex64
};
```

The survivor signs:

```text
E("survivor-evidence-request") || C(body)
```

Maximum request/frame size: 2 KiB before signature verification.

Exact WSS request frame:

```ts
{
  type:"add_terminal_fetch",
  request:SurvivorEvidenceRequest
}
```

The mailbox routes it over a dedicated evidence-only path associated with the binding. This path cannot authorize publishing Apps or recovery mutations. Connector authorization remains mandatory even if mailbox admission succeeds.

The connector:

1. Loads the exact saved plan by binding and plan ID.
2. Requires exact pair, OH, PBH and predecessor epoch/hash.
3. Requires the device to be a saved affected survivor.
4. Verifies using its **saved predecessor signing key**.
5. Selects only an already saved encryption key:
   - `predecessor`: that survivor’s predecessor encryption key.
   - `proposal`: its accepted proposal encryption key for this exact plan.
6. Rejects unavailable proposal slots; it accepts no supplied replacement key.
7. Applies independent size, rate and verification bounds.

The proposed key slot allows a survivor retaining staged material to recover evidence without depending on a retired predecessor encryption key. It never changes authorization.

Response plaintext:

```ts
type SurvivorEvidenceResultBody = {
  extension:"trusted_add_code_v1",
  revision:6,
  request:SurvivorEvidenceBody,
  result:"pending"|"committed"|"noncommitted"|"unavailable",
  plan_binding:PlanBinding|null,
  list:SignedList|null,
  receipt:CommitReceipt|null,
  terminal:TerminalReceipt|null
};

type SurvivorEvidenceResult = {
  body:SurvivorEvidenceResultBody,
  signature:hex64
};
```

The connector signs:

```text
E("survivor-evidence-result") || C(body)
```

For `committed`, return PlanBinding, signed immediate successor and CommitReceipt. For `noncommitted`, return PlanBinding and TerminalReceipt. Pending or unavailable results carry no cleanup authority; their `plan_binding`, `list`, `receipt` and `terminal` fields are all null.

Unauthorized and unknown queries receive a generic unavailable outcome, subject to abuse bounds; they reveal no alternate plan or membership material.

HPKE-seal exclusively to the selected saved survivor key:

```text
info =
  E("survivor-evidence-response") ||
  SHA256(C(SurvivorEvidenceRequest))

aad = C(SurvivorEvidenceBody)
```

Canonical signed plaintext is at most 49,152 bytes. Encode a four-byte length prefix and zero padding to 65,536 bytes.

Outer response:

```ts
{
  type:"add_terminal_result",
  request_id:hex16,
  enc:hex32,
  ciphertext:string
}
```

Ciphertext includes the tag and uses lowercase hex. Maximum response wire size: 150,000 bytes.

The response cannot carry arbitrary arrays, content, actions, cursors or executable requests. It returns one exact plan outcome, not a list of plans.

The survivor verifies HPKE, both connector signatures, full request correlation, saved pins and PlanBinding. It then follows §15. Relay assertions, unknown plans, pending state and unavailable evidence cannot authorize cleanup.

This channel does not prepare plans, accept proposals, commit additions, advance streams, acknowledge old envelopes or alter application cursors. It leaves the frozen recovery mutation schema unchanged.

## 15. Cancellation, authoritative termination and survivor reconciliation

A cancels through the original authenticated cancellation handle. Bound B may send a signed, sealed `abort`:

```ts
type AbortBody = {
  extension:"trusted_add_code_v1",
  revision:6,
  pair_id:hex16,
  offer_hash:hex32,
  transcript_hash:hex32|null,
  reason:"user_cancelled"|"sas_mismatch"
};
```

B signs:

```text
E("abort") || C(body)
```

Verify against the saved reserved endpoint. TH is required once established and must match. A’s cancellation likewise records the authenticated fixed reason.

Before binding, local B cancellation cannot cancel A’s offer.

Expiry, authenticated cancellation, stale head and authenticated terminal proof failure invoke **one authoritative terminal-transition transaction**:

1. Check whether commit already won.
2. If committed, preserve keys and return the commit receipt.
3. Otherwise record terminal state and stable reason.
4. Retire every linked still-staging plan.
5. Remove a predecessor lock only if still owned by that plan.
6. Erase connector private keys staged exclusively for it.
7. Invalidate further prepare, proposal, confirmation, approval and commit.
8. Erase ticket secrets, pairing secret and plaintext invitation copies.
9. Persist terminal receipt, plan bindings and evidence authorization records.
10. Stage durable cleanup and result notifications.

Offer termination and linked-plan retirement cannot commit separately.

Unassociated invalid packets cannot terminate another operation. Terminal proof failure requires authenticated association with the reserved exchange.

```ts
type PlanRef = {
  plan_id:hex16,
  plan_binding_hash:hex32
};

type TerminalReceiptBody = {
  extension:"trusted_add_code_v1",
  revision:6,
  binding:gateway,
  pair_id:hex16,
  offer_hash:hex32,
  invitation_hash:hex32,
  transcript_hash:hex32|null,
  predecessor_epoch:positive,
  predecessor_hash:hex32,
  plans:PlanRef[],
  state:"cancelled"|"expired"|"stale"|"failed",
  reason:string
};

type TerminalReceipt = {
  body:TerminalReceiptBody,
  signature:hex64
};
```

`plans` contains zero entries before preparation or the one linked plan afterward. Entries are canonically sorted by plan ID.

`reason` uses the fixed protocol-code allowlist `user_cancelled`, `sas_mismatch`, `pair_expired`, `stale_epoch`, `invalid_proof`. Cancellation uses the first two; expiry, stale predecessor and authenticated terminal proof failure use the remaining respective codes. Arbitrary text is prohibited. Adding a reason requires a reviewed extension change.

Connector signature:

```text
E("terminal-receipt") || C(body)
```

A terminal receipt proves authoritative noncommit for that operation. It cannot coexist with its committed winner.

### Survivor cleanup on noncommit

A survivor requires either a verified notification or §14 evidence response carrying the same authoritative receipt.

Before deleting staged material, it verifies:

- Stable pinned connector signature.
- Exact binding, pair, OH and saved IH/TH.
- Exact predecessor epoch/hash.
- Exact plan ID and PBH in the terminal receipt.
- Saved PlanBinding signature and correlation.
- Its local proposal’s binding, plan, previous hash and next epoch.
- That the key remains staged for that operation, rather than active or required by an installed committed successor.

Deletion is an atomic local compare-and-set transaction:

1. Recheck the exact staged-key association.
2. Persist verified evidence or its durable validated reference.
3. Mark that staging generation terminal.
4. Remove only its unactivated staged private key and obsolete staging metadata.
5. Preserve active keys, other plans, pins and stream state.

A crash before the transaction leaves staging intact. A crash after it leaves durable terminal evidence and no abandoned stage. If physical deletion needs a separate keystore operation, persist a deletion journal first and replay it idempotently; never reuse the stage while deletion is incomplete.

Only then may a fresh otherwise authorized plan stage new keys.

### Survivor reconciliation on commit

For committed evidence, verify the receipt, PlanBinding, predecessor and owner-signed immediate successor. The survivor’s successor key must exactly match its saved proposal.

Persist committed evidence and promote the required staged key through the existing crash-safe activation transaction. Preserve it until activation has completed. Cleanup cannot erase it because local offer time expired.

If a later verified successor already superseded that key, reconcile through the verified membership chain. Never roll back pins or reinstall historical authority solely from an old receipt.

A committed historical receipt does not authorize current sends or skip a missing App prefix. Existing membership/stream recovery remains required.

### Client rejection reconciliation

On restart, navigation or restored state, load the durable rejection/cancellation
intent for the exact operation/context and invalidated consent generation before
processing saved positive consent or new receipts. Finish any journaled fence
transaction first. Never replace it with a network-restored confirmation.

Reconcile the remote outcome using authenticated status/evidence. Noncommit
retires the operation; a commit-won receipt preserves required committed keys and
historical evidence but MUST preserve the durable local fence and content block.
Only explicit resolution may clear the fence. A timeout or missing abort delivery
leaves rejection pending and access blocked. Receipt installation and content
admission use the same serialized fence checks as §12 and §14.

### Uncertainty and retention

A local timeout, relay error, quota response, pending response or missing record is insufficient for deletion.

Preserve potentially required staged keys while outcome remains unknown. Do not resolve uncertainty by replacing their plan association.

Connector receipts, signed lists, plan bindings, predecessor authorization snapshots and accepted public proposals remain available for the binding lifetime. They contain no staged private keys.

Startup sweeps use the same authoritative transaction; they do not merely erase pairing bearer state.

A deletes only its exact rendezvous record:

```ts
{
  type:"add_code_delete",
  locator:string,
  record_hash:hex32
}
```

Only its original publisher or authenticated connector for the binding may delete it. Retries are idempotent; neighboring records remain intact. Relay deletion is cleanup, not cancellation authority.

Client cleanup erases code secrets, derived keys, ticket plaintext, QR bearer material and abandoned invitation copies. Preserve comparison/approval reconciliation records while needed to resolve an unknown outcome, along with committed endpoint keys.

Overwrite temporary buffers where supported. Managed-runtime cleanup does not prove forensic zeroization. Qualification must cover backups, journals, persistent copies and HPKE ephemeral keys.

## 16. Diagnostics, privacy and security claims

Allowlisted diagnostics contain only content-free local operation identifiers, fixed states/codes, counts and durations.

Never log or export:

- Codes, fragments or checksums.
- SAS values or hashes of codes/SAS.
- Plaintext tickets, invitations or QR secrets.
- Proof, comparison, approval, receipt or packet bodies.
- Private keys.
- Arbitrary URLs, user content or secret-bearing exception text.

Protocol hashes required for correlation are not automatically diagnostic fields. Use local operation identifiers in logs instead.

Apply exclusions across HTTP/WSS middleware, exceptions, Sentry, analytics, state dumps and support exports. Disable body logging on rendezvous, ticket, status and survivor-evidence endpoints.

Record fixed comparison state, derivation duration, candidate count, failure stage, terminal outcome, evidence-retrieval outcome and reconciliation state without secret-derived verifiers.

Every visible error, rejection and timeout has a matching structured event and diagnostic assertion. Timeout is unknown whenever a mutation may have completed.

Codes and SAS never trigger automatic clipboard writes. Disable text learning, suggestions and secret-bearing input analytics. Explicit copy behavior requires approved clipboard/privacy design and cannot promise clipboard-history erasure.

Security properties and limits:

- The code contains **65 random secret bits**. HKDF adds neither entropy nor memory-hard stretching.
- Independent 128-bit salts prevent direct reuse of previously derived record-key tables across genuine offers.
- Every captured record remains an offline guessing oracle indefinitely.
- Quotas constrain requests, not offline guesses.
- Ticket splitting keeps owner/connector identities and QR secret out of the crackable ticket plaintext.
- Late cracking reveals historical ticket plaintext, including ticket ID, dead authentication key, bootstrap public key and correlations.
- The relay separately observes publisher/binding associations, routes, IPs, timing, sizes and retries.
- Captured invitation responses remain encrypted to B’s independent key, subject to erasure and retention assumptions.
- Live theft before reservation can reveal the invitation, reserve E and deny service.
- A thief who redeemed while live retains the learned invitation; expiry cannot retract it.
- **A recovered code also permits constructing code-encrypted counterfeit tickets and offers.** Genuine-ticket expiry does not authenticate a replacement offer’s root or deadline.
- B cannot authenticate the genuine offer’s original deadline from the typed code alone.
- The approved product contract requires B’s explicit comparison first; display-only B is insufficient after code disclosure. B’s comparison against intended A authenticates the accepted context. A’s comparison and owner approval separately authorize genuine membership.
- Both local acceptance and genuine membership must survive complete code disclosure.
- A substituted root’s signatures are internally valid signatures, not independent proof of intended A.
- Readiness, successful ticket decryption and valid-looking receipts cannot replace either human confirmation.
- The relay can suppress, reorder, replay and falsify transport outcomes. Availability and immediate delivery of rejection cannot be guaranteed.
- A historical receipt proves historical enrollment, not current connectivity or absence of later revocation.
- Compromise of a genuinely authenticated owner or plaintext connector endpoint remains outside this protection. A counterfeit endpoint before authentication must not be described as an already trusted compromised endpoint.
- No historical keys, owner authority, account-recovery authority or plaintext fallback are granted.

For a genuine expired or terminated offer, later code recovery cannot redeem it, release another invitation response, decrypt B’s recorded HPKE response, recover B’s private keys or reopen membership. That claim is scoped to the genuine offer; it does **not** claim that the recovered code has lost all impersonation or correlation value.

## 17. Required conformance and qualification cases

Shared TypeScript/Dart vectors and implementation tests MUST cover the following.

**Encoding, KDF and rendezvous**

- Exact 2/13/1 boundaries, alphabet, normalization and checksum.
- Sixteen canonical symbols; rejection of earlier lengths and revisions.
- Revision-6 domains and RFC 5869 extract/expand with 32-byte output.
- Independent salts, deterministic context and cross-language agreement.
- Fresh salt per new offer; byte-identical exact retries.
- Salt, origin, locator, revision, AAD, nonce and padding tampering.
- Rejection of supplied algorithms/work factors and downgrade attempts.
- Four sequential independent derivations.
- Zero, one and multiple valid records.
- Bucket bounds, duplicate IDs, overflow, eight-attempt bound and no truncation.
- Lost publication/fetch responses without consumption or parallel replacement.

**Ticket confidentiality and reservation**

- HMACs, signatures, HPKE contexts and all correlations.
- Invalid requests cannot reserve or terminate.
- Two valid redeemers race; exactly one reservation wins.
- Exact saved-packet retry after response loss.
- Crashes around reservation, response persistence and erasure.
- No invitation or stable owner/connector identity in ticket plaintext.
- Recorded request/response confidentiality after code recovery.
- Exclusion of ticket and ephemeral private keys from recoverable backups.

**Commitment and transcript**

- Connector nonce fixed before offer issuance.
- B nonce generated/disclosed only after saved offer and chain verification.
- No B pairing nonce in ticket or chain traffic.
- Independent SC verification by A and B.
- Tampering with every committed input, reveal, OH and IH.
- Stable nonces, hello and challenge across retry/restart.
- Changed hello cannot select a new nonce.
- Fake-connector post-hello grinding and reverse E-nonce ordering.
- Genuine forwarding authenticates the exact B Device.
- Both role proofs and signatures independently verified by A.

**Dual comparison and acceptance**

- Locally derived full twelve-digit SAS on both devices.
- No supplied SAS or static invitation-hash substitute.
- No readiness before actual presentation.
- B confirmation is distinct from readiness.
- B confirms first; A cannot approve beforehand.
- A does not automatically submit an earlier tap when B confirmation arrives.
- B’s confirmation signature and all immutable fields.
- A approval binds exact BCH; receipt binds BCH and AH.
- Stale callbacks, context replacement, navigation and asynchronous races.
- No automatic or reused comparison consent.
- Crashes before and after each durable confirmation.
- Fresh comparison required when consent was not durably saved.
- B cannot install or release content from network-restored consent.
- Receipt before B confirmation cannot produce paired state or content access.
- Delayed valid receipt requires the matching prior local confirmation.
- Expiry disables new consent; no retroactive confirmation.
- Local rejection blocks late success, including a commit-won response.
- Crash after rejection/cancellation persistence, before abort delivery, and
  before delayed receipt installation: restart preserves the fence and the
  invalidated generation, even when an older positive confirmation survives.
- Rejection versus receipt installation/content admission serializes locally;
  navigation and restored state cannot resurrect consent. Test uncertain fence
  persistence and deletion-journal recovery with fail-closed admission.
- Commit-won reconciliation retains historical evidence and required keys while
  preserving the fence; only explicit resolution can clear it.
- Negative comparison on either side terminates the honest precommit operation and eventually yields the same terminal receipt to both sides.
- Withheld rejection/status remains unresolved and locally blocked.
- Negative comparison versus commit follows one durable winner.

**Required counterfeit-agent regression**

1. Genuine A creates an offer but never approves.
2. The attacker learns the code and substitutes a correctly encrypted counterfeit ticket.
3. The attacker supplies an internally valid counterfeit owner root, chain, complete commitment, correctly ordered nonce reveal, challenge and proofs.
4. B displays the counterfeit session SAS.
5. The attacker supplies otherwise valid-looking approval, immediate successor and commit receipt, including B’s exact keys.
6. B has not positively compared against intended A’s trusted display.
7. **B remains unpaired. No agent is installed or exposed; no prompt, attachment, action, synchronization content or content key is released.**
8. A mismatch or absence of intended A’s comparison display cannot be bypassed by the supplied material.

Also test counterfeit material after genuine expiry with fresh fake timestamps. Genuine-ticket expiry alone must not authenticate it.

**Membership, cleanup and truthful outcomes**

- Wrong owner, requester, role, Device, TH, BCH, AH or predecessor.
- Offline A, B, connector and survivors.
- Expiry after staging retires plan, releases lock and allows a fresh authorized attempt.
- Equivalent cancellation, stale-head and authenticated proof-failure cleanup.
- Prepare/staging races against termination.
- Cleanup cannot release another plan’s lock.
- Commit versus every terminal transition has one durable winner.
- Winning commit preserves connector and survivor installation keys.
- Lost commit result, expiry and connector encryption rotation.
- Receipt recovery without bearer secrets or active pairing state.
- Historical commit distinguished from current membership/connectivity.
- Unknown outcomes remain unknown.
- Monotonic deadlines, suspend/resume, wall-clock rollback and uncertain restart.
- Future issuance boundaries at 60,000 and 60,001 ms.

**Survivor evidence and crash-safe reconciliation**

- Survivor saves PlanBinding and private proposal before publication.
- Missed terminal notification, bootstrap grace elapsed and unrecoverable management-stream gap.
- Survivor independently retrieves exact noncommit evidence, crash-safely erases only abandoned staging and can stage a fresh otherwise authorized plan.
- Same scenario with committed winner: retrieve exact successor/receipt and preserve or activate the required private key.
- Historical authorization works without requester or current-member admission.
- Non-survivors, B, forged signatures and caller-supplied keys are rejected.
- Exact binding, plan, PBH, pair, OH and predecessor matching.
- Receipt for another plan on the same predecessor cannot delete staging.
- Another predecessor or pair cannot substitute.
- Predecessor and accepted-proposal recipient slots.
- No proposal-key slot when no matching proposal was accepted.
- Pending/unavailable responses never authorize deletion.
- Request/response size, quota, padding and malformed-packet bounds.
- No dependency on ordered App streams.
- No stream advancement, ACK, action execution or addition through frozen recovery.
- Crashes before/after evidence persistence, key promotion and key deletion.
- Idempotent deletion-journal recovery.
- Active or superseded committed keys cannot be mistaken for abandoned staging.
- Storage exhaustion cannot discard required receipts or split terminal cleanup.

**Privacy and release qualification**

- Secret/content canaries across logs, exceptions, telemetry and exports.
- No accidental code/SAS hash verifiers.
- Retention for every new relay store.
- Submission-level failure accounting.
- Responsive UI, bounded memory, cancellation fences and one derivation in flight.
- Physical low-end Android release/AOT measurements: cold, repeated, four-candidate, memory pressure, thermal conditions and lifecycle recovery.
- ≤1-second normal and ≤3-second full-bucket automated-path targets.
- Approved visual/interaction specification and reviewed goldens.
- Independent security acceptance before release.

## 18. Retained integration requirements

Implementation prerequisites remain:

- Implement the approved B-side explicit comparison: B confirms first; A then compares and approves. A display-only B interaction does not meet this contract.
- Persist rejection/cancellation intent and consent-generation fences across restart, navigation and receipt reconciliation as required in §12, §14 and §15.

- A’s Add gating checks verified membership, current admin role, owner-root match, owner signer, negotiated revision and conflicting work.
- A uses the existing agent-management Devices route.
- B uses the shared join flow from onboarding, the agent picker with existing agents and Hermes management.
- Request deadlines trigger reconnect/reconciliation, not implicit session cancellation.
- Receipt acceptance/recovery cannot depend on unexpired active pairing state.
- Hosted result retention cannot be restricted to the original pairing window.
- Preserve and qualify the separately owned relay clock-skew fix.
- Preserve Pair-route limits and explicit unsupported long-chain cases.
- Preserve the restrictive add-free recovery mutation schema.
- The survivor evidence channel returns historical terminal facts only.
- Opus owns layouts, final copy, placement, components and goldens.
- Delivery requires cross-language vectors, targeted regressions, diagnostic assertions, applicable architecture checks and the required PR gate.

## Exact UI states

These are state contracts only; they prescribe no layout or final copy.

| A state | Required condition |
|---|---|
| `creating_offer` | Owner-proved offer/publication pending |
| `code_available` | Exact record publication acknowledged |
| `waiting_for_joiner` | No verified complete proof/readiness |
| `comparing_waiting_for_b` | Local SAS presented; B confirmation absent; approval disabled |
| `comparing_approval_available` | Exact B confirmation verified; A comparison/approval available |
| `approval_submission_unknown` | Local approval durable; acceptance unresolved |
| `staging` | Both confirmations accepted; survivor rotation pending |
| `verifying_commit` | Result received; receipt/successor verification pending |
| `paired` | Exact committed result verified and installed |
| `rejection_pending` | Durable local rejection fence saved; remote result unresolved |
| `cancelled` / `expired` / `stale` / `failed` | Corresponding authenticated terminal evidence verified |
| `outcome_unknown` | Mutation may have completed; evidence unavailable |
| `rejected_commit_won` | Durable local rejection fence saved; verified commit won first; local access blocked |
| `upgrade_required` | Revision-6 capability absent |
| `invalid_or_unavailable` / `protocol_conflict` / `limit_exceeded` | Corresponding verified local validation outcome |

| B state | Required condition |
|---|---|
| `entering_code` | No active submission |
| `fetching_records` | Bounded locator fetch pending |
| `opening_records` | Sequential record derivation/authentication |
| `redeeming_ticket` | Exact saved ticket request pending |
| `verifying_invitation_chain` | Provisional context and full chain verification |
| `verifying_challenge` | Commitment/proof verification pending |
| `comparing` | Local SAS actually presented; explicit comparison available |
| `confirmation_submission_unknown` | Local comparison durable; connector acceptance unresolved |
| `waiting_for_a` | B confirmed; A approval/commit not established |
| `staging` | Accepted owner approval known; commit pending |
| `verifying_commit` | Candidate receipt/successor verification pending; content blocked |
| `paired` | Local comparison and complete acceptance gate verified atomically |
| `rejection_pending` | Durable local rejection fence saved; content blocked; cancellation unresolved |
| `cancelled` / `expired` / `stale` / `failed` | Corresponding authenticated terminal evidence verified |
| `outcome_unknown` | Commit may have occurred; no sufficient evidence |
| `rejected_commit_won` | Durable local rejection fence saved; historical commit verified; content blocked |
| `upgrade_required` | Revision unsupported |
| `invalid_or_unavailable` / `protocol_conflict` / `limit_exceeded` | Corresponding validation outcome |

Network-reported states cannot bypass the local gates. In particular, remote `committed` does not directly imply B’s `paired`.



## 19. Relay transport (revision 6)

**2026-11-10 transport amendment:** The binding read WebSocket transport was removed; it was never implemented by any client. Binding reads use the HTTP status and terminal routes. Ordinary member WebSockets are unchanged.


### Encoding and endpoints

All request objects and WSS frames use UCJ-1 canonical UTF-8 JSON. Unknown or missing fields are rejected. `hexN` is exactly N bytes of lowercase hex. Integers are nonnegative safe integers, and `positive` is at least one. `Device` is the frozen exact `{id:hex16,key_id:hex16,sign_key:hex32,enc_key:hex32,admin:boolean}` object. `gateway` matches `gw-[A-Za-z0-9_-]{1,80}`. HTTP response objects use JSON; signatures always cover their prescribed canonical bytes.

All paths require HTTPS (WSS for upgrades). POST responses carry `Cache-Control: no-store`. HTTP failures have `{error:string}`; WSS failures have `{type:"error",code:string}`. Neither errors nor missing responses prove noncommit. No response contains SAS strings, bearer secrets, private keys, application content or executable actions outside the endpoint-encrypted protocol objects.

The extension is dormant unless `TRUSTED_ADD_CODE_ENABLED` is exactly `"true"`. With the flag off, the paths and frames below return `not_found` before extension storage/quota/session access. Previously admitted data still expires through normal cleanup.

| Path | Request and admission | Response |
|---|---|---|
| POST `/e2e/v6/add-code/fetch` | `{locator:string}`, at most 128 bytes; public IP quotas plus optional verified account bearer quotas | `{records:RendezvousRecord[]}`; one through four records, aggregate canonical record bytes at most 160 KiB |
| POST `/e2e/v6/add-code/ticket` | `TicketPacket`, at most 10 KiB; public, bounded ciphertext submission | `{pending:true}` or `{packet:TicketPacket}` containing the cached B-sealed result |
| POST `/e2e/v6/add-code/status?binding=<gateway>` | Exact `add_code_join_status` frame below, at most 1,024 bytes including wrapper; signed saved-B proof | Exact pending/status-result frame below |
| POST `/e2e/v6/add-code/terminal?binding=<gateway>` | Exact `add_terminal_fetch` frame below, at most 2,048 bytes including wrapper; signed saved-predecessor proof | Exact pending/terminal-result frame below |
| GET `/e2e/v1?binding=<gateway>&endpoint=<hex16>` with `Upgrade: websocket` | Existing challenge/proof member admission | Carries the authenticated member frames below; all existing frozen admission rules remain applicable |

The binding-local HTTP read paths require exactly one `binding` query parameter and no other query keys. The two origin-scoped public POST paths accept no query. Public reads do not use a bearer token as a substitute for their signed request. Each binding permits at most 64 mailbox sockets overall, independently of the existing Pair-route packet/byte budget.

### Rendezvous and ticket objects and frames

```ts
type RecordHeader = {
  extension:"trusted_add_code_v1", revision:6, origin:string,
  locator:string, record_id:hex16, record_salt:hex16,
  issued:uint, expires:uint
};
type RendezvousRecord = {
  header:RecordHeader, nonce:hex12, ciphertext:string
};
type TicketRouteHeader = {
  extension:"trusted_add_code_v1", revision:6, origin:string,
  ticket_id:hex16, request_id:hex16
};
type TicketPacket = {
  header:TicketRouteHeader, enc:hex32, ciphertext:string
};
```

`origin` is the exact request/session HTTPS origin, without path, credentials, query or fragment. `locator` is exactly two characters from `ABCDEFGHJKLMNPQRSTUVWXYZ23456789`. `expires > issued` and `expires-issued <= 600000`. New live publication/registration requires `now < expires`, and issuance more than 60,000 ms ahead is `clock_skew`. No operation changes the original expiry.

Rendezvous ciphertext is exactly 16,400 bytes encoded as hex, including its tag; canonical record size is at most 40 KiB. Ticket request ciphertext is exactly 4,112 bytes encoded as hex; canonical packet size is at most 10 KiB. Ticket result ciphertext is exactly 32,784 bytes encoded as hex; canonical result packet size is at most 80 KiB. HPKE/MAC/plaintext rules remain those of the ticket section.

Authenticated member request → response frames are:

```ts
// Connector only: register immutable public header before A publishes.
{type:"add_code_ticket_register",ticket_id:hex16,header:RecordHeader}
{type:"add_code_ticket_registered",ticket_id:hex16}

// Current admin only: publish precisely the registered header's ciphertext.
{type:"add_code_put",record:RendezvousRecord}
{type:"add_code_stored",locator:string,record_hash:hex32}

// Exact publisher, or that binding's connector; never cancels the offer.
{type:"add_code_delete",locator:string,record_hash:hex32}
{type:"add_code_deleted",locator:string,record_hash:hex32}

// Connector only: bounded durable ticket inbox, without consuming requests.
{type:"add_code_ticket_poll",ticket_id:hex16}
{type:"add_code_ticket_packets",ticket_id:hex16,
 packets:{packet_hash:hex32,packet:TicketPacket}[]}

// Connector only: selects the one accepted request's B-sealed response.
{type:"add_code_ticket_result",packet_hash:hex32,packet:TicketPacket}
{type:"add_code_ticket_result_stored",ticket_id:hex16}

// Connector only: retire ticket/record ciphertext without deleting receipts.
{type:"add_code_ticket_close",ticket_id:hex16}
{type:"add_code_ticket_closed",ticket_id:hex16}
```

`record_hash = SHA256(C(RendezvousRecord))`; `packet_hash = SHA256(C(TicketPacket request))`. Ticket results must match the queued request's ticket/request IDs. Exact live registration, publication and result retries are idempotent. Changed accepted bytes are `idempotency_conflict`; a different request after ticket selection is `pair_used`. Exact ticket POST retries return only that request's cached sealed response, count against attempt budgets, and never create a new invitation response after closure/expiry. Poll returns at most 30 packets. Public advertisement deletion removes only that record; authenticated connector closure removes record, ticket inbox and cached invitation ciphertext.

### Status and historical authorization registration

The connector registers status immediately after durably reserving B and before relying on the separate status channel. Registration is an authenticated member frame, never a bootstrap request:

```ts
type StatusRoute = {
  pair_id:hex16, offer_hash:hex32, issued:uint, expires:uint,
  requester:Device, joiner:Device, transcript_hash:hex32|null
};
{type:"add_code_status_register",route:StatusRoute}
{type:"add_code_status_registered",pair_id:hex16}
```

Only the current connector can register. Initial requester must equal a complete current admin Device; joiner must be a distinct nonmember Device with `admin:false`. Its original offer lifetime must still be live, with the same 600,000 ms lifetime / 60,000 ms future issuance bounds. Once saved, all route fields are immutable except the one-way `transcript_hash:null` to fixed hash transition. Exact retries retain the original expiry; conflicting fields are `idempotency_conflict`.

After durable plan preparation and before staging connector keys, the connector registers the public authorization snapshot for exactly that plan:

```ts
type EvidenceRoute = {
  plan_id:hex16, pair_id:hex16, offer_hash:hex32,
  plan_binding_hash:hex32,
  predecessor_epoch:positive, predecessor_hash:hex32,
  survivors:{device:Device,proposal_key:hex32|null}[]
};
{type:"add_code_plan_register",route:EvidenceRoute}
{type:"add_code_plan_registered",plan_id:hex16}
```

Initial registration requires the matching live status route, exact current predecessor epoch/list hash, and the complete sorted predecessor device list (one through 32 Devices). B is excluded. Only one plan can be associated with the pair. Every identity, role and correlation is immutable. A survivor's `proposal_key` may change only from null to its exact accepted proposal's saved encryption key; a nonnull key cannot change or disappear. The connector must register only proposals it has already durably accepted for that exact plan. Exact retries/proposal-slot additions remain possible after expiry. The snapshot and its original status routing association are retained for the binding lifetime, independently of bootstrap rows, ordinary App streams and current membership.

This frame publishes only public routing authorization. It cannot replace authenticated plan preparation, PlanBinding verification, dual consent, proposal acceptance or connector receipt storage.

### Read-only status requests

A's authenticated current endpoint sends:

```ts
{type:"add_code_status_fetch",pair_id:hex16,offer_hash:hex32,request_id:hex16}
```

Only the original requester may retrieve A's result. Normal member admission is rechecked on every request. Committed B may use the same member frame for its own status after ordinary member admission. Beyond bootstrap grace this member frame resolves the saved lifetime plan association; it never reopens bootstrap access or admits a removed endpoint. The original encrypted App operation `trusted_add_status` also remains available under its existing connector authorization.

B's separate signed status channel sends:

```ts
{type:"add_code_join_status",request:{
  body:{
    extension:"trusted_add_code_v1",revision:6,binding:gateway,
    pair_id:hex16,offer_hash:hex32,transcript_hash:hex32|null,
    device_id:hex16,request_id:hex16
  },
  signature:hex64
}}
```

Signature input is `E("join-status") || C(body)`. Verification uses the saved reserved B signing key, never a request-supplied key. Binding, pair, OH and B ID must match; a nonnull TH must equal the saved TH. Null is permitted only before B has verified/saved the challenge and never weakens B's receipt-acceptance gate. The connector must enforce this local-protocol correlation again.

The bootstrap route remains usable after original offer expiry strictly until `expires+600000`; it grants status access only. It does not reserve, confirm, approve, prepare, commit, cancel, extend or reopen enrollment.

### Survivor requests

The dedicated HTTP channel accepts exactly:

```ts
{type:"add_terminal_fetch",request:{
  body:{
    extension:"trusted_add_code_v1",revision:6,binding:gateway,
    pair_id:hex16,offer_hash:hex32,plan_id:hex16,
    plan_binding_hash:hex32,
    predecessor_epoch:positive,predecessor_hash:hex32,
    device_id:hex16,request_id:hex16,
    recipient:"predecessor"|"proposal"
  },
  signature:hex64
}}
```

Signature input is `E("survivor-evidence-request") || C(body)`. Relay admission requires the exact saved plan/pair/OH/PBH/predecessor epoch/hash and saved affected survivor, verifying its saved predecessor signing key. Proposal selection requires the exact plan's already saved nonnull proposal slot. Request-supplied replacement keys are rejected. Unknown plans, non-survivors, B, invalid signatures and well-formed mismatched correlations all receive generic `unavailable`, without alternate plan/membership material. These requests consume abuse/verification budgets even when refused; authenticated endpoint/plan budgets are charged only after saved-key signature verification. The connector repeats every authorization and selected-key check before sealing the response. Historical admission grants only evidence access, never current membership or mutation.

### Connector read inbox and sealed results

Only the authenticated current connector polls or supplies results:

```ts
{type:"add_code_read_poll",limit:uint} // 1..8
{type:"add_code_read_requests",requests:{
  kind:"a_status"|"join_status"|"member_status"|"terminal",
  endpoint:hex16,
  request:object // the exact originating frame, as defined above
}[]}

{type:"add_code_read_result",request_id:hex16,response:ReadResult}
{type:"add_code_read_result_stored",request_id:hex16}

type ReadPending = {type:"add_code_read_pending",request_id:hex16};
type ReadResult = {
  type:"add_code_status_result"|"add_terminal_result",
  request_id:hex16,enc:hex32,ciphertext:string
};
```

`a_status` identifies an authenticated original-requester request; `member_status` identifies ordinarily admitted B; both carry the exact `add_code_status_fetch` frame. `join_status` and `terminal` carry their exact signed request frames. The connector must correlate the saved requester, reserved B, or affected survivor with the exact durable operation; no poll entry grants enrollment authority.

`add_code_status_result` carries `{body,signature:hex64}`, where `body` is A’s authenticated status view or §14’s joining status as appropriate. The signature covers `E("status-result") || C(body)`. For the exact originating request frame `F`, HPKE info is `E("status-response") || SHA256(C(F))` and AAD is `C(F)`. Status plaintext includes its protocol correlation fields; the request ID is additionally authenticated by the HPKE context. Bootstrap `join_status` is HPKE-sealed exclusively to saved reserved B. Ordinarily admitted A/B status is sealed exclusively to that authorized endpoint's connector-saved current encryption key; it accepts no caller-supplied replacement key. `add_terminal_result` carries §14's exact signed SurvivorEvidenceResult and uses its prescribed HPKE info/AAD and saved selected encryption key. All result packets contain a four-byte plaintext length prefix and zero padding to 65,536 bytes before sealing; ciphertext is exactly 65,552 bytes including tag, encoded as lowercase hex. Outer result wire size is at most 150,000 bytes. The connector's wrapping member frame is at most 160,000 bytes. Relay code enforces only the outer shape, bounds, type, request correlation and authenticated connector submission; endpoints enforce all signatures, plaintext schemas, HPKE context and receipt semantics.

Poll is non-consuming and returns at most eight requests. The connector submits one sealed response per exact queued request ID. Exact response retries are idempotent; changed response bytes are `idempotency_conflict`. The HTTP client resends its exact request to retrieve the response; there is no unsolicited result push or delivery acknowledgement. A pending transport result reports only queue state, not the connector's operation state. A fresh request ID obtains a fresh status observation. Unavailable/pending transport outcomes never authorize cleanup or prove noncommit; clients must not regress verified terminal results to pending.

Each request plus cached response expires 60,000 ms after initial queue admission, capped by original expiry plus ten minutes for bootstrap requests. Retrying, polling or publishing a response does not renew that deadline. A lost response can be retrieved by exact request retry within this cache interval, including after reconnection/DO eviction. After queue expiry, the caller can re-query within its applicable authorization window; a newly queued request remains read-only. No request/response cache is durable receipt storage.

### Independent bounds and retention

| Scope | Sliding budget / capacity |
|---|---|
| Live rendezvous/ticket slots | 2/binding; 8/account when present; 4 published records/locator |
| Ticket/record creation | 20/account/day, or 20/authenticated endpoint signing principal/day without an account; 60/publication IP/hour |
| Locator fetch | 120/minute and 600/ten minutes |
| Public fetch by IP/account | 30/minute and 300/hour, each independently |
| Ticket POST | 6/ticket/minute and 30/original ticket lifetime; 30/IP/minute and 300/IP/hour |
| Origin member work | 120/binding/minute and 600/binding/hour; 240/IP/minute and 1,200/IP/hour (record deletion/connector close bypass these work charges) |
| Origin cleanup retry/abuse work | Separate 120/binding/minute and 600/binding/hour; 240/IP/minute and 1,200/IP/hour. Each admitted route reserves its first authorized record deletion and ticket closure independently of these budgets. Completed cleanup retries consume these budgets but do not sweep or rewrite route/ciphertext state. |
| Ticket poll | 60/binding/minute, in addition to member-work bounds |
| Status reads, A/B combined | 64/pair/ten minutes |
| Dedicated signed read verification, including valid-shaped misses and invalid signatures | 30/IP/minute; 120/binding/minute and 600/binding/ten minutes |
| Survivor evidence | 6/authenticated endpoint/minute, 64/authorized plan/ten minutes; one pending request/endpoint across plans; exact retries count against budgets |
| Binding-local connector/member read work | 120/binding/minute and 600/binding/ten minutes; 240/IP/minute and 1,200/IP/ten minutes |
| Binding-local transport storage | 64 bootstrap status rows; 64 queued/cached read jobs; 2,048 quota rows; 4,096 lifetime plan authorization snapshots |
| Lifetime evidence capacity reservation | Initial status admission requires saved-plan count plus bootstrap-status-row count below 4,096; no historical snapshot is evicted to admit work |
| Origin coordination storage | 3,840 live slots admission ceiling, 8,192 route rows, 8,192 quota rows, 8,192 revocation rows |
| Reserved origin cleanup storage | Separate 8,192 cleanup quota rows; at most one direct record-deletion index per route, retained only through the route's original expiry plus ten minutes |
| Binding origin bookkeeping | At most eight origin associations |

Status and evidence verification also pass the existing Worker pre-auth ingress abuse gate (120 requests/IP/minute). Malformed/oversized HTTP traffic consumes that ingress budget; per-binding signed-read budgets apply once the bounded body has decoded and reached the read verifier. Invalid/unauthorized requests never terminate an operation. Quota metadata stores bounded timestamp windows durably; recreation or backward clock movement does not grant a fresh window.

Record/ticket ciphertext expires at the original offer expiry or earlier authenticated removal/closure. Origin retry/route metadata is retained at most through original expiry plus ten minutes. Binding-deletion revocation fences last 660,000 ms; if the 8,192-row fence capacity is exhausted, new origin admission pauses conservatively for that same interval. Binding bootstrap status rows also expire at that exact grace deadline. Read queue/ciphertext caches have the shorter fixed 60-second deadline described above. Normal mailbox alarms physically drain expired rows in bounded batches; every serving read checks its logical deadline even before physical deletion. Binding deletion immediately revokes access and bounded cleanup drains the rows.

Survivor snapshots and public plan/status associations have no TTL and survive bootstrap grace, App gaps, removal from the current membership list, and ordinary endpoint-key encryption rotations. Connector commit/terminal receipts, signed lists, PlanBinding, predecessor authorization and accepted proposals must separately be durably retained for the binding lifetime, with reserved capacity before plan admission; they are not placed in plaintext relay storage. Admission exhaustion fails safely. Binding deletion ends availability. A missing/destroyed store or offline connector produces unavailable/unknown evidence, never a synthetic terminal receipt.

### Errors

| Code | HTTP status | Meaning |
|---|---:|---|
| `not_found` | 404 | Flag off or unknown extension route |
| `unavailable` | 404 | Unknown/expired/closed route or request; generic unauthorized/mismatched evidence/status query; unavailable saved key slot |
| `invalid_shape` | 400 | Nonexact object, invalid field format/type/size, method/query mismatch or incorrect result/request type |
| `invalid_encoding` | 400 | Noncanonical JSON, invalid UTF-8, or unsupported WSS binary message (hex-field format failures use `invalid_shape`) |
| `unsupported_version` | 400 | Extension/revision mismatch |
| `clock_skew` | 400 | Round-1 header issuance exceeds allowed future skew |
| `pair_expired` | 400 | Invalid/expired original lifetime or late initial plan registration; new status registration also rejects excessive future issuance with this code |
| `forbidden` | 403 | Wrong member role/owner |
| `unauthenticated` | 401 | Existing member/session admission has expired or been revoked |
| `idempotency_conflict` | 409 | Immutable route, plan, request or cached response bytes changed within retention |
| `pair_used` | 409 | Different packet after accepted ticket; revoked origin binding; closed ticket registration retry; initial status joiner already a member |
| `locator_capacity` | 409 | Four published records already occupy locator |
| `request_in_flight` | 409 | Another evidence request remains pending for that historical endpoint |
| `quota_exceeded` | 429 | Any extension work/storage budget exhausted |
| `limit_exceeded` | 400 or 413 | Explicit byte/count/depth limit exceeded (HTTP/body/frame byte limits use 413; some canonicalization/count limits use 400) |
| `unknown_operation` | 400 | Unsupported extension frame/operation |
| `temporarily_unavailable` | 503 | Serving disabled by operations mode or unexpected relay/storage failure |

Existing ingress/account/member authentication errors may also be returned at their admission boundary (`rate_limited`/other existing abuse responses, optional bearer verifier errors, and frozen transport-auth errors). WSS errors use the same codes without an HTTP status; member authorization failures (401/403) close with 4401. The read channel never emits receipt-shaped substitutes for errors.


### Encrypted App and Pair wrappers

Existing App-v3 envelope, scope, sequence, replay and authorization rules apply.
These are encrypted operations, not additional plaintext relay commands:

| App operation | Exact body | Encrypted result |
|---|---|---|
| `trusted_add_offer` | §3 `OfferRequestBody` | No ordinary App reply on success; the requesting A receives `pair` with its sealed `{offer,ticket}` operation |
| `trusted_add_status` | `{clientActionId:hex16,pair_id:hex16,offer_hash:hex32}` | `trusted_add_status_result`, with §10’s exact authenticated status object |
| `trusted_add_join_status` | §14 signed `join-status` `{body,signature}` | `trusted_add_join_status_result` with `{envelope:Envelope}`; the envelope seals §14’s `join_status` to saved B; ordinary current-member admission is required |
| `trusted_add_approve` | `{clientActionId:hex16,approval:Approval}` | `trusted_add_status_result`, with the same §10 status object |
| `trusted_add_cancel` | Body below | `trusted_add_status_result`, with the same §10 status object |

Failure is the existing encrypted App `error` result
`{code:string,retry_after_ms:uint|null}`, never a receipt-shaped substitute.
`trusted_add_offer` and `trusted_add_approve` additionally require the endpoint’s
recorded revision-6 acceptance. Status and cancellation retain their saved
requester/member authorization so reconciliation does not depend on renegotiating
a mutation capability. `trusted_add_join_status` does not admit a bootstrap B to
Apps; the independent signed bootstrap status route remains necessary.

The offer and B’s chain/proof/readiness/comparison/abort operations use the frozen
`{type:"pair",pair_id:hex16,envelope:Envelope}` relay wrapper. Its sealed plaintext
is `{kind:"trusted_add_code_v1",revision:6,operation:string,body:object}` with the
exact per-operation bodies from §§3–15. The Pair route is still bounded to 16
stored packets and 1 MiB; ticket, status, evidence and survivor notices do not
spend this budget. Membership prepare/proposal/commit retain their ordinary
App-v3 operations and owner/survivor authorization.

### Negotiation and connector adapter

Before installing its ordinary App receipt reader, the authenticated current
connector sends `{type:"add_code_subscribe",revision:6}`. When enabled, the relay
replies exactly `{type:"add_code_ready",revision:6,channels:["ticket","status","survivor_evidence"]}`.
Only an ordinary connector socket can negotiate. Repeated subscriptions are
idempotent. A disabled relay returns `not_found`; an older relay may return
`unknown_operation` or `unsupported_operation`. These mean feature unavailable.
Wrong revision, missing/reordered channels, malformed acknowledgement, timeout,
or transport failure cannot enable the capability.

The relay adapter uses the register/poll/result/close frames above, rather than
inventing parallel push-ticket or joining-status frames. Registration completes
only on a correlated acknowledgement. It repeats exact public authorization
snapshots after reconnect, including accepted survivor proposal slots, before
relying on their read channels. All offer, proof, readiness, comparison, approval,
membership, cancellation, cleanup and read methods and the trusted deadline
clock must exist before advertisement. Each endpoint must additionally accept
`trusted_add_code_v1_r6` in its encrypted App negotiation before using mutations.
No relay feature flag substitutes for either endpoint's consent.

The connector serializes extension requests and awaits each response inside its
existing serialized mailbox pump. It does not run a competing receipt reader or
independent poll timer on the shared socket. A timeout
of registration/result/closure is unknown: retry identical bytes or reconnect
and reconcile. Timeout or malformed/mismatched acknowledgement fences the shared
socket before another operation can consume a late receipt. It polls nonconsuming ticket and read queues no more than once
per five seconds; a completed ticket is removed from its local polling set.
Rejected ticket packets do not select a result or terminate enrollment. A
connector-side read refusal leaves the transport request pending/unavailable;
it never fabricates a terminal receipt. All failure boundaries emit fixed,
content-free diagnostics. Exact cached ciphertext is reused on retries.

### Independent notices

The connector sends an authenticated member frame:

```ts
{type:"add_code_notice",pair_id:hex16,envelope:Envelope}
{type:"add_code_notice_stored",pair_id:hex16,id:hex16}
```

The envelope uses the frozen bootstrap shape (epoch=seq=1, silent, one recipient,
1024..65536-byte power-of-two bucket, one HPKE wrap) and the current connector's
saved signing key. It carries only the extension's `plan_binding` or
`terminal_result` object, sealed to the connector-saved recipient. The relay
validates shape/signature and saved public recipient authorization; it cannot
inspect the operation inside the ciphertext. The pair must be the saved
status/plan association, or its original Pair route for A-only cancellation
before B reservation. Allowed recipients are its original requester, reserved B
and affected survivors; an accepted survivor proposal may identify the current
successor key. No caller-supplied verification key is admitted.

The relay acknowledges storage with the exact pair and envelope ID, then
forwards the exact `add_code_notice` frame to matching currently connected
member/Pair recipients. Storage acknowledgement is not endpoint delivery or
acceptance. The connector retains its durable outbox and exact seal for bounded
retries; offline clients reconcile via the independent status/evidence reads.
Neither notices nor their acknowledgements consume Pair packets, App sequence
numbers, cursors or action authority.

There are at most 64 cached notices and 1 MiB per pair, retained strictly until
the original offer expiry plus 600000 ms. New notices consume 120/binding/minute
and 600/binding/ten minutes; exact retries consume no additional cache capacity
or notice-creation budget. Exact pair/ID/envelope retries are idempotent and are
forwarded again; changed bytes at the same pair/ID return
`idempotency_conflict`. Unknown/expired association is `unavailable`; wrong
role/recipient is `forbidden`; invalid signatures retain the frozen
`invalid_envelope` error. Binding deletion erases availability.

### Owner cancellation operation

Encrypted App `trusted_add_cancel` carries
`{pair_id:hex16,clientActionId:hex16,reason:"user_cancelled"|"sas_mismatch"}`.
`clientActionId` is the original offer action ID. It returns the durable winner
in `trusted_add_status_result`: cancellation before commit yields its signed
terminal receipt; a commit that already won retains its signed committed
receipt. A local rejection fence still blocks content after a commit-won result.
Transport record deletion/ticket closure never replaces this operation.
