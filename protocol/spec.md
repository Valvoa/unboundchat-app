# Unbound E2E v1 specification

Status: Phase 2 review draft. MUST, MUST NOT, SHOULD and MAY are normative.
References: RFC 9180 (HPKE), RFC 7748 (X25519), RFC 8032 (Ed25519), RFC 5869
(HKDF), and [the frozen app-v3 ledger](app-v3-contract.md). The RFC vector corpus
is supplied locally; this work makes no claim of a formal crypto review.

## Contents

1. Scope and trust boundaries
2. Canonical bytes and common types
3. Identity and binding
4. Cipher suite and label registry
5. Signed device lists
6. Pairing state machine
7. Device add, revoke and rotation
8. Envelope wire format
9. Envelope seal and open
10. Streams, replay and rollback
11. Delivery and acknowledgements
12. Action idempotency and uncertain execution
13. Encrypted application messages
14. Conversations, import and continuation
15. Media
16. Mailbox transport and retention
17. AuthProvider
18. Platform key handling and notifications
19. Mode pinning and errors
20. Conformance and implementation boundary

## 1. Scope and trust boundaries

The connector is a trusted plaintext endpoint on the user's server. It handles
Hermes localhost `/relay`, `/relay/enroll`, `/relay/media`, content classification,
previews, UI blocks/buttons, prompts, cron interpretation, media and a durable
conversation/delivery/action log. It opens one outbound TLS WSS to a mailbox.
The mailbox stores sealed bytes and routes by public metadata. It MUST NOT hold
content keys or interpret plaintext. A direct connection uses the **same** E2E
bytes, even when mailbox and connector share one process.

This wire is suitable only for an explicitly labelled pilot until independent
review and native/storage qualification are complete. A broad launch targeting
high-risk users MUST first supply a reviewed message ratchet.

This protects against mailbox content access and modification, not denial of
service, a compromised endpoint, nor malicious software on the device/server.
No cleartext title, filename, preview, Hermes profile name, session ID, prompt,
caption, content hash or conversation route may reach the mailbox. TLS remains
required. Logs, push, telemetry and Supabase contain only codes/counts/opaque
routing IDs, never QR secrets, content or keys.

## 2. Canonical bytes and common types

The only message encoding is **UCJ-1**, a restricted canonical JSON encoding.
`C(x)` is UTF-8 of that encoding. This avoids adding a CBOR library to either
stack and lets signing/AAD use identical, inspectable bytes.

- Objects have exact defined keys; duplicates and unknown fields MUST fail.
  Keys match `[A-Za-z][A-Za-z0-9_]*` and sort in ascending ASCII order.
- Strings are Unicode scalar sequences, no lone surrogates, no normalization.
  JSON escaping: quote/backslash escaped; U+0008/0009/000A/000C/000D use
  `\b/\t/\n/\f/\r`; other U+0000..001F use lowercase `\u00xx`.
  All other scalars, including U+2028/U+2029, are emitted directly in UTF-8.
  Do not escape `/`. No BOM, whitespace or trailing newline on the wire.
- Numbers are decimal nonnegative integers, `0..9007199254740991`; no leading
  zeros, negative zero, exponent, fractions, NaN or infinity. Arrays retain order.
  Booleans and null use JSON literals. Missing and null are different.
- Decode with fatal UTF-8; validate shapes/types/limits; re-encode and compare to
  original bytes. This rejects duplicate keys and alternate escapes before use.
  Parsers MUST cap nesting at 32, object keys at 128, array members at 1000 and
  input at the enclosing message limit before unbounded allocation.

Notation: `hexN` is exactly N bytes as 2N **lowercase hex** digits, no prefix.
`id` is a CSPRNG-generated hex16, collision checked within a binding. `uint`
means the safe integer range above; `positive` excludes zero. All time fields
are Unix milliseconds. Public keys are raw 32 bytes, signatures raw 64 bytes,
AES tags 16 bytes **appended** to ciphertext. All binary integers use big-endian.
`gateway` matches `gw-[A-Za-z0-9_-]{1,80}` and is not a UUID. Text lengths below
mean UTF-8 bytes unless the embedded v3 ledger says Unicode scalars.

| Limit | Value |
| --- | --- |
| Active device endpoints, excluding connector | 1–32 |
| Signed device list including signature | 32 KiB |
| Pair transcript / QR each | 8 KiB |
| Header | 8 KiB |
| Recovery hint / signed recovery exchange | 1 KiB / 64 KiB |
| Recovery batch / accepted exchanges per plan | 1 MiB / at most 35 |
| Envelope canonical wire body | 600,000 bytes |
| Plaintext bucket | power of two, 1,024 through 262,144 bytes |
| Payload JSON | at most bucket minus four bytes |
| File plaintext | 100 MiB (new E2E cap; supersedes legacy 25-MiB transport cap) |
| Chunk plaintext / encrypted size | 65,536 / 65,552 bytes |
| Application page | at most 100 entries and payload limit |
| Incoming out-of-order buffer | at most 128 envelopes / 32 MiB per sender |

Transport, list and plaintext limits are checked separately. Implementations
MUST apply the shared work budget in §18; a public length is never allocation authority.

## 3. Identity and binding

Before genesis the mailbox needs a **provisional routing record**, created by
its local console for self-host, or the existing entitled hosted enrollment for
cloud. Record is exactly `{binding:gateway,connector:Device,expires:uint}` with
≤10-minute lifetime; it contains public keys only. It authorizes only bootstrap
pair traffic and the first Register, never app publish/fetch/blob. AuthChallenge
can check that provisional connector signing key until committed SignedList
replaces the record. Creation is an operator/AuthProvider provisioning step,
not an unauthenticated network request. Endpoints still pin the QR key and
owner root independently; a malicious provisioning service cannot enroll a
content device. Expired provisional records require new console/enrollment
setup, never reuse a retired binding ID.

Each binding is exactly one Hermes profile or one OpenClaw instance. Different
family members get separate bindings, roots, keys, stores and local Hermes
credentials. A shared mailbox account or host does not confer binding access.
Do not reuse endpoint keys across bindings.

The first device generates a distinct owner Ed25519 root key. The root public
key is pinned by pairing; root private material is separately recoverable and
SHOULD be offline after setup. It is not the everyday signing key. Each device
has an independent Ed25519 signing key and X25519 encryption key. The connector
has the same two key types. Never convert signing keys into encryption keys.
`key_id` identifies one encryption-key generation, not a key hash or authority.
Signing keys stay stable during ordinary encryption rotation. Changing a device
signing key requires remove-and-add with a new endpoint ID. Owner-authorized
connector signing replacement requires physical-console pairing again. Changing
owner root requires a new binding and explicit re-pair; no remote root rollover.

Public fingerprint for a root or connector is full lowercase hex SHA-256 of its
raw Ed25519 public key. Show all 64 digits on request; QR pinning carries full
keys. SAS below is a separate short human comparison, not the fingerprint.

## 4. Cipher suite and label registry

HPKE base mode `mode=0`, DHKEM(X25519, HKDF-SHA256) `kem_id=0x0020`,
HKDF-SHA256 `kdf_id=0x0001`, AES-256-GCM `aead_id=0x0002`. No PSK/auth modes,
algorithm negotiation or caller-chosen algorithms in v1. Ed25519 signatures
supply sender authentication; HPKE base mode alone does not.

RFC 9180 `LabeledExtract/Expand`, exactly:

```
kem_suite = ASCII("KEM") || I2OSP(32,2)
suite = ASCII("HPKE") || I2OSP(32,2) || I2OSP(1,2) || I2OSP(2,2)
LExtract(suite,salt,label,ikm) = HKDF-Extract(salt,
    ASCII("HPKE-v1") || suite || ASCII(label) || ikm)
LExpand(suite,prk,label,info,L) = HKDF-Expand(prk,
    I2OSP(L,2) || ASCII("HPKE-v1") || suite || ASCII(label) || info,L)
eae_prk = LExtract(kem_suite,"","eae_prk",DH(skE,pkR))
shared_secret = LExpand(kem_suite,eae_prk,"shared_secret",enc || pkR,32)
context = 0x00 || LExtract(suite,"","psk_id_hash","")
               || LExtract(suite,"","info_hash",info)
secret = LExtract(suite,shared_secret,"secret","")
key = LExpand(suite,secret,"key",context,32)
base_nonce = LExpand(suite,secret,"base_nonce",context,12)
exporter_secret = LExpand(suite,secret,"exp",context,32)
Export(context,L) = LExpand(suite,exporter_secret,"sec",context,L)
```

Here `""` means empty bytes. HKDF empty salt is 32 zero bytes. KEM serialization
uses raw X25519 public keys. Reject DH all-zero output and invalid crypto input.
Production MUST use a fresh random ephemeral private key per recipient wrap,
delete it after sealing, and use only HPKE sequence zero. The reference's
`hpkeNonce(base,seq)` supports RFC multi-record tests only: base nonce XOR
I2OSP(seq,12). No HPKE context is reused across wraps/messages.

