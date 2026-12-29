# Membership removal v1 round-3 review draft — 2026-11-05

Resolve both round-2 SHIP-WITH-CHANGES findings before freezing:

- P2 cursor commitment: every nonempty evidence page carries pinned-C commitment
  for its exact final list, including containing-only progress; verify it before
  any durable cursor/counter advance. Only empty pages carry null. A cancelled
  containing candidate cannot persist a fork that blocks later honest retrieval.
- P3 scoped App grammar: use valid UUIDs in both upstream positive fixtures;
  enforce inherited versions 1–5/RFC variant syntax while preserving independent
  transactional endpoint/registry mapping and post-await revision checks.

Add 14 tests, one wire fixture, four containing-page commitment negatives and
40 malformed-scope vectors. Six initial regressions fail against round 2,
including actual base recovery cancellation → different committed successor →
serialized app restart → honest retrieval (`cursor_mismatch` before the fix).
Require Leave-first departing activations, low-end mobile/shared-NAT measurements
before advertisement and native notice QA for backgrounding during three seconds,
cleanup failure and late timers against fresh pairing generations.

Round-2 changes retained:

Resolve the independent NO-SHIP findings before freezing this new extension:

- P1 commitment: owner-signed successor chain plus pinned-C signature over the
  exact durably committed list hash. C signs only after membership CAS/terminal
  winner/key activation; public losing recovery candidates cannot retire a device.
  Add closed commitment publication and historical committed-archive backfill.
- P1 departure authority: retain an independent departure key and endpoint-signed,
  immutable seven-day self-leave delegation, never the normal signing seed.
  Only scoped leave and first-exclusion evidence accept it; ordinary sessions,
  ciphertext/list fetch and key proposals do not. Keep 32-attempt lifecycle bound.
- P2 owner workflow: additive closed App table for all five membership leave
  operations, directions, scopes, correlation, negotiation and notice/poll repair.
- P2 refusal: bounded exact-request-hash C→R Refused with closed status/code pairs,
  HTTP mappings, current-connection waiters and unknown timeout semantics.

Fold in worst-case mobile/fairness qualification before advertisement, the
256-page departure versus 512-page absolute progress limit, conservative reboot
expiry, explicit future-use versus dormant physical-erasure guarantees, and the
approved notice design. Persist notices against the retired generation
with observation/dismissal dedup. Journal bound is 72 KiB to accommodate immutable
anchor plus optional public evidence cursor and delegation; no content keys.

Deterministic vectors add commit/delegation domains, correlated refusals and all
five closed App operations. Regression controls against round 1 produced two
failures: captured uncommitted candidate returned verified_removed, and retained
journal seed signed a valid ordinary transport proof. The completed cancellation
regression also runs the base RecoveryStore plan/proposals, lets cancellation win,
reloads C state and rejects the delayed signed candidate. Real relay admission
rejects departure-key proofs and exposes no session/list/ciphertext authority.
This remains protocol/reference evidence, not native persistence qualification,
production bug repair, a completed independent security audit or advertisement.
All base and older extension/vector bytes and their digest pins stay unchanged.

| File | SHA-256 |
|---|---|
| `protocol/extensions/membership_removal_v1.md` | `656fd8bed4e12260f26f6744f33b0309a2f6f9ca3941767ce656488b52fac69d` |
| `protocol/vectors/membership-removal-v1.json` | `d54ee56b6207fe707af01fb4a9aa643b861cbc86961cd80c84a27ae83d5243ea` |

# Trusted add by code relay interoperability — 2026-10-30

Define one revision-6 transport, `trusted_add_code_v1_r6` negotiation, correlated
registration acknowledgements, independent ticket/status/evidence queues and
bounded sealed notices. Specify status HPKE contexts and original-action
`trusted_add_cancel` durable-winner semantics. Frozen revision-2 bytes unchanged.

# Boot pairing installation window — 2026-10-26

Raise only the `boot_pairing_v1` setup lifetime ceiling from 600000 ms (ten
minutes) to 1800000 ms (thirty minutes), including provider creation and install.
Align phone issuance, validation and provisioning wait with relay grants and
connector validation. Shorter legacy setups retain their signed expiry; retries
never extend it. Manual clipboard delivery still issues ten-minute setups to
match its separate capability limit. Manual QR/SAS, the ten-minute post-expiry
route cleanup grace, allocation accounting and exact receipt recovery remain
unchanged. Deploy relay and connector support before phones begin issuing
thirty-minute setups.

# Hosted mailbox idle expiry — 2026-10-26

Add 90-day phone inactivity expiry to `mailbox_delete_v1`, bounded lazy reaping
under allocation pressure, and terminal `mailbox_deleted` client handling.
Connector polling never extends retention. Permanent route/mode pins survive.

# Owner-signed mailbox deletion — 2026-10-26

Add `mailbox_delete_v1`: device-key sessions submit owner-signed, scope/time/nonce
bound deletion proofs; exact durable retries return success after erasure and
allocation retirement. Frozen rev-2 envelopes and vectors are unchanged.

# Hosted ledger witness — 2026-10-25

Add `hosted_witness_v1`: the relay signs ledger checkpoints for e2e_v1 bindings
on our hosted mailbox, with per-host public keys pinned in the connector. The
witness sees only sequence numbers and hashes. An explicit `e2e.witness` still
wins; unknown origins still require one. Rev-2 wire, spec and vectors unchanged.

# Mailbox push registration — 2026-10-25

Add `mailbox_push_v1`: authenticated, account-independent per-device target
registration/clear, strict provider validation, revocation cleanup and bounded
change limits. Section 18 wake payload and frozen rev-2 envelopes are unchanged.

# Manual boot delivery — 2026-10-24

Add manual delivery of boot_pairing_v1 through a checksummed, versioned
clipboard capability. Manual setups share account allocation and expiry limits,
without cloud-provider facts. Existing rev-2 wire/spec/vector bytes are unchanged.

# Draft review changes — 2026-10-20

These changes precede wire freeze. No deployed compatibility is claimed.
Each rule has shared negative cases checked by TypeScript and Dart, except the
native ownership gate, which is deliberately an unmet product qualification.

1. **High: approval binding.** Add promptVersion to prompt/answer/receipt. Mint
   on any reviewed action, argument, option, owner, body or route change. Atomic
   acceptance rejects held stale answers and reused versions.
2. **Medium: recovery behind a gap.** Add a separate connector-signed recovery
   frame with no sequence/progress fields. It asks for owner rotation only.
3. **Medium: Dart media nonce.** Encode index as four big-endian bytes. Add
   positive and wrong-index vectors for 255, 256 and 1599.
4. **Medium: Dart envelope validation.** Enforce exact fields, version, binding,
   epoch, sender, full recipients/current key IDs, lengths and UCJ-1 types/limits.
   Add correctly signed wrong-scope/shape negatives and fresh-epoch decryption
   cases, including removed-device and old-key failures.
