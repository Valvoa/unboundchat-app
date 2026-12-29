# Store screenshot generator

Run from this worktree with the already installed Flutter SDK and dependencies:

```sh
dart run tool/store_screenshots.dart # all 31 app locales, every target
dart run tool/store_screenshots.dart --locales=en
dart run tool/store_screenshots.dart --locales=en --targets=play_phone,ms_desktop,feature_graphic --out=build/store_screenshots
```

The runner checks the machine guard before starting its single `flutter test
--no-pub --concurrency=2` process. It uses the production dark theme and default
accent. The app receives zero system insets and the exact logical viewport in
`composition.dart`; only the marketing canvas scales it. No product files,
platform services, credentials or network responses supply demo content.

Individual PNGs go to `<out>/<locale>/<target>/01_agent_chat.png` through
`08_files_voice.png`. Desktop captures 01, 02, 03, 05, 06 and 07. The feature
graphic is `<out>/<locale>/feature_graphic.png`. A per-locale `manifest.json`
records dimensions, byte counts, representative-data status and fallback paths.
Complete, labelled previews of pairs of PNGs go to `<out>/review/`.
`contact-list.md` lists every captured upload PNG with dimensions and bytes.
Manifests include caption line counts, font sizes, card geometry, incomplete-set
status and the shipped device rows' ellipsized text for review.

## Content and translation

`content/en.json` owns all captions, demo message bodies, titles, device names,
source descriptions and model names. Add `<locale>.json` for each app locale,
using the exact English structure, list lengths and nonempty strings. Locale
identifiers accept both ARB underscores and BCP-47 hyphens (`zh_TW`/`zh-TW`);
output directories use hyphens. Model
IDs and source URLs are technical facts and should stay unchanged. App UI copy
comes from `AppLocalizations`, independently of the fixture language.

Every requested locale is checked before rendering. A missing file, missing
nested field, empty string or wrong list length fails with
`store_content_missing` or `store_content_incomplete`. The English baseline is
also validated. Copy that exceeds the specified caption line count at the
minimum font size fails capture instead of truncating.

For translation-pipeline review only:

```sh
dart run tool/store_screenshots.dart --locales=ru --allow-fallback
```

This keeps Russian app UI and uses English content for missing fields. It does
not write a Russian translation file. Its manifest is explicitly `reviewOnly`,
and lists every fallback field. Do not upload fallback review images to a store.

The harness loads the bundled Inter, Instrument Serif, JetBrains Mono and icon
fonts. Installed Noto Sans fonts supplement missing script glyphs. It preserves
the app's localization-provided direction, including Arabic, Hebrew and Persian;
the caption and feature composition mirror logically. Rendering hosts need the
Noto fonts under `/usr/share/fonts/truetype/noto/`; missing font files fail the
run rather than substituting the Flutter test font.
The installed CJK font defaults to
`/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc`; `STORE_CJK_FONT` can
select another locally installed font. The harness supplies these fallbacks to every rendered text span, including
explicit product styles that replace the theme fallback list. Primary bundled
fonts and every product widget remain intact. Raster tests compare each sample
glyph with a known missing glyph, including a negative control, before capture.
The fallback pass covers both `RenderParagraph` and `RenderEditable`, including
the shipped lightweight Markdown renderer's selectable assistant history.

Captions first try their original line budget in 2px font steps. Explicit `\n`
phrase breaks preserve the full text width and bypass balancing. Desktop joins
those portrait phrase breaks with spaces to retain its one-line band. CJK
captions must fit the original line budget and fail rather than grow a third
line. Other captions at the floor may use up to three lines; a third line grows
the band by one caption line height and reduces the app viewport by the
corresponding scaled amount. The card width, scale and bottom margin stay fixed.
Four lines fail loudly, with
the exact translated copy preserved. Wrapped captions use the narrowest width
in 8-logical-pixel steps that preserves their line count. The feature graphic follows
the round-4 220px mark / 78px headline specification and mirrors in RTL.

The three named devices and populated signed-in sidebar are synthetic. The
shipped device row can ellipsize its added-date subtitle in long locales. This
known product issue is preserved; fallback review sets are not store-ready
translations. Fixed shipped layouts such as QR pairing retain their own spacing.

## Representative fixtures

Chats use `ChatScreen` and its actual adaptive desktop shell, a local in-memory
Hermes repository and provider snapshots. Agents uses `HermesManagementScreen`,
with its encrypted mode card and setup row; the two captures differ only in
scroll position. Devices uses `E2eDevicesScreen` and its real controller. The QR
is `AddCodeScreen`'s real owner frame with a syntactically valid synthetic code
that has no corresponding pairing grant. The model picker uses
`ModelSelectionScreen` with a representative 252-model catalog. The chat includes a four-stop rich day plan. Taller targets include earlier
neutral turns; short viewports focus on the complete answer or attachments so
message edges and action rows fit. Research enables the existing citation
display preference and includes a concise sourced answer. Files/voice uses the shipped
attachment grid and an unplayed voice control, plus a small copy of the bundled
brand image; it does not open a microphone or audio device.

The fixtures replace platform and remote boundaries, never screen layouts.
Database and widget lifetimes are closed inside each capture test. Test HTTP is
blocked by Flutter's test binding. No fixture asserts live agent or model
availability.

Capture checks composition errors before navigating a screen, so an unmounted
screen cannot obscure a caption failure with a missing scroll finder. The
Hermes capture also reveals and checks the sender mark and all three final-answer
actions against the transcript viewport after its final font pass.

## Test isolation and checks

`test/store_screenshots/capture.dart` is tagged `store_screenshots` and deliberately
does not match Flutter's `*_test.dart` discovery. `discoverTestFiles` in
`tool/run_sharded_tests.dart` additionally excludes the whole directory. The
normal suite and premerge plan therefore do not compile or run capture tests.
Only the runner supplies the required defines and explicit entrypoint.

Focused contracts (use the task's machine guard before each command):

```sh
flutter test --no-pub --concurrency=2 tool/store_screenshots/composition_test.dart tool/store_screenshots/content_test.dart tool/store_screenshots/fonts_test.dart
flutter analyze --no-pub
flutter test --no-pub --concurrency=2 test/unit/architecture/
dart run tool/check_thresholds.dart --detail
dart run tool/run_sharded_tests.dart --dry-run --shards=2
```

Contact sheets supplement inspecting the full PNGs; check captions, complete
visible labels, the QR, source chips, attachments and wide desktop layout before
uploading. A successful runner exit is required; partial output from a failed
run is not a finished store set.