`D(label) = UTF8("UnboundChat/e2e_v1/" + label + U+0000)`.
This final NUL is one byte, not two characters `\` and `0`.

| Label | Exact use |
| --- | --- |
| `wrap` | HPKE info = D(wrap) || SHA256(C(header)) |
| `envelope` | Ed25519 signs D(envelope) || C(unsigned envelope) |
| `device-list` | Ed25519 signs D(device-list) || C({body,signer}) |
| `pair-device` | HMAC-SHA256(pair secret,D(pair-device) || transcript hash) |
| `pair-connector` | HMAC-SHA256(pair secret,D(pair-connector) || transcript hash) |
| `pair-transcript` | Ed25519 signs D(pair-transcript) || C(transcript) |
| `sas` | HKDF-Expand(HKDF-Extract(transcript hash,pair secret),D(sas) || transcript hash,6) |
| `media` | Chunk AAD prefix, followed by C(chunk AAD object) |
| `key-proposal` | Signature over D(key-proposal) || C(proposal body) |
| `transport-auth` | Device/connector proof over D(transport-auth) || C(auth challenge) |
| `recovery` | Connector signature over D(recovery) || C(RecoveryBody) |
| `recovery-exchange` | Sender signature over D(recovery-exchange) || C(RecoveryExchangeBody) |
| `blob-auth` | Endpoint signature over D(blob-auth) || C(BlobProofBody) |
| `ledger-checkpoint` | Owner/trusted recovery witness signature over D(ledger-checkpoint) || C(CheckpointBody) |

All hash/KDF/MAC functions are SHA-256 based. MAC comparisons MUST use constant
time comparison. Signatures are Ed25519 over bytes as given, not Ed25519ph.
No unlisted app KDF exists; content and file keys are random 32-byte keys.

The separately negotiated [trusted automatic add r7](extensions/trusted_add_auto_v1_r7.md)
uses `A7(label)=UTF8("UnboundChat/trusted_add_auto_v1/r7/"+label+U+0000)`
for its signatures, commitment, role MACs, record KDF and ticket/evidence HPKE
contexts. Its flat transcript is Transcript plus exactly
`{revision:7,confirmation:"bearer_v1",capability:"trusted_add_auto_v1_r7",
group_id:hex16,offer_hash:hex32}`. `TH7=SHA256(C(r7 transcript))`; role MACs
are HMAC-SHA256(pair_secret,A7(role)||raw(TH7)), where role is `pair-device`
or `pair-connector`; both endpoint signatures cover A7("pair-transcript")
followed by C(r7 transcript). No SAS is derived for r7. Embedded frozen objects
retain their domains. Neither these labels nor r7 acceptance redefine any
revision-2 or r6 bytes.

## 5. Signed device lists

Exact shape (`Device` is shared with pairing):

```ts
type Device = {id:hex16, key_id:hex16, sign_key:hex32, enc_key:hex32, admin:boolean};
type ListBody = {
  v:1, binding:gateway, epoch:positive, previous:hex32, owner_key:hex32,
  connector:Device, devices:Device[]
};
type SignedList = {body:ListBody, signer:"owner", signature:hex64};
```

`devices` is sorted by ID, 1–32 entries; endpoint IDs, key IDs and both public
key sets MUST each be unique across the list, including the connector. Connector
`admin` MUST be false (connector enforcement is not authority to enroll).
Device labels/names live only in encrypted application state.

Genesis has epoch 1, previous all-zero hex32, signer `owner`; verify with the
QR-confirmed root. Every update increments epoch by exactly one, previous is
SHA256(C(previous **signed** list)), and owner/binding stay identical. A fresh
receiver MUST obtain and verify the chain from pinned genesis; a returning
receiver starts at its pinned signed-list hash. A mailbox snapshot alone is
never trusted. For v1 the signer MUST be `owner`, verified against the pinned owner root.
`admin` is a display/workflow flag; it grants no membership signing
authority. Even a valid signature by a previous `admin:true` device MUST fail
`untrusted_signer`. Delegated membership requires a later explicit wire revision.
The hosted relay also reads `admin` from the verified list, for capacity only:
when its own mailbox or the account's storage budget refuses a write, an admin
device's silent envelopes to the connector, and the connector's envelopes while
one of them is undrained, may use a bounded per-sender drain reserve (sizes
provisional), so an admin can usually still revoke a device that pins the pool,
within the bounded reserve. "Its own mailbox refuses" means this binding's
envelope, receipt or byte cap, and the byte cap includes the binding's own plan
byte limit. The reserve may also be used when the account's storage budget
refuses, so a binding can go past that budget, but only by the reserve's own
caps. It grants no other authority.

Every surviving endpoint MUST rotate X25519 public key and key_id on every list
update (§7). Removed IDs never return in that binding. Exactly one connector
commits updates by compare-and-swap against its durable current list hash;
stale competing proposals fail `revision_conflict`. Clients pin epoch+hash;
a lower epoch or different hash at the same epoch is `list_rollback`, never
"latest wins". The reference verifier requires a previously verified predecessor.
It does not authenticate a caller-supplied predecessor on its own.

## 6. Pairing state machine

This section's comparison requirements remain normative for base pairing and
r6. The sole automatic-add exception is explicitly negotiated
[`trusted_add_auto_v1_r7`](extensions/trusted_add_auto_v1_r7.md): an existing
owner's bounded Add intent, B's durable scan/submit intent and signed auto-accept,
and A's owner-signed auto-approve over the exact acceptance hash replace SAS.
R7 retains full-chain/root/connector checks, fixed-before-hello nonce commitment,
both role proofs/signatures, owner-only successor, all-survivor rotation and
verified local installation. Its states are challenged → proofs_verified →
auto_accepted → authorizing → committing → paired; no comparing state.
No genesis, console or recovery automatic pairing is authorized.

R7 requires explicit authenticated negotiation by every surviving endpoint,
connector and relay; version comparison and unsigned flags are insufficient.
Its grouped r6/r7 sibling offers share a code and original lifetime ≤120000 ms,
with independent cryptographic material and atomic group-wide reservation,
cancellation, consumption and erasure. An r6-selected session never becomes r7.
R7 discovery may fall back to r6 only before the saved r7 selection boundary;
an accepted r7 context's validation/failure never falls back. Suppression can
force SAS or denial, never silent completion. See the extension for exact
schemas, selection boundary, deadlines, quotas and secret-free evidence rules.

Console creates the QR; the mailbox cannot create trusted QRs. QR is UCJ-1:

```ts
type QR = {v:1, url:string, binding:gateway, mode:"e2e_v1", pair_id:hex16,
  secret:hex32, issued:uint, expires:uint, connector_id:hex16,
  connector_key_id:hex16, connector_sign:hex32,
  connector_enc:hex32};
```

URL is absolute HTTPS or WSS, at most 2048 bytes, exactly its URL serializer's
normalized form, no credentials, query or fragment. A direct address follows
the same rule; v1 permits no clear HTTP exception. QR secret is a random
256-bit bearer secret, out-of-band only; never put it into a URL, access log,
clipboard history, telemetry or mailbox frame. `0 < expires-issued <= 600000`.
The console checks its own clock and one-use state; app checks its clock too.
When comparing peer-issued timestamps, accept `issued - now <= 60000` (inclusive),
matching mailbox authentication's existing one-minute clock-skew bound. This
future-issue tolerance is shared by QR, pairing transcript, trusted-add invitation,
boot enrollment and desktop setup validation. It does not extend the signed
window: require `expires > issued`, the operation's existing maximum lifetime,
and `now < expires` with no expiry grace. A receiver whose clock is ahead may
expire a peer's offer early; this conservative refusal is intentional.
An otherwise valid peer-issued window with `issued - now > 60000` fails as
`clock_skew`,
with content-free diagnostic `clockSkewMs = issued - now`, rather than
`pair_expired`. Invalid lifetime or elapsed expiry remains `pair_expired`.
This delta is diagnostic metadata, not a wire field. The connector's existing
`code`/`count` operation export represents it as `code=clock_skew_ms` and
`count=clockSkewMs`, alongside the fixed operation rejection reason.
Correct the clocks before requesting another offer; never rewrite signed times.
Checks of locally issued timestamps and server-owned saved nonce expiry retain
their existing strict checks (`now >= issued`), including connector pairing and
connector-role desktop setup/cipher checks. No wire field, signature input or
lifetime changes. Older peers remain wire-compatible when their original strict
clock checks pass; they still reject future issuance within the newly tolerated
60000 ms range.

Device allocates keys and random 32-byte device_nonce; connector supplies random
32-byte connector_nonce. The common exact transcript is:

```ts
type Transcript = {v:1, url:string, binding:gateway, mode:"e2e_v1",
  pair_id:hex16, issued:uint, expires:uint, connector_id:hex16,
  connector_key_id:hex16, connector_sign:hex32,
  connector_enc:hex32, owner_key:hex32, device:Device,
  device_nonce:hex32, connector_nonce:hex32};
type PairProof = {transcript:Transcript, device_proof:hex32,
  connector_proof:hex32, device_signature:hex64, connector_signature:hex64};
