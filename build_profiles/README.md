# Play and FOSS package boundary

The root manifest remains the Play development graph. Each generated profile
contains an app-root manifest and lockfile. Do not run pub inside these folders:
assets, overrides and package paths are relative to the app root after staging.

`platform_api` owns the SDK-free ports. Both implementation packages are named
`unbound_platform` and export the same facade: `platformDistribution`,
`platformDiagnostics`, `platformPurchases`, `platformEntitlements`,
`platformUpdates`, `platformGoogleAuth`, and `platformPush`. Import that facade
in app code. Implementations cannot import the app. Constructors do not start
SDKs. Pass the existing deployment profile's endpoint/client ids at startup;
do not introduce a second deployment configuration system.

Diagnostics accept fixed source codes and counts. Never put content, paths,
URLs, account ids, tokens, error messages or dynamic user strings into codes.
The OpenRouter HTTP breadcrumb interceptor is the migrated example. It uses
the existing Sentry consent owner's active session on Play. Remaining SDK
imports are pinned in `platform_vendor_import_test.dart` for lanes C/D/E.
FOSS reporting always stays off, including with an accidentally granted choice.
The common analytics/Supabase consent default still needs lane C's migration.

Purchases must be initialized for the current account. Results are store rights,
never permission to spend hosted resources. Google authorization checks the
expected provider account before and after its asynchronous SDK work. The host
still owns account departure and generation fences. Push exposes the existing
Firebase **Installation ID**, not a legacy FCM token; the host owns gateway
registration/revocation. FOSS uses the approved `unifiedpush: 6.2.0` connector.

## Offline tools

The static gate step `build_profiles` checks freshness, and the
`tool/release.dart` bump regenerates them.

After the normal, serialized Play dependency resolution, regenerate both
profiles from the resolved graph without another pub command:

```sh
python3 tool/build_flavor.py --generate
python3 tool/build_flavor.py
python3 tool/build_flavor.py --profile foss --destination build/flavors/foss
python3 tool/build_flavor.py --profile foss --check-stage build/flavors/foss
```

Generation prunes the resolved Play graph by reachability, preserving every
remaining package version, source, checksum and SDK constraint. It replaces only
the implementation package's dependency edges. No versions are solved or
downloaded. `profile.json` binds the root/adapter manifests, root lockfile,
generator and checker to the generated manifest and lockfile hashes. Any input
change needs regeneration and review. Later build qualification must also use
pub's enforced-lockfile mode in a clean, approved environment.

Staging never reuses generated output. It rejects existing destinations and
excludes `.dart_tool`, `build`, plugin metadata, native registrants, local SDK
paths and signing/Firebase credential files. It rejects source symlinks instead
of following them into another checkout. The marker binds the staged profile
and lockfile. `--check-stage` detects a changed lock, wrong package resolution
and forbidden FOSS plugin entries. Use a new directory to switch distributions.
This is a private build copy, not a public snapshot; public export still uses
`tool/oss_export.dart` and its separate content/privacy policy.

```sh
# Source templates only; this does not qualify an artifact.
python3 tool/check_foss_artifact.py --project build_profiles/foss --source-only
# After later call-site/native migration and an authorized clean build:
python3 tool/check_foss_artifact.py --project build/flavors/foss \
  --build-dir build/flavors/foss/build \
  --gradle-graph build/flavors/foss/build/reports/foss-runtime-dependencies.txt \
  --artifact build/flavors/foss/build/outputs/foss.apk
```

The Gradle input is a saved resolved `*RuntimeClasspath` dependency report,
not a source `build.gradle`. A build-directory check also requires the **app
module's** merged manifest and pre-R8 class/JAR/AAR evidence. Pass the Flutter
build directory (containing `app/`) or the app module's build directory itself.
The artifact scan opens all nested archives, every `classes*.dex`, binary/text
manifest, native library and asset. Guava, Tink, `googleapis` and
`googleapis_auth` remain allowed. Missing supplied evidence fails; checking one
layer does not prove the other layers passed.

DEX checks read `type_ids`, whose descriptors cover class definitions and
references from methods, fields, signatures and instructions, including types
defined outside the APK. Every forbidden SDK type remains a **FAIL**. A plain
string in `string_ids` is not a class reference: for example, UnifiedPush can
probe the package name `com.google.android.gms` without shipping or linking
Play Services. Forbidden-namespace strings that are not type descriptors in
`type_ids` produce a separate **WARN** with each exact string (JSON escaped).
Even a descriptor-shaped string only warns unless it is actually in the type
table. Malformed or unsupported DEX evidence fails instead of being skipped.

