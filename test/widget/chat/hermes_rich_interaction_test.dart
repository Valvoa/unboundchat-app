// SPDX-License-Identifier: MIT
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_action_target.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/chat/data/providers/chat_service_providers.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/hermes_send_fixture.dart';
import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_interaction_fixture.dart'
    show testHermesTranscriptWindow;
import 'helpers/hermes_rich_message_fixture.dart';

final class _HeldReplyRepository extends Mock
    implements HermesMessengerRepository, HermesRichMessengerRepository {
  _HeldReplyRepository(this.delegate);

  final DriftHermesMessengerRepository delegate;
  final entered = Completer<void>();
  final release = Completer<void>();
  final calls = <({int targetLocalMessageId, String text})>[];
  Object? failure;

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
    calls.add((targetLocalMessageId: targetLocalMessageId, text: text));
    if (!entered.isCompleted) entered.complete();
    await release.future;
    if (failure case final error?) throw error;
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
  }) async {
    calls.add((targetLocalMessageId: -1, text: text));
    if (!entered.isCompleted) entered.complete();
    await release.future;
    if (failure case final error?) throw error;
    return delegate.queueText(conversationId: conversationId, text: text);
  }

  @override
  Future<void> retryMessage(int localMessageId) =>
      delegate.retryMessage(localMessageId);

  @override
  Future<void> cancelMessage(int localMessageId) =>
      delegate.cancelMessage(localMessageId);

  @override
  Future<HermesQueuedText> sendMessageAgainAsNew(int localMessageId) =>
      delegate.sendMessageAgainAsNew(localMessageId);
}

final class _ControlledStreamRepository extends Mock
    implements HermesMessengerRepository, HermesRichMessengerRepository {
  _ControlledStreamRepository(this.delegate);

  final DriftHermesMessengerRepository delegate;
  final _richController =
      StreamController<List<HermesConversationMessage>>.broadcast();
  final _deliveryController =
      StreamController<HermesConversationDelivery>.broadcast();
  int retryCalls = 0;

  @override
  HermesTranscriptWindow openTranscriptWindow(
    int conversationId,
    int pageSize,
  ) => testHermesTranscriptWindow(_richController.stream);

  @override
  Stream<List<HermesConversationMessage>> watchRichConversationMessages(
    int conversationId, {
    int? limit,
  }) => _richController.stream;

  @override
  Stream<HermesConversationDelivery> watchConversationDelivery(
    int conversationId,
  ) => _deliveryController.stream;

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
  }) => delegate.queueReply(
    conversationId: conversationId,
    targetLocalMessageId: targetLocalMessageId,
    text: text,
  );

  @override
  Future<HermesQueuedText> queueText({
    required int conversationId,
    required String text,
  }) => delegate.queueText(conversationId: conversationId, text: text);

  @override
  Future<void> retryMessage(int localMessageId) {
    retryCalls++;
    return delegate.retryMessage(localMessageId);
  }

  @override
  Future<void> cancelMessage(int localMessageId) =>
      delegate.cancelMessage(localMessageId);

  @override
  Future<HermesQueuedText> sendMessageAgainAsNew(int localMessageId) =>
      delegate.sendMessageAgainAsNew(localMessageId);

  void emitRich(List<HermesConversationMessage> messages) {
    _richController.add(messages);
  }

  void emitDelivery(HermesConversationDelivery delivery) {
    _deliveryController.add(delivery);
  }

  Future<void> dispose() async {
    await _richController.close();
    await _deliveryController.close();
  }
}

List<Override> _overrides(
  HermesRichTestFixture fixture,
  HermesMessengerRepository messenger,
  HermesRichMessengerRepository rich,
) => [
  // ChatScreen observes connectivity to clear offline send notices.
  networkStatusProvider.overrideWithValue(NetworkStatus.online),
  ...fixture.reviewOverrides,
  databaseProvider.overrideWithValue(fixture.db),
  conversationRepositoryProvider.overrideWithValue(
    ConversationRepositoryImpl(fixture.db),
  ),
  hermesMessengerRepositoryProvider.overrideWithValue(messenger),
  hermesRichMessengerRepositoryProvider.overrideWithValue(rich),
  hermesTransientStatusStoreProvider.overrideWithValue(fixture.transientStore),
  appLifecycleServiceProvider.overrideWithValue(fixture.lifecycle),
];

Widget _app(
  HermesRichTestFixture fixture,
  HermesMessengerRepository messenger,
  HermesRichMessengerRepository rich, {
  ThemeData? theme,
  Locale locale = const Locale('en'),
}) => createTestApp(
  overrides: _overrides(fixture, messenger, rich),
  theme: theme,
  locale: locale,
  child: AppCanvas(child: ChatScreen(conversationId: fixture.conversation.id)),
);

