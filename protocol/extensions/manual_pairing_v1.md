# Manual delivery of boot_pairing_v1

Additive extension to `boot_pairing_v1.md` and its required admission supplement.
Frozen revision 2, existing cloud setups, transcripts and vectors are unchanged.

## Authority and admission

Manual setup uses the existing signed Setup with `provider=manual`, a random
operation ID and binding `gw-byoc-<operation_id>`. This namespace is retained to
share the existing allocation ledger; it does not assert a cloud provider.
The phone obtains the account-authenticated grant and candidate token, reserves
the route, and signs the existing server challenge with
`server_id=manual-<operation_id>`. This string is a transcript discriminator,
not a claim about the server. No provider token, server ID, invoice, cloud
operation or VM attestation is required. The existing eight-allocation account
limit, permanent consumed debt, candidate token, eight candidates, 64 rejections,
request admission, byte limits, cancellation and ten-minute expiry all apply.

## Clipboard code

`ubp1.<payload>.<checksum>` uses unpadded canonical base64url payload and eight
lowercase hex checksum digits. Payload, in order:

- one unsigned byte: ASCII relay-origin length N (1–255);
- N ASCII bytes: canonical HTTPS origin (no trailing slash, credentials, path,
  query or fragment; default port omitted);
- eight bytes: unsigned big-endian expiry in Unix milliseconds (safe integer);
- 16 bytes: operation ID;
- 32 bytes: SHA-256 of canonical signed Setup;
- 32 bytes: boot secret;
- 32 bytes: candidate upload token.

Checksum is the first four bytes of SHA-256 of
`D(manual-code-v1) || payload`, hex encoded. It detects paste errors, and provides
no authentication against an attacker who has the code. Maximum text length is
516 ASCII characters; the representative vector is below 260. Strict decoders
reject padding, alternate encodings, trailing bytes and noncanonical origins.
Local encoders require `now < expires <= now + 600000`. Receiving decoders
allow the shared pairing future-issue tolerance at this upper bound:
`now < expires <= now + 600000 + 60000`. Since the code has no `issued` field,
its earliest possible issue time is `expires - 600000`; a greater future delta
fails as `clock_skew` with that numeric `clockSkewMs`. This is not a lifetime
extension: the signed Setup independently enforces `expires-issued <= 600000`,
`expires > issued`, `issued - now <= 60000`, and `now < expires`. Expiry itself
never gets grace. No encoding or signature bytes change.

Test vectors: `protocol/vectors/manual-pairing-v1.json`; TypeScript reference:
`protocol/reference/ts/manual-pairing.ts`. Vector secrets are synthetic.

## Installer and existing installations

The phone renders exactly:

```
curl -fsSL https://unboundchat.net/connector/install.sh | sh -s -- --user --pair '<pairing-code>'
```

The installer reads `--pair` without echoing it or recording shell history.
It disables shell tracing before reading arguments, verifies the release using
its existing signature and checksum checks, then passes the capability to the
verified binary. The equivalent existing-install command is
`unbound-connector pair --code '<pairing-code>'`.

The binary uses a temporary connector identity to fetch the public signed Setup
through existing `challenge`, without sending either secret or candidate token.
It follows no redirects, bounds the request and response, verifies the setup hash,
signature, origin, expiry, operation, namespace and manual delivery mode, then
writes the same mode-0600 BootInput as cloud-init. It writes hosted configuration
and a service startup flag pointing at that input. It never puts capabilities
in service arguments, config, unit files or logs. Startup imports protected state
and deletes the input, including invalid and terminal paths. Protected secret
state follows the original atomic consumption and expiry rules. Existing admitted
bindings are refused rather than replaced by another code. Exact commit receipt
recovery remains available; it never repeats enrollment.

The installer creates no history file. The user's own interactive shell may
retain the pasted command, and process arguments may be observable locally.
This is acceptable under the same trusted-owner delivery model as cloud-init:
the capability is single use and expires within ten minutes including installation.
Never put a still-live command in support exports, telemetry or diagnostics.

## Threat model

No SAS comparison is needed: the owner intentionally carries a fresh random
secret through their own clipboard and terminal, just as the authenticated
provider carries it through cloud-init. The phone still verifies both endpoint
signatures, both domain-separated proofs, the exact transcript, and owner-signed
genesis, and durably pins the verified result before exposing the paired agent.

A thief reading the clipboard, live shell history, terminal or process arguments
within the window can race the intended server; the first phone-selected valid
claimant can win. Pasting on the wrong server authorizes that server. Neither
setup signatures nor the checksum attest physical host identity. The owner must
cancel and start a fresh operation if delivery is uncertain or incorrect.
Cancellation retires the route and rejects late results; retry never extends the
old expiry or reuses a consumed secret. Replays after consumption cannot enroll
another connector. A substituted origin cannot supply the pinned setup hash with
a different signed URL; DNS/TLS trust and the trusted app remain assumptions.
The relay sees only public setup and sealed packets, never secret proofs or keys.
