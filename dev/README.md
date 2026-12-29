# Local Hermes + connector + embedded mailbox

This is a Linux development stack for running everything yourself. Two containers
run stock Hermes and this checkout's connector; the connector's `--serve` embeds
the SQLite ciphertext mailbox. No hosted relay or account is needed for console
pairing. Secure message sends additionally require an independent ledger witness
(see below); the default stack proves pairing, not a complete chat deployment.

## Prerequisites and start

- Linux Docker Engine with Compose v2 and host networking. Docker Desktop and
  remote phones over LAN are not supported by this loopback recipe.
- An OpenRouter API key and a model your account can use.
- Flutter and this repository's normal app build prerequisites for a debug app.
- Ports **8787** (Hermes adapter) and **8788** (TLS mailbox) free on the host.
- Internet access for the initial image build (base images, Debian packages,
  pip and official Hermes source), and for subsequent model/tool calls. This
  recipe is not an offline image distribution.

From the repository root:

```sh
cd dev
cp .env.example .env
chmod 600 .env
# Edit .env locally: set OPENROUTER_API_KEY and, optionally, DEV_HERMES_MODEL.
docker compose up --build
```

Later starts need only `docker compose up`. The Hermes entrypoint automatically
creates the `default` binding and runs stock `hermes --profile default gateway
enroll` with the connector's one-use local IdP environment. It captures secret
CLI output privately, then runs `hermes gateway run` in the foreground. It never
runs a systemd installer or restarts a host Hermes service. Both processes run
as UID/GID 10001. Model selection is written on the first start; changing it
later requires editing Hermes' persisted config or resetting the stack.

Hermes is pinned to **v0.22.2**, upstream revision
`91483c6294d6e4cfc28ea18bf97badff33eb82e0`, installed with pip directly from
the official NousResearch archive. No fork, plugin or source patch is used.
Python is pinned to `3.11.14-slim-bookworm` and Bun to `1.3.14`; pip's transitive
dependencies and base-image digests are not locked, so this is not a reproducible
release image. The Dockerfile-specific ignore file excludes local env files,
keys and unrelated repository assets from the build context.

The containers share the connector network namespace, which uses Linux host
networking. This preserves `127.0.0.1` for the stock Hermes contract and for the
mailbox origin authenticated by the app. Nothing binds a LAN interface. The
connector, agent and their shared volumes belong to the same trust boundary.

In a second terminal, from `dev/`:

```sh
docker compose ps
docker compose exec connector unbound-connector status --json --config /etc/unbound/config.json
```

Connector health means its live control service answered after mailbox startup.
Hermes health additionally requires the enrolled binding's Hermes WebSocket to
be connected. Neither healthcheck proves inference or witness availability.

## Trust local TLS, then pair the app

On its first start the connector generates a private key and a 30-day,
self-signed development certificate for IP **127.0.0.1** in its protected data
volume. Export only the public certificate and install it in the debug machine's
trusted certificate store. For Debian/Ubuntu Linux, for example:

```sh
mkdir -p local
docker compose cp connector:/data/tls/mailbox.crt local/unbound-dev.crt
sudo install -m 0644 local/unbound-dev.crt /usr/local/share/ca-certificates/unbound-dev.crt
sudo update-ca-certificates
```

Restart the debug app after trust-store changes. Do not disable TLS verification.
The TLS private key stays in the volume; no certificate or secret ships in source.

**If UnboundChat is already installed on this computer, build and start the app
as another user of the system.** This build opens the same chats and the same
keys as the installed app, and can change them.

From the repository root, use the existing complete JSON build-profile mechanism:

```sh
flutter pub get
flutter run --debug --no-pub -d linux --dart-define-from-file=config/example.json
```

`config/example.json` is the unconfigured profile: cloud services are off. The
embedded mailbox URL comes from the pairing payload, **not** from
`UNBOUND_HERMES_RELAY_URL`. Keep that profile field empty. It identifies the
*hosted* AuthProvider; setting it to the embedded mailbox would select hosted
query routing instead of the required `Unbound-Route` adapter. The profile parser
also rejects partial overrides and a local URL in an `unconfigured` profile.
Relevant source: `lib/core/config/backend_build_profile.dart` and
`lib/features/e2e/data/e2e_pairing_provider.dart`.

From `dev/`, start an interactive console pairing:

