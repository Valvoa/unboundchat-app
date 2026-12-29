# Backup Encryption

How user-initiated backups (Settings -> Backup -> Create) are encrypted
before they hit local disk or a cloud provider. Read this before changing
anything under `lib/services/backup/`.

## File format

A backup file is a single binary blob with a fixed 8-byte header:

```text
[ magic (4) | version (4) | payload ... ]
   U B C K     1, 2, or 3
```

- **Magic**: `0x55 0x42 0x43 0x4B` (ASCII "UBCK"). Catches "this isn't a
  backup file" before we attempt to decrypt arbitrary bytes.
- **Version 1**: legacy encrypted. Payload is
  `salt(32) | nonce(12) | ciphertext | mac(16)`.
- **Version 2**: unencrypted. Payload is the raw archive bytes.
- **Version 3**: wrapped-key encrypted. Payload is
  `metadataLength(4) | metadataJson | nonce(12) | ciphertext | mac(16)`.
  The archive is encrypted with a random per-backup data key. Metadata stores
  AES-GCM wraps of that data key for the user passphrase and local device key.

The header lives in `BackupFileHeader` (`backup_models.dart`).

## Key derivation

For legacy v1 encrypted files, the user-supplied passphrase becomes the
AES-256 archive key via PBKDF2 with the salt embedded in the file:

```text
key = PBKDF2(password=passphrase, salt=fileSalt, iterations=100000,
             keyLength=32, hmac=SHA-256)
```

For new file-version-3 wrapped encrypted files, each backup gets a random
32-byte data key. The archive is encrypted with that data key. The data key is
wrapped by:

- a passphrase wrapping key derived with Argon2id from the user's backup
  passphrase and the file's stored passphrase salt;
- a local device wrapping key from platform secure storage for unattended
  scheduled backup creation and same-device local recovery paths.

Argon2id uses the version-1 application profile: 19 MiB of memory, 2
iterations, parallelism 1, and a 32-byte output. Existing PBKDF2 wrapping
material is upgraded without retaining the passphrase by using its 32-byte
PBKDF2 result as the Argon2id input. Envelopes created from that migrated
material record the `PBKDF2-SHA256 -> Argon2id` compatibility chain
explicitly; backups configured directly with a passphrase record direct
Argon2id instead. Legacy envelope version 1 remains read-only and continues to
derive PBKDF2 directly.

## Local secret handling

V1 encrypted files derive the archive key directly from the user-supplied
passphrase. V1 restore support remains for existing backups, but new
app-managed encrypted backups use file version 3.

Scheduled encrypted backups remain unattended. The app stores one versioned
`backup_v3_key_material` record in platform secure storage. It contains the
Argon2id profile, salt, passphrase-derived wrapping key, and random local device
wrapping key. The record is the commit marker: it is validated before use, and
unknown or malformed profiles fail closed.

The older `backup_v2_passphrase_kdf_salt` and
`backup_v2_passphrase_wrapping_key` values and
`backup_v2_device_wrapping_key` are read together only for migration. The
PBKDF2 result is hardened with Argon2id, the device key is copied into the v3
record, and all three legacy values are deleted after the v3 record is
validated as durable.

The v3 key-material record is also the normal password verifier: the app
re-derives its passphrase wrapping key and compares it in constant time.
`backup_encryption_verifier` is a legacy-only salted verifier used while no v3
record exists. Its PBKDF2 form is accepted once and upgraded to Argon2id after
successful verification, and the separate verifier is deleted when v3
material is committed.

The legacy `backup_encryption_key` raw password is also read only for
migration. It is replaced by durable v3 wrapping material and then deleted
along with any separate legacy verifier. If the v3 write fails, the legacy
value stays in place for retry; obsolete-key cleanup after a successful write
is retried if deletion fails.

Password verification must never compare raw user input to a stored password.
It uses the v3 wrapping material when present, otherwise the legacy verifier
path described above. Neither verification record is part of the backup file
format or affects restore compatibility.

