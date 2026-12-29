# Unbound Cloud service grants v1

Status: additive Phase 10 contract, not deployed or independently audited.
Read with [E2E v1](../spec.md) and the
[Phase 10 threat addendum](threat-model-v1.md). MUST and MUST NOT are normative.
No existing v1 field, limit, identity, cipher or operation changes.

## Encoding and trust

All objects use UCJ-1 and the common types/time units in spec §2. Wire readers
MUST use canonical byte parsing before shape checks. Unknown versions, types,
fields and signing keys fail closed. Each new document is `{body,signature}`;
signature is raw Ed25519 hex64 over `L(label)||C(body)` where
`L(x)=UTF8("UnboundChat/cloud_v1/"+x+U+0000)`. This is a separate registry from
`e2e_v1`. The final NUL is one byte. SHA-256 hashes are hex32.

Billing issuer is a configured opaque ASCII deployment ID, not a URL supplied by
a grant. Services pin an out-of-band issuer → key-ID → Ed25519-public-key map.
The billing signer MUST be separate from owner, connector and device keys.
Key rollover distributes the new public key before use, overlaps for at most
the grant lifetime, then removes the retired key. Suspected signer compromise
removes the key immediately. Never fetch a key or URL named by an untrusted
message. A valid billing signature proves service rights only.

## ServiceGrant

`label=service-grant`, maximum complete signed object 8 KiB:

```typescript
type ServiceGrant = {v:1,type:"service_grant_v1",issuer:string,key_id:hex16,
  grant_id:hex16,account:hex16,binding:gateway,
  audience:"mailbox"|"push"|"backup",generation:positive,
  issued:uint,expires:uint,services:("backup"|"mailbox"|"push")[],
  quotas:{envelopes_daily:uint|null,push_daily:uint|null,
    media_bytes:uint,backup_bytes:uint,retention_ms:uint,people:positive}}
```

`account` is an opaque mailbox account ID, distinct from Supabase/RevenueCat
identity. A migrated legacy UUID stays in the mailbox's account record; billing
allocates a hex16 protocol handle with an explicit durable mapping to that ID.
It MUST NOT reinterpret the UUID as a binding, guess links from email, or expose
the login/customer ID in a grant. `binding` is the exact existing v1 profile
binding, never a wildcard. `grant_id` is random and unique per issue.

`services` is a nonempty unique list sorted in ASCII order. The exact audience
MUST be both a service and the verifying service. Issue separate grants for
mailbox, push and backup audiences. The same account/binding generation applies
to all three. Unneeded service flags SHOULD be omitted to reduce disclosure.
No arbitrary feature, URL, role, price, store receipt, name, filename, health
detail, content hash, endpoint secret or content key is permitted.

`issued <= now < expires`; lifetime MUST be positive and at most 900,000 ms
(15 minutes), further bounded by the verified paid/grace end. No expiry skew
extension. Refresh normally starts after ten minutes, with bounded jitter and
backoff. A timeout means unknown; keep only the remaining validity of the last
grant. Never mint client grace or turn provider timeout into a refund.

## Revocation and freshness

`label=service-status`, maximum 2 KiB:

```typescript
type ServiceStatus = {v:1,type:"service_status_v1",issuer:string,key_id:hex16,
  account:hex16,binding:gateway,generation:positive,active:boolean,
  issued:uint,expires:uint}
```

Status has positive lifetime at most 60,000 ms. Billing's durable, serialized
ledger increments `generation` on any rights/quota/link change or revocation;
refreshing an unchanged grant does not. Status issuance time strictly increases
per account/binding whenever the signed status changes, even inside one clock
millisecond. Expiry and issuer key changes count as changes. The status and
grant are projections of one committed ledger generation, delivered with a
durable outbox and periodic reconciliation. An `active:false` tombstone is
terminal for that generation; reactivation requires a larger generation.

Before admission, verify status signature, account/binding, time and monotonic
pins. Persist `{generation,status_issued,status_hash,active}` **even if inactive or the
grant subsequently fails**. Then verify grant signature/scope/time and require
`status.active && grant.generation == status.generation`. Commit pins, counter
changes and the accepted operation atomically; reject concurrent stale work.
Exact same-status retries are safe. Lower generation or issued time, or changed
bytes at the pinned issued time, fail. Never clear pins on restart or grant
refresh. An empty store fetches fresh authenticated status before admitting work.
Local clocks must have a trusted monotonic time floor across restart; an unknown
or rolled-back clock blocks paid admission until reconciled. Do not refill quotas
on clock rollback.

Every new write/renewed session MUST use status no older than its expiry, including
long-lived WSS sessions. Revocation reaches a connected verifier promptly via the
outbox; a withheld update cannot extend admission beyond 60 seconds after the
last active status issue. Network loss past that window fails paid admission,
not decryption, recovery or direct self-host use. A fresh revocation still pins
when an old grant is presented. Storage operations need current status at reserve
and final publish; uncertain accepted uploads remain charged until reconciled.

## Linking and proof of possession

