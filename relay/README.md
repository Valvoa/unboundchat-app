# Hermes relay

Cloudflare Worker behind UnboundChat's Hermes gateway. Source in `src/`,
tests in `test/`.

Local checks (from `relay/`):

```bash
bun run typecheck                      # tsc for src, tests and operations tools
bun tool/run-tests.ts <test files>     # focused runs; no args runs both profiles
```

## Worker configs

| File | Worker | Purpose |
| --- | --- | --- |
| `wrangler.jsonc` | `unboundchat-hermes-relay` | default Worker; no routes, private media disabled, no bucket |
| `test/wrangler.test.jsonc` | - | bindings for the workerd test profile |

To host your own Worker, make a copy of the default config with a name of
its own, for example `wrangler.own.jsonc`. Set the Worker name, your route, your Supabase
address, your app package and, for private media, your own R2 bucket. Keep the
Durable Object bindings, migrations, compatibility settings and
`secrets.required` as they are.


## Kill switches

`GUEST_ADMISSION_MODE=off` disables account-free Guest boot admission: requests
return HTTP 403 with `guest_admission_disabled` before creating binding storage.
Account and service-grant boot admission remain available. Only the literal `on`
enables Guest admission; missing or invalid values fail closed, and invalid
values also log `guest_admission_mode_invalid`.

Relay operators set this Worker environment binding in the target Wrangler
config's `vars`, or
through an explicit environment binding override. The base and
unit-test configs use `on`; tests exercise the kill switch with an explicit
`off` override.

## Trusted automatic device add (r7)

`TRUSTED_ADD_AUTO_ENABLED` must equal the literal string `"true"` to offer r7
creation readiness/discovery or admit new groups, records and ticket fingerprints.
It defaults OFF and is explicitly `"false"` in every deployment config; the
workerd test config sets it to `"true"`. Keep deployments OFF until the hosted
cross-stack integration matrix qualifies the complete contract. Creating the
compatibility sibling also requires `TRUSTED_ADD_CODE_ENABLED === "true"`.

