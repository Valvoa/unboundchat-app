# Phase 2 second review, revision 2 — local verification

All three Medium rows have spec changes and independent TS/Dart checks. The
first-review cases remain in the same suites. This is a reference contract,
not native, deployed, or crash-safety proof. See CHANGELOG.md and rationale.md.

## Final commands and verbatim summary lines

`cd protocol/reference/ts && bun test` — exit 0:

```text
 115 pass
 0 fail
 1056 expect() calls
Ran 115 tests across 1 file. [798.00ms]
```

`flutter test --no-pub --concurrency=2 test/unit/protocol/` — exit 0:

```text
00:01 +111: All tests passed!
```

`flutter analyze --no-pub` — exit 0:

```text
No issues found! (ran in 15.1s)
```

`dart format --set-exit-if-changed test/unit/protocol/e2e_vectors_test.dart test/helpers/protocol/review_contract.dart` — exit 0:

```text
Formatted 2 files (0 changed) in 0.07 seconds.
```

`flutter test --no-pub --concurrency=2 test/unit/architecture/` — exit 0:

```text
01:08 +74: All tests passed!
```

`bun protocol/reference/ts/generate.ts` — exit 0, intentionally silent. The Bun
suite regenerates and compares the full fixture object, so drift fails the test.
The official RFC corpus was not changed. Flutter runners use at most two workers.
An initial analyzer run found 12 missing-brace style issues; these were fixed
before the final clean analyzer and protocol runs above.

## What changed and why

- Recovery has its own signed plan/proposal/owner-commit exchange. It is public
  membership metadata only, bounded to 64 KiB per exchange and at most 35 accepted
  exchanges per plan. A survivor can receive the plan and return its fresh key
  even when either App stream has a missing prefix. The owner must still sign
  the exact candidate; a hint, admin signature or connector plan cannot rotate.
- Both stacks start with a blocked old stream, accept the hint, collect every
  signed survivor proposal, verify the owner commit, activate the new list and
  open membership_result plus encrypted conversation snapshot/history. They
  commit new-epoch sequences 1–3, keep the old prefix blocked, retain lifetime
  ID receipts and preserve original conversation/message/event identities.
- Shared recovery negatives cover forged inner/outer signatures, signed wrong
  binding/epoch/hash, wrong plan/predecessor, extra sequence, oversized exchange,
  missing proposals, non-owner commit, owner-signed changed membership, changed
  ID bytes and terminal cancellation. Exact exchange retries do no work in memory
  and after serialized reload.
- PUT and GET grant checks require `index < reservation.chunks`, including
  validly signed index 1599 and index equal to a one-chunk reservation. Last
  reserved chunks pass. Separate signature assertions prove these negatives
  fail because of the reservation bound, not broken signatures.
- Dart now marks the first accepted answer submitted and records newly accepted
  recovery IDs/blob nonces. Both stacks assert first success, repeat the exact
  input on the same store, then repeat it after serialization/reload. Answers
  and blob replays are refused; hint/envelope replays are no-ops. Republishing
  the same approval version after reload cannot reset its submitted flag.
- Existing stale approval, envelope shape/scope/signature, BOM, owner-only
  membership, seed-only continuation, full media nonce and lifetime-ID cases
  remain covered. No dependency or app runtime code changed.

## Limits and next work

The models do not implement WSS/HTTP admission, real databases, shared-process
leases, native key storage, key erasure, owner UI or Hermes dispatch. RecoveryStore
models one plan. Product adapters must share the membership CAS/terminal store
across ordinary and recovery transports, retain cancelled/committed receipts,
and save keys, list pins and receipts atomically. Trusted restore witnesses,
registry mappings and blob reservation grants are still caller inputs. Recovery
cannot repair a missing action ledger or authorize uncertain work to repeat.

Implementation owners are Android/app branch `feat/p5-app-e2e`
(`lib/services/e2e/protocol/`), connector branch `feat/p3-connector`
(`connector/src/`), and iOS NSE pending a Mac. Physical-device first-unlock and
power-loss results remain **UNVERIFIED** until those land and results are
attached. Freeze remains blocked on that qualification.

No installs, external network or deployment were used.
The full gate and integration are separate.
No further unrelated bug was confirmed.

## Files changed in revision 2

```text
protocol/CHANGELOG.md
protocol/spec.md
protocol/rationale.md
protocol/verification.md
protocol/reference/ts/review.ts
protocol/reference/ts/generate.ts
protocol/reference/ts/protocol.test.ts
protocol/vectors/e2e-v1.json
test/unit/protocol/e2e_vectors_test.dart
test/helpers/protocol/review_contract.dart
```
