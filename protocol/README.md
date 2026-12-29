# Unbound end-to-end protocol

Version: `e2e_v1`, wire revision `v:1`. The app and the connector use this
protocol for their chats. This folder is its specification and an executable
interop reference, **not a security audit**: no independent audit of the whole
protocol is recorded here. The specification still calls itself a review draft:
the device and crash results named at the end of this page are missing. It is
published under the MIT license, like the rest of our code.

- [Normative specification](spec.md): wire bytes, keys, state and limits.
- [Threat model](threat-model.md): promises, leaks and failure boundaries.
- [Rationale and resolved ambiguities](rationale.md): trade-offs and review questions.
- [Frozen app-v3 input](app-v3-contract.md): conversation and content shapes.
- [TypeScript reference](reference/ts/protocol.ts) and [crypto](reference/ts/crypto.ts).
- [Shared vectors](vectors/e2e-v1.json) and [official suite vectors](vectors/rfc9180-0020-0001-0002.json).
- [Mailbox wake v1](extensions/mailbox_wake_v1.md): opt-in connector fetch hints, with unchanged rev-2 envelopes and work budgets.
- [Device profiles v1](extensions/device_profiles_v1.md): negotiated display-only names, platforms and activity/enrollment dates; signed membership remains authoritative.
- [Membership removal v1](extensions/membership_removal_v1.md): review-draft specification hook for base §7/§16; owner-chain plus pinned-connector commitment on every nonempty page protects evidence cursors and proves removal without admission; an expiring delegated departure key retries offline self-leave with the ordinary signing seed erased. Includes the closed encrypted App leave table with inherited UUID scopes (§13 hook) and correlated C refusals. [Reference](reference/ts/membership-removal.ts), [vectors](vectors/membership-removal-v1.json). Specification only: the app, the connector and the relay do not use it yet.
- [Trusted add v1](extensions/trusted_add_v1.md): private owner-pin and full-chain bootstrap extension (used by the app and the connector).
- [Trusted add by code v1](extensions/trusted_add_code_v1.md): explicitly negotiated bootstrap revision 6, with B-first comparison, owner approval and durable rejection fences. [TypeScript](reference/ts/trusted-add-code.ts), [Dart](../lib/services/e2e/protocol/trusted_add_code.dart) and [shared vectors](vectors/trusted-add-code-v1.json) cover pure constructions. The app, the connector and the relay implement it.
- [Review changelog](CHANGELOG.md).
- [Trusted automatic add r7](extensions/trusted_add_auto_v1_r7.md): separate bearer-confirmed draft, 120-s single-use sibling group, automatic B acceptance and owner approval, encrypted metadata/event. [TypeScript](reference/ts/trusted-add-auto.ts) and [vectors](vectors/trusted-add-auto-v1-r7.json) cover pure constructions. Its [adapter contract](extensions/trusted_add_auto_v1_r7_adapter.md), [adapter reference](reference/ts/trusted-add-auto-adapter.ts) and [adapter vectors](vectors/trusted-add-auto-v1-r7-adapter.json) specify grouped publication, result push/catch-up and historical reads. The app, the connector and the relay implement it, but it is off by default. It needs `UNBOUND_TRUSTED_ADD_AUTO_ENABLED=true` in the app build and in the connector's environment, and `TRUSTED_ADD_AUTO_ENABLED` and `TRUSTED_ADD_CODE_ENABLED` set to `"true"` on the relay.
- [Verification record](verification.md).

There are no new packages or lockfiles. Bun supplies WebCrypto. The Dart test
uses the app's existing `cryptography: ^2.7.0` constraint (installed resolution
2.9.0). No app code imports this reference; the connector uses some of its files.
Pure state helpers in [review.ts](reference/ts/review.ts) exercise review contracts.
Persistence, transport, user consent,
platform key stores, and Hermes dispatch are specified, not implemented here.

## Run

From the repository root:

```bash
cd protocol/reference/ts && bun test
```

Three of these tests fail today. They compare recorded digests of documents, not
encryption: `mailbox_publish_refusal_v1.md` is not in the list of recorded files
yet, and two tests still hold older digests of `spec.md` and
`trusted_add_code_v1.md`, which were changed on purpose. The current digests are
in the last entry of [CHANGELOG.md](CHANGELOG.md). All other tests pass.

Back at the repository root:

```bash
flutter test --no-pub --concurrency=2 test/unit/protocol/e2e_vectors_test.dart
```

`bun protocol/reference/ts/generate.ts` regenerates our fixtures from public fixed
seeds. It must produce identical JSON. Fixed seeds, nonces and pairing secrets
in vectors are **public test material**, never credentials for an installation.
The official file is a lossless selection of all four mode entries for suite
`0x0020/0x0001/0x0002` from the supplied RFC 9180 corpus. We implement and test
**base mode only**: its intermediate values, 257 seal/open records and exports.
The PSK/auth/auth-PSK entries are retained as source data, not claims of support.
Dart also opens the official base-mode first record independently. Our fixtures
cover connector fanout to one and three app devices, plus device-to-connector.
The isolated single-device scenario reuses public fixture seeds for easy audit;
live deployments MUST NOT reuse endpoint keys across bindings.

## Version rules

This draft can change before freeze. After freeze, changes to signed bytes,
required fields, crypto, limits or security state require a new wire revision
and explicit pairing/upgrade consent. New application operations require a
negotiated capability inside encryption. Unknown crypto versions fail closed.
App `protocolVersion:3`, UI-block versions, wire `v:1`, and signed-list `epoch`
are separate counters. An HTTP discovery failure never authorizes a downgrade.

`trusted_add_code_v1` uses bootstrap revision `6` and `/r6/` domains. It is an
additive, explicitly negotiated extension; revisions 2–5 are never interpreted
as revision 6. Frozen QR, list, envelope and base protocol revision-2 bytes are
unchanged. Reference/vector conformance does not advertise runtime support.

`trusted_add_auto_v1_r7` is separately negotiated. The shared code/checksum
format stays r6-compatible; r7 authentication/KDF contexts use `/r7/` domains.
Selected r6 sessions retain SAS permanently. Regenerate only the new public
fixtures with `bun protocol/reference/ts/generate-trusted-add-auto.ts`.

The adversarial review revision is recorded in CHANGELOG.md and rationale.md.
Approval versions, out-of-stream recovery and HTTPS blob proofs are draft wire
changes. Freeze stays blocked on named native/storage owners and their physical
device/crash results. No such results are claimed by passing byte vectors.
