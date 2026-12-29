# Supabase functions

These functions are the server side of accounts, sync and the optional paid
services. They need your own Supabase project with the migrations from
`supabase/migrations/`.

There is no complete, tested guide for running them, see
[your own Supabase project](../../docs/building.md#your-own-supabase-project).
Until you have checked your own server yourself, do not trust it with people's
data.

| Function | You need it for |
| --- | --- |
| [`delete-user`](delete-user/README.md) | Deleting an account from the app. Refuses every new deletion without your own relay |
| [`sync-blob-storage`](sync-blob-storage/README.md) | Syncing files and images through [S3-compatible storage](../../docs/s3_sync_blobs.md) |
| [`sync-subscription`](sync-subscription/README.md), [`revenuecat-webhook`](revenuecat-webhook/README.md) | Subscriptions sold through RevenueCat |
| [`free-tier-proxy`](free-tier-proxy/README.md) | Model requests that you pay for |
| [`cloud-grants`](cloud-grants/README.md) | Cloud plans |
| [`failure-alert-dispatch`](failure-alert-dispatch/README.md) | Failure emails |

The code of each function shows the settings and secrets it reads.
[`supabase/config.toml`](../config.toml) says for each function whether Supabase
checks the caller first. The scheduled jobs that finish deletions and remove
unused files are in the migrations. They do nothing until you configure them.

## Tests

From `supabase/functions/`:

```bash
deno task check
deno task test
```
