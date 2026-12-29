# desktop_stream_v1 — targeted, volatile Bot Desktop stream

Status: **new review draft**, not deployed or independently audited. This is an
explicit opt-in extension of Phase 2, with a new domain and recipient-subset rule.
It does not change `e2e_v1`, its recipient rules, counters, vectors or stores.
MUST/MUST NOT are normative. Both endpoints and the tunnel MUST explicitly
negotiate `desktop_stream_v1`; absence fails closed, never falls back to chat,
media, plaintext, or the existing durable `live` operation.

## Flow and authority

1. The encrypted phone-tool request saves the help ID, reason and expiry. Its
   sole wake classification is `notify_class:"attention"`. The reason, desktop
   identity, upstream ticket, viewer ID and image never enter push metadata.
2. After phone unlock and current phone/view permission checks, open a dedicated
   authenticated stock Hermes control connection for this viewer. Call
   `display.observe`; consume the 30-second single-use ticket immediately on
   loopback `/api/display/ws?display_ticket=...`. Neither ticket nor viewer ID
   leaves the connector. `stream_id` is the random opaque phone-bound handle.
3. Start in Watch mode. Complete Setup and Ack below before passing RFB bytes.
4. Take over requires trusted exact T3 review and fresh biometric proof, bound
   to binding, phone, current handle, session and membership epochs, pinned list
   hash, operation and expiry. Then call stock `display.lease.acquire` on the
   **same** control connection. Require holder `human`, a valid positive lease
   epoch and `viewer_hash = hex(SHA256(UTF8(viewer_id)))[0:12]` in the response.
   Approval alone and a successful RPC alone do not enable input.
5. After acquire, rotate the stream key, ID and session epoch; re-observe on
   the same control connection and start a fresh RFB handshake, then issue signed
   mode `control` Setup. The old RFB socket closes abnormally so idle reads wake
   without releasing the lease or splicing away part of an RFB message. Input waits for its Ack. A failed/uncertain acquire or
   setup never enables input and never automatically releases the human lease.
6. Hand back disables local input first, then explicitly calls stock
   `display.lease.release` with this viewer ID. Require holder `agent` before
   reporting release. An expired live setup may still hand back its exact held
   viewer, on the authenticated original phone connection. It grants no new input.
7. Close/background/link loss uses abnormal stock WS close (1011); never use
   1000 or 1001 for these events. The human lease remains held, including after
   expiry, revocation or connector death. Close does not mean Hand back.
   Retain the control connection while the phone reconnects; re-observe with its
   connector-held viewer ID. Reconnect always starts Watch with fresh keys.
   If that connection/process is lost, never claim its old viewer ID on another
   connection: stock refuses it. Trusted local recovery or a new approved
   takeover is required; do not force-release or resume the agent automatically.
8. Keep the last acknowledged handle as a recovery alias until a valid Ack for
   the replacement Setup. If Setup or its reply is lost, that handle MUST still
   permit authenticated reconnect and Hand back on the retained control
   connection, including after stream expiry. It MUST NOT permit input, takeover,
   old Ack admission, key reuse or counter reset. Reconnect issues a fresh Watch
   Setup; it never restores the old stream. A valid replacement Ack retires the
   alias. Current phone and membership checks apply to every recovery operation.

The stock lease fences browser/computer tools. It is not a sandbox against an
agent's arbitrary same-user terminal processes.

## Reviewed recipient-subset rule

This permission applies **only** to `desktop_stream_v1` Setup. There is exactly
one HPKE wrap, for the currently approved phone's exact endpoint and current
`key_id` from the verified owner-signed list. Connector is the current list's
connector. No other device, owner root, backup key, mailbox or service gets a
wrap. A phone cannot nominate a different phone. No generic subset option is
added to `e2e_v1` envelopes. Existing broadcast-envelope authorization is intact.

Trusted context includes pinned binding, complete verified current membership,
its epoch and signed-list hash, connector/phone public keys, the pending session
epoch and local time. Network-provided list metadata is not trusted context.

All JSON uses UCJ-1 from Phase 2, exact fields, canonical byte comparison,
nonnegative safe integers and lowercase hex. IDs are random hex16; keys/digests
are hex32; signatures hex64. Time is Unix milliseconds.

