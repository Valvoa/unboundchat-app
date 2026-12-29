# Agent credentials v1

Version: `agent_credentials_v1`. Additive extension, 2026-10-24. Independent
protocol/security review is required before release. Frozen revision-2 files,
cryptography, recipient sets and ordinary app operations are unchanged.

## Authority and transport

Requests use `operation:agent_credentials_v1` inside the existing signed,
E2E-encrypted `app_v3` stream. The owner signs the membership list; the requesting
owner device signs its envelope with its enrolled device key. The connector
requires a current trusted **admin=true owner device**, its registered scope,
current epoch, exact binding and a Hermes binding. Non-admin family devices,
removed devices, wrong bindings and Simple/legacy relay-only modes fail closed.
A device signature alone cannot authorize a different profile. The binding's
configured stock Hermes profile selects the CLI/config target; a request
never supplies a path, executable, endpoint override, environment or CLI argument.

Replies use `agent_credentials_v1_result`, connector signatures, `scope:null`,
`preview:null` and silent notification class. Replies contain no keys, tokens,
account labels, email addresses or upstream errors. Frozen connector broadcasts
still reach every current trusted device. These devices are inside the trust
boundary and can see sign-in instructions; credentials themselves travel only
from requesting device to connector. As with `history_import_v1`, all current
trusted devices must advertise support in `protocol.accept` before any extension
reply. A valid direct request opts its sender in. A negotiation without the flag
clears support; removed peers do not count. Otherwise the ordinary error is
`credentials_peers_upgrade_required`. Downgrading cannot discard previously
accepted extension envelopes while retaining the same endpoint keys.

## Exact request bodies

UCJ-1 and the existing 16-byte lowercase-hex `request_id` apply. Every body has
exactly the fields below. Auth type spelling is `api_key` or `oauth` in results.

```ts
{command:"status",action_id?:hex16}
{command:"verify"}
{command:"providers"}
{command:"set_api_key",provider:string,key:string,makeDefault:boolean}
{command:"oauth_start",provider:string}
{command:"oauth_poll",session:hex16}
{command:"oauth_cancel",session:hex16}
{command:"remove",provider:string}
{command:"set_default",provider:string,model?:string}
```

Provider IDs match `[a-z][a-z0-9-]{0,63}` and must occur in the bound stock
registry (plus stock OpenRouter). API keys have 1–8192 UTF-16 units, no control
bytes, and no surrounding whitespace. Models have 1–200 units with the same
text restrictions. Remote model IDs reject `$` and `%...%` environment-reference
syntax (including `${...}`, `${env:...}`, `$VAR` and `$env:VAR`).
Provider IDs already exclude all of these forms. Keys are opaque, never
interpreted as CLI syntax. All results fit 49152 canonical UTF-8 bytes.

## Exact results

```ts
{command:"status",providers:ConfiguredProvider[],default_provider:string|null,default_model:string|null,credential_revision?:hex32,
 action?:{state:"not_found"|"unknown"|"done",result:MutationResult|null,code:string|null}}
{command:"verify",state:"verified"|"auth_failed"|"no_credit"|"model_unavailable"|"rate_limited"|"provider_outage"|"unknown",provider:string,model:string,credential_revision?:hex32}
{command:"providers",providers:Provider[]}
ConfiguredProvider = {provider:string,auth:"api_key"|"oauth"}
Provider = {provider:string,auth_types:("api_key"|"oauth")[],
            remote_oauth:boolean,oauth_unavailable_code:string|null}
{command:"set_api_key"|"remove"|"set_default",state:"ok"|"applied_restart_failed"}
{command:"oauth_start",session:hex16,verification_uri:string,user_code:string,expires_at:milliseconds}
{command:"oauth_poll"|"oauth_cancel",session:hex16,
 state:"pending"|"ok"|"failed"|"cancelled",code:string|null}
```

