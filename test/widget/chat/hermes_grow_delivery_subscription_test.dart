// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

const _messageCount = 750;
const _reviewIndex = 40;
const _firstGrownIndex = 350;
const _frame = Duration(milliseconds: 16);
final _historyFinder = find.byType(HermesMessageHistory);
final _retryFinder = find.text('Retry');

void main() {
  _testChat('quiet grows perform no delivery listens or joins', (chat) async {
    final deliveryWork = <(int, int, int)>[];
    final transcriptRows = <int>[];
    for (final length in [400, 600, 750]) {
      chat.reads.clear();
      await chat.grow(length);
      await chat.tester.pumpAndSettle();
      expect(chat.history.richMessages, hasLength(length));
      expect(chat.reads.transcriptQueries, 1);
      transcriptRows.add(chat.reads.transcriptRows);
      deliveryWork.add(chat.reads.deliveryWork);
    }
    debugPrintSynchronously(
      'Quiet grows: delivery (listens, joins, rows)=$deliveryWork '
      'transcript rows=$transcriptRows',
    );
    expect(transcriptRows, [400, 600, 750]);
    expect(chat.history.hasMoreOlder, isFalse);
    expect(
      deliveryWork,
      [(0, 0, 0), (0, 0, 0), (0, 0, 0)],
      reason: 'Quiet grows must perform zero delivery listens, joins and rows',
    );
  });

  _testChat('the first grown frame already has ordinary sent statuses', (
    chat,
  ) async {
    final before = chat.history.richMessages!;
    await chat.grow(400);
    final firstFrame = chat.history;
    final added = firstFrame.richMessages!.take(200);
    expect(added.last.message.id, chat.messageIds[549]);
    expect(
      firstFrame.richMessages!.skip(200).map((row) => row.message.id),
      before.map((row) => row.message.id),
    );
    for (final row in added) {
      expect(
        firstFrame.deliveryByMessageId[row.message.id]?.status,
        HermesMessageDeliveryStatus.sent,
        reason: 'Newly exposed message ${row.message.id}',
      );
    }
  });

  _testChat('blocked review navigation reaches an off-window row after grow', (
    chat,
  ) async {
    await chat.grow(400);
    final reviewId = chat.messageIds[_reviewIndex];
    expect(
      chat.history.richMessages!.map((row) => row.message.id),
      isNot(contains(reviewId)),
    );

    await chat.tester.tap(find.byKey(const ValueKey('hermes-review-button')));
    await chat.tester.pumpAndSettle();
    expect(chat.history.searchNavigationTarget?.messageId, reviewId);
    expect(find.byKey(ValueKey('hermes-message-$reviewId')), findsOneWidget);
    expect(
      chat.history.deliveryByMessageId[reviewId]?.status,
      HermesMessageDeliveryStatus.needsReview,
    );
  });

  _testChat('a real delivery write updates a row after grow', (chat) async {
    await chat.grow(400);
    final messageId = chat.messageIds[_firstGrownIndex];
    expect(
      chat.history.deliveryByMessageId[messageId]?.status,
      HermesMessageDeliveryStatus.sent,
    );
    await chat.insertOutbox(_firstGrownIndex, HermesOutboxState.failed);
    await chat.pumpUntil(
      () =>
          chat.history.deliveryByMessageId[messageId]?.status ==
          HermesMessageDeliveryStatus.notSent,
    );
  });

  _testChat('switching conversations retires both old listeners', (chat) async {
    await chat.grow(400);
    chat.conversation.value = chat.replacementId!;
    await chat.pumpUntil(
      () =>
          _historyFinder.evaluate().length == 1 &&
          chat.history.historyReady &&
          chat.history.richMessages!.isEmpty,
    );
    await chat.tester.pumpAndSettle();
    chat.reads.clear();

    final oldMessage = chat.messageIds.last;
    await (chat.db.update(chat.db.messages)
          ..where((row) => row.id.equals(oldMessage)))
        .write(const MessagesCompanion(content: Value('Retired transcript')));
    await chat.tester.pumpAndSettle();

    // Both tables are shared between channels. Only the replacement's empty
    // transcript and channel-only delivery rows should be read.
    expect(chat.reads.transcriptQueries, 1);
    expect(chat.reads.transcriptRows, 0);
    expect(chat.reads.deliveryWork, (0, 1, 1));
    expect(chat.history.richMessages, isEmpty);
    expect(chat.history.deliveryByMessageId, isEmpty);
    expect(find.text('Retired transcript'), findsNothing);
    expect(find.byKey(const ValueKey('hermes-review-button')), findsNothing);
  }, withReplacement: true);

  _testChat('explicit Retry restarts delivery and transcript', (chat) async {
    await chat.failDelivery();
    chat.reads.clear();
    await chat.tester.tap(_retryFinder);
    await chat.pumpUntil(() => _retryFinder.evaluate().isEmpty);
    expect(chat.reads.deliveryWork, (1, 1, _messageCount));
    expect(chat.reads.transcriptQueries, 1);
    expect(chat.reads.transcriptRows, 200);
  });

  _testChat('a lost relay link shows the chat as unavailable without Retry', (
    chat,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    chat.reads.loseNextDeliveryChannel = true;
    chat.db.markTablesUpdated([chat.db.hermesOutboxItems]);
    bool lostLinkLogged() => logs
        .where(
          (line) =>
              line.contains(
                'event=${LogEvents.chatHermesDeliveryFailed.id} ',
              ) &&
              line.contains('reason=channel_not_found'),
        )
        .isNotEmpty;
    await chat.pumpUntil(lostLinkLogged);
    await chat.tester.pumpAndSettle();

    expect(_retryFinder, findsNothing);
    expect(find.text("Couldn't load this section"), findsNothing);
    final context = chat.tester.element(find.byType(HermesChatInput));
    final unavailable = AppLocalizations.of(
      context,
    )!.agentUnavailableMessage(AgentIdentityScope.nameOf(context));
    expect(
      unavailable,
      endsWith(
        ' chat is no longer available. Your saved messages are still here.',
      ),
    );
    expect(chat.input.enabled, isFalse);
    expect(chat.input.disabledMessage, unavailable);
    expect(chat.input.disabledActionLabel, isNull);
    expect(chat.input.onDisabledAction, isNull);
    expect(chat.history.richMessages, hasLength(200));
    // The state is the stored stream error, so the next good read clears it.
    chat.db.markTablesUpdated([chat.db.hermesOutboxItems]);
    await chat.pumpUntil(() => chat.input.enabled);
    expect(chat.input.disabledMessage, isNull);
    expect(_retryFinder, findsNothing);
  });

  _testChat('growing recovers an errored delivery listener', (chat) async {
    await chat.failDelivery();
    chat.reads.clear();
    await chat.grow(400);
    await chat.pumpUntil(() => _retryFinder.evaluate().isEmpty);
    expect(chat.reads.deliveryWork, (1, 1, _messageCount));
    expect(chat.reads.transcriptQueries, 1);
    expect(chat.reads.transcriptRows, 400);
  });

  _testChat('growing restarts delivery after clean completion', (chat) async {
    final messageId = chat.messageIds[_firstGrownIndex];
    await chat.insertOutbox(_firstGrownIndex, HermesOutboxState.failed);
    await chat.tester.pumpAndSettle();
    expect(_retryFinder, findsNothing);
    expect(
      chat.history.deliveryByMessageId[messageId]?.status,
      HermesMessageDeliveryStatus.sent,
    );

    chat.reads.clear();
    await chat.grow(400);
    await chat.tester.pumpAndSettle();
    expect(
      chat.reads.deliveryWork,
      (1, 1, _messageCount),
      reason: 'Grow must restart the completed delivery listener once',
    );
    final added = chat.history.richMessages!.take(200);
    expect(added.first.message.id, messageId);
    for (final row in added) {
      final id = row.message.id;
      expect(
        chat.history.deliveryByMessageId[id]?.status,
        id == messageId
            ? HermesMessageDeliveryStatus.notSent
            : HermesMessageDeliveryStatus.sent,
        reason: 'Newly exposed message $id',
      );
    }
  }, openInTransaction: true);
}

