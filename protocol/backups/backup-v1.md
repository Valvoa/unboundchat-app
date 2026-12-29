# Owner-encrypted agent backup v1

Status: additive Phase 10 contract. Uses UCJ-1/common types from E2E v1 and
[cloud_v1 labels](../entitlements/service-grant-v1.md). Negotiate
`agent_backup_v1` separately. This format is distinct from app backup versions
and v1 media. No new key is made from an Ed25519 signing key.

## Capture and owner backup key

One snapshot covers one profile. Quiesce writes or use a consistent database
snapshot; record success only after verification. Refuse whole-server family
snapshots. Scope traversal to the owned profile root with no symlink following.
Exclude owner private roots, backup private keys, device/connector credentials,
mailbox sessions, Cloud tokens and restore challenges. Profile config or model
credentials deliberately included are private archive content; never log them.
Keep any required credentials under the owner's secret-store policy.

The profile owner creates a separate X25519 backup encryption key and signs its
certificate with the existing v1 owner Ed25519 root. The connector receives only
the public certificate. `label=backup-key`, maximum 2 KiB:

```typescript
type BackupKey = {v:1,type:"backup_key_v1",binding:gateway,owner_key:hex32,
  key_id:hex16,enc_key:hex32,generation:positive,previous:hex32}
```

Pin owner from v1, verify certificate signature and an exact consecutive hash
chain, starting generation 1/zero hash. Each new generation has a fresh key and
ID; persist the high-water mark atomically. Creation uses the latest certificate,
not one returned by storage. Reading an old archive verifies its historically
owner-signed certificate without treating it as a new current pin. A compromised
key is not cured by rewrapping: create and verify new archives with fresh data
keys before deleting old ones. Keep retired private backup keys offline while
old archives need them. Losing them loses those backups. Cloud cannot reset
encryption. A recovery copy of the exact owner and backup keys is owner-controlled,
not a billing account reset. Rotation grants no forward secrecy for captured
archives whose old private key survives.

## Chunk bytes and manifest

Each archive has a collision-checked random hex16 `archive_id` and **fresh random
32-byte master key**. Never reuse a master key, archive ID or HPKE ephemeral key.
All random keys come from a CSPRNG. Public header:

```typescript
type Header = {v:1,type:"backup_archive_v1",archive_id:hex16,binding:gateway,
  owner_key:hex32,backup_key_id:hex16,source_connector:hex32,created:uint,
  chunk_size:65536,chunks:positive}
```

`source_connector` is its pinned v1 Ed25519 public key. `created` is untrusted for
freshness without the owner's separate archive catalog. Hard limit is 1,048,576
chunks (64 GiB), independent of hosted quota. Counts do not authorize memory
allocation: stream one bounded chunk at a time. Larger snapshots require another
format version or splitting at the application layer. Empty input still has one
chunk. Pad every plaintext chunk to 65,536 bytes with zeros; only the final chunk
may contain padding. The encrypted manifest records actual plaintext length.

Let `H=SHA256(C(header))`, `PRK=HKDF-Extract(salt=H,IKM=master)`.
`Kchunk=HKDF-Expand(PRK,L(backup-chunk-key)||H,32)`;
`Kmanifest=HKDF-Expand(PRK,L(backup-manifest-key)||H,32)`.
AES-256-GCM uses a 16-byte appended tag. Chunk i, `0<=i<chunks`:

```
nonce = zero8 || I2OSP(i,4)
AAD = L(backup-chunk) || C(header) || I2OSP(i,4)
ciphertext[i] = AES-GCM(Kchunk, nonce, AAD, padded_plaintext[i])
chain[0] = zero32
chain[i+1] = SHA256(chain[i] || I2OSP(i,4) || SHA256(ciphertext[i]))
```

Ciphertext is exactly 65,552 bytes per chunk. Produce a chunk only once. Retry
uploads with persisted identical encrypted bytes; changed source bytes require a
fresh snapshot/key/ID. Never reseal a different plaintext at an existing index.

Private manifest:

```typescript
type Manifest = {v:1,type:"backup_manifest_v1",header_hash:hex32,
  chunk_chain:hex32,plain_bytes:uint,format:"ustar_profile_v1"}
```

