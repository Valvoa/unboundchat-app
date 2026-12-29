# Rationale and review notes

This draft pins the approved HPKE suite. Bun WebCrypto and the existing Dart
cryptography package can both run X25519, SHA-256/HMAC, AES-256-GCM and Ed25519.
The shared vectors prove those bytes work together without a new dependency.
They do not prove a product's persistence, wake behavior or endpoint isolation.

## Encoding and envelope

UCJ-1 uses strict JSON with sorted ASCII field names, safe nonnegative integers,
lowercase hex binary fields, exact key sets and canonical UTF-8 strings. JSON
is already available in both stacks. Restricted types avoid float/JCS edge
cases. We reject alternate byte spellings rather than sign parsed-but-different
messages. Hex doubles binary size; envelope limits account for it. Raw media
chunks avoid that overhead for files.

Deterministic CBOR could be smaller, but would require a canonical encoder and
strict parser in both stacks with no available new dependency. Ordinary JSON
without canonical rules makes cross-language signatures brittle. Arbitrary
RFC 8785 JSON numbers are unnecessary here. UCJ-1 is a small protocol profile,
not a claim to implement all RFC 8785 inputs.

One random content key encrypts a message once. HPKE wraps only that key per
recipient. Ed25519 covers the full result because HPKE **base** mode does not
authenticate the sender, and any recipient who knows CK could otherwise forge
content to another recipient. Binding, epoch, recipient keys, sequence, size
and notification class are bound to both signature and AAD. Fresh HPKE contexts
are discarded after sequence zero. No custom DH-based cipher replaces HPKE.

## Alternatives

For explicitly negotiated automatic add, physical transfer of the bearer code
replaces comparison of two trusted displays. The owner preauthorizes one fresh
endpoint by creating the offer and still signs the exact committed membership
after independently verifying the proofs. This reduces interaction but
intentionally gives up enrollment and intended-agent authentication after code
disclosure: a live-code holder can auto-join or impersonate a counterfeit root.
Fast-HKDF 65-bit code records remain offline guessing oracles. The 120-s original
deadline, single grouped reservation, encrypted all-device notification and
genuine owner revocation limit exposure; they establish no physical identity
and cannot recall disclosed content. Legacy modes retain explicit SAS and the
fixed-nonce commitment. Independent siblings preserve exact r6 bytes; r7 binds
mode in authenticated objects and domains. A separate signed plan-start permits
survivor staging before the final plan can bind the signed successor hash.
See [trusted automatic add r7](extensions/trusted_add_auto_v1_r7.md).

| Option | Why not this phase |
| --- | --- |
| MLS (RFC 9420) | Strong group epoch/forward-secrecy tools, but a larger group state machine and implementation burden; no reviewed existing Bun/Dart implementation under the no-new-dependency constraint. Revisit for larger device groups or stronger group recovery requirements. |
| Signal double ratchet | Stronger message-level forward secrecy and healing, but N device-to-connector ratchets need persisted skipped keys, resync and multi-device session management. Background decrypt and restoring state need a separate design; hand-rolling it here would be unsafe. |
| Matrix Megolm | Efficient group fanout/history sharing, but sender session-key sharing and key backup add more machinery; compromise of a shared session key exposes that session. It does not meet this phase's simple independent recipient-wrap goal better. |
| HPKE authenticated mode | Does not replace application sender signatures or signed membership; signing and DH identities would need extra key rules. Base+Ed25519 makes authorization uniform and uses the mandated suite. |
| Shared binding-wide AES key | One removed device would retain the key; weak sender authentication and history isolation. Per-message keys and per-recipient wraps make authorized recipient sets explicit. |
| Hosted preview decryptor | Directly breaks the mailbox boundary. Endpoint headless/NSE decryption is required. |

This choice has **no per-message forward secrecy** against later theft of the
recipient private key for that epoch. The ephemeral sender secret does not fix
that: attacker computes DH with recorded `enc` and stolen receiver secret.
Membership rotation plus destruction separates past keys only when old copies
are gone. There is no autonomous post-compromise healing. Clean endpoints,
fresh keys and revocation are required. Signing/root compromise needs authority
repair, sometimes a new binding. Claims must say this plainly.

## Ambiguities resolved

These are explicit draft decisions for reviewers, not hidden implementation assumptions.