```

connector_id and connector_key_id identify the bootstrap envelope recipient before a list
exists; both MUST differ from the proposed device IDs.
Transcript copies QR values **exactly**; owner_key is generated by the first
device for genesis, or equals the existing pinned root for add. Device `admin`
is approved by console/owner, not chosen unilaterally; it grants only QR/plan
workflow access in v1, never membership signature authority. Both parties
sign the same transcript with endpoint signing keys. Both MAC role proofs and
both signatures MUST verify; `pair_id` must still be unused and unexpired at
commit. PairProof has no secret and is not an enrollment authority by itself.

`TH=SHA256(C(transcript))`. SAS is the six HKDF bytes in §4 displayed as three
groups of four lowercase hex digits, e.g. `xxxx-xxxx-xxxx` (48 bits). Compare
all groups on two trusted displays; no auto-confirm, no truncated comparison.
Connector display also shows root/connector fingerprints on request.

| State | Input and next state |
| --- | --- |
| idle | Console create → offered; persist pair ID, expiry, secret in protected store |
| offered | Matching device hello → challenged; reserve ID to this device nonce |
| challenged | Verify all proofs/signatures → comparing |
| comparing | Explicit confirmation on device AND trusted console/owner → authorizing |
| authorizing | Owner signs genesis candidate or staged list → committing |
| committing | Atomic list CAS + pair consumed + secret erased + receipt saved → paired |
| any precommit | Cancel, failed proof, expiry or mismatched SAS → cancelled; erase secret |
| paired | Lost response → return saved signed-list receipt for same transcript hash |

Both endpoints MUST erase the protected pair secret on successful commit,
cancellation/proof failure, and expiry (including startup expiry sweep), in the
same durable terminal transition where it was stored. Never retain it to answer
a retry. Keep only pair_id, transcript hash, terminal state and signed-list
receipt; exact same-transcript retry returns that receipt without the secret.

A different transcript reusing pair_id MUST fail `pair_used`. Reservation expiry
does not reset the one-use secret; issue a new QR. App MUST NOT accept messages
until it verifies the committed list containing exactly its approved keys and
pins root, connector signing key, binding, mode, epoch and list hash.

Pairing relay bootstrap frames are HPKE-wrapped, signed envelopes under the QR
connector key or the proposed device key, with the same envelope formula but
`epoch=1` and exactly that recipient. They use `seq=1`, silent notification,
fresh nonce/key and a fresh random header `id` for each packet; plaintext is
`{kind:"pair",operation:"offer"|"hello"|"challenge"|"proof"|"confirm"|"candidate"|"commit"|"result",body:...}`.
`offer` body is QR and is sent only to a requesting current admin as below;
`challenge` body is exactly `{transcript:Transcript,connector_proof:hex32,
connector_signature:hex64}`. Connector creates these two proof fields first;
device verifies them and then sends `proof` as the complete PairProof, including
its own proof/signature and the unchanged connector fields. This avoids a
circular exchange where each side waits for the other's signature.
`confirm` is
`{pair_id:hex16,transcript_hash:hex32,confirmed:true}`; `result` is SignedList.
For genesis only, `candidate` body is exactly
`{pair_id:hex16,transcript_hash:hex32,body:ListBody}`. After both confirmations,
connector supplies this candidate, containing the QR-bound connector identity
and proposed device's exact keys/workflow flag. First device checks every field
and signs the list with its **owner** private key; it sends `commit` body
`{pair_id:hex16,transcript_hash:hex32,list:SignedList}`. Connector verifies the
owner signature before atomic genesis commit, never needs the owner's private
key, then sends result. For add, owner signs through §7
membership_commit after completed SAS and fresh survivor proposals; the new
device never authorizes its own membership. No candidate/commit from the mailbox
or a different pair/transcript can replace this authority check.
Bootstrap endpoints are not application-authorized; mailbox can admit only
bounded sealed packets for an active console/admin-created pair_id. It cannot
inspect inner body size: cap bootstrap bucket at 65,536, wire at 150,000 bytes,
and each pair route at 16 packets / 1 MiB until expiry. Endpoints separately cap
QR/transcripts/proofs at 8 KiB, candidate/commit at 40 KiB and list result at
32 KiB. Challenge needs a device hello first: hello body `{device:Device,device_nonce:hex32,
owner_key:hex32}` uses the same bootstrap envelope. Header auth pins QR connector
key; proposed device key is verified against hello but trusted only after SAS.
Mailbox can deny bootstrap but cannot validate the secret or approve pairing.
Bootstrap WSS frame is exactly `{type:"pair",pair_id:hex16,envelope:Envelope}`.
Its clear pair_id is the console-created route; proof transcript must match it.
All bootstrap stage packets have distinct header IDs; exact
packet retries reuse bytes. Confirm body is signed by the confirming endpoint;
console confirmation is a separate local approval, never supplied by mailbox.
These packets are outside ordinary streams and MUST never dispatch app actions.
The PairProof MAC is the authority gate, not bootstrap self-signatures.

## 7. Device add, revoke and rotation

For negotiated r7 only, automatic authorization follows the extension's exact
auto-accept/auto-approve context, including group, Device, transcript and
predecessor. Every r7-produced `membership_plan` MUST include
`add_auto_start: Signed<plan-start>` inside its encrypted App body. The existing
plan-start shape and signature domain are reused unchanged; no capability or
second negotiation is added. Before staging, the survivor verifies the connector
signature against the pinned predecessor and checks binding, plan ID,
predecessor hash/epoch, next epoch, exact added device and empty removals, then
saves the survivor row atomically. A present null/invalid start is refused;
`plan_binding` and `add_auto_start` MUST NOT coexist. An absent member selects
the unchanged ordinary verifier immediately, even after r7 acceptance. Revision
6 messages MUST omit the member entirely, preserving their exact bytes.
The complete App body is protected by the connector's envelope signature over
header, wraps and ciphertext (§9); intermediaries and other members cannot strip,
insert or modify the discriminator. A plain discriminator would share this
transport protection, but embedding the already signed start avoids a notice
ordering dependency. The separate signed plan-start notice remains idempotent
before or after the plan. Existing saved r7 rows continue to enforce their start
when replaying old plans. Old test-build waiting entries with a saved start are
replayed through the same verifier; ambiguous unmarked entries without a start
are retired with an `upgrade_required` diagnostic and require a fresh enrollment,
never granted staging authority. No new plans enter that legacy waiting journal.
Its signed plan-start fixes staging before proposals; final
plan-binding and commit receipt bind the exact owner-signed successor hash.
Atomic commit also stores signed encrypted device metadata and one encrypted
device_added event per group+successor epoch, durably deliverable to every
current member with deduplication and offline catch-up. Verified commit permits
`<Device> added` and Remove; Remove is owner revoke plus survivor rotation.
Names/platforms are display metadata, never membership authority or relay/log
plaintext. Local cancel durably rejects before exit; remote outcome remains
unknown until authoritative evidence, and commit-won never clears local rejection.
Receipt recovery uses group/pair/transcript and saved public identities without
the erased bearer secret. These rules do not relax any rotation or CAS check.

New device: a flagged admin may request a one-use QR session, or console starts
it locally. Use the proof/SAS flow in §6 unless the separate r7 contract above
is explicitly selected; only the owner signs the new list. A cloud login never adds a member.
Server console can add only with the recoverable owner key; filesystem access alone does not mint a new root silently.
If the owner root is lost, create a new binding; old ciphertext
is not recoverable by the mailbox.

Rotation proposal exact shape:

```ts
type ProposalBody = {plan_id:hex16,binding:gateway, next_epoch:positive, previous:hex32,
  endpoint_id:hex16, key_id:hex16, enc_key:hex32};
