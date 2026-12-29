# Family policy v1

Status: additive Phase 10 contract. Uses UCJ-1, common types and the separate
[cloud_v1 signature registry](../entitlements/service-grant-v1.md).
Maximum signed policy 16 KiB; invite, acceptance and profile policy 2 KiB each.
No family field is added to the frozen E2E v1 device list or envelope.
Negotiate `family_policy_v1` on a separate connector control path before use.

## Roles and separate roots

A family is a service/operations group, not a content recipient set. Its
`owner_key` is a separately generated Ed25519 governance root, held by its owner.
It MUST NOT be reused as a v1 profile owner, endpoint or billing signing key.
Each member has a separate Ed25519 family identity, also separate from endpoint
and profile roots. Only the owner's family identity equals the governance root.
Each person's profile is a separate v1 binding with its own owner root, device
list, connector keys, local agent credentials, stores and OS isolation.

| Family role | Allowed through family control | Never granted by the role |
| --- | --- | --- |
| owner | Sign policy, invite/remove, assign roles, manage service pool; coarse health/metadata of opted-in profiles | Other profiles' content, keys, device enrollment, restore, shell |
| admin | Coarse health/metadata of opted-in profiles; request invites/maintenance for owner approval | Sign policy/invites, billing transfer, device membership, content, restore, shell |
| member | Own opted-in profile's coarse health/metadata | Other profiles' data or management |

The payer is mapped to service billing separately. Being the payer never makes
one a profile owner. An owner may also be payer, maintainer and profile owner,
but each operation must prove its own authority. Approved update/maintenance
execution needs separately owner-signed local policy; this contract gives no
general remote update, command or SSH right. Admin requests may be sent to the
owner for signing, never executed as authority by themselves.

## Signed family policy

`label=family-policy`:

```typescript
type Member = {id:hex16,key:hex32,role:"owner"|"admin"|"member"}
type FamilyPolicy = {v:1,type:"family_policy_v1",family_id:hex16,
  owner_key:hex32,revision:positive,previous:hex32,members:Member[]}
```

Members sort by ID; IDs and keys are unique. Exactly one owner has the pinned
family owner key. Owner change requires a new family and fresh opt-in, never an
unsigned role edit. Genesis is revision 1 with zero previous hash and just the
owner. Later revisions increment by exactly one and `previous=SHA256(C(previous
signed policy))`. The family owner signs all policy revisions. No admin or
profile device's signature substitutes. Hard parser bound is 64 members, separate
from a hosted grant's `people` limit; free self-hosting uses no billing cap.

Connector pins the family ID/root through the trusted owner setup, verifies
signatures and chain, then atomically stores policy plus its high-water mark.
Exact current-policy retry is a no-op; older or forked policies fail. It never
uses a cached admin role after committing a removal/demotion. A mailbox or billing
account cannot supply a replacement root. A connector missing fresh policy
reconciliation after recovery blocks family management, not local profile access.

## Invitation and join

Invites are addressed to a known member public key obtained over an authenticated
channel. They are not bearer links and contain no name, email or secret.
`label=family-invite`, signed by the pinned family owner:

```typescript
type Invite = {v:1,type:"family_invite_v1",family_id:hex16,
  policy_hash:hex32,revision:positive,invite_id:hex16,member:Member,
  issued:uint,expires:uint}
```

`policy_hash` names the complete current signed policy. Invite role is admin or
member, never owner. The member signs `label=family-accept`:

```typescript
type Acceptance = {v:1,type:"family_accept_v1",family_id:hex16,
  invite_hash:hex32,member_id:hex16}
```

Both signatures, exact family/scope/hash, current predecessor and a positive
lifetime at most ten minutes are required on first acceptance. Atomically store
an invite-ID receipt of the entire signed invite+acceptance hash and pending
membership. Exact retry is a no-op even after expiry; changed reuse fails.
Acceptance alone grants nothing. The next owner-signed policy must add that exact
ID/key/role. Advancing the policy invalidates all unused pending invites. The
commit and pending-invite consumption are one transaction. Invites cannot
overwrite existing/retired IDs or an existing key. Removal retires the member ID
for this family lifetime. A returning person needs a new explicit invite and ID.