| Plan wording / gap | Resolution |
| --- | --- |
| "Owner key (first device)" | Separate offline-capable Ed25519 root, distinct from first device's daily signing/encryption keys. Root changes mean new binding. |
| "A connector key" | Independent Ed25519 and X25519 keys per binding. Never reuse keys across family profiles. |
| "One binding per profile / instance" | Binding is the confidentiality and authorization unit. Its devices see all its conversations; no per-conversation membership in v1. |
| "Signed by owner or trusted device" | Owner-only membership in v1. admin is a QR/plan workflow flag, never signing authority. Delegation needs a later explicit revision. |
| "Server console can add" | Console must use recoverable owner authority to sign the new list. Host access cannot silently replace the pinned root. |
| "QR ≤10 minutes" | Connector endpoint/key IDs included for pre-list addressing; 256-bit one-use secret, exact issue/expiry, bounded 60000 ms future-issue checks, transcript/role proofs, both signatures and explicit comparison. No grace extension. |
| "Fingerprint/SAS" | Full SHA-256 Ed25519 fingerprint plus 48-bit, 3×4 hex SAS, derived from secret and full transcript. Both trusted displays confirm. |
| "HPKE envelope" | Base mode seals a fresh content key independently per current recipient, one AES content ciphertext, outer Ed25519 signature. All suite/label bytes pinned. |
| "Revocation rotates future keys" | Every survivor supplies a fresh X25519 key for each list epoch; all message/file keys fresh. Offline survivors wait or must explicitly be removed; no pretending key erasure recalls downloads. |
| "Sequence numbers" | Per binding+epoch+sender, strict ordered commit; connector fanout uses one common sequence. App event cursors are separate. |
| "ACK" | End-to-end encrypted delivery ACK, separate from mailbox Stored and encrypted app-v3 event/media ACK. No ACK-only loop. |
| "Replay/rollback protection" | Durable endpoint pins+hash chain+strict prefix. Backups re-enroll. Fully rolled-back endpoints without any checkpoint cannot detect global rollback. |
| "Duplicate never repeats tool action" | Durable binding/root/action ledger, independent of epoch/device ID. Crash after uncertain stock dispatch stays unknown and is never auto-retried. Exactly-once external execution is not claimed. |
| "Size bucketing" | Message power-of-two buckets 1 KiB–256 KiB; media chunks fixed 64 KiB, last zero-padded. Exact length/hash are encrypted. |
| "Cleartext IDs/timestamps/sizes/notify" | No conversation/session/profile IDs outside encryption. Routing endpoint/binding IDs, epochs, sequences and crypto public material remain visible; transport/account linkage disclosed. |
| "Retention limits" | 28-day ciphertext, 24-hour orphans/push hints, 7-day content-free logs, active-binding registry; backups at most seven extra days. Malicious deletion cannot be proven. |
| "Chunked per-file keys" | One random key/prefix per immutable file; nonce prefix+index; authenticated total/count/index; encrypted manifest plus full-file digest, new keys for thumbnails. |
| "Legacy / e2e_v1 pin" | No in-place or error-based downgrade. E2E re-pair/migration is explicit, all plaintext preview/media routes refused. |
| "Conversations no limit" | No fixed channel/conversation count cap in connector. Paginated logical registry with honest byte/action-identity quotas, not unlimited resources. |
| "Imported Hermes session" | Preserve route vs rotating session distinction. Default read-only; continue seeds a new thread. Exact continuation is refused in v1; only read-only import and explicit new-thread seeding ship. |
| "AuthProvider" | Mailbox admission only. Account-free device-key default; hosted Supabase adds JWT entitlement to the same device proof. Login never grants content membership. |
| "Background decrypt after reboot" | After **first unlock**, not before. Software seeds may be OS-wrapped; no per-decrypt biometric gate. NSE/headless actor needs shared transaction ownership. |
| v3 source missing locally | Include a byte-preserving, hash-labelled snapshot from Phase 1 sibling source. Reuse its shapes and semantics only, not its plaintext HTTP transports/preview credentials. |
| "Spec under Apache-2.0 later" | Superseded: the public source copy uses one MIT license, for the protocol too. |

## Questions for reviewers

1. Is the stated secrecy trade-off acceptable for v1, or is message-level forward
   secrecy a launch requirement? If required, this needs a reviewed ratchet design.
2. Can rotation wait for every surviving device, with explicit removal for an
   offline one? This keeps the key rule simple but makes revoke UX important.
