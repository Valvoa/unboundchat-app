# Cloud service grants

The account authority for Cloud plans: which account owns a purchase, and which
devices receive a signed grant.

## Account and billing flow

Both `POST /cloud-grants/challenge` and `/prove` explicitly validate the user
JWT with Supabase Auth `getUser(jwt)`. Anonymous recovery-phrase accounts are
ordinary authenticated accounts. Neither route accepts an account ID, receipt,
RevenueCat identity or entitlement from the client.

The challenge accepts `{device_key, action, data:{}}`, with `action` restricted
to `enroll` or `grant`. The raw Ed25519 key is unpadded base64url. The signed
six-line challenge protocol and two-minute lifetime remain unchanged. The proof
accepts `{challenge_id, signature}`. Account scope and device possession must
both match; consumption and enrollment share a SQL transaction. A device cannot
move between accounts through enrollment. Each account owns one member and
pool; devices of that account reuse both. Cross-account receipt transfer and
Family invitations are not exposed by this runtime.

`revenuecat-webhook` retains its bearer + raw-byte HMAC authentication, exact
production product/store/app allowlists, authoritative Customer Info fetch,
ordered `apply_revenuecat_subscription_snapshot` RPC, transfer source-first
processing and per-account retry keys. `/cloud-grants/webhook` uses that same
handler. The old anonymous receipt-verification adapter is no longer wired to
an HTTP entrypoint. Historical migration/contract tests retain the old library
fixture; it is not a second live billing writer.

The single verified billing writer triggers `cloud_project_billing` in its
original transaction. It stores ordered account billing and an outbox revision
atomically. Duplicate/stale observations cannot add work; a newer event at the
same observation timestamp still reaches the serving pool. Accepted current Pro
products map to Personal (one member, decimal 50 GB), without inventing hosted
rights for lifetime/manual/trial/promo rows. Legacy `user_subscriptions` behavior
and its separate sync/general grace are unchanged.

`cloud_process_updates` applies pending revisions transactionally, supersedes
older revisions and completes each row only with its update. A rolled-back
consumer can retry without double-applying. Enrollment also reads the latest
projection, so a pending consumer never fabricates Free authority. The bounded
`cloud_reconcile_billing` repairs gaps from existing verified subscription rows.
The existing provider reconciliation script feeds the same original writer;
provider polling/operational credentials remain an activation concern.

Deletion start (`account_deletion_receipts`) or Auth deletion revokes devices
and pools, removes account links/billing/queue state and retains a deny-only
`cloud_account_tombstones` record. Delayed billing and re-created UUIDs cannot
restore that authority. These ledgers intentionally have no auth FK or `user_id`
column: their explicit retirement trigger owns cleanup, independently of the
existing deletion saga's catalog sweep.

## Switches, security and runtime

`cloud_rollout_controls.account_grants_enabled` defaults **false**. Issuance
also requires an enabled `cloud_account_cohorts` row for the verified UUID;
there are no seeded cohort accounts. `retention_delete_enabled` separately
defaults **false**; this slice contains no retention-delete consumer. The minute
maintenance job returns immediately while account grants are disabled. It only
reconciles local verified rows and consumes the outbox after operator activation.
Runtime logs actual global switch values at startup and on observed changes.

The six new operator ledgers enable RLS, have no client policies, and revoke direct table
access from PUBLIC, anon, authenticated **and service_role**. Operator access is
through narrowly granted SECURITY DEFINER RPCs with fixed search paths. Trigger,
projection and retirement helpers remain owner-only. The full migration-chain
security contract includes every new internal Cloud table. The serving
tables have restrictive client policies.


Both functions select the new `sb_secret_…` API key from platform-injected
`SUPABASE_SECRET_KEYS` using `requireSupabaseSecretKey()`. The bounded operator
client uses `createSupabaseSecretClient`, which sends the key only as `apikey`.
There is no legacy credential fallback. Missing/invalid configuration fails
closed with fixed, content-free configuration codes. Validating a user JWT never changes
the operator client's database identity. Calls have deadlines and no automatic
mutation retries. No real keys were generated or accessed here.

