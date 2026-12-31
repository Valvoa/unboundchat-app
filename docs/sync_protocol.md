# Sync protocol

UnboundChat writes locally first, then exchanges encrypted content and ordering
metadata with Supabase. Usage-cost events are the exception: they are uploaded
without encryption on the device. The implementation starts at
[SyncService](../lib/services/sync/sync_service.dart); this describes the
checked-in client and migrations. Live backend rollout is **unverified** here.

## One sync pass

[SyncQueueManager](../lib/services/sync/sync_queue_manager.dart) tracks local
mutations; mutable records use sync identity, revision, pending state, and
soft deletion. The queue preserves the base revision needed to reconcile an
upload with the server's accepted state.

The pipeline is broader than folders, conversations, messages, tool data, and
cost events. [PullPipeline](../lib/services/sync/sync_pipeline/pull_pipeline.dart)
also handles conversation preferences, agent runs, and agent memories.
[RuntimeV2SyncService](../lib/services/sync/runtime_v2_sync_service.dart)
handles projects (in `sync_folders`), skills, skill files, tasks, and workspace
files, split into parent and dependent phases. The orchestrator captures a
pull horizon, reconciles parents and previously attempted creates, drains
allowed uploads, and pulls dependent state. It is not simply push-all then
pull-all. Projects and the ordinary queue go up before skills, and new changes
in that queue go up again between skills and after the last one, so a long
skill queue does not hold back a chat. A notice that arrives during a sync
starts one more pull when that sync ends. New skills and skill files share one
insert-only write of up to 20 rows and 128 KiB of ciphertext; a row counts as
sent once its own ciphertext is read back. Rows of a group whose first read or
write failed go one by one from then on, until the app restarts. [AttachmentSyncService](../lib/services/sync/attachment_sync_service.dart)
handles attachment metadata and encrypted blobs separately.

## Revisions and conflicts

The [mutable-row invariant migration](../supabase/migrations/20260721200000_sync_ciphertext_aad_v3.sql)
checks `base_revision`, assigns the next `revision` and `updated_at`, and
rejects stale revisions (`SYNC_REVISION_CONFLICT`) and tombstone resurrection
(`SYNC_TOMBSTONE_CONFLICT`) with SQLSTATE `40001`. Missing bases are subject
to legacy rollout compatibility; they are rejected for ciphertext epoch 3.
Cost-event duplicate writes are append-only no-ops; business-field changes
are rejected by the [append-only trigger](../supabase/migrations/20260530_harden_sync_revision_invariants.sql).

Rejected or ambiguous uploads need reconciliation before retrying. Pull apply
code preserves pending local edits as conflict copies where supported;
[SyncConflictHandler](../lib/services/sync/sync_conflict_handler.dart) exposes
conflict discovery and user actions. This is optimistic revision reconciliation,
not a CRDT or unconditional last-write-wins protocol.

## Incremental reads

[CursorManager](../lib/services/sync/sync_pipeline/cursor_manager.dart) supports
legacy timestamp cursors and v2 `{"v":2,"seq":"<decimal>"}` cursors.
[SyncRemotePager](../lib/services/sync/sync_remote_pager.dart) supports
`(updated_at, sync_id)` and `(change_seq, sync_id)` keysets. Legacy reads use a
five-second overlap; v2 reads use a committed change horizon.

Unapplied rows are quarantined and hold back safe cursor progress. In
particular, unresolved parents are not simply skipped forever while the cursor
advances. Repair and replay must remain possible. Realtime profile
`sync_version` updates wake the client through
[RealtimeSubscription](../lib/services/sync/sync_pipeline/realtime_subscription.dart).

## Storage limit

Every account has the same finite Cloud Sync limit: 1.5 GiB of rows and 15 GB of
files, far above what an ordinary account stores. The
[limits migration](../supabase/migrations/20261225100000_sync_storage_limits.sql)
is a fuse, not a balance: the size at the last recount plus everything written
since must stay within the limit. An edit counts as its whole new row until the
next recount.

A cron job looks every minute for one account above 80 percent of a limit, or
with less than 100 MB left, and recounts it, each account at most once in ten
minutes. One upload is 70 MB at most, so a small personal limit cannot lock an
account out. A refused write never starts a recount.

Every signed upload attempt counts, also one that never arrives, because each has
its own storage key. The recount drops it once the cleanup job has erased that key
and the signature is six hours old. Uploads that nobody publishes are erased after
15 minutes. A file still in the store therefore stays counted. Files without a
recorded size are not counted.

The single profile row of an account has a size limit of its own, 16 MiB.
Settings, resets and the wrong-passphrase counter therefore work on a full
account.

Reads and downloads are never refused. Marking rows deleted works on a full
account, up to twice the limit, because deleted rows keep their ciphertext. A
wipe, a new setup and account deletion always work. A refused write fails with
SQLSTATE `42501` and `sync_storage_limit_reached`; the app shows a denied write
and keeps the local data and the queue.

Known limits of this design:

- Room freed by removed rows, erased files or a wipe returns at the next recount.
  Marking a row deleted frees nothing until the server removes the row.
- Rows stored before the migration join the count at the first recount.
- A long outage of the file store can fill the limit, because the app keeps trying
  and failed attempts count too. Uploads resume after the store is back, the
  cleanup job has caught up and the signatures are six hours old.
- Released apps send their queue in a fixed order. A refused write ends that pass,
  so a delete queued behind it goes up in a later one.

To stop refusing without a release, set `enforced = FALSE` in
`private.sync_storage_limits`; counting continues. To raise one account, set
`limit_bytes` or `limit_file_bytes` in its `private.sync_storage_usage` row. The
[rollback](../supabase/rollbacks/20261225100000_sync_storage_limits.rollback.sql)
removes the limit and changes no synced data. Clients upload files through signed
addresses only; a
[separate migration](../supabase/migrations/20261225100100_sync_attachment_bucket_policies.sql)
with its own rollback removes direct writes to the older attachment bucket.

## Encryption and blobs

[SyncEncryptionService](../lib/services/sync/sync_encryption_service.dart)
uses AES-256-GCM with a separate base64 nonce and encoded ciphertext plus MAC.
It supports legacy PBKDF2 keys, Argon2id-hardened keys (`v2:`), and row-context
associated data (`v3:`). Write format is authorized explicitly; do not assume
all accounts have migrated. A separate sync passphrase stays on the device. For
an account with 12 words, the key is made from the password that is also sent at
sign-in, see [encryption in short](architecture.md#encryption-in-short).

Attachment metadata lives in `sync_attachments`; encrypted bytes use
[PresignedS3BlobStore](../lib/services/sync/presigned_s3_blob_store.dart) and the
`sync-blob-storage` Edge Function. Current writes use versioned keys such as
`{userId}/{syncId}/v{format}/file.bin`; legacy unversioned keys remain readable.
Run the sync tests before changing sync behavior.
