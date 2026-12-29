# Dependency pin owners

This file is a checked-in tooling input. Keep it here.
Run `dart run tool/check_dependency_pins.dart` after changing a
pin, override, toolchain pin or direct vendor package.

Each entry records the current source plus a review owner and an exit condition.
UnboundChat maintainer means repository review responsibility,
not a promise from an upstream author. This is coverage, not an advisory audit or
a vendor integrity check. Source evidence is the root pubspec comments, the
five shipped npm workspace manifests and the vendor READMEs. Original entries record source obligations; entries with explicit upstream links record separately verified facts. The checker covers admin, website, relay, connector and linux/browser. Connector currently declares only semver ranges (`@types/bun: ^1.4.3`, `typescript: 5`), so it adds no exact-pin obligations. claude_design/package.json is explicitly excluded because it is a static design/token lab; direct third_party manifests have their separate vendor inventory. A tracked-manifest contract rejects unregistered first-party workspaces.

Keys are source paths followed by JSON Pointer sections and package names.
In pointer segments, `~1` means `/` and `~0` means `~`; nested override parents
remain in the key. Direct vendor keys are directory paths. Their source records
manifest name, package name and version, not a hash of patched files.
Map specs are compared with sorted keys, so indentation does not matter.

For npm, exact versions include `=1.2.3`, `= 1.2.3`, `v1.2.3` and
prerelease/build suffixes. Ranges, tags and `workspace:` selectors are not
exact release pins. Git and URL specs need owners, as do `file:` and `link:`
sources; these are source obligations rather than exact version pins.
Every override leaf needs review even when it uses a range or tag.

Update the entry after reviewing a changed spec. Remove an entry only when its
source obligation is gone. Removing an override means testing that the parent
resolves an acceptable version without it. Replacing a release pin means testing
the reviewed upgrade. Relay currently has typecheck/tests and a production bundle
dry-run, but no lint or build script; its entries use those existing checks.

