# sync-blob-storage

Called by the native Flutter app
(`lib/services/sync/presigned_s3_blob_store.dart`) and a service-only
maintenance scheduler. No browser caller needs CORS, so responses carry no CORS
headers; no-Origin requests and the existing OPTIONS status remain unchanged.

## Exact S3 cleanup

An authenticated POST with
`{"action":"delete-exact","key":"<physical key>","resetGeneration":"<saved generation>"}`
uses the original owner-scoped key and the operation's saved canonical decimal
generation string. Keys must fit the 1024-byte S3 limit in UTF-8. A new fence
also requires a key representable in a DeleteObjects XML request. Existing
live, deferred and settled states can be read without sending a storage
request. Keep the saved tuple across retries. The live bearer is checked
first. The caller-scoped `claim_own_sync_blob_deletion_exact` RPC checks sync
access and classifies the exact key in one transaction. Edge requires the
matching key, generation, store, state, pending count and boolean
`deleteRequired` field before taking any S3 action. Only Edge reports the
`deleted` count after the provider operation completes.

A successful response has
`{deleted,pending,receipt:{store:"s3",key,resetGeneration,state}}`.

| State      | Deleted | Pending | Evidence                                                                                                  |
| ---------- | ------: | ------: | --------------------------------------------------------------------------------------------------------- |
| `live`     |       0 |       0 | A live attachment or workspace reference held the key at classification.                                  |
| `deferred` |       0 |       1 | An unclaimed upload still has an unexpired PUT horizon.                                                   |
| `fenced`   |       1 |       1 | The claim permanently retired the key and queued cleanup. Edge received a successful singleton S3 delete. |
| `settled`  |       0 |       0 | The durable claim already satisfied the S3 worker's late-delete criterion.                                |

Previously signed PUTs may still land after a fenced response. Legacy Supabase
Storage cleanup requires its own evidence. A caller should bind the receipt to
the requesting owner, generation and byte-exact key. A missing or ambiguous
receipt leaves the obligation pending. Retryable owner contention returns
`503 sync_owner_busy` with `Retry-After`. A stale generation returns
`409 stale_reset_generation` and the saved intent remains generation-bound.

The existing `delete` and `forget-workspace` actions still return aggregate
counts. Deploy the RPC migration before compatible Edge, followed by separately
reviewed client consumption. Older Edge returns `unknown_action` and an absent
RPC (including a stale schema cache) returns an operation failure.

The repository has no root `web/` Flutter app; the gate's `web` unit runs
`admin/test/browser/run-regressions.mjs`, not a Flutter web build.
