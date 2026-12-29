# Relay wire and SQLite goldens

Regenerate **only for an intended protocol or schema change**, with the JSON diff
reviewed as that change. A pure code move must pass the existing files; never
regenerate to make a refactor green. All credentials in this flow are synthetic.

From `relay/`, explicitly regenerate both files with the installed Vitest binary:

```sh
node node_modules/vitest/vitest.mjs run test/golden-wire-transcript.test.ts test/golden-schema.test.ts --update
```

Ordinary verification (also included by `bun run test`):

```sh
bun run test test/golden-wire-transcript.test.ts test/golden-schema.test.ts
```

Both tests import their committed JSON so a missing file fails collection instead
of being silently created by Vitest's new-snapshot behavior. `--update` is the
only regeneration switch. Review both JSON diffs and run ordinary verification
five times after an intentional update.

## Wire normalization

The transcript records HTTP requests/responses and every WebSocket application
frame on the app and Hermes connections, including unsolicited frames and server
closes, in observed arrival/send order. It preserves JSON member order, frame
order, array order, frame types, field names, status/error codes and close reasons.
HTTP authorization headers are omitted: the helpers generate synthetic credentials
and verify the real authenticated upgrade. It records application bodies and the
media content type/disposition, not HTTP transport headers or WebSocket framing
bits. Qualification uses the existing synthetic inventory RPC helper.

Only the following varying values are substituted:

- The random fixture account UUID, if present in a reference.
- String values of `enrollmentToken`, `gatewayId` (except the fixed request hint),
  `secret`, `deliveryKey`, `tenant`, `channelId`, `deviceGeneration`, `eventId`,
  `bufferId`, Hermes owner `user_id`, and media `id`: generated credentials/identities. Distinct values
  receive distinct placeholders in first-observed order; repeated references
  (including URL paths and `chat_id`) retain the same placeholder.
- Numeric `expiresAt`, `createdAt`, `timestamp`, `ts`, `serverTime`: wall-clock
  values. Their field names and positions remain visible.

Fixed client IDs, message/request IDs, sequences, content, sizes, descriptor
capabilities and protocol constants remain literal. This flow exposes no
ciphertext, signature, nonce or duration fields, so none are normalized. New
varying fields must fail first and receive an explicit, reviewed normalization.

## Schema coverage and representation

The test queries real workerd SQLite `sqlite_master` (type, name, tbl_name, sql),
including autoindexes, sequence tables, views and triggers. Only Cloudflare's
`_cf_*` implementation objects are excluded. Rows are ordered by type/name/table;
SQL whitespace is collapsed outside quoted strings/identifiers only.

Coverage includes all six bound Durable Object classes, the GatewayRelay and
AbuseGuard mailbox SQL stores, GatewayRelay versions 1–19, EnrollmentToken 1–10,
and RelayAccount 1–5. Versions 1–2 exercise the intentionally destructive spike
reset paths. Later fixtures remove predecessor-owned tables/columns and reuse
existing retention/fingerprint upgrade helpers before production migrations;
these are empty schema fixtures, not historical encrypted-data compatibility tests.
Independent private upgrade cases cover retention cleanup/admission/push counts,
cloud authenticated expiry, UnifiedPush constraints, the pre-retention media
writer journal, additive media columns, the undelivered byte ledger and paid
capacity (fresh and legacy binary ceiling). APNS supports fresh/current
version 1 only; directory and ordinary abuse state use KV, with no application
SQL schema to upgrade.

Each store's fresh catalog is stored in full. Upgrade cases store exact row deltas
relative to it (`removed`, `changedOrAdded`); an empty delta means identical
schemas. This keeps unchanged trigger SQL from being repeated in every case.
