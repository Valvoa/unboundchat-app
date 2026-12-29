# Local patch registry

Base: pub.dev `flutter_inappwebview_android` 1.1.3. Archive SHA-256:
`62557c15a5c2db5d195cb3892aab74fcaec266d7b86d59a6f0027abd672cddba`.
Retain the upstream license, version and dependencies.

## Keep-alive disposal

- File: `android/src/main/java/com/pichillilorenzo/flutter_inappwebview_android/webview/InAppWebViewManager.java`.
- Skip the null map entry left by `disposeKeepAlive`, avoiding the B30 crash.
- Test: `test/flutter_inappwebview_android_test.dart`.
- Remove when a compatible stable upstream release carries the null guard.

## Desktop bridge privacy and admission

- Files: `lib/src/in_app_webview/in_app_webview_controller.dart` and
  `android/src/main/java/com/pichillilorenzo/flutter_inappwebview_android/webview/JavaScriptBridgeInterface.java`.
- Never format `desktopRfb` or `desktopStatus` arguments for plugin logs,
  even if another caller enables debug logging. Replace callback exception
  text and malformed JSON errors with fixed codes before platform error logging,
  in both Dart and Java.
- At native entry, before posting or JSON parsing: allow at most 8 outstanding
  calls per view; cap desktop argument JSON at 87,388 UTF-16 code units
  (65,536 RFB bytes in base64, plus JSON framing), other handlers at 1,048,576;
  cap handler names at 256 and require numeric call IDs of at most 32 chars.
  All handlers and `_hideContextMenu` share the call budget, so alternate names
  or the second JS entrypoint cannot bypass it.
- A slot stays reserved through the Dart callback. Disposal, rejected posting,
  synchronous branches and callback errors return the slot once.
- Rejections carry fixed event/error codes and error type only. Each reason
  emits once per view to bound diagnostic traffic during a flood. The desktop
  widget turns the native diagnostic into an exported app log and retires the
  affected surface. It disables all plugin debug logging before creating any
  platform view, including Apple views. It never exports page console text.
- Tests: `test/desktop_bridge_test.dart` exercises real Dart dispatch with
  logging enabled and callback failures; `test/native_bridge_test.py` compiles
  the real Java entrypoint with small Android ports and tests oversized input,
  floods, outstanding callbacks, double completion, invalid IDs, disposal and
  failed queue posting. No Android SDK download or device is used.
- Remove only when the resolved upstream version has equivalent pre-queue
  admission, callback lifetime accounting and payload-log protection, with
  these regressions passing. Do not remove just because release logging is off.

## Verification

From the repository root: `dart run tool/check_vendored_packages.dart`.
This runs each vendored package's analysis and tests. The native bridge test
needs the already-installed Python 3 and JDK (`javac`, `java`). Run offline on
this lane; no dependency/version/lockfile updates are part of these patches.