type KeyProposal = {body:ProposalBody, signature:hex64};
```

Each survivor generates a new encryption key locally and signs its proposal
with its current signing key. Verify signed plan_id, IDs, predecessor hash and next epoch before
accepting it. Proposal of a new device is instead authorized by completed
pairing proof. Connector supplies a signed proposal for its own encryption key.
Do not reuse proposals across list hashes. Membership proposer assembles the
list with exact approved proposals; all survivors must have provided keys.
List alone proves owner-authorized membership, not that peers kept private keys safe.

Membership runs through the encrypted management operations in §13. A current flagged admin may prepare; only owner authority may commit. Any current endpoint may
submit its **own** key proposal for an active plan; persist its new private key
before sending the proposal. Connector broadcasts the bounded plan/proposal
set under the old epoch so the authorized signer can assemble the new list.
If that stream has a missing prefix, use the independent signed recovery
exchange in §11 for the plan, proposals and owner commit; none waits for an App.
The commit candidate MUST match the prepared remove set, completed pairing's
added device, and every verified survivor proposal exactly. Added device's first
post-pairing encryption key may be used for its first membership epoch; it has
not previously received application content. Unknown proposal/list-commit
outcomes stay pending until the connector's signed list hash is reconciled.
After CAS, connector publishes the public signed list before new-epoch data.
Survivors verify/pin it, activate staged private keys and then open new data;
there is no attempt to decrypt a new-epoch envelope under old-epoch authority.
The new epoch's first connector App is membership_result followed by snapshot
repair. Console operations use the same CAS and signing checks locally.

| State | Required transition |
| --- | --- |
| stable(e) | Owner requests add/revoke → staging(e+1) |
| staging | Collect fresh survivor proposals; block sends during final commit |
| staging | Unreachable device → wait, or explicitly remove it; never invent its key |
| ready | Verify signatures/proposals, list chain and membership; atomic CAS → committed(e+1) |
| committed | Stop old-epoch admission, discard old unsent envelopes, publish list/receipt |
| activated | Resume streams at sequence 1 under e+1; erase old encryption private keys |

Revocation's security boundary is connector commit, not mailbox cleanup. An
offline removed member cannot decrypt new messages even if mailbox sends it all
new bytes. Every message/file after commit has a fresh key and only new members'
wraps. No newly queued content may use the old list. Old content, downloaded
keys, screenshots and old ciphertext cannot be recalled. Staged plaintext
outbox work can be re-encrypted under new epoch with the **same action ID**.
Uncertain old work must reconcile in connector's action ledger before retry.

Keys for queued historical media are not redistributed to added devices by
default. A trusted endpoint may explicitly share selected history by fresh
current-epoch encryption; preserve original event IDs and label as history,
never as a new executable command. Retired private-key destruction can make
undelivered historical envelopes unreadable: repair through the trusted
connector's plaintext log and current-epoch snapshot, not old-key fallback.

## 8. Envelope wire format

```ts
type Header = {
  v:1, mode:"e2e_v1", binding:gateway, epoch:positive,
  sender:hex16, seq:positive, id:hex16, time:uint,
  notify_class:"silent"|"answer"|"attention",
  bucket:uint, nonce:hex12, recipients:{id:hex16,key_id:hex16}[]
};
type Wrap = {id:hex16, enc:hex32, ct:hex48};
type UnsignedEnvelope = {header:Header, wraps:Wrap[], ciphertext:string};
type Envelope = {header:Header, wraps:Wrap[], ciphertext:string, signature:hex64};
```

`bucket` is plaintext padded length, from §2. `ciphertext` is hex of exactly
bucket+16 bytes. `nonce` is fresh random 96 bits. `id` is unique per sender for
its lifetime; `seq` is per-stream below. `time` is sender creation time, never
replay authority or an expiry chosen by the mailbox. Recipients sort by ASCII
ID, no duplicates, 1–32 wraps, exactly one wrap per listed ID in same order.
All wraps' key IDs must be the current list's keys. `enc` is HPKE encapsulated
public key and `ct` is the 32-byte content key plus GCM tag.

Device → connector MUST have exactly the connector recipient, notify silent.
Connector → devices MUST have exactly every active device in the current list.
Device sends are echoed as connector events to all devices; devices do not
broadcast executable actions to other devices. The list is binding-wide,
not conversation-specific; all devices in a binding can see all its content.
Small subset sync would require a future protocol revision. Recipient sets,
sender identity, binding and epoch MUST match the locally verified signed list.
A mailbox's public registry is only a routing cache of this list.

`notify_class`: `silent` (no push; typing/tool chatter/ACK/control), `answer`
(ordinary new human-visible answer), `attention` (approval requiring user input
or an explicitly urgent agent event). Only connector classifies content. The
mailbox may schedule/coalesce push from this value, never invent a preview.

## 9. Envelope seal and open

Seal:

1. Recheck current verified list and pinned mode. Allocate the next sequence
   and unique ID durably; stage content and action identity in the sender log.
2. `P=C(payload)`. Build `I2OSP(len(P),4) || P || zero-padding` to exact bucket.
   Choose smallest allowed power of two that fits. Content length stays encrypted.
3. Generate random content key CK (32 bytes), nonce (12 bytes), ephemeral X25519
   secret **for each** recipient. Seal padded content using AES-256-GCM(CK,
   header.nonce, AAD=C(header)).
4. For each recipient `r`, HPKE base seal CK with info from §4 and
   AAD `C({header:header,recipient:r.id})`. Use sequence zero only.
5. Ed25519-sign `D(envelope) || C({header,wraps,ciphertext})` with sender's
   endpoint signing key. Persist exact signed bytes before publication.
   Retry sends identical bytes, never reuses nonce/key for changed content.
6. Erase transient CK and ephemeral keys after durable publication. Keep any
   retryable plaintext outbox encrypted at rest; it is endpoint content.

Open MUST do all of the following **before** exposing preview or executing:

1. Bound size/depth and canonical decode; exact fields, lengths, suite/version,
   mode, known binding, current epoch, exact authorized sender/recipient set.
2. Verify signature with the sender signing key from the verified current list.
   Do not verify with a key supplied inside the envelope or mailbox registry.
3. Select exactly local ID/key_id. HPKE-open wrap. It MUST yield exactly 32 bytes.
   AES-GCM-open content; check bucket, encrypted length and all padding zeros.
4. Canonical-decode payload; validate operation, capability and content limits.
   Stage only within the current account/binding/lifecycle owner.
5. Apply stream/dedup/action rules in one durable transaction with visible state.
   Only then ACK. Concurrent list changes fence the final admission again.

A failed signature, tag, key or shape MUST release no partial plaintext.
Intermediaries get only `invalid_envelope`, not a signature/tag/key oracle.
An authenticated recipient can read CK but cannot forge the sender signature.

## 10. Streams, replay and rollback

Stream identity is `(binding,epoch,sender)`; all binding members observe the
same connector stream. Each device has its own upstream stream to connector.
Sequence starts at 1. Every envelope, including transport ACK payloads and live
hints, uses the same durable stream; no non-durable typing bypass can create a
gap. Public recovery metadata in §11 is outside these streams and can never
advance them. Event sequence in app-v3 is a **different** persistent gateway-wide cursor.
Mailbox delivery order and cursor are untrusted hints only.

Receivers commit strictly `next=through+1`; they MAY buffer authenticated higher
sequences within §2 limits. They MUST NOT execute out of order. Re-fetch missing
prefix from sender's durable log. The sender MUST retain all unacknowledged
stream envelopes for at least the 28-day retention window, including silent
ones. Duplicate last sequence with same ID and exact signed-envelope hash is a
no-op returning saved receipt; changed bytes for any used sequence/ID is
`idempotency_conflict`; older sequence without an exact retained receipt is
`replay_rejected`. An action ledger provides the longer-lived action protection.
The reference ReplayChecker checks a caller-owned `ids` receipt map in addition
to through+lastId+lastHash. Each accepted ID stores its epoch/sequence/hash for
the sender lifetime, across all epoch transitions. The index is scoped to
binding+sender; the map may be a durable indexed table; it MUST NOT be cleared on restart/rotation or pruned with mailbox
retention. Reusing any known ID at another sequence or with changed bytes is
`idempotency_conflict`, including immediate reuse at through+1. The helper map
stores epoch/sequence/hash and MUST be carried into the next epoch unchanged.
Exact old receipts may return saved results without advancing through. Missing receipts
for older sequences are `replay_rejected`. The caller supplies
SHA256(C(Envelope)) after authentication and commits this index atomically.
It is **not** a database transaction or the action ledger.

On restart persist through, last envelope hash/ID, exact duplicates' receipts,
sender next allocation, current epoch, list hash and app cursor together with
content and dispatch state. Atomically allocate and record outgoing sequences;
a crash MUST NOT leave a permanent allocated-but-missing sequence. Sequence
exhaustion blocks until an authorized rotation opens a new epoch; never wrap.

A lower epoch fails even if signed. Skipped list epochs require verified chain
catch-up. Same-epoch alternate list hash is a fork: block and require trusted
peer/console reconciliation. Do not reset pins in response to a mailbox error.

Restoring a backup MUST NOT restore a live device ID/key and continue its stream.
Create fresh keys/ID and re-enroll through a trusted peer or console. A connector
restored from backup MUST pause every action, including new IDs and read-like
requests capable of dispatch. Rotation alone MUST NOT unblock it. Before live
operation, prove the action ledger is complete by this recovery contract:

- Every action acceptance, `dispatching` transition and terminal/unknown receipt
  is an append-only hash-chained ledger record. Sequence starts at 1; hash is
  SHA256(previous hash || C(record)), with an initial all-zero 32-byte hash.
  Exact record is `{seq:positive,identity:{binding:gateway,root:string,
  namespace:string,id:string},fingerprint:hex32,state:"accepted"|"dispatching"|
  "acknowledged"|"outcome_unknown"}`. Identity is the §12 ledger key;
  namespace is one of its five action namespaces. Record contains no timestamp;
  content stays encrypted at rest and off-host.
- A trusted off-host recovery store durably mirrors each record **before** the
  corresponding acceptance or dispatch can be released. It maintains a signed
  checkpoint with exact body `{v:1,binding:gateway,ledgerThrough:uint,
  ledgerHash:hex32,list_hash:hex32,epoch:positive}` and signature over
  D(ledger-checkpoint)||C(body). The witness signing key is pinned by the owner
  out of band and MUST NOT live on the connector. An offline export alone is
  insufficient to cover work dispatched since that export.
- Restore queries that store freshly over an owner-authenticated recovery path,
  checks its signed latest checkpoint against a surviving trusted-device pin or
  the owner's independently kept latest receipt, and rebuilds the entire chain
  through ledgerThrough. Every identity/fingerprint/state must be present and
  the final hash equal ledgerHash. Partial chains, absent fresh rollback witness,
  conflicting hashes or missing tail yield `recovery_blocked`. The reference
  `authenticated` and `rollbackWitness` flags are trusted adapter assertions
  **after** these checks, never values accepted from the network.
- A restored `dispatching` record without a proven result stays unknown. A
  missing receipt MUST NOT mean safe to execute again. Only after completeness
  proof and owner-authorized key rotation may dispatch resume. If proof is
  impossible, retire the old binding, re-pair, preserve unknown work for manual
  review, and never replay its queued actions automatically.

A fully rolled-back set of **all** endpoints and their witness store with no
surviving independent checkpoint cannot detect rollback; this protocol makes no impossible global rollback guarantee. OS secure storage
alone is not a hardware monotonic counter. Mailbox rollback is detectable while
at least one honest durable pin survives.

## 11. Delivery and acknowledgements

Reliability is end to end; mailbox storage acceptance is not recipient receipt.

```ts
type DeliveryAck = {kind:"delivery_ack", epoch:positive, sender:hex16,
  through:positive, envelope_id:hex16, envelope_hash:hex32};
```

DeliveryAck is encrypted in an ordinary signed envelope, silent. It names the
other sender's stream, exact last committed sequence, ID and
SHA256(C(Envelope)). Its envelope sender is the acknowledging endpoint.
Connector → all ACKs for upstream device traffic are visible to all devices;
only the named device applies the ACK. Device → connector ACKs are per-device.
Reject future through, wrong epoch/hash/ID, decreasing through or unrelated
sender. A repeat exact ACK is a no-op. An ACK is never proof of execution.

| Sender state | Event → result |
| --- | --- |
| staged | Atomic seal/log/sequence → queued |
| queued | Mailbox accepts bytes → stored (still not delivered) |
| stored / unknown | Retry identical bytes; lost transport response remains unknown |
| stored | Verified DeliveryAck → delivered for that recipient |
| delivered all current recipients | Retain content per local policy, eligible for mailbox deletion |
| epoch retired | No old-epoch resend; reconcile action identity then current-epoch repair |

Receiver: fetched → authenticated → ordered → durable commit → ACK scheduled.
A crash before commit leads to ordinary re-delivery; a crash after commit but
before ACK leads to duplicate no-op and a fresh ACK. Coalesce ACKs for 1 second
or 32 non-ACK envelopes. Do **not** send an ACK solely in response to an ACK;
piggyback its receipt on the next non-ACK activity, or leave it unacknowledged
until expiry. This prevents ACK loops. Standalone ACKs still occupy sequence
and are retained/replayable; they never gate action success.

App-v3 AckRequest remains a separate **encrypted application** ACK for a safe
contiguous **event** prefix, including media responsibilities. HistoryGap is not
an event ACK target. Delivery of media manifest does not mean media saved.
Mailbox may delete only on endpoint-confirmed delivery or retention expiry;
malicious premature deletion is availability loss, not a valid event ACK.

If missing stream data expired, use this separate recovery channel, not an App
error queued behind the missing prefix:

```ts
type RecoveryBody = {v:1,binding:gateway,epoch:positive,list_hash:hex32,
  sender:hex16,id:hex16,code:"stream_reset_required"};
type RecoveryHint = {body:RecoveryBody,signature:hex64};
type RecoveryFrame = {type:"recovery",hint:RecoveryHint};
```

The connector signs D(recovery)||C(body) with its pinned signing key. The hint
is public and has no conversation data, sequence, through, ciphertext or action.
Mailbox routes it over authenticated WSS or returns RecoveryFrame instead of
Batch to an authenticated Fetch, even when normal ordered data is blocked.
Cap hint at 1024 bytes.
Receiver verifies exact fields, current binding/epoch/list hash and connector
signature, then dedups the hint ID per epoch in its separate durable recovery
receipt store. It may show a request for **owner-approved** rotation only. It
MUST NOT consume an envelope, change through/event cursor/list pins, ACK, execute,
or rotate by itself. Replay is a no-op. A forged/old hint is refused. Ordinary
App/transport errors never authorize a stream skip.

The hint alone is insufficient. All plan and proposal traffic needed for a
reset MUST also bypass the blocked stream, using these exact public shapes:

```ts
type RecoveryPlan = {clientActionId:hex16,next_epoch:positive,previous:hex32,
  remove:hex16[],added:null};