5. **Low: BOM.** Reject leading UTF-8 BOM before decode. Add raw-byte negative.
6. **Low: envelope-ID reuse.** Check sender-lifetime ID receipts with epoch,
   sequence and hash. Persist across restarts/rotation. Test immediate and older
   reuse, including the same ID/sequence/hash under a new epoch.
7. **Ambiguity: connector restore.** Require a complete hash-chained action log
   and fresh authenticated off-host witness before dispatch can resume. Missing
   records never authorize retry. Rotation alone cannot unblock dispatch.
8. **Ambiguity: approval changes.** One immutable reviewed record per fresh
   promptVersion; edits and reverts invalidate the old version regardless of IDs.
9. **Ambiguity: app device identity.** Required common request scope matches the
   authenticated envelope sender's registry mapping for every operation, including
   actions/ACK. Result frames are explicitly unscoped.
10. **Ambiguity: background previews.** Cache only. Foreground commits complete
    content and ordered progress atomically. Preview never advances ACK/cursor.
11. **Ambiguity: push abuse.** Set shared per-binding fetch/check/decrypt quotas,
    hint dedup, one lease, backoff and no restart/clock-rollback refill.
12. **Ambiguity: pair secret cleanup.** Erase on commit, expiry and cancellation;
    retain transcript hash and receipt for retries.
13. **Ambiguity: blob auth.** Define WSS session issuance and exact signed HTTPS
    PUT/GET proof, one-use nonce, method/path/digest binding and session revocation.
14. **Ambiguity: membership retry.** Stable plan_id; exact prepare/commit retries;
    terminal durable cancellation; changed/wrong/cancelled commits fail.
15. **Ambiguity: media upload identity.** App allocates/persists mediaActionId
    before media_intent. Exact retries keep it; changed bytes get new identities.
16. **Reviewer answer 3: owner-only membership.** Reject even correctly signed
    device-admin list updates. admin flag now grants QR/plan workflow access only.
17. **Reviewer answer 6: seed-only import.** Reject exact continuation before
    Hermes config/dispatch; retain read-only import and explicit new-thread seed.
18. **Reviewer answers 1/2/4/5/7.** Accept pilot-only secrecy trade-off, all-survivor
    rotation, caps without capacity claims, secret-store/offline root recovery and
    off-host action checkpoints. Native/storage owners and physical/crash tests
    remain required; freeze remains blocked. Implementation lanes are named in rationale.md.

## Second review, revision 2

19. **Medium: recovery completion.** Add the bounded, independently signed
    recovery exchange for plan, each survivor proposal, owner commit/cancel and
    replayable fetch. All bypass a broken App stream. Keep owner-only commit,
    exact removal/proposal matching, fresh keys and shared predecessor CAS.
    Both stacks complete gap → key rotation → encrypted snapshot/history and
    keep old progress blocked. Shared negatives cover signatures, scope,
    missing proposals, changed membership, bounds, ID conflicts and cancellation.
20. **Medium: reserved blob bound.** Both PUT and GET require
    `index < reservation.chunks` in addition to the global chunk limit. Both
    helpers enforce it. Shared validly signed negatives cover index 1599 and
    index equal to the one-chunk reservation; last reserved chunks still pass.
21. **Medium: Dart replay state.** Replace fixture-driven second-answer refusal
    with a store that marks the first answer submitted. Record accepted recovery
    IDs and blob nonces. Both stacks assert first success, then refusal/no-op
    against that same store and a serialized reload, including envelope and
    recovery-exchange receipts. Keep all first-review negatives.
22. **Freeze gate ownership.** Android/app is `feat/p5-app-e2e`
    (`lib/services/e2e/protocol/`); connector is `feat/p3-connector`
    (`connector/src/`); iOS NSE is pending a Mac. Physical-device and power-loss
    results remain **UNVERIFIED** until those land and results are attached.

## Phase 10 additive contracts — 2026-10-20

The implementation freeze of E2E v1 remains intact. All entries below are new
documents/types under the separate `UnboundChat/cloud_v1/` label registry; none
changes existing v1 signed bytes, crypto, messages, device roles or limits.

- [Service grants v1](entitlements/service-grant-v1.md): audience/binding-scoped
  billing signatures, 15-minute tokens, fresh 60-second signed status, durable
  revocation pins/tombstones, owner-proved Cloud linking, shared quota semantics,
  refresh, refund, transfer, deletion and grandfathered Pro boundaries. Grants
  buy service only, with existing endpoint authentication still required.
- [Family policy v1](family/family-v1.md): owner/admin/member roles, addressed
  one-use invites plus member acceptance, owner-signed policy chains, independent
  profile-owner opt-in, coarse metadata allowlist and removal/rotation rules.
  Family roles never substitute for v1 content membership or restore authority.
- [Agent backup v1](backups/backup-v1.md): separate owner-certified X25519 backup
  keys, streamed fixed-size AES-GCM chunks, encrypted manifest, source-signed
  descriptor, HPKE owner wrap, target-bound owner restore proof/key handoff,
  staging/activation rules and the connector `BackupCipher` adapter contract.
- [Threat addendum](entitlements/threat-model-v1.md): billing/family/storage
  adversaries, metadata, rollback, compromise and remaining deployment checks.
- Dependency-free reference modules and public deterministic vectors for all
  three additions, with signature/scope/tamper/replay/reload/rotation tests.
  Existing Dart vectors remain a frozen-v1 regression check; cross-stack Phase
  10 implementations, durable storage, R2 and clean-server restore are not claimed.

## Phase 6 conformance freeze — 2026-10-21

- Reconcile the app-v3 snapshot with its current source for unconfirmed-first-send
  deletion and non-empty rename titles. Keep every Phase 2 E2E amendment intact.
  I01.delete_unconfirmed and I02.rename_empty exercise the real Dart repository;
  TypeScript pins the source paragraph. Null relay-display PATCH remains separate
  from a user rename that must also submit stock `/title`.
- Freeze M01–M13 and nine F case IDs in the shared manifest. Existing cross-stack
  fault IDs keep their spelling. The manifest is a handoff, not native/soak proof.
- Add shared attack recipes for both directions, exact rejection codes, complete
  before/after state hashes, persisted replay reload, prefix repair and existing
  cross-stack privacy canaries. Exact duplicates are successful no-ops; withholding
  cannot itself return an error. Stale approval checks use the production prompt
  validator callback; protocol transport alone does not own app-v3 semantics.
- Freeze all protocol vectors, their Dart fixture copies, new hardening fixtures,
  and the wire specification/snapshot by SHA-256 below. The test inventories files
  too: adding/removing/changing a file requires updating this reviewed table in
  this CHANGELOG. Historical prose entries alone cannot approve changed bytes.

