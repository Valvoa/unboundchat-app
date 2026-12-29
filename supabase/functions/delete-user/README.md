# delete-user

Called by the native Flutter app (`lib/services/sync/sync_auth_service.dart`),
the admin server route (`admin/app/api/users/delete/route.ts`), and the
service-only deletion scheduler. No browser caller needs CORS, so responses
carry no CORS headers; no-Origin requests and the existing OPTIONS status remain
unchanged.

The repository has no root `web/` Flutter app; the gate's `web` unit runs
`admin/test/browser/run-regressions.mjs`, not a Flutter web build.