type RecoveryExchangeBody = {v:1,binding:gateway,epoch:positive,list_hash:hex32,
  sender:hex16|"owner",id:hex16,plan_id:hex16,
  kind:"plan"|"proposal"|"commit"|"cancel",
  payload:RecoveryPlan|KeyProposal|SignedList|{}};
type RecoveryExchange = {body:RecoveryExchangeBody,signature:hex64};
type RecoveryExchangeFrame = {type:"recovery_exchange",exchange:RecoveryExchange};
type RecoveryFetch = {type:"recovery_fetch",epoch:positive,plan_id:hex16|null};
type RecoveryBatch = {type:"recovery_batch",exchanges:RecoveryExchange[]};
```

The kind selects exactly one payload schema, in the listed order. Each sender
signs D(recovery-exchange)||C(body). The connector signs plan frames; each
survivor signs its own proposal frame using its current signing key, including
the inner D(key-proposal) signature from §7. Only the pinned owner root may sign
commit or cancel frames (`sender:"owner"`). Commit also carries the ordinary
owner-signed SignedList. No workflow-admin signature can substitute for either
owner signature. An authenticated current endpoint may carry an offline owner's
signed commit; the root need not be a WSS transport identity.

Route these frames bidirectionally over authenticated WSS even when App
Fetch/publish is blocked. Connector stores the accepted public exchanges in a
separate durable management inbox. RecoveryFetch with null plan_id returns the
active plan; with an ID it returns that plan's exact accepted exchanges,
including terminal receipts. Return plan first, then proposals, then commit or
cancel. RecoveryBatch is at most 1 MiB and 35 exchanges (one plan, at most 33
proposals, one terminal frame). Each signed exchange is at most 64 KiB; cap the
outer frame at 66 KiB before decoding. RecoveryFetch consumes the §18 fetch
budget; all signature attempts consume the verification budget. No unbounded
proposal array, user content, action, sequence, through or event cursor is
allowed in this exchange. The public clientActionId is only a random recovery
plan nonce, never an executable app action identity.

Verify exact fields, binding, pinned old epoch/list hash, sender, signature,
plan_id and size before accepting anything. A plan fixes next_epoch=e+1,
previous=list_hash, a unique subset of current devices to remove, and added=null.
It MUST keep the connector and at least one device. Recovery cannot add devices
or change surviving signing keys/roles; ordinary pairing handles additions.
There is one active membership plan per predecessor across both transports;
use the same prepare/CAS/terminal receipt store as §13. A signed connector plan
only stages work and asks for owner consent. Each survivor MUST receive that
plan and persist a fresh private key before returning its public proposal.
The owner retrieves this same independent exchange to review the membership
and every proposal, even when the owner's own App stream has a gap.

Proposals must match the plan, predecessor, binding, next epoch and sender;
require fresh key_id and encryption key, at most one proposal per survivor
(including connector), and both signatures. The owner assembles the candidate
from exactly those proposals and the prepared removal set. Commit requires all
survivors, the ordinary list-chain verification and both owner signatures.
Atomically CAS the predecessor, save the exact signed-list hash and terminal
receipt, and activate staged keys. A connector hint, plan or proposal MUST NOT
activate an epoch, ACK, dispatch work, or move any old stream/cursor. Cancellation
is owner-signed and terminal, erases staged keys and cannot undo a commit.
A new attempt after cancellation needs a fresh plan ID and clientActionId;
retain the cancelled receipt and never reopen that plan.

Persist each accepted exchange's ID and SHA256(C(RecoveryExchange)) atomically
with its state. Exact retries are no-ops, both immediately and after reload;
changed bytes under an accepted ID fail idempotency_conflict. New IDs cannot
replace an accepted plan/proposal or reopen a terminal plan. Terminal retries
use the saved predecessor authority solely to return the saved receipt; they
never reinstall old list pins or authorize old-epoch App data. The pure reference
RecoveryStore models one plan; product adapters own the shared CAS and durable
transactions across plans, epochs and processes.

After owner approval and verified rotation, the new connector stream starts at
sequence 1 with membership_result, then encrypted conversation snapshot pages
(conversations_result) and history reconciliation (events_result). Preserve
original conversation/message/event/action identities and the separate app-v3
cursor rules; replaying history never dispatches actions. Lifetime receipts
survive reset. Old stream data remains blocked and old keys are never a fallback.
A new device likewise requires a membership rotation before live admission,
so its new epoch starts at 1. No recovery exchange repairs an incomplete action
ledger; §10's witnessed restore proof still gates dispatch.

## 12. Action idempotency and uncertain execution

Action IDs are inside encryption. Connector ledger key is
`(binding,rootChannelId,action identity namespace,actionId)`; namespace distinguishes
clientMessageId, clientActionId, answerId, mediaActionId and stock request ID.
Device ID or epoch MUST NOT be part of that key: retry after rotation/reinstall
must still dedup. Fingerprint is SHA256(C(full operation including exact address,
expected revision and content)). Never send content fingerprints to mailbox.
Same key + different fingerprint fails `idempotency_conflict`.

Action acceptance, fingerprint, exact result, state, conversation mutation and
outbound Hermes work item MUST commit atomically. A duplicate returns the saved
result without another approval, tool call or slash command. Prompt answers
also CAS `(binding,channelId,conversationId,promptId,promptMessageId,
promptVersion,owner,state)` so two answer IDs cannot answer one prompt twice.
`promptVersion` is a fresh random hex32 nonce, minted and durably published by
the connector before displaying a prompt. It names one immutable reviewed
record: exact route/IDs, action and all its arguments, owner, displayed body,
ordered option IDs/labels/styles. Any change to any of those fields MUST mint a
new version, even when IDs stay the same or an edit returns to old text. Keep
used versions for the binding lifetime and never assign one to changed content.
The app copies the version from the **rendered snapshot**, never from a later
lookup by promptId. Include it in answer fingerprints and saved result.
Connector acceptance atomically compares it with the live record, owner and
option, before writing dispatch work; mismatch is `prompt_outdated`. Upstream
Hermes ID reuse MUST NOT bypass this check. An upstream prompt whose action or
owner cannot be bound reliably MUST be read-only; no approval dispatch.
Only exact live owner/option/version is admissible.
A different device is not a new authorization to repeat an approved action.

Dispatch state: `accepted → dispatching → acknowledged` or `outcome_unknown`.
Persist dispatching before sending. If stock Hermes gives a stable dedup request
ID/result query, reconcile with it. If an external action could have occurred
but no definitive receipt survives, **do not automatically retry the side
effect**. Preserve unknown and show it to user. At-most-once dispatch across an
uncooperative process crash can lose work; exactly-once tool execution is not
promised. User-confirmed Send again gets a new identity, with explicit unknown
warning. Timeout is unknown, never failed or success.

Keep compact action receipts/tombstones for the binding lifetime (or reject
all earlier work under an explicit owner-authorized new binding). Pruning the
message log or mailbox ciphertext cannot erase dedup authority. Store result
content encrypted at rest. Capacity exhaustion blocks new actions with quota
error; it never evicts replay protection to continue. The reference does not
implement a database, stock Hermes dispatch or an action ledger.

## 13. Encrypted application messages

Application plaintext has exact common keys:

```ts
type ScopedFence = {deviceId:string,deviceGeneration:string,capabilityRevision:uint};
type App = {kind:"app_v3", operation:Operation, request_id:hex16,
  scope:ScopedFence|null, body:object, preview:string|null};
