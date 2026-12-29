# Phase 10 threat addendum v1

Extends [the E2E v1 threat model](../threat-model.md) without changing its promises.
Read with [grants](service-grant-v1.md), [family](../family/family-v1.md) and
[backups](../backups/backup-v1.md). These are contracts and reference tests,
not deployed defenses or an independent security audit.

| Threat | Required boundary | Remaining limit |
| --- | --- | --- |
| Billing operator, forged purchase, stolen grant | Separate billing signer; fresh server verification; scoped audience; endpoint/target proof still required | Billing can deny paid service or observe account/binding links; cannot decrypt or enroll |
| Refunded or transferred grant replay | Monotonic generation, durable tombstone/outbox, fresh signed status, no client grace | A withheld revoke permits at most the remaining 60-second active-status window; loss of status denies paid admission |
| Refresh or multi-binding quota inflation | Shared durable pool and reservations, stable counter keys and idempotency receipts | Reference signature tests do not prove distributed quota serialization |
| Account reset or malicious family payer | Cloud link requires pinned owner proof; content uses v1 list, not service role | Recovery of a billing login cannot recover private keys |
| Admin overreach or forged role | Owner-signed hash chain, per-profile owner opt-in, authenticated request identity, coarse allowlist | Family membership/roles, health and traffic patterns are metadata; host root can read plaintext |
| Removed member, stale policy or stolen phone | Immediate management denial, durable role pins; separate profile-owner v1 revoke and survivor rotation for content devices | Copies already received remain; offline connector may not yet know a revoke; never claim instant global revocation |
| R2 operator, database leak or object replacement | Fresh master; owner-public-key wrap; authenticated chunks/manifest/source descriptor; trusted archive catalog | Storage sees binding/key links, counts, rounded size and time; it can retain, delay, delete or replay valid archives |
| Compromised connector at backup time | Separate profile scopes, no owner/backup private key on connector | Connector already has plaintext and can make a malicious snapshot; source signature is provenance, not honest content |
| Later theft of backup key | Fresh key generation, offline recovery, re-encrypt retained archives after compromise | Captured old wraps decrypt with old private key; rotation/deletion cannot erase attacker copies |
| Restore to attacker's host or cross-profile import | Owner signs exact archive hash, fresh destination root/keys and one-use nonce; signed HPKE key handoff | Owner must verify target fingerprint; a compromised trusted destination learns restored content |
| Truncated/oversized or path-traversal backup | Fixed chunk size, AEAD, bounded canonical parsing, chain/count/EOF, private stage, strict USTAR subset/no-follow extraction | Need real disk-full, cancellation, race and power-loss tests in the ops lane |
| Rolled-back backup repeats an external action | Preserve v1 action witness requirements; new binding/history import has no auto-dispatch | No witness means unknown, not safe retry; restored files cannot undo external actions |

All three features expose only their documented public fields. Push remains
content-free. Logs/telemetry receive only allowlisted codes/counts; never signed
grant bodies, account handles as log text, restore keys, archive entries, names,
raw errors, filenames or health details. Billing receipts and Cloud login IDs
stay in billing's own access-controlled records, separate from mailbox wire.

Production qualification still needs independent crypto review, cross-stack
vectors for these new versions, signer rotation, trusted-time recovery, quota
races, durable revoke/invite/challenge transactions, shared-host isolation and a
clean-server end-to-end restore. The existing Dart test covers frozen v1 only;
passing it is a regression check, not new-extension Dart interoperability.