Lists have at most 128 distinct providers; auth types are distinct. Configured
status entries have exactly `provider` and `auth`. Read stored pool `auth_type`
(default `api_key`) and `source`, without loading/refreshing the pool. At pinned
`d923a5eb`, `agent/credential_pool.py:PooledCredential.from_dict/to_dict` stores
this metadata. `hermes_cli/auth_commands.py:_OAUTH_ADD_SPECS` records
OpenRouter browser login as `auth_type:api_key, source:manual:openrouter_pkce`;
report that source as `oauth`. Stock OAuth singletons (Nous, Codex, xAI,
MiniMax, Qwen) report `oauth`; unsuppressed API-key environment sources report
`api_key`. If both methods are saved for one provider, `oauth` wins. This reports
presence of a saved method, not the pool's effective credential selection.
No source tags, token fragments or account labels leave the helper. Status reads
only credential-presence metadata from Hermes' local auth store and defaults
from stock `read_raw_config_readonly()`, without environment expansion. It does
not test credentials, make model requests,
refresh tokens, expose environment variables or claim that a subscription is
valid. Default fields are null when absent or containing environment-reference
syntax;
a value containing `${` is never returned. Provider discovery comes from the
installed stock registry, not the app's provider catalog.

A verification URL is HTTPS, at most 2048 units, without userinfo; user codes are
1–128 units. These are private presentation data, never logs or browser launches
on the server. No callback listener or forwarded port is created. Expiry is a
safe Unix millisecond integer and at most ten minutes from session creation,
further bounded by the provider's device-code expiry. Poll returns pending, ok,
or failed(code). Cancel returns cancelled, ok if already committed, or failed
if already terminal. Only failed carries a non-null stable `credentials_*` code.
Session handles bind the requesting endpoint, binding and epoch. Other devices
cannot poll or cancel them. Revocation/epoch change fences token persistence.

## Stock v0.22.2 integration and capability limits

Source inspected: `d923a5eb487a17c0a68801bba9ef0f56c81040a8`,
`hermes_cli/auth.py`, `auth_commands.py`, `auth_device_flow.py`, `auth_codex.py`,
`auth_nous.py`, `auth_xai.py`, `auth_minimax.py`, `auth_qwen.py`, and
`agent/anthropic_credentials.py`. No Hermes fork, plugin or source edits.

Use stock Python APIs in a short-lived helper with the installed `hermes`
launcher's own venv interpreter and resolved `HERMES_HOME` (same profile path
rules as the existing connector). Fail closed if that interpreter cannot be
identified. Stock `auth_commands.py:_add_api_key_credential` does not validate
a key before saving it. Before calling it, reuse
`hermes_cli/web_routers/config_env.py:validate_provider_credential` and its
`_CREDENTIAL_PROBES` (OpenRouter, OpenAI, xAI, Gemini). Invoke the stock route
in-process with its private ephemeral session token; no dashboard server is
started and no authorization check is removed. The stock call has a ten-second
HTTP timeout; an outer 10.5-second deadline also bounds its whole wait.
Observe only the HTTP status, not the body/message: 401/403 maps to
`credentials_key_rejected`; 429 is accepted as stock specifies. Other negative
HTTP replies map to `credentials_validation_failed`, never key rejection.
An inconclusive/unreachable probe maps to `credentials_timed_out`; neither
case saves a key or restarts. Providers absent from stock's probe table keep
stock's unvalidated add behavior. Do not invent endpoints or inference calls.
The helper invokes stock `auth_add_command`; keys enter only through
stdin, never argv/environment. Python's umask is 0077 and stock auth persistence
owns locking, atomic writes and 0600 file modes. Stock stdout/stderr/logging is
suppressed; a separate bounded pipe emits only whitelisted machine objects.
Config/default/logout use stock `hermes --profile <bound> config set`,
`auth logout`. An omitted model uses stock `get_default_model_for_provider` (local catalog,
no network). If it has no default, fail `credentials_model_required` before
changing config. A different provider never inherits the previous model ID.

Terminal prose is unstable and ANSI-decorated. The helper captures structured
**device-code response objects** at the stock request helper boundary instead
of parsing CLI output. Stock OAuth polling/exchange/persistence stays intact.
A pipe handshake immediately before the first credential write rechecks owner,
epoch, expiry and cancellation. Nous bypasses the CLI's cross-profile shared
credential import prompt and starts a new device-code login. Codex uses the
stock device-code flow even when the server config selects a localhost browser
callback. No explicit shared-account import prompt or browser launch is used.

Working remote device flows: Nous, OpenAI Codex/ChatGPT, xAI/SuperGrok, MiniMax.
Upstream capability does not imply remote completion with this command set:

- Anthropic uses PKCE and asks the user to paste the returned authorization
  code. OpenRouter browser login uses localhost PKCE. Both report
  `credentials_return_code_required` and `remote_oauth:false`.
- Qwen imports an existing Qwen CLI token file; it has no stock device-code
  enrollment. Copilot is registered as API-key auth and has no OAuth add
  implementation. Both report `credentials_external_login_required`.

Their API-key paths remain available where stock supports them. The app exposes
these facts as typed data. It must not present an unavailable method as working.
A future return-code extension is required for remote Anthropic enrollment;
this extension does not invent a new provider OAuth implementation.

## Replay, crashes, limits and restart

The existing signed ordered stream rejects replay, gaps and changed envelopes.
Mutations additionally retain per-binding, per-endpoint request-ID receipts,
with a canonical request fingerprint and secret-free result. Exact retries
return that result; changed bodies fail `credentials_idempotency_conflict`.
A durable started receipt precedes the first external side effect. If execution
or restart was interrupted, replay returns `credentials_outcome_unknown` and
never repeats an auth/config operation. This includes the gap after writing
credentials but before recording completion. Read status to reconcile; do not
mint a new mutation ID merely because transport timed out. All mutating app-client
methods require a caller-owned request ID; create it once and keep it for retries.

Status/providers/poll are fresh reads, limited to 30 new commands per minute per
binding. At most five OAuth starts per hour and one live OAuth session per
binding; a live login blocks other credential mutations. Ten thousand immutable
mutation receipts is a hard cap, in addition to existing encrypted store quotas.
Budget windows persist, and clock rollback cannot refill them. Sessions are
volatile; after connector restart a pending session returns failed
`credentials_session_lost`. The pipe closes on parent exit, so uncommitted
credentials cannot be written; cancellations kill and join the child before
replying. Provider polling observes stock backoff. Session lifetime never
extends on retries; expiry kills the worker. A key-only write (`makeDefault:false`) saves without restarting; setup follows
it with `set_default` carrying the app-selected OpenRouter model, which restarts
once. Legacy `makeDefault:true`, removal and successful OAuth still restart. Before any such change (including OAuth
start), discover the supervised path using stock
`hermes_cli.gateway._installed_service_kind()` / `_installed_service_kind_for()`
at pinned `d923a5eb`. They detect this home's systemd unit or launchd plist
(and installed Windows task). Restart through stock `_service_call`, preserving
stock systemd user/system scope selection; never fall through from a broken
supervisor to a foreground gateway. Custom units (including one-click's
`unbound-hermes.service`) use stock
`gateway_supervised_restart.gateway_declares_external_supervisor()` and
`restart_externally_supervised_gateway()` as `_cmd_restart` does: SIGUSR1 drains
the old gateway and hands its exit back to systemd/launchd, which owns respawn.
This does not require systemctl restart permission for the unprivileged user.
The stock MainPID-verified refusal guard rejects other service-owned gateways
before any mutation, rather than attempting a manual restart.

Without a service, pinned `hermes_cli.gateway._cmd_restart` stops the old gateway
then calls `run_gateway` in its own process. Run `hermes --profile <bound> gateway
restart` in a detached worker with a new session/process group, closed inherited
pipes and no connector lifetime ownership. When the connector itself runs in a
Linux systemd service cgroup, a new session alone cannot escape
`KillMode=control-group`: the manual worker also enters a transient
`systemd-run --user --scope --collect` scope. Detect and check that path before
any credential change; if the user manager is unavailable, fail before writing
with `credentials_restart_scope_unavailable` rather than risk losing the
replacement when the connector unit stops. Restart path/scope changes after
admission are detected again and logged as `credentials_restart_path_changed`;
a saved change still returns `applied_restart_failed`. Exported logs record
the chosen supervisor and whether a separate scope was required.
The supervised dispatch also uses
this worker, so a long stock service drain can finish after the bounded caller
wait. The private 0600 `logs/unbound-credentials-restart.log` holds fewer than 256
bytes of fixed outcome codes/output-byte counts; upstream output is discarded,
never copied into exported logs. Each restart replaces that file.

