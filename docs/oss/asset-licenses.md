# Asset and runtime license inventory

Offline source audit for M9/P7, 2026-10-31. Evidence below is in this checkout;
URLs identify sources and were not fetched. A declaration is not a complete
rights clearance. UNKNOWN means the exact source, grant or shipped dependency
closure was not established. The project's own MIT license does not relicense
third-party assets. Trademark permissions require separate review.

The exporter credits a file in the public copy's `THIRD_PARTY_NOTICES.md` only
while its path and SHA-256 match `docs/oss/notices/assets.tsv` and the proof
named there is in the copy. Any other, new or changed file stays UNKNOWN. The
license records (OpenType `name` 13/14) of every listed font were read on
2026-12-25 and agree with the list.

## Fonts

| Files | Source and local evidence | License / unresolved evidence |
|---|---|---|
| `assets/fonts/Inter-{Light,Regular,Medium,SemiBold,Bold,ExtraBold}.ttf` | Embedded OpenType `name` records 8/9/11 name rsms / Rasmus Andersson / rsms.me; records 13/14 explicitly declare OFL. Full text: `admin/app/fonts/Inter-LICENSE.txt`. | OFL-1.1; exact upstream revisions UNKNOWN. |
| `assets/fonts/InstrumentSerif-Regular.ttf` | Embedded records name fragTYPE / Rodrigo Fuenzalida; record 13 declares OFL. `admin/app/fonts/InstrumentSerif-LICENSE.txt` retains full text. | OFL-1.1; exact app font revision UNKNOWN. |
| `assets/fonts/JetBrainsMono-{Regular,Medium}.ttf` | Embedded records name JetBrains / Philipp Nurullin and Konstantin Bulenkov; record 13 declares OFL. Full text: `admin/app/fonts/JetBrainsMono-LICENSE.txt`. | OFL-1.1; exact app font revisions UNKNOWN. |
| `assets/fonts/Noto-COLRv1.ttf` | Embedded records name Google and github.com/googlefonts/noto-emoji; record 13 declares OFL. `assets/licenses/NotoEmoji-OFL.txt` retains full text. | OFL-1.1; exact upstream revision UNKNOWN. |
| `assets/fonts/pdf/NotoSans{Arabic,Devanagari,Hebrew,Thai,SC,KR}-Regular.ttf` | Embedded record 13 declares OFL in each. Record 0 names The Noto Project Authors (Arabic, Devanagari, Hebrew, Thai) or Adobe (SC, KR). `assets/fonts/pdf/OFL.txt` retains full text. | OFL-1.1; exact upstream revisions UNKNOWN. |
| `admin/app/fonts/InterVariable.woff2`, `website/app/fonts/InterVariable.woff2` | Adjacent `Inter-SOURCE.json` identifies rsms/inter v4.1, archive member and hashes; `Inter-LICENSE.txt`. | OFL-1.1. |
| `admin/app/fonts/InstrumentSerif-{Regular,Italic}.ttf`, `website/app/fonts/InstrumentSerif-Regular.ttf` | Adjacent `InstrumentSerif-SOURCE.json` / `InstrumentSerif-Italic-SOURCE.json` identify source and hashes; `InstrumentSerif-LICENSE.txt`. | OFL-1.1. |
| `admin/app/fonts/JetBrainsMono-Variable.ttf` | Adjacent `JetBrainsMono-Variable-SOURCE.json`, `JetBrainsMono-LICENSE.txt`; see `admin/app/fonts/README.md`. | OFL-1.1. |
| `test/fonts/NotoSansArabic-Regular.ttf` | `test/fonts/LICENSE.txt` identifies Google Noto, Debian fonts-noto-core 20201225-2build1, upstream notofonts/arabic and SHA-256, with full grant. | OFL-1.1; test-only font. |
| Vendored icon fonts in `third_party/lucide_icons/` and `third_party/phosphor_flutter/` | Each package's `LICENSE` and `pubspec.yaml`. Lucide notice credits Feather and Lucide contributors; Phosphor credits Phosphor Icons. | Lucide: ISC with retained Feather MIT attribution; Phosphor: MIT. Retain complete notices. |
| Framework/package fonts (Material, Cupertino and other dependency assets) | `pubspec.yaml` and `pubspec.lock` identify dependencies, not the complete release payload. | UNKNOWN exact binary closure; preserve package/font-specific notices in each release SBOM. |