```

`request_id` links request/result; retries retain it, mutations also retain
v3 action IDs. `preview` is connector-generated visible text, at most 1024
bytes; null for upstream and control. It is encrypted and optional to display,
not optional as a key. Errors/live use the same App wrapper. Device messages
MUST have null preview. All v3 fields from [the frozen ledger](app-v3-contract.md)
remain **inside** body. They MUST NOT appear in mailbox query strings/headers.
Operations not in this table fail `unsupported_operation`.

| operation | body exact schema (the referenced types are frozen v3 shapes) |
| --- | --- |
| `membership_prepare` | `{clientActionId:hex16,expectedEpoch:positive,remove:hex16[],pair_id:hex16\|null}` |
| `membership_plan` | `{plan_id:hex16,clientActionId:hex16,next_epoch:positive,previous:hex32,remove:hex16[],added:Device\|null,proposals:KeyProposal[],candidate_hash:hex32\|null,add_auto_start?:Signed<plan-start>}` (r7 only; omitted for ordinary/r6 plans) |
| `key_proposal` | `{plan_id:hex16,proposal:KeyProposal}` |
| `membership_commit` | `{plan_id:hex16,list:SignedList}` |
| `membership_cancel` | `{plan_id:hex16,clientActionId:hex16}` |
| `membership_result` | `{plan_id:hex16,clientActionId:hex16,list:SignedList}` |
| `device_scope` | `{endpoint:hex16,scope:ScopedFence}` |
| `pair_offer` | `{clientActionId:hex16,admin:boolean}` |
| `actions` | ConversationAction |
| `actions_result` | MessageAccepted, PromptAnswerAccepted or StopRequested |
| `conversations` | `{query:ConversationListQuery}` |
| `conversations_result` | ConversationListPage |
| `patch_conversation` | `{conversationId:string,request:PatchConversationRequest}` |
| `delete_conversation` | `{conversationId:string,request:DeleteConversationRequest}` |
| `conversation_result` | ConversationDescriptor |
| `events` | `{query:EventsQuery}` |
| `events_result` | EventPage |
| `event` | DurableEvent |
| `live` | LiveFrame (encrypted, silent) |
| `app_ack` | AckRequest |
| `app_ack_result` | AckResult |
| `protocol` | `{maxVersion:3,accept:string[]}` |
| `protocol_result` | ProtocolDescriptor |
| `capability` | CapabilityProfileRequest |
| `capability_result` | CapabilityProfile |
| `media_intent` | `{mediaActionId:hex16,intent:MediaUploadIntent,manifest:MediaManifest}` |
| `media_status` | `{mediaActionId:string}` |
| `media_result` | MediaActionStatus |
| `media_cancel` | `{mediaActionId:string,clientActionId:string}` |
| `media_manifest` | `{eventId:string,manifest:MediaManifest}` |
| `import` | `{clientActionId:string,afterActivity:uint,source:string\|null}` |
| `import_result` | `{imports:ImportRecord[],nextAfterActivity:uint,complete:boolean}` |
| `continue_import` | `{clientActionId:string,conversationId:string,expectedRevision:positive,strategy:"exact"\|"seed"}` |
| `continue_result` | `{conversation:ConversationDescriptor,import:ImportRecord,state:"submitted"\|"unconfirmed"\|"failed"}` |
| `error` | `{code:ErrorCode,retry_after_ms:uint\|null}` |
| `trusted_add_auto_offer` | r7 adapter §8: exact group-create (negotiated r7 only) |
| `trusted_add_auto_offer_result` | r7 adapter §8: exact OfferBundle (negotiated r7 only) |
| `trusted_add_auto_authorization_get` | r7 adapter §8: P & `{binding:gateway}` (negotiated r7 only) |
| `trusted_add_auto_authorization_result` | r7 adapter §8: `{authorization:Authorization\|null}` (negotiated r7 only) |
| `trusted_add_auto_approve` | r7 adapter §8: Signed<auto-approve> (negotiated r7 only) |
| `trusted_add_auto_approve_result` | r7 adapter §8: `{approval_hash:hex32}` (negotiated r7 only) |
| `trusted_add_auto_cancel` | r7 adapter §8: Signed<cancel> (saved r7 participation; rollback-safe cancellation) |
| `trusted_add_auto_cancel_result` | r7 adapter §8: `{group_id:hex16}` (saved r7 participation) |
| `trusted_add_auto_device_added` | [r7 adapter §8.1](extensions/trusted_add_auto_v1_r7_adapter.md#81-ordinary-encrypted-device-added-delivery): exact DeviceAdded, C→all current devices only after every recipient negotiated r7 |

ScopedFence uses the app ledger UUID grammar for deviceId/generation and a
safe nonnegative capabilityRevision. Every device-originated App operation,
including `actions`, `app_ack`,
management, capability, protocol and media, MUST carry `scope`. Connector
derives the allowed fence from the authenticated envelope sender's durable
endpoint→app-device mapping, never from claimed body/query IDs. Pairing creates
a new app deviceId/generation and initial capability revision; connector sends
`device_scope` after membership_result under the new epoch before accepting
requests. Connector results/events use `scope:null`; device_scope identifies its
target explicitly inside encryption. Capability changes compare the old scoped
revision, atomically update it and return the new fence in device_scope.
Body/query deviceId, generation or revision, where present, MUST exactly match
that scope. Stale/mismatched fences fail `forbidden` before dispatch and again
after awaits. Actions and ACKs inherit the same fences even without query fields.

Membership prepare is keyed by binding+clientActionId and fingerprint of its exact
parameters. Connector allocates one random plan_id, never inferred from a list
predecessor. Exact prepare retry returns the same plan and terminal state if
cancelled; changed retry fails
idempotency_conflict. Plan pins predecessor/next epoch/remove/add set. Proposals
carry plan_id and are accepted only for that active plan. Once all proposals
are collected, the ready plan fixes the candidate ListBody. Its candidate_hash
is null until the owner-signed commit is first validated, then atomically pins
SHA256(C(SignedList)) with the committed receipt. No separate owner submission
round trip is implied. Commit carries plan_id plus that exact SignedList;
validate the prepared set,
proposals and owner signature before CAS. Exact commit retry returns the saved
result, even after activation; changed list or wrong plan fails revision_conflict.
This receipt is returned by reconciliation in the new epoch, never by admitting
an old-epoch envelope. Cancellation by preparing endpoint or owner is idempotent,
terminal and durable, erases staged private keys, and cannot undo committed
plans. Cancelled IDs cannot be reused; a new plan needs a new clientActionId.
Only one active plan per predecessor may reach CAS.

App allocates a random hex16 mediaActionId **before** media_intent, persisting it
with clientMessageId and the complete immutable intent+manifest. Connector never
allocates it implicitly. Exact retry returns the saved upload state; changed
intent/manifest under that ID fails idempotency_conflict. All later status,
cancel and send operations use that same ID. New bytes require a new file key,
file_id, mediaActionId and clientMessageId; an uncertain upload is reconciled,
never silently reallocated. Upload alone cannot create a conversation.

Device originates requests; connector originates results/events/live/manifests.
Membership remove arrays have unique IDs, at most 32; proposal arrays at most 33.
Prepare and key_proposal normally use old-epoch Apps; §11 recovery plans,
proposals and commits use the independent signed exchange when a stream is
blocked. Both use the same plan/CAS and owner approval. Commit activates the
new epoch atomically. pair_offer is accepted only from a current
workflow-flagged device with
explicit display consent.
Its QR response is NOT an App: use bootstrap `kind:"pair",operation:"offer"`,
with body QR, signed by pinned connector key and HPKE-wrapped only for the
requesting admin's current encryption key. Ordinary-stream broadcast rules do
not apply to this one bootstrap response. It uses a fresh header ID, seq=1,
epoch=1 and the bootstrap pair frame's new pair_id; verify the active list's
admin request correlation and pinned connector signature before showing it.
Connector keeps `clientActionId → pair_id/requesting admin` for exact retry and
refuses offer delivery to any different endpoint. A local console may instead
show the QR without transmitting it. No QR secret enters an ordinary App
broadcast, mailbox plaintext or non-admin recipient's wrap. New device then
scans it and runs the full proof/SAS flow; receipt of an offer alone never adds
a member.

`media_manifest` is an encrypted attachment to the authorized matching media
event and shares its media ID; it grants no new route authority. Old preview
credentials, hosted preview endpoint and plaintext UploadHeaders have **no**
E2E equivalent. App reads previews locally. Media intent carries filename/MIME/
plaintext length/hash inside encryption, replacing those HTTP headers.

Except pairing, DeliveryAck and the separate public recovery hint/exchange, all content
plaintext is App. Body type violations,
unknown metadata/capabilities, cross-conversation reply/edit/prompt targets,
stale revisions or forged routes fail before action commit. Embedded app-v3
query device ID/generation are app registry IDs, not hex endpoint IDs; connector
keeps their exact mapping. Transport key IDs do not replace generation fences.

Additional embedded bounds: IDs/targets keep v3's 1–200 scalars, titles 120
scalars, body strings fit the payload cap, capability lists ≤64 entries each
≤64 ASCII characters, accept lists same, source ≤64 bytes, imported pages ≤100,
prompt options ≤32 each label ≤1024 bytes, filename/MIME limits in §15.
Unknown nested keys MUST fail according to the frozen ledger. The reference
crypto functions accept arbitrary canonical payloads to make interop reusable;
full v3 semantic validators are an integration requirement, not supplied here.

## 14. Conversations, import and continuation

Connector owns an unbounded logical conversation registry, paginated and subject
to storage quotas, not a 32-channel topology cap. Exhaustion is explicit; do not
silently prune identities. One physical root serves many conversations.
New `threadId=conversationId`; draft IDs are v3 UUIDs (versions 1–5, RFC variant).
Connector first normal send_text/send_media atomically creates a conversation.
Replies, prompt answers, Stop, arbitrary stock output and uploads cannot create
one. Preserve root/child migration routes, dm/group chat type and owner ID exactly.
Never substitute an internal Hermes session ID for conversation route identity.

All names, parent links, job IDs, revisions, route triples and session IDs are
encrypted. The mailbox does not allocate one channel row per conversation.
Connector maps `channelId` to stock `source.chat_id`, `threadId` to
`source.thread_id`, retaining stable chat_type and profile-specific user ID.
Stock replies MUST match an authorized parent/thread tuple before projection.
Cron `jobId` comes from authenticated metadata.job_id, not display wrapper text.
Flat cron messages remain on their true route. `attach_to_session` creates a
new seeded handoff thread; do not pretend it is the execution session.

Keep v3 list snapshots/topology revision, tombstones, expectedRevision CAS,
parent identity, unfiltered gateway-wide event cursors, gap evidence, media
responsibility and safe contiguous event ACKs. Complete snapshot reconciliation
only; partial pages cannot mark missing. Delete means app-side tombstone, not
Hermes history/files/jobs/memory deletion. Rename metadata and `/title` are two
separately tracked durable stages; slash-command uncertainty stays unknown.
Branch is stock `/branch --here`, not automatic new sibling. Rollback controls
MUST NOT remove local history or bypass stock safeguards. Engine/profile change
starts a different conversation and preserves original transcript.

Import record exact shape:

```ts
type ImportRecord = {conversationId:string, hermes_session_id:string,
  profile_binding:gateway, source:string|null, resume:"exact"|"seed_only",
  read_only:boolean, snapshot_hash:hex32, imported_at:uint};
```

conversationId is a v3 UUID, Hermes session ID is opaque ≤200 scalars, source
≤64 bytes. Import runs only against this binding's profile-selected database.
Use real `hermes sessions export` JSONL, `--newer-than` for activity selection,
not console-engine export (no such filter). A match is a **whole session**
snapshot, not a message delta. Dedup by `(binding,hermes_session_id,snapshot_hash)`;
merge edits/state carefully rather than append duplicate messages. Store legacy
null profile/route fields as unknown; never infer other-family access. Attachments
are not copied by that export: show unavailable unless connector separately
collects authorized files. Never follow exported arbitrary paths or URLs as
permission. The mailbox receives only the encrypted projection, not JSONL.

Default is `seed_only` and read-only imported transcript. `continue_import` with
`strategy:"seed"` creates a fresh UUID thread carrying selected imported context,
marks its origin/source and keeps the original unchanged. No tool action is
replayed by importing tool-call text. Context is data, not a command grant.

Exact imported-session continuation is unavailable in v1. `strategy:"exact"`
MUST fail `unsupported_operation` before any Hermes admin config or command.
Keep that enum value reserved for explicit refusal; no broad admin grant is
requested at pairing. Only read-only import and explicit `strategy:"seed"` are
admitted. Any future exact continuation needs a new reviewed capability and
profile/route scope design. continue_result submitted means new seed command
admission, never proven tool execution.

## 15. Media

File keys are independent random 32 bytes. Exact manifest (sent ONLY encrypted):

```ts
type MediaManifest = {v:1,binding:gateway,epoch:positive,file_id:hex16,
  key:hex32,nonce_prefix:hex8,size:uint,chunk_size:65536,chunks:positive,
  sha256:hex32,filename:string,mime:string};
