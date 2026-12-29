# free-tier-proxy

The native Flutter app calls this proxy
(`lib/services/free_tier/free_tier_service.dart` and
`lib/services/api/openrouter/openrouter_client.dart`). Preserve the existing
exact browser allowlist (`https://unboundchat.net`,
`https://www.unboundchat.net`) for compatibility, although no current
admin/website caller was found. Only those origins receive
Access-Control-Allow-Origin, including on OPTIONS and errors; no-Origin native
requests still work without a wildcard. Vary: Origin remains on responses.

The repository has no root `web/` Flutter app; the gate's `web` unit runs
`admin/test/browser/run-regressions.mjs`, not a Flutter web build.
