// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm_coordinator.dart';
import 'package:unboundchat/services/logging/performance_monitor_service.dart';

import '../../../helpers/test_database.dart';

class _PreviewSentry extends Mock implements SentryService {}

class _PreviewPerformance extends Mock implements PerformanceMonitorService {}

void main() {
  late AppDatabase db;
  late HermesAccountAuthority accountAuthority;
  late DriftHermesMessengerRepository repository;

  setUp(() {
    db = createTestDatabase();
    accountAuthority = HermesAccountAuthority();
    repository = DriftHermesMessengerRepository(
      db,
      accountAuthority: accountAuthority,
      clientMessageIdGenerator: () => 'client-message-1',
      now: () => DateTime.utc(2026, 9),
    );
  });

  tearDown(() => db.close());

  test(
    'notification lookup is exact and survives acknowledged catch-up',
    () async {
      final binding = await _bind(repository);
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          _event(1, 'first'),
          _event(2, 'second', direction: HermesMessageDirection.outbound),
        ],
      );
      await repository.advanceAcknowledgedCursor(
        gatewayId: 'gateway-1',
        cursor: 2,
      );
      final message = await repository.findNotificationMessage(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        eventId: 'event-1',
      );
      expect(message?.text, 'first');
      expect(message?.title, 'Hermes helper');
      expect(message?.conversationId, binding.conversationId);
      expect(message?.inboundAssistant, true);
      expect(
        (await repository.findNotificationMessage(
          gatewayId: 'gateway-1',
          channelId: 'channel-1',
          eventId: 'event-2',
        ))?.inboundAssistant,
        false,
      );
      for (final ids in [
        ('missing', 'channel-1', 'event-1'),
        ('gateway-1', 'missing', 'event-1'),
        ('gateway-1', 'channel-1', 'missing'),
      ]) {
        expect(
          await repository.findNotificationMessage(
            gatewayId: ids.$1,
            channelId: ids.$2,
            eventId: ids.$3,
          ),
          isNull,
        );
      }
      await repository.deleteConversationLocally(binding.conversationId);
      expect(
        await repository.findNotificationMessage(
          gatewayId: 'gateway-1',
          channelId: 'channel-1',
          eventId: 'event-1',
        ),
        isNull,
      );
    },
  );

  testWidgets('background open chat replaces generic with exact saved reply', (
    tester,
  ) async {
    final binding = await _bind(repository);
    final lifecycle = AppLifecycleService(
      sentry: _PreviewSentry(),
      performanceMonitor: _PreviewPerformance(),
    );
    lifecycle.initialize();
    addTearDown(lifecycle.dispose);
    lifecycle.setCurrentConversation(binding.conversationId);
    lifecycle.didChangeAppLifecycleState(AppLifecycleState.inactive);
    lifecycle.didChangeAppLifecycleState(AppLifecycleState.hidden);
    lifecycle.didChangeAppLifecycleState(AppLifecycleState.paused);
    var visibleText = 'New message';
    final coordinator = HermesAndroidFcmCoordinator(
      signalStream: const Stream.empty(),
      loadPendingSignals: () async => [
        const HermesAndroidFcmSignal.wake(
          eventType: 'unbound_relay_event',
          gatewayId: 'gateway-1',
          channelId: 'channel-1',
          eventId: 'event-1',
          cursor: 1,
        ),
      ],
      acknowledgeSignal: (_) async {},
      activeSession: () async => HermesAndroidFcmActiveSession(
        identity: 'a',
        generation: 1,
        synchronizeNow: () async {},
        synchronizeThrough: ({required gatewayId, required cursor}) async {
          await repository.applyRemoteEventBatch(
            gatewayId: gatewayId,
            nextCursor: cursor,
            events: [_event(1, 'Fixture reply')],
          );
          await repository.advanceAcknowledgedCursor(
            gatewayId: gatewayId,
            cursor: cursor,
          );
          return true;
        },
      ),
      identityIsCurrent: (_, _) => true,
      findConversationId: repository.findConversationId,
      findNotificationMessage: repository.findNotificationMessage,
      previewsEnabled: () async => true,
      isConversationOpen: lifecycle.isConversationOpen,
      openConversation: (_) {},
      showPreview: (_, preview) async {
        visibleText = preview.text!;
      },
    );
    addTearDown(coordinator.dispose);
    await tester.runAsync(() async {
      await coordinator.start();
      await coordinator.waitForIdle();
      for (var i = 0; i < 20 && visibleText == 'New message'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(visibleText, 'Fixture reply');
    await tester.pump(const Duration(milliseconds: 101));
  });

  test('queued text is durable relay work and never cloud sync work', () async {
    final binding = await _bind(repository);
    final queued = await repository.queueText(
      conversationId: binding.conversationId,
      text: 'hello relay',
    );
    final snapshot = await repository.loadGatewayDeliverySnapshot('gateway-1');
    final message = await (db.select(
      db.messages,
    )..where((table) => table.id.equals(queued.localMessageId))).getSingle();

    expect(snapshot!.pendingItems.single.clientMessageId, 'client-message-1');
    expect(snapshot.pendingItems.single.text, 'hello relay');
    expect(message.status, MessageStatus.sending);
    expect(message.syncId, isNull);
    expect(message.pendingSync, isFalse);
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });

  test(
    'terminal account observed during a queued transaction inserts nothing',
    () async {
      final binding = await _bind(repository);
      final transactionEntered = Completer<void>();
      final releaseTransaction = Completer<void>();
      final blocker = db.transaction(() async {
        transactionEntered.complete();
        await releaseTransaction.future;
      });
      await transactionEntered.future;

      final queue = repository.queueText(
        conversationId: binding.conversationId,
        text: 'must never be admitted',
      );
      accountAuthority.observeTerminalAccount();
      releaseTransaction.complete();
      await blocker;

      await _expectHermesFailure(
        queue,
        HermesMessengerFailure.channelUnavailable,
      );
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  test('safe read only changes lastReadAt', () async {
    final binding = await _bind(repository);
    final before = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(binding.conversationId))).getSingle();

    await repository.markConversationRead(
      binding.conversationId,
      readThrough: before.updatedAt,
    );

    final after = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(binding.conversationId))).getSingle();
    expect(after.lastReadAt, before.updatedAt);
    expect(after.pendingSync, before.pendingSync);
    expect(after.localRevision, before.localRevision);
    expect(await db.select(db.syncQueue).get(), isEmpty);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test('safe read never crosses its observed timestamp', () async {
    final binding = await _bind(repository);
    final observed = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(binding.conversationId))).getSingle();
    final laterMessageAt = observed.updatedAt.add(const Duration(minutes: 5));

    // This event commits after the UI's visibility check but before its
    // read command reaches storage.
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [_event(1, 'arrived in background', createdAt: laterMessageAt)],
    );
    await repository.markConversationRead(
      binding.conversationId,
      readThrough: observed.updatedAt,
    );

    final after = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(binding.conversationId))).getSingle();
    expect(after.lastReadAt, observed.updatedAt);
    expect(after.updatedAt, laterMessageAt);
    expect(after.updatedAt.isAfter(after.lastReadAt!), isTrue);
  });

  test(
    'a rebind replaces a diverged local title with the remote name',
    () async {
      final binding = await _bind(repository, displayName: 'Remote old');
      final beforeRename = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(binding.conversationId))).getSingle();

      await repository.renameConversationLocally(
        binding.conversationId,
        'My local name',
      );
      await _bind(repository, displayName: 'Remote new');

      final conversation = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(binding.conversationId))).getSingle();
      final channel = (await db.select(db.hermesChannelBindings).get()).single;
      // The relay name is the single source of truth: a local-only title must
      // not stick, or every later remote rename is silently ignored.
      expect(conversation.title, 'Remote new');
      expect(conversation.pendingSync, isFalse);
      expect(conversation.localRevision, 0);
      expect(conversation.updatedAt, beforeRename.updatedAt);
      expect(channel.displayName, 'Remote new');
      expect(await db.select(db.syncQueue).get(), isEmpty);
    },
  );

  test(
    'bookmark queues a preference while Hermes rows and filing stay local',
    () async {
      final binding = await _bind(repository);
      final before = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(binding.conversationId))).getSingle();
      final folderId = await db
          .into(db.folders)
          .insert(FoldersCompanion.insert(name: 'Relay folder'));

      await repository.setBookmarkedLocally(
        binding.conversationId,
        bookmarked: true,
      );
      await repository.setFolderLocally(
        binding.conversationId,
        folderId: folderId,
      );

      final conversation = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(binding.conversationId))).getSingle();
      expect(conversation.isBookmarked, isTrue);
      expect(conversation.folderId, folderId);
      // The preference has its own queue entry. Raising the conversation pendingSync or
      // localRevision would offer a Hermes row to the push pipeline, and moving
      // updatedAt would reorder the chat list on a mere filing.
      expect(conversation.pendingSync, isFalse);
      expect(conversation.localRevision, before.localRevision);
      expect(conversation.updatedAt, before.updatedAt);
      expect(conversation.syncId, isNull);
      expect(
        (await db.select(db.syncQueue).getSingle()).entityType,
        'conversation_preference',
      );

      await repository.setBookmarkedLocally(
        binding.conversationId,
        bookmarked: false,
      );
      await repository.setFolderLocally(binding.conversationId, folderId: null);

      final cleared = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(binding.conversationId))).getSingle();
      expect(cleared.isBookmarked, isFalse);
      expect(cleared.folderId, isNull);
      expect(cleared.pendingSync, isFalse);
      expect(cleared.localRevision, before.localRevision);
      expect(
        (await db.select(db.syncQueue).getSingle()).entityType,
        'conversation_preference',
      );
    },
  );

  test('local bookmark and folder writes fail closed on bad ids', () async {
    final localId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Local chat'));
    final live = await _bind(repository);
    final deletedFolderId = await db
        .into(db.folders)
        .insert(
          FoldersCompanion.insert(name: 'Gone', isDeleted: const Value(true)),
        );

    await _expectHermesFailure(
      repository.setBookmarkedLocally(localId, bookmarked: true),
      HermesMessengerFailure.conversationNotHermes,
    );
    await _expectHermesFailure(
      repository.setFolderLocally(localId, folderId: null),
      HermesMessengerFailure.conversationNotHermes,
    );
    await _expectHermesFailure(
      repository.setBookmarkedLocally(99999, bookmarked: true),
      HermesMessengerFailure.conversationNotFound,
    );
    await _expectHermesFailure(
      repository.setFolderLocally(99999, folderId: null),
      HermesMessengerFailure.conversationNotFound,
    );
    // The FK on conversations.folderId would otherwise surface an unknown id
    // as a raw SQLite constraint error instead of a Hermes failure.
    await _expectHermesFailure(
      repository.setFolderLocally(live.conversationId, folderId: 99999),
      HermesMessengerFailure.invalidId,
    );
    await _expectHermesFailure(
      repository.setFolderLocally(
        live.conversationId,
        folderId: deletedFolderId,
      ),
      HermesMessengerFailure.invalidId,
    );
    await repository.setFolderLocally(live.conversationId, folderId: null);

    await repository.deleteConversationLocally(live.conversationId);
    await _expectHermesFailure(
      repository.setBookmarkedLocally(live.conversationId, bookmarked: true),
      HermesMessengerFailure.conversationDeleted,
    );
    await _expectHermesFailure(
      repository.setFolderLocally(live.conversationId, folderId: null),
      HermesMessengerFailure.conversationDeleted,
    );
  });

  test('a confirmed rename writes the title and the bound name', () async {
    final binding = await _bind(repository, displayName: 'Remote old');

    await repository.applyConfirmedChannelRename(
      conversationId: binding.conversationId,
      gatewayId: 'gateway-1',
      channelId: 'channel-1',
      displayName: 'Confirmed name',
    );

    final conversation = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(binding.conversationId))).getSingle();
    final channel = (await db.select(db.hermesChannelBindings).get()).single;
    expect(conversation.title, 'Confirmed name');
    expect(conversation.pendingSync, isFalse);
    expect(conversation.localRevision, 0);
    expect(channel.displayName, 'Confirmed name');
    expect(await db.select(db.syncQueue).get(), isEmpty);

    // A later rebind must now be a no-op rather than a revert.
    await _bind(repository, displayName: 'Confirmed name');
    expect(
      (await (db.select(db.conversations)
                ..where((table) => table.id.equals(binding.conversationId)))
              .getSingle())
          .title,
      'Confirmed name',
    );
  });

  test('a confirmed rename for another channel writes nothing', () async {
    final binding = await _bind(repository, displayName: 'Remote old');

    await _expectHermesFailure(
      repository.applyConfirmedChannelRename(
        conversationId: binding.conversationId,
        gatewayId: 'gateway-1',
        channelId: 'other-channel',
        displayName: 'Confirmed name',
      ),
      HermesMessengerFailure.channelNotFound,
    );

    final conversation = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(binding.conversationId))).getSingle();
    final channel = (await db.select(db.hermesChannelBindings).get()).single;
    expect(conversation.title, 'Remote old');
    expect(channel.displayName, 'Remote old');
  });

  test('the bound identity is readable for one Hermes conversation', () async {
    final binding = await _bind(repository, displayName: 'Remote old');

    final loaded = await repository.loadConversationBinding(
      binding.conversationId,
    );

    expect(loaded.gatewayId, 'gateway-1');
    expect(loaded.channelId, 'channel-1');
    expect(loaded.conversationId, binding.conversationId);
  });

  test('topology refresh and remote title preserve message activity', () async {
    final binding = await _bind(repository, displayName: 'Remote old');
    final activityAt = DateTime.utc(2026, 9, 1, 12);
    await (db.update(db.conversations)
          ..where((table) => table.id.equals(binding.conversationId)))
        .write(ConversationsCompanion(updatedAt: Value(activityAt)));
    await repository.markConversationRead(
      binding.conversationId,
      readThrough: activityAt,
    );

    await _bind(repository, displayName: 'Remote old');
    await _bind(repository, displayName: 'Remote new');

    final conversation = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(binding.conversationId))).getSingle();
    expect(conversation.title, 'Remote new');
    expect(conversation.updatedAt.isAtSameMomentAs(activityAt), isTrue);
    expect(conversation.lastReadAt!.isAtSameMomentAs(activityAt), isTrue);
    expect(conversation.updatedAt.isAfter(conversation.lastReadAt!), isFalse);
  });

  test(
    'safe delete tombstones and drops later events while progress advances',
    () async {
      final binding = await _bind(repository);
      await repository.queueText(
        conversationId: binding.conversationId,
        text: 'remove queued text',
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [_event(1, 'remove remote text')],
      );

      await repository.deleteConversationLocally(binding.conversationId);
      await _bind(repository, displayName: 'Remote renamed');
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          _event(
            2,
            'must stay hidden',
            eventId: 'deleted-long-event',
            relayMessageId: 'deleted-long-message',
          ),
        ],
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          _event(
            2,
            'full-'.padRight(9000, 'x'),
            eventId: 'deleted-long-event',
            relayMessageId: 'deleted-long-message',
          ),
        ],
      );

      final conversation = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(binding.conversationId))).getSingle();
      final channel = (await db.select(db.hermesChannelBindings).get()).single;
      final gateway = (await db.select(db.hermesGatewayAccounts).get()).single;
      expect(conversation.isDeleted, isTrue);
      expect(conversation.pendingSync, isFalse);
      expect(conversation.localRevision, 0);
      expect(channel.displayName, 'Remote renamed');
      expect(channel.lastAppliedSequence, 2);
      expect(gateway.receiveCursor, 2);
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    },
  );

  test('safe commands reject missing local and deleted targets', () async {
    final localId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Local chat'));
    final binding = await _bind(repository);
    await repository.deleteConversationLocally(binding.conversationId);

    await _expectHermesFailure(
      repository.markConversationRead(
        99999,
        readThrough: DateTime.utc(2026, 9),
      ),
      HermesMessengerFailure.conversationNotFound,
    );
    await _expectHermesFailure(
      repository.renameConversationLocally(localId, 'No'),
      HermesMessengerFailure.conversationNotHermes,
    );
    await _expectHermesFailure(
      repository.markConversationRead(
        binding.conversationId,
        readThrough: DateTime.utc(2026, 9),
      ),
      HermesMessengerFailure.conversationDeleted,
    );
    await _expectHermesFailure(
      repository.queueText(
        conversationId: binding.conversationId,
        text: 'must not revive',
      ),
      HermesMessengerFailure.conversationDeleted,
    );
  });

  test(
    'pending gateway watch wakes when durable outbox work changes',
    () async {
      final values = <Set<String>>[];
      final subscription = repository.watchPendingGatewayIds().listen(
        values.add,
      );
      addTearDown(subscription.cancel);
      await Future<void>.delayed(Duration.zero);
      final binding = await _bind(repository);
      final queued = await repository.queueText(
        conversationId: binding.conversationId,
        text: 'wake relay',
      );
      await Future<void>.delayed(Duration.zero);
      await repository.markOutboxItemAccepted(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        clientMessageId: queued.clientMessageId,
        relayMessageId: queued.clientMessageId,
        eventId: 'accepted-event',
        sequence: 1,
      );
      await Future<void>.delayed(Duration.zero);

      expect(values.any((value) => value.contains('gateway-1')), isTrue);
      expect(values.last, isEmpty);
    },
  );

  test(
    'delivery snapshot rejects a malformed non-outbound outbox row',
    () async {
      final channel = await _bind(repository);
      final channelRow =
          (await db.select(db.hermesChannelBindings).get()).single;
      final messageId = await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: channel.conversationId,
              content: 'not valid outbox work',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
            ),
          );
      final messageBindingId = await db
          .into(db.hermesMessageBindings)
          .insert(
            HermesMessageBindingsCompanion.insert(
              channelBindingId: channelRow.id,
              localMessageId: messageId,
              author: HermesMessageAuthor.assistant,
              direction: HermesMessageDirection.inbound,
            ),
          );
      await db
          .into(db.hermesOutboxItems)
          .insert(
            HermesOutboxItemsCompanion.insert(
              messageBindingId: messageBindingId,
            ),
          );

      await _expectHermesFailure(
        repository.loadGatewayDeliverySnapshot('gateway-1'),
        HermesMessengerFailure.inconsistentRemoteEvent,
      );
    },
  );

  test('gateway binding is idempotent but cannot change device', () async {
    final first = await _bind(repository, displayName: 'Old name');
    final second = await _bind(repository, displayName: 'New name');
    expect(second.conversationId, first.conversationId);
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [_event(1, 'received before mismatch')],
    );
    await repository.advanceAcknowledgedCursor(
      gatewayId: 'gateway-1',
      cursor: 1,
    );

    await _expectHermesFailure(
      repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: 'other-device',
        channelId: 'channel-1',
        displayName: 'Forged name',
      ),
      HermesMessengerFailure.gatewayDeviceMismatch,
    );

    final gateway = (await db.select(db.hermesGatewayAccounts).get()).single;
    final conversation = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(first.conversationId))).getSingle();
    expect(gateway.localDeviceId, 'device-1');
    expect(gateway.receiveCursor, 1);
    expect(gateway.acknowledgedCursor, 1);
    expect(conversation.title, 'New name');
    expect(conversation.kind, ConversationKind.hermesRelay);
  });

  test('acceptance validates its full scope and stays idempotent', () async {
    var nextClientId = 0;
    final scoped = DriftHermesMessengerRepository(
      db,
      clientMessageIdGenerator: () => 'client-${++nextClientId}',
    );
    final first = await _bind(scoped);
    final second = await _bind(
      scoped,
      channelId: 'channel-2',
      displayName: 'Second helper',
    );
    await _bind(
      scoped,
      gatewayId: 'gateway-2',
      localDeviceId: 'device-2',
      displayName: 'Other gateway',
    );
    final queued = await scoped.queueText(
      conversationId: first.conversationId,
      text: 'deliver me',
    );
    await scoped.queueText(
      conversationId: second.conversationId,
      text: 'leave pending',
    );

    for (final scope in const [
      (gatewayId: 'gateway-1', channelId: 'channel-2'),
      (gatewayId: 'gateway-2', channelId: 'channel-1'),
    ]) {
      await _expectHermesFailure(
        scoped.markOutboxItemAccepted(
          gatewayId: scope.gatewayId,
          channelId: scope.channelId,
          clientMessageId: queued.clientMessageId,
          relayMessageId: 'relay-1',
          eventId: 'event-1',
          sequence: 5,
        ),
        HermesMessengerFailure.outboxItemNotFound,
      );
    }

    for (var attempt = 0; attempt < 2; attempt++) {
      await scoped.markOutboxItemAccepted(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        clientMessageId: queued.clientMessageId,
        relayMessageId: 'relay-1',
        eventId: 'event-1',
        sequence: 5,
      );
    }
    await _expectHermesFailure(
      scoped.markOutboxItemAccepted(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        clientMessageId: queued.clientMessageId,
        relayMessageId: 'other-relay',
        eventId: 'event-1',
        sequence: 5,
      ),
      HermesMessengerFailure.inconsistentRemoteEvent,
    );

    final snapshot = await scoped.loadGatewayDeliverySnapshot('gateway-1');
    expect(snapshot!.pendingItems.single.channelId, 'channel-2');
    final accepted = (await db.select(db.hermesMessageBindings).get())
        .singleWhere((binding) => binding.clientMessageId == 'client-1');
    expect(
      (accepted.relayMessageId, accepted.eventId, accepted.sequence),
      ('relay-1', 'event-1', 5),
    );
  });

  test('opaque ids are isolated by gateway and channel', () async {
    final first = await _bind(repository);
    final second = await _bind(
      repository,
      channelId: 'channel-2',
      displayName: 'Second helper',
    );
    final third = await _bind(
      repository,
      gatewayId: 'gateway-2',
      localDeviceId: 'device-2',
      displayName: 'Other gateway helper',
    );
    for (final item in [
      (binding: first, text: 'first'),
      (binding: second, text: 'second'),
      (binding: third, text: 'third'),
    ]) {
      await repository.queueText(
        conversationId: item.binding.conversationId,
        text: item.text,
      );
    }

    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 2,
      events: [
        _event(
          1,
          'first',
          clientMessageId: 'client-message-1',
          direction: HermesMessageDirection.outbound,
          eventId: 'gateway-1-event-1',
          relayMessageId: 'shared-relay',
        ),
        _event(
          2,
          'second',
          channelId: 'channel-2',
          clientMessageId: 'client-message-1',
          direction: HermesMessageDirection.outbound,
          eventId: 'gateway-1-event-2',
          relayMessageId: 'shared-relay',
        ),
      ],
    );
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-2',
      nextCursor: 1,
      events: [
        _event(
          1,
          'third',
          clientMessageId: 'client-message-1',
          direction: HermesMessageDirection.outbound,
          eventId: 'gateway-1-event-1',
          relayMessageId: 'shared-relay',
        ),
      ],
    );

    final bindings = await db.select(db.hermesMessageBindings).get();
    expect(bindings, hasLength(3));
    expect(bindings.map((binding) => binding.clientMessageId).toSet(), {
      'client-message-1',
    });
    expect(bindings.map((binding) => binding.eventId).toSet(), {
      'gateway-1-event-1',
      'gateway-1-event-2',
    });
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test('event ids are unique within a gateway, not across gateways', () async {
    final first = await _bind(repository);
    final second = await _bind(
      repository,
      channelId: 'channel-2',
      displayName: 'Second helper',
    );
    final firstQueued = await repository.queueText(
      conversationId: first.conversationId,
      text: 'first',
    );
    final secondQueued = await repository.queueText(
      conversationId: second.conversationId,
      text: 'second',
    );
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        _event(
          1,
          'first',
          clientMessageId: firstQueued.clientMessageId,
          direction: HermesMessageDirection.outbound,
          eventId: 'gateway-event',
        ),
      ],
    );

    await _expectHermesFailure(
      repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          _event(
            2,
            'second',
            channelId: 'channel-2',
            clientMessageId: secondQueued.clientMessageId,
            direction: HermesMessageDirection.outbound,
            eventId: 'gateway-event',
          ),
        ],
      ),
      HermesMessengerFailure.inconsistentRemoteEvent,
    );

    final snapshot = await repository.loadGatewayDeliverySnapshot('gateway-1');
    expect(snapshot!.receiveCursor, 1);
    expect(snapshot.pendingItems.single.channelId, 'channel-2');
  });

  test('echoes and edits cannot replace message identity', () async {
    final channel = await _bind(repository);
    final queued = await repository.queueText(
      conversationId: channel.conversationId,
      text: 'original user text',
    );

    await _expectHermesFailure(
      repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          _event(1, 'swapped text', clientMessageId: queued.clientMessageId),
        ],
      ),
      HermesMessengerFailure.inconsistentRemoteEvent,
    );
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        _event(
          1,
          'original user text',
          clientMessageId: queued.clientMessageId,
          direction: HermesMessageDirection.outbound,
        ),
      ],
    );
    await _expectHermesFailure(
      repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          _event(
            2,
            'forged edit',
            kind: HermesRemoteEventKind.edit,
            relayMessageId: 'relay-1',
            clientMessageId: queued.clientMessageId,
          ),
        ],
      ),
      HermesMessengerFailure.inconsistentRemoteEvent,
    );

    final message = await (db.select(
      db.messages,
    )..where((table) => table.id.equals(queued.localMessageId))).getSingle();
    final binding = (await db.select(db.hermesMessageBindings).get()).single;
    expect(
      (message.content, message.role),
      ('original user text', MessageRole.user),
    );
    expect(
      (binding.author, binding.direction),
      (HermesMessageAuthor.user, HermesMessageDirection.outbound),
    );
    expect(binding.eventId, 'event-1');
    expect(
      (await repository.loadGatewayDeliverySnapshot(
        'gateway-1',
      ))!.receiveCursor,
      1,
    );
  });

  test(
    'relay timestamp is filled on echo and preserved across edits',
    () async {
      final channel = await _bind(repository);
      final queued = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'local outbound',
      );
      const echoMs = 1788244496123;
      await repository.markOutboxItemAccepted(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        clientMessageId: queued.clientMessageId,
        relayMessageId: queued.clientMessageId,
        eventId: 'event-1',
        sequence: 1,
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          _event(
            1,
            'local outbound',
            clientMessageId: queued.clientMessageId,
            relayMessageId: queued.clientMessageId,
            direction: HermesMessageDirection.outbound,
            createdAt: DateTime.fromMillisecondsSinceEpoch(echoMs, isUtc: true),
          ),
        ],
      );
      expect(
        (await db.select(db.hermesMessageBindings).get())
            .single
            .relayCreatedAtMs,
        echoMs,
      );

      const createdMs = 1788244496456;
      const editedMs = 1788244500789;
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          _event(
            2,
            'assistant original',
            relayMessageId: 'assistant-message',
            createdAt: DateTime.fromMillisecondsSinceEpoch(
              createdMs,
              isUtc: true,
            ),
          ),
        ],
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 3,
        events: [
          _event(
            3,
            'assistant edited',
            kind: HermesRemoteEventKind.edit,
            relayMessageId: 'assistant-message',
            createdAt: DateTime.fromMillisecondsSinceEpoch(
              editedMs,
              isUtc: true,
            ),
          ),
        ],
      );
      final assistantBinding = (await db.select(db.hermesMessageBindings).get())
          .singleWhere(
            (binding) => binding.relayMessageId == 'assistant-message',
          );
      expect(assistantBinding.relayCreatedAtMs, createdMs);
    },
  );

  test(
    'full-content edit is a valid first snapshot for a new device',
    () async {
      final channel = await _bind(repository);
      final canonicalCreatedAt = DateTime.utc(2026, 8, 30, 12, 34, 56, 789);

      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 4,
        events: [
          _event(
            4,
            'current edited content',
            kind: HermesRemoteEventKind.edit,
            relayMessageId: 'edited-before-registration',
            createdAt: canonicalCreatedAt,
          ),
        ],
      );

      final message = (await db.select(db.messages).get()).single;
      final messageBinding =
          (await db.select(db.hermesMessageBindings).get()).single;
      expect(message.conversationId, channel.conversationId);
      expect(message.content, 'current edited content');
      expect(message.role, MessageRole.assistant);
      expect(message.createdAt.toUtc(), DateTime.utc(2026, 8, 30, 12, 34, 56));
      expect(messageBinding.author, HermesMessageAuthor.assistant);
      expect(messageBinding.direction, HermesMessageDirection.inbound);
      expect(messageBinding.relayMessageId, 'edited-before-registration');
      expect(
        messageBinding.relayCreatedAtMs,
        canonicalCreatedAt.millisecondsSinceEpoch,
      );
      expect(
        (await repository.loadGatewayDeliverySnapshot(
          'gateway-1',
        ))!.receiveCursor,
        4,
      );
    },
  );

  test('bad event rolls back the whole page', () async {
    await _bind(repository);
    await _expectHermesFailure(
      repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          _event(1, 'must roll back'),
          _event(2, 'conflicting rewrite', relayMessageId: 'relay-1'),
        ],
      ),
      HermesMessengerFailure.inconsistentRemoteEvent,
    );

    expect(await db.select(db.messages).get(), isEmpty);
    expect(
      (await db.select(db.hermesChannelBindings).get())
          .single
          .lastAppliedSequence,
      0,
    );
    expect(
      (await repository.loadGatewayDeliverySnapshot(
        'gateway-1',
      ))!.receiveCursor,
      0,
    );
  });

  test('cursor pages reject jumps and skip replayed events', () async {
    await _bind(repository);
    final first = _event(1, 'first');
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [first],
    );

    await _expectHermesFailure(
      repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: const [],
      ),
      HermesMessengerFailure.invalidCursor,
    );
    await _expectHermesFailure(
      Future.sync(
        () => repository.applyRemoteEventBatch(
          gatewayId: 'gateway-1',
          nextCursor: 3,
          events: [_event(2, 'forged jump')],
        ),
      ),
      HermesMessengerFailure.invalidCursor,
    );
    await _expectHermesFailure(
      repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 0,
        events: const [],
      ),
      HermesMessengerFailure.invalidCursor,
    );
    expect(await db.select(db.messages).get(), hasLength(1));

    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 2,
      events: [first, _event(2, 'second')],
    );
    expect((await db.select(db.messages).get()).map((row) => row.content), [
      'first',
      'second',
    ]);
    expect(
      (await repository.loadGatewayDeliverySnapshot(
        'gateway-1',
      ))!.receiveCursor,
      2,
    );
  });

  test(
    'same event enriches only its exact deterministic limited copy',
    () async {
      await _bind(repository);
      final full = 'full-'.padRight(9000, 'x');
      final limited = hermesLimitedTextProjection(full);
      final initial = _event(
        1,
        limited,
        eventId: 'same-long-event',
        relayMessageId: 'same-long-message',
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [initial],
      );
      expect((await db.select(db.messages).get()).single.content, limited);

      final enriched = _event(
        1,
        full,
        eventId: 'same-long-event',
        relayMessageId: 'same-long-message',
        createdAt: initial.createdAt,
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [enriched],
      );
      expect((await db.select(db.messages).get()).single.content, full);

      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [initial],
      );
      expect((await db.select(db.messages).get()).single.content, full);

      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          _event(
            2,
            'newer edit',
            kind: HermesRemoteEventKind.edit,
            relayMessageId: 'same-long-message',
          ),
        ],
      );
      await _expectHermesFailure(
        repository.applyRemoteEventBatch(
          gatewayId: 'gateway-1',
          nextCursor: 1,
          events: [enriched],
        ),
        HermesMessengerFailure.invalidCursor,
      );
      expect((await db.select(db.messages).get()).single.content, 'newer edit');
    },
  );

  test('a limited-copy marker alone cannot authorize enrichment', () async {
    await _bind(repository);
    final full = 'full-'.padRight(9000, 'x');
    final forged = '$hermesLimitedCopyMarker${'wrong'.padRight(4072, 'y')}';
    final initial = _event(
      1,
      forged,
      eventId: 'forged-limited-event',
      relayMessageId: 'forged-limited-message',
    );
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [initial],
    );

    await _expectHermesFailure(
      repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          _event(
            1,
            full,
            eventId: initial.eventId,
            relayMessageId: initial.relayMessageId,
            createdAt: initial.createdAt,
          ),
        ],
      ),
      HermesMessengerFailure.inconsistentRemoteEvent,
    );
    expect((await db.select(db.messages).get()).single.content, forged);
  });

  test('ack cursor only moves forward inside a real event page', () async {
    await _bind(repository);
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 4,
      events: [_event(4, 'received')],
    );
    await repository.advanceAcknowledgedCursor(
      gatewayId: 'gateway-1',
      cursor: 3,
    );
    await repository.advanceAcknowledgedCursor(
      gatewayId: 'gateway-1',
      cursor: 2,
    );
    await _expectHermesFailure(
      repository.advanceAcknowledgedCursor(gatewayId: 'gateway-1', cursor: 5),
      HermesMessengerFailure.invalidCursor,
    );

    final snapshot = await repository.loadGatewayDeliverySnapshot('gateway-1');
    expect(snapshot!.acknowledgedCursor, 3);
  });

  test('sequence zero is reserved for the initial cursor', () async {
    final binding = await _bind(repository);
    final queued = await repository.queueText(
      conversationId: binding.conversationId,
      text: 'still pending',
    );

    await _expectHermesFailure(
      Future.sync(
        () => repository.markOutboxItemAccepted(
          gatewayId: 'gateway-1',
          channelId: 'channel-1',
          clientMessageId: queued.clientMessageId,
          relayMessageId: 'relay-zero',
          eventId: 'event-zero',
          sequence: 0,
        ),
      ),
      HermesMessengerFailure.invalidCursor,
    );
    await _expectHermesFailure(
      Future.sync(
        () => repository.applyRemoteEventBatch(
          gatewayId: 'gateway-1',
          nextCursor: 0,
          events: [_event(0, 'invalid zero event')],
        ),
      ),
      HermesMessengerFailure.invalidCursor,
    );

    final snapshot = await repository.loadGatewayDeliverySnapshot('gateway-1');
    expect(snapshot!.receiveCursor, 0);
    expect(
      snapshot.pendingItems.single.clientMessageId,
      queued.clientMessageId,
    );
  });

  test('text limit counts Unicode characters, not UTF-16 units', () async {
    final binding = await _bind(repository);
    final accepted = List.filled(4096, '🙂').join();
    await repository.queueText(
      conversationId: binding.conversationId,
      text: accepted,
    );
    await _expectHermesFailure(
      Future.sync(
        () => repository.queueText(
          conversationId: binding.conversationId,
          text: '$accepted🙂',
        ),
      ),
      HermesMessengerFailure.invalidText,
    );
  });

  test('limited-copy projection counts Unicode scalars', () {
    final full = List.filled(5000, '😀').join();
    final projected = hermesLimitedTextProjection(full);

    expect(
      projected,
      '$hermesLimitedCopyMarker${List.filled(4072, '😀').join()}',
    );
    expect(projected.runes.length, hermesMaximumTextCharacters);
  });

  test('finds only a valid current Hermes gateway-channel binding', () async {
    final binding = await _bind(repository);
    await _bind(repository, gatewayId: 'gateway-2', channelId: 'channel-2');

    expect(
      await repository.findConversationId(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
      ),
      binding.conversationId,
    );
    expect(
      await repository.findConversationId(
        gatewayId: 'gateway-1',
        channelId: 'channel-2',
      ),
      isNull,
    );
    expect(
      await repository.findConversationId(
        gatewayId: 'gateway-missing',
        channelId: 'channel-1',
      ),
      isNull,
    );
  });

  test('conversation lookup validates opaque relay ids', () async {
    await _expectHermesFailure(
      Future.sync(
        () => repository.findConversationId(
          gatewayId: '',
          channelId: 'channel-1',
        ),
      ),
      HermesMessengerFailure.invalidId,
    );
    await _expectHermesFailure(
      Future.sync(
        () => repository.findConversationId(
          gatewayId: 'gateway-1',
          channelId: List.filled(201, 'x').join(),
        ),
      ),
      HermesMessengerFailure.invalidId,
    );
  });
}