After dispatch, wait at most 30 seconds for stock
`gateway.status.get_running_pid(cleanup_stale=False)` to report a new live PID
and `read_runtime_status()` to agree on that PID with `gateway_state:running`.
The old PID or `starting` state cannot prove readiness. Never kill the detached
worker or replacement on readiness timeout or connector exit. A late startup
can still finish. Only confirmed readiness produces ok. A saved key/default/
removal with a confirmed restart failure returns `state:applied_restart_failed`,
durably receipted like ok; exact retries perform no second write or restart.
Successful OAuth with a confirmed restart failure returns failed with typed code
`credentials_applied_restart_failed` on poll/cancel. The Dart client maps both
forms to `AgentCredentialsFailure.restartFailed` and logs them. A readiness
timeout remains `credentials_outcome_unknown`, with a started action receipt
and a distinct timed-out diagnostic; OAuth reports that code on poll/cancel.
Neither timeout nor an interrupted write claims rollback or a confirmed failure.
Partial writes never claim rollback, invalid credentials never claim verified model access.

## Secrets, logs and threat model

The app requires explicit consent before reading/reusing its secure OpenRouter
key or sending a new key. Before transmitting any key it must first complete a
secret-free `providers` request to that binding and verify API-key support. An
older trusted connector must not receive a key inside an unknown operation that
it could retain as an ordinary request body. It retains only the existing sealed protocol outbox,
never a second plaintext key cache. The connector retains the original E2E
ciphertext for ordered delivery, but **never persists the decrypted credential
request** in its inbox or receipts. It decrypts that original envelope just for
execution. Keys exist in process memory/private pipes until stock Hermes writes
its own credential store. Managed strings cannot promise physical zeroization;
process exit and dropping references bound their lifetime. Secret transport
ciphertext remains subject to existing envelope retention rules.

Operational logs contain fixed commands, states, safe error types/codes,
counts and elapsed times only. No key fragments, hashes of keys, credential
labels, URLs, verification codes, stdout/stderr, prompt text or token payloads
are logged. The relay sees routing, sizes, timing and ciphertext, never keys.

Stock Nous persistence also mirrors its profile credential into Hermes' root
`shared/nous_auth.json`; stock refresh/logout may update that shared cache too.
Other profiles under that same Hermes root may import it. Binding-scoped command
authority does not override this stock storage policy or create an OS credential
isolation boundary. Separate owners need separate OS users or Hermes roots,
not merely separate named profiles. The connector does not fork or silently
rewrite that stock policy. This is a material deployment constraint.

A malicious relay cannot forge owner device signatures, change scope or replay
a mutation. A compromised non-admin device cannot change model credentials.
A stolen admin device, compromised connector/Hermes process, malicious installed
Hermes or server root can steal credentials: E2E does not protect those endpoints.
The installed launcher is local trusted code; remote requests cannot choose it.
No URL fetched by the connector comes from an app request. OAuth provider URLs
are returned as data only; the phone should open only after a user action.
A copied OAuth user code may let another trusted device complete sign-in; all
trusted members already share the encrypted reply stream. Removal is local
Hermes logout, not proof of provider-side token revocation. Already admitted
credential writes cannot be undone by device removal or cancellation. A pending
or interrupted write is reconciled through status, never silently retried.

Shared vectors: `protocol/vectors/agent-credentials-v1.json`. Freeze coverage:
`protocol/reference/ts/freeze.test.ts` pins this spec and all protocol vectors;
`agent-credentials.test.ts` checks exact positive/negative request/result shapes;
connector and Dart tests consume these same vectors. Existing rev-2 pins stay
unchanged.


## Typed failure categories (pre-release round 2)

Ordinary encrypted `error` replies keep `{code,retry_after_ms}`. Codes are fixed
strings; upstream messages are never forwarded. OAuth poll/cancel carry the
same failure codes in their `code` field. The app exposes these enum values:

| Code or outcome | Dart `AgentCredentialsFailure` |
| --- | --- |
| `credentials_key_rejected` | `keyRejected` |
| `credentials_unreachable` (local only; never an agent verdict) | `unreachable` |
| `credentials_oauth_expired` | `oauthExpired` |
| `credentials_oauth_failed` | `oauthFailed` |
| `credentials_applied_restart_failed` or `state:applied_restart_failed` | `restartFailed` |
| `credentials_unsupported_provider` | `unsupportedProvider` |
| `credentials_unauthorized_device` | `unauthorizedDevice` |

