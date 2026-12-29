// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

const controlsCaptureEnabled = bool.fromEnvironment('HERMES_CONTROLS_CAPTURE');
const _arabicFontDirectory = String.fromEnvironment('HERMES_ARABIC_FONT_DIR');
const _emojiFontName = 'NotoColorEmoji.ttf';
const _emojiFontHash =
    '9fd0a3d0ce84d77e3185dfbae77bd1abf3926aa49a032e354d076c4f17151f10';
const _arabicFontHashes = <String, String>{
  'NotoSansArabic-Regular.ttf':
      '504d7407d86875acf7d04dfaa0fd7524d0b8797723bc4aa18022f29db25b0b6e',
  'NotoSansArabic-Bold.ttf':
      'ded6fc7359ca36d15d7aab9ef0c066e21ce48b26a069994d6602fa2cb9a1b952',
};

Future<ByteData> _loadApprovedArabicFont(String name) async {
  if (_arabicFontDirectory.isEmpty) {
    throw StateError(
      'HERMES_CONTROLS_CAPTURE requires HERMES_ARABIC_FONT_DIR.',
    );
  }
  final file = File('$_arabicFontDirectory/$name');
  final bytes = await file.readAsBytes();
  final actual = sha256.convert(bytes).toString();
  if (actual != _arabicFontHashes[name]) {
    throw StateError('Unexpected golden Arabic font hash for $name: $actual');
  }
  return ByteData.sublistView(Uint8List.fromList(bytes));
}

Future<void> _loadArabicFonts() async {
  final loader = FontLoader('HermesControlsArabic');
  for (final name in _arabicFontHashes.keys) {
    loader.addFont(_loadApprovedArabicFont(name));
  }
  await loader.load();
  final emojiBytes = await File(
    '$_arabicFontDirectory/$_emojiFontName',
  ).readAsBytes();
  final emojiHash = sha256.convert(emojiBytes).toString();
  if (emojiHash != _emojiFontHash) {
    throw StateError('Unexpected golden emoji font hash: $emojiHash');
  }
  await (FontLoader('HermesControlsEmoji')..addFont(
        Future<ByteData>.value(
          ByteData.sublistView(Uint8List.fromList(emojiBytes)),
        ),
      ))
      .load();
}

final class _GoldenInteractiveMessenger implements HermesInteractiveMessenger {
  @override
  Future<HermesPromptAnswerActionResult> answerPrompt({
    required int promptLocalMessageId,
    required String optionId,
  }) async => const HermesPromptAnswerActionResult(
    state: HermesPromptAnswerActionState.submitted,
    answerId: 'golden-answer',
  );

  @override
  Future<HermesLiveStopResult> requestLiveStop({
    required int conversationId,
  }) async => const HermesLiveStopResult(
    state: HermesLiveStopState.requested,
    clientActionId: 'golden-stop',
  );
}

HermesPrompt _longPrompt({bool stockPencil = false}) => HermesPrompt(
  body:
      'Choose how Hermes should continue this authenticated request. The exact '
      'relay wording stays readable and wraps without covering the composer.',
  promptId: 'abcdef.12345678',
  promptVersion: 'a' * 64,
  multiSelect: true,
  kind: HermesPromptKind.clarify,
  options: [
    const HermesPromptOption(
      id: 'c0',
      label: 'Continue with the privacy-preserving local analysis only',
    ),
    const HermesPromptOption(
      id: 'c1',
      label: 'Pause and explain every remaining step before continuing',
    ),
    const HermesPromptOption(
      id: 'c2',
      label: 'Save the current result and leave the remaining work queued',
    ),
    const HermesPromptOption(
      id: 'c3',
      label: 'Return to the parent conversation with no additional action',
    ),
    HermesPromptOption(
      id: 'other',
      label: stockPencil
          ? '✏️ Other (type your answer)'
          : 'Other (type your answer)',
    ),
  ],
  state: HermesPromptState.open,
  ownerEvidence: HermesPromptOwnerEvidence.matching,
  selectedOptionId: null,
);