`header_hash=H`, `chunk_chain=chain[chunks]` and
`chunks=max(1,ceil(plain_bytes/65536))`. Encode `u32(len(C(manifest))) ||
C(manifest) || zero padding` to exactly 65,536 bytes. Encrypt with Kmanifest,
zero12 nonce, and `AAD=L(backup-manifest)||C(header)`. It is also 65,552 bytes.
The distinct derived key prevents collision with chunk zero. Reject nonzero
manifest/final-chunk padding, invalid canonical bytes and inconsistent counts.
Content hashes, paths and exact plaintext length never appear in public fields.

## Descriptor and owner wrapping

Use the v1 RFC 9180 base suite, not its v1 envelope labels:

```
HPKE recipient = certificate.enc_key
info = L(backup-wrap) || H
AAD = C(header)
plaintext = master (exactly 32 bytes)
```

Fresh ephemeral per wrap; `enc` is hex32, `ct` hex48. Descriptor is exactly
`{header,key:Signed<BackupKey>,wrap:{enc,ct},manifest:hex65552,signature:hex64}`.
The source connector signs `L(backup-descriptor)||C({header,key,wrap,manifest})`.
Maximum descriptor UCJ-1 bytes: 140,000. Verify the certificate against the pinned
owner and connector signature against the source connector key saved by the
owner's catalog/v1 pin. Never trust a key from the descriptor as its own proof.
Unwrap, authenticate manifest and stream chunks in exact order; compare final
chain/count and EOF. This catches replacement, truncation, extras, duplicates,
reorder and a validly encrypted chunk from another snapshot.

## Object layout, publish and restore integrity

An authenticated storage reservation maps opaque account/archive IDs to objects.
In R2 use opaque random archive prefix plus fixed names `descriptor` and
`chunks/<8 lowercase hex index>`; no profile names or paths. Stored bodies are
canonical descriptor bytes and raw chunk ciphertext. Storage sees routing,
public keys, object counts/sizes and timing, not archive entries or data keys.
R2 holds no owner/backup private key. Fully self-hosted storage uses the same
format without billing caps.

Reserve full encrypted size before upload. Commit a complete marker only after
all chunks and descriptor are durably present and verified against encrypted
byte digests/lengths. Immutable archive IDs and idempotent PUT receipts reject
changed overwrite. A marker/storage ACK alone does not prove decryptability.
Connector verifies its own completed encrypted stream before declaring a good
backup. Download requires complete inventory; never accept listing truncation.
Keep uncertain uploads reserved until reconciled. Never delete the last known
good backup before its replacement commits and verifies. Proposed hosted
retention is up to 30 days within the pool; it is not a crypto guarantee.

Owner keeps an authenticated, independently stored catalog of archive IDs,
descriptor hashes, source connector keys and latest chosen restore point. An
old valid snapshot is not automatically current. Storage can replay or hide
archives; only a surviving catalog/witness can detect rollback. An explicit owner
choice may restore an older archive, retaining unknown action outcomes.

## Restore authorization and key release

Only the **source profile owner root** authorizes restore and releases the data
key. Family owner/admin/payer, a Cloud login, storage grant and old connector
credentials do not suffice. Restore onto a new server means fresh console setup,
new binding, fresh owner root and fresh connector signing/encryption keys under
normal v1 pairing. Confirm fingerprints over a trusted path first. Do not clone
the old binding credentials or silently switch its pinned connector.

The new connector issues and durably stores a one-use 32-byte challenge. Owner
signs `label=backup-restore`, maximum 2 KiB:

```typescript
type RestoreApproval = {v:1,type:"backup_restore_v1",archive_id:hex16,
  descriptor_hash:hex32,source_binding:gateway,target_binding:gateway,
  target_owner:hex32,target_sign:hex32,target_enc:hex32,nonce:hex32,
  issued:uint,expires:uint}
```

Lifetime is positive, at most ten minutes. Compare every field with the locally
pinned destination, issued challenge and owner-selected descriptor hash. Require
a new binding, target owner root and target connector signing key. Fresh target
encryption key must also be guaranteed by console pairing. Old/changed/replayed,
cross-profile, cross-archive or substitute-target approvals fail. Never accept a
caller-provided `authorized:true`. Recoverable owner keys may make this proof;
ordinary devices cannot sign as owner merely because they can read the profile.

The owner decrypts the master locally using the owner backup private key, verifies
the descriptor/manifest, and sends only the master to the new trusted connector:

