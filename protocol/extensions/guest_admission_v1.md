# guest_admission_v1

Account-free admission for hosted `boot_pairing_v1` POST `grant` and `reserve`
requests at `/e2e/v1?binding=<binding>`. Existing account bearer and Cloud
service-grant admission remain unchanged. No Supabase authority is used for
native Guest admission. Existing binding-setup signatures are also required.

## Device proof

Use the partition's stable `DeviceKeyStore` Ed25519 identity, shared across
bindings. Never use a per-binding `BindingKeys` identity for admission.

Send `X-Unbound-Boot-Proof` containing unpadded base64url of canonical JSON:

```json
{"admission_key":"<32-byte lowercase hex>","body_sha256":"<32-byte lowercase hex>","method":"POST","nonce":"<16 random bytes, lowercase hex>","signature":"<64-byte lowercase hex>","time":0,"url":"<exact request URL>","v":1}
```

The signature covers `D('boot-admission') || C(proof without signature)`.
`C` is the E2E protocol canonical JSON encoding. `D('boot-admission')` is UTF-8
`UnboundChat/e2e_v1/boot-admission` followed by NUL, as implemented by
`relay/src/mailbox/wire.ts:signingBytes`. Hash the exact body bytes with SHA-256.
The URL includes scheme, host, path and query in their exact transmitted form.
The request and proof method must both be POST. The header limit is 4 KiB.
`time` is Unix milliseconds; `abs(now - time) <= 60000` including both boundaries.

Each `(admission_key, nonce)` is single-use. Replay receipts last two minutes
from acceptance, including proofs dated up to 60 seconds in the future. Each
device retains at most 128 live replay receipts; saturation fails closed with
`boot_proof_invalid`. Every HTTP retry must sign a fresh nonce.

## Principal and permits

Guest principal: `{ kind: "device", key: admission_key }`. Account UUIDs and
Cloud member IDs retain their existing `boot-account:` namespace. Devices use
`boot-device:`; device keys are never placed in account UUID fields.

A permit operation ID is the lowercase SHA-256 hex digest of `C({binding,
expires, principal, setup_hash})`, where `setup_hash = SHA256(C(setup))` and
`expires` is the signed setup expiry. Creation scopes:

| Scope | Limits |
|---|---|
| Exact source IP | 6/hour and 20/rolling 24 hours |
| IPv6 /64, additionally | 12/hour and 40/rolling 24 hours |
| Stable admission device | 2 pending, 3 new permits/rolling 24 hours |
| Device live allocations | At most 8 live pending/consumed slots; reclaimed on owner deletion or idle reap |
| Global | 1,000 new allocation permits per UTC day |

Hourly and 24-hour network windows are rolling. Network IDs are HMAC-SHA256,
domain-separated with `unbound-relay-guest-network:v1`, NUL, either `exact` or
`prefix64`, NUL, then the canonical network address. Names are `guest-network:`
or `guest-prefix:` followed by the HMAC hex. IPv6 textual aliases canonicalize;
/64s share the same prefix ID. Missing source IPs share the `anonymous` bucket.
Use only Cloudflare's `CF-Connecting-IP` for the source address.

Storage reuses the existing SQLite-backed `ABUSE_GUARD` namespace. Network
objects are separate from device objects and the `guest-global:v1` coordinator.
No new DO class, dependency or Supabase schema is introduced. Admission uses
no new secret; operations delivery uses the separate secret described below.

The device first persists its exact setup permit and original network buckets.
Each network authority then durably charges that operation, followed by the
global coordinator. Grant credentials are minted and returned
only after all scopes approve. Partial/ambiguous RPC outcomes retain every charge; nothing is
refunded. Retries use the stored network IDs, so roaming or key rotation cannot
replace an uncertain charge. `reserve` requires the exact grant, reuses all
permit receipts, consumes a live allocation slot before either mode pin,
and can retry after a partial pin failure. Device permits live for 24 hours;
network/global operation receipts live for 24 hours from their charge. Manual
pairing has a ten-minute setup window; provider-backed boot pairing has a
thirty-minute setup window (`BOOT_PAIRING_WINDOW_MS`). The 24-hour receipts
outlive both windows (including accepted peer clock skew), so every valid retry
reuses its original charges instead of consuming quota again.

Abuse-key rotation reuses `RELAY_ABUSE_KEY`, `RELAY_ABUSE_PREVIOUS_KEY` and
`RELAY_ABUSE_CUTOVER_AT`. Creation admission charges both authorities for **24
hours** after cutover, independently of the existing one-hour ingress overlap.
Keep the previous key configuration for that full period. Every permit retains
the authority names selected on its first attempt. Configuration changes during
admission fail closed; any completed charges remain durable.