Manifest failures come from the final APK manifest and the app module's
merged/packaged manifests. Forbidden components, permissions and meta-data in
those manifests still **FAIL**. Third-party library intermediate manifests,
including manifests inside pre-R8 lint AARs, are merge inputs rather than
shipped declarations: the app can remove optional services during the merge.
Their manifests are therefore not shipment evidence. Their class/JAR/native
payloads are still scanned, and an APK manifest is always scanned. Archives
are inspected by member, never by searching their raw compressed/container
bytes, which could otherwise count an uncompressed library manifest twice.

Python contracts run with `cd tool && python3 -m unittest test_build_flavor
test_check_foss_artifact`. The Dart tooling test runs those same tests in the
existing self-hosted gate. No hosted CI or build invocation is added.

## Android distribution selection

Android has `distribution` (`play`, `foss`) before the existing `backend`
dimension. Gradle variants are now `playPublicRelease` and
`playInternalStagingDebug`. The default build/release commands still select Play,
retain release signing checks and Sentry uploads, and archive the same filenames.
`tool/build_android.dart` copies the newly named Play outputs to the existing
`app-public-*.apk` and `bundle/publicRelease/app-public-release.aab` paths before
archiving. Native symbols and R8 maps come from `playPublicRelease`.
The compiler-only `verifyPublicReleaseNativeCompile` entry point stays stable.

Firebase registration and reception, Google Identity and the Google Services
build plugin belong to Play. Shared signal queues, taps, notification channels,
workers and privacy fences remain in `main`. FOSS keeps the same native channel
names and returns unavailable for Google auth. Its push port uses the approved
`unifiedpush: 6.2.0` native connector. The old installation-id method remains
unsupported in FOSS; endpoints never enter the FCM namespace. Reception stays
native and queues the shared preview worker without starting Flutter.

Build FOSS only from a fresh isolated FOSS stage with its own reviewed package
resolution. Native validation reuses `--check-stage`; it also checks that
`unbound_platform` resolves inside that stage to `packages/platform_foss`.
The root Play graph cannot build a FOSS variant. Do not copy Play plugin metadata
or registrants into a FOSS stage, or run pub in parallel lanes.

FOSS uses the same checked public deployment profile as Play, including the
existing Hermes off/production selection. The selected SDK-free implementation
owns capability policy; backend values cannot reintroduce a removed native SDK.
Staging, debug/profile builds, AABs, Play signing overrides, Firebase files and
Sentry upload configuration are refused. No second backend schema is introduced.

```sh
# Inside an already resolved, clean FOSS stage; signing happens outside this tool.
dart run tool/build_android.dart --distribution=foss --release --apk-only --external-signing
# Same route through the release entry point; no version bump or publication.
dart run tool/release.dart --distribution=foss --targets=android --external-signing --no-bump
```

FOSS requires the explicit `--external-signing` acknowledgement and emits an
**unsigned** APK, without obfuscation or symbol uploads. It never uses a debug
keystore or a missing-key fallback. The raw Flutter output is
`build/app/outputs/flutter-apk/app-fosspublic-release.apk`; its archive is
`releases/foss/v<version>/android/UnboundChat-<version>+<build>-foss-unsigned.apk`.
Direct Gradle APK builds require `-PunboundExternalSigning=true` too.
FOSS publishing is intentionally outside the Play release pipeline.

Native linkage, a resolved runtime report, merged manifests, pre-R8 inputs and
the exact APK must all pass the checker before claiming an SDK-free artifact.
Source tests alone do not qualify a FOSS build, runtime behavior or F-Droid
native provenance. The SQLCipher hook remains unchanged.

## Approved FOSS-only dependency resolution

Only `packages/platform_foss/pubspec.yaml` owns `unifiedpush: 6.2.0`.
After its one approved online resolution in a clean stage, import the exact
lock with `python3 tool/build_flavor.py --adopt-foss-stage <stage>`.
This checks shared pins against Play, rejects forbidden packages, and records
only the approved dependency closure in `foss/resolution.json`. Generation then
reproduces the resolved FOSS lock byte for byte. Do not edit profile hashes by
hand. Run `python3 tool/build_flavor.py` after importing. Future staging uses
this reviewed lock; it does not resolve again.