Future<void> _captureControls(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  final renderBoundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(boundary),
  );
  await tester.runAsync(() async {
    final image = await renderBoundary.toImage(pixelRatio: 1);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('Hermes controls capture was empty.');
      final directory = Directory('build/hermes-controls-capture');
      await directory.create(recursive: true);
      await File(
        '${directory.path}/$name',
      ).writeAsBytes(data.buffer.asUint8List(), flush: true);
    } finally {
      image.dispose();
    }
  });
}

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    if (controlsCaptureEnabled) await _loadArabicFonts();
    await initTestPreferences();
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('${brightness.name} ${formFactor.name} Hermes controls', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        PlatformUI.debugIsDesktopOverride = formFactor.isDesktop;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        final fixture = await HermesRichTestFixture.create();
        final repository = ControlledHermesRepository(fixture.repository);
        const identity = LocalDataIdentity.guest();
        final actions = HermesInteractiveMessengerActions(
          identity: identity,
          repository: repository,
          partition: LocalDataPartitionState.ready(identity),
          partitionAccess: LocalDataPartitionAccess.ready,
          messenger: _GoldenInteractiveMessenger(),
          ownsAuthority: () => true,
        );
        final scope = hermesChatScope(
          repository,
          repository,
          fixture.transientStore,
          interactiveMessengerActions: actions,
        );
        final boundary = GlobalKey();
        final baseTheme = AppTheme.fromSeed(
          brightness == Brightness.light
              ? AccentPresets.all.first.color
              : AccentPresets.all.last.color,
          brightness,
        );
        final theme = baseTheme;
        const locale = Locale('en');
        final textScale = formFactor.isDesktop ? 1.0 : 2.0;

        await tester.pumpWidget(
          ProviderScope(
            overrides: hermesRichOverrides(
              fixture,
              repository,
              repository,
              chatScope: scope,
            ),
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              locale: locale,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              theme: theme,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(textScale),
                  disableAnimations: true,
                  accessibleNavigation: true,
                ),
                child: Directionality(
                  textDirection: formFactor.isDesktop
                      ? TextDirection.ltr
                      : TextDirection.rtl,
                  child: RepaintBoundary(key: boundary, child: child!),
                ),
              ),
              home: formFactor.isDesktop
                  ? Scaffold(
                      body: AppCanvas(
                        child: ChatScreen(
                          conversationId: fixture.conversation.id,
                          desktopEmbedded: true,
                        ),
                      ),
                    )
                  : AppCanvas(
                      child: ChatScreen(
                        conversationId: fixture.conversation.id,
                      ),
                    ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final newest = fixture.richMessages.last;
        repository.emitRich([
          ...fixture.richMessages.take(fixture.richMessages.length - 1),
          HermesConversationMessage(
            message: newest.message,
            textFormat: HermesTextFormat.plain,
            reply: newest.reply,
            reactions: newest.reactions,
            relayBinding: newest.relayBinding,
            prompt: _longPrompt(),
          ),
        ]);
        repository.emitDelivery(availableDelivery());
        fixture.transientStore.accept(
          HermesTransientStatusActive(
            gatewayId: 'rich-gateway',
            channelId: 'rich-channel',
            kind: HermesTransientStatusKind.working,
            expiresAt: DateTime.now().add(const Duration(minutes: 5)),
          ),
        );
        await pumpHermesFrames(tester);
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .controller
            .scrollToBottom();
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('hermes-prompt-own-answer')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('hermes-prompt-option-other')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('hermes-command-help-button')),
          findsOneWidget,
        );
        // Every clarify now answers with tick boxes, the own-answer field and
        // Send; the `other` escape lives inside the field.
        final promptTargets = <Finder>[
          find.text(_longPrompt().body),
          for (final option in _longPrompt().options)
            if (option.id != 'other')
              find.byKey(ValueKey('hermes-prompt-check-${option.id}')),
          find.byKey(const ValueKey('hermes-prompt-own-answer')),
          find.byKey(const ValueKey('hermes-prompt-multi-send')),
        ];
        for (final target in promptTargets) {
          expect(target, findsOneWidget);
          await tester.ensureVisible(target);
          await tester.pump();
          final rect = tester.getRect(target);
          expect(rect.bottom, greaterThan(0));
          expect(rect.top, lessThan(formFactor.logicalSize.height));
        }
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .controller
            .scrollToBottom();
        await tester.pumpAndSettle();
        final stop = find.byKey(const ValueKey('hermes-live-stop'));
        expect(stop, findsOneWidget);
        expect(tester.getSemantics(stop).label, 'Stop');
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byKey(boundary),
          matchesGoldenFile(
            'goldens/hermes_controls_${brightness.name}_${formFactor.name}.png',
          ),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
        await repository.dispose();
        await fixture.dispose();
        await tester.pump(const Duration(milliseconds: 1));
      });
    }
  }

  for (final (brightness, form, scale) in [
    (Brightness.light, DesignGoldenFormFactor.mobile, 1.0),
    (Brightness.dark, DesignGoldenFormFactor.mobile, 1.0),
    (Brightness.light, DesignGoldenFormFactor.desktop, 1.0),
    (Brightness.dark, DesignGoldenFormFactor.desktop, 1.0),
    (Brightness.light, DesignGoldenFormFactor.mobile, 2.0),
  ]) {
    final suffix =
        '${brightness.name}_${form.name}${scale == 2 ? '_text2' : ''}';
    testWidgets('Hermes review banner $suffix', (tester) async {
      prepareDesignGoldenViewport(tester, form);
      PlatformUI.debugIsDesktopOverride = form.isDesktop;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final fixture = await HermesRichTestFixture.create();
      addTearDown(fixture.dispose);
      await fixture.db
          .update(fixture.db.hermesOutboxItems)
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.needsReview),
              firstAttemptAt: Value(DateTime.utc(2025, 11)),
              reasonCode: const Value(
                HermesOutboxReasonCode.retryWindowExpired,
              ),
            ),
          );
      final boundary = GlobalKey();
      final screen = AppCanvas(
        child: ChatScreen(
          conversationId: fixture.conversation.id,
          desktopEmbedded: form.isDesktop,
        ),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: fixture.overrides,
          theme: AppTheme.fromSeed(
            brightness == Brightness.light
                ? AccentPresets.all.first.color
                : AccentPresets.all.last.color,
            brightness,
          ),
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                disableAnimations: true,
                accessibleNavigation: true,
                textScaler: TextScaler.linear(scale),
              ),
              child: RepaintBoundary(
                key: boundary,
                child: form.isDesktop ? Scaffold(body: screen) : screen,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(
          '2 older messages need review before this chat can send more.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('hermes-review-button')));
      await tester.pumpAndSettle();
      expect(
        find
            .byKey(
              ValueKey('hermes-delivery-detail-${fixture.queuedMessageId}'),
            )
            .hitTestable(),
        findsOneWidget,
      );
      expect(
        find
            .byKey(ValueKey('hermes-cancel-${fixture.queuedMessageId}'))
            .hitTestable(),
        findsOneWidget,
      );
      expect(
        find
            .byKey(ValueKey('hermes-send-again-${fixture.queuedMessageId}'))
            .hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(boundary),
        matchesGoldenFile('goldens/hermes_review_banner_$suffix.png'),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });
  }

  testWidgets('approved Arabic controls capture', (tester) async {
    if (!controlsCaptureEnabled) return;
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    PlatformUI.debugIsDesktopOverride = false;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    final fixture = await HermesRichTestFixture.create();
    final repository = ControlledHermesRepository(fixture.repository);
    const identity = LocalDataIdentity.guest();
    final actions = HermesInteractiveMessengerActions(
      identity: identity,
      repository: repository,
      partition: LocalDataPartitionState.ready(identity),
      partitionAccess: LocalDataPartitionAccess.ready,
      messenger: _GoldenInteractiveMessenger(),
      ownsAuthority: () => true,
    );
    final scope = hermesChatScope(
      repository,
      repository,
      fixture.transientStore,
      interactiveMessengerActions: actions,
    );
    final boundary = GlobalKey();
    final baseTheme = AppTheme.fromSeed(
      AccentPresets.all.last.color,
      Brightness.dark,
    );
    final theme = baseTheme.copyWith(
      textTheme: baseTheme.textTheme.apply(
        fontFamilyFallback: const [
          'HermesControlsArabic',
          'HermesControlsEmoji',
        ],
      ),
      primaryTextTheme: baseTheme.primaryTextTheme.apply(
        fontFamilyFallback: const [
          'HermesControlsArabic',
          'HermesControlsEmoji',
        ],
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: hermesRichOverrides(
          fixture,
          repository,
          repository,
          chatScope: scope,
        ),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          locale: const Locale('ar'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: theme,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(2),
              disableAnimations: true,
              accessibleNavigation: true,
            ),
            child: RepaintBoundary(key: boundary, child: child!),
          ),
          home: AppCanvas(
            child: ChatScreen(conversationId: fixture.conversation.id),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final newest = fixture.richMessages.last;
    repository.emitRich([
      ...fixture.richMessages.take(fixture.richMessages.length - 1),
      HermesConversationMessage(
        message: newest.message,
        textFormat: HermesTextFormat.plain,
        reply: newest.reply,
        reactions: newest.reactions,
        relayBinding: newest.relayBinding,
        prompt: _longPrompt(stockPencil: true),
      ),
    ]);
    repository.emitDelivery(availableDelivery());
    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(minutes: 5)),
      ),
    );
    await pumpHermesFrames(tester);

    await tester.ensureVisible(find.text(_longPrompt(stockPencil: true).body));
    await tester.pump();
    await _captureControls(tester, boundary, 'hermes_controls_arabic_top.png');
    await tester.ensureVisible(
      find.byKey(const ValueKey('hermes-prompt-multi-send')),
    );
    await tester.pump();
    await _captureControls(
      tester,
      boundary,
      'hermes_controls_arabic_bottom.png',
    );
    await tester.tap(find.byKey(const ValueKey('hermes-command-help-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('hermes-insert-stop')), findsOneWidget);
    await _captureControls(
      tester,
      boundary,
      'hermes_controls_arabic_commands.png',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await repository.dispose();
    await fixture.dispose();
    await tester.pump(const Duration(milliseconds: 1));
  });
}