```

Filename ≤1024 bytes (display only, never a path); MIME ≤255 ASCII bytes.
`size ≤ 104857600`; `chunks=max(1,ceil(size/65536))`, at most 1600. sha256 is of
the entire unpadded plaintext. v3 MediaDescriptor.mediaId equals file_id; the
connector checks descriptor's size/hash/name against this manifest. Rewriting
media metadata after upload is a new file identity/key, not a mutable blob.

For i=0..chunks-1, expected plaintext length is 65536 except final
`size-i*65536` (zero for empty file). Right-pad with zeros to 65536. Nonce is
`nonce_prefix || I2OSP(i,4)`. Chunk AAD exact object:

```
D("media") || C({binding,epoch,file_id,index:i,chunks,size})
```

Encrypt with AES-256-GCM(file key,nonce,AAD); chunk bytes always 65552.
Chunks are stored/sent as raw bytes, not hex; vector JSON uses hex for inspection.
Mailbox URL identifies only binding, file_id and numeric index. Reject wrong
length/index, duplicate changed bytes, gaps, total/count mismatches, nonzero pad
and failed tag. A manifest binds count and size; truncated/reordered/mixed files
cannot pass full verification. Release the complete file to permanent storage
or other apps only after all chunks and full SHA-256 verify. Private temporary
staging may decrypt a chunk only after its tag verifies. No unverified playback.

Never encrypt changed chunk bytes with the same file key+nonce prefix. Resume
resends identical sealed chunks; an uncertain rewrite requires a new file_id,
key and prefix. Revocation creates fresh files for future uploads; already
shared manifests/keys are not recalled. History resharing needs explicit consent.
Connector creates thumbnails/previews as distinct files with fresh IDs/keys and
manifests. No hosted thumbnailer, EXIF parser or antivirus receives plaintext.
Original metadata can remain sensitive; thumbnail processing is an endpoint duty.
Delete/expiry covers chunks, partial uploads and references; physical deletion
is distinct from cryptographic revocation. Orphan uploads expire within 24 h.

## 16. Mailbox transport and retention

Normative minimal transport: TLS WSS `/e2e/v1`, one authenticated binding per
connection. TLS HTTPS under `/e2e/v1/blobs/:binding/:file_id/:index` carries chunk
PUT/GET with the exact session-bound proof below; only sealed bytes and fixed sizes.
No plaintext app-v3 URL/query/header is forwarded. Connector-originated outbound
connections suffice; no public inbound connector port is required.

All WSS frames UCJ-1; exact shapes (plus the recovery frames/fetch/batch in §11):

```ts
type AuthChallenge = {v:1,origin:string,binding:gateway,endpoint:hex16,
  nonce:hex32,issued:uint,expires:uint};
type ChallengeFrame = {type:"challenge",body:AuthChallenge};
type AuthFrame = {type:"auth",provider:"device-key"|"supabase",
  challenge:AuthChallenge,signature:hex64,token:string|null};
type Authenticated = {type:"authenticated",session:hex32,expires:uint};
type BlobReserve = {type:"blob_reserve",file_id:hex16,chunks:positive,recipients:hex16[]};
type Publish = {type:"publish",envelope:Envelope};
type Fetch = {type:"fetch",epoch:positive,sender:hex16,after:uint,limit:uint};
type Batch = {type:"batch",envelopes:Envelope[],more:boolean};
type Stored = {type:"stored",id:hex16,hash:hex32,expires:uint};
type Erase = {type:"erase",epoch:positive,sender:hex16,through:uint};
type Register = {type:"register",list:SignedList};
type ListFetch = {type:"lists",after_epoch:uint,limit:uint};
type ListBatch = {type:"list_batch",lists:SignedList[],more:boolean};
type TransportError = {type:"error",code:ErrorCode};
```

`origin` is fixed canonical TLS origin ≤2048 bytes (scheme+host+optional port),
no path other than `/`; challenge uses a fresh nonce, ≤60 s lifetime and is
consumed once by the verifier. `endpoint` must appear in verified registered
list, or be the provisional connector restricted to bootstrap/Register only. Signature covers D(transport-auth)||C(challenge), using that endpoint
signing key; check exact connection origin, binding and expiry. TLS transport
identity alone never replaces E2E pins. Register may occur during completed
pairing over the bootstrap-limited session; it grants no app authority until
list commit. Mailbox MAY verify the chain to limit abuse; endpoints MUST verify
it themselves. token is null for device-key, existing hosted access token for
supabase (≤8192 bytes); it MUST NOT be persisted in protocol logs/frames at rest.

After successful Auth, mailbox issues Authenticated with a random 256-bit
session ID, bound in server state to that WSS connection, provider principal,
TLS origin, binding, endpoint, current epoch and expiry (at most 10 minutes).
It is not a bearer token. WSS close, expiry, logout or membership change
invalidates it and all outstanding blob proofs. HTTPS goes to the same origin.

```ts
type BlobProofBody = {v:1,session:hex32,origin:string,binding:gateway,
  endpoint:hex16,epoch:positive,method:"PUT"|"GET",file_id:hex16,index:uint,
  digest:hex32,nonce:hex32,expires:uint};
type BlobProof = {body:BlobProofBody,signature:hex64};
```

Before upload, authenticated WSS BlobReserve creates the immutable binding+file_id
storage reservation: uploader is the authenticated endpoint, epoch is current,
chunks is 1–1600 and recipients MUST be the exact current envelope recipient set
for that uploader. Exact retry returns the saved reservation; a changed tuple
fails idempotency_conflict. Store no plaintext manifest. This reservation is
mailbox metadata, not an endpoint content grant. It produces PUT grants for the
uploader and GET grants for those recipients. For an app-device uploader, GET
also permits the owner's paired app devices in the reservation's epoch: the
connector forwards the original manifest in encrypted `media_manifest` envelopes
with the matching authorized media event. This includes the uploading device.
Derive this additional read audience from the verified same-epoch device list,
including for existing connector-only reservations; do not rewrite the immutable
reservation or change BlobReserve's recipient set. No added-device history grant
or key redistribution is implied. Deny guessed files even with a valid proof.
Each grant retains the immutable reservation.chunks for both
PUT and GET. Reservation bytes/count consume quota before allocation.

For each HTTPS request the endpoint signs D(blob-auth)||C(body) and sends
`Authorization: UnboundBlob <unpadded-base64url(C(BlobProof))>`. No query/auth
cookies or reused WSS headers authorize blobs. Header is at most 4096 bytes;
canonical-decode and enforce exact fields. method, binding, file_id and index
MUST equal actual method/path, with no query/redirect; index 0–1599 AND
index < reservation.chunks for the granted binding+file_id, for both PUT and GET.
The global limit alone does not authorize chunks outside the reserved range. PUT digest
is SHA256 of the exact 65552 sealed body bytes; GET digest MUST be all-zero
hex32 and has no body. Server verifies PUT digest before accepting bytes.
Nonce is fresh random hex32 per request and single-use within the session;
consume it atomically before storage/read. Retry uses a fresh proof/nonce but
the same sealed bytes. expires is at most 60 seconds ahead and no later than
session expiry; check server time and current session/principal/list on every
request. Verify signature with the registered endpoint signing key. GET permits
only files in the read audience defined above in this binding and reservation
epoch; PUT permits the registered
uploader only, after storage reservation. Proof is authentication, not a grant
to any guessed file_id. Endpoint independently verifies media tags/hash.

ListFetch returns a contiguous public signed-list chain after after_epoch,
limit 1–32; ListBatch ≤1 MiB. Lists are public crypto metadata, still verified
against pinned predecessor/root, not against mailbox's idea of current epoch.
A returning survivor may authenticate with its stable signing key to retrieve
missed list transitions; this never authorizes old-epoch app publication.
Removed endpoints get no network authority; lists alone contain no content key.

Fetch limit 1–100 and at most 1 MiB response bytes; Batch is not authority for
order, completeness or epoch. Stored means only mailbox accepted exact bytes;
hash is SHA256(C(envelope)), expiry is server time and may only shorten retention.
Duplicate ID with changed bytes MUST be refused by honest mailbox.
Erase is an authenticated **storage request**, not a forged endpoint ACK; only
a device can erase its delivery copies, connector only its upstream copies.
Deletion of shared blobs requires every current recipient's delivery/media
obligation settled, or explicit endpoint deletion, or expiry. Register/Fetch/
Erase/Stored cannot mutate endpoint crypto state. Frame limit 1 MiB with each
Envelope separately capped; Auth/Register ≤40 KiB, Fetch/Erase ≤1 KiB.

Untrusted frames claiming a missing range never advance an endpoint high-water
mark. The connector retains its durable content/action log independently of
hosted deletion; expired stream requires §11 repair. Rate/entitlement policy
may reject admission but never force plaintext fallback or key disclosure.
Self-hosted SQLite and cloud Durable Objects implement this identical interface.
SQL transactions, crash ownership and durable write receipts remain adapters.

| Hosted data | Maximum retention and rule |
| --- | --- |
| Ciphertext envelopes and routing metadata | 28 days since mailbox admission; earlier on verified obligations/deletion |
| Referenced encrypted media | 28 days; earlier when settled/deleted |
| Unreferenced or unfinished media | 24 hours |
| Consumed pairing route IDs | 10 minutes after original expiry; no pairing secret stored |
| Public signed lists/tombstones | Active binding lifetime; erase within 24 h of binding deletion |
| Push hints and tokens | Hint ≤24 h; token only while device enrolled, revoke/delete within 24 h |
| Content-free access/security logs (IDs/IP/time/size/code) | 7 days; no auth tokens or packet bodies |
| Storage backups holding above data | At most 7 further days after deletion/expiry; disclose this bound |

These are upper bounds on honest hosted retention, not proof a malicious host
erased copies. Self-host MAY choose shorter retention; longer must be an explicit
owner setting with visible leakage impact. No content telemetry under any mode.
Cleartext surface is limited to protocol constants, crypto public keys/signatures/
encapsulations, opaque IDs, epochs/sequences, timestamps, bucket/chunk sizes,
notify_class and necessary transport/auth status. It contains no conversation ID;
one binding's multiple conversations are indistinguishable by explicit routing,
though timing/size patterns can correlate them. Account/endpoint/network linkage
is inherently visible to hosted auth and push providers; see threat model.

## 17. AuthProvider

This is mailbox admission, not a content key source or membership authority.
Implementations use this logical interface (not a new package):

```ts
interface AuthProvider {
  challenge(origin:string,binding:gateway,endpoint:hex16): Promise<AuthChallenge>;
  verify(frame:AuthFrame,now:uint): Promise<Principal>;
  authorize(principal:Principal,operation:"register"|"publish"|"fetch"|"erase"|"blob",binding:gateway): Promise<boolean>;
}
type Principal = {subject:string,binding:gateway,endpoint:hex16,expires:uint};
```

subject is internal bounded opaque text ≤200 bytes, not displayed in frames.
`device-key` is default for account-free self-host: verify challenge signature
against the console-paired signed list (or bootstrap-only provisional record),
binding and endpoint; no Supabase needed.
`supabase` validates existing JWT issuer/audience/signature/expiry/account and
binding entitlement **plus the same device-key proof**. Account recovery alone
cannot reset E2E pins. Tokens only in authenticated TLS auth exchange, not URLs.
Device list revocation invalidates admission and closes old endpoint sessions.
Failure to authenticate blocks network use, never derives substitute keys.

## 18. Platform key handling and notifications

Device-key push target registration is defined in [mailbox_push_v1](extensions/mailbox_push_v1.md).

Mailbox push carries only neutral `{v:1,binding:gateway,device:hex16,epoch:positive,
cursor:uint}`. Cursor is an untrusted fetch hint, no content/event ACK authority.
Use no conversation name, filename, session ID, preview or media URL in FCM,
APNs or UnifiedPush. Authentication key lifetime and background key access must
allow fetch under current binding without foreground UI. A failed/expired auth
session produces a generic notification, not plaintext fallback.

Android: encryption/signing private seeds wrapped by Android Keystore-backed
keys usable **after first unlock following reboot**, without biometric or
user-presence check on each decrypt. Do not require per-use biometric auth for
background-preview keys. Before first unlock: generic hint, queue bounded work,
no preview. A headless job after first unlock must load protected key/list/pins,
fetch and verify current messages, then locally build the notification. A UI
lock can protect app entry but cannot simultaneously promise no background-key
access. Do not claim X25519/Ed25519 hardware support where the platform only
wraps software seeds. Never store raw seeds in device-protected pre-unlock files.

An iOS Notification Service Extension uses a dedicated shared Keychain access
group and App Group store for minimal signed list, crypto state and hint queue.
Use `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, no per-decrypt biometric
requirement; do not sync private keys via iCloud. It fetches sealed envelopes,
verifies signatures and decrypts a bounded preview. Time/memory exhaustion or
locked-before-first-unlock yields generic text. iOS does not guarantee a wake
or extension completion. Foreground later reconciles durable history.