```
SetupBody = {
  v:1, extension:"desktop_stream_v1", binding:gateway,
  connector:hex16, phone:hex16, key_id:hex16,
  membership_epoch:positive, list_hash:hex32, session_epoch:positive,
  stream_id:hex16, issued:uint, expires:uint,
  mode:"watch"|"control", clipboard:false
}
Setup = {body:SetupBody, wrap:{enc:hex32,ct:hex48}, signature:hex64}
Ack = {setup_hash:hex32, signature:hex64}
```

`session_epoch` is the fresh authenticated phone request's monotonic session
generation, independent of the membership epoch and chat sequence. Every
reconnect and mode/key change uses that request's exact generation, which MUST
advance beyond every previously admitted request, including failed requests;
every setup allocates a fresh random stream ID. At restart all old pending/active
streams are gone. A phone admits Setup only for its current
foreground open/reconnect/mode-change exchange, once, then pins the exact hash
and epoch; an unsolicited or repeated Setup cannot reinstall keys/reset counters.
The reference validates trusted pending epoch; the transport/phone adapter owns
pending-exchange admission. The phone adapter MUST durably advance a per-binding
session-generation floor before each signed open/reconnect/mode-change request;
the connector captures the generation from trusted admission for each request,
before asynchronous approval or stock work, and binds the resulting Setup and
takeover review to it. It MUST spend that generation even if approval or stock
work fails, reject replayed/lower generations before side effects, and allow
gaps. It MUST NOT derive the generation by incrementing its last successful
Setup or by reading a later request after asynchronous work. Failed requests
do not change the active cipher's epoch. Never reset the phone's floor on
app/connector restart or learn the expected epoch from an unsolicited Setup.
Only this small generation metadata persists,
never keys or frame content. An Ack is accepted only once for that exact pending
setup. A replay after close cannot reopen the stream.

The phone requires `issued - now <= 60000`, `now < expires`, and
`0 < expires-issued <= 600000`, using the shared pairing future-issue tolerance.
The connector issued these times and requires strict `now >= issued` for both
setup creation and every cipher send/receive check.
Greater peer future skew is `clock_skew` with numeric `clockSkewMs`; invalid windows
and elapsed expiry remain `stream_expired`, with no expiry grace. Require exact
current membership and pending session epoch, binding, connector and phone/key ID. All
setup bodies are metadata only; no profile name, desktop address, reason, ticket,
viewer ID, screen content or credential is present. Their size/timing/mode leaks
are explicit; transport auth and TLS remain mandatory.

## Cryptographic bytes

`D(label) = UTF8("UnboundChat/desktop_stream_v1/" + label + NUL)`.
This registry is separate from Phase 2's domain registry.

- Generate random 32-byte `stream_key`. Reuse Phase 2 RFC 9180 base-mode suite
  X25519/HKDF-SHA256/AES-256-GCM, one fresh ephemeral key and sequence zero.
- HPKE `info = D("wrap") || SHA256(C(body))`; AAD `C(body)`; plaintext
  `stream_key` (32 bytes). Exactly one wrap gives 48 ciphertext bytes.
- Connector Ed25519 signs `D("setup") || C({body,wrap})`. Verify before unwrap.
- `setup_hash = hex(SHA256(C(Setup)))`. Phone Ed25519 signs
  `D("ack") || C({setup_hash})`. Verify using that phone's current signing key.
- `prk = HKDF-Extract(SHA256(C(body)), stream_key)`.
- For each direction `d` below, `key[d] = HKDF-Expand(prk,D("key/"+d),32)`
  and `base_nonce[d] = HKDF-Expand(prk,D("nonce/"+d),12)`.
- `nonce[d,sequence] = base_nonce[d] XOR I2OSP(sequence,12)`.

Fresh keys on reconnect, mode change or membership change are mandatory. The
connector implementation retires the whole viewer on membership change; opening
a replacement requires fresh current admission. Erase stream/derived/ephemeral
keys and queued bytes on retirement. No HPKE context reuse. Fixed keys/nonces
exist only in public deterministic vectors. No forward-secrecy/secure-JS-heap
claim is made; Phase 2's endpoint-compromise limitations still apply.

## Live frames

```
Header = {v:1, stream_id:hex16,
  direction:"connector_to_phone"|"phone_to_connector",
  sequence:positive, type:"rfb"|"close", length:uint}
Frame = {header:Header, ciphertext:hex(length+16)}
```

