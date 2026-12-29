# Failure-alert dispatch

Operator setup (no legacy JWT signing secret is needed):

1. Run `dart run tool/generate_failure_alert_registry.dart` when app registries
   change and commit the new timestamped registry migration with the relay seed.
   Apply the migration chain, including the failure-alert schema and registry
   snapshot, before enabling dispatch. The generator leaves applied migrations
   intact; unchanged input emits no migration. Each snapshot upserts the full
   registry and deletes retired entries atomically, then backfills retained
   first-seen history without replacing earlier durable timestamps.
2. Provision Edge secrets `FAILURE_ALERT_DISPATCH_SECRET` (at least 32 random
   bytes) and the platform-injected `SUPABASE_SECRET_KEYS` (new `sb_secret_` API key; nothing to copy), then
   deploy `failure-alert-dispatch` with gateway JWT verification disabled as
   configured in `supabase/config.toml`. `SUPABASE_URL` is platform-provided.
3. Set the relay secret `FAILURE_ALERT_DISPATCH_SECRET` to the same value. Keep
   the existing `OPS_ALERT_EMAIL` binding and `OPS_ALERT_TO` configuration.
4. Run `wrangler triggers deploy` for the relay cron. Complete the associated
   proxy/admin rollout before the end-to-end test.
5. Send a synthetic test alert and confirm its outbox row reaches `sent` and the
   email arrives. Review `unknown` deliveries manually; do not automatically
   retry an uncertain send.

The function accepts only authenticated POSTs to `/failure-alert-dispatch/claim`
and `/failure-alert-dispatch/finish` (under `/functions/v1` externally). Finish
accepts exactly `{id: positive safe integer, sent: boolean}`. Claim returns the
RPC JSON unchanged or `null`. Request bodies are limited to 1024 bytes. Logs
contain fixed codes only; database error details and payloads are never logged.
