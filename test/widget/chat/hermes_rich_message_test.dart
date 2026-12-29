// SPDX-License-Identifier: MIT
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/providers/chat_service_providers.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/assistant_remote_image.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/diagram_block.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_rich_message_content.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_sender_mark.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status_provider.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/composer_card_frame.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/hermes_send_fixture.dart';
import '../../helpers/test_app.dart';

import 'helpers/hermes_rich_message_fixture.dart';

const richCaptureEnabled = bool.fromEnvironment('HERMES_RICH_CAPTURE');
const richCaptureArabicFontDirectory = String.fromEnvironment(
  'HERMES_ARABIC_FONT_DIR',
);
const richCaptureRootKey = ValueKey('hermes-rich-capture-root');
const _captureFontRequirement =
    'HERMES_RICH_CAPTURE=true requires HERMES_ARABIC_FONT_DIR to point to '
    'the approved directory containing NotoSansArabic-Regular.ttf and '
    'NotoSansArabic-Bold.ttf.';
const _approvedArabicFontHashes = <String, String>{
  'NotoSansArabic-Regular.ttf':
      '504d7407d86875acf7d04dfaa0fd7524d0b8797723bc4aa18022f29db25b0b6e',
  'NotoSansArabic-Bold.ttf':
      'ded6fc7359ca36d15d7aab9ef0c066e21ce48b26a069994d6602fa2cb9a1b952',
};

final class _DelayedHermesRepository extends Mock
    implements HermesMessengerRepository, HermesRichMessengerRepository {
  _DelayedHermesRepository(this.delegate);

  final DriftHermesMessengerRepository delegate;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  HermesTranscriptWindow openTranscriptWindow(
    int conversationId,
    int pageSize,
  ) => delegate.openTranscriptWindow(conversationId, pageSize);

  @override
  Stream<List<HermesConversationMessage>> watchRichConversationMessages(
    int conversationId, {
    int? limit,
  }) => delegate.watchRichConversationMessages(conversationId, limit: limit);

  @override
  Stream<HermesConversationDelivery> watchConversationDelivery(
    int conversationId,
  ) => delegate.watchConversationDelivery(conversationId);

  @override
  Future<HermesConversationBinding> loadConversationBinding(
    int conversationId,
  ) => delegate.loadConversationBinding(conversationId);

  @override
  Future<void> markConversationRead(
    int conversationId, {
    required DateTime readThrough,
  }) => delegate.markConversationRead(conversationId, readThrough: readThrough);

  @override
  Future<HermesQueuedText> queueReply({
    required int conversationId,
    required int targetLocalMessageId,
    required String text,
  }) async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return delegate.queueReply(
      conversationId: conversationId,
      targetLocalMessageId: targetLocalMessageId,
      text: text,
    );
  }

  @override
  Future<HermesQueuedText> queueText({
    required int conversationId,
    required String text,
  }) => delegate.queueText(conversationId: conversationId, text: text);
}

Future<ByteData> _loadApprovedCaptureFont(String fileName) async {
  if (richCaptureArabicFontDirectory.isEmpty) {
    throw StateError(_captureFontRequirement);
  }
  final file = File.fromUri(
    Directory(richCaptureArabicFontDirectory).uri.resolve(fileName),
  );
  if (!await file.exists()) throw StateError(_captureFontRequirement);
  final bytes = await file.readAsBytes();
  final actualHash = sha256.convert(bytes).toString();
  final expectedHash = _approvedArabicFontHashes[fileName]!;
  if (actualHash != expectedHash) {
    throw StateError(
      'Hermes rich capture font $fileName has SHA-256 $actualHash; '
      'expected $expectedHash.',
    );
  }
  return ByteData.sublistView(Uint8List.fromList(bytes));
}

Future<void> _loadRichCaptureFonts() async {
  final loader = FontLoader('HermesRichArabic')
    ..addFont(_loadApprovedCaptureFont('NotoSansArabic-Regular.ttf'))
    ..addFont(_loadApprovedCaptureFont('NotoSansArabic-Bold.ttf'));
  await loader.load();
}

Future<void> _capture(WidgetTester tester, String name) async {
  if (!richCaptureEnabled) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(richCaptureRootKey),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('Hermes rich capture was empty');
      final directory = Directory('build/hermes-rich-provenance-correction');
      await directory.create(recursive: true);
      await File(
        '${directory.path}/$name',
      ).writeAsBytes(data.buffer.asUint8List(), flush: true);
    } finally {
      image.dispose();
    }
  });
}

bool _focusIsInside(Finder target) {
  final focusedContext = FocusManager.instance.primaryFocus?.context;
  return focusedContext != null &&
      find
          .ancestor(
            of: find.byElementPredicate(
              (element) => identical(element, focusedContext),
            ),
            matching: target,
          )
          .evaluate()
          .isNotEmpty;
}

Future<void> _keyboardActivate(WidgetTester tester, Finder target) async {
  var focused = _focusIsInside(target);
  for (var step = 0; step < 80 && !focused; step++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    focused = _focusIsInside(target);
  }
  expect(focused, isTrue, reason: 'Could not focus $target');
  await tester.sendKeyEvent(LogicalKeyboardKey.enter);
  await tester.pumpAndSettle();
}

void _expectUsableAction(WidgetTester tester, Finder action, double bottom) {
  final rect = tester.getRect(action);
  expect(rect.width, greaterThanOrEqualTo(44));
  expect(rect.height, greaterThanOrEqualTo(44));
  expect(rect.left, greaterThanOrEqualTo(0));
  expect(rect.right, lessThanOrEqualTo(tester.view.physicalSize.width / 2));
  expect(rect.top, greaterThanOrEqualTo(0));
  expect(rect.bottom, lessThanOrEqualTo(bottom));
}