Joining a family grants only service/operations membership. Profile access needs
that profile owner's separate approval and normal v1 device pairing; no keys are
delivered by the family invitation. A hosted service may refuse a join that
exceeds its people quota without changing the crypto meaning of membership.

## Profile opt-in and connector enforcement

`label=profile-policy`, signed by the **v1 pinned profile owner**, not payer:

```typescript
type ProfilePolicy = {v:1,type:"profile_policy_v1",binding:gateway,
  owner_key:hex32,family_id:hex16,family_owner:hex32,
  member_id:hex16,member_key:hex32,revision:positive,previous:hex32,
  active:boolean}
```

This associates one local binding with one exact family member and permits the
table's coarse operations. Family membership must already match member ID/key.
The connector gets `owner_key` from its independently verified v1 binding pin;
a family policy cannot choose it. Profile policy has its own revision/hash chain,
genesis 1/zero hash, exact retries and durable rollback pins. `active:false`
withdraws opt-in and survives restart. Rejoin/reassociation requires a fresh
profile-owner signature and next profile revision. Rebinding to another family
must first withdraw the old association atomically in the implementation's
per-binding global index; two active family stores for a binding are forbidden.

Every control request proves possession of the member identity through a signed
fresh connector challenge over the authenticated management channel. Bind proof
to the exact operation, binding, family/policy revisions, method and request
digest; consume the nonce durably. Never trust a client-supplied role or a login
email. Resolve current policy and opted-in profile on every operation. Health
and metadata are allowlisted: binding ID, connector version, coarse
`reachable|unreachable|unknown`, maintenance state, last server-observed heartbeat
and aggregate byte/count quota use. No profile name, path, session title, command,
filename, user content, raw error, tool name, model prompt or preview is allowed.
Detailed health stays in the profile's encrypted channel. Admin-facing data is
sent over an authenticated encrypted channel; do not add health fields to v1
public envelopes, logs or push payloads.

Content operations **always** use normal v1 endpoint proof, current device list
and sender-derived profile routing. `FamilyStore.allows(...,"content"|"restore")`
deliberately returns false for every role, including owner. That does not stop a
person using a separate valid profile-owner/device authority. Do not add a family
admin to a profile's v1 signed list for convenience: all list members can see all
that binding's content. OpenClaw needs separate instances/bindings unless real
operator isolation is proven; never share an all-powerful operator token.

## Removal and keys

Family removal/demotion is a next owner-signed policy. It immediately denies
family operations and future service allocation after admission reconciliation.
Invalidate related control sessions, pending invites and cached roles. Removing
someone from a billing family does **not** take ownership of or destroy that
person's independently owned binding. Their direct self-host use and owner-key
recovery remain available. Paid service removal uses a billing generation bump.

If a removed person was deliberately enrolled as a content device on someone
else's binding, that **profile owner** must also perform v1 §7 removal and fresh
encryption-key rotation for every surviving endpoint, including connector. Freeze
new dispatch/content sharing for that affected binding until this commits, or
explicitly report revocation pending; a family signature cannot forge a v1 list.
Use the existing recovery exchange if a gap blocks management. Remove separately
granted OS/agent credentials and rotate exposed secrets outside this protocol.
Already read content and saved backups cannot be erased. Old archive access is
governed by owner backup keys, not family roles. A family owner cannot rotate or
recover another profile's root. Host root access defeats family privacy; deploy
separate OS users/containers or servers for that threat.

Reference: [family.ts](../reference/ts/family.ts). State snapshots model durable
transactions/reloads; they do not implement transport, host isolation or v1
device-list rotation.
