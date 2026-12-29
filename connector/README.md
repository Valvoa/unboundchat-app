# Unbound Connector

Unbound Connector runs beside your own Hermes or OpenClaw server. Hermes dials
its local listener; the connector dials OpenClaw on loopback. The app reaches it
through an encrypted outbound connection.

## 0.3.1

- First reply after startup no longer waits 30 seconds.

## 0.3.0

- Add a device with a 16-symbol code.
- Automatic daily self-updates verify signed releases and wait for active pairing.
- Backup inspection preserves SQLite files without leaving WAL/SHM sidecars.

## Build and install

Requires Linux with systemd for `install`. macOS can use `serve` in a terminal.
Build from `connector/` with the already-installed Bun dependencies:

```sh
bash packaging/build.sh --target linux-x64
./packaging/dist/unbound-connector-linux-x64 version
./packaging/dist/unbound-connector-linux-x64 install --user --dry-run
```

The default build targets Linux x64/arm64 and, when supported by the installed
Bun types, macOS x64/arm64. Cross builds may need Bun's target runtime download.
Native builds use the installed runtime. Outputs and `SHA256SUMS` are in
`packaging/dist/`. The checksum manifest includes only the targets from that build. Native x64 builds inherit the installed Bun's
CPU requirements; cross-built x64 uses the baseline CPU target.

Install the signed Linux x64/arm64 release from the official site:

```sh
curl -fsSL https://unboundchat.net/connector/install.sh | sh -s -- --user
```

Requires curl, OpenSSL with Ed25519 `pkeyutl -rawin` support (use 3.x),
POSIX awk, and sha256sum or shasum.
The installer verifies the Ed25519 signature on the versioned manifest **before**
reading a checksum, checks its version, then checks the binary hash and size.
It refuses unsigned, wrong-key, wrong-version or changed files. See
[SIGNING.md](packaging/SIGNING.md) for release and key-rotation steps.
The release owner must stage, sign, upload and deploy before the URL is live.
The source is in this repository.

To preview without downloading, writing files or starting a service:

```sh
curl -fsSL https://unboundchat.net/connector/install.sh | sh -s -- --user --dry-run
```

`--version X.Y.Z` selects an exact release signed by the installer's pinned key.
An installed connector also needs `--allow-downgrade` to go back to an older one.
For a system service, run the reviewed script as root without `--user`. It
installs to `/usr/local/bin`. A user install uses `~/.local/bin` (add that to
PATH). The checked binary replaces the old one only after all checks pass.

`install` writes new files. Until an app is paired it leaves the service stopped
and disabled; with existing pairing it starts the service. See
[install](docs/install.md). It preserves existing config
and refuses to overwrite an existing unit. To change a unit, stop the service,
review and remove its old unit file, then run install again. User services need
an active systemd user session. To keep one running after logout, an admin can
run `loginctl enable-linger <user>`.

| Mode | Config | Data | Unit |
| --- | --- | --- | --- |
| User (default) | `~/.config/unbound-connector/config.json` | `~/.local/share/unbound-connector` | `~/.config/systemd/user/unbound-connector.service` |
| System (`--system`) | `/etc/unbound-connector/config.json` | `/var/lib/unbound-connector` | `/etc/systemd/system/unbound-connector.service` |

System installs create the `unbound-connector` account without a login shell.
The service gets a read-only filesystem and home, a private temp directory,
no privilege gain, and write access only to its data directory.

Default config:

```json
{
  "dataDir": "/home/YOUR_USER/.local/share/unbound-connector",
  "listen": { "host": "127.0.0.1", "port": 8787 },
  "logLevel": "info"
}
```

Use `--config /absolute/path/config.json` on each command to override the path.
For system commands after install, pass
`--config /etc/unbound-connector/config.json`. Use the dedicated account for
commands that access its data (for example,
`sudo -u unbound-connector unbound-connector pair --config /etc/unbound-connector/config.json`).
`--data-dir` and `--listen HOST:PORT` override config values; IPv6 uses
`--listen '[::1]:8787'`. An explicit missing config file is an error. With no
file and no override, defaults work for foreground use. The linked core accepts
loopback listeners only; `--allow-remote` does not open remote access.

## Add a Hermes profile

```sh
unbound-connector bindings add work
unbound-connector bindings list
```