Saved signed evidence reads, exact admitted ticket retries/results, expiry and
cleanup retain their original deadlines when creation is disabled. Subscribe
returns the closed `add_auto_recovery_ready` when either creation flag is off;
`add_auto_recovery_subscribe` always selects that restricted mode. Both modes
require WorkSubscribe/WorkReady on the same admitted C socket before any RPC.
Recovery is sticky until reconnect. The durable binding control generation and
bounded origin propagation journal fence obsolete sockets and A publication;
unknown propagation fails creation closed and is reconciled before readiness.
Closing the controlling C socket revokes its creation lease. Grouped-r6 saved
work uses only the closed `add_auto_legacy_recover` bridge; initial status/plan
registration requires creation readiness and the original live checks. R6 keeps
both SAS comparisons. Both revisions share the original origin coordinator,
quotas, reserved capacity and group fences. Origin control journals count toward
the existing 8192 coordinator metadata ceiling and expire within 660000 ms
(unless an original route's grace ends later); no resource ceiling is raised.

Pre-hello chain traffic uses the unchanged Pair ciphertext lane and its existing
16-packet/1-MiB capacity. The relay authenticates selected B and saved predecessor
C and pins both recipient key IDs. Chain bodies, pagination and handshake reserve
planning are enforced by the endpoints; the relay never decrypts an operation.
`completed:false` keeps the selected Pair live until original expiry;
`completed:true` fences and erases its ciphertext queue. Ticket sockets retain
origin/IP reservations while closing, until the actual close callback.

## Deployment

Always name your own config. A bare `wrangler deploy` run from `relay/` picks up
`wrangler.jsonc` and would deploy the default Worker instead. `main` is resolved
relative to the config file, so the commands below work from the repo root.


Dry run first (bundles and validates bindings, changes nothing):

```bash
npx wrangler deploy --dry-run --config relay/wrangler.own.jsonc
```

Upload a version, then promote it:

```bash
npx wrangler versions upload --config relay/wrangler.own.jsonc
npx wrangler versions deploy <version-id>@100 --config relay/wrangler.own.jsonc
```

Rollback is the same promotion pointed at the previous version:

```bash
npx wrangler versions list  --config relay/wrangler.own.jsonc
npx wrangler versions deploy <previous-version-id>@100 --config relay/wrangler.own.jsonc
```

Secrets are never in the repo. `secrets.required` in the config is a checklist;
the values live in the operator's private secrets file and are pushed
individually:

```bash
npx wrangler secret put <NAME> --config relay/wrangler.own.jsonc
```

Check what the Worker already has with
`npx wrangler secret list --config relay/wrangler.own.jsonc`, and confirm
every name in `secrets.required` is present before promoting a version.

The base config sets no scheduled triggers (`triggers.crons`), and no config sets
the lifecycle rules of the R2 bucket. Check both in the dashboard before a
deploy that could drop them.

To delete relay data with an account, give your Supabase function `delete-user`
the settings `HERMES_TERMINAL_PURGE_ORIGIN`, `HERMES_INVENTORY_BASELINE_ID` and
`RELAY_DELETION_TOKEN` that match this Worker.







## Hosted ledger witness secret checklist

The witness route requires `LEDGER_WITNESS_SIGNING_KEY`, a PKCS#8
Ed25519 private key in PEM format, in addition to the config's required secrets.
The matching raw public keys are pinned per host in the connector and listed in
[`hosted_witness_v1`](../protocol/extensions/hosted_witness_v1.md). Provision the
matching secret and deploy the relay witness route **before** releasing a
connector that uses the default. Keep this private key off every connector.
Missing or invalid material returns `503 witness_unavailable` on the witness
route and logs `cloud.witness.failed`; other routes keep serving. Do not rotate
this key without coordinating independently trusted connector pins.

Witness state lives in the binding's existing Durable Object, apart from
ciphertext records. The head has no retention expiry and is deleted with the
binding. Admission uses at most 8192 nonce receipts (expiry through the signed
request's five-minute freshness window) and a 600-request/minute binding window;
edge pre-auth abuse limits still apply. No record bodies or keys enter logs.

## Ops: TLS passthrough fallback

`RELAY_FALLBACK_PROXY_IPS` is optional and empty by default. Set it to a
comma-separated list of the proxy's **public egress IPs as Cloudflare sees
`cf-connecting-ip`** (for example `203.0.113.10,2001:db8::10`). Matching is
exact, with surrounding spaces removed; CIDRs and forwarded headers are not
accepted. Include every egress address of the proxy.

Only `app_auth`, `gateway_auth`, and `enroll` pre-auth budgets are multiplied
by 100 for these IPs. The bucket names, windows, key rotation and deny behaviour
stay the same. Authenticated app read/write limits stay per account, and gateway
frame/media limits stay per gateway. Deletion, recovery and operator limits
are unchanged. This remains a finite shared proxy budget, not an exemption.

The app connects to `relay-fallback.unboundchat.net:17443` after transport
failure on the primary. The proxy must pass TLS through unchanged and admit only
SNI `hermes.unboundchat.net`; it must not add HTTP headers or decrypt traffic.
The app retains the primary URL, Host, SNI and certificate validation. The
fallback DNS record must be DNS-only and the proxy must reach Cloudflare using
a working address. Set this variable before enabling the proxy for users.

## Cloudflare configuration rules (required for each hostname)

Stock Hermes talks to the relay with Python's standard HTTP client
(`Python-urllib`). Cloudflare's Browser Integrity Check rejects that client
signature with **error 1010 / HTTP 403 before the Worker runs**, so the request
never appears in `wrangler tail` and `hermes gateway enroll` only reports
"Enrollment token invalid, expired, already used, or tenant mismatch (403)".
Private media transfers use the same client.

Each relay hostname therefore needs two rules in the zone's
`http_config_settings` phase (Rules → Configuration Rules), each with the single
setting **Browser Integrity Check: off** (`action: set_config`,
`action_parameters: {"bic": false}`), scoped to exactly these requests:

| Rule | Expression |
| --- | --- |
| enrollment | `(http.host eq "<relay host>" and http.request.uri.path eq "/relay/enroll" and http.request.method eq "POST")` |
| media transfer | `(http.host eq "<relay host>" and ((http.request.method eq "POST" and http.request.uri.path eq "/relay/media") or (http.request.method eq "GET" and starts_with(http.request.uri.path, "/relay/media/"))))` |

`<relay host>` is the host name of your Worker. The rules belong to the zone of
that name, and each relay host name needs its own pair.
The Worker still
authenticates every one of these requests itself; the rules only stop the edge
from refusing the client before the Worker can answer.

Check after any new hostname or zone change, from a machine that is not a
browser:

```bash
curl -s -o /dev/null -w "%{http_code}\n" -A "Python-urllib/3.11" -X POST \
  https://<relay host>/relay/enroll -H "authorization: Bearer x" \
  -H "content-type: application/json" -d "{}"
```

`400` means the Worker answered (rules in place). `403` with a body containing
`error code: 1010` means the rules are missing.
















## Stock gateway contract

Use the stock Hermes relay adapter. Owner messages use normal inbound frames;
the gateway operator chooses models and tools. App media is available to the
gateway only after message submission creates an inbound custody link. The ack
moves that link to retained stock custody. Bearer auth alone cannot read other
app uploads. Existing encrypted queue envelopes remain readable.

`bash test/run-stock-hermes.sh` keeps the pinned release by default.
`bash test/run-stock-hermes.sh --latest-release` checks the newest stable
upstream release in a separate cache; only the nightly gate runs that mode.
For offline verification, set `HERMES_STOCK_LOCAL_ONLY=1` and
`HERMES_STOCK_PYTHON` to an existing interpreter with the pinned dependencies.

Gateways that ever had the old UnboundChat patch applied must be reinstalled from stock Hermes.

## Guest daily ceiling alerts

The global ceiling remains **1000 new Guest allocations per UTC day**. Committed
80%, 95% and 100% markers schedule one email attempt each using
the global `AbuseGuard` object's `ctx.waitUntil`. Admission never waits for
email delivery. Retried permits and object eviction reuse the existing per-day
markers; UTC midnight re-arms the thresholds. Failed/unconfigured deliveries
are not retried, and a process loss between commit and dispatch can lose a notification.
The existing `cloud.guest_admission.alert` count log remains available for
operational monitoring. Paired agents are unaffected by the ceiling.

Deployment checklist:

- `send_email` binding **`OPS_ALERT_EMAIL`** is configured in the base
  and local test configs. It sends from `alerts@unboundchat.net`,
  named **UnboundChat alerts**, to the secret **`OPS_ALERT_TO`**. Verify that
  destination in Cloudflare Email Routing before testing. The recipient is
  deliberately absent from source/config. The zone already has Routing MX/SPF;
  no DNS change is required for this verified-destination path.
- Email delivery has a five-second deadline. Its body contains only level,
  count, ceiling, UTC date and operational impact; no user, device, network or
  setup identifiers enter the body.
- Secret **`OPS_ALERT_TO`** appears in `secrets.required` as the deployment
  checklist. Missing email destination/binding emits one unconfigured result
  per threshold, using the same daily markers.
- Results use fixed codes `ops_alert_email_sent|failed|unconfigured`, always
  with a fixed `errorType`. Addresses and provider messages are never logged.
  `TimeoutError` means delivery is unknown; no automatic retry is attempted.
- API evidence: this checkout has no `@cloudflare/workers-types` package. Its
  generated `worker-configuration.d.ts` declares `SendEmail.send` overloads for
  both `EmailMessage` and `EmailMessageBuilder`; the installed Miniflare
  `send_email.worker.js` implements both. The implementation uses the builder
  overload with named `from`, `to`, `subject`, `text`, and `html` (no MIME or
  dependency required). Upstream references for operator verification:
  [Workers API](https://developers.cloudflare.com/email-service/api/send-emails/workers-api/)
  and [send bindings](https://developers.cloudflare.com/email-service/configuration/send-bindings/).





### Verify email delivery

1. Provision `OPS_ALERT_TO` from the secret store
   with `wrangler secret put --config relay/wrangler.own.jsonc`. Check the
   destination's Email Routing verification. Deploy your
   Worker using the version upload/promote procedure above. Guest mode may
   remain `off` for this test.
2. The existing internal operator authentication uses `RELAY_DELETION_TOKEN`
   (constant-time comparison plus the existing mutation rate limit). It now
   admits **`ops_alert_test`** at `POST /internal/v1/operations`. Account bearer
   tokens cannot invoke it. No anonymous control is exposed. Inject the token
   into the following command from the secret store; never put its value in argv,
   source, shell history or a report. From `relay/`, with the token injected
   as the environment variable `RELAY_DELETION_TOKEN`, run:

   ```bash
   bun --eval '
   const response = await fetch("https://<relay host>/internal/v1/operations", {
     method: "POST", redirect: "error", signal: AbortSignal.timeout(10000),
     headers: { "content-type": "application/json", authorization: `Bearer ${process.env.RELAY_DELETION_TOKEN}` },
     body: JSON.stringify({ operation: "ops_alert_test" })
   });
   console.log(JSON.stringify({ status: response.status }));
   if (response.status !== 202) process.exitCode = 1;
   '
   ```

3. Expect HTTP **202** (queued, not proof of delivery). Confirm one email with
   **`[TEST]`** in its subject and both bodies. The test uses synthetic level 80,
   count 800, ceiling 1000, and today's UTC date. It explicitly says no quota
   was charged; it does not read or write the admission counter/markers.
4. Confirm `ops_alert_email_sent` in Worker logs with `errorType: "none"`.
   Timeout is an unknown delivery outcome. Check the email destination
   itself before declaring live verification complete. If a request times
   out, inspect delivery/logs before manually repeating the test.

### Enrollment code lifetime

Server-issued enrollment codes expire 15 minutes after issuance. The first
successful claim starts a 120-second recovery grace for the same assigned
gateway and identical credentials; expiry always wins. Afterwards the endpoint
returns HTTP 409 with `{"error":"enrollment_code_used"}`. Create a new code
and rerun enrollment to recover after that window. The connector's independent
localhost enrollment grant is unchanged.
