# Stock Hermes native approvals (connector-local integration)

This connector integration uses the existing E2E App v3 prompt and answer shapes.
It adds no mailbox permission, public credential, Hermes modification, or wire
revision. The app's existing approval card displays the native redacted command,
then its description, with exactly the choice IDs offered by that native
request: `once` / **Allow Once** (primary), optional `session` / **Allow Session**
and `always` / **Always Allow**, and `deny` / **Deny** (danger). Session and
permanent grants have stock Hermes's meanings; smart denials retain only the
choices stock allows. Edit approvals and secret prompts are unsupported. Stock
command/description text stays out of operational logs.

## Local authority and routing

The binding's configured profile home (the same local state configuration used
for title synchronization) supplies `state.db`. The connector opens it read-only,
with `query_only`, a bounded busy timeout, and a single SQLite read snapshot.
Exactly one `gateway_routing` entry must name the route and owner. Its canonical
session ID must identify a `sessions` row with matching relay source, chat and
thread. An absent, ambiguous, malformed, oversized or unsupported index fails
closed. The persisted compression ancestry selects its canonical admission root;
explicit reset, branch and delegation forks retain their own identity. Cycles
and overlong ancestry fail closed. Old session chronology and the legacy
`sessions.json` mirror never select an approval target. A reset/compression must
update the primary routing index before the connector can attach its replacement
session. Losing a route invalidates its existing cards. Dispatch checks the route
again and retires a queued answer if that route changed or the card already closed.

The connector discovers the runtime through the same-user, private POSIX control
socket (including stock's private pointer file for long socket paths). Named
profiles can use the stock multiplexer's root socket only when `served_profiles`
identifies that exact home. It requests a fresh 30-second `interactive` ticket,
then connects to the discovered loopback `/api/ws` with the stock ticket
subprotocol. `runtime.describe` must confirm instance and profile. The ticket is
memory-only, is never logged/persisted/exported to a phone, and has no relationship
to relay enrollment secrets. Windows named-pipe peer authentication is not
implemented: that platform retains plain-text confirmations and fails closed.

The same native socket performs `session.resume` and `approval.respond`.
The E2E connector bootstraps it before a conversation route exists, so the first
turn does not compete with ticket bootstrap while Hermes initializes the agent.
Periodic resumes repair reconnects, restarted runtimes and replay gaps. Resume
snapshots and `approval.request` events create connector-owned cards. Every
review and durable card identity contains the immutable tuple:

```
(instance, profile, session_id, execution_generation, native prompt_id)
```

The E2E `promptVersion` covers that tuple, route, owner, body and exact options.
Snapshot replay never reopens a settled card. No deadline is inferred from a
configured timeout or reset on attachment: stock relay-originated requests do
not expose an authoritative deadline. Native settlement/snapshot absence closes
the card. A changed runtime, canonical session or generation makes it outdated.

Native control currently supplies choice IDs without labels. The connector uses
stock's English labels when no label surface exists; when stock sends translated
labels on its relay projection, those bounded labels are retained verbatim by ID
within the same runtime/session/generation. Labels never select an approval
target or enlarge its native choice set. Conflicting label catalogs fail closed.
The app and protocol accept only unique known command choice IDs, require once
and deny, validate styles and bound each nonempty scalar label to 75 characters.
The existing slash-confirmation variant remains distinct and is never dispatched
through the native command approval bridge.

## Answers and settlement

The existing encrypted answer path checks the shown version, answer ID, route,
owner and prompt CAS in the same transaction as its receipt and native queue
entry. Native answers require this secure path; the plaintext development API
cannot approve commands. Stock relay approvals are never dispatchable, including
historical cards from previous connector versions. Clarify still uses its stock
relay response contract.

The witnessed action ledger fences dispatch before any native mutation. Dispatch
resumes the saved session on that socket and sends only `approval.respond` with
the saved generation and prompt ID, and the selected choice from that reviewed
request. Dispatch rejects known choices that were not offered, as well as unknown
choices. It never substitutes a new generation, matches command text, forwards a
relay `prompt_response`, falls
back to FIFO, or retries a decision whose reply was lost.

| Native outcome | Card outcome |
| --- | --- |
| `resolved` | `acknowledged`: decision applied; command execution is not proven; the exact confirmed choice survives an earlier settlement event |
| `already_resolved` | `response_window_closed`: winner and choice are unknown |
| `stale_generation` or replaced runtime | `outdated` |
| Disconnect, timeout, malformed/lost reply or uncertain dispatch | `outcome_unknown`; snapshot reconciliation closes it when absent |
| `approval.settled` or missing from a current resume snapshot | `response_window_closed`; no attribution to this phone |

A queued decision and its dispatch tombstone survive connector restarts. A
native queue entry is drained through the control bridge even while the relay
socket is disconnected. A
non-accepted ledger state cannot cause another native send. An old A card cannot
resolve B, even if command displays match or both requests share a generation.
Settlement publishes a durable encrypted edit with the original card version to
all enrolled phones. The short App v3 prompt ID is a display handle derived from
the tuple; collisions are checked against the full saved tuple and fail closed.

## Duplicate stock surface

Stock waits for its relay prompt call to return before registering the native
request. The connector acknowledges and durably holds that projection across a
bounded number of subsequent native snapshots. Native cards in that same
session/generation suppress the stock text only when their count covers every
stock confirmation in the turn; otherwise the existing text projection remains and
`hermes_approval_native_unavailable` plus a reason code is logged. Stock IDs are
never reviewed as executable approvals. This suppression is presentation only;
all decisions use the immutable native identity regardless of projection order.

Operational log codes cover enabled mode, mapping status, bridge attach/detach,
publication, dispatch/result, duplicate suppression and settlement. Error detail,
commands, descriptions, tickets and arbitrary paths never enter those logs.

Supported Hermes versions: the minimum remains v0.22.2. That release has no
native session-control API, so its real stock confirmations remain plain text,
with no connector approval card or forwarded answer; the unavailable event and
reason above identify this fallback. Premerge also pins v0.22.5
(`bf0203a794a07aac3ff764972ab9087baa4e4f4e`) for native approval coverage.
Nightly runs those cases against the newest stable release as well.