void _testChat(
  String description,
  Future<void> Function(_ChatFixture) exercise, {
  bool withReplacement = false,
  bool openInTransaction = false,
}) {
  testWidgets(description, (tester) async {
    final previousPlatform = debugDefaultTargetPlatformOverride;
    final previousDesktop = PlatformUI.debugIsDesktopOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    PlatformUI.debugIsDesktopOverride = false;
    try {
      final chat = await _ChatFixture.create(
        tester,
        withReplacement: withReplacement,
      );
      if (openInTransaction) {
        // Drift completes transaction-scoped watchers on commit.
        await chat.db.transaction(chat.open);
        // Delivery shutdown awaits subscription cleanup on the real event loop.
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pumpAndSettle();
      } else {
        await chat.open();
      }
      await exercise(chat);
    } finally {
      AppLogger.instance.clearSessionSink();
      try {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(_frame);
      } finally {
        debugDefaultTargetPlatformOverride = previousPlatform;
        PlatformUI.debugIsDesktopOverride = previousDesktop;
      }
    }
  });
}

class _Reads extends QueryInterceptor {
  static final _expiryScan = RegExp(
    r'\bFROM\s+"?hermes_outbox_items"?\s+INNER JOIN',
    caseSensitive: false,
  );

  int deliveryListens = 0;
  int deliveryJoins = 0;
  int deliveryRows = 0;
  int transcriptQueries = 0;
  int transcriptRows = 0;
  bool failNextDelivery = false;
  bool loseNextDeliveryChannel = false;

