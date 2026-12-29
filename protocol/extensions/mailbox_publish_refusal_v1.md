# mailbox_publish_refusal_v1

A hosted mailbox publisher can use this extension to match a stream conflict
to the exact envelope it submitted.

## Negotiation

The client offers the extension by sending `Unbound-Publish-Refusal: 1` on
the hosted `/e2e/v1` WebSocket upgrade. After successful authentication for
ordinary publication on an established binding, a supporting relay adds
the numeric field `"publish_refusal":1` to the canonical `authenticated`
frame alongside `type`, `session` and `expires`.

The acknowledgement applies to the authenticated socket and survives relay
hibernation. A reconnect requires a fresh offer and acknowledgement. Clients
use legacy framing when the offer or acknowledgement is absent. Older relays
ignore the header, and supporting relays ignore unsupported offer values.
Provisional registration, bootstrap and deletion-only sockets are ineligible
for negotiation. Live and direct traffic keep their existing framing.

## Refusal

If the durable sender and epoch sequence fence rejects a fully validated
ordinary `publish` with `idempotency_conflict`, the relay sends this
canonical UCJ-1 frame to the negotiated publisher.

```json
{"code":"idempotency_conflict","hash":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","type":"publish_refused"}
```

The `id` is the submitted envelope's header ID as 32 lowercase hexadecimal
characters. The `hash` is SHA-256 of `C(Envelope)`, including the signature,
as 64 lowercase hexadecimal characters. Clients match both fields to an
outstanding submission on the current negotiated socket.

A matching live receipt still returns its original `stored` frame. A live
receipt identity mismatch, a blob reservation conflict, or a stream conflict
on an unnegotiated socket returns the existing bare error frame. Other
errors keep their existing framing. The refusal describes the current
submission. Delivery evidence and signed peer outcomes retain their
existing semantics.

Deploy relay support before enabling client offers.
