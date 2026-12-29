// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_outbox.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';

const _gatewayId = '11111111-1111-4111-8111-111111111111';
const _rootId = '22222222-2222-4222-8222-222222222222';
const _epoch = '33333333-3333-4333-8333-333333333333';
const _oldChatId = '44444444-4444-4444-8444-444444444444';
const _otherChatId = '55555555-5555-4555-8555-555555555555';
const _gapRecipient = '66666666-6666-4666-8666-666666666666';
const _gapGeneration = '77777777-7777-4777-8777-777777777777';

final _gapTime = DateTime.utc(2026, 9, 6, 12);
final _today = DateTime.utc(2026, 11, 19, 9);

HermesConversationSnapshotEntry _entry(
  String id, {
  required DateTime createdAt,
}) => HermesConversationSnapshotEntry(
  address: HermesConversationAddress(
    gatewayId: _gatewayId,
    rootChannelId: _rootId,
    remoteConversationId: id,
  ),
  threadId: id,
  legacyChannelId: null,
  parentConversationId: null,
  title: 'Saved',
  origin: HermesConversationOrigin.user,
  jobId: null,
  deleted: false,
  createdAt: createdAt,
  updatedAt: createdAt,
  revision: 1,
);

String _receipts(List<String> channelIds) => jsonEncode([
  for (final (index, channelId) in channelIds.indexed)
    {
      'channelId': channelId,
      'messageCount': 2,
      'noticeId': 'notice-$index',
      'afterMessageId': 0,
      'shown': false,
      'fromExclusive': 0,
      'throughCursor': 5,
      'boundaryCursor': 5,
    },
]);

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repo;
  late DateTime clock;
  late int gatewayRowId;
  late int legacyConversationId;

  setUp(() async {
    clock = _gapTime.subtract(const Duration(days: 30));
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = DriftHermesMessengerRepository(db, now: () => clock);
    legacyConversationId = (await repo.bindChannel(
      gatewayId: _gatewayId,
      localDeviceId: _epoch,
      channelId: _rootId,
      displayName: 'Legacy',
    )).conversationId;
    await (db.update(db.hermesGatewayAccounts)).write(
      const HermesGatewayAccountsCompanion(
        deviceGeneration: Value(_epoch),
        availability: Value(HermesGatewayAvailability.available),
      ),
    );
    gatewayRowId = (await db.select(db.hermesGatewayAccounts).getSingle()).id;
    repo.setConversationAdmission(
      _gatewayId,
      const HermesConversationGatewayAdmission(
        deviceGeneration: _epoch,
        capabilityRevision: 1,
        rootChannelIds: [_rootId],
      ),
    );
  });
  tearDown(() => db.close());

  Future<void> insertGap({
    required DateTime createdAt,
    String missedMessagesJson = '[]',
  }) => db
      .into(db.hermesHistoryGaps)
      .insert(
        HermesHistoryGapsCompanion.insert(
          gatewayAccountId: gatewayRowId,
          recipientId: _gapRecipient,
          deviceGeneration: _gapGeneration,
          fromExclusive: 0,
          throughCursor: 5,
          missedMessagesJson: Value(missedMessagesJson),
          createdAt: Value(createdAt),
        ),
      );

  Future<int> newDraft() async => (await repo.createConversationDraft(
    _gatewayId,
  )).value!.localConversationId;

  Future<int> relayChat(String id, {required DateTime createdAt}) async {
    await repo.applyConversationSnapshot(
      HermesConversationSnapshot(
        gatewayId: _gatewayId,
        deviceGeneration: _epoch,
        capabilityRevision: 1,
        topologyRevision: 1,
        conversations: [_entry(id, createdAt: createdAt)],
      ),
      complete: false,
    );
    return (await (db.select(
      db.hermesChannelBindings,
    )..where((t) => t.channelId.equals(id))).getSingle()).conversationId;
  }

  Future<String> channelIdOf(int conversationId) async =>
      (await (db.select(
            db.hermesChannelBindings,
          )..where((t) => t.conversationId.equals(conversationId))).getSingle())
          .channelId;

  Future<bool> showsNotice(int conversationId) async =>
      (await repo.watchConversationDelivery(conversationId).first)
          .hasHistoryGap;

  Future<void> settle() async {
    // The in-memory query drains through microtasks and a coalescing timer.
    for (var turn = 0; turn < 12; turn++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test(
    "a chat made on this device after the agent's old gap shows no gap notice",
    () async {
      await insertGap(createdAt: _gapTime);
      clock = _today;
      final chat = await newDraft();
      expect(await showsNotice(chat), isFalse);
    },
  );

  test('an old gap shows only in the chat that existed then', () async {
    final older = await relayChat(_oldChatId, createdAt: DateTime.utc(2026));
    await insertGap(createdAt: _gapTime);
    clock = _today;
    final newer = await newDraft();
    expect(await showsNotice(older), isTrue);
    expect(await showsNotice(newer), isFalse);
  });

  test('a gap recorded in the same second the chat was made shows', () async {
    clock = _today;
    final chat = await newDraft();
    await insertGap(createdAt: _today);
    expect(await showsNotice(chat), isTrue);
  });

  test(
    'a gap recorded after the chat was made turns the notice on, live',
    () async {
      final recovery = await repo.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: _gatewayId,
          registeredRecipientId: _epoch,
          registeredDeviceGeneration: _epoch,
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: _epoch,
            deviceGeneration: _epoch,
          ),
        ),
      );
      clock = _today;
      final chat = await newDraft();
      final deliveries = <HermesConversationDelivery>[];
      final subscription = repo
          .watchConversationDelivery(chat)
          .listen(deliveries.add, onError: (Object e) => fail('$e'));
      addTearDown(subscription.cancel);
      await settle();
      expect(deliveries.last.hasHistoryGap, isFalse);

      clock = _today.add(const Duration(hours: 1));
      await repo.persistNormalGap(
        HermesRecoveryGapPage(
          fence: recovery.fence,
          fromExclusive: 0,
          throughCursor: 5,
        ),
      );
      await settle();
      expect(deliveries.last.hasHistoryGap, isTrue);
    },
  );

  test(
    'an old gap merged with a later one shows in a chat made between them',
    () async {
      var recovery = await repo.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: _gatewayId,
          registeredRecipientId: _epoch,
          registeredDeviceGeneration: _epoch,
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: _epoch,
            deviceGeneration: _epoch,
          ),
        ),
      );
      clock = _gapTime;
      recovery = await repo.persistNormalGap(
        HermesRecoveryGapPage(
          fence: recovery.fence,
          fromExclusive: 0,
          throughCursor: 5,
        ),
      );
      clock = _gapTime.add(const Duration(days: 1));
      final chat = await newDraft();
      expect(await showsNotice(chat), isFalse);

      clock = _today;
      await repo.persistNormalGap(
        HermesRecoveryGapPage(
          fence: recovery.fence,
          fromExclusive: 5,
          throughCursor: 9,
        ),
      );
      final gaps = await db.select(db.hermesHistoryGaps).get();
      expect(
        gaps,
        hasLength(1),
        reason: 'the adjacent gap merges into one row',
      );
      expect(gaps.single.throughCursor, 9);
      expect(await showsNotice(chat), isTrue);
    },
  );

  test(
    'a gap that names this chat shows even when the chat looks newer',
    () async {
      final named = await relayChat(
        _oldChatId,
        createdAt: _gapTime.add(const Duration(minutes: 5)),
      );
      final unnamed = await relayChat(
        _otherChatId,
        createdAt: _gapTime.add(const Duration(minutes: 5)),
      );
      await insertGap(
        createdAt: _gapTime,
        missedMessagesJson: _receipts([_oldChatId]),
      );
      expect(await showsNotice(named), isTrue);
      expect(await showsNotice(unnamed), isFalse);
    },
  );

  test('a legacy-route chat keeps the agent-wide notice', () async {
    // The legacy chat was bound before the gap, but its saved time is only
    // when it was discovered, so even a gap from before that shows.
    await insertGap(createdAt: _gapTime.subtract(const Duration(days: 60)));
    expect(await showsNotice(legacyConversationId), isTrue);
  });

  test("a malformed gap receipt never breaks the chat's delivery", () async {
    clock = _today;
    final chat = await newDraft();
    final channelId = await channelIdOf(chat);
    // Each document holds the chat's id, so the text check cannot skip it and
    // the JSON is really read.
    for (final malformed in [
      'x$channelId',
      '["$channelId"]',
      '[1,null,"$channelId"]',
      '{"channelId":"$channelId"}',
      '[{"channelId":["$channelId"]}]',
    ]) {
      await db.delete(db.hermesHistoryGaps).go();
      await insertGap(createdAt: _gapTime, missedMessagesJson: malformed);
      expect(
        await showsNotice(chat),
        isFalse,
        reason: 'malformed receipts $malformed name no chat',
      );
    }
    await db.delete(db.hermesHistoryGaps).go();
    await insertGap(
      createdAt: _gapTime,
      missedMessagesJson: '[1,"x",{"channelId":"$channelId"}]',
    );
    expect(await showsNotice(chat), isTrue);
  });

  test('a second rule turning true while shown emits nothing', () async {
    final older = await relayChat(_oldChatId, createdAt: DateTime.utc(2026));
    await insertGap(createdAt: _gapTime);
    final deliveries = <HermesConversationDelivery>[];
    final subscription = repo
        .watchConversationDelivery(older)
        .listen(deliveries.add, onError: (Object e) => fail('$e'));
    addTearDown(subscription.cancel);
    await settle();
    expect(deliveries.last.hasHistoryGap, isTrue);
    final emissions = deliveries.length;

    await db
        .update(db.hermesHistoryGaps)
        .write(
          HermesHistoryGapsCompanion(
            missedMessagesJson: Value(_receipts([_oldChatId])),
          ),
        );
    await settle();
    expect(deliveries, hasLength(emissions));
    expect(deliveries.last.hasHistoryGap, isTrue);
  });
}
