# mailbox_delete_v1 — owner-signed hosted mailbox deletion

Status: additive mailbox extension; frozen rev-2 envelope bytes are unchanged.
This is authenticated transport metadata, not an encrypted application operation.
Deploy the relay before clients. Older relays return `unknown_operation` (or
`downgrade_refused`); clients retain authority and retry, never assume deletion.

## Authenticated operation

On an ordinary, already authenticated **device-key** `/e2e/v1` WSS session,
send the exact UCJ-1 frame (maximum 1024 bytes):

```json
{"body":{"binding":"gw-example","epoch":1,"list_hash":"<64 lowercase hex>","nonce":"<32 lowercase hex>","time":1792972800000},"signature":"<128 lowercase hex>","type":"binding_delete"}
```

The exact top-level fields are `type`, `body`, `signature`. The exact body is
`{binding,epoch,list_hash,time,nonce}`. `binding` follows the rev-2 gateway ID
grammar; `epoch` is a positive safe integer, `time` a nonnegative safe integer
of UTC Unix milliseconds, `list_hash` the SHA-256 of the current complete
signed device-list UCJ-1 bytes (32 bytes lowercase hex), and `nonce` a fresh
random 16-byte lowercase hex value. No coercion, extra fields or grant/token.

`signature` is Ed25519, 64 bytes lowercase hex, over
`UTF8("UnboundChat/e2e_v1/binding-delete\0") || UCJ1(body)`, signed with the
**current signed device list's `owner_key`**. Device signing authority alone,
admin status, a connector key or account authentication never authorizes this.
The session device must still be in that list, with current binding, epoch,
list hash and live connection. The proof's time must be within 60000 ms of
relay time, inclusive; membership is rechecked after signature verification.

Success is exactly `{type:"binding_delete_ok"}`. It deletes mailbox authority,
push targets, witness state and ciphertext via the existing bounded deletion
sweep, and retires the original principal's live allocation slot. Permanent
mode/directory pins remain; deletion never allows converting or reusing the ID.
The acknowledgement follows successful allocation retirement; unknown outcomes
are retried. No signing key or message content is sent or logged.

## Idle expiry

Hosted `e2e_v1` bindings expire after 90 days without an authenticated mailbox
session or request from any current non-connector member device (foreground
or background fetch). Connector sessions and relay maintenance never count.
Pairing completion initializes `last_phone_activity`; existing paired bindings
without a clock start when first observed, and are never reaped on missing data.
Phone activity writes coalesce to at most one per hour. Each persists the end
of that coalescing hour as a conservative `last_phone_activity` upper bound,
so skipped writes cannot cause early deletion after a crash or hibernation.
Expiry can be delayed by up to one hour. Relay time is authoritative.

The binding alarm checks the deadline and uses the owner-deletion path: revoke
mailbox authority, remove ciphertext, witness state and push targets, and retire
the original principal's live allocation slot. Bounded sweeps finish erasure;
permanent route/mode pins and the terminal deletion tombstone survive. Idle
expiry creates no owner-signature receipt. Before refusing a ninth allocation,
the principal checks at most eight live bindings and retries admission once if
an idle binding was reaped. Active bindings and unattributed allocation debt
are never forgiven.

A deleted binding refuses WSS upgrades with HTTP 410 and
`{error:"mailbox_deleted"}` for peers other than the exact owner-receipt device.
A bounded HTTPS GET to the same route returns the same tombstone status, for
socket adapters that do not preserve the upgrade status.
This distinct terminal signal must stop reconnect/poll loops until re-pairing;
ordinary authentication, network and timeout errors are not deletion evidence.
The initiating owner device retains its restricted exact receipt retry below.

## Replay, receipt and local ordering

Deletion is terminal. A minimal durable receipt retains only the accepted
request SHA-256, binding/epoch/list hash, initiating endpoint ID and its public
**signing** key. No signed device list, encryption key, target or content is
retained in the receipt. That device can authenticate a fresh challenge after
deletion, including after hibernation, solely to repeat the **exact** accepted
frame. An exact retry is idempotent, including after its original time window;
it resumes incomplete deletion/retirement and returns the same success. Other
operations and changed/replayed proofs cannot use this restricted session.
The terminal receipt has no expiry, like the permanent binding pin.

The phone deletes the cloud resources first. It then stops binding activity,
persists the exact owner proof in the existing protected binding record, and
attempts deletion with a bounded network deadline. Only after an acknowledged
(and durably recorded) success may local binding authority be erased. A failure
or timeout preserves the route, owner/device keys, proof, and cancelled cloud
journal for retry on the next Delete/setup initialization. A non-owner device
only removes locally. Unpaired setups keep `boot_pairing_v1` cancellation.
Explicit `delete_expired` or `stale_epoch` refusals allow discarding the refused
proof and signing a fresh one against current local authority on the next try.

## Errors and diagnostics

Errors are exactly `{type:"error",code:C}`:

- `invalid_shape`, `invalid_encoding`, `limit_exceeded`: malformed or oversized.
- `unauthenticated`, `forbidden`: expired/wrong session, account provider,
  connector, nonmember, or wrong binding.
- `stale_epoch`: epoch/list hash does not match current authority.
- `delete_expired`: first acceptance is outside the time window.
- `invalid_envelope`: owner signature verification failed.
- `delete_replayed`: deleted binding received anything except its exact accepted
  proof from its initiating device. Exact idempotent retries are not a replay.
- `temporarily_unavailable`: deletion/retirement unavailable; retry exact proof.
- `unknown_operation`: extension unsupported; keep authority for retry.

Log only operation outcomes, fixed error codes/types, counts and durations.
