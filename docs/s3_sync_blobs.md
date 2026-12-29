# S3 sync blobs

[AttachmentSyncService](../lib/services/sync/attachment_sync_service.dart) stores
encrypted attachment bytes in S3-compatible storage while Supabase holds auth
and sync metadata. Supabase Storage remains a legacy read/delete fallback.
See the [sync protocol](sync_protocol.md) and
[multi-device coordination](multi_device_coordination.md).

## Configuration and access

The [Edge Function adapter](../supabase/functions/sync-blob-storage/index.ts)
reads `SYNC_BLOB_S3_ENDPOINT`, `SYNC_BLOB_S3_REGION`,
`SYNC_BLOB_S3_ACCESS_KEY_ID`, `SYNC_BLOB_S3_SECRET_ACCESS_KEY`,
`SYNC_BLOB_S3_BUCKET` and `SYNC_BLOB_S3_FORCE_PATH_STYLE` (default true).
Legacy R2 fallbacks are `R2_ACCOUNT_ID`, `R2_REGION`, `R2_ACCESS_KEY_ID`,
`R2_SECRET_ACCESS_KEY` and `R2_BUCKET`. Keep these server-side.
The repository supports generic S3-compatible endpoints; current provider,
bucket policies, Object Lock and production configuration are **unverified**.
No deployment-specific bucket name or project reference is prescribed here.

The adapter authenticates with `liveSessionUser` and issues URLs with a
60-second lifetime. A URL already issued cannot be recalled; active streams
may finish after sign-out. The
[handler](../supabase/functions/sync-blob-storage/handler.ts) validates owner-
scoped keys, content type and upload length. Its
[request access checks](../supabase/functions/sync-blob-storage/request_clients.ts)
use `can_user_sync` and `is_sync_profile_active` for writes. Protected uploads
also authorize the reset generation, reserve the upload, and finalize it;
this is more than a JWT-only signing endpoint.

The reservation records the signed upload length and counts it against the
account's [storage limit](sync_protocol.md#storage-limit). A full account
gets HTTP 403 `sync_storage_limit_reached` and no URL. Without the sized
reservation in the database the function uses the older call, so the migration
and the function may be deployed or rolled back in either order. Objects in the
older Supabase bucket stay readable and deletable; new uploads use this function.

[AttachmentBlobPath](../lib/services/sync/attachment_blob_path.dart) validates
legacy keys and versioned `file.bin` suffixes. New logical attachment paths
include the authorized cipher version. Generation-owned physical paths add
`.sync-generation/<generation>/<upload-id>/` after the owner prefix; do not
construct or rewrite stored keys independently of the protocol.

## Historical migration and retention tools

The one-off migration/prune scripts (`migrate_sync_attachments_to_s3.ts`, `archive_prune_supabase_attachments_to_s3.ts`, and `prune_s3_sync_attachments.ts`) were removed on 15. 11. 2026. after their jobs finished; git history keeps them.

All three default `DRY_RUN` to true. Actual deletion additionally needs
`DELETE_SUPABASE=true` for the first two, or `DELETE_S3=true` for S3 pruning,
with `DRY_RUN=false`. Archive age defaults to 90 days; S3 retention defaults
to 1825 days. These are script defaults, not verified bucket lifecycle rules.
Operational compatibility of these historical scripts with a live backend's
current generation/cleanup state is **unverified**; no script was run here.