  (int, int, int) get deliveryWork =>
      (deliveryListens, deliveryJoins, deliveryRows);

  void clear() {
    deliveryListens = deliveryJoins = deliveryRows = 0;
    transcriptQueries = transcriptRows = 0;
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final transcript = statement.contains('hermes_reply_target_bindings');
    final delivery =
        statement.contains('hermes_outbox_items') &&
        statement.contains('hermes_conversation_mutations');
    // Each onListen starts with this scan. The fixture has no attempted
    // queued messages, so no safety timer can call it between listens.
    if (_expiryScan.hasMatch(statement)) deliveryListens++;
    if (transcript) transcriptQueries++;
    if (delivery) {
      deliveryJoins++;
      if (failNextDelivery) {
        failNextDelivery = false;
        throw StateError('Synthetic delivery read failure');
      }
    }
    if (delivery && loseNextDeliveryChannel) {
      // No channel-binding row: the real projection reports channelNotFound.
      loseNextDeliveryChannel = false;
      return const [];
    }
    final rows = await executor.runSelect(statement, args);
    if (transcript) transcriptRows += rows.length;
    if (delivery) deliveryRows += rows.length;
    return rows;
  }
}

class _ChatFixture {
  _ChatFixture(
    this.tester,
    this.reads,
    this.db,
    this.repository,
    int conversationId,
    this.replacementId,
  ) : conversation = ValueNotifier(conversationId);

  final WidgetTester tester;
  final _Reads reads;
  final AppDatabase db;
  final DriftHermesMessengerRepository repository;
  final ValueNotifier<int> conversation;
  final int? replacementId;
  final messageIds = <int>[];
  final _bindingIds = <int>[];

  HermesMessageHistory get history => tester.widget(_historyFinder);
  HermesChatInput get input => tester.widget(find.byType(HermesChatInput));

