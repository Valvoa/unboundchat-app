// SPDX-License-Identifier: MIT
@Tags(['store_screenshots'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_image_preview.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_day.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_sender_mark.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../tool/store_screenshots/composition.dart';
import '../../tool/store_screenshots/content.dart';
import '../../tool/store_screenshots/contact_sheet.dart';
import '../../tool/store_screenshots/rgb_png.dart';
import 'fonts.dart';
import '../helpers/real_icon_model.dart';
import '../helpers/test_app.dart';
import 'fixtures.dart';

const _out = String.fromEnvironment('STORE_OUT');
const _fallback = bool.fromEnvironment('STORE_ALLOW_FALLBACK');
const _rootKey = ValueKey('store-capture');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_out.isEmpty) {
    test('capture requires the explicit store runner', () {}, skip: true);
    return;
  }
  final locales = const String.fromEnvironment('STORE_LOCALES').split(',');
  final targets = const String.fromEnvironment('STORE_TARGETS').split(',');
  final manifest = <Map<String, Object?>>[];
  setUpAll(() async {
    await loadStoreFonts();
    await warmRealIconModel();
    AppMotionFx.debugAmbientLoopsEnabled = false;
    final bytes = await rootBundle.load('assets/icons/logo.png');
    final codec = await ui.instantiateImageCodec(
      bytes.buffer.asUint8List(),
      targetWidth: 96,
    );
    final frame = await codec.getNextFrame();
    final image = frame.image;
    try {
      final png = await encodeStoreRgbPng(image);
      final file = File('build/store_screenshots/fixtures/demo-image.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(png);
    } finally {
      image.dispose();
      codec.dispose();
    }
  });
  tearDownAll(() async {
    for (final locale in locales) {
      final images = manifest
          .where((entry) => entry['locale'] == locale)
          .toList();
      final expected = targets.fold<int>(
        0,
        (count, target) =>
            count +
            switch (target) {
              'feature_graphic' => 1,
              'ms_desktop' => 6,
              _ => 8,
            },
      );
      final file = File('$_out/$locale/manifest.json');
      await file.parent.create(recursive: true);
      await file.writeAsString(
        const JsonEncoder.withIndent('  ').convert({
          'representative': true,
          'reviewOnly': _fallback,
          'complete': images.length == expected,
          'expectedImageCount': expected,
          'renderedImageCount': images.length,
          'requestedTargets': targets,
          'images': images,
        }),
      );
    }
    await writeStoreContactSheets(_out, manifest);
    AppMotionFx.debugAmbientLoopsEnabled = true;
  });

  test('missing glyph detector rejects its negative control', () async {
    await expectLater(
      verifyStoreGlyphs('negative-control', String.fromCharCode(0x10ffff)),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'diagnostic',
          contains('store_glyph_missing'),
        ),
      ),
    );
  });

  for (final locale in locales) {
    final content = StoreContent.load(locale, allowFallback: _fallback);
    test('rendered glyph coverage: $locale', () async {
      final parts = locale.split('-');
      final l10n = await AppLocalizations.delegate.load(
        Locale(parts.first, parts.length > 1 ? parts.last : null),
      );
      const scriptSamples = {
        'ru': 'Скопировать Поделиться',
        'ar': 'نسخ مشاركة',
        'he': 'העתק שיתוף',
        'fa': 'کپی اشتراکگذاری',
        'ja': 'コピー 共有 日本語',
        'zh': '复制 分享 中文',
        'ko': '복사 공유 한국어',
      };
      await verifyStoreGlyphs(
        locale,
        '${l10n.copy} ${l10n.share} ${scriptSamples[parts.first] ?? ''}',
      );
    });
    for (final id in targets) {
      final feature = id == 'feature_graphic';
      final target = feature
          ? null
          : StoreTarget.values.firstWhere((t) => t.id == id);
      final screens = feature
          ? [-1]
          : [
              for (var i = 0; i < 8; i++)
                if (target != StoreTarget.msDesktop || ![3, 7].contains(i)) i,
            ];
      for (final index in screens) {
        final name = feature
            ? 'feature_graphic'
            : '$id/${storeScreenNames[index]}';
        testWidgets('$locale/$name', (tester) async {
          FlutterSecureStorage.setMockInitialValues({});
          await initTestPreferences();
          final size = target?.canvas ?? const Size(1024, 500);
          final ratio = target?.pixelRatio ?? 1;
          tester.view.physicalSize = size * ratio;
          tester.view.devicePixelRatio = ratio;
          PlatformUI.debugIsDesktopOverride = target?.isDesktop ?? false;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
            PlatformUI.debugIsDesktopOverride = null;
          });
          final fixture = feature
              ? null
              : await StoreFixture.create(content, index, target!);
          try {
            final parts = locale.split('-');
            final selectedLocale = Locale.fromSubtags(
              languageCode: parts.first,
              scriptCode: parts.length > 1 && parts[1].length == 4
                  ? parts[1]
                  : null,
              countryCode: parts.length > 1 && parts.last.length == 2
                  ? parts.last
                  : null,
            );
            final theme = AppTheme.fromSeed(
              AccentPresets.defaultSeed,
              Brightness.dark,
            );
            await tester.pumpWidget(
              ProviderScope(
                overrides: fixture?.overrides ?? [],
                child: MaterialApp(
                  debugShowCheckedModeBanner: false,
                  theme: theme.copyWith(
                    textTheme: theme.textTheme.apply(
                      fontFamilyFallback: const [
                        'NotoColorEmoji',
                        'Store',
                        'StoreArabic',
                        'StoreHebrew',
                        'StoreDevanagari',
                        'StoreThai',
                        'StoreCjk',
                      ],
                    ),
                    primaryTextTheme: theme.primaryTextTheme.apply(
                      fontFamilyFallback: const [
                        'NotoColorEmoji',
                        'Store',
                        'StoreArabic',
                        'StoreHebrew',
                        'StoreDevanagari',
                        'StoreThai',
                        'StoreCjk',
                      ],
                    ),
                  ),
                  locale: selectedLocale,
                  supportedLocales: AppLocalizations.supportedLocales,
                  localizationsDelegates:
                      AppLocalizations.localizationsDelegates,
                  builder: (context, child) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(
                      disableAnimations: true,
                      padding: EdgeInsets.zero,
                      viewPadding: EdgeInsets.zero,
                      viewInsets: EdgeInsets.zero,
                    ),
                    child: child!,
                  ),
                  home: RepaintBoundary(
                    key: _rootKey,
                    child: feature
                        ? StoreFeatureGraphic(
                            headline: content.text('featureHeadline'),
                          )
                        : StoreComposition(
                            target: target!,
                            caption: content.strings('captions')[index],
                            canvasTone: [1, 2, 3, 4, 5].contains(index)
                                ? AppCanvasTone.atmospheric
                                : AppCanvasTone.plain,
                            screen: fixture!.screen(
                              index,
                              desktop: target.isDesktop,
                            ),
                          ),
                  ),
                ),
              ),
            );
            if (index == 7) {
              await tester.runAsync(
                () => precacheImage(
                  ChatImagePreview.boundedProvider(
                    FileImage(
                      File(
                        'build/store_screenshots/fixtures/demo-image.png',
                      ).absolute,
                    ),
                    ratio,
                  ),
                  tester.element(find.byKey(_rootKey)),
                ),
              );
            }
            await tester.pumpAndSettle(const Duration(milliseconds: 100));
            await applyStoreFontFallbacks(tester);
            // A failed composition never mounts its screen. Surface that first
            // error before navigation can replace it with a missing finder.
            expect(tester.takeException(), isNull, reason: '$locale/$name');
            if (index == 0) {
              final history = tester.widget<HermesMessageHistory>(
                find.byType(HermesMessageHistory),
              );
              history.controller.scrollToBottom();
              await tester.pumpAndSettle();
              await applyStoreFontFallbacks(tester);
              final viewport = tester.getRect(
                find.byType(HermesMessageHistory),
              );
              final bubble = find.byKey(
                ValueKey('hermes-message-${history.messages.last.id}'),
              );
              final dayClipped = find.byType(HermesMessageDay).evaluate().any((
                e,
              ) {
                final rect = tester.getRect(find.byWidget(e.widget));
                return rect.top < viewport.top && rect.bottom > viewport.top;
              });
              if (tester.getRect(bubble).top < viewport.top || dayClipped) {
                history.controller.scrollToMessage(
                  messageIndex: history.messages.length - 1,
                  messageCount: history.messages.length,
                  duration: Duration.zero,
                );
                await tester.pumpAndSettle();
                // Finish the controller's bounded navigation settling window
                // before fonts are supplemented in the final paint pass.
                await tester.pump(const Duration(seconds: 1));
                await tester.pumpAndSettle();
              }
            }
            if (index == 6 || index == 7) {
              final list = tester.widget<ChatMessageList>(
                find.byType(ChatMessageList),
              );
              list.scroll.scrollToBottom(isStreaming: false, instant: true);
              await tester.pumpAndSettle();
              if (index == 6) {
                // A translated answer can be taller than the English one.
                // Navigate to its real start instead of cropping its sender.
                list.scroll.scrollToMessage(
                  list.messages.length - 1,
                  list.messages,
                );
                await tester.pumpAndSettle();
                await tester.pump(const Duration(seconds: 1));
                await tester.pumpAndSettle();
              }
            }
            if (index == 2) {
              final scroll = find.byKey(
                const ValueKey('hermes-management-scroll'),
              );
              final scrollable = find
                  .descendant(of: scroll, matching: find.byType(Scrollable))
                  .first;
              await tester.scrollUntilVisible(
                find.byKey(const ValueKey('hermes-byoc-setup')),
                120,
                scrollable: scrollable,
              );
              final state = tester.state<ScrollableState>(scrollable);
              final row = find.byKey(const ValueKey('hermes-byoc-setup'));
              final render = tester.renderObject<RenderObject>(row);
              final offset = RenderAbstractViewport.of(
                render,
              ).getOffsetToReveal(render, 0).offset;
              state.position.jumpTo(
                offset.clamp(0, state.position.maxScrollExtent),
              );
              await tester.pumpAndSettle();
            }
            await applyStoreFontFallbacks(tester);
            var transcriptAdjustments = 0;
            if (index == 0 || index == 6) {
              transcriptAdjustments = await _settleTranscriptStart(
                tester,
                find.byType(
                  index == 0 ? HermesMessageHistory : ChatMessageList,
                ),
              );
            }
            if (index == 0) {
              final history = tester.widget<HermesMessageHistory>(
                find.byType(HermesMessageHistory),
              );
              final viewport = tester.getRect(
                find.byType(HermesMessageHistory),
              );
              final lastId = history.messages.last.id;
              final answer = find.byKey(ValueKey('hermes-message-$lastId'));
              final sender = find.descendant(
                of: answer,
                matching: find.byType(HermesSenderMark),
              );
              final share = find.byKey(ValueKey('hermes-share-text-$lastId'));
              final transcript = find.byType(HermesMessageHistory);
              final scale =
                  viewport.width /
                  tester.renderObject<RenderBox>(transcript).size.width;
              final scrollable = find
                  .descendant(of: transcript, matching: find.byType(Scrollable))
                  .first;
              // Final font substitution can move the sender and actions after
              // index navigation. Correct the real reversed list in app units;
              // ensureVisible otherwise uses pre-substitution row geometry.
              for (var pass = 0; pass < 8; pass++) {
                final top = tester.getRect(sender).top;
                final bottom = tester.getRect(share).bottom;
                final delta = top < viewport.top
                    ? viewport.top - top + .5
                    : bottom > viewport.bottom
                    ? viewport.bottom - bottom - .5
                    : 0.0;
                if (delta == 0) break;
                final position = tester
                    .state<ScrollableState>(scrollable)
                    .position;
                position.jumpTo(
                  (position.pixels + delta / scale).clamp(
                    position.minScrollExtent,
                    position.maxScrollExtent,
                  ),
                );
                await tester.pumpAndSettle();
                await applyStoreFontFallbacks(tester);
              }
              for (final element in find.byType(HermesSenderMark).evaluate()) {
                final rect = tester.getRect(
                  find.byElementPredicate(
                    (candidate) => identical(candidate, element),
                  ),
                );
                expect(
                  rect.top >= viewport.top - .01 ||
                      rect.bottom <= viewport.top + .01,
                  isTrue,
                  reason:
                      '$locale/$name: complete sender mark $rect in $viewport; '
                      'answer=${tester.getRect(find.byKey(ValueKey('hermes-message-$lastId')))}; '
                      'share=${tester.getRect(share)}',
                );
              }
              for (final action in ['reply', 'copy', 'share-text']) {
                final rect = tester.getRect(
                  find.byKey(ValueKey('hermes-$action-$lastId')),
                );
                expect(rect.top, greaterThanOrEqualTo(viewport.top));
                expect(
                  rect.bottom,
                  lessThanOrEqualTo(viewport.bottom + .01),
                  reason: '$locale/$name: complete $action action',
                );
              }
            }
            final renderError = tester.takeException();
            final overflowCreators = <String>[];
            if (renderError != null) {
              for (final element in find.byType(Row).evaluate()) {
                final render = element.renderObject;
                if (render is RenderFlex &&
                    render.toStringShort().contains('OVERFLOWING')) {
                  overflowCreators.add(element.debugGetCreatorChain(60));
                }
              }
            }
            expect(
              renderError,
              isNull,
              reason: '$locale/$name ${overflowCreators.join('; ')}',
            );
            final composition = feature
                ? null
                : tester.widget<StoreComposition>(
                    find.byType(StoreComposition),
                  );
            final layout = composition?.layout(
              tester.element(find.byType(StoreComposition)),
            );
            final ellipsized = <String>{};
            if (index == 4) {
              for (final element in find.byType(RichText).evaluate()) {
                final render = element.renderObject;
                if (render is RenderParagraph && render.didExceedMaxLines) {
                  ellipsized.add(render.text.toPlainText());
                }
              }
            }
            final boundary = tester.renderObject<RenderRepaintBoundary>(
              find.byKey(_rootKey),
            );
            await tester.runAsync(() async {
              final image = await boundary.toImage(pixelRatio: ratio);
              try {
                expect(image.width, (size.width * ratio).round());
                expect(image.height, (size.height * ratio).round());
                final png = await encodeStoreRgbPng(image);
                final file = File('$_out/$locale/$name.png');
                await file.parent.create(recursive: true);
                await file.writeAsBytes(png);
                manifest.add({
                  'locale': locale,
                  'file': '$locale/$name.png',
                  'width': image.width,
                  'height': image.height,
                  'bytes': file.lengthSync(),
                  'fallbackPaths': content.fallbackPaths,
                  if (layout != null) ...{
                    'captionLines': layout.text.lines,
                    'captionFontSize': layout.text.style.fontSize,
                    'cardTop': layout.card.top,
                    'cardBottom': layout.card.bottom,
                    'appHeight': layout.appSize.height,
                  },
                  if (ellipsized.isNotEmpty)
                    'deviceRowEllipsized': ellipsized.toList(),
                  if (transcriptAdjustments > 0)
                    'transcriptAdjustments': transcriptAdjustments,
                });
              } finally {
                image.dispose();
              }
            });
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(milliseconds: 1));
            if (fixture != null) await tester.runAsync(fixture.dispose);
            await tester.pump(const Duration(milliseconds: 1));
          }
        });
      }
    }
  }
}