Finder _reply(int localMessageId) =>
    find.byKey(ValueKey('hermes-reply-$localMessageId'));

Finder _field() => find.byKey(const ValueKey('hermes-text-field'));

Finder _searchField() => find.descendant(
  of: find.byType(ConversationSearchBar),
  matching: find.byType(TextField),
);

Future<void> _showNewest(WidgetTester tester) async {
  tester
      .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
      .controller
      .scrollToBottom();
  await tester.pumpAndSettle();
}

Future<void> _disposeScreen(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
  await tester.pump();
}

Future<void> _pumpFrames(WidgetTester tester, [int count = 4]) async {
  for (var frame = 0; frame < count; frame++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

List<HermesConversationMessage> _withNewestContent(
  HermesRichTestFixture fixture,
  String content,
) => _withMessageContent(fixture, fixture.newestMessageId, content);

List<HermesConversationMessage> _withMessageContent(
  HermesRichTestFixture fixture,
  int messageId,
  String content,
) => fixture.richMessages
    .map(
      (entry) => entry.message.id == messageId
          ? HermesConversationMessage(
              message: entry.message.copyWith(content: content),
              textFormat: entry.textFormat,
              reply: entry.reply,
              reactions: entry.reactions,
              relayBinding: entry.relayBinding,
            )
          : entry,
    )
    .toList(growable: false);

HermesConversationDelivery _delivery(HermesRichTestFixture fixture) =>
    HermesConversationDelivery(
      availability: HermesConversationAvailability.available,
      messages: {
        fixture.failedMessageId: HermesMessageDelivery(
          localMessageId: fixture.failedMessageId,
          status: HermesMessageDeliveryStatus.notSent,
          canRetry: true,
          canCancel: false,
        ),
      },
    );

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  const urlLauncherChannel = MethodChannel('plugins.flutter.io/url_launcher');
  final launcherCalls = <MethodCall>[];
  final platformCalls = <MethodCall>[];

  // These send tests start after the one-time disclosure was acknowledged.
  setUpAll(
    () => initTestPreferences(
      values: {HermesSimpleModeNoticeStore.storageKey: true},
    ),
  );
  setUp(() {
    launcherCalls.clear();
    platformCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(urlLauncherChannel, (call) async {
          launcherCalls.add(call);
          return true;
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          platformCalls.add(call);
          return null;
        });
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(urlLauncherChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets(
    'late send keeps a newer reply and search target in the same scope',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final repository = _HeldReplyRepository(fixture.repository);
      addTearDown(fixture.dispose);
      addTearDown(() {
        if (!repository.release.isCompleted) repository.release.complete();
      });
      await tester.pumpWidget(_app(fixture, repository, repository));
      await _pumpFrames(tester);
      await _showNewest(tester);

      // An INCOMING message: Reply only ever answers Hermes, so the owner's
      // own messages no longer carry the action.
      final newerTargetId = fixture.localIdsByRelayId['rich-message-22']!;
      await tester.tap(_reply(fixture.newestMessageId));
      await tester.enterText(
        find.byKey(const ValueKey('hermes-text-field')),
        'Original held reply',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await settleHermesSend(tester);
      await tester.pump();
      expect(repository.entered.isCompleted, isTrue);

      final history = tester.widget<HermesMessageHistory>(
        find.byType(HermesMessageHistory),
      );
      final targetIndex = history.richMessages!.indexWhere(
        (entry) => entry.message.id == newerTargetId,
      );
      history.controller.scrollToMessage(
        messageIndex: targetIndex,
        messageCount: history.richMessages!.length,
        duration: Duration.zero,
      );
      await _pumpFrames(tester);
      await tester.ensureVisible(_reply(newerTargetId));
      await tester.pump();
      await tester.tap(_reply(newerTargetId));
      await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
      await tester.pump();
      await tester.enterText(_searchField(), 'Representative Hermes');
      await tester.pump();
      final expectedNavigation = tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .searchNavigationTarget;
      expect(expectedNavigation, isNotNull);

      repository.release.complete();
      await _pumpFrames(tester);

      expect(
        repository.calls.single.targetLocalMessageId,
        fixture.newestMessageId,
      );
      expect(
        tester
            .widget<HermesChatInput>(find.byType(HermesChatInput))
            .replyTargetLocalMessageId,
        newerTargetId,
      );
      expect(find.byType(ConversationSearchBar), findsOneWidget);
      expect(
        tester.widget<TextField>(_searchField()).controller!.text,
        'Representative Hermes',
      );
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .searchNavigationTarget,
        isA<SearchNavigationTarget>()
            .having(
              (target) => target.messageId,
              'messageId',
              expectedNavigation!.messageId,
            )
            .having(
              (target) => target.query,
              'query',
              expectedNavigation.query,
            ),
      );
      final saved = await (fixture.db.select(
        fixture.db.messages,
      )..where((row) => row.content.equals('Original held reply'))).getSingle();
      final binding = await (fixture.db.select(
        fixture.db.hermesMessageBindings,
      )..where((row) => row.localMessageId.equals(saved.id))).getSingle();
      final richState = await (fixture.db.select(
        fixture.db.hermesMessageRichStates,
      )..where((row) => row.messageBindingId.equals(binding.id))).getSingle();
      expect(richState.replyToRelayMessageId, 'rich-message-24');
      await _disposeScreen(tester);
    },
  );

  testWidgets(
    'covered accepted reply settles exact intent once after returning',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final repository = _HeldReplyRepository(fixture.repository);
      addTearDown(fixture.dispose);
      addTearDown(() {
        if (!repository.release.isCompleted) repository.release.complete();
      });
      addTearDown(() => _disposeScreen(tester));
      await tester.pumpWidget(_app(fixture, repository, repository));
      await tester.pumpAndSettle();
      await _showNewest(tester);

      await tester.tap(_reply(fixture.newestMessageId));
      await tester.enterText(_field(), 'Covered accepted reply');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await settleHermesSend(tester);
      await tester.pump();
      expect(repository.entered.isCompleted, isTrue);

      final navigator = Navigator.of(tester.element(find.byType(ChatScreen)));
      unawaited(
        navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('covering send route')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      repository.release.complete();
      await _pumpFrames(tester);

      final hiddenInput = tester.widget<HermesChatInput>(
        find.byType(HermesChatInput, skipOffstage: false),
      );
      final hiddenField = tester.widget<TextField>(
        find.byKey(const ValueKey('hermes-text-field'), skipOffstage: false),
      );
      expect(hiddenField.controller!.text, isEmpty);
      expect(hiddenInput.replyTargetLocalMessageId, isNull);
      expect(
        tester
            .widget<HermesMessageHistory>(
              find.byType(HermesMessageHistory, skipOffstage: false),
            )
            .searchNavigationTarget,
        isNull,
      );

      final saved = await (fixture.db.select(
        fixture.db.messages,
      )..where((row) => row.content.equals('Covered accepted reply'))).get();
      expect(saved, hasLength(1));

      navigator.pop();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
      expect(
        tester
            .widget<HermesChatInput>(find.byType(HermesChatInput))
            .replyTargetLocalMessageId,
        isNull,
      );
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .searchNavigationTarget
            ?.messageId,
        saved.single.id,
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await settleHermesSend(tester);
      await tester.pump();
      expect(repository.calls, hasLength(1));
      await _disposeScreen(tester);
    },
  );

  testWidgets('paused accepted text settles exact intent once after resume', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    final repository = _HeldReplyRepository(fixture.repository);
    addTearDown(fixture.dispose);
    addTearDown(() {
      if (!repository.release.isCompleted) repository.release.complete();
    });
    addTearDown(() {
      if (tester.binding.lifecycleState != AppLifecycleState.resumed) {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
    });
    addTearDown(() => _disposeScreen(tester));
    await tester.pumpWidget(_app(fixture, repository, repository));
    await tester.pumpAndSettle();

    await tester.enterText(_field(), 'Paused accepted text');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await settleHermesSend(tester);
    await tester.pump();
    expect(repository.entered.isCompleted, isTrue);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    repository.release.complete();
    await _pumpFrames(tester);
    expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    final saved = await (fixture.db.select(
      fixture.db.messages,
    )..where((row) => row.content.equals('Paused accepted text'))).get();
    expect(saved, hasLength(1));
    expect(
      tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .searchNavigationTarget
          ?.messageId,
      saved.single.id,
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await settleHermesSend(tester);
    await tester.pump();
    expect(repository.calls, hasLength(1));
    await _disposeScreen(tester);
  });

  testWidgets(
    'covered timeout stays silent and exact accepted reply settles once',
    (tester) async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fixture = await HermesRichTestFixture.create(
        tester: tester,
        transferReview: true,
      );
      final repository = _HeldReplyRepository(fixture.repository);
      addTearDown(fixture.dispose);
      addTearDown(() {
        if (!repository.release.isCompleted) repository.release.complete();
      });
      addTearDown(() => _disposeScreen(tester));
      await tester.pumpWidget(_app(fixture, repository, repository));
      await tester.pumpAndSettle();
      await _showNewest(tester);

      await tester.tap(_reply(fixture.newestMessageId));
      await tester.enterText(_field(), 'Covered timed-out reply');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await settleHermesSend(tester);
      await tester.pump();
      expect(repository.entered.isCompleted, isTrue);

      final navigator = Navigator.of(tester.element(find.byType(ChatScreen)));
      unawaited(
        navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('timeout cover')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 7));
      await tester.pump();

      expect(find.text('timeout cover'), findsOneWidget);
      expect(
        find.text('The request timed out. Its result may be unknown.'),
        findsNothing,
      );
      final hiddenField = tester.widget<TextField>(
        find.byKey(const ValueKey('hermes-text-field'), skipOffstage: false),
      );
      final hiddenInput = tester.widget<HermesChatInput>(
        find.byType(HermesChatInput, skipOffstage: false),
      );
      final hiddenSend = tester.widget<ComposerActionTarget>(
        find.byKey(const ValueKey('hermes-send-button'), skipOffstage: false),
      );
      expect(hiddenField.controller!.text, 'Covered timed-out reply');
      expect(hiddenInput.replyTargetLocalMessageId, fixture.newestMessageId);
      expect(hiddenSend.onActivate, isNull);
      expect(repository.calls, hasLength(1));
      final timeoutLines = logLines
          .where(
            (line) =>
                line.contains('event=ui.guarded_action.timed_out') &&
                line.contains('timedOut=true'),
          )
          .toList(growable: false);
      expect(timeoutLines, hasLength(1));

      repository.release.complete();
      await _pumpFrames(tester);
      expect(hiddenField.controller!.text, isEmpty);
      expect(
        tester
            .widget<HermesChatInput>(
              find.byType(HermesChatInput, skipOffstage: false),
            )
            .replyTargetLocalMessageId,
        isNull,
      );
      expect(repository.calls, hasLength(1));

      navigator.pop();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
      expect(
        tester
            .widget<HermesChatInput>(find.byType(HermesChatInput))
            .replyTargetLocalMessageId,
        isNull,
      );
      final saved = await (fixture.db.select(
        fixture.db.messages,
      )..where((row) => row.content.equals('Covered timed-out reply'))).get();
      expect(saved, hasLength(1));
      expect(
        tester
            .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
            .searchNavigationTarget
            ?.messageId,
        saved.single.id,
      );
      await _disposeScreen(tester);
    },
  );

  testWidgets('covered late failure preserves draft without visible feedback', (
    tester,
  ) async {
    const privateFailure =
        'private-hermes-send-failure-sk-proj-never-log-this-value';
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    final repository = _HeldReplyRepository(fixture.repository)
      ..failure = StateError(privateFailure);
    addTearDown(fixture.dispose);
    addTearDown(() {
      if (!repository.release.isCompleted) repository.release.complete();
    });
    addTearDown(() => _disposeScreen(tester));
    await tester.pumpWidget(_app(fixture, repository, repository));
    await tester.pumpAndSettle();
    await _showNewest(tester);

    await tester.tap(_reply(fixture.newestMessageId));
    await tester.enterText(_field(), 'Retry after hidden failure');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await settleHermesSend(tester);
    await tester.pump();
    final navigator = Navigator.of(tester.element(find.byType(ChatScreen)));
    unawaited(
      navigator.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('failure cover')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    repository.release.complete();
    await _pumpFrames(tester);

    expect(find.text('Failed to send'), findsNothing);
    final failureLines = logLines
        .where((line) => line.contains('event=chat.send_message.failed'))
        .toList(growable: false);
    expect(failureLines, hasLength(1));
    expect(failureLines.single, contains('errorRuntimeType=StateError'));
    expect(failureLines.single, contains('timedOut=false'));
    expect(logLines.join('\n'), isNot(contains(privateFailure)));
    final hiddenField = tester.widget<TextField>(
      find.byKey(const ValueKey('hermes-text-field'), skipOffstage: false),
    );
    expect(hiddenField.controller!.text, 'Retry after hidden failure');
    expect(
      tester
          .widget<HermesChatInput>(
            find.byType(HermesChatInput, skipOffstage: false),
          )
          .replyTargetLocalMessageId,
      fixture.newestMessageId,
    );

    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.text('Failed to send'), findsNothing);
    expect(
      tester.widget<TextField>(_field()).controller!.text,
      'Retry after hidden failure',
    );
    expect(
      tester
          .widget<HermesChatInput>(find.byType(HermesChatInput))
          .replyTargetLocalMessageId,
      fixture.newestMessageId,
    );
    await _disposeScreen(tester);
  });

  testWidgets('visible late failure reports once and preserves feedback', (
    tester,
  ) async {
    const privateFailure =
        'private-visible-hermes-failure-ghp_never_log_this_value';
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    final repository = _HeldReplyRepository(fixture.repository)
      ..failure = StateError(privateFailure);
    addTearDown(fixture.dispose);
    addTearDown(() {
      if (!repository.release.isCompleted) repository.release.complete();
    });
    addTearDown(() => _disposeScreen(tester));
    await tester.pumpWidget(_app(fixture, repository, repository));
    await tester.pumpAndSettle();

    await tester.enterText(_field(), 'Visible failed draft');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await settleHermesSend(tester);
    await tester.pump();
    repository.release.complete();
    await _pumpFrames(tester);

    expect(find.text('Failed to send'), findsOneWidget);
    expect(
      tester.widget<TextField>(_field()).controller!.text,
      'Visible failed draft',
    );
    final failureLines = logLines
        .where((line) => line.contains('event=chat.send_message.failed'))
        .toList(growable: false);
    expect(failureLines, hasLength(1));
    expect(failureLines.single, contains('errorRuntimeType=StateError'));
    expect(failureLines.single, contains('timedOut=false'));
    expect(logLines.join('\n'), isNot(contains(privateFailure)));
    await _disposeScreen(tester);
  });

  testWidgets('cancel and reselect of the same reply beats an old completion', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    final repository = _HeldReplyRepository(fixture.repository);
    addTearDown(fixture.dispose);
    addTearDown(() {
      if (!repository.release.isCompleted) repository.release.complete();
    });
    await tester.pumpWidget(_app(fixture, repository, repository));
    await tester.pumpAndSettle();
    await _showNewest(tester);

    await tester.tap(_reply(fixture.newestMessageId));
    await tester.enterText(
      find.byKey(const ValueKey('hermes-text-field')),
      'Held same-target reply',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await settleHermesSend(tester);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-cancel-reply')));
    await tester.tap(_reply(fixture.newestMessageId));

    repository.release.complete();
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<HermesChatInput>(find.byType(HermesChatInput))
          .replyTargetLocalMessageId,
      fixture.newestMessageId,
    );
    await _disposeScreen(tester);
  });

  testWidgets('pending send cannot clear a newer draft reply or navigation', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    final repository = _HeldReplyRepository(fixture.repository);
    addTearDown(fixture.dispose);
    addTearDown(() {
      if (!repository.release.isCompleted) repository.release.complete();
    });
    await tester.pumpWidget(_app(fixture, repository, repository));
    await _pumpFrames(tester);
    await _showNewest(tester);

    await tester.tap(_reply(fixture.newestMessageId));
    await tester.enterText(
      find.byKey(const ValueKey('hermes-text-field')),
      'Timed out original reply',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await settleHermesSend(tester);
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    await tester.pump();
    expect(
      find.text('The request timed out. Its result may be unknown.'),
      findsNothing,
    );

    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    // An INCOMING message: Reply only ever answers Hermes.
    final newerTargetId = fixture.localIdsByRelayId['rich-message-22']!;
    final history = tester.widget<HermesMessageHistory>(
      find.byType(HermesMessageHistory),
    );
    final targetIndex = history.richMessages!.indexWhere(
      (entry) => entry.message.id == newerTargetId,
    );
    history.controller.scrollToMessage(
      messageIndex: targetIndex,
      messageCount: history.richMessages!.length,
      duration: Duration.zero,
    );
    await _pumpFrames(tester);
    await tester.ensureVisible(_reply(newerTargetId));
    await _pumpFrames(tester);
    await tester.tap(_reply(newerTargetId));
    await tester.enterText(
      find.byKey(const ValueKey('hermes-text-field')),
      'New draft after timeout',
    );
    await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
    await _pumpFrames(tester);
    await tester.enterText(_searchField(), 'searchable needle');
    await _pumpFrames(tester);
    final expectedNavigation = tester
        .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
        .searchNavigationTarget;

    repository.release.complete();
    await _pumpFrames(tester);

    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('hermes-text-field')))
          .controller!
          .text,
      'New draft after timeout',
    );
    expect(
      tester
          .widget<HermesChatInput>(find.byType(HermesChatInput))
          .replyTargetLocalMessageId,
      newerTargetId,
    );
    expect(find.byType(ConversationSearchBar), findsOneWidget);
    expect(
      tester
          .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
          .searchNavigationTarget,
      isA<SearchNavigationTarget>()
          .having(
            (target) => target.messageId,
            'messageId',
            expectedNavigation!.messageId,
          )
          .having((target) => target.query, 'query', expectedNavigation.query),
    );
    final saved =
        await (fixture.db.select(fixture.db.messages)
              ..where((row) => row.content.equals('Timed out original reply')))
            .getSingle();
    final binding = await (fixture.db.select(
      fixture.db.hermesMessageBindings,
    )..where((row) => row.localMessageId.equals(saved.id))).getSingle();
    final richState = await (fixture.db.select(
      fixture.db.hermesMessageRichStates,
    )..where((row) => row.messageBindingId.equals(binding.id))).getSingle();
    expect(richState.replyToRelayMessageId, 'rich-message-24');
    await _disposeScreen(tester);
  });

  testWidgets('replacement status store is cleared when the route exits', (
    tester,
  ) async {
    final first = await HermesRichTestFixture.create(tester: tester);
    final second = await HermesRichTestFixture.create(tester: tester);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    await tester.pumpWidget(_app(first, first.repository, first.repository));
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChatScreen)),
      listen: false,
    );
    container.updateOverrides(
      _overrides(second, second.repository, second.repository),
    );
    await tester.pumpAndSettle();

    final observed = <HermesTransientStatus?>[];
    final subscription = second.transientStore
        .watch(gatewayId: 'rich-gateway', channelId: 'rich-channel')
        .listen(observed.add);
    addTearDown(subscription.cancel);
    second.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('Hermes is working…'), findsOneWidget);
    expect(observed.last, isNotNull);

    await _disposeScreen(tester);

    expect(observed.last, isNull);
  });

  testWidgets(
    'replacement streams show no old transcript delivery or reply state',
    (tester) async {
      final first = await HermesRichTestFixture.create(tester: tester);
      final second = await HermesRichTestFixture.create(tester: tester);
      final firstRepository = _ControlledStreamRepository(first.repository);
      final secondRepository = _ControlledStreamRepository(second.repository);
      addTearDown(firstRepository.dispose);
      addTearDown(secondRepository.dispose);
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      expect(second.newestMessageId, first.newestMessageId);
      final firstMessages = _withNewestContent(first, 'PRIVATE A CONTENT');
      final secondMessages = _withNewestContent(second, 'PRIVATE B CONTENT');
      final firstDelivery = _delivery(first);
      final secondDelivery = _delivery(second);

      await tester.pumpWidget(_app(first, firstRepository, firstRepository));
      await tester.pumpAndSettle();
      firstRepository.emitRich(firstMessages);
      firstRepository.emitDelivery(firstDelivery);
      await tester.pumpAndSettle();
      await _showNewest(tester);
      expect(find.text('PRIVATE A CONTENT'), findsOneWidget);
      await tester.tap(_reply(first.newestMessageId));
      await tester.enterText(
        find.byKey(const ValueKey('hermes-text-field')),
        'Draft survives account replacement',
      );
      await tester.tap(find.byKey(const ValueKey('hermes-search-button')));
      await tester.pumpAndSettle();
      // The search bar renders only once the unbounded re-subscription has
      // emitted, so its match ordinals can never address a partial window.
      firstRepository.emitRich(firstMessages);
      await tester.pumpAndSettle();
      await tester.enterText(_searchField(), 'PRIVATE A');
      await _pumpFrames(tester);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
        listen: false,
      );
      container.updateOverrides(
        _overrides(first, secondRepository, secondRepository),
      );
      await _pumpFrames(tester);

      final waitingHistory = tester.widget<HermesMessageHistory>(
        find.byType(HermesMessageHistory),
      );
      expect(waitingHistory.richMessages, isEmpty);
      expect(waitingHistory.deliveryByMessageId, isEmpty);
      expect(
        find.textContaining('PRIVATE A CONTENT', findRichText: true),
        findsNothing,
      );
      expect(find.text('PRIVATE B CONTENT'), findsNothing);
      expect(
        find.byKey(ValueKey('hermes-retry-${first.failedMessageId}')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('hermes-reply-banner')), findsNothing);
      expect(find.byType(ConversationSearchBar), findsNothing);
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('hermes-text-field')))
            .controller!
            .text,
        'Draft survives account replacement',
      );

      firstRepository.emitRich(firstMessages);
      firstRepository.emitDelivery(firstDelivery);
      await _pumpFrames(tester, 2);
      expect(find.text('PRIVATE A CONTENT'), findsNothing);

      secondRepository.emitRich(secondMessages);
      secondRepository.emitDelivery(secondDelivery);
      await _pumpFrames(tester);
      await _showNewest(tester);
      expect(
        find.descendant(
          of: find.byKey(ValueKey('hermes-message-${second.newestMessageId}')),
          matching: find.text('PRIVATE B CONTENT'),
        ),
        findsOneWidget,
      );
      expect(find.text('PRIVATE A CONTENT'), findsNothing);
      final bHistory = tester.widget<HermesMessageHistory>(
        find.byType(HermesMessageHistory),
      );
      bHistory.controller.scrollToMessage(
        messageIndex: secondMessages.indexWhere(
          (entry) => entry.message.id == second.failedMessageId,
        ),
        messageCount: secondMessages.length,
        duration: Duration.zero,
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('hermes-retry-${second.failedMessageId}')),
        findsOneWidget,
      );
      bHistory.controller.scrollToBottom();
      await tester.pumpAndSettle();
      await tester.tap(_reply(second.newestMessageId));
      await tester.pump();
      expect(
        tester
            .widget<HermesChatInput>(find.byType(HermesChatInput))
            .replyTarget
            ?.message
            .content,
        'PRIVATE B CONTENT',
      );
      firstRepository.emitRich(firstMessages);
      firstRepository.emitDelivery(firstDelivery);
      await _pumpFrames(tester, 2);
      expect(
        find.descendant(
          of: find.byKey(ValueKey('hermes-message-${second.newestMessageId}')),
          matching: find.text('PRIVATE B CONTENT'),
        ),
        findsOneWidget,
      );
      expect(find.text('PRIVATE A CONTENT'), findsNothing);
      await _disposeScreen(tester);
    },
  );

  testWidgets('same-owner rebuild keeps history draft and reply', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(tester: tester);
    final repository = _ControlledStreamRepository(fixture.repository);
    addTearDown(repository.dispose);
    addTearDown(fixture.dispose);
    final messages = fixture.richMessages;
    final delivery = _delivery(fixture);
    await tester.pumpWidget(_app(fixture, repository, repository));
    await tester.pumpAndSettle();
    repository.emitRich(messages);
    repository.emitDelivery(delivery);
    await tester.pumpAndSettle();
    await _showNewest(tester);

    await tester.tap(_reply(fixture.newestMessageId));
    await tester.enterText(
      find.byKey(const ValueKey('hermes-text-field')),
      'Same owner draft',
    );
    repository.emitRich(messages);
    repository.emitDelivery(delivery);
    await tester.pump();

    expect(
      find.byKey(ValueKey('hermes-message-${fixture.newestMessageId}')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('hermes-reply-banner')), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('hermes-text-field')))
          .controller!
          .text,
      'Same owner draft',
    );
    await _disposeScreen(tester);
  });

  testWidgets('Reply uses readable foreground on the normal action surface', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);
    // Formerly the owner's outgoing message; Reply now belongs to Hermes
    // messages only, and the touch target only applies on touch.
    PlatformUI.debugIsDesktopOverride = false;
    final incomingId = fixture.newestMessageId;
    final accents = <({String name, Color color})>[
      (name: 'first', color: AccentPresets.all.first.color),
      (name: 'default', color: AccentPresets.defaultSeed),
      (name: 'last', color: AccentPresets.all.last.color),
    ];
    for (final accent in accents) {
      for (final brightness in Brightness.values) {
        final theme = AppTheme.fromSeed(accent.color, brightness);
        await tester.pumpWidget(
          _app(fixture, fixture.repository, fixture.repository, theme: theme),
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(_reply(incomingId));
        await tester.pumpAndSettle();
        final replyFinder = _reply(incomingId);
        final button = tester.widget<TextButton>(replyFinder);
        final foreground = button.style?.foregroundColor?.resolve({});
        expect(foreground, isNotNull);
        final background = tester.element(replyFinder).chroma.canvas;
        expect(
          AppChroma.contrastRatio(foreground!, background),
          greaterThanOrEqualTo(4.5),
          reason: '${accent.name} ${brightness.name}',
        );
        expect(tester.getSize(replyFinder).width, greaterThanOrEqualTo(44));
        expect(tester.getSize(replyFinder).height, greaterThanOrEqualTo(44));
      }
    }
    await _disposeScreen(tester);
  });

  testWidgets('German rich route omits an unlabeled code header', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(tester: tester);
    final repository = _ControlledStreamRepository(fixture.repository);
    addTearDown(repository.dispose);
    addTearDown(fixture.dispose);
    PlatformUI.debugIsDesktopOverride = true;
    final messages = _withMessageContent(fixture, fixture.complexMessageId, '''
## Codebeispiel

```
unlabeled_value = true;
```

```dart
final labeledValue = true;
```
''');
    await tester.pumpWidget(
      _app(
        fixture,
        repository,
        repository,
        locale: const Locale('de'),
        theme: AppTheme.light.copyWith(platform: TargetPlatform.linux),
      ),
    );
    await tester.pumpAndSettle();
    repository.emitRich([
      messages.singleWhere(
        (entry) => entry.message.id == fixture.complexMessageId,
      ),
    ]);
    repository.emitDelivery(_delivery(fixture));
    await tester.pumpAndSettle();

    expect(find.text('CODE'), findsNothing);
    expect(find.textContaining('unlabeled_value = true;'), findsOneWidget);
    expect(find.text('DART'), findsOneWidget);
    expect(find.textContaining('final labeledValue = true;'), findsOneWidget);
    expect(find.byType(SelectionArea), findsOneWidget);
    final unlabeledCode = find.textContaining('unlabeled_value = true;');
    await Scrollable.ensureVisible(
      tester.element(unlabeledCode),
      alignment: 0.5,
      duration: Duration.zero,
    );
    await tester.pumpAndSettle();
    expect(unlabeledCode.hitTestable(), findsOneWidget);
    await tester.tap(unlabeledCode);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    final clipboardCall = platformCalls.singleWhere(
      (call) => call.method == 'Clipboard.setData',
    );
    final copiedText = (clipboardCall.arguments as Map)['text'] as String;
    expect(copiedText, contains('unlabeled_value = true;'));
    expect(copiedText, contains('final labeledValue = true;'));
    await _disposeScreen(tester);
  });

  testWidgets(
    'simple authenticated link taps once and long press copies without launch',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(tester: tester);
      final repository = _ControlledStreamRepository(fixture.repository);
      addTearDown(repository.dispose);
      addTearDown(fixture.dispose);
      PlatformUI.debugIsDesktopOverride = false;
      const linkText = 'SimpleLink';
      const url = 'https://example.com/simple';
      final source = fixture.richMessages.singleWhere(
        (entry) => entry.message.id == fixture.newestMessageId,
      );
      final message = HermesConversationMessage(
        message: source.message.copyWith(content: '[$linkText]($url)'),
        textFormat: HermesTextFormat.markdown,
        reply: null,
        reactions: const [],
        relayBinding: null,
      );
      await tester.pumpWidget(
        _app(
          fixture,
          repository,
          repository,
          theme: AppTheme.light.copyWith(platform: TargetPlatform.android),
        ),
      );
      await tester.pumpAndSettle();
      repository.emitRich([message]);
      repository.emitDelivery(
        const HermesConversationDelivery(
          availability: HermesConversationAvailability.available,
          messages: {},
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SelectionArea), findsOneWidget);
      final link = find.text(linkText, findRichText: true);

      await tester.tap(link);
      await tester.pumpAndSettle();
      expect(
        launcherCalls.where((call) => call.method == 'launch'),
        hasLength(1),
      );
      expect(launcherCalls.last.arguments, containsPair('url', url));

      launcherCalls.clear();
      await tester.longPress(link);
      await tester.pump();
      expect(launcherCalls, isEmpty);
      await tester.tap(find.text('Copy').last);
      await tester.pump();
      final clipboardCall = platformCalls.singleWhere(
        (call) => call.method == 'Clipboard.setData',
      );
      expect((clipboardCall.arguments as Map)['text'], linkText);
      expect(launcherCalls, isEmpty);
      await _disposeScreen(tester);
    },
  );

  testWidgets(
    'complex authenticated link keeps right-click and keyboard copy inert',
    (tester) async {
      final fixture = await HermesRichTestFixture.create(tester: tester);
      final repository = _ControlledStreamRepository(fixture.repository);
      addTearDown(repository.dispose);
      addTearDown(fixture.dispose);
      PlatformUI.debugIsDesktopOverride = true;
      const linkText = 'ComplexLink';
      const url = 'https://example.com/complex';
      final source = fixture.richMessages.singleWhere(
        (entry) => entry.message.id == fixture.complexMessageId,
      );
      final message = HermesConversationMessage(
        message: source.message.copyWith(
          content:
              '# Complex source\n\n- [$linkText]($url)\n'
              '- Other selectable line',
        ),
        textFormat: HermesTextFormat.markdown,
        reply: null,
        reactions: const [],
        relayBinding: null,
      );
      await tester.pumpWidget(
        _app(
          fixture,
          repository,
          repository,
          theme: AppTheme.light.copyWith(platform: TargetPlatform.linux),
        ),
      );
      await tester.pumpAndSettle();
      repository.emitRich([message]);
      repository.emitDelivery(
        const HermesConversationDelivery(
          availability: HermesConversationAvailability.available,
          messages: {},
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SelectionArea), findsOneWidget);
      final link = find.text(linkText, findRichText: true);

      await tester.tap(link);
      await tester.pumpAndSettle();
      expect(
        launcherCalls.where((call) => call.method == 'launch'),
        hasLength(1),
      );
      launcherCalls.clear();

      await tester.tap(
        find.textContaining('Other selectable line', findRichText: true),
      );
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      expect(launcherCalls, isEmpty);
      final clipboardCall = platformCalls.singleWhere(
        (call) => call.method == 'Clipboard.setData',
      );
      final copiedText = (clipboardCall.arguments as Map)['text'] as String;
      expect(copiedText, contains('Complex source'));
      expect(copiedText, contains(linkText));
      expect(copiedText, contains('Other selectable line'));

      launcherCalls.clear();
      await tester.tap(link, buttons: kSecondaryMouseButton);
      await tester.pump();
      expect(launcherCalls, isEmpty);
      await _disposeScreen(tester);
    },
  );
}