| File | SHA-256 |
| --- | --- |
| `protocol/spec.md` | `31453a47e9b57ffe9f48d98a87f57af9866456f769a45286c809e77bc8b576ed` |
| `protocol/app-v3-contract.md` | `1d94f7e5dfae01aae7172665b8a0cf5c2effc42878ee96fcee8be8d6bac78c25` |
| `protocol/vectors/backups-v1.json` | `83ea7acb9b26996a7b974992420b73ac3075b848f778deee2374d2952044056c` |
| `protocol/vectors/desktop-stream-v1.json` | `7b638b3f1c9acd4ba97f4115498f613e06f8a4930fc66c5c87e4743df56bb551` |
| `protocol/vectors/e2e-v1.json` | `aabcbca5b6f4f8fd68eb6cfe5b17ff5276014acfeb2394b0d1792c38d850aa52` |
| `protocol/vectors/entitlements-v1.json` | `0758d7e60895588aa7355a95d0931e57315343a0df2d4f0ae9d7a403961683d8` |
| `protocol/vectors/family-v1.json` | `b0b221fae9cf04fe9a8ea41246991af1306eae05169705698e4e22e54456ba67` |
| `protocol/vectors/rfc9180-0020-0001-0002.json` | `506136d49ef19d8fb2a68a0464e89b490a36ae496da4fdd51b37d72752d1ff20` |
| `test/fixtures/protocol/backups-v1.json` | `83ea7acb9b26996a7b974992420b73ac3075b848f778deee2374d2952044056c` |
| `test/fixtures/protocol/desktop-stream-v1.json` | `7b638b3f1c9acd4ba97f4115498f613e06f8a4930fc66c5c87e4743df56bb551` |
| `test/fixtures/protocol/e2e-v1.json` | `aabcbca5b6f4f8fd68eb6cfe5b17ff5276014acfeb2394b0d1792c38d850aa52` |
| `test/fixtures/protocol/entitlements-v1.json` | `0758d7e60895588aa7355a95d0931e57315343a0df2d4f0ae9d7a403961683d8` |
| `test/fixtures/protocol/family-v1.json` | `b0b221fae9cf04fe9a8ea41246991af1306eae05169705698e4e22e54456ba67` |
| `test/fixtures/protocol/rfc9180-0020-0001-0002.json` | `506136d49ef19d8fb2a68a0464e89b490a36ae496da4fdd51b37d72752d1ff20` |
| `test/fixtures/hermes_e2e_hardening/cases.json` | `9d7cc9ba03437738666b5c2278bc784e8dd4631b8e5f299d40978a23e292be2c` |
| `test/fixtures/hermes_e2e_hardening/vectors.json` | `5a4b3b2d573baa20b531f6010bf39ef422d43ed98eca0938a6b5655950d4260a` |

## Trusted device add bootstrap extension — 2026-10-21

Approved scope: `trusted_add_v1`, [versioned addition](extensions/trusted_add_v1.md).
Independent security review is pending. README version rules require a separate
extension: the frozen QR and Pair transcript cannot silently gain required fields.
This private, connector-signed invitation pins the owner, exact approved admin
flag and signed chain head. The joiner verifies the full chain before frozen
hello and generates no owner key. Both code checks, owner-only commit, unknown
owner rejection and rotation remain intact. Only new vectors were added. The
freeze test includes the new normative extension and its vector digest below.

| File | SHA-256 |
| --- | --- |
| `protocol/extensions/desktop_stream_v1.md` | `de0292520545b856edee5921d30a43801984d2a6dde8aa11ac4bbd53c62d8c0b` |
| `protocol/extensions/trusted_add_v1.md` | `3f1461ff219ddc6b410eee55ce536563461b9aa5b3e9632afeff35566eb4c0a8` |
| `protocol/vectors/trusted-add-v1.json` | `a2c6c3a3b957e27340838a562e2fd223efa6bdb10233538b4cdda93e729f02b5` |

## Phase 11 desktop stream extension — 2026-10-21

- New review draft [desktop_stream_v1](extensions/desktop_stream_v1.md), with a
  narrowly scoped one-phone recipient subset; no frozen `e2e_v1` byte/state change.
- Signed phone-bound Setup/Ack, fresh HPKE-wrapped stream keys, direction-specific
  AES-GCM keys/nonces, exact next-sequence admission and volatile stream retirement.
- Public deterministic setup/ack/key/frame vectors and replay/gap/epoch/recipient/
  direction/tag/expiry negatives in `vectors/desktop-stream-v1.json`.
- Connector stock display/lease adapter, Watch-first byte gates, clipboard disabled
  both ways, bounded backpressure and an independent priority live-lane seam.
- Relay routing, phone viewer/approval adapter, independent review, native tests and
  performance measurements remain separate integration/release requirements.
- Recovery clarification: retain the last acknowledged handle for reconnect and
  Hand back until a replacement Ack, without restoring input or old keys.
- Generation clarification: each Setup and takeover review uses the exact fresh
  authenticated request generation; failed requests spend their generation and
  gaps are allowed. The active cipher keeps its epoch until replacement.

## Trusted add cancellation clarification — 2026-10-21

The existing `membership_cancel` request also accepts the original trusted-offer
action ID as a cancellation-only plan handle. It never authorizes a membership
change. The correlated authenticated `membership_plan` reply confirms durable
cancellation. Both endpoints keep terminal receipts; copied invitations and
saved chain packets fail after cancellation, including after connector restart.
Frozen base protocol and application operation shapes are unchanged.

## boot_pairing_v1 — 2026-10-22

Add provider-trusted, single-use genesis enrollment. Manual SAS and frozen
revision-2 bytes are unchanged. Copied setup secrets can win the first-use race.

2026-10-23 security note: a spent boot secret is refused, cloud-init caches are
scrubbed after use, and residual copies are bounded by single use and expiry.

| File | SHA-256 |
| --- | --- |
| `protocol/extensions/boot_pairing_v1.md` | `939f51b5b6f76c23ff9d52e01c03b3a132c5c4c14911a43b7bb09610f53dec60` |
| `protocol/vectors/boot-pairing-v1.json` | `48f4251dffa8dcf871aadc9874dafa51f573f9ef5ace4b41ed982375041b4170` |

## Past Hermes history import extension — 2026-10-22

- Add [history_import_v1](extensions/history_import_v1.md), a separate opt-in
  extension for profile-scoped read-only SQLite discovery and paged historical
  events. Frozen rev-2 files and existing vectors are unchanged.
- Add durable endpoint-bound jobs, cancellation/resume receipts, deterministic
  message identities, source-platform metadata and read-only local routes.
- Independent protocol/security review remains required before release.

| File | SHA-256 |
| --- | --- |
| `protocol/extensions/history_import_v1.md` | `f39598525df24ce68c34071d20887f8d27e7f95835f481484661d33d7a4a4a26` |
| `protocol/vectors/history-import-v1.json` | `0c654509f8bbe18cf800ddfecaa9d310802c224a6a5ed580f9ecd5e19d8f702b` |

## Agent model credentials extension — 2026-10-24

Add `agent_credentials_v1`, owner-device-only credential management through the
paired connector. No frozen rev-2 bytes change. Stock headless OAuth capability
gaps are explicit; no Hermes fork or provider-auth reimplementation. Independent
security review remains required before release. Freeze tests:
`protocol/reference/ts/freeze.test.ts`, `agent-credentials.test.ts`, connector
`test/e2e-layer/agent-credentials.test.ts`, and Dart
`test/unit/services/hermes/hermes_agent_credentials_test.dart`.

