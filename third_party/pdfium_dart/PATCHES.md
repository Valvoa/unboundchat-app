# Local patch registry

Base: pub.dev `pdfium_dart` 0.2.5 (the version pdfrx 2.4.8 resolves).
Archive SHA-256:
`86e95c66b09f3245b95c4924f2edce8d4f7c9786876e5c5ee8e36b104a94bbb0`.
Retain the upstream license, version, bindings and library loader.
Every changed line carries `UnboundChat patch (pdfium_dart)`.

## Pinned, fail-closed PDFium build hook

- File: `hook/build.dart`.
- Upstream downloads `pdfium-<platform>-<arch>.tgz` from
  bblanchon/pdfium-binaries `chromium/7811` with one unchecked GET, and
  reuses any file already in the hook cache.
- Now the archive and the library extracted from it must both match the
  SHA-256 pins in `pdfiumArchiveSha256` and `pdfiumLibrarySha256`, for
  android-arm, android-arm64, android-x64, linux-x64, win-x64, mac-arm64 and
  mac-x64. Any other target is refused. The archive pins are the digests
  GitHub publishes for the release assets; the library pins were produced by
  `tool/fetch_pinned_archives.dart` from those verified archives and
  cross-checked with `tar -xzOf … | sha256sum`.
- A cached library is re-hashed on every hook run and discarded on mismatch.
  The hook declares the cached library (and any local archive) as build
  dependencies, so a changed file re-runs the hook instead of being skipped.
- The library is written to `<name>.partial` and renamed, never in place.
  On the run that writes it, the hooks runner logs "File modified during
  build. Build must be rerun." once: expected, because the file is now a
  declared dependency. The build succeeds and the next one re-verifies it.
- Download: three attempts, two minutes each, a 2 s / 4 s pause between
  them, 64 MiB response cap. The client is closed after every attempt.
- Local archives: `hooks: user_defines: pdfium_dart: archive_directory:
  <dir>` in the app `pubspec.yaml` (relative paths resolve against that
  file). An archive there named like the release asset is used before any
  download and must still match its pin; a mismatch fails the build and does
  not fall back to the network. A missing archive falls back to the
  (pinned) download. Fill a directory with
  `dart run tool/fetch_pinned_archives.dart <dir>` from this package.
- Test: `test/build_hook_test.dart` (mismatch refused, cached file
  re-verified, local directory preferred, real entry point reads the define,
  bounded retries and timeout).
- Remove when a pdfrx release usable with our Flutter ships equivalent
  pinning (upstream #810, merged 2026-11-13, needs Flutter >=3.47) and the
  local-archive option.

## Package manifest

- File: `pubspec.yaml`.
- `resolution: workspace` removed: this copy is a path override, not a pdfrx
  workspace member, and is resolved on its own by the vendored check.
- `crypto` added for the hook digests; it is already a direct app
  dependency, so the app graph does not change.
- `code_assets` 1.0.0 and `hooks` 1.0.2 pinned to the app's `pubspec.lock`.
  Unconstrained, the vendored check resolved 2.2.0 and tested the hook
  against an API the app build does not use. Bump them with the app.
- `ffigen` dev dependency removed; it is needed only to regenerate the
  bindings with `tool/ffigen.dart` and would otherwise make every vendored
  check resolve it. Add it back for a PDFium bump.

## Notices

- File: `NOTICES` (new). Flutter's license collector reads a package's
  `NOTICES` before its `LICENSE`, so the app's license page gets every
  licence that ships inside the PDFium binary: PDFium (BSD-3-Clause), the
  pdfium-binaries build (MIT) and the third-party licences from the
  archives' `licenses/` folders (the Android archives add catapult,
  cpu_features and libunwind). The first entry is this package's own MIT
  licence, so nothing is lost by `NOTICES` taking precedence.
- Texts are verbatim from the 7811 archives with LF line endings.
  `freetype.txt` was transcoded from Latin-1 to UTF-8 (its `©`), and the two
  80-hyphen rules around cpu_features' "For files in the `ndk_compat`
  folder:" heading were dropped, splitting it into two entries, because that
  exact line is Flutter's licence separator.
- Test: `test/unit/shared/media_preview/pdfium_notices_test.dart` in the app.

## Verification

From the repository root: `dart run tool/check_vendored_packages.dart`.
