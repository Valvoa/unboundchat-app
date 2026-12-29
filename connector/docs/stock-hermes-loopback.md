# Stock Hermes enrollment without Portal

Keep the connector's `serve` running on the Hermes host. Then run:

```sh
unbound-connector bindings add work
```

Copy the **whole** command it prints. It includes:

- `GATEWAY_RELAY_IDP_TOKEN_URL`, pointing to the connector's local one-use route.
- Empty `GATEWAY_RELAY_IDP_CLIENT_ID` and `GATEWAY_RELAY_IDP_CLIENT_SECRET`, so
  old OAuth settings cannot change this command into a client-credentials POST.
- `hermes --profile work gateway enroll`, the connector URL, binding ID and token.

The next printed command restarts that Hermes profile. If Hermes is on PATH,
the CLI offers to run both commands. It runs them only after the operator says
yes. It passes the env to enrollment only and hides child output.

The command is private. It contains the enrollment token in its arguments and
local URL. Do not paste it into a ticket or log. Lost, spent, or expired token?
Remove the binding and add it again. The command lasts ten minutes from creation.
If the local identity was fetched but enrollment failed, check the Hermes profile
before replacing the binding. The identity route cannot be fetched twice.

## Local identity route

`GET /relay/idp/<binding-id>/<enrollment-token>` runs on the connector's loopback
listener. It refuses browser Origins and wrong Hosts. It checks the enrollment
hash, binding and deadline in one SQLite transaction. It returns one random
`access_token`, saves only its hash, and sends `Cache-Control: no-store`.

`POST /relay/enroll` requires the matching binding ID and enrollment token.
Once the identity route has been used, it also requires the issued bearer.
Successful enrollment consumes both grants. The direct stock `_post_enroll`
helper remains supported without identity acquisition if that route was never
used. No Portal token is trusted or needed by this local connector.

Stock Hermes already supports this flow: `hermes_cli/gateway_enroll.py` calls
`gateway.relay._resolve_relay_identity_token()` before enrollment. With a token
URL and no client credentials, that resolver does a GET and reads `access_token`.
Pinned gateway credentials then skip identity lookup at runtime. Hermes is
unmodified. Source under test: `91483c6294d6e4cfc28ea18bf97badff33eb82e0`.

## Local proof

From `connector/`, run the machine guard, then:

```sh
UNBOUND_E2E_HERMES_PYTHON=$HOME/hermes-venv/bin/python UNBOUND_E2E_HERMES_SRC=$HOME/src/hermes-agent bun test test/e2e --max-concurrency=2
```

The real `cmd_gateway_enroll()` path uses the connector's identity route.
A fresh Hermes home also proves the default Portal path refuses enrollment.
The direct-helper path remains covered. Both run real stock relay transports,
sessions, replies, media, prompts, Stop, ACKs and connector restart. The Python
socket audit blocks external traffic; private temp homes stay in `build/e2e/`.
No git process, install, model request or upstream edit is needed.

This proves local adapter behavior, not app pairing, mailbox encryption, phone
OS effects, inference cancellation, or a full Hermes gateway process.