Header contains exactly the framing table's version, stream ID, direction,
sequence, type and plaintext length. Binding, phone and epochs are committed by
Setup and key derivation, not repeated in each header. RFB plaintext is at most
65536 bytes; close plaintext is empty and means stream retirement only.
AEAD is Phase 2 AES-256-GCM with 128-bit appended tag and
`AAD = D("frame") || C(header)`. Header edits fail authentication. Ciphertext
is hex only for this UCJ-1 reference framing; maximum encoded frame is 132000
bytes, checked **before parsing**. This draft has no alternative binary format.

Each direction starts at sequence 1; accept exactly next, reject lower as replay
and higher as gap. Check scope, epoch, expiry, direction, lengths and tag before
committing sequence. Failed authentication never advances state. Serialize each
direction; concurrent operations are refused rather than sharing a nonce. Stop
before safe-integer exhaustion. Gaps/unknown RFB framing require reconnect with
fresh keys, never byte loss, counter reset or durable repair. Recheck current
membership/lifecycle after async work before forwarding plaintext. A new cipher
instance cannot be made from an already admitted/retired setup.

## Input, clipboard, buffering and priority

Both the connector byte gate and stock lease/RFB filter are required. Watch
allows handshake, pixel/encoding setup, update requests and other framed
non-input protocol messages; it drops KeyEvent, PointerEvent, ClientCutText,
SetDesktopSize and QEMU Extended KeyEvent, including split/coalesced messages.
A partial input message cannot inherit an approval granted after it began.
Force ClientInit shared flag to 1. Unknown message types fail closed.

Clipboard is off in both directions. v1 has no paste grant yet: drop ordinary
and extended client/server clipboard messages. Explicit paste needs another
reviewed negotiated operation and exact approval; do not simulate it through
chat arguments. The initial implementation negotiates only Raw, CopyRect,
DesktopSize and LastRect with 32-bit pixels and at most 4096 by 4096 dimensions, so it can safely frame and remove
server clipboard bytes without buffering an entire framebuffer. Unsupported
encoding/format closes the stream. This is a deliberate compatibility/performance
limit, not a noVNC compression claim.

Queues MUST stay at or below 1 MiB per direction. Refuse an over-capacity chunk
without consuming it; the producer retains that exact chunk until drain. Stop
reads/update requests near the high watermark and resume after drain. At most
one pending output frame may be retained for exact retry. Never discard arbitrary
RFB bytes and continue; a push-only stock socket that cannot be paused closes
the entire stream with 1011 on sustained overflow and needs a fresh reconnect.
Do not accumulate unbounded promise waiters or socket buffers outside the cap.

The tunnel live writer is physically separate from the durable control/chat
writer (or has equivalent independently bounded nonblocking priority admission).
Chat and approvals get admission first each turn and never wait on a stuck live
write. Frames bypass `Publish`, the durable ordered App stream, blobs, retries,
ACKs, receipts, database, logs, tracing, crash journals and backups. Screenshots,
clipboard and key/pointer bytes have no durable path. Setup/key/handles are
volatile too. the viewer's `retire(streamId)` hook must synchronously call the old
writer's `stopLive()` and erase its tunnel queue; each replacement setup gets a
fresh live writer. Old queued ciphertext is never replayed into the new stream. Logging is codes/counts only. Do not put live bytes in the current
`transient` API, which writes to the durable stream.

## Targets and implementation boundary

Proposed targets, **not measurements**: input-to-paint p95 <=200 ms on a good
regional link; initially 10–15 updates/sec, bounded resolution, <=64 KiB RFB
chunks and small separate input frames. The phone viewer must bundle reviewed
local noVNC assets, keep E2E in Dart, restrict its bridge, block screen capture
and clear pixels on lock. This lane supplies no Flutter viewer, relay routing,
production capability negotiation or physical-device/latency qualification.

`protocol/reference/ts/desktop-stream*.ts` is the executable byte/state reference
and deterministic generator. It reuses the connector's tested Phase 2 primitives
via `desktop-stream-crypto.ts`. `connector/src/desktop/` supplies the stock
loopback adapter, viewer lease coordinator, RFB gates and volatile queues.
`connector/src/e2e/live-lane.ts` is the sole additive E2E hook: a MailboxClient
wrapper plus a separate volatile writer. The integration owner must wire its
admission/lifecycle to the tunnel and provide the trusted membership and T3
policy adapters. None is silently attached to the frozen mailbox protocol.
