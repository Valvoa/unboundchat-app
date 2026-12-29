# Mailbox qualification fixture

Run from `relay/`, like any relay file:

```bash
bun run test -- test/e2e-mailbox-hardening.test.ts
```

`tool/run-tests.ts` starts the SQLite fixture for any run that includes this
file (and for a full run), waits for its `READY` line, stops it afterwards, and
fails the run if the fixture's output contains a privacy canary. A start that
never becomes ready fails as `mailbox_sqlite_fixture_unknown`, never a retry.
The quality gate needs nothing extra: it already calls `bun run test -- <file>`.
A bare `vitest run` does not start the fixture, so its SQLite cases fail with
`mailbox_sqlite_fixture_endpoint_missing`.

`sqlite.mjs` imports the production `LocalMailbox` and `startLocalMailbox` from
`connector/`, without modifying them. Workerd cannot load `bun:sqlite`, so this
small sidecar bridges **raw frames over real loopback TLS/WSS**, signed HTTPS
blob requests, and read-only database inspection. It does not copy mailbox rules.
Erase and reservation operations have no self-host wire reply; a subsequent
`lists` response on the same socket fences completion. That fence is not a
storage, endpoint-delivery, or action-result receipt.

All listeners bind `127.0.0.1` on OS-assigned ports (`port: 0`). The sidecar reports
its actual control endpoint in its complete `READY` line. The runner passes it
only to that run's child environment as `UNBOUND_MAILBOX_SQLITE_ENDPOINT`, and
Vitest provides it to the Worker test via `mailboxSqliteEndpoint`. Neither the
caller environment nor the global environment is mutated, and there is no
fixed-port fallback. Only this run's temporary
certificate is trusted. SQLite files, temporary TLS files, logs and caches live
inside this fixture directory. The test runner owns the sidecar PID; the sidecar removes its state on exit. No real auth, push, model or analytics endpoints are called.

Normal case teardown closes peers and retires each world until process exit.
Bun 1.3.14 can leave `server.stop(true)` pending after a server-initiated error
close. The sidecar therefore closes native listeners at process teardown. The
restart test still explicitly stops the clean server, closes the database,
reopens the same file, and starts a fresh server. The cloud restart uses
`evictDurableObject`, preserving the hibernated sockets and durable SQL state.

Quota tests set the self-host's public quota option and seed cloud usage counters
near their real limits. This avoids writing hundreds of MiB to the shared host.
Both tests still inspect the actual accepted rows/reservations and fetch the
accepted bytes. The clock test checks one millisecond before and at the saved
receipt's expiry, rather than estimating the time of acceptance.

The privacy test puts the cross-stack message/title/file markers through a real
endpoint-side AES-GCM cipher before publishing. It checks stored rows, raw local
SQLite bytes, captured console calls, queued wake allowlists, and actual FCM/APNs
request bodies using local fetch stubs. It does not claim full endpoint-protocol
or native-device qualification; the existing cross-stack runner owns that.
The protocol's wake fields are `v`, `binding`, `device`, `epoch`, `cursor`, with
notification class supplied separately to the sender. Self-host has no push
provider. The test pins those existing allowlists rather than adding a new field.

Stable cases, each run on both backends:

- `M02_MB_ACCEPT`
- `M02_MB_CONFLICT_CODE`
- `M02_MB_ERASE_RETRY`
- `M04_MB_REDELIVERY`
- `M08_MB_PRIVACY`
- `M10_MB_CURSOR`
- `M10_MB_FUTURE_ACK`
- `M11_MB_REVOKE`
- `M13_MB_QUOTA_RACE`
- `M13_MB_BLOB_QUOTA_RACE`
- `M13_MB_GARBLED`
- `M13_MB_DEPTH`
- `M13_MB_OVERSIZE`
- `F_MB_RETENTION`
- `F_MB_RESTART`
