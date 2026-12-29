> **UnboundChat vendored manifest correction:** Upstream version 2.5.6,
> pub.dev archive SHA-256
> `4e7eaffc2b17ba398759f1151415869a34771ba11ebbccd1b0145472a619a64f`.
> Runtime Dart/Swift code, APIs, dependency declarations and version are unchanged.
> The bundled privacy manifest adds `CA92.1` for the legacy plugin's
> `UserDefaults.standard` access and retains `1C8F.1` for supported App Group
> suites. Both CocoaPods and Swift Package Manager include this same resource.
> Apple's [required-reason definitions](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype)
> distinguish app-only preferences from App Group preferences.
> Remove this override when an upstream release includes equivalent declarations,
> after verifying its API compatibility and both Apple archive manifests.
> Upstream LICENSE/AUTHORS and generator sources are retained; the example app
> is omitted. No generated Pods or global pub-cache files are patched.

# shared\_preferences\_foundation

The iOS and macOS implementation of [`shared_preferences`][1].

## Usage

This package is [endorsed][2], which means you can simply use `shared_preferences`
normally. This package will be automatically included in your app when you do,
so you do not need to add it to your `pubspec.yaml`.

However, if you `import` this package to use any of its APIs directly, you
should add it to your `pubspec.yaml` as usual.

[1]: https://pub.dev/packages/shared_preferences
[2]: https://flutter.dev/to/endorsed-federated-plugin