## Logos, art and audio

| Files / scope | Source and local evidence | License / action |
|---|---|---|
| `assets/icons/logo.{png,svg}`, `assets/icons/app_icon.ico`, `website/public/{favicon.ico,icon.png,logo.svg}`, and 41 files made from them: `admin/public/brand/logo.svg`, `windows/runner/resources/app_icon.ico` and the launcher PNGs in `android/` (17), `ios/` (15) and `macos/` (7) | Made by the project owner, an individual, who holds the rights. Statement of 25 Dec 2026: `docs/oss/notices/unboundchat-logo-NOTICE`. | `LicenseRef-UnboundChat-Trademark`. The mark is not covered by the MIT License, see `TRADEMARKS.md`. |
| `assets/icons/providers/*.svg` | The 20 files listed with their SHA-256 in `docs/oss/notices/lobe-icons.sha256` match the corresponding `packages/static-svg/icons/*.svg` in Lobe Icons 1.88.0 (`lobehub/lobe-icons@b9765e861d66bb7f29d28ec1e6753c28541bc8c5`). Full grant: `docs/oss/notices/lobe-icons-LICENSE`; attribution and trademark statement: `docs/oss/notices/lobe-icons-NOTICE`. The exporter credits a file only while its name and bytes match the list. | Verified set: MIT, Copyright (c) 2023 LobeHub. The logos are trademarks of their respective owners; inclusion does not imply endorsement. Any other, new or changed file: UNKNOWN until its source is verified. |
| `assets/models/conversation_icons.bin` | Trained by `tool/icon_classifier/` only on synthetic chat titles, which the language models named in `tool/icon_classifier/data/manifest.json` wrote; no user data. | First-party model, MIT. The terms of those model providers are not reviewed here. |
| `assets/audio/{send,receive,toggle,success,error}.wav` | Generated by `scripts/generate_audio_cues.py`; `--check` compares the tracked files byte by byte. | MIT, first-party. |
| Screenshots, marketing images and design/test goldens under `website/`, `design_system/`, `test/` | Repository captures and images; neither a software license nor being a screenshot clears depicted third-party content. | UNKNOWN for third-party content that a capture shows; there is no list per image. The app does not contain these files. Goldens are not altered by this audit. |

The public copy holds nothing from `icon/`: the launcher source art there is
used by no code, build or test. The app and launchers use the PNG/SVG/ICO files
listed above.

## Bundled skills

`assets/agent_skills/manifest.json` enumerates the exact paths, files, sources
and declared licenses. `assets/agent_skills/NOTICE.md` retains the Hermes Agent
MIT grant (Nous Research) and browser-use MIT grant (Gregor Zunic), with pins
and adaptation notes. The following table records declarations without
silently upgrading them to verified grants for every sub-origin. Paths are
relative to `assets/agent_skills/`; the manifest remains unchanged.