If secure storage is reset or unavailable, scheduled encrypted backup creation
is treated as not configured until the user re-enters the backup passphrase.
Restoring a wrapped backup on another device still works with the correct
passphrase because every file-version-3 backup carries a passphrase wrap and
the exact versioned KDF profile needed to derive it.

## Guest-to-account carry-over

Backup configuration remains identity-scoped by default. Creating or signing
into an account does not make the account inherit Guest secrets
automatically. When the existing Guest workspace offer is shown, an explicit
**Import into this account** confirmation can carry a complete, validated v3
key-material record together with the encryption-enabled flag and scheduled
backup settings. Backup material alone is enough to make a zero-row Guest
partition importable; a flag or schedule without usable material is not.

The account must have no existing backup configuration. Any complete or
incomplete account-side encryption record, encryption flag, or scheduled
settings is treated as a conflict and is left unchanged.

The carry-over is journaled in the account's secure-storage namespace before
any value is written. Database replacement accepts a sidecar rollback callback,
so an install or provider-rebuild failure removes the copied secure-storage and
preference values before the previous account graph is reopened. A startup
reconciliation uses the installed Guest-import marker (or the durable
backup-only completion choice) to either finish the journal or restore the
account's prior empty backup state. Guest material is retained.

Only encryption and scheduling configuration is included. Destination
credentials and destination availability are outside this carry-over contract.

## Encryption

AES-256-GCM uses a random 12-byte nonce per encrypted value. The MAC is the
GCM authentication tag, 16 bytes. A wrong passphrase, wrong device key, or
tampered authenticated ciphertext all produce
`BackupException(invalidSecurityKey)`: AES-GCM authentication deliberately
cannot distinguish those causes. Structural envelope problems surface as
`corruptedBackup` or `incompatibleVersion`; other cryptographic failures can
surface as `decryptionFailed`.

## What's in the archive

The plaintext archive before outer encryption is a ZIP-style container that
includes:

- A Drift SQLite dump (`database.sqlite`) containing the selected database
  snapshot.
- Selected `SharedPreferences` keys (see `_preferenceKeys` in
  `backup_service.dart` - locale, theme, app-lock, model settings, analytics,
  and backup schedule/history settings).
- API keys only for encrypted backups. File version 1 stores them in an inner
  encrypted payload; file version 3 stores them inside the already encrypted
  archive.
- A manifest with app version, creation time, device identity/name, platform,
  backup schema version, content statistics, encryption metadata, checksums,
  and the settings-inclusion flag. The app build number is not stored.

Message bodies and attachment metadata are in `database.sqlite`. When
attachments are included, their bytes are separate archive entries under
`attachments/` alongside the database dump (and project-vault bytes similarly
live under `project_vaults/`). There is no plaintext index alongside the outer
encrypted backup.

## Filename and retention identity

New files are named
`unboundchat_backup_<installation-marker>_<YYYYMMDD>_<HHMMSS>.unboundbackup`.
The marker is 32 lowercase hexadecimal characters stored under
`backup_installation_marker_v1` in `SharedPreferences`. It is deliberately
excluded from the portable preference allowlist, so restoring a backup does
not claim another installation's remote files.

`BackupFileService.ownedCloudBackups` filters a remote listing to filenames
carrying the current installation's marker. Scheduled remote retention and the
Google Drive provider use that filter, so markerless legacy filenames and files
marked by another installation remain listable for restore but are excluded
from those automatic deletion paths.

## Remote upload path

When the user enables a remote backup target:

1. Create the encrypted blob locally.
2. Hand it to the selected `CloudProvider`: Google Drive, S3-compatible
   storage, or an SMB2/3 network share.
3. After all requested remote uploads succeed, delete the local copy when the
   caller requested a remote-only backup. If cleanup fails, log a warning and
   keep the path in the `BackupResult` so a later cleanup pass can retry.
4. If the local target is selected alongside remote targets, keep the local copy.
5. Update `last_backup_info` in SharedPreferences with timestamp, size, and
   target set.

Remote backup creation is rejected unless backup encryption is configured.
The archive payload is ciphertext. The provider can also see storage metadata,
the generated filename, the `UBCK` header, and the version-3 envelope metadata
(algorithm/KDF parameters, salt, and encrypted key wraps). It never sees the
passphrase, an unwrapped derived key, the archive data key, or plaintext archive
contents.