```
HPKE recipient = approval.body.target_enc
info = L(restore-wrap) || SHA256(C(signed_approval))
AAD = C(signed_approval)
plaintext = master
message = {approval:signed_approval,enc:hex32,ct:hex48,signature:hex64}
signature = Ed25519(source_owner, L(restore-key)||C({approval,enc,ct}))
```

Verify both owner signatures, scope, time and issued nonce before opening. The
destination atomically consumes the nonce and stages the key before extraction.
Identical network retries return the durable receipt/status and never install
twice; the low-level cipher helper rejects a used nonce. Interrupted handoff
requires a new challenge if no accepted receipt exists. Bound retries and erasure
of uncommitted staged keys. No master or plaintext goes through a public mailbox
field, push, logs or telemetry. Erase transient keys/buffers as far as the runtime
permits; JS cannot promise complete zeroization.

## Safe payload extraction and activation

`ustar_profile_v1` is an uncompressed POSIX USTAR stream: 512-byte records,
regular files (type `0` or NUL) and directories (`5`) only, valid header checksum,
two terminal zero records, then EOF or zero record padding. ASCII relative paths
only, slash separators, combined prefix/name at most 255 bytes; no leading slash,
drive prefix, colon, backslash, empty component, `.`/`..`, NUL inside the declared
path, device, hard/symbolic link, sparse, PAX or GNU extension. Reject duplicate
paths, file/directory conflicts and case-insensitive collisions. Fixed export
names may map non-ASCII original names in an encrypted application index; arbitrary
native home layouts need an explicit exporter adapter, not relaxed extraction.
Cap file count at 100,000 and total expanded bytes at the manifest length plus
the destination's configured disk budget; no compression or executable modes.

This is the snapshot exporter/importer's job, separate from BackupCipher.
Verify the whole encrypted stream into a private staging area before using it.
Extract with no-follow, race-safe rooted file creation; no existing live files
are overwritten. Validate application version/schema, permissions and complete
profile mapping. Strip/recreate connector/device/auth secrets. Only after all
checks pass may an atomic local switch activate the staged profile. On any
failure discard the stage and keep the live profile untouched. Restored cron,
jobs and pending actions stay paused until explicit owner review.

Backup authentication does not prove safe side-effect retry. E2E v1 §10's complete
hash-chained action ledger and fresh independent witness remain mandatory if
resuming an old action lineage. A new binding may import read-only history and
explicit new-thread seeds only; it must never auto-replay old queued actions or
claim an unknown action did not happen. Rotation alone cannot repair missing
receipts. Stopping/retiring the old server is a separate explicit owner action.

## BackupCipher interface

The connector ops lane can implement this dependency-free contract over a bounded
stream, with its I/O, snapshot and storage adapters outside the cipher:

```typescript
interface BackupCipher {
  // Source has known length after a consistent snapshot. Encrypt once, retry bytes.
  encrypt(source: AsyncIterable<Uint8Array>, plainBytes: number,
    context: {binding: string; ownerKey: string; connectorKey: string;
      connectorSigner: (bytes: Uint8Array) => Promise<Uint8Array>;
      backupKey: Signed<BackupKey>; created: number}): Promise<{
        chunks: AsyncIterable<{index: number; ciphertext: Uint8Array}>;
        descriptor: Promise<Descriptor>;
      }>;
  // Authenticate descriptor + owner approval, use securely released master.
  // Stream only to private staging. verified resolves after count/chain/EOF checks.
  decrypt(descriptor: Descriptor, chunks: AsyncIterable<Uint8Array>,
    master: Uint8Array, source: {binding: string; owner: string; connector: string}):
      {plain: AsyncIterable<Uint8Array>; verified: Promise<void>};
}
```

The descriptor promise resolves only when encryption fully finishes; consumers
must drain chunks before awaiting it, and upload publication must await both.
Failure/cancellation rejects completion and prevents publish. A decrypt iterator
can emit staged bytes before a later bad tag, so `verified` is an activation
barrier, not optional. A cancelled or undrained iterator must reject completion.
Interface adapters may change names, but these bytes and completion rules are
normative. Reference [backups.ts](../reference/ts/backups.ts) supplies certificate,
chunk, manifest, wrap, descriptor, restore-proof and incremental verification
primitives and exports this interface. Restore verification takes independently
pinned source identity and authenticates the descriptor itself, so keys supplied
by storage can never become their own trust root. It does not implement filesystem
extraction, R2 or crash-safe I/O.