  static Future<_ChatFixture> create(
    WidgetTester tester, {
    required bool withReplacement,
  }) async {
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final reads = _Reads();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(reads),
    );
    addTearDown(db.close);
    final repository = DriftHermesMessengerRepository(
      db,
      iconOwnerIsCurrent: () => false,
    );
    const gateway = 'test-gateway';
    const device = '11111111-1111-4111-8111-111111111111';
    final original = await repository.bindChannel(
      gatewayId: gateway,
      localDeviceId: device,
      channelId: 'original',
      displayName: 'Original chat',
    );
    final replacement = withReplacement
        ? await repository.bindChannel(
            gatewayId: gateway,
            localDeviceId: device,
            channelId: 'replacement',
            displayName: 'Replacement chat',
          )
        : null;
    await repository.settleIconAssignments();
    final fixture = _ChatFixture(
      tester,
      reads,
      db,
      repository,
      original.conversationId,
      replacement?.conversationId,
    );
    addTearDown(fixture.conversation.dispose);
    await fixture._seed();
    return fixture;
  }

  Future<void> _seed() async {
    final channel =
        await (db.select(db.hermesChannelBindings)
              ..where((row) => row.conversationId.equals(conversation.value)))
            .getSingle();
    final start = DateTime.utc(2001);
    DateTime at(int index) => start.add(Duration(seconds: index));
    await db.transaction(() async {
      for (var index = 0; index < _messageCount; index++) {
        final id = await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: conversation.value,
                role: MessageRole.user,
                status: MessageStatus.sent,
                content: 'Message ${index + 1}',
                createdAt: Value(at(index)),
              ),
            );
        messageIds.add(id);
        _bindingIds.add(
          await db
              .into(db.hermesMessageBindings)
              .insert(
                HermesMessageBindingsCompanion.insert(
                  channelBindingId: channel.id,
                  localMessageId: id,
                  author: HermesMessageAuthor.user,
                  direction: HermesMessageDirection.outbound,
                  relayMessageId: Value('relay-$index'),
                  sequence: Value(index + 1),
                ),
              ),
        );
      }
      await insertOutbox(_reviewIndex, HermesOutboxState.needsReview);
    });
    await repository.markConversationRead(
      conversation.value,
      readThrough: at(_messageCount - 1),
    );
  }

  Future<void> insertOutbox(int index, HermesOutboxState state) async {
    await db
        .into(db.hermesOutboxItems)
        .insert(
          HermesOutboxItemsCompanion.insert(
            messageBindingId: _bindingIds[index],
            state: Value(state),
            reasonCode: Value(
              state == HermesOutboxState.needsReview
                  ? HermesOutboxReasonCode.retryWindowExpired
                  : HermesOutboxReasonCode.remoteRejected,
            ),
          ),
        );
  }

  Future<void> open() async {
    await initTestPreferences();
    final defaults = createTestOverrides();
    addTearDown(defaults.db.close);
    final facade = FakeAgentRuntimeFacade();
    addTearDown(facade.dispose);
    final overrides = {
      for (final override in defaults.overrides) override.origin: override,
      databaseProvider: databaseProvider.overrideWithValue(db),
      cachedAgentProfilesProvider: cachedAgentProfilesProvider
          .overrideWithValue(const {}),
      agentRuntimeFacadeProvider: agentRuntimeFacadeProvider.overrideWithValue(
        facade,
      ),
      runtimeComposerSkillsProvider: runtimeComposerSkillsProvider.overrideWith(
        (_) => Stream.value(const []),
      ),
      hermesMessengerRepositoryProvider: hermesMessengerRepositoryProvider
          .overrideWithValue(repository),
      hermesRichMessengerRepositoryProvider:
          hermesRichMessengerRepositoryProvider.overrideWithValue(repository),
    };
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides.values.toList(),
        child: ValueListenableBuilder<int>(
          valueListenable: conversation,
          builder: (_, id, _) => ChatScreen(conversationId: id),
        ),
      ),
    );
    await pumpUntil(
      () =>
          _historyFinder.evaluate().length == 1 &&
          history.richMessages!.length == 200 &&
          history.deliveryByMessageId.length == _messageCount,
    );
    await tester.pumpAndSettle();
    expect(reads.deliveryWork, (1, 1, _messageCount));
  }

  Future<void> pumpUntil(bool Function() ready) async {
    for (var frame = 0; frame < 60 && !ready(); frame++) {
      await tester.pump(_frame);
    }
    expect(ready(), isTrue, reason: 'Expected the requested screen state');
  }

  Future<void> grow(int length) async {
    expect(history.hasMoreOlder, isTrue);
    history.onLoadOlder!();
    await pumpUntil(() => history.richMessages!.length == length);
  }

  Future<void> failDelivery() async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    reads.failNextDelivery = true;
    db.markTablesUpdated([db.hermesOutboxItems]);
    await pumpUntil(() => _retryFinder.evaluate().isNotEmpty);
    final failures = logs.where(
      (line) =>
          line.contains('event=${LogEvents.chatHermesDeliveryFailed.id} ') &&
          line.contains('errorCode=async_read_failed '),
    );
    final queryPhase = RegExp(r'\bphase=query\b');
    expect(failures.where(queryPhase.hasMatch), hasLength(1));
    expect(
      failures.where((line) => line.contains('\n  Stack: ')),
      isNotEmpty,
      reason: 'The screen delivery listener must log the original stack',
    );
  }
}
