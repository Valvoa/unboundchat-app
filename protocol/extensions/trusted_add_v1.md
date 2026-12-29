# Trusted device add v1

Version: `trusted_add_v1`. Implementation amendment;
independent security review pending. Explicit opt-in by scanning this invitation.
This extends bootstrap only. It changes no frozen QR, Pair transcript, list,
application operation, cryptography, device authority, or mailbox frame.
Old clients reject the new invitation; no fallback to genesis is allowed.

## Private invitation

Only a current trusted admin requesting `pair_offer` receives the invitation,
in its existing private sealed `pair/offer` reply. It is displayed only there,
never broadcast, logged, put in push hints, or sent in clear through the mailbox.
Its exact UCJ-1 shape is:

```ts
{body:{extension:"trusted_add_v1",qr:QR,owner_key:hex32,admin:boolean,
       epoch:positive,list_hash:hex32},signature:hex64}
```

`qr` is the unchanged pairing QR; its secret is short-lived (at most ten minutes)
and single-use. Apply the shared [pairing time rule](../spec.md#6-pairing-state-machine):
allow at most 60000 ms future issuance, reject greater skew as `clock_skew`
with numeric `clockSkewMs`, and never extend expiry or the ten-minute window.
`owner_key`, `epoch` and `list_hash = SHA256(C(current_list))`
pin the trusted device's current owner-signed chain head. `admin` is the exact
role approved in the requesting admin's encrypted `pair_offer` request.
The connector signs `UTF8("UnboundChat/trusted_add_v1/invitation\0") || C(body)`.
The trusted device checks signature, URL, binding, connector keys, owner, epoch,
head hash, role and expiry against its local pins and its request before display.
The joining device obtains its initial owner pin from this private trusted
handoff, never from a mailbox response, and creates no owner secret.
This is explicit local trust/upgrade consent; a mailbox cannot opt a client in.

## Authenticated cancellation receipt

Each trusted `pair_offer` also reserves its `clientActionId` as a
**cancellation-only** `plan_id`. This handle owns no membership lock and cannot
stage keys or commit a list. The requesting current admin cancels it with the
existing encrypted application operation:

```ts
{operation:"membership_cancel",body:{plan_id:offerClientActionId,
                                    clientActionId:offerClientActionId}}
```

Only that original admin may cancel it. The connector atomically erases the
secret, records permanent `cancelled` pair state and aborts any still-staged
membership plan for that invitation. The ordinary, correlated, authenticated
`membership_plan` reply is the receipt of successful cancellation: it names the
same two IDs, with empty `remove`/`proposals` and null `added`/`candidate_hash`.
It is sent only after the cancellation commits. A copied invitation and even an
exact saved chain-request retry fail after cancellation, including after restart.
Exact cancel retries return the same public result. Already committed membership
cannot be cancelled through this handle.

The app erases local bearer material before sending, keeps non-secret retry
metadata while receipt is pending/unknown, and records permanent `cancelled`
state only after checking that receipt. Startup erases abandoned pending secrets;
expiry cleanup does not depend on a display or a completed mailbox reply.

## Full chain before hello

After validating the invitation, the joining device creates its fresh endpoint
with exactly the approved admin flag. Before §7 hello it fetches the complete
chain, genesis first, using the existing single-recipient sealed Pair envelope
and outer `{type:"pair",pair_id,envelope}` frame. These two new encrypted payloads
negotiate only this bootstrap extension:

```ts
{kind:"trusted_add_v1",operation:"chain_request",
 body:{device:Device,invitation_hash:hex32,after_epoch:nonnegative}}
{kind:"trusted_add_v1",operation:"chain_result",
 body:{invitation_hash:hex32,after_epoch:nonnegative,lists:DeviceList[],more:boolean}}
```

`invitation_hash = SHA256(C(invitation))`. Each page contains 1–32 consecutive signed lists and at most 49,152 body
bytes. Pack as many as fit, retaining the existing 64-KiB bootstrap bucket and
150,000-byte frame limits. `after_epoch=0`
asks for genesis; every following request uses the last returned epoch. The connector
verifies the endpoint self-signature, invitation hash, approved flag, expiry,
current head, and strict contiguous progress. The first valid request binds the
invitation to that exact endpoint; a different endpoint fails. Exact page retries
return the saved sealed response and have no membership effect. Reusing an
envelope ID with changed bytes fails. Each response binds its request
cursor and invitation hash. No untrusted `more` can select a head.

The joiner verifies every owner signature, binding, epoch, predecessor hash and
survivor key rotation, starting at genesis, and requires the final hash and
connector keys to equal the invitation. A missing, skipped, reordered, tampered,
wrong-owner or stale chain fails closed before hello. Each list retains its
32-KiB limit. The chain-head guard is epoch 1024, matching the app's existing 32 list pages
of 32 entries. Existing per-pair limits of 16 stored packets and 1 MiB still
apply, including ordinary Pair packets. These bound actual transfer capacity;
the guard is not a capacity promise. Any exceeded limit fails closed
(`limit_exceeded`), with no truncated-chain fallback.
No check advances the application stream, ACK, or installed membership.

## Frozen pairing and owner commit

Hello, MACs, SAS, both explicit code confirmations, owner-only membership commit
and all-survivor rotation remain §7/§8. Hello must match the endpoint bound by
chain fetch and the pinned owner. Unknown owners still fail. The connector
refuses membership prepare/commit if the invitation head changed. The joiner
accepts only the owner-signed immediate successor of the verified head, with its
exact paired endpoint and flag. Only then install the complete verified chain
and result atomically. Only the existing owner device may sign that successor.
Expiry, cancel and successful commit erase all protected plaintext copies of
the invitation secret. No extension packet can grant owner authority.

Vectors: `protocol/vectors/trusted-add-v1.json`. Native key-store, power-loss,
and independent security-review qualification remain separate.
