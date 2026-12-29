# Multi-device coordination

Devices signed into the same Supabase account exchange encrypted rows and
attachment metadata. This is a companion to the [sync protocol](sync_protocol.md).
Account identity and local partition ownership are checked by
[SyncIdentityGuard](../lib/services/sync/sync_identity_guard.dart).
Do not confuse a shared account with authority over another local partition.

## Concurrent edits and deletion

Mutable sync writes use a `base_revision` checked against the stored revision.
A stale base produces a revision conflict; the old example in which two writes
from the same base simply overwrite one another is obsolete. See
[revision enforcement](../supabase/migrations/20260725100000_harden_mutable_sync_revision_rollout.sql)
and the later [SQLSTATE distinction](../supabase/migrations/20260922100000_sync_conflict_non_retryable_sqlstate.sql).
Legacy missing-base acceptance depends on rollout configuration and ciphertext
epoch. Live rollout settings are **unverified**.

The [push pipeline](../lib/services/sync/sync_pipeline/push_pipeline.dart)
classifies revision conflicts for reconciliation. The
[conversation pull path](../lib/services/sync/sync_pipeline/pull_pipeline_conversations.dart)
can preserve pending local edits when a remembered base proves the server kept
the content unchanged, merge read markers, or create a conflict copy. It is
more nuanced than unconditional server-wins replacement.
Tombstoned mutable rows cannot be revived by an ordinary edit under the server
revision trigger. For user actions on preserved conflict copies, see
[SyncConflictHandler](../lib/services/sync/sync_conflict_handler.dart).

## Realtime notifications

[RealtimeSubscription](../lib/services/sync/sync_pipeline/realtime_subscription.dart)
subscribes to the account's `user_sync_profiles` row and watches `sync_version`.
The [sync service](../lib/services/sync/sync_service.dart) wires version increases
to its pull callback, and increments the version after pushes. Reconnection
reconciles the initial profile against the previous version to catch missed
updates. Profile deletion notifications trigger an authoritative account-state
check before local wipe handling. Realtime is a pull hint, not row transfer.

## Attachments and settings

[AttachmentSyncService](../lib/services/sync/attachment_sync_service.dart) syncs
metadata separately from encrypted blob transfers. The
[S3 blob reference](s3_sync_blobs.md) explains storage and legacy fallback.
[SettingsSyncService](../lib/services/sync/settings_sync_service.dart) handles
settings, with local-change debouncing in
[settings_sync_service_debounced_push.dart](../lib/services/sync/settings_sync_service_debounced_push.dart).

This page describes checked-in coordination paths, not proof of a successful
live multi-device session. Device/platform wake behavior and deployed backend
state remain **unverified**.