Cloud login is needed only when buying hosted service. Free self-host pairing,
local tools and keys do not depend on billing or a Cloud login. An owner who
wants official paid push for a self-hosted mailbox links it without moving data.

`label=cloud-link`, maximum 2 KiB, owner-signed:

```typescript
type LinkChallenge = {v:1,type:"cloud_link_v1",mailbox:string,
  account:hex16,cloud_account:hex16,binding:gateway,owner_key:hex32,nonce:hex32,
  issued:uint,expires:uint}
```

`cloud_account` is a stable opaque billing-login handle mapped to the authenticated
Cloud user. It MUST be explicitly signed along with the mailbox account; the
nonce alone is not a substitute for naming the intended linked account. It is
present only in this owner-reviewed challenge, never in public service grants.
`mailbox` is the exact preconfigured HTTPS origin (at most 256 ASCII bytes, no
path, credentials, query or fragment). The verifier compares the whole challenge
against its durable issued record and the v1 pinned owner. Max lifetime ten
minutes. The server requires **both** the matching authenticated Cloud account
and this owner signature, then atomically consumes the one-use random nonce and
stores the link. Matching login email is never proof. Wrong-account, wrong-host,
expired, changed and consumed challenges fail. This only links billing; it
does not register a v1 device, supply encryption keys or re-encrypt history.

A service grant is reusable during its lifetime, **not a bearer credential**.
Mailbox v1 endpoint authentication, current signed-list membership and request
replay checks remain mandatory. Push additionally requires registered target,
official-app proof and the authenticated sending connector; backup storage
requires authenticated object ownership. A copied grant alone authorizes nothing.
No new fields are inserted into v1 frames; service admission is a separate
control API/header whose negotiated capability is `cloud_grants_v1`.

## Quotas, sharing and accounting

`null` daily count means no paid daily plan cap; zero means no allowance.
All byte counts are encrypted storage bytes, including tags, padded manifests
and wraps. `people` includes the payer. These are service limits, never device
membership limits or cryptographic permissions. Values come from verified server
configuration; the proposal's 10 GiB media / 50 GiB backups / six people are
provisional pricing choices, **not fixed wire defaults**. Independent burst,
frame, queue, abuse and E2E v1 caps still apply, even with null daily limits.

The billing ledger owns the pooled quota row per account (or shared family
billing pool). A verifier resolves account to that trusted pool; never trust a
client's pool ID. Copies of a grant on multiple bindings/audiences do not create
multiple pools. Counter keys are pool + UTC day + metric, never grant ID, signer
key, binding, refresh or session. Services must share serialized reservations or
preallocated nonoverlapping budgets; independent counters with the full shared
allowance are forbidden. Different services enforce only their metric.

Count a new envelope once by `(binding,sender,id)` after v1 permission and
durable admission. Exact retry reuses its receipt/reservation; changed bytes
under the same ID fail. Denied writes receive no delivery ACK. ACK, revocation,
delete and recovery control traffic do not spend envelope quota, but retain
abuse limits. Count push per distinct registered target wake, deduplicated by
binding/target/wake ID; retries do not spend twice or imply delivery.

Reserve encrypted bytes before upload. Final commit checks received size,
ownership, hash of encrypted bytes and current rights. Concurrent reservations
cannot overrun the pool. Uncertain writes retain reservations until object-store
reconciliation proves their fate. Reads/deletes stay possible when full or lapsed;
releasing a reservation requires proven delete/abort, not elapsed time alone.

## Billing lifecycle

- Only a fresh server-verified purchase issues a grant. Webhook names, sandbox
  receipts and a client purchase screen never suffice. Deduplicate events and
  reject stale events against the durable generation/deletion tombstone.
- One Unbound Cloud service plan. Continuing paid legacy Pro can receive it
  without a second bill; old feature/sync rights remain separate. A lifetime or
  manual local-feature grant does not imply unlimited new hosted storage.
- Renewal cancellation keeps the verified paid end. Verified store grace or
  ordinary expiry's proposed seven-day service grace is encoded in `expires`
  by billing, never locally invented. Each short token remains at most 15 minutes.
- Verified refund/revoke increments generation and emits inactive status
  promptly, with no new paid grace. Transfers first revoke the former account's
  generation, then create service rights at the new account; pending delivery
  blocks new-account admission until old revocation is committed. A transfer
  never copies binding membership, content keys or profile policy.
- Account unlink/delete increments generation and retains a non-content
  anti-resurrection tombstone. Re-creation uses a fresh account handle and fresh
  owner link. Queued old events cannot revive it. Billing deletion does not
  destroy owner keys or automatically revoke the v1 device list.
- After lapse, fall back to the configured free hosted caps where available.
  Direct self-host service stays free. Deny new excess uploads; keep download,
  delete and recovery paths. The proposed hosted cleanup window is 30 days with
  warnings; cleanup is a service policy, never claimed cryptographic erasure.

Reference: [entitlements.ts](../reference/ts/entitlements.ts). It verifies signed
bytes and returns pins. Implementations own transactions, clocks, authenticated
Cloud sessions, quota storage, event delivery and key rollover. No service
grant opens E2E content or a backup.