3. Is any admin allowed to add/revoke all peers, or should membership require the
   offline owner only? The revised v1 accepts the reviewer’s owner-only recommendation.
4. Are the proposed 28-day retention, 100-MiB file and 32-device caps right for
   initial cloud service accounting? They are draft protocol limits, not today's relay limits.
5. Where will the owner recovery key and external connector rollback checkpoint
   live? Do not store the always-online root next to the connector keys.
6. Should exact imported-session continuation ship in v1? Default seed-only is
   safer than a broad stock Hermes admin grant; it preserves existing transcript.
7. Who owns native first-unlock/NSE and crash-boundary qualification? Unit vectors
   cannot make those platform guarantees.

## Response to the seven review answers

1. **Accept.** HPKE-only secrecy is suitable for a clearly labelled pilot. A
   broad launch for high-risk users is blocked on a reviewed message ratchet.
   Epoch key theft can open recorded traffic; no stronger claim is made.
2. **Accept.** V1 waits for all survivors. The owner may instead remove an
   unreachable device. Revocation stays staging until the atomic commit.
3. **Accept.** Membership is owner-only now, in text, verifier and vectors. A
   workflow-flagged phone cannot sign a new list. Delegation is future work.
4. **Accept with a limit.** Retention/file/device caps remain. Cost and capacity
   are unverified, so they are ceilings, not a service-capacity promise. New
   work is refused on quota exhaustion; receipts are never evicted.
5. **Accept.** Owner root belongs in a secret store, with an offline recovery copy.
   Action-ledger recovery needs a fresh authenticated checkpoint and complete
   mirrored log off the connector host. A stale export or key rotation cannot
   prove missing actions safe to repeat. Spec §10 defines the proof. No real
   credential or store is created by this reference-only lane.
6. **Accept.** Read-only import plus explicit seeding only. Exact continuation
   fails unsupported_operation before any config change or `/resume` dispatch.
7. **Accept; freeze remains blocked.** Implementation owners are:
   - **Android/app:** branch `feat/p5-app-e2e`, `lib/services/e2e/protocol/`.
   - **Connector storage/recovery:** branch `feat/p3-connector`, `connector/src/`.
   - **iOS Keychain/NSE:** pending a Mac.

   Physical-device first-unlock and power-loss results at every durable boundary
   stay **UNVERIFIED** until those implementations land and their results are
   attached. Reference byte/state tests cannot satisfy the freeze gate.

## Review fixes and why

| Review item | Chosen rule and reason |
| --- | --- |
| High approval binding / approval-change ambiguity | A fresh 256-bit promptVersion nonce names an immutable reviewed record. It changes for action/arguments, options, owner, body or route edits, including reverts. The phone answers with its rendered version; connector CAS checks it. Existing upstream IDs are not evidence of unchanged meaning. |
| Recovery behind a gap | The signed hint and bounded recovery exchange bypass the broken stream for plans, each fresh-key proposal and the owner-signed commit. Recovery only removes members; additions keep the full pairing path. The exchange cannot advance old progress or rotate without the owner. Both stacks complete gap → rotation → encrypted snapshot/history. |
| Dart media nonce | Encode all four big-endian bytes. Public vectors cover 255, 256 and 1599, with wrong-index negatives. |
| Dart envelope rules / UCJ-1 types | Independent strict shape/type/size/version/binding/sender/recipient/key checks precede signature/decrypt. Correct signatures do not excuse wrong scope. Fresh-epoch vectors prove survivors open while removed and old keys fail. |
| UTF-8 BOM | Reject it before decoding; canonical comparison is against original bytes. No second wire spelling. |
| Envelope-ID reuse | Sender-lifetime epoch/sequence/hash index survives rotation and restarts. A known ID at another position is a conflict, even at the very next sequence. |
| Connector restore | Require the complete off-host witnessed action chain, including dispatch uncertainty. Missing proof blocks all dispatch; rotation is not proof. The reference only consumes trusted adapter assertions, not a real storage attestation. |
| App identity fences | A required common scope binds every device request to the authenticated envelope sender's registry mapping. No operation can omit the generation/capability fence. |
| Background preview ownership | Cache only; foreground owns ordered full-payload commit. A preview can never advance through or ACK. Higher sequence cache entries wait behind the prefix before display. |
| Push abuse | Shared per-binding window quotas, hint dedup, one lease and persisted exponential backoff apply across all actors. Restart/clock rollback cannot refill budget. |
| Pair secret cleanup | Erase on success, expiry and cancellation. Keep only transcript hash and receipt for retries. |
| Blob authentication | WSS issues a connection-bound session ID; HTTPS uses an exact per-request signed proof and one-use nonce. IDs alone are not bearer authority. Both PUT and GET require index < reservation.chunks; valid signatures do not expand the grant. |
| Membership retry | Stable plan_id plus exact prepare fingerprint, ready candidate and durable commit/cancel receipt. A predecessor hash alone never selects a plan. |
| Media upload identity | App allocates mediaActionId before the first intent. All retries and later operations keep it; changed content under it is a conflict. |

