> **UnboundChat vendored patch:** Upstream version 1.1.3, pub.dev archive
> SHA-256 `62557c15a5c2db5d195cb3892aab74fcaec266d7b86d59a6f0027abd672cddba`.
> Local patches are tracked in [PATCHES.md](PATCHES.md).
> The original Java patch: `InAppWebViewManager.dispose()` skips the `null` value
> that `disposeKeepAlive()` leaves under a disposed keep-alive id. Without it,
> a `MainActivity.onDestroy` after the agent browser's live view was disposed
> crashes the app with a `NullPointerException` reading
> `FlutterWebView.keepAliveId` (phone finding B30, 1.5.154). The desktop live
> hardening also prevents sensitive bridge logging and bounds native bridge
> admission before queueing. Dependency declarations and version are unchanged.
> Upstream fixed the disposal loop in 1.2.0-beta.3. Remove this override only
> when a compatible stable release covers every patch in the registry.
> Upstream LICENSE is retained; the example app is omitted.

# flutter\_inappwebview\_android

The Android WebView implementation of [`flutter_inappwebview`](https://pub.dev/packages/flutter_inappwebview).

## Usage

This package is [endorsed](https://flutter.dev/docs/development/packages-and-plugins/developing-packages#endorsed-federated-plugin),
which means you can simply use `flutter_inappwebview`
normally. This package will be automatically included in your app when you do,
so you do not need to add it to your `pubspec.yaml`.

However, if you `import` this package to use any of its APIs directly, you
should add it to your `pubspec.yaml` as usual.