Both platforms MUST serialize shared state across foreground/headless/extension
actors with transactional storage and a single work lease. V1 background work
uses **cache only** ownership: after envelope auth and media-free preview decode,
it may atomically cache the encrypted-at-rest preview, full exact sealed envelope
and its hash keyed by binding/epoch/sender/seq/ID. It MUST NOT change stream
through, app cursor, event/media ACK or action state. A higher sequence may be
cached but MUST NOT be shown until its prefix has been committed by foreground.
Foreground always performs normal current-list/auth/order admission and durable
full-payload commit; only that transaction marks cache delivered/removes it.
Crash before cache commit loses only preview; crash after cache commit leaves
through unchanged; crash during foreground commit either keeps cache+old through
or commits full content+new through atomically. Notification IDs derive from
envelope identity to avoid repeat banners after a restart. Cache loss never
loses content or advances receipt state. TTL ≤24 h and ≤32 entries/8 MiB per
binding; evict cache only, never receipts. Native adapters still need crash tests.

All hint-driven work (foreground, headless and NSE together) MUST share this
persisted per-binding budget. In each fixed 60-second window: at most 4 fetches
(each ≤1 MiB/100 envelopes), 128 signature checks and 32 decryptions; ≤1 in-flight
worker. Recovery verification and blob work triggered by hints count too. Count attempts, including invalid data, before doing the work. A bounded
fetch batch's unused envelopes wait for later windows. Suppress identical
(binding,device,epoch,cursor) hints for that window; authenticated envelope hashes
already processed are no-ops under receipts. Never trust a cursor to fetch an
arbitrary range/URL. Failure backoff is 1,2,4,8,... seconds capped at 300 seconds,
persisted/shared; only a successful authenticated fetch clears failures. A
restart, clock rollback or another actor MUST NOT replenish the budget early;
use a shared monotonic window deadline, keeping the previous exhausted window
when wall clock moves back. Retries remain under the same window limits. A
user-started foreground sync may continue in later windows, never bypass these
limits. Exhaustion/extension deadline gives generic notification, no content
fallback. Background tests need physical devices; byte vectors cannot prove OS
key availability, locks or wake behavior.

## 19. Mode pinning and errors

At successful pairing, persist `legacy` or `e2e_v1` as binding mode. The flows in
this document issue only e2e_v1 QRs. Legacy is an explicit separate enrollment
with visible content-access disclosure. Existing legacy gateway migration
creates a new E2E binding/explicit re-pair. Never reinterpret legacy stored
ciphertext as E2E, nor silently fallback on unsupported version, HTTP 404,
expired credential, unknown keys, parse/tag failure or missing preview.
E2E gateway refuses all plaintext actions/events/media/previews regardless of
HTTP success. User may separately enroll legacy but cannot switch a pinned
binding in place. Backup restore preserves the mode and enters re-enrollment.

Errors are codes only; no received plaintext/keys/URLs in error strings or logs.
Endpoint-facing encrypted error body is §13. Pre-auth transport errors use
TransportError, no detailed crypto outcome. Unknown errors are hard refusal,
not a capability fallback.

| Code | Meaning / handling |
| --- | --- |
| `invalid_encoding` | Noncanonical/invalid UTF-8/JSON; reject |
| `invalid_shape` | Unknown/missing/wrong fields; reject |
| `limit_exceeded` | Size/depth/count exceeds bound; reject |
| `unsupported_version` | Wire/crypto version unknown; re-pair/upgrade explicitly |
| `unsupported_operation` | App operation not negotiated; show unavailable |
| `downgrade_refused` | Mode differs from pin or plaintext on E2E; block |
| `invalid_key` | Invalid/all-zero DH/key length; reject |
| `invalid_signature` | Endpoint-local signature failure; reject |
| `invalid_envelope` | External generic signature/tag/key failure; reject |
| `untrusted_signer` | Not authorized by pinned chain; reject |
| `recipient_mismatch` | Wrong/missing/extra recipient or key ID; reject |
| `stale_epoch` | Old/wrong epoch; fetch verified chain, never reset pins |
| `list_rollback` | Epoch/hash regression/fork; recovery review |
| `rotation_required` | Survivor encryption keys reused; stage fresh proposals |
| `revision_conflict` | List/conversation CAS lost; reload verified state |
| `pair_expired` | QR expired or lifetime invalid; new QR |
| `clock_skew` | Peer issue time exceeds local time by >60000 ms; diagnose `clockSkewMs` and correct clocks |
| `pair_used` | One-use ID already consumed for different transcript; new QR |
| `pair_proof_invalid` | MAC/signature/SAS/confirmation failure; abort |
| `sequence_gap` | Missing prefix; bounded buffer/fetch, no execution |
| `replay_rejected` | Old sequence with no exact saved receipt; reject |
| `sequence_exhausted` | Counter full; owner-authorized epoch transition |
| `idempotency_conflict` | Same identity, changed action/bytes; reject |
| `stream_reset_required` | Separate signed recovery hint; owner rotation/snapshot only |
| `prompt_outdated` | Reviewed prompt version/owner/option no longer current; refuse |
| `recovery_blocked` | Complete action ledger/fresh witness not proven; no dispatch |
| `outcome_unknown` | Dispatch/timeout uncertain; reconcile, never auto repeat |
| `unauthenticated` | Missing/expired admission proof; renew auth only |
| `forbidden` | No binding/operation grant; refuse |
| `quota_exceeded` | Resource exhausted; keep protection state, refuse new work |
| `temporarily_unavailable` | Retry same identity with bounded backoff |

Frozen app-v3 conversation/media codes remain valid inside encrypted errors,
including conversation_not_found, conversation_deleted, topology_changed and
revision_conflict. Never include IDs/content as error-code suffixes. Validate
ErrorCode against this table plus the frozen v3 declared error set.

## 20. Conformance and implementation boundary

Two stacks MUST agree on official HPKE base-mode secrets/encryptions and shared
fixture envelopes, list signatures, SAS, role proofs and chunks. Negative cases
must reject changed header/wrap/tag/signature, replay/reorder, list rollback,
expired pairing and downgrade. Fixed random inputs are test-only hooks.

The reference supplies crypto, list verification, pairing transcript derivation,
strict envelope validation, a sequence/ID checker, chunks and pure review-contract
state helpers. Recovery witness authenticity/rollback-witness flags (after rebuilding the hash chain), scoped
registry mappings, ready membership hashes and blob session/grant records are
trusted adapter inputs, never self-asserted network fields. The helpers enforce
comparisons and retry rules; they do not implement those adapters. It is not a
production connector, mailbox, device manager, full App validator, native key
store, transport auth implementation, transactional stream/action ledger or
pairing UI. Constant-time crypto operations are delegated to WebCrypto and
Dart cryptography; references are not side-channel-hardened key managers.
Integrations must implement every state and persistence rule above and pass
crash/recovery/native tests before claiming end-to-end product support.