```sh
docker compose exec connector unbound-connector pair --config /etc/unbound/config.json
```

1. Keep that terminal open. It prints a one-use JSON QR payload with
   `wss://127.0.0.1:8788/e2e/v1`, valid for at most ten minutes.
2. In the app choose the existing **Pair agent** entry (onboarding's agent path,
   or Settings → Agents). Open the existing paste-pairing-code option and paste
   the **whole JSON line**, without shell prompts or quotes. The generated
   install command/short hosted code is a different flow; do not use it here.
3. Compare all SAS groups and the fingerprint shown in the app and terminal.
   Confirm in both places. Wait for `Pairing finished.` and the app's success.

The stock CLI currently prints QR **text**, not a terminal QR image: `renderQr`
is an uninjected hook. The routed app page also has no camera adapter wired.
Paste is the supported existing path for this recipe; do not use an online QR
generator, since the payload contains a one-time secret. A new phone must use
the trusted-device addition flow after the first owner exists.

For an Android debug device, `adb reverse tcp:8788 tcp:8788` can preserve the
same loopback origin, but the app's Dart TLS client must also trust the local CA.
Installing a user CA alone may not be sufficient. Android/emulator certificate
provisioning and pairing have not been verified; the baseline is desktop Linux.
Do not rewrite the QR host: mailbox authentication pins its exact origin.

## Persistence, diagnostics and reset

Named volumes retain the connector DB, `mailbox.sqlite`, wrapping/identity keys,
generated TLS material, Hermes config/credentials/history and agent workspace.
`docker compose down` keeps them; use `up` again to resume. The agent can run
tools inside its container and workspace; no host checkout is mounted.

```sh
docker compose logs connector
docker compose exec connector unbound-connector logs --config /etc/unbound/config.json
docker compose exec connector unbound-connector doctor --config /etc/unbound/config.json
```

Bootstrap emits codes only; captured enrollment output and model keys are never
printed. Stock Hermes owns its own logs and can contain conversation/tool
content. Treat those as private runtime data, not telemetry to upload.

Enrollment errors retain `/data/dev-enrollment.pending`. A timeout means the
result is unknown; startup will not retry a consumed grant. Inspect the persisted
Hermes credentials and connector binding before recovering. For disposable dev
state, a complete reset is:

```sh
docker compose down --volumes
docker compose up --build
```

This destroys **all three stack volumes**, including history and pairing keys.
Remove the old agent from the app, export/trust the new certificate, and pair
again. The host `.env` remains. After finishing, remove the development CA from
the host trust store (Debian/Ubuntu: remove the installed `unbound-dev.crt` and
run `sudo update-ca-certificates`). Expired TLS certificates also require renewal
and trust-store replacement; the entrypoint never silently rotates existing keys.

## Limits and remaining integration work

- **No witness by default.** Embedded E2E deliberately permits pairing/history
  without a witness, but secure actions fail closed with `witness_required`.
  Supply a separately trusted service and its public key as `e2e.witness` in
  `dev/connector-config.json`, then rebuild/recreate the connector. See
  [`connector/docs/e2e.md`](../connector/docs/e2e.md) for the exact contract.
  Do not put a fake witness or its signing key in this container: that would
  defeat rollback protection. A turnkey independent self-host witness remains
  outside this two-container recipe.
- **Loopback only.** The connector currently has no embedded mailbox bind/public
  URL setting; both its QR URL and authentication origin are loopback. Supporting
  LAN phones needs a reviewed deployment adapter and TLS/origin configuration,
  not just Docker `ports` or `--allow-remote`.
- **Code pairing today.** Actual QR rendering/scanning is still unwired, as
  described above. No UI or protocol design is changed by this stack.
- **Stock v0.22.2 limits.** Native approval controls need newer stock versions;
  unsupported controls fail closed. Model access, tool dependencies and OS
  background push are separate from a healthy transport; no push gateway is run.
- **Not tested with Docker yet.** Source, YAML, shell syntax, bootstrap tests and connector checks
  can be verified offline; image construction, a full gateway process, trusted
  desktop/phone TLS and interactive app pairing still need a Docker host.

Local checks, using already installed dependencies:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s dev -p 'test_*.py'
sh -n dev/connector-entrypoint.sh
cd connector
bun run typecheck
bun test --concurrency=2 test/cli/runtime.test.ts test/cli/commands.test.ts
```