These are draft wire changes, before freeze. Reference state helpers are
executable contract models. Storage, UI rendering/action correspondence, WSS/HTTP
admission, process locks and native crash safety remain product adapter work.
No review item is treated as proof of native or deployed security.

Second-review state checks accept the first answer/hint/blob nonce, then apply
that exact input again to the same store and to a serialized/reloaded store.
Answers and blob requests are refused; recovery and envelope duplicates do no
work. Reloads copy saved state rather than sharing the old in-memory map.

## Membership removal v1 (review draft, 5. 11. 2026.)

[The additive specification](extensions/membership_removal_v1.md) extends the
membership/transport contract without editing frozen base §7/§16 or any older
extension. Current production admission checks membership before upgrade and
list fetch requires a session; an excluded device cannot obtain its own proof.
Current local deletion erases authority after a bounded best-effort self-leave.

Use the existing owner-signed chain and historical endpoint possession over a
separate HTTPS evidence read, **plus a pinned-connector signature attesting the
exact list hash was durably committed**. Owner signatures authorize candidates;
base recovery cancellation may win before commitment. A captured losing candidate
therefore cannot retire a binding. C certifies only its durable committed archive,
after CAS/terminal winner/key activation, never recovery staging. Historical
backfill needs the retained committed chain; missing history stays unavailable.
Require that pinned-C certificate on the final list of **every nonempty page**,
including containing-only progress. Otherwise a captured cancelled candidate
removing someone else can poison the protected cursor with a losing fork and
block honest retrieval after restart. One final certificate anchors all owner-
verified predecessor hashes in that page; intermediate certificates add no proof.
Stop at first exclusion: no names or later device keys are disclosed, though
intermediate/simultaneous additions reveal their public identities/keys. Permanent
retired IDs make committed exclusion terminal; old containing heads remain
inconclusive. A relay may withhold proof; it cannot manufacture either signature.
A bespoke minimal owner certificate could improve metadata privacy but adds
owner-signing obligations and cannot cover historical revokes without that owner.

Offline deletion retains a **fresh, independent departure key** and immutable,
endpoint-signed seven-day self-leave delegation, public pins and bounded scheduler
state; the normal signing seed is erased with ordinary local authority. Retaining
the ordinary signing seed would preserve session and key-proposal authority even
without X25519 keys. The scoped key permits fresh short-window retries and a
restricted removal-evidence read while granting no normal admission or proposal
signature. Seven days/32 activations, protected storage and generation fences
bound future use; local physical erasure while dormant cannot be guaranteed.
Untrusted post-reboot time expires the record conservatively.

A connector-signed receipt proves durable intent storage, not owner removal.
Closed request-hash-correlated refusals cover capability/anchor/storage races;
unknown timeouts retain the same idempotent intent. An additive five-operation
App table makes notice/poll/owner processing independently implementable without
editing frozen base bytes. Scoped App UUID syntax (versions 1–5, RFC variant)
is enforced in the reference and shared vectors independently of transactional
endpoint/registry mapping and capability-revision rechecks. Only the owner signs removal and survivor rotation.
Unsupported peers retain today's bounded best-effort limit. The final
design specifies once-only, retired-generation notices; runtime translations,
native storage/erasure and cross-stack QA are still qualification work. Benchmark
4095 transitions/128 MiB on low-end mobile and fair shared-NAT quotas before
advertisement: departing's 32×8 page ceiling cannot guarantee traversing the
absolute 512-page history limit. Leave runs before evidence in each departing
activation so proof work cannot consume the opportunity to submit self-leave.
Native QA must exercise backgrounding during the three-second notice, cleanup
failure and late timers racing a fresh pairing generation.