No mailbox reply, a closed mailbox or a socket/HTTP connection error becomes
local `unreachable`. It logs `timedOut` and leaves a mutation's outcome unknown;
the caller keeps the same request ID. Remote probe timeouts retain `timedOut`.
Legacy `credentials_expired`, `credentials_provider_unsupported`, and
`credentials_forbidden` map to the corresponding new enum values. A generic
scope `forbidden` also maps to `unauthorizedDevice` for this client.

OAuth expiration uses the captured expiry, the ten-minute helper deadline or
stock `auth_error_copy.is_device_code_expired()` (including Nous
`SignInCopyError.oauth_error_code:expired_token`, `DeviceCodeExpired`, Codex/xAI
`device_code_timeout` and MiniMax `timeout`), never error prose. Inspect the
structured `__cause__` chain too: stock `auth_add_command` wraps `AuthError`
in `SystemExit` while keeping its cause. Other pre-commit OAuth errors map to
`credentials_oauth_failed`. A failure after persistence admission remains
`credentials_outcome_unknown`, since rollback is not proven. The stock codes
come from `hermes_cli/auth_constants.py:AuthError`, `auth_codex.py` device-code
polling, and provider device-flow modules at the pinned commit.
Confirmed key rejections are stored as secret-free terminal receipts; exact
retries return the same rejection without validating or saving again.


## Model verification and reconciliation — 2026-10-29

`verify` is an admin-only, receipted action using the configured provider/model
of the bound profile. A repeated action ID returns its original result without
another inference. A started receipt after interruption is UNKNOWN, never an
invitation to mint a new ID. `status` with `action_id` looks up only the requesting
device's receipt: missing = `not_found`, started = `unknown`, done = stored
result or stable code. Only `done` has a non-null result or code, exclusively.
Nested status/provider/poll results are forbidden. No request bodies are returned.
A read-only status call does not repeat configuration, restart or verification.

Stock v0.22.2 and v0.22.5 offer `hermes_cli.runtime_provider.resolve_runtime_provider`
and `hermes_cli.web_routers.config_env._probe_transport_route`. The connector uses
the exact configured route, refusing resolution to another provider. The stock
probe sends a single fixed synthetic request (one output token for chat/Anthropic,
16 for Responses). At the private transport boundary Responses persistence is
explicitly disabled with `store:false`. No agent, SessionDB, gateway user event,
CLI chat or transcript is created. Stock's probe only checks route availability;
the connector captures the response and additionally requires actual nonempty
model text before reporting `verified`. SDK retries and provider fallback chains
are never entered. A provider that refuses the bounded stock probe remains
unverified; the connector does not retry without the token cap.

HTTP 401/403 = `auth_failed`, 402 or insufficient credit = `no_credit`, 404 or
model not allowed = `model_unavailable`, 429 = `rate_limited`, 5xx or network
failure = `provider_outage`. Timeout, missing/malformed output and other errors
remain `unknown`. The HTTP request has a ten-second timeout, an aggregate
10.5-second coroutine deadline, and a 14-second helper process deadline. The
process is killed and joined on deadline. Only provider, model, the credential revision and the fixed
verdict leave the helper; no output, prompt, credential or provider error prose
is logged or stored in receipts. Secret-free status must not be interpreted as
proof of an inference or of a completed restart.

Current helpers attach an opaque 32-byte lowercase-hex `credential_revision`
to status and verification. It digests local credential identities and secret
sources, excluding pool cooldown/usage metadata; it is never logged. The app
qualifies a completed verification receipt against current provider, model and
credential revision. Missing revisions from older helpers are unqualified. A
mismatch starts a new explicit verification action, with its ID persisted before
admission; it never repeats credential saves or changes the current default.
Exact retries of either verification ID still replay their original receipts.

A 2xx response succeeds only when actual non-whitespace answer text occurs in
the chat-completions, Responses or Anthropic response shape. An `error:null`
field does not reject a successful answer. Non-2xx private errors contribute
only a fixed verdict. Saved negative or unknown verification results complete
setup with a warning; loss of the verification reply remains an uncertain
operation requiring reconciliation.

Connector API-key saves mark their stock pool row with
`unbound_connector_owned:true`. After stock's pre-save probe succeeds, correction
removes only marked rows of that provider before saving the replacement. It
preserves unmarked credentials even when their label is `unbound`: older
label-only saves cannot retrospectively prove row ownership. Stock files and
sources remain unmodified.