| File | SHA-256 |
| --- | --- |
| `protocol/extensions/agent_credentials_v1.md` | `b8f4cb0cb47d0bb79c898c3308ffff363a3ffe78931f873ebd5c6b0708eae5f5` |
| `protocol/vectors/agent-credentials-v1.json` | `4b80352a9b6818156d545b0528ec810b4a4db5645e44fed9b30b215e6b5df190` |


2026-10-24 security review fixes: read unexpanded credential status, reject model
environment references, detach gateway restarts, check readiness, and add the
receipted `applied_restart_failed` result / OAuth
`credentials_applied_restart_failed` code. Mutation IDs are caller-owned and
required by the app client. The extension is still pre-release; rev-2 is unchanged.

2026-10-24 round 2: configured status providers carry stored auth method; add
shared typed error vectors and Dart UI failure enums. Use stock pre-save key
probes where provided, preserve unknown timeouts, and distinguish OAuth expiry,
OAuth failure, unauthorized devices, unsupported providers and saved changes
whose restart is unconfirmed. No frozen rev-2 bytes change.

| `protocol/extensions/manual_pairing_v1.md` | `405e8c5fd51da032403deaad9be60adf39009f805f29d98ed5a244e0544aa528` |

| `protocol/vectors/manual-pairing-v1.json` | `06d9ed56d0303da91b277513c6573a665100da34db4e9d4ff68a08881fed9251` |

# Model verification and receipt reconciliation — 2026-10-29

Add receipted `verify` and owner-scoped `status.action_id`; key-only writes defer
restart to the subsequent explicit `set_default`. Frozen rev-2 files are unchanged.

| `protocol/extensions/agent_credentials_v1.md` | `43bf30bf5abb6ac828311878490b5c4920ad9abe7fefdfaba61cfecc6c95569a` |

## Verification revisions and connector credential rotation — 2026-10-29

Qualify verification evidence with the current provider/model/credential revision.
Recognize real answers in all three stock transports and replace explicitly owned
pool rows on correction. Frozen rev-2 bytes are unchanged.

| File | SHA-256 |
| --- | --- |
| `protocol/extensions/agent_credentials_v1.md` | `2bba0d6fe98da545d331b92a9360527f342fb967e147f6a9a63fe9b34c1443c9` |

## Peer-issued timestamp clock tolerance — 30. 10. 2026.

Allow at most 60000 ms future issuance only when the other device issued the
timestamp. Issuer-owned pairing and desktop checks retain strict `now >= issued`,
including when a peer returns the issuer's timestamps in a proof. Phone-owned
boot checks and local manual-code encoding remain strict. Lifetime bounds and
`now < expires` stay unchanged, with no expiry grace. Excess peer skew reports
`clock_skew` and a numeric delta.

Wire fields, signature inputs and cryptographic fixture material are unchanged.
Boot validation vectors now distinguish accepted peer skew from excess skew.
Older peers remain wire-compatible when their original strict clock checks pass;
they still reject future issuance within the newly tolerated range.

| File | SHA-256 |
| --- | --- |
| `protocol/spec.md` | `2d4210e772765dfe6f7a8117a3e886d9b117c875994904f073128527d00e0344` |
| `protocol/extensions/manual_pairing_v1.md` | `d57a88c8cd405d95adc003fd4f5557b54326c1a56c22c97eb633aa993355f130` |
| `protocol/extensions/trusted_add_v1.md` | `8aea332a96a35085f8b585922203214ea68b993c0c0866d7375e7ef861eb4ec5` |
| `protocol/extensions/boot_pairing_v1.md` | `4ea1eed3f1a1b1430aef94840a475a9693136dab65251adffb5d43d55dacad1f` |
| `protocol/extensions/desktop_stream_v1.md` | `a3e993666c38c78599c25f8ce31dcfdba405560ffe2a927508b97bb87f85c18a` |
| `protocol/vectors/boot-pairing-v1.json` | `e6f4abe6ae5e83d6a625b723efbb66726828e86d2d54329877fe4b0943bdd363` |

## Trusted add by code v1, bootstrap revision 6 — 30. 10. 2026.

Add the explicitly negotiated `trusted_add_code_v1` extension without changing
frozen revision-2 QR, envelope, list or base protocol bytes. This reference slice
covers the 16-symbol 2/13/1 code, per-record 128-bit salt and HKDF, exact record
AAD, ticket HPKE contexts, complete offer commitment, transcript/SAS, and every
new signature domain. Deterministic shared vectors are consumed by TypeScript
and Dart; runtime transport, persistence and the enrollment state machine remain
separate implementation and qualification work.

Incorporate the third security review's required changes: the owner-approved
product contract requires B's explicit comparison before A approves (§1, §12,
§14, §16, §18); durable rejection/cancellation intent invalidates the exact consent
generation, survives restart/navigation, serializes with receipt installation
and content admission, and remains fenced even if commit won (§12, §14, §15,
§17). Clarify canonical origin spelling, the terminal-reason allowlist, and null
evidence for pending/unavailable survivor results.

New extension bytes and shared vectors join the existing freeze inventory:

| File | SHA-256 |
| --- | --- |
| `protocol/extensions/trusted_add_code_v1.md` | `07d5469ea542ea0edfdc6ae05619fa69b90e583ffda3f8f53093f966b40c7d93` |
| `protocol/vectors/trusted-add-code-v1.json` | `38ed3a73d82138c7c7fa27ae5eaa6a129fc00d056b001c65330bf6a1e1a35b25` |

## Trusted add by code quota enforcement — 30. 10. 2026.

Clarify `trusted_add_code_v1` quota enforcement: HTTP and WSS share the
30/IP/minute verification budget, and creation-IP admission is charged at ticket
registration. Separate bounded cleanup budgets reserve each route's first
authorized record deletion and ticket closure independently of budget exhaustion.

| File | SHA-256 |
| --- | --- |
| `protocol/extensions/trusted_add_code_v1.md` | `90505597781b5b623162354fe037b2614e283dd41f012526160887fb55194637` |

## Same-epoch owner-device media reads — 31. 10. 2026.

Permit the owner's paired app devices, including the uploader, to GET
app-uploaded media ciphertext in the reservation's epoch. The connector echoes
the original encrypted manifest with the authorized media event so the owner's
other devices can download the upload. Derive this read audience from the
verified same-epoch device list, including existing connector-only reservations;
keep reservations immutable, BlobReserve recipients unchanged and PUT restricted
to the uploader. Cross-binding access, revoked devices and added-device history
remain unauthorized; envelope delivery stays recipient-scoped. Wire fields,
signature inputs and cryptographic vectors are unchanged.

| File | SHA-256 |
| --- | --- |
| `protocol/spec.md` | `4457fdbee249cd76480a7478fc2019eb6a3145a1f60066c903c015d01d7c64b1` |

## Trusted automatic add r7 — 4. 11. 2026.