HermesRemoteEvent _event(
  int sequence,
  String text, {
  HermesRemoteEventKind kind = HermesRemoteEventKind.message,
  String channelId = 'channel-1',
  String? eventId,
  String? relayMessageId,
  String? clientMessageId,
  HermesMessageDirection direction = HermesMessageDirection.inbound,
  DateTime? createdAt,
}) {
  return HermesRemoteEvent(
    kind: kind,
    channelId: channelId,
    eventId: eventId ?? 'event-$sequence',
    relayMessageId: relayMessageId ?? 'relay-$sequence',
    clientMessageId: clientMessageId,
    sequence: sequence,
    direction: direction,
    text: text,
    createdAt:
        createdAt ?? DateTime.utc(2026, 9, 1).add(Duration(seconds: sequence)),
  );
}

Future<HermesConversationBinding> _bind(
  DriftHermesMessengerRepository repository, {
  String gatewayId = 'gateway-1',
  String localDeviceId = 'device-1',
  String channelId = 'channel-1',
  String displayName = 'Hermes helper',
}) {
  return repository.bindChannel(
    gatewayId: gatewayId,
    localDeviceId: localDeviceId,
    channelId: channelId,
    displayName: displayName,
  );
}

Future<void> _expectHermesFailure<T>(
  Future<T> future,
  HermesMessengerFailure reason,
) {
  return expectLater(
    future,
    throwsA(
      isA<HermesMessengerException>().having(
        (error) => error.reason,
        'reason',
        reason,
      ),
    ),
  );
}
