# mailbox_push_v1 — device-key push target registration

Status: additive mailbox extension; frozen rev-2 envelope bytes are unchanged.
This is transport metadata, not an encrypted application operation. It works
for Guest and signed-in phones without account authentication or Supabase.

## Authenticated operation

On an ordinary, already authenticated device-key `/e2e/v1` WSS session, send
this exact UCJ-1 frame (no grant, bearer token, device selector or URL token):

```json
{"body":{"target":{"fid":"cAAAAAAAAAAAAAAAAAAAAA","provider":"fcm"}},"type":"push_target"}
```

The exact body is `{target:T|null}`. `T` is exactly one of:

- `{provider:"fcm",fid:string}`: FID matches `^[cdef][A-Za-z0-9_-]{21}$`.
- `{provider:"unifiedpush",token:string}`: at most 8192 characters, containing
  the existing WebPush credential JSON with exactly `endpoint`, `p256dh`,
  `auth`. Endpoint is HTTPS, at most 4096 characters, with no credentials,
  fragment, non-443 port or private/local/special-use host. Keys are canonical
  base64url: a 65-byte uncompressed P-256 public key and 16-byte auth secret.
  Delivery retains the existing DNS/public-address/redirect protections.
- `{provider:"apns",token:string,environment:"sandbox"|"production",topic:string}`:
  token is lowercase even-length hex, 16–4096 characters; topic matches
  `^[A-Za-z0-9][A-Za-z0-9.-]{0,254}$`.

Target UCJ-1 bytes are bounded to 12288; the complete frame to 12352 bytes.
Unknown or missing fields, arrays and unknown providers are `invalid_shape`;
size overflow is `limit_exceeded`. No coercion is permitted.
`null` removes this session device's target. Success is exactly
`{type:"push_target_ok"}` for both registration and clear.

The session must belong to the current signed device list and its binding,
epoch/list hash and live socket. Connector, account-authenticated, provisional,
expired, removed and wrong-binding sessions cannot register targets. There is
no client-selected device ID: only the authenticated device can alter its own
target. Targets survive sessions and epochs that retain the device, never
re-enrol a revoked device. Removal from the signed list deletes its target in
the list commit; binding deletion removes all targets immediately (within the
§17 24-hour maximum). Credential replacement and clear are atomic.

At most ten actual changes per device per 60-second fixed window are allowed;
excess is `rate_limited`. Exact retries are idempotent and consume no changes.
The bounded counter survives reconnects and is deleted with the device.

## Compatibility, wake and diagnostics

There is no mailbox extension negotiation in rev 2. Unknown operations return
`{type:"error",code:"unknown_operation"}`. Clients treat this as unsupported,
log it, and continue encrypted chat. Older relays returned `downgrade_refused`
for unknown operations; clients may recognize that response only for this
optional registration attempt. Deploy supporting relays before clients.

Registration must never block chat: use an independent device-key session.
Retry transient/unknown outcomes only at the next session opportunity with
bounded backoff; token rotation registers the latest target. Removal/unpair
attempts `null` before closing the captured session. Offline removal cannot
prove remote clearing; signed-list revocation or binding deletion remains the
authoritative retention mechanism. Tokens are never persisted by this client
extension or included in URLs, logs, telemetry or error text.

Wake remains exactly §18 `{v:1,binding,device,epoch,cursor}`. Providers see no
content; preview text is built after local authenticated decryption. Log only
registration outcomes/codes, clear, rotation, and wake/fetch/notification
outcomes, with counts/durations and opaque references when needed.
