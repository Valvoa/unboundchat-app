# OpenClaw bindings

Start the connector on the OpenClaw host, then add a Gateway:

```sh
unbound-connector bindings add --kind openclaw --url ws://127.0.0.1:18789
unbound-connector status
unbound-connector doctor
```

Add a profile name at the end for a second Gateway. Local `ws://127.0.0.1`
and `ws://[::1]` addresses are accepted. Remote targets, URL credentials,
queries and fragments are refused by the core binding command.

`serve` starts one client and adapter per binding. It also picks up bindings
added or removed by another CLI process. Inject `UNBOUND_OPENCLAW_TOKEN` or
`UNBOUND_OPENCLAW_PASSWORD` into the service environment if bootstrap auth is
needed. Never set both. These bootstrap inputs are shared by new bindings in
that process; use separate connector services/data directories for Gateways
with different bootstrap credentials. Saved device tokens are per binding.

If status/doctor shows `pairing_pending`, run on the Gateway host:

```sh
openclaw devices list
openclaw devices approve <requestId>
```

The connector never approves itself. Other states are `connecting`, `connected`,
`disconnected` and `failed`. Protocol v4 and device signature payload v3 are
required; these are two separate version numbers.

## App mapping

| OpenClaw | App behavior |
| --- | --- |
| Gateway | One binding and private device identity |
| Session key + agent ID | Stable app conversation UUID; remote address stays private |
| First app send | Creates one session using the app conversation ID as the request key |
| Send / reply | Typed app action; original client message ID deduplicates retries |
| Chat delta / final | One assistant row per run; later snapshots edit it |
| Text over an app limit | The row keeps its last text that fits; the run still ends; recovery skips it and continues ([details](openclaw.md#messages-the-app-cannot-represent)) |
| Empty text | No row; the run still ends |
| App title | Changes after the Gateway replies |
| App Delete | Durable local hide; never deletes the remote transcript |
| Stop | Aborts the session and clears its queue |
| Exec approval | App approval prompt; only explicit supported choices are offered |
| User row over 4,096 characters | Skipped; nothing is shown in its place |
| Approval over 4,096 characters | Closed card: a note, the command's first 1,000 characters and the hidden count; never answerable on the phone |
| Approval request failed in OpenClaw | The card closes and keeps the text it was shown with (footer "Permission denied" when Deny was selected); one quiet row in the chat shows the Gateway's own words, with its gateway id ([details](openclaw.md#a-failed-approval-request)). A deliberate exception: other tool results stay off the phone |
| Timeout during action | Saved unknown claim; never blindly replayed |
| Cron result | Separate conversation when job/run/session evidence is available |
| App media upload | Core validates the device and upload intent; adapter checks bytes/hash |

SQLite is the app event owner. The core imports each adapter event by its
original event ID before publishing it, assigns the common app sequence,
and uses the existing device paging and ACK rules. Restart does not duplicate
imported events. The physical channel UUID is shared by the core and adapter.
First sends preserve the app's chosen conversation UUID. Device, generation,
capability and exact-address checks run before remote calls.

Private state lives under `openclaw/<binding-id>/` in the connector data directory:
`openclaw-identity.json`, `openclaw-credentials.json`, `openclaw-state.json`.
Files use 0600, directories 0700. The journal saves routes, remote action claims,
approvals and original events. A claim left pending after a crash becomes unknown.
It stops accepting data at 32 MiB rather than dropping retry evidence.
Revoking a binding stops its adapters and MCP endpoint; private journal files
remain in the data directory for operator-managed backup/removal.

## Limits of this proof

Tests use a loopback fake Gateway. A real OpenClaw install was not available.
Marked `UNVERIFIED` source comments cover session/history response shapes,
pending approval wrappers, unified approval events and optional cron fields.
Qualify them against one pinned v4 Gateway before release.

Non-text blocks stay private in raw state/history; they are not new native app
cards. Artifact downloads remain an adapter API for a private media owner;
automatic Gateway artifact-to-app import is not wired. No arbitrary download
URL is fetched. An advertised attachment-policy override fails closed until
its schema is qualified. Reconnect lists pending exec approvals; plugin/system
approval recovery still needs a pinned schema. There is no v3 fallback, phone
node, Talk, Canvas, ordinary `question.*` conversion, or production app pairing.

The original OpenClaw integration patch was a type-only handoff.
Its binding union is now applied and extended by the core integration.
