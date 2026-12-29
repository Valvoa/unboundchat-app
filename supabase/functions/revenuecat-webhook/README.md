# revenuecat-webhook

RevenueCat calls this server-to-server webhook; responses carry no CORS headers.
Bearer and signature authentication, no-Origin requests, and the existing
OPTIONS status remain unchanged.

The repository has no root `web/` Flutter app; the gate's `web` unit runs
`admin/test/browser/run-regressions.mjs`, not a Flutter web build.