```yaml
- key: pubspec.yaml#/dependencies/platform_api
  spec:
    path: packages/platform_api
  owner: UnboundChat maintainer
  rationale: App-owned SDK-free ports shared by the Play and FOSS package graphs.
  removal: Retain while distribution adapters share these ports; replace only with
    an equally isolated boundary that passes both graph and architecture contracts.
- key: pubspec.yaml#/dependencies/unbound_platform
  spec:
    path: packages/platform_play
  owner: UnboundChat maintainer
  rationale: The development root selects Play; isolated FOSS stages select the
    same facade from packages/platform_foss before package resolution.
  removal: Replace only when reviewed build selection preserves separate native
    dependency graphs and default Play behavior, with clean artifact checks.
- key: pubspec.yaml#/dependencies/connectivity_plus
  spec: 7.0.0
  owner: UnboundChat maintainer
  rationale: 'Apple toolchain hold: pubspec notes that 7.1+ uses Apple 26-only NWPath APIs.'
  removal: Replace the pin after release builders use Xcode 26.1.1 or later and the candidate
    passes iOS/macOS builds, connectivity tests and analysis.
- key: pubspec.yaml#/dependencies/device_info_plus
  spec: '>=12.3.0 <12.4.0'
  owner: UnboundChat maintainer
  rationale: 'Apple toolchain hold: pubspec keeps release builds on the 12.3 line because
    12.4+ requires Xcode 26.1.1.'
  removal: Drop the range after release builders use Xcode 26.1.1 or later and the candidate
    passes iOS/macOS builds, device-info tests and analysis.
- key: pubspec.yaml#/dev_dependencies/analyzer
  spec: '>=10.0.0 <13.0.0'
  owner: UnboundChat maintainer
  rationale: Explicit analyzer range used by architecture tests and the code-generation toolchain;
    no upstream blocker status is asserted.
  removal: Drop the restriction only after candidate constraints pass build_runner generation
    with reviewed generated output, Flutter analysis, architecture tests and relevant generator/database
    tests together with drift_dev.
- key: pubspec.yaml#/dev_dependencies/drift_dev
  spec: 2.34.0
  owner: UnboundChat maintainer
  rationale: Exact code-generator pin alongside the analyzer restriction; this records the
    current hold without claiming that a newer release is incompatible.
  removal: Replace the pin only after candidate drift_dev/analyzer constraints pass build_runner
    generation with reviewed generated output, Flutter analysis and relevant generator/database
    and architecture tests.
- key: pubspec.yaml#/dependency_overrides/device_info_plus
  spec: '>=12.3.0 <12.4.0'
  owner: UnboundChat maintainer
  rationale: 'Parent constraint hold: pubspec says super_clipboard -> super_native_extensions
    requires device_info_plus <12, while the app needs the 12.3 line.'
  removal: Remove this override when super_clipboard/super_native_extensions accepts a tested
    device_info_plus version compatible with the app constraint and clipboard/device-info
    tests and platform builds pass without it. Retain the separate Apple range until Xcode
    26.1.1 is available.
- key: pubspec.yaml#/dependency_overrides/irondash_engine_context
  spec:
    git:
      url: https://github.com/Sabbar-Engineering/irondash
      ref: 3c8667f62ab0643361f4d9b393ab2b6229d28801
      path: engine_context/dart
  owner: UnboundChat maintainer
  rationale: External git fork supplies the Android 15+ 16 KB page-alignment fix. Pubspec
    cites irondash issue 75 and PR 77; their current upstream status has not been checked.
  removal: Remove the git override after verifying that the upstream release includes the
    PR 77 page-alignment fix, the parent resolves that release without the override, and Android
    15+ 16 KB builds and clipboard tests pass.
- key: pubspec.yaml#/dependency_overrides/phosphor_flutter
  spec:
    path: third_party/phosphor_flutter
  owner: UnboundChat maintainer
  rationale: Local patch replaces IconData subclasses with typedefs and plain constants, retaining
    style dispatch, font metadata and flattened duotone mappings; see third_party/phosphor_flutter/README.md.
  removal: Remove the path override and vendor directory after an upstream release supports
    final IconData, preserves style/font and duotone rendering, and passes the vendored package
    tests, app analysis and icon rendering tests without the patch.
- key: pubspec.yaml#/dependency_overrides/lucide_icons
  spec:
    path: third_party/lucide_icons
  owner: UnboundChat maintainer
  rationale: Local patch replaces IconData subclasses with typedefs and plain constants while
    retaining codepoints and Lucide font metadata; see third_party/lucide_icons/README.md.
  removal: Remove the path override and vendor directory after an upstream release supports
    final IconData, preserves codepoints and font metadata, and passes the vendored package
    tests, app analysis and icon rendering tests without the patch.
- key: pubspec.yaml#/dependency_overrides/scrollable_positioned_list
  spec:
    path: third_party/scrollable_positioned_list
  owner: UnboundChat maintainer
  rationale: Local Flutter 3.44 viewport patch replaces the fixed 10-cycle correction cap,
    updates viewport dimensions per layout, and guards finite/zero extents; see third_party/scrollable_positioned_list/README.md.
  removal: Remove the path override and vendor directory after upstream ships equivalent per-child
    layout-budget, per-layout dimension and finite/zero-extent fixes, and the unpatched release
    passes package tests, app analysis and chat scrolling/release-paint tests.
- key: pubspec.yaml#/dependency_overrides/flutter_local_notifications_linux
  spec:
    path: third_party/flutter_local_notifications_linux
  owner: UnboundChat maintainer
  rationale: Same upstream 8.0.0 runtime with retry-safe initialization (initialized only after the
    cache loads and the D-Bus client is built) and an atomic, corruption-tolerant notification cache
    write; each change is marked 'UnboundChat patch'.
  removal: Remove the path override and vendor directory after upstream ships retry-safe
    initialization and an atomic cache write, and the unpatched release passes the package tests
    and the agent run notification initialization tests.
- key: pubspec.yaml#/dependency_overrides/flutter_inappwebview_android
  spec:
    path: third_party/flutter_inappwebview_android
  owner: UnboundChat maintainer
  rationale: Same upstream 1.1.3 runtime with a null check in the Android InAppWebViewManager.dispose()
    loop, so an activity destroy after keep-alive disposal cannot crash (phone finding B30); see
    third_party/flutter_inappwebview_android/README.md.
  removal: Remove the path override and vendor directory after a stable upstream release carries the
    1.2.0-beta.3 dispose() null check, and the unpatched release passes the vendored package tests,
    app analysis and an Android agent-browser live-view then activity-destroy device check.
- key: pubspec.yaml#/dependency_overrides/shared_preferences_foundation
  spec:
    path: third_party/shared_preferences_foundation
  owner: UnboundChat maintainer
  rationale: Same upstream 2.5.6 runtime with the Apple privacy manifest corrected to declare
    the app-only UserDefaults reason CA92.1 beside 1C8F.1; see third_party/shared_preferences_foundation/README.md.
  removal: Remove the path override and vendor directory after an upstream release declares the
    app-only and App Group UserDefaults reasons, and the unpatched release passes the vendored
    package tests, app analysis and the Apple privacy manifest tooling tests.
- key: pubspec.yaml#/dependencies/pdfrx
  spec: 2.4.8
  owner: UnboundChat maintainer
  rationale: Flutter toolchain hold. 2.4.8 is the newest pdfrx release for Flutter 3.44;
    2.5+ needs Flutter >=3.47 (2.6+ also Dart ^3.13). It replaces
    printing for the PDF preview.
  removal: Move to the newest pdfrx with the Flutter >=3.47 upgrade, after its PDFium hook
    pinning (upstream PR 810) is compared with third_party/pdfium_dart and the real-engine
    preview, export and native probe tests pass.
- key: pubspec.yaml#/dependency_overrides/pdfium_dart
  spec:
    path: third_party/pdfium_dart
  owner: UnboundChat maintainer
  rationale: Same upstream 0.2.5 bindings with a build hook that pins every PDFium chromium/7811
    archive and extracted library by SHA-256, re-verifies the cache, bounds the download and
    prefers an archive_directory user-define; see third_party/pdfium_dart/PATCHES.md.
  removal: Remove the path override and vendor directory after a pdfrx release we can use ships
    equivalent fail-closed pinning and an offline archive option, and the unpatched release
    passes the hook tests, a network-blocked build and the real-engine preview tests.
- key: pubspec.yaml#/dependency_overrides/pdfrx_engine
  spec:
    path: third_party/pdfrx_engine
  owner: UnboundChat maintainer
  rationale: Same upstream 0.4.7 engine with a failed open that releases its native copy or file
    access (missing await), a page PDFium cannot load measured as that page's own failure, a
    Pdfrx.maxPageCount refusal before any page object is built, and the load error read on the
    loading thread so Windows can tell a damaged file from a locked one; see
    third_party/pdfrx_engine/PATCHES.md.
  removal: Remove the path override and vendor directory after a pdfrx release we can use ships
    equivalent fixes, and the unpatched release passes the vendored patch tests and the
    real-engine preview tests.
- key: admin/package.json#/dependencies/next
  spec: 16.2.11
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in admin/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes admin lint, typecheck, tests and
    production build.
- key: admin/package.json#/dependencies/react
  spec: 19.2.7
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in admin/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes admin lint, typecheck, tests and
    production build.
- key: admin/package.json#/dependencies/react-dom
  spec: 19.2.7
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in admin/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes admin lint, typecheck, tests and
    production build.
- key: admin/package.json#/devDependencies/@types~1react
  spec: 19.2.17
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in admin/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes admin lint, typecheck, tests and
    production build.
- key: admin/package.json#/devDependencies/@types~1react-dom
  spec: 19.2.3
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in admin/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes admin lint, typecheck, tests and
    production build.
- key: admin/package.json#/devDependencies/eslint
  spec: 9.39.5
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in admin/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes admin lint, typecheck, tests and
    production build.
- key: admin/package.json#/devDependencies/eslint-config-next
  spec: 16.2.11
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in admin/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes admin lint, typecheck, tests and
    production build.
- key: admin/package.json#/devDependencies/postcss
  spec: 8.5.25
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in admin/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes admin lint, typecheck, tests and
    production build.
- key: admin/package.json#/overrides/js-yaml
  spec: 4.3.1
  owner: UnboundChat maintainer
  rationale: Explicit transitive override in admin/package.json; no advisory or upstream fix
    status is claimed.
  removal: Remove the override when the parent dependency resolves a reviewed acceptable version
    without it and admin lint, typecheck, tests and production build pass.
- key: admin/package.json#/overrides/nanoid
  spec: 3.3.18
  owner: UnboundChat maintainer
  rationale: Explicit transitive override in admin/package.json; no advisory or upstream fix
    status is claimed.
  removal: Remove the override when the parent dependency resolves a reviewed acceptable version
    without it and admin lint, typecheck, tests and production build pass.
- key: admin/package.json#/overrides/postcss
  spec: 8.5.25
  owner: UnboundChat maintainer
  rationale: Explicit transitive override in admin/package.json; no advisory or upstream fix
    status is claimed.
  removal: Remove the override when the parent dependency resolves a reviewed acceptable version
    without it and admin lint, typecheck, tests and production build pass.
- key: admin/package.json#/overrides/sharp
  spec: 0.35.3
  owner: UnboundChat maintainer
  rationale: Explicit transitive override in admin/package.json; no advisory or upstream fix
    status is claimed.
  removal: Remove the override when the parent dependency resolves a reviewed acceptable version
    without it and admin lint, typecheck, tests and production build pass.
- key: admin/package.json#/overrides/browserslist
  spec: 4.28.9
  owner: UnboundChat maintainer
  rationale: Explicit transitive override in admin/package.json; no advisory or upstream fix
    status is claimed.
  removal: Remove the override when the parent dependency resolves a reviewed acceptable version
    without it and admin lint, typecheck, tests and production build pass.
- key: admin/package.json#/packageManager
  spec: bun@1.3.14
  owner: UnboundChat maintainer
  rationale: Pinned Bun toolchain for reproducible dependency resolution and release checks.
  removal: Replace the Bun pin after the candidate runs admin installs reproducibly with a
    reviewed lockfile and passes lint, typecheck, tests and production build.
- key: website/package.json#/dependencies/next
  spec: 16.2.11
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/dependencies/react
  spec: 19.2.8
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/dependencies/react-dom
  spec: 19.2.8
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/devDependencies/@types~1react
  spec: 19.2.7
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/devDependencies/@types~1react-dom
  spec: 19.2.3
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/devDependencies/autoprefixer
  spec: 10.5.4
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/devDependencies/eslint
  spec: 9.39.5
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/devDependencies/eslint-config-next
  spec: 16.2.11
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/devDependencies/postcss
  spec: 8.5.25
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/devDependencies/tailwindcss
  spec: 3.4.19
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/devDependencies/typescript
  spec: 5.7.3
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/devDependencies/wrangler
  spec: 4.127.1
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in website/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes website lint, typecheck, tests
    and production build.
- key: website/package.json#/overrides/js-yaml
  spec: 4.3.1
  owner: UnboundChat maintainer
  rationale: Explicit transitive override in website/package.json; no advisory or upstream
    fix status is claimed.
  removal: Remove the override when the parent dependency resolves a reviewed acceptable version
    without it and website lint, typecheck, tests and production build pass.
- key: website/package.json#/overrides/nanoid
  spec: 3.3.18
  owner: UnboundChat maintainer
  rationale: Explicit transitive override in website/package.json; no advisory or upstream
    fix status is claimed.
  removal: Remove the override when the parent dependency resolves a reviewed acceptable version
    without it and website lint, typecheck, tests and production build pass.
- key: website/package.json#/overrides/postcss
  spec: 8.5.25
  owner: UnboundChat maintainer
  rationale: Explicit transitive override in website/package.json; no advisory or upstream
    fix status is claimed.
  removal: Remove the override when the parent dependency resolves a reviewed acceptable version
    without it and website lint, typecheck, tests and production build pass.
- key: website/package.json#/overrides/sharp
  spec: 0.35.3
  owner: UnboundChat maintainer
  rationale: Explicit transitive override in website/package.json; no advisory or upstream
    fix status is claimed.
  removal: Remove the override when the parent dependency resolves a reviewed acceptable version
    without it and website lint, typecheck, tests and production build pass.
- key: website/package.json#/packageManager
  spec: bun@1.3.14
  owner: UnboundChat maintainer
  rationale: Pinned Bun toolchain for reproducible dependency resolution and release checks.
  removal: Replace the Bun pin after the candidate runs website installs reproducibly with
    a reviewed lockfile and passes lint, typecheck, tests and production build.
- key: linux/browser/package.json#/dependencies/playwright-core
  spec: 1.63.0
  owner: UnboundChat maintainer
  rationale: The packaged Linux browser helper must agree with the reviewed Chromium revision, native pipe protocol and sandbox checks in tool/linux/prepare_browser.py; an unconstrained library upgrade can invalidate that artifact contract.
  removal: Replace only with a reviewed matching Playwright and Chromium pin upgrade that passes native browser protocol, sandbox and Linux packaging checks.
- key: relay/package.json#/devDependencies/@cloudflare~1vitest-plugin
  spec: 1.1.2
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in relay/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes relay typecheck and tests plus
    the production bundle dry-run (wrangler deploy --dry-run); run lint too if a lint task
    is introduced.
- key: relay/package.json#/devDependencies/@types~1node
  spec: 22.20.1
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in relay/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes relay typecheck and tests plus
    the production bundle dry-run (wrangler deploy --dry-run); run lint too if a lint task
    is introduced.
- key: relay/package.json#/devDependencies/typescript
  spec: 5.7.3
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in relay/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes relay typecheck and tests plus
    the production bundle dry-run (wrangler deploy --dry-run); run lint too if a lint task
    is introduced.
- key: relay/package.json#/devDependencies/vitest
  spec: 4.1.11
  owner: UnboundChat maintainer
  rationale: Reproducible release pin in relay/package.json; no separate exception is recorded.
  removal: Replace the pin after a reviewed upgrade passes relay typecheck and tests plus
    the production bundle dry-run (wrangler deploy --dry-run); run lint too if a lint task
    is introduced.
- key: relay/package.json#/devDependencies/wrangler
  spec: 4.129.1
  owner: UnboundChat maintainer
  rationale: First release containing workers-sdk PR15252, which fixes the idle dev-proxy
    connection failure and empty fatal HTTP500 observed by the real stock Hermes test.
    Verified release https://github.com/cloudflare/workers-sdk/releases/tag/wrangler%404.129.1.
  removal: Replace the pin after a reviewed upgrade passes relay typecheck and tests plus
    the production bundle dry-run (wrangler deploy --dry-run); run lint too if a lint task
    is introduced.
- key: relay/package.json#/packageManager
  spec: bun@1.3.14
  owner: UnboundChat maintainer
  rationale: Pinned Bun toolchain for reproducible dependency resolution and release checks.
  removal: Replace the Bun pin after the candidate runs relay installs reproducibly with a
    reviewed lockfile and passes typecheck, tests and the production bundle dry-run; run lint
    too if a lint task is introduced.
- key: third_party/novnc
  spec:
    package.json:
      name: '@novnc/novnc'
      version: 1.7.0
  owner: UnboundChat maintainer
  rationale: Local desktop renderer, matching stock Hermes. Unmodified
    noVNC core and imported pako sources are pinned by third_party/novnc/SHA256SUMS.json.
    A minimal manifest identifies source only; no npm dependency resolution is used.
  removal: Replace only after explicit upgrade approval, source and licence review,
    desktop_stream_v1 vectors, viewer asset tests and physical WebView qualification.
- key: third_party/lucide_icons
  spec:
    pubspec.yaml:
      name: lucide_icons
      version: 0.257.0
  owner: UnboundChat maintainer
  rationale: Local patch replaces IconData subclasses with typedefs and plain constants while
    retaining codepoints and Lucide font metadata; see third_party/lucide_icons/README.md.
  removal: Remove the path override and vendor directory after an upstream release supports
    final IconData, preserves codepoints and font metadata, and passes the vendored package
    tests, app analysis and icon rendering tests without the patch.
- key: third_party/phosphor_flutter
  spec:
    pubspec.yaml:
      name: phosphor_flutter
      version: 2.1.0
  owner: UnboundChat maintainer
  rationale: Local patch replaces IconData subclasses with typedefs and plain constants, retaining
    style dispatch, font metadata and flattened duotone mappings; see third_party/phosphor_flutter/README.md.
  removal: Remove the path override and vendor directory after an upstream release supports
    final IconData, preserves style/font and duotone rendering, and passes the vendored package
    tests, app analysis and icon rendering tests without the patch.
- key: third_party/scrollable_positioned_list
  spec:
    pubspec.yaml:
      name: scrollable_positioned_list
      version: 0.3.8
  owner: UnboundChat maintainer
  rationale: Local Flutter 3.44 viewport patch replaces the fixed 10-cycle correction cap,
    updates viewport dimensions per layout, and guards finite/zero extents; see third_party/scrollable_positioned_list/README.md.
  removal: Remove the path override and vendor directory after upstream ships equivalent per-child
    layout-budget, per-layout dimension and finite/zero-extent fixes, and the unpatched release
    passes package tests, app analysis and chat scrolling/release-paint tests.
- key: third_party/flutter_local_notifications_linux
  spec:
    pubspec.yaml:
      name: flutter_local_notifications_linux
      version: 8.0.0
  owner: UnboundChat maintainer
  rationale: Same upstream 8.0.0 runtime with retry-safe initialization (initialized only after the
    cache loads and the D-Bus client is built) and an atomic, corruption-tolerant notification cache
    write; each change is marked 'UnboundChat patch'.
  removal: Remove the path override and vendor directory after upstream ships retry-safe
    initialization and an atomic cache write, and the unpatched release passes the package tests
    and the agent run notification initialization tests.
- key: third_party/flutter_inappwebview_android
  spec:
    pubspec.yaml:
      name: flutter_inappwebview_android
      version: 1.1.3
  owner: UnboundChat maintainer
  rationale: Same upstream 1.1.3 runtime with a null check in the Android InAppWebViewManager.dispose()
    loop, so an activity destroy after keep-alive disposal cannot crash (phone finding B30); see
    third_party/flutter_inappwebview_android/README.md.
  removal: Remove the path override and vendor directory after a stable upstream release carries the
    1.2.0-beta.3 dispose() null check, and the unpatched release passes the vendored package tests,
    app analysis and an Android agent-browser live-view then activity-destroy device check.
- key: third_party/pdfium_dart
  spec:
    pubspec.yaml:
      name: pdfium_dart
      version: 0.2.5
  owner: UnboundChat maintainer
  rationale: Same upstream 0.2.5 bindings with a build hook that pins every PDFium chromium/7811
    archive and extracted library by SHA-256, re-verifies the cache, bounds the download and
    prefers an archive_directory user-define; see third_party/pdfium_dart/PATCHES.md.
  removal: Remove the path override and vendor directory after a pdfrx release we can use ships
    equivalent fail-closed pinning and an offline archive option, and the unpatched release
    passes the hook tests, a network-blocked build and the real-engine preview tests.
- key: third_party/pdfrx_engine
  spec:
    pubspec.yaml:
      name: pdfrx_engine
      version: 0.4.7
  owner: UnboundChat maintainer
  rationale: Same upstream 0.4.7 engine with a failed open that releases its native copy or file
    access (missing await), a page PDFium cannot load measured as that page's own failure, a
    Pdfrx.maxPageCount refusal before any page object is built, and the load error read on the
    loading thread so Windows can tell a damaged file from a locked one; see
    third_party/pdfrx_engine/PATCHES.md.
  removal: Remove the path override and vendor directory after a pdfrx release we can use ships
    equivalent fixes, and the unpatched release passes the vendored patch tests and the
    real-engine preview tests.
- key: third_party/shared_preferences_foundation
  spec:
    pubspec.yaml:
      name: shared_preferences_foundation
      version: 2.5.6
  owner: UnboundChat maintainer
  rationale: Same upstream 2.5.6 runtime with the Apple privacy manifest corrected to declare
    the app-only UserDefaults reason CA92.1 beside 1C8F.1; see third_party/shared_preferences_foundation/README.md.
  removal: Remove the path override and vendor directory after an upstream release declares the
    app-only and App Group UserDefaults reasons, and the unpatched release passes the vendored
    package tests, app analysis and the Apple privacy manifest tooling tests.
```