Future<void> _disposeScreen(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUpAll(() async {
    await loadDesignGoldenFonts();
    if (richCaptureEnabled) await _loadRichCaptureFonts();
    await initTestPreferences();
  });

  testWidgets('only assistant markdown renders native UI without remote media', (
    tester,
  ) async {
    const body =
        'Summary.\n```ui\n{"type":"chart","kind":"bar","labels":["A"],"series":[{"name":"Count","values":[3]}]}\n```\n![remote](https://example.test/image.png)\n```mermaid\ngraph TD; A-->B\n```';
    for (final role in [MessageRole.assistant, MessageRole.user]) {
      for (final format in HermesTextFormat.values) {
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: HermesRichMessageContent(
                promptOwner: Object(),
                message: HermesConversationMessage(
                  message: Message(
                    id: 7,
                    conversationId: 3,
                    content: body,
                    role: role,
                    status: MessageStatus.sent,
                    createdAt: DateTime(2026),
                    webSearchUsed: false,
                    localRevision: 1,
                    pendingSync: false,
                    isDeleted: false,
                  ),
                  textFormat: format,
                  reply: null,
                  reactions: const [],
                  relayBinding: null,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(
          find.byType(UiBlockView),
          role == MessageRole.assistant && format == HermesTextFormat.markdown
              ? findsOneWidget
              : findsNothing,
        );
        expect(find.byType(AssistantRemoteImage), findsNothing);
        expect(find.byType(DiagramBlockWidget), findsNothing);
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets('wide RTL Hermes chat centres its transcript and composer', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    PlatformUI.debugIsDesktopOverride = true;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);

    await tester.pumpWidget(
      fixture.app(locale: const Locale('ar'), desktopEmbedded: true),
    );
    await tester.pumpAndSettle();

    final history = tester.getRect(find.byType(HermesMessageHistory));
    final column = tester.getRect(
      find.byKey(ValueKey('hermes-message-frame-${fixture.newestMessageId}')),
    );
    final card = tester.getRect(find.byType(ComposerCardFrame));
    expect(column.width, AppLayout.chatMeasure - 32);
    expect(column.center.dx, closeTo(history.center.dx, 1));
    expect(card.width, AppLayout.chatMeasure);
    expect(card.center.dx, closeTo(history.center.dx, 1));
    expect(column.left - card.left, 16);
    await _disposeScreen(tester);
  });

  testWidgets('Hermes gutter wheel scrolls the full-pane history', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    PlatformUI.debugIsDesktopOverride = true;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);
    await tester.pumpWidget(fixture.app(desktopEmbedded: true));
    await tester.pumpAndSettle();
    final history = tester.getRect(find.byType(HermesMessageHistory));
    final scrollable = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byKey(const ValueKey('hermes-message-history')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    final before = scrollable.position.pixels;
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(
      pointer.hover(Offset(history.left + 60, 300)),
    );
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -300)));
    await tester.pumpAndSettle();
    expect(scrollable.position.pixels, greaterThan(before));
    await _disposeScreen(tester);
  });

  testWidgets(
    'production rich route trusts metadata and applies authoritative clears',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(tester: tester);
      addTearDown(fixture.dispose);
      await tester.pumpWidget(fixture.app());
      await tester.pumpAndSettle();

      expect(find.byType(SelectionArea), findsOneWidget);
      expect(find.text('✓'), findsOneWidget);
      expect(find.text('♥'), findsOneWidget);
      expect(
        tester
            .getSemantics(
              find.byKey(const ValueKey('hermes-reaction-hermes-✓')),
            )
            .label,
        'Hermes reacted with ✓',
      );
      expect(
        tester
            .getSemantics(
              find.byKey(const ValueKey('hermes-reaction-hermes-♥')),
            )
            .label,
        'Hermes reacted with ♥',
      );
      expect(
        find.byKey(const ValueKey('hermes-reply-preview-rich-message-0')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
      await tester.pumpAndSettle();
      final search = find.descendant(
        of: find.byType(ConversationSearchBar),
        matching: find.byType(TextField),
      );
      await tester.enterText(search, 'needle');
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .searchNavigationTarget
            ?.messageId,
        fixture.newestMessageId,
      );

      await fixture.repository.applyRemoteEventBatch(
        gatewayId: 'rich-gateway',
        nextCursor: 26,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.edit,
            channelId: 'rich-channel',
            eventId: 'rich-event-24-edit',
            relayMessageId: 'rich-message-24',
            sequence: 26,
            direction: HermesMessageDirection.inbound,
            text: 'Updated full Markdown keeps the **needle** after streaming.',
            createdAt: DateTime.utc(2026, 1, 2, 1),
            metadata: const HermesRichEventMetadata(
              version: 2,
              textFormat: HermesTextFormat.markdown,
              replyToRelayMessageId: HermesMetadataField.present(null),
              reactions: HermesMetadataField.present([]),
            ),
          ),
        ],
      );
      await tester.pumpAndSettle();

      expect(tester.widget<TextField>(search).controller!.text, 'needle');
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .searchNavigationTarget
            ?.messageId,
        fixture.newestMessageId,
      );
      expect(
        find.byKey(
          ValueKey('hermes-search-highlight-${fixture.newestMessageId}'),
        ),
        findsOneWidget,
      );
      expect(find.text('✓'), findsNothing);
      expect(find.text('♥'), findsNothing);
      expect(
        find.byKey(const ValueKey('hermes-reply-preview-rich-message-0')),
        findsNothing,
      );
      await _disposeScreen(tester);
    },
  );

  testWidgets(
    'legacy-looking text stays literal while saved Markdown is safe',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(tester: tester);
      addTearDown(fixture.dispose);
      await tester.pumpWidget(
        fixture.app(
          searchTarget: SearchNavigationTarget(
            conversationId: fixture.conversation.id,
            messageId: fixture.firstMessageId,
            query: '**This stays literal**',
          ),
        ),
      );
      await tester.pumpAndSettle();
      final literal = find.byKey(
        ValueKey('hermes-search-highlight-${fixture.firstMessageId}'),
      );
      expect(literal, findsOneWidget);
      expect(
        tester.widget<Text>(literal).textSpan!.toPlainText(),
        contains('{"format":"markdown"} **This stays literal**'),
      );

      await tester.pumpWidget(
        fixture.app(
          searchTarget: SearchNavigationTarget(
            conversationId: fixture.conversation.id,
            messageId: fixture.complexMessageId,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hermes-rich-image-placeholder')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('hermes-rich-code-mermaid')),
        findsOneWidget,
      );
      expect(find.textContaining('graph TD'), findsOneWidget);
      expect(find.byType(SelectionArea), findsOneWidget);
      await _disposeScreen(tester);
    },
  );

  testWidgets('a bounded long received message renders in full', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);
    final full = 'LONG-BEGIN\n${'x'.padRight(8980, 'x')}\nLONG-END';
    expect(full.length, 9000);
    await fixture.repository.applyRemoteEventBatch(
      gatewayId: 'rich-gateway',
      nextCursor: 26,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'rich-channel',
          eventId: 'long-display-event',
          relayMessageId: 'long-display-message',
          sequence: 26,
          direction: HermesMessageDirection.inbound,
          text: full,
          createdAt: DateTime.utc(2026, 1, 2, 1),
        ),
      ],
    );
    final messages = await fixture.repository
        .watchRichConversationMessages(fixture.conversation.id)
        .first;
    final localId = messages
        .singleWhere(
          (entry) =>
              entry.relayBinding?.relayMessageId == 'long-display-message',
        )
        .message
        .id;

    await tester.pumpWidget(
      fixture.app(
        searchTarget: SearchNavigationTarget(
          conversationId: fixture.conversation.id,
          messageId: localId,
          query: 'LONG-END',
        ),
      ),
    );
    await tester.pumpAndSettle();

    final highlighted = find.byKey(
      ValueKey('hermes-search-highlight-$localId'),
    );
    expect(highlighted, findsOneWidget);
    final rendered = tester.widget<Text>(highlighted).textSpan!.toPlainText();
    expect(rendered.replaceAll('\u200B', ''), full);
    expect(tester.takeException(), isNull);
    await _disposeScreen(tester);
  });

  testWidgets(
    'reply cancel preserves draft and successful send uses queueReply',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      addTearDown(fixture.dispose);
      await tester.pumpWidget(fixture.app());
      await tester.pumpAndSettle();
      final reply = find.byKey(
        ValueKey('hermes-reply-${fixture.newestMessageId}'),
      );
      await tester.tap(reply);
      await tester.pump();
      const draft = 'Draft survives cancel before the real reply is queued.';
      final field = find.byKey(const ValueKey('hermes-text-field'));
      await tester.enterText(field, draft);
      final cancel = find.byKey(const ValueKey('hermes-cancel-reply'));
      await tester.tap(cancel);
      await tester.pump();
      expect(tester.widget<TextField>(field).controller!.text, draft);
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);

      await tester.tap(reply);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await settleHermesSend(tester);
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const ValueKey('hermes-reply-banner')), findsNothing);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      final savedReply = await (fixture.db.select(
        fixture.db.messages,
      )..where((row) => row.content.equals(draft))).getSingle();
      final savedBinding = await (fixture.db.select(
        fixture.db.hermesMessageBindings,
      )..where((row) => row.localMessageId.equals(savedReply.id))).getSingle();
      final savedRichState =
          await (fixture.db.select(fixture.db.hermesMessageRichStates)
                ..where((row) => row.messageBindingId.equals(savedBinding.id)))
              .getSingle();
      expect(savedRichState.replyToRelayMessageId, 'rich-message-24');
      await _disposeScreen(tester);
    },
  );

  testWidgets('the reply banner quotes an answer without its buttons block', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);
    await (fixture.db.update(
      fixture.db.messages,
    )..where((row) => row.id.equals(fixture.newestMessageId))).write(
      const MessagesCompanion(
        content: Value(
          'Pick one.\n\n```buttons\n[{"text":"A","send":"/pick a"}]\n```',
        ),
      ),
    );
    await tester.pumpWidget(fixture.app());
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey('hermes-reply-${fixture.newestMessageId}')),
    );
    await tester.pumpAndSettle();

    final banner = find.byKey(const ValueKey('hermes-reply-banner'));
    expect(
      find.descendant(of: banner, matching: find.text('Pick one.')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: banner, matching: find.textContaining('buttons')),
      findsNothing,
    );
    await _disposeScreen(tester);
  });

  testWidgets('removed reply target is explicit and keeps the scoped draft', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    addTearDown(fixture.dispose);
    await tester.pumpWidget(fixture.app());
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey('hermes-reply-${fixture.newestMessageId}')),
    );
    const draft = 'Do not silently downgrade this intended reply.';
    final field = find.byKey(const ValueKey('hermes-text-field'));
    await tester.enterText(field, draft);
    await (fixture.db.delete(
      fixture.db.messages,
    )..where((row) => row.id.equals(fixture.newestMessageId))).go();
    await tester.pumpAndSettle();
    expect(find.text('Original message unavailable'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await settleHermesSend(tester);
    await tester.pumpAndSettle();
    expect(
      find.text(
        'The original message is no longer available. '
        'Send a new message instead.',
      ),
      findsOneWidget,
    );
    expect(tester.widget<TextField>(field).controller!.text, draft);
    expect(find.byKey(const ValueKey('hermes-reply-banner')), findsOneWidget);
    await _disposeScreen(tester);
  });

  testWidgets('generic transient status is scoped outside the transcript', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);
    await tester.pumpWidget(fixture.app());
    await tester.pumpAndSettle();
    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.typing,
        expiresAt: DateTime.now().add(const Duration(seconds: 5)),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('Hermes is typing…'), findsOneWidget);
    expect(
      tester
          .widget<ButtonStyleButton>(
            find.byKey(const ValueKey('hermes-live-stop')),
          )
          .onPressed,
      isNull,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('hermes-message-history')),
        matching: find.byKey(const ValueKey('hermes-transient-status')),
      ),
      findsNothing,
    );
    expect(find.textContaining('%'), findsNothing);
    fixture.transientStore.accept(
      const HermesTransientStatusClear(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('hermes-transient-status')), findsNothing);
    await _disposeScreen(tester);
  });

  group('live status notice', () {
    const noticeKey = ValueKey('hermes-transient-status');

    HermesTransientStatusActive typing() => HermesTransientStatusActive(
      gatewayId: 'rich-gateway',
      channelId: 'rich-channel',
      kind: HermesTransientStatusKind.typing,
      expiresAt: DateTime.now().add(const Duration(minutes: 1)),
    );

    const clear = HermesTransientStatusClear(
      gatewayId: 'rich-gateway',
      channelId: 'rich-channel',
    );

    testWidgets('fades out, inert, when its status ends', (tester) async {
      final fixture = await HermesRichTestFixture.create(tester: tester);
      addTearDown(fixture.dispose);
      await tester.pumpWidget(fixture.app(reducedMotion: false));
      await tester.pumpAndSettle();
      fixture.transientStore.accept(typing());
      // Delivery, the build that starts the switch, then the ticker's own
      // first frame: only after that does time move the animation.
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump(AppMotion.med);
      expect(find.byKey(noticeKey), findsOneWidget);

      IgnorePointer gate() => tester.widget<IgnorePointer>(
        find
            .ancestor(
              of: find.byKey(noticeKey),
              matching: find.byType(IgnorePointer),
            )
            .first,
      );
      expect(gate().ignoring, isFalse);

      fixture.transientStore.accept(clear);
      // Delivery and the build that starts the exit, then the ticker's first
      // frame, then time.
      await tester.pump();
      await tester.pump();
      await tester.pump();
      await tester.pump(AppMotion.fast);

      // Still on screen, part-way out, and no longer answering touches,
      // focus, or the screen reader.
      expect(find.byKey(noticeKey), findsOneWidget);
      final fade = tester.widget<FadeTransition>(
        find
            .ancestor(
              of: find.byKey(noticeKey),
              matching: find.byType(FadeTransition),
            )
            .first,
      );
      expect(fade.opacity.value, greaterThan(0));
      expect(fade.opacity.value, lessThan(1));
      expect(gate().ignoring, isTrue);
      expect(
        tester
            .widget<ExcludeSemantics>(
              find
                  .ancestor(
                    of: find.byKey(noticeKey),
                    matching: find.byType(ExcludeSemantics),
                  )
                  .first,
            )
            .excluding,
        isTrue,
      );

      await tester.pump(AppMotion.med);
      expect(find.byKey(noticeKey), findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('disappears at once with reduced motion', (tester) async {
      final fixture = await HermesRichTestFixture.create(tester: tester);
      addTearDown(fixture.dispose);
      await tester.pumpWidget(fixture.app());
      await tester.pumpAndSettle();
      fixture.transientStore.accept(typing());
      await tester.pump();
      await tester.pump();
      expect(find.byKey(noticeKey), findsOneWidget);

      fixture.transientStore.accept(clear);
      await tester.pump();
      expect(find.byKey(noticeKey), findsNothing);
      await _disposeScreen(tester);
    });

    testWidgets('draws the same sender mark as the transcript header', (
      tester,
    ) async {
      final fixture = await HermesRichTestFixture.create(tester: tester);
      addTearDown(fixture.dispose);
      await tester.pumpWidget(fixture.app());
      await tester.pumpAndSettle();
      fixture.transientStore.accept(typing());
      await tester.pump();
      await tester.pump();

      final inHeader = find.descendant(
        of: find.byKey(const ValueKey('hermes-message-history')),
        matching: find.byType(HermesSenderMark),
      );
      final inNotice = find.descendant(
        of: find.byKey(noticeKey),
        matching: find.byType(HermesSenderMark),
      );
      expect(inHeader, findsWidgets);
      expect(inNotice, findsOneWidget);

      Container box(Finder mark) => tester.widget<Container>(
        find.descendant(of: mark, matching: find.byType(Container)).first,
      );
      Text initial(Finder mark) => tester.widget<Text>(
        find.descendant(of: mark, matching: find.text('H')),
      );
      final header = inHeader.first;
      expect(tester.getSize(inNotice), tester.getSize(header));
      expect(box(inNotice).decoration, box(header).decoration);
      expect(initial(inNotice).data, initial(header).data);
      expect(initial(inNotice).style, initial(header).style);
      await _disposeScreen(tester);
    });
  });

  testWidgets('conversation replacement clears reply and old-channel status', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);
    final nextBinding = await fixture.repository.bindChannel(
      gatewayId: 'rich-gateway',
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      channelId: 'second-channel',
      displayName: 'Second Hermes channel',
    );
    await fixture.repository.applyRemoteEventBatch(
      gatewayId: 'rich-gateway',
      nextCursor: 26,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'second-channel',
          eventId: 'second-channel-event',
          relayMessageId: 'second-channel-message',
          sequence: 26,
          direction: HermesMessageDirection.inbound,
          text: 'Second channel has its own isolated transcript.',
          createdAt: DateTime.utc(2026, 1, 3),
        ),
      ],
    );
    await tester.pumpWidget(fixture.app());
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey('hermes-reply-${fixture.newestMessageId}')),
    );
    fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.typing,
        expiresAt: DateTime.now().add(const Duration(seconds: 5)),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('hermes-reply-banner')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('hermes-transient-status')),
      findsOneWidget,
    );
    final observedStatuses = <HermesTransientStatus?>[];
    final statusSubscription = fixture.transientStore
        .watch(gatewayId: 'rich-gateway', channelId: 'rich-channel')
        .listen(observedStatuses.add);
    addTearDown(statusSubscription.cancel);
    await tester.pump();
    expect(observedStatuses.last, isNotNull);

    await tester.pumpWidget(
      createTestApp(
        overrides: fixture.overrides,
        child: AppCanvas(
          child: ChatScreen(conversationId: nextBinding.conversationId),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('Second channel has its own isolated transcript.'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('hermes-reply-banner')), findsNothing);
    expect(find.byKey(const ValueKey('hermes-transient-status')), findsNothing);
    expect(observedStatuses.last, isNull);
    await _disposeScreen(tester);
  });

  testWidgets(
    'account repository replacement fences reused IDs and a late reply result',
    (tester) async {
      final first = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final second = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      final delayed = _DelayedHermesRepository(first.repository);
      expect(second.newestMessageId, first.newestMessageId);
      addTearDown(() {
        if (!delayed.release.isCompleted) delayed.release.complete();
      });
      final overrides = <Override>[
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ...first.reviewOverrides,
        databaseProvider.overrideWithValue(first.db),
        conversationRepositoryProvider.overrideWithValue(
          ConversationRepositoryImpl(first.db),
        ),
        hermesMessengerRepositoryProvider.overrideWithValue(delayed),
        hermesRichMessengerRepositoryProvider.overrideWithValue(delayed),
        hermesTransientStatusStoreProvider.overrideWithValue(
          first.transientStore,
        ),
        appLifecycleServiceProvider.overrideWithValue(first.lifecycle),
      ];
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: AppCanvas(
            child: ChatScreen(conversationId: first.conversation.id),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(ValueKey('hermes-reply-${first.newestMessageId}')),
      );
      const draft = 'A late old-account result must not clear this draft.';
      final field = find.byKey(const ValueKey('hermes-text-field'));
      await tester.enterText(field, draft);
      first.transientStore.accept(
        HermesTransientStatusActive(
          gatewayId: 'rich-gateway',
          channelId: 'rich-channel',
          kind: HermesTransientStatusKind.working,
          expiresAt: DateTime.now().add(const Duration(seconds: 5)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('Hermes is working…'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await settleHermesSend(tester);
      await tester.pump();
      expect(delayed.entered.isCompleted, isTrue);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
        listen: false,
      );
      container.updateOverrides([
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ...first.reviewOverrides,
        databaseProvider.overrideWithValue(first.db),
        conversationRepositoryProvider.overrideWithValue(
          ConversationRepositoryImpl(first.db),
        ),
        hermesMessengerRepositoryProvider.overrideWithValue(second.repository),
        hermesRichMessengerRepositoryProvider.overrideWithValue(
          second.repository,
        ),
        hermesTransientStatusStoreProvider.overrideWithValue(
          first.transientStore,
        ),
        appLifecycleServiceProvider.overrideWithValue(first.lifecycle),
      ]);
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const ValueKey('hermes-reply-banner')), findsNothing);
      expect(
        find.byKey(const ValueKey('hermes-transient-status')),
        findsNothing,
      );
      expect(tester.widget<TextField>(field).controller!.text, draft);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      delayed.release.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, draft);
      expect(find.byKey(const ValueKey('hermes-reply-banner')), findsNothing);
      expect(
        await (second.db.select(
          second.db.messages,
        )..where((row) => row.content.equals(draft))).get(),
        isEmpty,
      );
      expect(
        await (first.db.select(
          first.db.messages,
        )..where((row) => row.content.equals(draft))).get(),
        hasLength(1),
      );
      await _disposeScreen(tester);
    },
  );

  testWidgets(
    'Arabic 320x640 route keeps real reply controls above the keyboard',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(tester: tester);
      addTearDown(fixture.dispose);
      WidgetController.hitTestWarningShouldBeFatal = true;
      addTearDown(() => WidgetController.hitTestWarningShouldBeFatal = false);
      tester.view.physicalSize = const Size(640, 1280);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final baseTheme = AppTheme.fromSeed(
        AccentPresets.all.last.color,
        Brightness.dark,
      );
      final theme = richCaptureEnabled
          ? baseTheme.copyWith(
              textTheme: baseTheme.textTheme.apply(
                fontFamilyFallback: const ['HermesRichArabic'],
              ),
              primaryTextTheme: baseTheme.primaryTextTheme.apply(
                fontFamilyFallback: const ['HermesRichArabic'],
              ),
            )
          : baseTheme;
      await tester.pumpWidget(
        fixture.app(
          theme: theme,
          locale: const Locale('ar'),
          textScale: 2,
          keyboardInset: 240,
          captureKey: richCaptureRootKey,
        ),
      );
      await tester.pumpAndSettle();
      const usableBottom = 400.0;
      final reply = find.byKey(
        ValueKey('hermes-reply-${fixture.newestMessageId}'),
      );
      _expectUsableAction(tester, reply, usableBottom);
      final preview = find.byKey(
        const ValueKey('hermes-reply-preview-rich-message-0'),
      );
      await tester.ensureVisible(preview);
      await tester.pumpAndSettle();
      expect(preview.hitTestable(), findsOneWidget);
      _expectUsableAction(tester, preview, usableBottom);
      await _capture(tester, 'hermes-rich-rtl-large-text-preview-320x640.png');
      await tester.tap(preview);
      await tester.pumpAndSettle();
      final firstMessageText = find.textContaining('This stays literal');
      expect(firstMessageText, findsOneWidget);
      tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .controller
          .scrollToBottom();
      await tester.pumpAndSettle();
      expect(reply, findsOneWidget);
      await _keyboardActivate(tester, reply);
      final cancel = find.byKey(const ValueKey('hermes-cancel-reply'));
      final send = find.byKey(const ValueKey('hermes-send-button'));
      _expectUsableAction(tester, cancel, usableBottom);
      _expectUsableAction(tester, send, usableBottom);
      await tester.enterText(
        find.byKey(const ValueKey('hermes-text-field')),
        'رد تجريبي يبقى واضحًا فوق لوحة المفاتيح',
      );
      await _capture(tester, 'hermes-rich-arabic-keyboard-reply-320x640.png');
      await _keyboardActivate(tester, cancel);
      expect(find.byKey(const ValueKey('hermes-reply-banner')), findsNothing);
      await _keyboardActivate(tester, send);
      expect(find.byKey(const ValueKey('hermes-reply-banner')), findsNothing);
      expect(tester.takeException(), isNull);
      await _disposeScreen(tester);
    },
  );

  testWidgets('capture representative accent and reduced-motion extremes', (
    tester,
  ) async {
    if (!richCaptureEnabled) return;
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);
    for (final scenario
        in <({Size size, ThemeData theme, bool desktop, String fileName})>[
          (
            size: const Size(412, 892),
            theme: AppTheme.fromSeed(
              AccentPresets.all.first.color,
              Brightness.light,
            ),
            desktop: false,
            fileName: 'hermes-rich-accent-light-reduced-412x892.png',
          ),
          (
            size: const Size(1280, 800),
            theme: AppTheme.fromSeed(
              AccentPresets.all.last.color,
              Brightness.dark,
            ),
            desktop: true,
            fileName: 'hermes-rich-accent-dark-reduced-1280x800.png',
          ),
        ]) {
      tester.view.physicalSize = scenario.size;
      tester.view.devicePixelRatio = 1;
      PlatformUI.debugIsDesktopOverride = scenario.desktop;
      await tester.pumpWidget(
        fixture.app(
          theme: scenario.theme,
          desktopEmbedded: scenario.desktop,
          reducedMotion: true,
          captureKey: richCaptureRootKey,
        ),
      );
      await tester.pumpAndSettle();
      await _capture(tester, scenario.fileName);
      await _disposeScreen(tester);
    }
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    PlatformUI.debugIsDesktopOverride = null;
  });

  testWidgets(
    'complex fixture stays local, selectable, and horizontally scrollable',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(tester: tester);
      addTearDown(fixture.dispose);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);

      for (final scenario
          in <
            ({
              Size size,
              double textScale,
              bool desktop,
              ThemeData theme,
              String prefix,
            })
          >[
            (
              size: const Size(412, 892),
              textScale: 1.35,
              desktop: false,
              theme: AppTheme.fromSeed(
                AccentPresets.all.first.color,
                Brightness.light,
              ),
              prefix: 'hermes-rich-complex-mobile-large-text-412x892',
            ),
            (
              size: const Size(1280, 800),
              textScale: 1,
              desktop: true,
              theme: AppTheme.fromSeed(
                AccentPresets.all.last.color,
                Brightness.dark,
              ),
              prefix: 'hermes-rich-complex-desktop-1280x800',
            ),
          ]) {
        tester.view.physicalSize = scenario.size;
        tester.view.devicePixelRatio = 1;
        PlatformUI.debugIsDesktopOverride = scenario.desktop;
        await tester.pumpWidget(
          fixture.app(
            theme: scenario.theme,
            textScale: scenario.textScale,
            desktopEmbedded: scenario.desktop,
            searchTarget: SearchNavigationTarget(
              conversationId: fixture.conversation.id,
              messageId: fixture.complexMessageId,
            ),
            captureKey: richCaptureRootKey,
          ),
        );
        await tester.pumpAndSettle();

        final complex = find.byKey(
          ValueKey('hermes-rich-content-${fixture.complexMessageId}'),
        );
        final code = find.descendant(
          of: complex,
          matching: find.byKey(const ValueKey('hermes-rich-code-dart')),
        );
        final mermaid = find.descendant(
          of: complex,
          matching: find.byKey(const ValueKey('hermes-rich-code-mermaid')),
        );
        final blockedImage = find.descendant(
          of: complex,
          matching: find.byKey(const ValueKey('hermes-rich-image-placeholder')),
        );
        expect(
          find.ancestor(of: complex, matching: find.byType(SelectionArea)),
          findsOneWidget,
        );
        expect(find.text('Privacy'), findsOneWidget);
        expect(code, findsOneWidget);
        expect(mermaid, findsOneWidget);
        expect(blockedImage, findsOneWidget);
        expect(find.byType(DiagramBlockWidget), findsNothing);
        expect(find.byType(AssistantRemoteImage), findsNothing);

        await Scrollable.ensureVisible(
          tester.element(code),
          alignment: 0.55,
          duration: Duration.zero,
        );
        await tester.pumpAndSettle();
        final tableHeader = find.text('ITEM');
        for (
          var adjustment = 0;
          adjustment < 4 && tester.getRect(tableHeader).top < 56;
          adjustment++
        ) {
          await tester.dragFrom(
            Offset(scenario.size.width / 2, scenario.size.height / 2),
            const Offset(0, 180),
          );
          await tester.pumpAndSettle();
        }
        final horizontalScrollable = find.descendant(
          of: code,
          matching: find.byType(Scrollable),
        );
        final horizontalState = tester.state<ScrollableState>(
          horizontalScrollable,
        );
        expect(horizontalState.position.maxScrollExtent, greaterThan(0));
        expect(horizontalScrollable.hitTestable(), findsOneWidget);
        await tester.drag(horizontalScrollable, const Offset(-120, 0));
        await tester.pumpAndSettle();
        expect(horizontalState.position.pixels, greaterThan(0));
        expect(tester.getRect(tableHeader).top, greaterThanOrEqualTo(56));
        expect(
          tester.getRect(blockedImage).bottom,
          lessThan(scenario.size.height - 96),
        );
        expect(tester.takeException(), isNull);
        await _capture(tester, '${scenario.prefix}-all-content.png');
        await _disposeScreen(tester);
      }
    },
  );

  testWidgets('only a plain assistant question offers the reply hint', (
    tester,
  ) async {
    Message plain(String content, MessageRole role) => Message(
      id: 7,
      conversationId: 3,
      content: content,
      role: role,
      status: MessageStatus.sent,
      createdAt: DateTime(2026, 9, 18),
      webSearchUsed: false,
      localRevision: 1,
      pendingSync: false,
      isDeleted: false,
    );
    Widget app(String content, MessageRole role, HermesTextFormat format) =>
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: HermesRichMessageContent(
              message: HermesConversationMessage(
                message: plain(content, role),
                textFormat: format,
                reply: null,
                reactions: const [],
                relayBinding: null,
              ),
              promptOwner: Object(),
            ),
          ),
        );
    final hint = find.byKey(const ValueKey('hermes-question-reply-hint'));

    await tester.pumpWidget(
      app('❓ Which ones apply?', MessageRole.assistant, HermesTextFormat.plain),
    );
    await tester.pump();
    expect(hint, findsOneWidget);
    expect(find.text('Reply below to answer'), findsOneWidget);
    // The hint reads the raw text, but the stock glyph is never drawn.
    expect(find.byIcon(AppIcons.helpOutline), findsOneWidget);
    expect(find.textContaining('❓'), findsNothing);

    await tester.pumpWidget(
      app('❓ Which ones apply?', MessageRole.user, HermesTextFormat.plain),
    );
    await tester.pump();
    expect(hint, findsNothing);
    expect(find.byIcon(AppIcons.helpOutline), findsNothing);

    await tester.pumpWidget(
      app(
        '❓ Which ones apply?',
        MessageRole.assistant,
        HermesTextFormat.markdown,
      ),
    );
    await tester.pump();
    expect(hint, findsNothing);

    await tester.pumpWidget(
      app('Which ones apply?', MessageRole.assistant, HermesTextFormat.plain),
    );
    await tester.pump();
    expect(hint, findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('a prompt body shows the question icon, never the glyph', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesRichMessageContent(
            message: HermesConversationMessage(
              message: Message(
                id: 11,
                conversationId: 3,
                content: '❓ Which ones apply?',
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                createdAt: DateTime(2026, 9, 18),
                webSearchUsed: false,
                localRevision: 1,
                pendingSync: false,
                isDeleted: false,
              ),
              textFormat: HermesTextFormat.plain,
              reply: null,
              reactions: const [],
              relayBinding: null,
              prompt: HermesPrompt(
                body: '❓ Which ones apply?',
                promptId: 'abcdef.12345678',
                kind: HermesPromptKind.clarify,
                options: const [
                  HermesPromptOption(id: 'c0', label: 'A'),
                  HermesPromptOption(id: 'c1', label: 'B'),
                  HermesPromptOption(
                    id: 'other',
                    label: '✏️ Other (type your answer)',
                  ),
                ],
                state: HermesPromptState.open,
                ownerEvidence: HermesPromptOwnerEvidence.matching,
                selectedOptionId: null,
              ),
            ),
            promptOwner: Object(),
          ),
        ),
      ),
    );
    await tester.pump();

    // The card's own tile carries the question icon; the body only drops
    // stock's glyph, so the icon is not drawn twice.
    expect(find.byIcon(AppIcons.helpOutline), findsOneWidget);
    expect(tester.widget<Icon>(find.byIcon(AppIcons.helpOutline)).size, 18.0);
    expect(find.textContaining('❓'), findsNothing);
    expect(find.bySemanticsLabel('Which ones apply?'), findsOneWidget);

    handle.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('the transcript filter is memoized on list identity', (
    tester,
  ) async {
    HermesConversationMessage entry(int id) => HermesConversationMessage(
      message: Message(
        id: id,
        conversationId: 3,
        content: 'body $id',
        role: id.isEven ? MessageRole.user : MessageRole.assistant,
        status: MessageStatus.sent,
        createdAt: DateTime(2026, 9, 18, 10, id),
        webSearchUsed: false,
        localRevision: 1,
        pendingSync: false,
        isDeleted: false,
      ),
      textFormat: HermesTextFormat.plain,
      reply: null,
      reactions: const [],
      relayBinding: null,
    );
    final first = List<HermesConversationMessage>.unmodifiable([
      entry(1),
      entry(2),
      entry(3),
    ]);
    final controller = HermesMessageHistoryController();
    var revision = 0;
    late StateSetter redraw;
    var source = first;

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              redraw = setState;
              // No key: the element (and therefore the memo) must survive the
              // parent rebuild, which is exactly what is under test.
              return HermesMessageHistory(
                messages: const [],
                richMessages: source,
                controller: controller,
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final id in [1, 2, 3]) {
      expect(
        find.byKey(ValueKey('hermes-message-$id'), skipOffstage: false),
        findsOneWidget,
      );
    }

    // Same list instance through a parent rebuild: the memo must be reused
    // and the rendered transcript must be unchanged.
    redraw(() => revision++);
    await tester.pumpAndSettle();
    for (final id in [1, 2, 3]) {
      expect(
        find.byKey(ValueKey('hermes-message-$id'), skipOffstage: false),
        findsOneWidget,
      );
    }
    expect(
      find.byKey(const ValueKey('hermes-message-4'), skipOffstage: false),
      findsNothing,
    );

    // A NEW list instance with one appended message must invalidate the memo
    // and must still fire `didUpdateWidget`'s scroll-to-bottom.
    controller.scrollToBottom();
    await tester.pumpAndSettle();
    redraw(
      () => source = List<HermesConversationMessage>.unmodifiable([
        ...first,
        entry(4),
      ]),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('hermes-message-4'), skipOffstage: false),
      findsOneWidget,
    );
    expect(controller.isAtBottom, isTrue);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('growing the window pages older once and holds position', (
    tester,
  ) async {
    HermesConversationMessage entry(int id) => HermesConversationMessage(
      message: Message(
        id: id,
        conversationId: 3,
        content: 'body $id',
        role: id.isEven ? MessageRole.user : MessageRole.assistant,
        status: MessageStatus.sent,
        createdAt: DateTime(2026, 9, 18).add(Duration(minutes: id)),
        webSearchUsed: false,
        localRevision: 1,
        pendingSync: false,
        isDeleted: false,
      ),
      textFormat: HermesTextFormat.plain,
      reply: null,
      reactions: const [],
      relayBinding: null,
    );
    // The window is newest-anchored, so growing it prepends OLDER entries:
    // ids 201..400 first, then 1..400. Rendered index `i` is always the
    // i-th newest, so the same message keeps the same index across the grow.
    final window = List<HermesConversationMessage>.unmodifiable([
      for (var id = 201; id <= 400; id++) entry(id),
    ]);
    final grown = List<HermesConversationMessage>.unmodifiable([
      for (var id = 1; id <= 400; id++) entry(id),
    ]);
    final controller = HermesMessageHistoryController();
    var loadOlderCalls = 0;
    late StateSetter redraw;
    var source = window;

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              redraw = setState;
              return HermesMessageHistory(
                messages: const [],
                richMessages: source,
                controller: controller,
                // Pinned true across BOTH pumps: with a computed
                // `hasMoreOlder` the post-grow assertion would pass even
                // with the debounce removed, because the prop alone would
                // have stopped the trigger.
                hasMoreOlder: true,
                onLoadOlder: () => loadOlderCalls++,
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(loadOlderCalls, 0);

    // Jump to within the lead distance of the oldest loaded entry.
    controller.scrollToMessage(
      messageIndex: 4,
      messageCount: window.length,
      duration: Duration.zero,
    );
    await tester.pumpAndSettle();
    expect(loadOlderCalls, 1);

    // Still one grow while the same list is mounted: the trigger debounces.
    await tester.drag(
      find.byKey(const ValueKey('hermes-message-history')),
      const Offset(0, 40),
    );
    await tester.pumpAndSettle();
    expect(loadOlderCalls, 1);

    final anchor = find.byKey(const ValueKey('hermes-message-205'));
    expect(anchor, findsOneWidget);
    final before = tester.getTopLeft(anchor);
    redraw(() => source = grown);
    await tester.pumpAndSettle();

    expect(anchor, findsOneWidget);
    expect(tester.getTopLeft(anchor), before);
    expect(controller.isAtBottom, isFalse);
    expect(loadOlderCalls, 1);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('a saturated window still follows a new newest message', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    late StateSetter redraw;
    var source = List<HermesConversationMessage>.unmodifiable([
      for (var id = 201; id <= 230; id++) _transcriptEntry(id),
    ]);

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              redraw = setState;
              return HermesMessageHistory(
                messages: const [],
                richMessages: source,
                controller: controller,
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final pinnedToBottom = tester.getRect(
      find.byKey(const ValueKey('hermes-message-230')),
    );

    // Nudge off the exact bottom by less than one bubble: still "at bottom"
    // for the auto-scroll guard, but no longer at offset zero, so a missing
    // `scrollToBottom()` leaves the next message hanging below the fold.
    await tester.drag(
      find.byKey(const ValueKey('hermes-message-history')),
      const Offset(0, 40),
    );
    await tester.pumpAndSettle();
    expect(controller.isAtBottom, isTrue);
    expect(
      tester.getRect(find.byKey(const ValueKey('hermes-message-230'))).bottom,
      greaterThan(pinnedToBottom.bottom),
    );

    // A saturated newest-anchored window drops the oldest and appends the
    // newest, so the LENGTH never changes when a message arrives.
    redraw(
      () => source = List<HermesConversationMessage>.unmodifiable([
        for (var id = 202; id <= 231; id++) _transcriptEntry(id),
      ]),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('hermes-message-231')), findsOneWidget);
    expect(
      tester.getRect(find.byKey(const ValueKey('hermes-message-231'))).bottom,
      pinnedToBottom.bottom,
    );
    expect(controller.isAtBottom, isTrue);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('a saturated window does not jump when scrolled up', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    late StateSetter redraw;
    var source = List<HermesConversationMessage>.unmodifiable([
      for (var id = 201; id <= 230; id++) _transcriptEntry(id),
    ]);

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              redraw = setState;
              return HermesMessageHistory(
                messages: const [],
                richMessages: source,
                controller: controller,
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    controller.scrollToMessage(
      messageIndex: 5,
      messageCount: source.length,
      duration: Duration.zero,
    );
    await tester.pumpAndSettle();
    expect(controller.isAtBottom, isFalse);

    redraw(
      () => source = List<HermesConversationMessage>.unmodifiable([
        for (var id = 202; id <= 231; id++) _transcriptEntry(id),
      ]),
    );
    await tester.pumpAndSettle();

    expect(controller.isAtBottom, isFalse);
    expect(find.byKey(const ValueKey('hermes-message-231')), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}

HermesConversationMessage _transcriptEntry(int id) => HermesConversationMessage(
  message: Message(
    id: id,
    conversationId: 3,
    content: 'body $id',
    role: id.isEven ? MessageRole.user : MessageRole.assistant,
    status: MessageStatus.sent,
    createdAt: DateTime(2026, 9, 18).add(Duration(minutes: id)),
    webSearchUsed: false,
    localRevision: 1,
    pendingSync: false,
    isDeleted: false,
  ),
  textFormat: HermesTextFormat.plain,
  reply: null,
  reactions: const [],
  relayBinding: null,
);