Other runtime settings: `SUPABASE_URL`, `REVENUECAT_SECRET_API_KEY` (the existing
REST-key alias remains supported), `REVENUECAT_WEBHOOK_AUTH`,
`REVENUECAT_WEBHOOK_SIGNING_SECRET`, `REVENUECAT_PRO_APP_IDS`,
`CLOUD_GRANT_KEY_ID`, `CLOUD_GRANT_SIGNING_KEY_PKCS8` (unpadded base64url PKCS#8).
The account path uses the existing approved Pro catalog; no new Cloud SKU catalog
or raw-receipt getter is required.

The app requires an account before store or desktop checkout, settles the store
SDK to its Supabase UUID and retains Restore Purchases. Desktop checkout omits
synthetic recovery-account email prefill and fences checkout/poll results across
account generations, including A-to-B-to-A changes. Configured foreground Cloud requests
attach the current partition's account JWT; Guest or unconfigured builds do not
acquire grants. Unknown refresh outcomes preserve only an already verified,
unexpired grant and its exact signed expiry. Confirmed revocation clears it;
account transitions dispose the prior partition's owner.

## Verification and activation limits

Local Deno/PGlite tests apply the complete migration chain and cover forged IDs,
wrong-device proofs, scope changes, replay, duplicate/stale snapshots, competing
ownership claims, transfer retries, deletion and partial transaction rollback.
PGlite serializes queries. Optional `account_postgres_test.ts` separately
exercises independent-session PostgreSQL lock scheduling on a disposable loopback
database, including racing transfer snapshots, concurrent enrollment and both
deletion/enrollment orders. Dart tests cover purchase guards, UUID settlement,
transient/timeout retention, signed expiry and confirmed revocation. Exported
logs contain codes, types, counts and states, never receipts, JWTs or content.

Before activation: apply the migrations in staging, provision the dedicated signer
and API key, and test the RPC privileges, purchases and controlled store
transfers with the deployed role.



## Relay admission contract (P10)

Relay config: `CLOUD_GRANT_PUBLIC_KEYS` is the trusted JSON map from signing key
ID to unpadded base64url Ed25519 public key. The relay Worker secret
`UNBOUND_SUPABASE_SECRET_KEY` supplies fresh membership and paid alert checks.
Never send that key to apps.

Simple writes carry `x-unbound-service-grant` and `x-unbound-service-proof`.
The proof header is JSON `{key, issued, nonce, signature}`. `key` is the raw
base64url Ed25519 public key, `issued` is Unix seconds, `nonce` is 32 random
bytes encoded as 64 lowercase hex digits, and `signature` is base64url. Sign the
UTF-8 encoding of the compact JSON array:

```
["unbound-cloud-relay-v1", context, grant, key, issued, nonce]
```

HTTP `context` is `METHOD https://origin/path?query`, with the exact request
origin, path and query. Proofs have sixty seconds and one use, including across
clock-window boundaries. A copied grant without device possession is Free.
Account admission remains separate from service admission. ACK, stop, delete and
alert-disable calls do not downgrade a binding merely because they carry no
write grant.

Encrypted WSS `publish`, `blob_reserve` and `server_alerts` frames may carry
`service_grant` outside the signed content envelope. The authenticated endpoint
must own the grant's device key. An owner grant forwarded by the connector on
`register` additionally carries `service_proof`, using context
`mailbox BINDING SHA256`, where SHA256 is the lowercase hex digest of the
canonical frame after removing `service_grant` and `service_proof`. The inner
rev-2 device list and ciphertext envelope are unchanged. Blob PUT uses the HTTP
headers above in addition to its existing blob proof. Boot `grant`/`reserve`
requests also accept the headers; a verified Cloud member can create its own
binding without a Supabase login. Content access still requires the signed
owner list and endpoint transport proof.

Simple alert preferences use `PUT /v1/relay/gateways/BINDING/server-alerts` with
`{deviceId, enabled, quietTimeZone, mutedUntil}`; use null for no quiet zone and
zero for no maintenance mute. Encrypted uses the authenticated WSS frame
`{type:"server_alerts", enabled, quiet_time_zone, muted_until, service_grant}`.
Enabling requires a fresh Paid grant. Disabling remains possible on Free.
After configuration, durable alarms check current billing, membership and device
revocation before sending. This allows alerts while the phone sleeps past the
fifteen-minute write grant. Authority outages suppress alerts and log a fixed
code. FCM, APNs and UnifiedPush/WebPush use the same three content-free alert
fields. The existing debounce, recovery, quiet-hour and incident rules remain.

A binding records its grant expiry. New writes use Free limits once it expires,
or when an app write has no valid grant. Existing paid retention uses the signed billing `download_until`: thirty days
after the service lapse, including the issuer's existing grace policy. A short
write grant expiring cannot shorten that window. Repeated Free requests cannot
restart it.
Expiry cleanup is bounded and resumes after eviction; reads apply the age rule
before returning data. Pool admission uses the existing AbuseGuard namespace,
keyed by family ID for Paid and member/account identity for Free. Both modes
reserve capacity before growing local storage. Media bytes count once per
binding. Device IDs and binding counts use one member ledger across both tiers
and transport modes, separately from the family/personal volume pool. Alarm cleanup
returns freed history/media credit and expired device leases to their original
pool; an abandoned mailbox setup also releases its binding allocation.

A private gateway schema add-on (version 1) separates serving expiry from the original authenticated
expiry in `messages`, `app_events`, `inbound_queue` and `media_actions`. The
nullable `aad_expires_at` column preserves existing ciphertext during plan
changes. Ciphertext replacement clears that override in the owning transaction.
The byte ledger meters the new field; migration retains trigger ordering and
rolls back with its KV version marker. The public gateway schema stays v19,
matching the operator-helper contract. Mailbox rev-2 ciphertext and wire contracts
are unchanged. Expiry scans use an explicit rowid alias, including tables with
an integer primary key.

Typed errors (HTTP status, also the WSS error `code`):

| Code | Status | Meaning |
| --- | --- | --- |
| `cloud_storage_quota_exceeded` | 429 | History/media pool has no room |
| `cloud_device_quota_exceeded` | 429 | Member device limit reached |
| `cloud_binding_quota_exceeded` | 429 | Member binding limit reached |
| `cloud_history_capacity_exceeded` | 429 | Existing bounded history/receipt guard refuses growth |
| `cloud_paid_required` | 403 | Paid service needed |
| `cloud_identity_conflict` | 409 | Binding already charged to another member |
| `cloud_authority_unavailable` | 503 | Shared admission is unavailable |

Pool refusal does not evict retained data to make a Paid write fit. Active
queue, frame, file, receipt and burst safety bounds remain in force. Logs contain
fixed grant, tier, quota and alert codes, booleans and counts only. No grants,
keys, proofs, endpoint URLs, billing identities or message content are logged.
