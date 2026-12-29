# mailbox_wake_v1 — opt-in connector fetch hints

Status: additive mailbox transport extension; frozen rev-2 envelope bytes,
authentication frames and the `/e2e/v1` upgrade URL are unchanged. No encrypted
application capability or new execution authority is introduced.

Connected-connector budget amendment: a proposal; not shipped
by this change. Negotiation bytes and the phone-side contract are unchanged.

## Negotiation and exact bytes

After authentication and verification of the current signed list, an ordinary
(non-live) connector session may send exactly these UCJ-1 bytes:

```json
{"extension":"mailbox_wake_v1","type":"wake_subscribe"}
```

The relay accepts only a current authenticated session whose endpoint is the
current list's connector. App devices, provisional, stale, expired, mismatched
connection/origin and live sessions are refused using the existing error shape
with `code:"forbidden"`. Unknown/missing fields or an incorrect extension are
`invalid_shape`. Success is exactly:

```json
{"extension":"mailbox_wake_v1","type":"wake_ready"}
```

The subscription is scoped to that authenticated socket, retained in its bounded
(2048-byte maximum) hibernation attachment. It must be negotiated again after
every reconnect, epoch change or session renewal. A relay without this extension
returns exactly `{"code":"unknown_operation","type":"error"}`. The connector
consumes that optional-operation reply and keeps polling on the same socket;
it must not enter receipt-mismatch handling or reconnect for this reply.

## New-envelope notification

After committing a new envelope and sending its normal `stored` reply, the relay
sends this frame to every open, subscribed, ordinary session of the current
connector when that connector is among the envelope's recipients. The example
sender is a public test endpoint; production uses the envelope header's sender:

```json
{"extension":"mailbox_wake_v1","sender":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","type":"wake"}
```

`sender` is exactly 16 bytes of lowercase hex. Keys are sorted, there is no
whitespace, and there are no other fields. Tests pin all three canonical frames.
The relay revalidates connection, origin and current membership for each send.
All notify classes (including `silent`) qualify. Exact idempotent publication
retries do not generate another wake. Send failures are isolated per recipient;
they cannot change the publisher's stored receipt or send it an additional error.
Unsubscribed sessions never receive any extension frames. No relay coalescing
or operational flag is required; rollback redeploys the previous relay.

A wake contains no cursor or ACK. It names only a sender to fetch; it never
advances a cursor, authorizes decryption or executes an action. Untrusted sender
hints outside current membership are discarded. A lying relay can only induce
budgeted work. Existing envelope verification, committed cursors, action
idempotency and witness fences remain authoritative.

## Connector scheduling and compatibility

Validate and consume negotiated wakes below the single WSS receipt reader,
before resolving any waiter or entering the frame queue, including while waiting
for `stored`, `blob_reserved` or `batch`. Wakes never extend receipt deadlines.
Malformed or unnegotiated wakes are `invalid_shape`. All other unknown-frame and
queue-limit checks remain in force, including the 128-frame limit.

Keep a dirty sender set and schedule on the leading edge within 50 ms (the
reference connector uses 25 ms). Coalesce a sender that is already dirty or
in flight: duplicate wakes must not schedule an extra fetch. One fetch may
return up to 100 envelopes. Continue authenticated `batch.more` promptly, fairly
across senders, while work allowance remains. Retain pending senders on budget exhaustion, and schedule a
bounded retry when the persisted window/backoff permits, without busy-looping.
After `wake_ready`, catch up every sender once to recover pre-subscription mail.

Only on a negotiated session, fallback polling is every 60 seconds and skips
senders fetched for any reason in the preceding 60 seconds. Without negotiation,
retain the existing 15-second polling of all senders. Lost wakes are recovered
by fallback/reconnect, including a new publication whose wake was coalesced
with an in-flight fetch. The hint is not a latency guarantee when work allowance
or the receipt reader is busy.

## Connected-connector work budget

Only a hosted connector's fetch pump on the **current authenticated session**
that received `wake_ready` uses the `connected_connector` profile. Wake, catch-up,
`batch.more` and fallback fetches on that negotiated session all share, per
binding and per fixed 60-second window:

- **120 fetch attempts**, each still limited to 1 MiB and 100 envelopes. A wake that arrives during an in-flight fetch needs one coalesced follow-up fetch, because the relay may have read that batch before the woken envelope committed. So one conversational exchange costs about two fetches; the crypto caps below, not the fetch count, bound the CPU work;
- **1024 signature-check attempts**;
- **512 decryption attempts**;
- **one in-flight worker**, serialized by the same persisted shared work lease.

Count attempts before work, including invalid envelopes and recovery checks.
Stop processing a batch when its crypto allowance is exhausted; its remaining
envelopes wait for later windows. Preserve envelope validation, signed membership,
committed cursors, action receipts/idempotency and witness fences unchanged.

The caller selects the profile; a persisted profile is diagnostic state, never
permission to reuse it on a later session. Persist that selection **in the same
budget record** as the counters, hint deduplication, monotonic window wait and
failure backoff. Never create a separate allowance for each profile. Switching
profiles preserves all spent work and the original window: for example, four
fetches under the default profile leave at most 26 under `connected_connector`,
and returning to default after four or more fetches permits none until that
window expires. Repeated switches, reconnects, restarts and clock changes must
not reset counters, move the deadline earlier or refill the window. Where elapsed
time cannot be proved after restart, conservatively wait the saved remainder.

Keep the persisted/shared failure backoff **1, 2, 4, 8, … 300 seconds**, with only
a successful authenticated fetch clearing failures. Retries still spend the
same allowance. Retain deferred senders and log budget deferral; do not spin.

This is a narrowly scoped replacement for the phone budget in
[rev-2 §18, Platform key handling and notifications](../spec.md#18-platform-key-handling-and-notifications).
That section bounds foreground, headless and Notification Service Extension
work together to protect phone battery, memory and OS execution time. A hosted
server connector is a continuously running process: runtime-open, message,
ACK, events and actions require several sequential mailbox fetches for an
ordinary exchange. Four fetches per minute can therefore stall that exchange
until the next window, adding up to 60 seconds even with prompt wakes. The
connected profile budgets this server work without changing any phone policy.

A lying relay can generate false or repeated hints but cannot select a larger
profile, invent a trusted sender or grant execution authority. Its induced work
is bounded by 120 bounded fetches (at most 120 MiB of batch bytes), 1024 checks and
512 decryptions per binding per window, one worker, coalescing and failure
backoff. This remains bounded, cheap, idempotent mailbox/crypto work: invalid
bytes cannot advance authenticated state or pass action/witness fences, and
replayed valid actions retain their original receipts. No plaintext, provider
call or new effect is authorized by a wake alone.

**Unnegotiated sessions retain exactly the default profile:** 4 fetches, 128
checks and 32 decryptions per binding per fixed 60-second window. Every app-side
budget, foreground/headless/NSE policy, local/live delivery path and production
poll interval remains unchanged. Negotiate again on every new socket; a saved
connected profile must never upgrade an unnegotiated session.

Diagnostics contain fixed negotiated/unsupported, selected-budget-profile,
wake-received, fetch-reason (`wake`, `fallback`, `catchup`, `more`), send-failure
and budget-deferral codes
and counts only. Never log envelope bytes, endpoint IDs, content or credentials.
