// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachment_preview.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/features/chat/presentation/widgets/empty_state_pillrow.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/file/attachment_capabilities.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/composer_card_frame.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

const _testAttachmentOwner = ValueKey('synthetic-composer-acquisition-owner');

Future<void> Function()? _closeDatabaseOwner;

void _testWidgets(String name, WidgetTesterCallback body) {
  testWidgets(name, (tester) async {
    try {
      await body(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      final close = _closeDatabaseOwner;
      _closeDatabaseOwner = null;
      await close?.call();
    }
  });
}

// A batch the composer accepts whole: photos at the first even indices, up to
// the per-message photo limit, and documents everywhere else. An over-limit
// batch would raise the photo-limit toast over the strip under test.
bool _isPhoto(int i) =>
    i.isEven && i ~/ 2 < AttachmentCapabilities.maxImagesPerMessage;

List<PickedAttachment> _attachments(int count) => List.generate(
  count,
  (i) => PickedAttachment(
    path: _isPhoto(i) ? 'assets/icons/${'./' * i}logo.png' : 'draft-$i.pdf',
    name: _isPhoto(i) ? 'photo-$i.png' : 'draft-$i.pdf',
    size: 1024,
    mimeType: _isPhoto(i) ? 'image/png' : 'application/pdf',
    type: _isPhoto(i) ? AttachmentType.image : AttachmentType.document,
  ),
);

// The visible thumbnail, excluding the remove control and its clear space.
Finder _thumbnail(PickedAttachment attachment) => find
    .descendant(
      of: find.byKey(ValueKey(attachment.path)),
      matching: find.byWidgetPredicate(
        (w) =>
            w is Container &&
            w.constraints?.maxWidth == 80 &&
            w.constraints?.maxHeight == 80,
      ),
    )
    .first;

Future<void> _mount(
  WidgetTester tester, {
  required double width,
  required TextDirection direction,
  required int count,
  bool dark = false,
  bool reduceMotion = true,
  double scale = 1.3,
  bool loadImages = false,
}) async {
  tester.view.physicalSize = Size(width, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  PlatformUI.debugIsDesktopOverride = width >= 1200;
  addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
  await initTestPreferences();
  final (:overrides, :db) = createTestOverrides();
  addTearDown(db.close);
  _closeDatabaseOwner = () async {
    await tester.runAsync(db.close);
  };
  await tester.pumpWidget(
    createTestApp(
      theme: AppTheme.fromSeed(
        AccentPresets.all[dark ? 5 : 6].color,
        dark ? Brightness.dark : Brightness.light,
      ),
      locale: direction == TextDirection.rtl
          ? const Locale('ar')
          : const Locale('hu'),
      overrides: [
        ...overrides,
        ...streamOverrides(settled: true),
        selectedModelKeyProvider.overrideWithBuild(
          (_, notifier) => testModelClaude35.uniqueKey,
        ),
      ],
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            disableAnimations: reduceMotion,
            textScaler: TextScaler.linear(scale),
          ),
          child: Directionality(
            textDirection: direction,
            child: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: RepaintBoundary(
                  key: const ValueKey('composer-attachment-golden'),
                  child: ChatInput(
                    attachmentOwner: _testAttachmentOwner,
                    onSend: (_, _, {onAccepted}) => true,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  if (loadImages) {
    // Resolve real file I/O before the widget's fake clock starts a decode.
    await tester.runAsync(() async {
      final image = FileImage(File('assets/icons/logo.png'));
      await image.evict();
      await precacheImage(image, tester.element(find.byType(ChatInput)));
    });
  }
  final container = ProviderScope.containerOf(
    tester.element(find.byType(ChatInput)),
  );
  container
      .read(pendingPasteAttachmentsProvider(_testAttachmentOwner).notifier)
      .state = _attachments(
    count,
  );
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
}

void _expectCentered(WidgetTester tester, PickedAttachment attachment) {
  final thumbnail = tester.getRect(_thumbnail(attachment));
  final strip = find
      .descendant(
        of: find.byType(ChatInput),
        matching: find.byWidgetPredicate((w) {
          if (w is! DecoratedBox || w.decoration is! BoxDecoration) {
            return false;
          }
          final border = (w.decoration as BoxDecoration).border;
          return border is Border &&
              border.top.width == 1 &&
              border.left.style == BorderStyle.none &&
              border.right.style == BorderStyle.none &&
              border.bottom.style == BorderStyle.none;
        }),
      )
      .first;
  final dividerBottom = tester.getRect(strip).top + 1;
  final cardTop = tester.getRect(find.byType(ComposerCardFrame)).top;
  expect(
    thumbnail.top - dividerBottom,
    closeTo(cardTop - thumbnail.bottom, .001),
    reason: 'The thumbnail must have equal space above and below.',
  );
  final remove = find.byKey(ValueKey('attachment-remove-${attachment.path}'));
  final target = tester.getRect(remove);
  expect(target.width, greaterThanOrEqualTo(44));
  expect(target.height, greaterThanOrEqualTo(44));
  final tray = tester.getRect(find.byType(AttachmentPreview));
  expect(target.top, greaterThanOrEqualTo(tray.top));
  expect(target.bottom, lessThanOrEqualTo(tray.bottom));
  final badge = tester.getRect(
    find.descendant(
      of: remove,
      matching: find.byWidgetPredicate(
        (w) =>
            w is Container &&
            w.constraints?.maxWidth == 20 &&
            w.constraints?.maxHeight == 20,
      ),
    ),
  );
  expect(badge.left, greaterThanOrEqualTo(target.left));
  expect(badge.top, greaterThanOrEqualTo(target.top));
  expect(badge.right, lessThanOrEqualTo(target.right));
  expect(badge.bottom, lessThanOrEqualTo(target.bottom));
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final width in [344.0, 412.0, 820.0, 1440.0]) {
    for (final direction in TextDirection.values) {
      for (final count in [1, 2, 12]) {
        _testWidgets(
          'centered attachments width=$width ${direction.name} count=$count',
          (tester) async {
            await _mount(
              tester,
              width: width,
              direction: direction,
              count: count,
              dark: count == 2,
              reduceMotion: count != 12,
            );
            final attachments = _attachments(count);
            expect(
              tester
                  .widget<AttachmentPreview>(find.byType(AttachmentPreview))
                  .attachments
                  .length,
              count,
              reason: 'Every fixture attachment must be accepted.',
            );
            _expectCentered(tester, attachments.first);
            if (count > 1) _expectCentered(tester, attachments[1]);
            if (count == 12) {
              final list = find.descendant(
                of: find.byType(AttachmentPreview),
                matching: find.byType(ListView),
              );
              await tester.drag(
                list,
                Offset(direction == TextDirection.ltr ? -2200 : 2200, 0),
              );
              await tester.pump(const Duration(seconds: 1));
              await tester.pump(const Duration(seconds: 1));
              _expectCentered(tester, attachments.last);
            }
            final remove = find.byKey(
              ValueKey('attachment-remove-${attachments.last.path}'),
            );
            if (count < 12) {
              // The small visible badge must be tappable too, including its overhang.
              final target = tester.getRect(remove);
              await tester.tapAt(
                Offset(
                  direction == TextDirection.ltr
                      ? target.right - 2
                      : target.left + 2,
                  target.top + 2,
                ),
              );
              await tester.pump();
              expect(
                tester
                    .widget<AttachmentPreview>(find.byType(AttachmentPreview))
                    .attachments
                    .length,
                count - 1,
              );
            }
            expect(tester.takeException(), isNull);
          },
        );
      }
    }
  }

  for (final route in [null, RuntimeRoute.v2Agent, RuntimeRoute.v2Plain]) {
    _testWidgets('empty chat has no Image or Files chips for $route', (
      tester,
    ) async {
      await initTestPreferences();
      await tester.pumpWidget(
        createTestApp(
          overrides: [runtimeComposerRouteProvider.overrideWithValue(route)],
          child: const Scaffold(body: EmptyStatePillRow()),
        ),
      );
      await tester.pump();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(EmptyStatePillRow)),
      )!;
      expect(find.text(l10n.image), findsNothing);
      expect(find.text(l10n.files), findsNothing);
      if (route == RuntimeRoute.v2Plain) {
        await tester.tap(find.text(l10n.web));
        await tester.pump();
        expect(
          ProviderScope.containerOf(
            tester.element(find.byType(EmptyStatePillRow)),
          ).read(runtimePlainWebSearchProvider),
          isTrue,
        );
      } else {
        expect(tester.getSize(find.byType(EmptyStatePillRow)), Size.zero);
      }
    });
  }

  _testWidgets('composer plus still offers images, camera and files', (
    tester,
  ) async {
    await _mount(tester, width: 412, direction: TextDirection.ltr, count: 0);
    final l10n = AppLocalizations.of(tester.element(find.byType(ChatInput)))!;
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.chatAddToChatButton)),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(find.text(l10n.photos), findsOneWidget);
    expect(find.text(l10n.camera), findsOneWidget);
    expect(find.text(l10n.files), findsOneWidget);
  });

  _testWidgets('file tile stays readable at 200% text', (tester) async {
    await _mount(
      tester,
      width: 412,
      direction: TextDirection.rtl,
      count: 2,
      scale: 2,
    );
    _expectCentered(tester, _attachments(2)[1]);
    expect(find.text('PDF'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  _testWidgets('keyboard can focus and remove an attachment', (tester) async {
    await _mount(tester, width: 1440, direction: TextDirection.ltr, count: 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(
      tester
          .widget<AttachmentPreview>(find.byType(AttachmentPreview))
          .attachments,
      isEmpty,
    );
  });

  _testWidgets('slash hints do not uncenter the attachments', (tester) async {
    await _mount(tester, width: 412, direction: TextDirection.ltr, count: 2);
    await tester.enterText(
      find.byKey(const ValueKey(ScenarioKeys.chatInput)),
      '/',
    );
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.byKey(const ValueKey('runtime-composer-autocomplete')),
      findsOneWidget,
    );
    _expectCentered(tester, _attachments(2).first);
  });

  _testWidgets('a lone file is centered too', (tester) async {
    await _mount(tester, width: 820, direction: TextDirection.rtl, count: 0);
    final attachment = _attachments(2).last;
    ProviderScope.containerOf(tester.element(find.byType(ChatInput)))
        .read(pendingPasteAttachmentsProvider(_testAttachmentOwner).notifier)
        .state = [
      attachment,
    ];
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    _expectCentered(tester, attachment);
  });

  for (final width in [412.0, 820.0, 1440.0]) {
    for (final direction in TextDirection.values) {
      for (final dark in [false, true]) {
        _testWidgets('attachment golden $width ${direction.name} dark=$dark', (
          tester,
        ) async {
          await _mount(
            tester,
            width: width,
            direction: direction,
            count: 2,
            dark: dark,
            loadImages: true,
          );
          await tester.pump();
          _expectCentered(tester, _attachments(2).first);
          await expectLater(
            find.byKey(const ValueKey('composer-attachment-golden')),
            matchesGoldenFile(
              'goldens/composer_attachments_${width.toInt()}_${direction.name}_${dark ? 'dark' : 'light'}.png',
            ),
          );
        });
      }
    }
  }
}