Start `serve` in another terminal first. `add` shows a **one-time secret** enrollment command,
followed by `hermes -p work gateway restart`. Keep the command private. The CLI
never saves the token. The core stores its hash and a ten-minute deadline.
The printed command includes `GATEWAY_RELAY_IDP_TOKEN_URL` and clears IdP client
credentials for this one process. Keep the whole command: stock Hermes uses
this local endpoint instead of asking Nous Portal for a login.
When Hermes is on PATH, an interactive terminal offers to run both commands.
The default is no; redirected input never grants consent. Child output is hidden
to keep the token out of logs. If you lose a token, remove that binding and add it
again. Use `bindings remove <id>` to revoke a binding.
See [stock Hermes enrollment](docs/stock-hermes-loopback.md).

### Hermes chat titles (E2E connector mode)

After a finished Hermes reply, the connector checks Hermes' `state.db` at about
2, 10 and 40 seconds. It uses only Hermes' `llm` title. The quick `derived`
title is ignored. A title set in the app always wins, including a cleared title.
Once applied, the title is not applied again. The existing encrypted topology
hint tells the app to fetch the updated conversation list; protocol rev 2 stays
unchanged. Hosted legacy relay mode has no host DB access and is unchanged.

The default root is the connector process's `HERMES_HOME`, or `~/.hermes` when
unset (Hermes' platform default and `HERMES_DATA_DIR_SUFFIX` also apply). If
`HERMES_HOME` ends in `profiles/<name>`, its enclosing Hermes root is used.
The `default` binding reads `<root>/state.db`; named bindings read
`<root>/profiles/<name>/state.db`. The active CLI profile is not guessed.

If Hermes runs as another user, in a container, or with custom homes, set
absolute paths in the connector config. `home` is the root; `profileHomes`
overrides individual profiles with their exact home directories:

```json
{
  "dataDir": "/home/YOUR_USER/.local/share/unbound-connector",
  "listen": { "host": "127.0.0.1", "port": 8787 },
  "hermes": {
    "home": "/home/YOUR_USER/.hermes",
    "profileHomes": { "work": "/srv/hermes-work" }
  }
}
```

The service user needs read access to the selected DB and its WAL sidecars.
For containers, share the home directory read-only, including live `state.db-wal`
and `state.db-shm`, rather than mounting only `state.db`. The connector opens
SQLite with `mode=ro`, explicit read-only flags, and a 100 ms busy timeout. It
does not use `immutable`, which could hide live WAL updates. It never writes
Hermes data or changes its schema. Missing files, a mismatched schema, a busy DB,
or a title that is not ready are logged as skips. Logs use only `title_sync_*`
codes and counts, never title text or paths. A chain over 256 sessions is skipped
instead of risking an old title. A later reply can start a fresh bounded check.

## Add OpenClaw

```sh
unbound-connector bindings add --kind openclaw --url ws://127.0.0.1:18789
unbound-connector status
unbound-connector doctor
```

An optional profile name lets you add more than one Gateway. `serve` starts one
adapter per binding and picks up new or removed bindings while running. If
OpenClaw needs bootstrap auth, inject `UNBOUND_OPENCLAW_TOKEN` or
`UNBOUND_OPENCLAW_PASSWORD` into the service environment. Do not set both.
These process-wide inputs must suit every new Gateway in that service; use
separate data directories/services when Gateways need different bootstrap auth.
Saved device credentials stay separate per binding. If status says
`pairing_pending`, run `openclaw devices list`, then
`openclaw devices approve <requestId>` on the OpenClaw host. The connector never
approves itself. See [OpenClaw limits](docs/openclaw-mapping.md).

## Phone MCP tools

```sh
unbound-connector bindings mcp <id>
```

Run this after `serve` starts the binding's MCP endpoint. It prints a Hermes
`mcp_servers` snippet and writes private JSON/env files inside the data directory.
Merge the snippet into that Hermes profile's config and load the printed env
file through its secret source. The token itself is never printed.
Phone tools start disabled; only capabilities/status/cancel receipts are on.
`doctor` probes each live MCP endpoint. The default app transport has no phone
connection yet. See [phone tools](docs/phone-tools.md).

## Pair the app

```sh
unbound-connector pair
```

This prints a one-time pairing code. Enter it in the app, compare the
confirmation codes on both sides and confirm in both places. The command ends
with `Pairing finished.` The connector must be running (`serve` or its service).
To pair through a hosted mailbox, use the command that the app shows, with
`--pair CODE`. Private keys stay in the data directory, which only its owner can
read. Back it up privately.

## Check and run

```sh
unbound-connector serve                 # foreground; also accepts --serve
unbound-connector status
unbound-connector status --json
unbound-connector logs -n 100
unbound-connector doctor
unbound-connector update
unbound-connector help
```

`status` reads the live core's `ConnectorStatus` through a private Unix socket in
the data directory. It never starts another connector. A stopped service returns
exit 1, including for `--json`; its automatic-update result is still available
in the status output. Errors go to stderr.
Run commands as the service owner. `logs` reads the core's content-free
operational log. For startup faults, use
`journalctl --user -u unbound-connector -n 100` (omit `--user` for system mode).

`doctor` checks config, directory owner/mode, listeners, Hermes version, each
live binding, its MCP endpoint, disk space, and OS time sync. Linux listener checks include
non-loopback interfaces; other systems ask you to inspect them manually.
A disconnected binding or missing Hermes is a warning. A stopped service cannot
report connection states. No remote clock is queried; an unknown time-sync state
is a warning.

`install --user` and `install --system` enable `unbound-connector-update.timer`.
It runs the same signed updater daily (with up to five minutes of randomized
delay), and about 10–15 minutes after boot. The connector, rather than an app
button, owns updates. Use `install --no-auto-update` to persist an opt-out;
subsequent installs and manual updates respect it. An installed binary that
predates this option must be upgraded first: older parsers reject the new
config key, so the CLI preserves their config instead of breaking rollback. Setting `autoUpdate` to
`true` in config and running `update` enables it again.

**The first manual `unbound-connector update` run by this version installs the
timer**, including if the signed latest release is already installed. A shipped
older updater keeps executing the old code after replacing its binary; it cannot
install the new timer in that same invocation. Existing installations must invoke
the new updater after getting the new executable. Run system updates as root with
`--system --config /etc/unbound-connector/config.json`. Installations without a
release-key pin first need the trusted signed installer once. Cloud-init installs
also require the release pipeline to provision the same root-owned
`/usr/local/bin/unbound-connector.release-public.pem`; without that pin the
updater refuses with `update_release_pin_missing`. Never bootstrap a pin from
an unauthenticated key download.

Automatic updates use the existing release channel and pinned Ed25519 key,
never select an older version, and defer to the next timer run when live status
reports queued work, an active stream/run or pairing. Activity is checked again
after downloading, before replacing/restarting. Older daemons without activity
signals provide only their available queue/pairing state; the connector cannot
observe work an upstream agent has not reported. Health failure restores the
previous executable and checks its health. `status` shows the configured policy,
timer state and last result (including rollback); `status --json` includes
`autoUpdate`. Content-free update stage codes and durations are in the update
unit's journal. Config, data and pairing authority are retained.

Existing user installations enable the timer when the upgraded service starts.
The service asks its user systemd manager to install only the update units,
because the running service's home is read-only. Setup is idempotent, respects
persisted opt-out, and never restarts the connector. Failure or timeout is logged
without stopping the connector; a later start or update can retry setup.
Existing system installations enable the timer on the next root `update` or
`install`. Until then, `status` and `doctor` show the one-time update command.
New installer and one-click cloud-init installations include the timer from the
start. Both pin the same checked-in public Ed25519 release key.

| Exit | Meaning |
| --- | --- |
| 0 | Success, or doctor has warnings only |
| 1 | Operation failed or service is unavailable |
| 2 | Bad arguments or invalid config |
| 3 | Doctor found at least one failure |

## Docker

From the repository root:

```sh
docker build -f connector/packaging/Dockerfile -t unbound-connector .
docker compose -f connector/packaging/docker-compose.example.yml up -d
```

Replace the example Hermes image with your own build first. The image runs as
UID/GID `10001`, keeps data in `/data`, and checks health with `status --json`.
A bind mount must be owned by `10001:10001`, mode `0700`. The compose file gives
Hermes the connector's network namespace, so `127.0.0.1:8787` works for both.
No host port is published. Enroll with `docker compose ... exec hermes hermes ...`
using the one-time command printed by `docker compose ... exec connector
unbound-connector bindings add work --config /etc/unbound-connector/config.json`.

## Uninstall

```sh
systemctl --user disable --now unbound-connector-update.timer unbound-connector.service
rm ~/.config/systemd/user/unbound-connector-update.{timer,service}
rm ~/.config/systemd/user/unbound-connector.service
systemctl --user daemon-reload
rm ~/.local/bin/unbound-connector
```

For a system install, run as root, omit `--user`, and remove
`/etc/systemd/system/unbound-connector.service` and
`/usr/local/bin/unbound-connector`. Config and data stay on disk. After taking a
private backup, remove their directories yourself if desired. Removing data
revokes local keys and loses the delivery log. Remove the dedicated account only
after deciding what to keep.

## Security model

- The current core accepts loopback listeners only. `--allow-remote` is reserved by the CLI; it does not enable remote core access.
- The app and mailbox connection is outbound only. No inbound Internet port is needed.
- Keys stay on your server in an owned `0600` file inside a `0700` data directory.
- Messages between the app and the connector are end-to-end encrypted. The mailbox sees ciphertext and the metadata listed in the [threat model](../protocol/threat-model.md). The development option `--dev-plaintext` has no such protection.
- Logs contain operational codes/counts and connection state. No prompts, messages, files, private keys or tokens. Only `bindings add` intentionally prints its one-time enrollment token.

## Core API compatibility

The CLI links the real core from `src/core/index.ts`. `src/core/api.ts` now has
Hermes/OpenClaw binding kinds, an optional `createOpenClawBinding` method,
optional kind/OpenClaw-state/MCP-URL status fields, and optional
`NewBinding.hermesEnrollEnv`. The existing Hermes `createBinding` call and
enroll argument list still work; old CLI test adapters need no new methods.
AppPort title changes may now return a promise for OpenClaw's remote reply.
Chat events keep their existing app v3 shape. SQLite owns app paging and ACKs;
the OpenClaw journal keeps remote addresses and unknown-action claims.

### Experimental automatic device addition (r7)

`UNBOUND_TRUSTED_ADD_AUTO_ENABLED=true` enables r7 creation in hosted E2E mode.
It is **off by default**, including production builds and deployments. Tests
explicitly enable it through the runtime option or the same environment switch.
Keep it off until the hosted cross-stack r7 qualification has passed.

Advertisement also requires the complete r6 adapter, exact r7 relay/work
negotiation on the current socket, and authenticated r7 acceptance from every
current app, bound to its signing identity and the current signed list hash.
Older peers continue using the unchanged r6 safety-code comparison. A grouped
creation has independent r6/r7 siblings with one original lifetime of at most
120 seconds; the first authenticated reservation fences both siblings.

Turning the switch off stops new creation and advertisement. Saved selected
modes, cancellation, evidence, cleanup and pending device-added delivery remain
available. Device-added broadcasts wait for fresh acceptance from every current
app after each membership change; an older app defers the entire broadcast.
Names, codes, keys and packets are never included in diagnostics.

The creation and work handshakes are sequential and socket-scoped. When the
local switch is off and saved groups exist, the connector sends
`add_auto_recovery_subscribe`; either relay creation flag being off also selects
`add_auto_recovery_ready`. Both modes require `add_auto_work_ready` before RPCs.
Restricted sockets never gain creation permission without reconnecting. Recovery
atomically records a protected generation fence, preserves committed winners,
and terminalizes all unfinished groups (including selected r6 plans). Exact
pre-fence public snapshots, seals, terminal receipts and event delivery survive.
Missing or inconsistent generation journals fail closed with `unavailable`.

Before r7 hello, the reserved joiner obtains the complete fixed predecessor
chain through authenticated `chain_request`/`chain_result` Pair pages. The
connector verifies its local archive, preflights the existing Pair budget and
journals exact response seals and cursor before sending. No App/list admission
or device nonce is introduced by this transport. Grouped r6 uses the closed
`add_auto_legacy_recover` bridge in either readiness mode; initial plans require
creation readiness, both original human confirmations and the original live
checks. Recovery permits existing public read repairs only.

Both siblings share the 64-notice/1-MiB cache budget. Selecting r7 atomically
removes obsolete offered-progress notices for its fenced r6 sibling. Positive
authority rechecks every survivor's current identity/head acceptance inside the
accepting transaction; commit consumes the verified predecessor's acceptances.