Propose `trusted_add_auto_v1_r7`: explicitly bearer-confirmed trusted add,
120-s grouped single use with an independent exact-r6 sibling, B auto-accept,
owner auto-approve over its acceptance hash, all-survivor rotation and CAS.
Signed plan-start fixes staging; final plan-binding/receipt bind the exact
owner-signed successor. Commit atomically stores encrypted signed display
metadata, actual enrollment metadata and the all-device device_added event.
Historical receipts use group/pair/transcript and saved public identities,
without erased bearer secrets. Local rejection survives commit-won recovery.

Separate v7 discovery and authenticated mode negotiation preserve mixed-client
SAS without in-place upgrades. R7 failures never fall back after selection;
relay suppression can cause SAS or denial, never silent automatic completion.
The bearer trade-off intentionally gives up leaked-code enrollment and
intended-root authentication. Frozen rev-2 and r6 schemas, domains, vectors and
SAS behavior remain unchanged, with pre-edit SHA-256 pins in the r7 test.

The TypeScript reference/vectors cover pure new objects, exact hash/MAC/signature
inputs, KDF/record and HPKE bytes, authorization, metadata/event and secret-free
receipt correlations. They do not qualify transport, durable storage, native
local intent or physical-device timing. Independent security review and Dart/
cross-stack conformance remain required. Event-driven delivery preserves the
existing quotas and single-reader model. Release order remains relay (r7 off),
connector then app; capability stays off until the complete contract is qualified.
Release version allocation and the relay control-frame adapter are integration
review work, not version-based permission to enable this extension.

These digests record the new review-draft bytes, not security approval:

| File | SHA-256 |
| --- | --- |
| `protocol/spec.md` | `49c8ee19574fa88ac76fbb6795f58dc68a478cde03432b29d8091fd891a84ca8` |
| `protocol/extensions/trusted_add_auto_v1_r7.md` | `6b5d61d62165ccaed4bdb9fea0d4de7bc4abedf55686825c937eb24c8fa77932` |
| `protocol/vectors/trusted-add-auto-v1-r7.json` | `92ab595fe355512a94f67be82d6f05e3114cd3fb92821be1f70baf212649430a` |

## Trusted automatic add r7 review corrections — 4. 11. 2026.

Carry forward r6 §15's authoritative terminal transaction and crash-safe
survivor cleanup, binding r7 cleanup to the saved signed plan-start hash and
preserving active/installation keys. Include the exact owner-signed offer
request in the MACed ticket result; B verifies its hash, signature and complete
offer/chain correlation before hello. Select the smallest fitting frozen bucket
for evidence, including its length prefix (11797 bytes require 16384).

Regenerate only r7 vectors, including result MAC/HPKE bytes and the evidence
ciphertext. The three review regressions fail against round 1 and pass with
these corrections. The cleanup regression checks normative requirements and
plan-start receipt correlation; durable adapter qualification remains required.
All pre-r7 vectors and r6/core baseline pins remain unchanged.

| File | SHA-256 |
| --- | --- |
| `protocol/extensions/trusted_add_auto_v1_r7.md` | `18fc4cb6fac9a31c1c099639eb107f30951f98effa594cde1d46604334049ba2` |
| `protocol/vectors/trusted-add-auto-v1-r7.json` | `18c69aab9a97acd1c3b04c52b5faa036a71ea5c42e0c28550bd451325fb4f3b7` |

## Trusted automatic add r7 adapter contract — 5. 11. 2026.

Add the separate normative adapter review draft: exact v7 routes/frames and
encrypted bodies, atomic sibling registration/publication in the shared origin
coordinator, cross-DO reconciliation journal, grouped Pair admission/deadlines,
correlated connector RPC/work wakes, ticket/evidence push and bounded waits,
historical saved-key authorization, shared quotas, cleanup and component tests.
Link r7 §10 to the contract without changing any crypto/state object schema.

Add dependency-free frame/body validation, saved-key authorization and replay
checks, deterministic adapter vectors and negatives. Freeze independently pins
r6/rev-2 inputs and the reviewed r7 crypto vector bytes unchanged. Include the
new contract in the existing wire freeze inventory. The adapter remains subject
to independent review and end-to-end qualification; vectors do not advertise
runtime support or prove Cloudflare/native transaction and erasure behavior.

| File | SHA-256 |
| --- | --- |
| `protocol/extensions/trusted_add_auto_v1_r7.md` | `955217619dca399514f17f2c0a6b35fdb12c47ba84faf4f7853a0785a2dca555` |
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `306913d7835f0d7779964d3f01a1bd128c68cf6c7d616528d12a04d14bba564a` |
| `protocol/vectors/trusted-add-auto-v1-r7-adapter.json` | `3459a50d3a368d315b4c0c2bb8658fee4d448b960bdaf0aba2ea3a6f4a320947` |

## R7 adapter independent review, round 2 — 5. 11. 2026.

Bound the public ticket WSS route at upgrade to 64 sockets per origin, counting
idle sockets independently of waiter admission and the existing per-IP ceiling.
Require five-second first-frame/inter-wait idle deadlines, bounded upgrade
completion, nonrenewal by control/invalid traffic and reconstruction after
hibernation. Socket closure preserves the original packet/result and unknown
enrollment outcome. Add a deterministic admission/deadline policy reference;
actual relay timer, close and upgrade races still require runtime qualification.

Add immutable group admission ordinals and explicit after/next/more pagination
to the separate r7 connector ticket frames. Traverse refused pages without
consuming fingerprints, refunding attempts or changing any r6 frame. Persist
handled cursors with refusal/reservation journals. Shared vectors include a
nine-request case within the unchanged budgets: eight invalid HPKE packets
followed by the honest frozen request. Regressions fail against round-1 text and
schemas, then validate aggregate idle admission and genuine ninth-request
authentication after the fix. Update failure diagrams, diagnostics and component
qualification checklists. R6/rev-2 and reviewed r7 cryptographic object bytes
and independent freeze pins remain unchanged; only adapter document/vector
digests change below. Independent runtime/security qualification remains open.

| File | SHA-256 |
| --- | --- |
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `e77c51885d11b9d7c275eda89a0f1c192e30cf4c787e238e88b64c35d3577243` |
| `protocol/vectors/trusted-add-auto-v1-r7-adapter.json` | `500701e80297690a38d4d66ae691301b77e73c6bdaf02d41c9d161dc4623a19a` |


## R7 adapter ordinary device-added operation, round 3 — 5. 11. 2026.

Close the implementation blocker with the exact negotiated
`trusted_add_auto_device_added` App and mandatory signed request/event/label/
metadata/receipt body. Bind display verification to the independently verified
immediate successor and original receipt, share logical-event dedup with
receipt-first installation, and retain per-recipient DeliveryAck state through
offline replay and current-epoch resealing. Preserve frozen all-device broadcast:
mixed current membership defers fanout until every endpoint explicitly accepts
r7 for that head. Incompatible app downgrade cannot reuse an r7 identity/keys.