S3 setup is guided by provider presets for Cloudflare R2, Amazon S3,
Backblaze B2, and custom S3-compatible storage. Only the fields needed for the
chosen preset are shown by default; prefix, path-style, session token, and
HTTP opt-in live under advanced options. The app tests the unsaved destination
before saving it. S3 endpoint, region, bucket, prefix, preset/display name,
path-style, and HTTP opt-in settings are stored in SharedPreferences; S3 access
key, secret key, and optional session token are stored in platform secure
storage.

SMB/network-share setup accepts a single share address such as
`\\server\share\folder` or `smb://server/share/folder` by default. Manual
host/share/path fields plus signing and encryption toggles live under advanced
options. The app tests the unsaved destination before saving it. SMB
host/share/path/display-name/signing/encryption settings are stored in
SharedPreferences; SMB username, password, and domain are stored in platform
secure storage.

## Restore

1. Read the file header to determine file version 1 encrypted, file version 2
   unencrypted, or file version 3 wrapped encrypted.
2. If encrypted, ask the user for the passphrase via `RestoreScreen`.
3. For file version 1, derive the archive key with PBKDF2 and decrypt the
   archive. For file version 3, validate the envelope KDF profile, derive the
   recorded passphrase wrapping key, unwrap the random data key, then decrypt
   the archive.
4. Preflight and extract the ZIP, validate its entry paths and structure, and
   verify the database, attachment, and project-vault checksums recorded in the
   manifest. The manifest's app version is informational; compatibility is
   gated by the supported backup schema version and the SQLite candidate
   checks.
5. Validate the SQLite candidate with `quick_check`, foreign-key checks,
   required tables, and a supported on-disk schema. Drift migrates the staged
   candidate to the current schema, validates the resulting schema, then
   installs it by journaled file replacement. Preferences, API keys, files, and
   the prior database are rolled back if a pre-install or install step fails;
   interrupted installs are settled by recovery before the database opens again,
   and the database stays closed while recovery cannot finish.
6. Leave the automatic chat cleanup rule of the device as it is. Backups do not
   carry the rule, and the one in older backups is ignored. The automatic cleanup
   then waits for one full period of the device's rule before it deletes
   anything. The same holds when this version finishes a restore that an older
   version left unfinished.

## Test coverage

`test/unit/services/backup/backup_encryption_service_test.dart` covers:

- AES round-trip preserves bytes exactly.
- Random nonce means two encryptions of the same plaintext differ.
- Wrong key and tampered ciphertext return `invalidSecurityKey`.
- Too-short input returns `corruptedBackup`.
- Encrypted vs unencrypted backup framing.
- File-version-1 encrypted restore compatibility.
- File-version-3 Argon2id wrapped backup round trip by passphrase and local key
  material.
- Legacy PBKDF2 wrapped-envelope restore compatibility.
- Wrong-passphrase and unsupported-KDF behavior.

`test/unit/services/storage/secure_storage_service_test.dart` covers:

- Argon2id v3 wrapping-material creation and password verification against it.
- Legacy raw-password and PBKDF2 wrapping-material migration.
- Legacy verifier behavior without raw password comparison.
- Removal of obsolete legacy material only after a durable v3 write.

## Related files

- `lib/services/backup/backup_encryption_service.dart` - file format and
  encryption envelopes.
- `lib/services/backup/backup_service.dart` - orchestrator (database export,
  manifest, cloud).
- `lib/services/backup/backup_file_service.dart` - archive packing/unpacking.
- `lib/services/backup/backup_models.dart` - header, result, manifest, error
  types.
- `lib/services/backup/cloud_providers/` - per-provider upload/download
  adapters.
- `lib/services/sync/crypto_isolate.dart` - shared Argon2id, PBKDF2, and
  AES-GCM workers.
- `lib/features/settings/data/providers/settings_backup_controller.dart` -
  settings-facing facade over backup service, scheduler, and providers.
