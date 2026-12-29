# Local phone MCP endpoint

`serve` starts one MCP server per binding, including OpenClaw bindings. It finds
new bindings and stops removed ones while running. Each server binds only
`127.0.0.1`, saves its port, and reuses that port on restart. A busy port fails
startup. A removed binding loses access at once.

## Give Hermes the config

After `serve` starts the binding:

```sh
unbound-connector bindings mcp <id>
```

This prints the `mcp_servers` snippet and writes two mode-0600 files inside the
connector data directory:

- `phone-mcp-<binding-hash>.json`: merge into that Hermes profile's config.
- `phone-mcp-<binding-hash>.env`: load through that profile's secret source.

The snippet refers to `${UNBOUND_PHONE_MCP_<hash>}`. The token itself is never
printed. Each binding has its own token, separate from enrollment credentials.
The command does not change Hermes files or restart Hermes.

`doctor` sends an authenticated MCP initialize request to each live endpoint.
It reports unreachable, rejected and timed-out probes. A timeout means its
reachability is unknown. Start `serve` before exporting config or running probes.

## Tools start off

Only `phone_capabilities`, `phone_request_status` and `phone_request_cancel`
start enabled. All tools that ask the phone to do work start disabled.
The exact catalog is `src/mcp/catalog.ts`: location, geofences, calendar,
contacts, notification listeners, camera/photos, files and desktop help.

An integration can enable a reviewed tool with
`PhoneStore.setEnabled(name, true)` or the running server's `setToolEnabled`.
There is no operator tool-grant UI yet. Enabling a tool here grants no phone
permission. The phone must still check scope, grants, approval, lock state,
foreground rules and biometrics where needed.

## What is wired

AppTransport can implement the optional `PhoneAppTransport` extension:
`attachPhone`, `publishPhone`, `detachPhone`, and private `readPhoneMedia`.
The default development app transport has no phone link and returns offline
receipts. This does not claim a working production phone connection.

The connector saves requests and results before publishing hints. Retried calls
with the same operation ID share one request. Status/cancel receipts survive
restart. Unknown effects are never automatically retried. The phone must also
journal the idempotency key before any OS write.

MCP waits at most 15 seconds. A timeout is an unknown effect; check request status
before asking again. A conversation ID must belong to this binding, but stock
Hermes supplies no trusted chat context. Requests remain `context_verified:false`.
The phone must ask for exact approval or use an approved profile-wide grant.

## Wire and privacy

The endpoint is `/mcp/phone`, using Streamable HTTP: JSON-RPC POSTs, JSON replies,
no listening SSE stream. HEAD supports Hermes preflight. Host, Origin and bearer
checks apply to every request. There is no public bind option or CORS.

Private resource links use `unbound-phone://` and are limited to saved successful
receipts. Reads check binding, tool enablement, expiry, byte limit and SHA-256.
No arbitrary URL or phone path is fetched. Requests are capped at 128 KiB;
phone answers at 64 KiB; media reads at 1 MiB. The phone ledger is bounded at
10,000 requests / 32 MiB per binding and refuses new work when full.

Logs hold fixed codes and counts only. Tokens, arguments, answers, content,
phone paths and URLs stay out of logs.