Add all nine adapter App operations to spec §13's explicit allow-list; no base
App/Envelope/ACK schema changes. A freeze regression strips only those additive
r7 table rows and recovers the round-2 spec's original digest. All r6/rev-2 and
reviewed r7 crypto object/vector bytes retain their existing independent pins.
Add a real all-recipient encrypted event vector, shared negative mutations,
closed-schema/signature/context/list/negotiation/replay/rotation tests and the
adapter operation-inventory regression. The regression fails on round-2 text.
Cross-stack persistence, socket, downgrade and latency qualification remain open.

These digests record review-draft bytes, not independent security approval:

| File | SHA-256 |
|---|---|
| `protocol/spec.md` | `e1c24b21ab86ec9f446fabc43b1b00b46f55a66b1ef8edbaa13a83fc2ea9fbae` |
| `protocol/extensions/trusted_add_auto_v1_r7.md` | `24b548af18e59ee60ff6696e7110c395c69c3fe39fdcc7588886e7473f13c8c5` |
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `277f2d9d7542cf178ada7aca3ddc4652708a8f2dd5d278b15236832ec07c7849` |
| `protocol/vectors/trusted-add-auto-v1-r7-adapter.json` | `51ac745d4119364d55d6c6d554b47b456c0915304e89aac9dc1b7cd5b13d5d49` |

## R7 adapter pre-hello chain transport, round 4 — 5. 11. 2026.

Close the pre-hello chain transport blocker with exact closed r7 chain_request
and chain_result Bootstrap bodies over the selected ticket-reserved Pair route.
C serves its fixed-head signed-list archive; R and C authenticate saved B and
B authenticates pinned C, verifies every genesis-to-head signature/link/rotation
and the complete r7 ticket/offer context before generating its nonce or hello.
Bind pages/refusals to request Envelope ID, group, offer, invitation and cursor.
Persist exact seals and served/verified cursors for reconnect replay. Distinguish
known transient refusals from unknown transport outcomes; cached responses never
change. Include paging/refusal traffic in the unchanged 16-packet/1-MiB Pair
budget and existing work/verification quotas, reserving handshake capacity and
failing closed on unsupported long chains. Keep bootstrap and member admission
separate, and clarify selected Pair continuity after completed:false closure.

Update operation tables, state/sequence/failure diagrams, retention, diagnostics
and all four component checklists. Add the complete data-dependency inventory
in adapter §14. Reference and shared vectors cover genuine encrypted chain Pair
frames, a 33-epoch multi-page archive, strict schemas, scope/cursor/refusal replay,
saved identity/phase/head admission, body/packet/byte limits and the full r7
pre-hello gate. Regression tests fail on round-3 text and its closed decoder.
Frozen r6/rev-2 and reviewed r7 crypto object bytes and independent pins remain
unchanged. Hosted/native crash, socket, erasure and timing qualification and
independent security review remain required; these are review-draft digests.

| File | SHA-256 |
|---|---|
| `protocol/extensions/trusted_add_auto_v1_r7.md` | `56c7ca4043fa736f71279da0ab39286142f1ac105069fd66d0b873740ffae9f4` |
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `8d257cb21a0518821a2946e6bab017ac894f86a50981307ca63dd70127efdf8f` |
| `protocol/vectors/trusted-add-auto-v1-r7-adapter.json` | `172361fbe374db103832b5704c1070ca3a71cc4f2d30263997814f626138a849` |

## R7 adapter recovery-only readiness, round 5 — 5. 11. 2026.

Close creation-disabled reconnect recovery with separate closed
add_auto_recovery_subscribe/add_auto_recovery_ready frames and unchanged
WorkSubscribe/WorkReady in either mode. Creation Subscribe receives restricted
readiness when either required R creation flag is disabled; C explicitly requests it when its own creation
flag is disabled. Preserve socket generation, admission/deadline and quota
fences, omit creation advertisement, and retain saved-work handlers, evidence,
cancellation, cleanup and committed DeviceAdded delivery. Serialize flag loss
with the durable winner; recovery never authorizes a new group or participant.

Specify the exhaustive saved-work operation predicates, read-only interrupted
snapshot repair, ACK-only creation replay, cross-origin restriction propagation,
retained app decoders/acceptances on compatible downgrade and incompatible
identity-reuse refusal. Add a group-scoped v7 recovery bridge for exact frozen
r6 read/status/result/notice frames so grouped legacy recovery cannot deadlock
behind its creation handshake; ungrouped r6 behavior and crypto bytes stay fixed.
Update diagrams, failures, diagnostics, all four component test checklists and
the 18-path closure scan. Leave the inherited allow-list question §13.9 open.

Reference/shared vectors cover closed negotiation and bridge bytes, both flag
combinations, two-ACK readiness, retirement and restricted admission. The new
regression fails on the round-4 decoder with unknown_operation. Legacy bridge
and notice samples are shape-only; the existing frozen crypto fixtures remain
the signature/HPKE oracle. Independent review and hosted/native transaction,
socket, rollback and erasure qualification remain required. No r6/rev-2 or
reviewed r7 crypto object/vector pin changes; these are review-draft digests.

| File | SHA-256 |
|---|---|
| `protocol/extensions/trusted_add_auto_v1_r7.md` | `0e9ee138bf14af2964f0c99b475a2b891ba1e2805cec62e985feb359364871ed` |
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `bc99db77b6410a33d45dd55d10d7b410d6f165d4c8f54dcefcf2fb7a8e357b19` |
| `protocol/vectors/trusted-add-auto-v1-r7-adapter.json` | `0b4c9c92f56b6bfaa8279439eaf975d11c2d4a66e510dd8200f7ba2ca1c226c9` |

## R7 adapter second independent review, round 6 — 5. 11. 2026.

Retain expired public ticket sockets as closing until the actual close callback;
expiry alone cannot release origin/IP admission reservations. Regressions refuse
new upgrades between expiry and closure, including repeated sweeps and duplicate
close callbacks, without changing enrollment state or waiter deadlines.

Make the existing grouped-r6 bridge's creation-ready and recovery-only
permissions explicit. Initial r6 status/plan registration is permitted only in
creation mode under the original live authorization checks. Recovery permits
only exact saved work/read-snapshot repair for existing plans. Add one coherent
adapter-only grouped-r6 execution using the actual frozen sibling: registration,
publication, authenticated ticket, status, dual signed consent, initial plan,
signed proposals, commit receipt/successor, cleanup and sealed evidence catch-up.
Its canonical frames and cryptographic correlations are tested; the older
standalone notice/legacy-pair samples remain shape-only.

Require transactionally recorded recovery/control/socket generations, protected
source-authority journals and crash qualification around reservation, proposal
acceptance, snapshot mirroring, commit and stale socket generations. Record the
reviewer's explicit base-plus-negotiated-extension union as the proposed
resolution of the inherited allow-list ambiguity, and inventory every operation
of this adapter with exact-decoder/prefix-rejection conformance tests. Other
extensions' inventories/approval and hosted/native storage, socket, erasure and
latency qualification remain outstanding. Boolean policy facts prove no storage
property. Frozen r6/base and reviewed r7 crypto bytes/pins remain unchanged.

The new regressions failed on round 5 and pass with these corrections. These
digests record intentional adapter review-draft changes, not runtime or
independent security qualification:

| File | SHA-256 |
|---|---|
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `902b01c939706b36c6052732ab680913969b773cb064cde178f3dcaa6e145da7` |
| `protocol/vectors/trusted-add-auto-v1-r7-adapter.json` | `9f9a376d824dad27e318b20695a96c32d4ca1825038440ac155429363c4bd3e2` |

## R7 adapter discovery fallback, round 7 — 5. 11. 2026.

Apply the owner's discovery decision consistently in r7 §3 and adapter §2.2:
an exact empty v7 locator fetch (`unavailable`) before context acceptance permits
r6 discovery, including after a positive v7 availability hint. Old r6-only
owners therefore remain reachable through full r6 SAS with both human
comparisons. Once B accepts r7, no r6 fallback for that code ever, including
restart, expiry and late discovery callbacks. No crypto object or wire key changes.

Distinguish empty/absent/unsupported status/body pairs from non-empty invalid or
expired buckets, malformed responses and unknown transport outcomes. The latter
grant only bounded v7 retry within original deadlines or a failed attempt,
never fallback from the failure or silent completion. Relay storage inconsistency
must not masquerade as empty. Add normative discovery state/sequence coverage,
failure diagnostics, all four component checklists and an independent-review
question on actual error conversion and durable mode/generation races.

The normative regression fails against round-6 text. Add pure discovery response
and fallback reference helpers, public response bytes/candidate vectors and tests
using actual r7 record authentication and the frozen old-owner r6 comparison and
approval. Existing r6/rev-2/r7 crypto pins remain unchanged; stripping only the
new discovery vector section recovers the complete round-6 adapter vector file
and digest. Reference tests do not qualify hosted/native persistence, runtime
diagnostics, live old-owner interoperability or independent security review.

| File | SHA-256 |
|---|---|
| `protocol/extensions/trusted_add_auto_v1_r7.md` | `375fe9e585db008a5e696c9adf65dd18bdcb17429393891187514a0534b1195f` |
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `a4be9df9cd9f881eb6ec802940ae82e38b681d5e9103eaa5423e1655629b6f69` |
| `protocol/vectors/trusted-add-auto-v1-r7-adapter.json` | `a32ae522060e259fbf0152acdaea0d3952f2ff811b0e333d25fd790a361902de` |

## R7 adapter admitted-loser refusal, round 8 — 5. 11. 2026.

Close qualification finding D5 with a bounded, authenticated per-admitted-r7-ticket
refusal while preserving one successful reservation/invitation. A C-only atomic
origin ticket fence freezes both siblings' existing admission ordinals/inbox
commitment before C selects. C validates the complete bounded inbox and saves
one winner plus all valid r7 loser seals in its reservation transaction, before
any result or positive enrollment is released. This avoids an unsealable loser
when immediate commit/cancel erasure wins; no relay response can select a winner.

Define four closed fence/refusal RPC frames and the adapter-only refused/pair_used
plaintext in the unchanged HPKE result packet/wrappers. Static X25519 bootstrap
possession, with three separate A7 HKDF/MAC labels, authenticates the refusal to
the losing Device without a winning offer, chain or winner metadata. It is
recipient-designated evidence, not owner/root assurance, a transferable signed
receipt, membership or historical-read authorization. A shared ticket-key MAC
alone is insufficient against another code holder. Independent crypto review
and Dart/native byte interoperability remain required.

The per-admitted-slot immutable cache survives both Close forms and keyless
recovery/restart until original expiry, never extended. Refusals and retries
spend existing group budgets; maximum 30 fingerprints/one success/29 r7 refusals.
New late fingerprints are never admitted after the fence; exact admitted retries
can catch up through push, HTTP or bounded waits. Winner cancellation never
promotes a loser. Specify terminal joiner projection, diagnostics, failure/crash
boundaries, state/sequence diagrams, component checks and R11 reached milestones:
pre-race failure is coverage failure, not evidence of the race outcome.

Two initial normative/frame regressions fail on round 7. Pure reference/vectors
add real request decryption, MAC/signature admission, independent refusal DH/HKDF
intermediates/authentication, HPKE bytes, closed schemas, fence completeness,
request substitution/forgery, exact replay and local projection checks. Preserve
both exact round-7 and round-6 adapter vector digests after stripping only the
additive round-8 sections/frames. Existing r6/rev-2/r7 crypto objects/vector pins
and membership_removal_v1 are unchanged. The following are intentional draft
byte digests, not independent approval or hosted/native qualification. D5 remains
an implementation/qualification obligation; this protocol lane cannot claim
its transaction, erasure, socket, UI, logging or timing milestones were reached.

| File | SHA-256 |
|---|---|
| `protocol/extensions/trusted_add_auto_v1_r7.md` | `c05a93ac8d3082b70c1a8fb56045f675413c4a6ea8669ca07613f52e32bd13d4` |
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `dfbf2bf8a852e53177a7657ca909a9119d721efd965045c750133b5f9ea42100` |
| `protocol/vectors/trusted-add-auto-v1-r7-adapter.json` | `f1766cb61c915b6be223dd7d761c19a01ec17627875e419e082b201a2349aa07` |

## R7 adapter pre-admission terminal observation, round 9 — 6. 11. 2026.

Resolve the hosted R08 pre-context terminal gap with a separate bounded public
cancelled/expired group notice, not a fabricated admitted-winner/loser result.
C's authoritative winner-first terminal transaction saves the exact notice and
outbox with its receipt/fences/retirement/erasure journal. A committed winner
never emits noncommit. C/R recovery mirrors only saved bytes after all original
keys are erased; Close, creation rollback and missing Context cannot starve
terminal observation. The new exact HTTP/WSS read surfaces allocate no ticket
fingerprint, queue entry, Context, Pair slot, or per-packet durable result.
They share existing status/IP/work/waiter budgets through original read grace;
6/minute and 30/lifetime positive ticket admission limits remain unchanged.

Newly issued adapter-qualified r7 ticket IDs commit to an independent fresh
terminal-only Ed25519 public key using the first 16 bytes of domain-separated
SHA-256. This explicit issuance exception provides 128-bit targeted
second-preimage authentication without retaining skT or authenticating with a
shared ticket-key MAC. It changes no frozen object schema/crypto constructor or
old fixture bytes. Old random-ID tickets without a corresponding saved key
cannot be backfilled after erasure. Independent review must assess this new
issuance rule, public notice privacy and real cross-store/native transactions.
A new mandatory correlated TerminalProbe/TerminalReady after WorkReady
separately detects old R support without widening frozen negotiation ACKs.
Current C and R gate advertisement/grouped creation on this socket-generation
support bit; recovery-only probe success never enables creation. Unsupported
old R leaves new owner actions on r6 and saved r7 mode in recovery. Current
advertisement remains blocked pending end-to-end qualification.