| Path | Recorded source | Declared license |
|---|---|---|
| `autonomous-ai-agents/claude-code` | `hermes-agent@6f7a7991 skills/autonomous-ai-agents/claude-code` | MIT |
| `autonomous-ai-agents/codex` | `hermes-agent@6f7a7991 skills/autonomous-ai-agents/codex` | MIT |
| `autonomous-ai-agents/opencode` | `hermes-agent@6f7a7991 skills/autonomous-ai-agents/opencode` | MIT |
| `autonomous-ai-agents/unboundchat-agent` | `unboundchat` | MIT |
| `creative/architecture-diagram` | `hermes-agent@6f7a7991 skills/creative/architecture-diagram` | MIT |
| `creative/baoyu-infographic` | `hermes-agent@6f7a7991 skills/creative/baoyu-infographic` | MIT |
| `creative/design-md` | `hermes-agent@6f7a7991 skills/creative/design-md` | MIT |
| `creative/humanizer` | `hermes-agent@6f7a7991 skills/creative/humanizer` | MIT |
| `creative/songwriting-and-ai-music` | `hermes-agent@6f7a7991 skills/creative/songwriting-and-ai-music` | MIT |
| `creative/writing` | `unboundchat` | MIT |
| `data-science/data-analysis` | `unboundchat` | MIT |
| `email/email-inbox-triage` | `hermes-agent@6f7a7991 skills/email/email-inbox-triage` | MIT |
| `media/gif-search` | `hermes-agent@6f7a7991 skills/media/gif-search` | MIT |
| `productivity/document-to-action-items` | `hermes-agent@6f7a7991 skills/productivity/document-to-action-items` | MIT |
| `productivity/docx` | `hermes-agent@6f7a7991 skills/productivity/docx` | MIT |
| `productivity/google-workspace` | `hermes-agent@6f7a7991 skills/productivity/google-workspace` | MIT |
| `productivity/meeting-action-items` | `hermes-agent@6f7a7991 skills/productivity/meeting-action-items` | MIT |
| `productivity/pdf` | `hermes-agent@6f7a7991 skills/productivity/pdf` | MIT |
| `productivity/powerpoint` | `hermes-agent@6f7a7991 skills/productivity/powerpoint` | MIT |
| `productivity/product-price-monitor` | `hermes-agent@6f7a7991 skills/productivity/product-price-monitor` | MIT |
| `productivity/summarize` | `unboundchat` | MIT |
| `productivity/tracker` | `unboundchat` | MIT |
| `productivity/weekly-review-planning` | `hermes-agent@6f7a7991 skills/productivity/weekly-review-planning` | MIT |
| `productivity/xlsx` | `hermes-agent@6f7a7991 skills/productivity/xlsx` | MIT |
| `research/arxiv` | `hermes-agent@6f7a7991 skills/research/arxiv` | MIT |
| `research/competitor-news-monitor` | `hermes-agent@6f7a7991 skills/research/competitor-news-monitor` | MIT |
| `research/deep-research` | `unboundchat` | MIT |
| `research/grounded-citations` | `hermes-agent@6f7a7991 skills/research/grounded-citations` | MIT |
| `research/llm-wiki` | `hermes-agent@6f7a7991 skills/research/llm-wiki` | MIT |
| `research/weather` | `unboundchat` | MIT |
| `research/web-research` | `unboundchat` | MIT |
| `software-development/codebase-inspection` | `hermes-agent@6f7a7991 skills/software-development/codebase-inspection` | MIT |
| `software-development/github` | `hermes-agent@6f7a7991 skills/software-development/github` | MIT |
| `software-development/requesting-code-review` | `hermes-agent@6f7a7991 skills/software-development/requesting-code-review` | MIT |
| `software-development/simplify-code` | `hermes-agent@6f7a7991 skills/software-development/simplify-code` | MIT |
| `software-development/skill-authoring` | `hermes-agent@6f7a7991 skills/software-development/hermes-agent-skill-authoring` | MIT |
| `software-development/spike` | `hermes-agent@6f7a7991 skills/software-development/spike` | MIT |
| `software-development/systematic-debugging` | `hermes-agent@6f7a7991 skills/software-development/systematic-debugging` | MIT |
| `software-development/test-driven-development` | `hermes-agent@6f7a7991 skills/software-development/test-driven-development` | MIT |
| `web` | `unboundchat` | MIT |
| `web/blocked-page-recovery` | `hermes-agent@6f7a7991 skills/web/blocked-page-recovery` | MIT |

