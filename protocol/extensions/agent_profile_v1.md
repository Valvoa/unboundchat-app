# Agent profile v1

Version: `agent_profile_v1`. Proposal, 2026-10-25 (orchestrator contract for the
OpenClaw lanes). No frozen rev-2 document, cryptographic primitive, event shape,
QR shape or vector changes.

## Why

The phone must know which agent engine sits behind a binding (Hermes or
OpenClaw), its display name, and what it can do. Today the app assumes Hermes for
every binding: it shows Hermes labels, offers the Hermes model-key handoff,
history import, branch/rollback and slash commands. On an OpenClaw binding those
are wrong or fail. The engine identity must come from the connector over the
authenticated encrypted stream, never from a binding ID, URL or guess.

## Authenticated extension

Same rules as `history_import_v1`:
- Use the existing encrypted `app_v3` application stream, current device
  membership, ordered delivery, durable inbox and delivery acknowledgements.
- New apps advertise `agent_profile_v1` in the existing `protocol.accept` list.
  The connector persists support per endpoint. A protocol negotiation without the
  flag clears it. Removed devices do not count.
- Unsupported peers (old connectors) return `unsupported_operation`. The app then
  keeps today's behaviour: the binding is a Hermes agent with every Hermes
  capability. This is the only fallback.
- Only connector-signed replies are accepted.

## Request and reply

Request operation `agent_profile_v1`, `scope:null`, body EXACT:

```ts
{command:"get"}
```

Reply operation `agent_profile_v1_result`, `scope:null`, `preview:null`,
notify class `silent`, body EXACT:

```ts
{
  v: 1,
  engine: "hermes" | "openclaw",
  engineVersion: string | null,      // ≤ 40 chars, [0-9A-Za-z.+-]
  displayName: string | null,        // ≤ 80 chars, no control chars; the engine's own agent/profile label
  state: "ready" | "approval_required" | "unreachable",
  approval: { requestId: string } | null, // only with state "approval_required"; ≤ 128 chars, [0-9A-Za-z_-]
  capabilities: {
    modelAccess: boolean,      // the agent_credentials_v1 model-key / sign-in handoff
    historyImport: boolean,    // history_import_v1
    branch: boolean,           // Hermes branch control
    rollback: boolean,         // Hermes rollback control
    modelSwitch: boolean,      // in-chat model switch
    slashCommands: boolean,    // Hermes command autocomplete
    voiceTranscription: boolean
  },
  limits: { maxUploadBytes: integer | null } // null = the app's existing default
}
```

Unknown extra fields are a shape error (EXACT). Future fields need `v: 2`.

**Values per engine (initial):**

| Field | Hermes | OpenClaw |
|---|---|---|
| `modelAccess` | true when the stock credentials helper is available, else false | false |
| `historyImport` | true | false (OpenClaw's own history catch-up still runs; it is not the import screen) |
| `branch`, `rollback`, `slashCommands` | true | false |
| `modelSwitch` | true | false until the app's control is proven against the adapter |
| `voiceTranscription` | true | false until qualified |
| `maxUploadBytes` | null | `hello-ok.policy.attachments.maxBytes`, capped by the adapter limit |
| `state` | `ready` when Hermes is connected, else `unreachable` | `ready` when the Gateway is connected and paired; `approval_required` with the Gateway's `PAIRING_REQUIRED` `requestId`; otherwise `unreachable` |

## Unsolicited updates

When `state`, `approval`, `displayName` or a capability changes, the connector
sends one `agent_profile_v1_result` with `request_id: null` to the binding's
devices, under the same peer-support rule (every current trusted device declared
support; otherwise none is sent and the app asks again on its next session).
The app also sends `get` once after each successful session open.

## App behaviour

- Persist the last verified profile per binding in the protected gateway
  registry. It survives restart. A user rename stays a separate local override.
- The agent catalog, model picker, agent settings, chat header, composer,
  notifications and setup flows read the profile:
  - labels use `displayName`, falling back to the engine name ("Hermes",
    "OpenClaw");
  - every Hermes-only control is shown only when its capability is true;
  - `approval_required` shows the owner step with the exact command
    `openclaw devices approve <requestId>` (copy and placement need an approved
    design).
- No profile yet (fresh pairing, old connector): today's Hermes behaviour.

## Logging

Codes and counts only: `agent_profile.ok` with engine and state tokens,
`agent_profile.unsupported`, `agent_profile.invalid` with an error code. Never
log `displayName` or `requestId`.

## Tests required

- Shape: EXACT validation both ends; oversize and control characters refused.
- Fallback: `unsupported_operation` → Hermes defaults; no crash; one log line.
- Persistence: a verified profile survives an app restart; a rename survives a
  profile update.
- Gating: an OpenClaw profile hides model access, history import, branch,
  rollback, slash commands; a Hermes profile keeps them.
- Peer rule: no unsolicited update while an older trusted device lacks support.