B saves only immutable public terminal recovery material before submission and
keeps it across local rejection/secret erasure. A verified correlated notice
projects terminal cancelled/expired, never unknown/pair_used. No member or
survivor cleanup authority follows. With Context, signed status observation
precedes chain/proof replay after a positive-work refusal/unknown; rejection
never resumes positive work. Current rejection generations admit fresh narrow
reads and fence stale positive consumers. Add failure/state/sequence coverage,
all component tests/checklists, fixed diagnostic ownership and distinct R12
milestones for pre-admission cancel/expiry and post-Context starvation. R12 does
not stand in for R11's actual two-admitted-packet loser race qualification.

Two initial normative/decoder regressions fail on Round 8 (0 pass, 2 fail).
Reference tests add genuine new-ticket code record/request bytes, independent
terminal signature/ID inputs, cancelled/expired counterfactual journals,
post-erasure verification, key/scope/packet forgery, replay/generation/commit
winner and deadline checks. Removing only additive Round 9 vector sections,
frames and HTTP bodies restores the exact Round 8 adapter vector digest; older
Round 6/7 pins and all r6/rev-2/r7 crypto pins remain checked unchanged.
Membership removal is untouched. These are draft evidence digests, not an
independent security approval, production fix or hosted/native qualification.

| File | SHA-256 |
|---|---|
| `protocol/extensions/trusted_add_auto_v1_r7.md` | `0fd789d55ffd1fa14d55ca781fbb47692890093176954a45fa2d69eb42c68231` |
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `56ee8391d306aedafcfb56a3bc036520e665b04162fcc0ffe2e51e38c951d8f0` |
| `protocol/vectors/trusted-add-auto-v1-r7-adapter.json` | `e4a0fff14fa9c0df61c6fe8127b91957386ba27bf6e072810d4b7e4a202b98a7` |

# Trusted automatic add r7 adapter Round 10 — 2026-11-06

Close the Round-9 P1 withheld-loser substitution. A cancelled/expired public
notice must sign `disposition:"no_admissions"`; C chooses that irreversible
branch only with no packet processing, reservation, Context or result. Any
admitted/packet-outcomes branch permanently forbids notice issuance, even when
B has not received its loser refusal. First packet processing also journals
immediate terminal-signer erasure. B guards its own known disposition.

Add bounded recovery-only TerminalFence/Fenced RPCs over the existing reader:
R atomically fences both sibling admissions and preserves the lifetime inbox
count/hash through the original grace. Only an empty ACK permits C to release
its saved private candidate and R to cache it. C erases secrets at local
termination, before waiting for R; recovery uses only immutable public bytes.
The probe echoes the new policy; broad Round-9 notices/ACKs fail closed.

Update exact schemas, RPC/recovery inventory, failure/sequence/state diagrams,
content-free diagnostic requirements, component checklists and independent
review questions. Real HPKE loser/cancellation/expiry regressions fail against
Round 9; vectors cover the signed disposition and empty/nonempty fences.
No frozen r6/rev-2/r7 crypto bytes or membership-removal objects change.
Actual relay/native transaction, erasure and hosted qualification remain open.

These are draft evidence digests, pending independent review and hosted/native
qualification; older crypto and membership-removal pins remain unchanged.

| File | SHA-256 |
|---|---|
| `protocol/extensions/trusted_add_auto_v1_r7.md` | `1664220f059b71020eaaa8016b2f9484db3d71911c8e769ce3cc8e97febf3863` |
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `c33fe61b40b85ea93b76d007fcca63284aaba2d04aa5d648c9694e3e0a4e97c2` |
| `protocol/vectors/trusted-add-auto-v1-r7-adapter.json` | `42ded9ca99f707188d4cd8e308428aae36f50752ff34ba4f0cc5a4df4d554d2b` |


# Trusted automatic add r7 adapter Round 11 — 2026-11-06

Owner-authorized exact-packet noncommit and authenticated withdrawal; pending
independent review. Add a terminal-key-certified, domain-restricted group-scoped
signer derived from C identity without exposing its stable public key or
retaining erased secrets. Preserve the empty no_admissions fence,
known loser outcomes and winner-first membership transaction. B signs its exact
packet with the already committed device key; only the selected author can end
A's attempt. Add bounded negative WSS work, recovery RPCs and public proofs.
Existing frozen schemas, constructors and vector entries remain unchanged.

Address the independent review's four findings. The follow-up independent review
approved the result with no remaining P0–P3 findings (2026-11-06). Preserve missing-ciphertext admissions in the withdrawal prefix:
unknown earlier packets block later candidate authority, while durable exact
validation/refusal/withdrawal evidence can resolve them. Commit verification
budgets/cache independently of negative-intent rollback; retain atomic candidate,
withdrawal and winner-first terminal writes. Model correlated socket-bound
Round-11 PacketReady after TerminalReady, including refusal/reconnect retirement.
Strip the additive packet_terminal section from historical vector comparisons;
keep their original expected hashes and all vector bytes unchanged.

| File | SHA-256 |
|---|---|
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `19fbd790ab5a31f83605f1b955db04b92e08391ec4a45fdabec9e6d4c46b5896` |
| `protocol/vectors/trusted-add-auto-v1-r7-adapter.json` | `558d97cee969143df7474c4cb60a707b675d9a77921d261bd8c8ccd0ade99799` |

# Digests of accepted changes — 2026-12-25

These changes were reviewed and merged earlier, but their digests were not
recorded here. This entry changes no wire bytes.

- `spec.md`: signed plan start inside an r7 plan (#1107) and the bounded relay admin reserve (#1282).
- `app-v3-contract.md`: optional `turnId` in the live status (#1451).
- `trusted_add_code_v1.md`: removed the binding read WebSocket that was never used (#1107).
- `trusted_add_auto_v1_r7.md`: signed plan start inside an r7 plan (#1107).
- `trusted_add_auto_v1_r7_adapter.md`: adapter text for the same removal (#1107); an internal task number left the draft line on 2026-12-25.
- `membership-plan-start-r7.json`: vectors for the signed plan start (#1107).
- `membership_removal_v1.md`: internal approval wording removed on 2026-12-25; no rule changed.

| File | SHA-256 |
|---|---|
| `protocol/spec.md` | `e14a7b3528de10c034d9a66a2b1175374859ea1c8f643d53b0590705dfe3a90c` |
| `protocol/app-v3-contract.md` | `e18a1a5a18c45926c1fbcfd600bfd020836cf9847cd1bbddd58290bb9c9bfbd9` |
| `protocol/extensions/trusted_add_code_v1.md` | `b2d5f76a585741d2f735228e389804ee56dffc7d25107223249c5a86b466d9ba` |
| `protocol/extensions/trusted_add_auto_v1_r7.md` | `cac24a46b196c53d138f2641d38de7fe86c811398614d4773be0a309507bce95` |
| `protocol/extensions/trusted_add_auto_v1_r7_adapter.md` | `61f1e3d63b5fa3ea7aff54bd78ab9fc9f682e754f7909d1d54e98e4cf3919463` |
| `protocol/extensions/membership_removal_v1.md` | `b96bd39eb278a50b7de6aca3e67bf694ef91496bac263564af3753bc7a98da98` |
| `protocol/vectors/membership-plan-start-r7.json` | `4968d464bf0677c6bdd78491bf4b412f8079efab768ee338a99042cbe810dec3` |