/// Font fallback can change a translated row's height after initial navigation.
/// Move the real scroll position just enough to put a straddling leading label
/// wholly outside or inside the viewport. Prefer the newest position so the
/// answer and its action row stay visible above the composer.
Future<int> _settleTranscriptStart(
  WidgetTester tester,
  Finder transcript,
) async {
  final viewport = tester.getRect(transcript);
  final box = tester.renderObject<RenderBox>(transcript);
  final scale = viewport.height / box.size.height;
  final scrollable = find
      .descendant(of: transcript, matching: find.byType(Scrollable))
      .first;
  for (var pass = 0; pass < 8; pass++) {
    Rect? clipped;
    var revealSender = false;
    for (final element
        in find
            .descendant(of: transcript, matching: find.byType(HermesSenderMark))
            .evaluate()) {
      final rect = tester.getRect(
        find.byElementPredicate((candidate) => identical(candidate, element)),
      );
      if (rect.top < viewport.top - .01 && rect.bottom > viewport.top + .01) {
        clipped = rect;
        revealSender = true;
        break;
      }
    }
    for (final element
        in find
            .descendant(of: transcript, matching: find.byType(RichText))
            .evaluate()) {
      if (clipped != null) break;
      final rect = tester.getRect(
        find.byElementPredicate((candidate) => identical(candidate, element)),
      );
      if (rect.top < viewport.top - .01 && rect.bottom > viewport.top + .01) {
        clipped = rect;
        break;
      }
    }
    if (clipped == null) return pass;
    final position = tester.state<ScrollableState>(scrollable).position;
    // Geometry is in canvas pixels; the real list scrolls in app pixels.
    final hideOffset =
        position.pixels - (clipped.bottom - viewport.top + .5) / scale;
    final revealOffset =
        position.pixels + (viewport.top - clipped.top + .5) / scale;
    position.jumpTo(
      (!revealSender && hideOffset >= position.minScrollExtent
              ? hideOffset
              : revealOffset)
          .clamp(position.minScrollExtent, position.maxScrollExtent),
    );
    await tester.pumpAndSettle();
    await applyStoreFontFallbacks(tester);
  }
  throw StateError('store_transcript_leading_text_clipped');
}
