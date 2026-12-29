# Hosted ledger witness v1

This extension supplies the trusted off-connector recovery witness required by
revision 2 §10 without changing the connector's `HttpLedgerWitness` contract.
It is served by the binding's existing relay Durable Object. Only an `e2e_v1`
binding with a current owner-signed device list can use it.

## Route and authentication

`POST https://<relay-host>/e2e/v1/witness/<binding>`, canonical JSON, at most
16384 bytes. Query parameters grant no authority. The exact envelope is
`{body:request,signature:hex64}`. `request` is one of:

```text
{operation:"mirror",binding,record,previousHash:hex32,hash:hex32,
 endpoint:hex16,nonce:hex32,time:uint}
{operation:"latest",binding,endpoint:hex16,nonce:hex32,time:uint}
```

`record` has the exact shape from §10:

```text
{seq:positive,identity:{binding,root,namespace,id},fingerprint:hex32,
 state:"accepted"|"dispatching"|"acknowledged"|"outcome_unknown"}
```

`root` and `id` are nonempty strings, each at most 2048 canonical bytes.
`namespace` is `clientMessageId`, `clientActionId`, `answerId`, `mediaActionId`,
or `stockRequestId`. Every binding field must match the route and current list.
`endpoint` must equal the current list's connector ID. Verify Ed25519 using that
connector's `sign_key` over `D("ledger-witness-request") || C(request)`.
App devices and unrelated signers have no witness authority.

Accept `time` within ±300000 ms of relay time. Remember every authenticated
request nonce until `time + 300000 + 1`; duplicate envelopes are rejected,
including previously rejected conflicts. Retrying an operation requires a fresh
nonce/signature. Admission is bounded to 600 requests per binding per 60 seconds
and at most 8192 live nonce receipts, with edge abuse limits applied separately.
No authenticated app token, QR secret or content key is needed.

## Durable head and checkpoint

The initial head is `{through:0,hash:"00" repeated 32}`. A mirror advances only
when `record.seq === through+1`, `previousHash === head.hash`, and
`hash === hex(SHA256(unhex(previousHash) || C(record)))`. Validate all shapes,
connector authority and hashes before committing. An exact retry of the current
head (`record.seq === through && hash === head.hash`, with a valid chain hash)
is idempotent. Gaps, old records, forks and mismatched hashes yield
`witness_conflict` and never advance. Signing failure never advances the head.

Success (200, canonical JSON, at most 4096 bytes, `Cache-Control: no-store`):

```text
{body:{v:1,binding,ledgerThrough:uint,ledgerHash:hex32,list_hash:hex32,
       epoch:positive},signature:hex64}
```

The witness signs `D("ledger-checkpoint") || C(body)` with its Ed25519 key.
`ledgerThrough`/`ledgerHash` name the committed durable head; `latest` returns
that head without advancing it. `list_hash = hex(SHA256(C(currentSignedList)))`
hashes the **entire** signed list, including `signer` and owner `signature`;
`epoch` is its current epoch. Membership changes are fenced across signing and
commit. An exact retry returns the same checkpoint while the list is unchanged;
a later list epoch produces a checkpoint naming that current list.

Cross-implementation vector: `protocol/vectors/boot-pairing-v1.json`'s
`commit.list` hashes to
`4ea6bdb3949fe97b3dd69d35856d470c01c0da55ce9b04eca6fc4ef02ba41707`
using the protocol reference, relay and connector canonical encoders. Both
package suites pin this value.

The head does not expire with mailbox history. Binding deletion erases it along
with nonce receipts and admission state. Restoring only the connector cannot
rewind this head. Normal reconnection never clears the connector recovery fence.

## Errors and diagnostics

Errors are JSON `{error:code}`, with no request body or native exception text.
All requests log `cloud.witness.started` and `cloud.witness.ok`,
`cloud.witness.blocked`, or `cloud.witness.failed`, using codes and counts only.

| HTTP | Code | Meaning |
| --- | --- | --- |
| 400 | `invalid_shape`, `invalid_encoding`, `invalid_envelope` | Malformed metadata, encoding, or connector signature |
| 401 | `witness_stale` | Signed request outside freshness window |
| 403 | `forbidden` | Binding or connector identity mismatch |
| 405 | `method_not_allowed` | Requires POST |
| 409 | `witness_not_ready` | No current list, wrong binding mode, or deleted binding |
| 409 | `witness_replay` | Nonce already admitted |
| 409 | `witness_conflict` | Chain conflict; head unchanged |
| 409 | `stale_epoch` | Signed list changed while processing |
| 413 | `limit_exceeded` | Request too large |
| 429 | `witness_rate_limited` | Binding admission or nonce capacity exhausted |
| 503 | `witness_unavailable` | Missing/invalid signing material or internal storage/crypto failure |

Canonical decoding can also return `limit_exceeded` (400) for excessive nesting.
Relay operation-mode and edge abuse refusals retain their existing codes.

## Trust and deployment

The owner approved these raw Ed25519 public-key pins out of band:

| Host | Raw public key (hex32) |
| --- | --- |
| `hermes.unboundchat.net` | `fda3aaec56db86b4fceb488f60485f939366aab607bd4389d9cdde27f7552433` |
| `hermes-android-staging.unboundchat.net` | `0d2c446adec8000a9842e03cabfb5757685fb37a1ca2ee7c90e9656f2372fdf4` |

Absent an explicit `e2e.witness` override, hosted connectors on precisely these
HTTPS/WSS origins use this route and pin. Unknown hosts and nondefault ports
receive no automatic trust; embedded mode is unchanged. Diagnostics expose only
selection and URL host, never key material. Pins must never be learned from the
connector or an unauthenticated relay response.

The relay's `LEDGER_WITNESS_SIGNING_KEY` secret is the matching PKCS#8 Ed25519
PEM. Provision it and deploy the relay before any connector release using these
defaults. The signing key never lives on the connector. Missing or invalid
configuration affects only witness requests, which fail closed with 503.

The witness sees binding and endpoint IDs, action identities, states,
fingerprints, sequence numbers, ledger hashes, and device-list metadata. It sees
no message text, prompt answer, file bytes, media key or other action content.
Only the head and bounded admission metadata are retained; record bodies are
never logged or persisted by the witness. Do not put content into identity IDs.

This is a trusted recovery service: its operator can deny service, and a
compromised witness/signing key can attest to a false head. It cannot decrypt
content, impersonate an endpoint, authorize membership, execute an action, or
prove the truth of records submitted by an already compromised connector. The
relay and witness share an operator and Durable Object failure domain; rollback
of all endpoints and witness state still needs an independently surviving pin
or owner receipt to detect, as §10 states. Keep independent recovery evidence.
