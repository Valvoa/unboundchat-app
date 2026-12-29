# sync-subscription

Called by the native Flutter app
(`lib/services/subscription/revenuecat_service.dart` and
`subscription_sync_service.dart`). No browser caller needs CORS, so responses
carry no CORS headers; no-Origin requests and the existing OPTIONS status remain
unchanged.

The repository has no root `web/` Flutter app; the gate's `web` unit runs
`admin/test/browser/run-regressions.mjs`, not a Flutter web build.
