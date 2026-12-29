# Stock Hermes native clarify (encrypted App v3 extension)

This optional extension leaves the frozen protocol schema/revision intact.
Stock Hermes >= v0.22.3 exposes the native session-control interface; availability
is discovered through the private control socket, runtime identity and successful
session resume, never inferred from a version string. v0.22.2/no interface keeps
stock relay clarify (`c0`…`c3` plus `other`) and its queue-admission result.

## Reviewed request

A native clarify snapshot adds optional boolean `multiSelect` to `PromptSnapshot`.
It is forbidden on approvals. Its presence identifies native clarify; its value
comes verbatim from `clarify.request.multi_select`. The native actual prompt ID,
question, choices and flag participate in the encrypted review. The immutable
answer target is `(instance, profile, session_id, execution_generation, prompt_id)`.
The short display handle is checked against the full tuple. No text/timing match
between stock relay IDs and native IDs selects a target.

Choices retain their stock order, `cN` display IDs, and bounded scalar labels;
`other` is the existing own-answer escape. Open-ended native questions may contain
only `other`. Unsupported displays retain the stock surface. Stored app options
retain `multiSelect` with `promptVersion` without a database schema change.

## Answer and reconciliation

The encrypted `answer_prompt` may additionally contain `answerText` (nonempty
scalar string, at most 16384 UTF-16 code units), only for native clarify `other`.
The original payload, including this text, participates in the witnessed action
ledger and durable encrypted queue. Ordinary relay actions do not acquire this
extension. Native option taps are mapped to the saved choice, never a later card.

Single-select uses stock's choice text with trailing `(Recommended)` removed, or
the trimmed own answer. Multi-select follows stock desktop `pending.tsx`:
JSON.stringify of an array containing the selected bare labels in tap order,
then the trimmed own answer as one additional item. A comma or numeric text in an
own answer remains literal. Even a single checked item is a JSON array.

Only `clarify.respond` on the saved tuple can answer a native card. The same
socket resumes the original session before dispatch; route, review, owner,
witness and immutable display checks match the native approval bridge. Native
text never becomes an ordinary chat message. Only stock relay Other uses that
stock ordinary-message follow-up, after queue admission; uncertain admission
never automatically replays or prefills it.

| Evidence | Card state / app result |
| --- | --- |
| Connector queue admission | `submitted`; native response not confirmed; stock relay response submitted |
| `resolved` | `acknowledged`; answer received |
| `already_resolved` | `response_window_closed`; request no longer available |
| `stale_generation`, changed runtime/session/generation | `outdated`; request no longer available |
| Lost/malformed reply, disconnect or timeout | `outcome_unknown`; response not confirmed; never resend |
| `clarify.settled` / absence from current snapshot | `response_window_closed`; no attribution to this phone |

A late exact `resolved` result can establish acknowledgement even when a settled
event arrived first. Snapshots never reopen a settled request. Replacement B
remains pending when an old A answer is rejected. Durable settlement edits keep
the original card version and are encrypted to all enrolled phones.

## Duplicate stock surface and diagnostics

The shared approval/clarify bridge ACKs stock before native registration and
holds projections for bounded subsequent snapshots. Separate kind-specific
receipts retain the approval bridge's reviewed cardinality accounting, including
prior cards, unknown turns, early fallbacks and settled coverage. Suppression
hides only a duplicate presentation after enough fresh cards cover the turn;
it never grants answer authority. Publication failure restores the affected
stock projection without reviving a settled confirmation.

Content-free `hermes_clarify_*` codes report enabled mode, attach, mapping,
publication, suppression, dispatch, settlement and unknown outcomes. App mode
and answer operation/settlement events retain reason codes; question, choice,
answer, ticket and credential contents never enter telemetry.

## Tap behaviour

`multiSelect: true` uses the existing checkbox rows, own-answer field and Send
selection. Every other clarify uses the approval card's shared one-tap option
actions, including its stacking/wrapping/spacing, followed by the existing own
answer field. A tapped choice retains a check while sending and after the result.