The `unboundchat` entries are the project's own skills, which the owner licenses
under MIT. Unresolved skill rights: Hermes' MIT notice does not establish all
nested rights. `creative/humanizer/references/license.md` retains Siqi Chen's
MIT grant. The quotation, word lists and example passages that skill takes from
Wikipedia stay under CC BY-SA 4.0; the NOTICE names the authors, page, license
and changes, also for the copy in `test/fixtures/skills`. The NOTICE carries the
copyright lines of baoyu-skills, Cocoon AI diagrams, obra/superpowers and GSD
with the full MIT text, checked against the LICENSE files in their repositories.
For the review-lenses and llm-wiki sub-origins, complete exact copied-expression
rights/notice closure are UNKNOWN. `design-md` describes an Apache-2.0
specification but the NOTICE says that specification/CLI is not included; that
does not relicense the skill. The document skills' MIT origin is declared in
NOTICE; no separate LICENSE files are present in those asset folders.

## WASM, JavaScript and native payloads

| Files / component | Source and local evidence | License / unresolved evidence |
|---|---|---|
| `assets/agent_code/pdf.mjs`, `pdf.worker.mjs` | `assets/agent_code/README.md`: unmodified pdfjs-dist 5.6.205, Mozilla Foundation; `LICENSE.pdfjs`. All three match the published npm package byte for byte (checked 2026-12-25). | Apache-2.0. |
| `assets/agent_code/xlsx.full.min.js` | Same README: SheetJS Community Edition 0.20.3; `LICENSE.sheetjs`. | Apache-2.0. |
| `assets/agent_code/quickjs/owned_runtime.mjs` | JavaScript that Emscripten 4.0.15 generated, with the first-party `tool/agent_code/quickjs_wasm/asyncify_control.js`. `docs/oss/notices/emscripten-4.0.15-LICENSE` is the unchanged `LICENSE` of `emscripten-core/emscripten` at tag 4.0.15 (`09f52557f0d48b65b8c724853ed8f4e8bf80e669`, the commit in `toolchain_manifest.json`), SHA-256 `620a7808…1d86`; its AUTHORS file is in the same tag. | MIT, chosen from Emscripten's MIT and University of Illinois/NCSA licenses; includes Node.js portions under MIT. |
| `assets/agent_code/quickjs/owned_runtime.wasm` | `assets/agent_code/quickjs/profile.json` pins payload hashes; `tool/agent_code/quickjs_wasm/` contains build/source inputs; vendor `quickjs-2026-06-04/LICENSE` grants MIT terms to Bellard/Gordon's engine. | QuickJS source: MIT. Exact license closure of the compiled Emscripten system libraries: UNKNOWN pending reproducible qualified build and full notices. Do not infer the entire WASM's license from the engine alone. |
| `assets/agent_code/fixed_pdf_text.mjs`, `assets/agent_code/quickjs/{owned_job_coordinator,owned_worker_adapter,worker_bootstrap}.mjs` | First-party runtime sources, written for this repository. | MIT (`LICENSE`). |
| `assets/agent_code/stdlib.js` and `assets/agent_code/quickjs/guest_*.js` | Repository runtime sources; stdlib is identified as UnboundChat in README. | Exact per-file owner grant/provenance UNKNOWN where no notice exists; D10 is the intended first-party policy. |
| `assets/agent_code/desktop_viewer.html`, `third_party/novnc/**` | Viewer embeds noVNC modules; `third_party/novnc/LICENSE.txt`, `AUTHORS`, vendor pako `LICENSE`; exporter retains noVNC and pako notice resources. | noVNC core MPL-2.0; HTML/CSS BSD-2-Clause; fonts/images have individual terms in LICENSE; pako MIT. Preserve the complete license mapping and embedded notices. |
| Linux Chromium headless payload | `tool/linux/browser_runtime.json`, `tool/linux/chromium-notices/{CHROMIUM_NOTICE_INPUTS.json,CHROMIUM_LICENSE_PROVENANCE.json,THIRD_PARTY_NOTICES.txt}` record pinned inputs and selected GN-target notice scope. | Multiple licenses; retain full component notices. Recorded scope is the selected headless target, not arbitrary Chromium or all platform releases. Exact release closure outside that scope UNKNOWN. |
| Linux Node/browser dependencies | `linux/browser/{package.json,package-lock.json}` identify Node-side dependencies. | Declared package licenses are evidence only for those versions. Node executable and transitive/native release closure UNKNOWN until release SBOM. |
| Vendored Flutter plugins | `third_party/{shared_preferences_foundation,flutter_inappwebview_android,scrollable_positioned_list,flutter_local_notifications_linux,pdfium_dart,pdfrx_engine}` retain individual LICENSE files and package metadata; `pdfium_dart` adds the `NOTICES` above. | Preserve exact license text; wrapper grants do not clear native SDK payloads. |
| PDFium `chromium/7811` (PDF preview engine through pdfrx 2.4.8) | Android, Windows, Linux and the macOS test library: prebuilt bblanchon/pdfium-binaries archives, fetched by the vendored `third_party/pdfium_dart/hook/build.dart` only when each archive and its extracted library match pinned SHA-256 digests (see `third_party/pdfium_dart/PATCHES.md`). iOS/macOS apps: the pdfium_flutter 0.2.3 XCFramework, SHA-256 checked by its podspec. The archives' `licenses/` texts are carried verbatim in `third_party/pdfium_dart/NOTICES`, which Flutter merges into the app licence page. Built with `pdf_enable_v8 = false` and `pdf_enable_xfa = false`. The 2022 `chromium/5200` copy that `printing` downloaded is retired with it. | PDFium BSD-3-Clause; pdfium-binaries build MIT. Statically linked third parties: abseil Apache-2.0; Anti-Grain Geometry 2.3 permissive notice; catapult BSD-3-Clause (Android); cpu_features Apache-2.0 with BSD-2-Clause `ndk_compat` (Android); fast_float MIT; FreeType FTL; ICU Unicode-3.0; Little CMS MIT; libjpeg-turbo IJG + BSD-3-Clause + Zlib; OpenJPEG BSD-2-Clause; libpng PNG v2; libtiff libtiff; libunwind (Android) and llvm-libc Apache-2.0 WITH LLVM-exception; simdutf MIT; zlib Zlib. Prebuilt, not built from source: F-Droid source-build closure UNKNOWN. The XCFramework's own licence folder was not inspected (no offline copy). |
| libsmb2 (native library of `dart_smb2` 0.1.2) | The wrapper's platform recipes use release `libsmb2-r7` (github.com/ales-drnz/dart_smb2). Corresponding source, patched build and instructions: `ales-drnz/libsmb2-scripts@e1a2134c47cf83f36b7882b11cbc7001979905b5`, pinning upstream `sahlberg/libsmb2@595d128b4d11a88a335eee961689a157e4f76cd3`. Independent notice: `docs/oss/notices/libsmb2-NOTICE`; the complete LGPL 2.1 text is the exact block in `tool/linux/chromium-notices/THIRD_PARTY_NOTICES.txt` with SHA-256 `dc626520…e551` (Chromium does not supply libsmb2). DCE/RPC notice: `docs/oss/notices/libsmb2-dcerpc-LICENSE`. | Source: LGPL-2.1-or-later; DCE/RPC header BSD-2-Clause; the `dart_smb2` wrapper BSD-3-Clause separately. Not a certification of any binary release: per-build payload match and LGPL source/relink duties remain to be checked per release. |
| SQLCipher/SQLite, GTK, WebView2, WIL, nlohmann.json | Dependency/build configuration and platform package references; no complete exact shipped payload SBOM established. | UNKNOWN per-build source/version/license closure; collect notices, corresponding-source/relink duties where applicable. No blanket license inferred. |
| Android/Maven and Apple/CocoaPods native dependencies; Google/Play/Firebase, RevenueCat, Sentry | `pubspec.lock`, platform build configuration and `ios/Podfile.lock`, `macos/Podfile.lock` record package selection. | UNKNOWN complete native payload rights/closure; distinguish foss/play builds. Dart wrapper licenses do not grant proprietary service SDK rights. |

No frozen provenance, hashes or receipts were regenerated. The fonts,
icons and sounds of the app have their grants in the tables above. What is still
UNKNOWN is named in its row; native libraries are checked per release. Retain
upstream license texts in the exported snapshot and release artifacts. This inventory is a review input, not legal approval.