The daily global count resets at UTC midnight; operation receipts do not. A
retry after midnight retains yesterday's charge and does not increment today's
count. `cloudLog` emits `cloud.guest_admission.alert` with `errorCode` values
`guest_global_80`, `guest_global_95`, `guest_global_100` at counts 800, 950 and
1,000. Durable per-day markers deduplicate alerts across retries/eviction. After
commit, the same alert list schedules email through `OPS_ALERT_EMAIL`
(`send_email`) to secret `OPS_ALERT_TO` only. Sender: `alerts@unboundchat.net`,
named "UnboundChat alerts"; the destination must be verified in Cloudflare
Email Routing. Email includes plain text and minimal HTML containing only level,
count, ceiling, UTC date and operational impact; paired agents are unaffected.
Email has a five-second deadline. Delivery uses the global `AbuseGuard` Durable
Object's `ctx.waitUntil` and never changes or waits in the admission response.
Delivery logs a fixed `ops_alert_email_sent|failed|unconfigured` code and fixed
`errorType`; `TimeoutError` represents an unknown delivery outcome. Missing
configuration is non-fatal. Existing per-day markers deduplicate attempts,
including failed or unconfigured email; there is no delivery retry/outbox. A process loss between
commit and dispatch can lose an alert, so operational monitoring must retain the
count/ceiling log too.

Each device has eight live allocations:
at most eight at once, with slots reclaimed on trusted owner
deletion or idle reap. Creation permits and network/global charges are not
refunded when a slot is reclaimed.

Alarms reclaim expired replay/window/permit receipts, unused grants, and expired
consumed grant credentials. Expiry of credentials alone does not free an active
allocation: retained attributable records remain charged until trusted owner
deletion or idle reap. The current bounded attribution history has an
implementation limitation: older unattributed allocation debt remains charged
and cannot yet be reclaimed on deletion. This is not part of the approved policy.
A pass processes no more than 128 records and schedules immediate continuation while expired work remains.
Binding mode pins and completed-pairing recovery state are unaffected.

## Mode and errors

`GUEST_ADMISSION_MODE` accepts `off` (default) or `on`. Missing/unknown values
fail closed; unknown values log a configuration error without logging the value.
Checked-in configurations default to `off`; an operator can
activate it with the ceiling fixed at 1000 and email-only
alerts at 80%, 95% and 100%. Deployment/activation belongs to the operator.
Account/service-grant requests keep their existing admission path in both modes.
A proof-only request while disabled gets `guest_admission_disabled`.

Errors are JSON `{ "error": "<code>" }`:

| Code | HTTP |
|---|---|
| `guest_admission_disabled` | 403 |
| `boot_proof_invalid` | 401 |
| `boot_proof_replayed` | 409 |
| `guest_quota_network` | 429 |
| `guest_quota_device` | 429 |
| `guest_quota_global` | 429 |

Existing setup/admission errors retain their existing statuses. Unknown RPC
outcomes return `temporarily_unavailable` (503), preserving charges.
Guest refusal occurs before forwarding to the binding object; refused native
Guest requests create no binding storage. The verified principal/result passes
through a private Worker-to-DO RPC, never trusted caller headers. The binding
rechecks setup signatures and existing state before reserve/pinning.

Logs contain stable codes, counts, safe mode/operation values and durations;
never source IPs, device keys, proofs, setup bodies or credentials.

## Staging activation (operator)

1. Integrate this lane and run the batch gate. Deploy the relay with Guest mode
   `off`; confirm existing bearer and service-grant boot pairing.
2. Check that the existing abuse key and ABUSE_GUARD binding are configured;
   during rotation retain the previous key for at least 24 hours after cutover.
   No new admission secret is needed.
3. Provision secret `OPS_ALERT_TO` (a verified Cloudflare Email Routing
   destination). Confirm `send_email` binding `OPS_ALERT_EMAIL` in staging and
   production and `OPS_ALERT_TO` in `secrets.required`. Verify on staging:
   inject the existing `RELAY_DELETION_TOKEN` from the secret store and POST JSON
   `{"operation":"ops_alert_test"}` to
   `https://hermes-android-staging.unboundchat.net/internal/v1/operations`
   with `Authorization: Bearer <injected token>` and JSON content type. Expect
   202 queued, one `[TEST]` email and an `ops_alert_email_sent` log. Inspect the
   actual email destination: 202 alone proves no delivery. This operator-only
   operation uses existing token authentication and rate limiting, charges no
   Guest quota and changes no threshold markers. See `relay/README.md` for the exact
   secret-safe command and failure/timeout checks. Guest mode can remain off
   throughout this test.
4. Change only `GUEST_ADMISSION_MODE` to `on` in `relay/wrangler.staging.jsonc`.
   Deploy with `cd relay && bunx wrangler deploy --config wrangler.staging.jsonc`.
   Keep `CLOUD_PLAN_ENFORCEMENT=off` and production Guest admission `off`.
5. Using a fresh account-free app partition, exercise hosted manual pairing
   (`install.sh --pair CODE`) and Hetzner/DigitalOcean setup; verify the same
   stable admission key is used across bindings. Check quota/proof failures,
   reserve retries, permanent pins, exported safe logs, alarm cleanup and alert
   delivery. Verify existing paired-device traffic remains available.
6. Roll back new Guest allocations by setting the staging var to `off` and
   redeploying. Preserve all ABUSE_GUARD records and binding pins. Production
   activation follows successful alert delivery
   verification and the integrated release checks.
