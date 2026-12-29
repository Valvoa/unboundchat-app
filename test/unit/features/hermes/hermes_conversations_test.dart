// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import '../../../helpers/hermes_native_controls_fixture.dart' as controls;
import 'dart:async';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/chat/domain/conversation_icon_choice.dart';
import 'package:unboundchat/services/icon_classifier/conversation_icon_classifier.dart';

import '../../../helpers/icon_classifier_asset.dart';
import '../../../helpers/silent_error_log_capture.dart';

const gatewayId = '11111111-1111-4111-8111-111111111111';
const rootId = '22222222-2222-4222-8222-222222222222';
const epoch = '33333333-3333-4333-8333-333333333333';
const remoteId = '44444444-4444-4444-8444-444444444444';
const otherId = '55555555-5555-4555-8555-555555555555';

HermesConversationSnapshotEntry entry(
  String id,
  int revision, {
  String title = 'Saved',
  bool deleted = false,
  bool legacyRoot = false,
}) => HermesConversationSnapshotEntry(
  address: HermesConversationAddress(
    gatewayId: gatewayId,
    rootChannelId: rootId,
    remoteConversationId: id,
  ),
  threadId: legacyRoot ? null : id,
  legacyChannelId: legacyRoot ? id : null,
  parentConversationId: null,
  title: deleted ? null : title,
  origin: legacyRoot
      ? HermesConversationOrigin.legacy
      : HermesConversationOrigin.user,
  jobId: null,
  deleted: deleted,
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026, 1, revision),
  revision: revision,
);
HermesConversationSnapshot snapshot(
  List<HermesConversationSnapshotEntry> rows,
  int revision,
) => HermesConversationSnapshot(
  gatewayId: gatewayId,
  deviceGeneration: epoch,
  capabilityRevision: 1,
  topologyRevision: revision,
  conversations: rows,
);

class _BindingReadInterceptor extends QueryInterceptor {
  void Function()? onBindingRead;
  void Function()? onMutationInsert;

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final id = await executor.runInsert(statement, args);
    if (statement.contains('INSERT INTO "hermes_conversation_mutations"')) {
      onMutationInsert?.call();
    }
    return id;
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.contains('JOIN "hermes_gateway_accounts"')) {
      onBindingRead?.call();
    }
    return rows;
  }
}

void main() {
  late _BindingReadInterceptor reads;
  late AppDatabase db;
  late DriftHermesMessengerRepository repo;
  test(
    'conversation-only fake keeps the address and mutation fallback',
    () async {
      final repository = controls.FakeConversations();
      final wakes = <String>[];
      final actions = ConversationListActions(
        ConversationListProjection(db),
        repository,
        (gateway) async {
          wakes.add(gateway);
        },
      );
      final result = await actions.rename(7, 'Renamed');
      expect(result.outcome, HermesConversationOutcome.accepted);
      expect(repository.names, ['Renamed']);
      expect(wakes, [controls.address.gatewayId]);
    },
  );

  setUp(() async {
    reads = _BindingReadInterceptor();
    db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(reads));
    repo = DriftHermesMessengerRepository(db);
    await repo.bindChannel(
      gatewayId: gatewayId,
      localDeviceId: epoch,
      channelId: rootId,
      displayName: 'Legacy',
    );
    await (db.update(db.hermesGatewayAccounts)).write(
      const HermesGatewayAccountsCompanion(
        deviceGeneration: Value(epoch),
        availability: Value(HermesGatewayAvailability.available),
      ),
    );
    repo.setConversationAdmission(
      gatewayId,
      const HermesConversationGatewayAdmission(
        deviceGeneration: epoch,
        capabilityRevision: 1,
        rootChannelIds: [rootId],
      ),
    );
  });
  tearDown(() => db.close());

  test(
    'partial snapshot cannot mark rows missing; old revisions cannot rename or revive',
    () async {
      await repo.applyConversationSnapshot(
        snapshot([entry(remoteId, 2), entry(otherId, 2)], 2),
      );
      await repo.applyConversationSnapshot(
        snapshot([entry(remoteId, 3, title: 'New')], 3),
        complete: false,
      );
      final other = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(otherId))).getSingle();
      expect(other.availability, HermesChannelAvailability.available);
      await repo.applyConversationSnapshot(
        snapshot([entry(remoteId, 1, title: 'Old')], 1),
      );
      var row = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      expect(row.displayName, 'New');
      await repo.applyConversationSnapshot(
        snapshot([entry(remoteId, 4, deleted: true)], 4),
      );
      await repo.applyConversationSnapshot(
        snapshot([entry(remoteId, 3, title: 'Revive')], 3),
      );
      row = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      expect(row.remoteDeletedAt, isNotNull);
      expect(
        (await (db.select(
              db.conversations,
            )..where((t) => t.id.equals(row.conversationId))).getSingle())
            .isDeleted,
        isTrue,
      );
    },
  );

  test(
    'physical root archive and reopen refresh routing without rolling back metadata revisions',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      repo.setConversationAdmission(
        gatewayId,
        const HermesConversationGatewayAdmission(
          deviceGeneration: epoch,
          capabilityRevision: 1,
          rootChannelIds: [],
          archivedRootChannelIds: [rootId],
        ),
      );
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 2));
      var binding = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      expect(binding.availability, HermesChannelAvailability.archived);
      await repo.applyConversationSnapshot(
        snapshot([entry(remoteId, 2, title: 'Newer metadata')], 2),
        complete: false,
      );
      binding = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      expect(binding.availability, HermesChannelAvailability.archived);
      repo.setConversationAdmission(
        gatewayId,
        const HermesConversationGatewayAdmission(
          deviceGeneration: epoch,
          capabilityRevision: 1,
          rootChannelIds: [rootId],
        ),
      );
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 3));
      binding = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      expect(binding.availability, HermesChannelAvailability.available);
      expect(binding.remoteRevision, 2);
    },
  );

  test('unresolved legacy outbox waits for a qualified descriptor', () async {
    await repo.applyConversationSnapshot(snapshot([], 1));
    final unresolved = await (db.select(
      db.hermesChannelBindings,
    )..where((t) => t.channelId.equals(rootId))).getSingle();
    expect(unresolved.routeKind, HermesConversationRouteKind.legacyUnresolved);
    expect(unresolved.availability, HermesChannelAvailability.unknown);
    final queued = await repo.queueText(
      conversationId: unresolved.conversationId,
      text: 'Wait for the true route',
    );
    expect(
      (await repo.claimEligibleOutboxAttempts(gatewayId)).attempts,
      isEmpty,
    );
    await repo.applyConversationSnapshot(
      snapshot([entry(rootId, 1, legacyRoot: true)], 2),
    );
    final resolved = (await repo.claimEligibleOutboxAttempts(
      gatewayId,
    )).attempts.single;
    expect(resolved.channelId, rootId);
    expect(resolved.rootChannelId, rootId);
    expect(resolved.clientMessageId, queued.clientMessageId);
  });

  test(
    'snapshot preserves a local draft and rejects a stale recipient',
    () async {
      final draft = (await repo.createConversationDraft(gatewayId)).value!;
      await repo.applyConversationSnapshot(snapshot([], 10));
      expect(
        (await repo.loadConversationAddress(draft.localConversationId)).value,
        draft.address,
      );
      final stale = HermesConversationSnapshot(
        gatewayId: gatewayId,
        deviceGeneration: otherId,
        capabilityRevision: 1,
        topologyRevision: 20,
        conversations: [entry(remoteId, 20)],
      );
      expect(
        (await repo.applyConversationSnapshot(stale)).outcome,
        HermesConversationOutcome.rejected,
      );
    },
  );

  test(
    'new descriptor and first event commit together, and both roll back on a conflict',
    () async {
      HermesRemoteEvent event(String id, String eventId, int sequence) =>
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: id,
            eventId: eventId,
            relayMessageId: 'message-$sequence',
            sequence: sequence,
            direction: HermesMessageDirection.inbound,
            text: 'Saved content',
            createdAt: DateTime.utc(2026),
            conversation: entry(id, sequence),
          );
      await repo.applyRemoteEventBatch(
        gatewayId: gatewayId,
        nextCursor: 1,
        events: [event(remoteId, 'first', 1)],
      );
      final row = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      expect(
        (await db.select(db.messages).getSingle()).conversationId,
        row.conversationId,
      );
      await expectLater(
        repo.applyRemoteEventBatch(
          gatewayId: gatewayId,
          nextCursor: 2,
          events: [event(otherId, 'first', 2)],
        ),
        throwsA(isA<HermesMessengerException>()),
      );
      expect(
        await (db.select(
          db.hermesChannelBindings,
        )..where((t) => t.channelId.equals(otherId))).getSingleOrNull(),
        isNull,
      );
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).receiveCursor,
        1,
      );
    },
  );

  test('local deletion is atomic when storage rejects the tombstone', () async {
    await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
    final bound = await (db.select(
      db.hermesChannelBindings,
    )..where((t) => t.channelId.equals(remoteId))).getSingle();
    await repo.queueText(conversationId: bound.conversationId, text: 'Saved');
    await db.customStatement(
      "CREATE TRIGGER reject_delete BEFORE UPDATE OF is_deleted "
      "ON conversations WHEN NEW.is_deleted=1 BEGIN "
      "SELECT RAISE(ABORT, 'synthetic_storage_failure'); END",
    );
    await expectLater(
      repo.deleteConversationLocally(bound.conversationId),
      throwsA(isA<Exception>()),
    );
    expect(await db.select(db.messages).get(), hasLength(1));
    expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
    expect(await db.select(db.hermesMessageBindings).get(), hasLength(1));
    expect(
      (await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.id.equals(bound.id))).getSingle()).remoteDeletedAt,
      isNull,
    );
    expect(
      (await (db.select(
            db.conversations,
          )..where((t) => t.id.equals(bound.conversationId))).getSingle())
          .isDeleted,
      isFalse,
    );
  });

  test(
    'local deletion clears pending media receipts without messages',
    () async {
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(rootId))).getSingle();
      await db
          .into(db.hermesMediaAssets)
          .insert(
            HermesMediaAssetsCompanion.insert(
              assetId: remoteId,
              generation: 1,
              direction: HermesMessageDirection.inbound,
              kind: HermesMediaKind.document,
              mimeType: 'application/octet-stream',
              displayName: 'private-canary',
              localName: '$remoteId.uhm',
              state: HermesMediaAssetState.staging,
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
          );
      await db
          .into(db.hermesMessageMedia)
          .insert(
            HermesMessageMediaCompanion.insert(
              assetId: remoteId,
              assetGeneration: 1,
              channelBindingId: bound.id,
              role: HermesMediaLinkRole.receipt,
              relayMediaId: const Value(remoteId),
              eventId: const Value(otherId),
              eventSequence: const Value(1),
              relayAccountGeneration: const Value(rootId),
              relayGatewayGeneration: const Value(remoteId),
              appDeviceId: const Value(epoch),
              appDeviceGeneration: const Value(epoch),
              capabilityRevisionAtEvent: const Value(1),
              responsibility: const Value(
                HermesMediaResponsibility.mediaRequired,
              ),
              inboundAttemptCount: const Value(0),
              direction: HermesMessageDirection.inbound,
              transferState: HermesMediaTransferState.pending,
              cancelState: HermesMediaCancelState.none,
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
          );
      expect(await repo.hasUnreferencedMedia(), isFalse);
      await repo.deleteConversationLocally(bound.conversationId);
      await repo.deleteConversationLocally(bound.conversationId);
      expect(await db.select(db.hermesMessageMedia).get(), isEmpty);
      expect(await repo.hasUnreferencedMedia(), isTrue);
    },
  );

  test(
    'local tombstone fences late descriptors and private rename work',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      await repo.queueText(conversationId: bound.conversationId, text: 'Saved');
      final rename = (await repo.renameConversation(
        bound.conversationId,
        title: 'Private pending name',
      )).value!;
      final attempt = (await repo.claimConversationMutation(
        rename.clientActionId,
      ))!;
      await repo.deleteConversationLocally(bound.conversationId);
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 3)], 3));
      expect(
        await repo.finishConversationMutation(
          attempt,
          outcome: HermesConversationOutcome.accepted,
          descriptor: entry(remoteId, 2),
        ),
        isFalse,
      );
      final mutation = await db
          .select(db.hermesConversationMutations)
          .getSingle();
      expect(mutation.payload, '{}');
      expect(mutation.lastOutcome, 'rejected');
      expect(await db.select(db.messages).get(), isEmpty);
      expect(
        (await (db.select(
              db.conversations,
            )..where((t) => t.id.equals(bound.conversationId))).getSingle())
            .isDeleted,
        isTrue,
      );
    },
  );

  for (final outcome in [
    HermesConversationOutcome.accepted,
    HermesConversationOutcome.rejected,
  ]) {
    test('late remote ${outcome.name} cannot undo local deletion', () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      await repo.queueText(conversationId: bound.conversationId, text: 'Saved');
      final deletion = (await repo.deleteConversation(
        bound.conversationId,
      )).value!;
      final attempt = (await repo.claimConversationMutation(
        deletion.clientActionId,
      ))!;
      await repo.deleteConversationLocally(bound.conversationId);
      expect(
        await repo.finishConversationMutation(
          attempt,
          outcome: outcome,
          descriptor: outcome == HermesConversationOutcome.accepted
              ? entry(remoteId, 2, deleted: true)
              : null,
        ),
        isTrue,
      );
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await (db.select(
              db.conversations,
            )..where((t) => t.id.equals(bound.conversationId))).getSingle())
            .isDeleted,
        isTrue,
      );
    });
  }

  test(
    'delete persists first, blocks sends, rejection keeps history, tombstone clears it',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      await repo.queueText(
        conversationId: bound.conversationId,
        text: 'keep me',
      );
      final deletion = await repo.deleteConversation(bound.conversationId);
      expect(deletion.outcome, HermesConversationOutcome.pending);
      final delivery = await repo
          .watchConversationDelivery(bound.conversationId)
          .first;
      expect(delivery.deleting, isTrue);
      expect(delivery.recoveryReady, isTrue);
      expect(delivery.canQueue, isFalse);
      expect(await repo.watchAutomaticOutboxGatewayIds().first, isEmpty);
      await expectLater(
        repo.queueText(conversationId: bound.conversationId, text: 'blocked'),
        throwsA(isA<HermesMessengerException>()),
      );
      expect(
        (await repo.claimEligibleOutboxAttempts(gatewayId)).attempts,
        isEmpty,
      );
      final attempt = (await repo.claimConversationMutation(
        deletion.value!.clientActionId,
      ))!;
      await repo.finishConversationMutation(
        attempt,
        outcome: HermesConversationOutcome.rejected,
      );
      expect((await db.select(db.messages).getSingle()).content, 'keep me');
      expect(await repo.watchAutomaticOutboxGatewayIds().first, {gatewayId});
      expect(
        (await repo.loadConversationAddress(bound.conversationId)).outcome,
        HermesConversationOutcome.accepted,
      );
      final retry = await repo.deleteConversation(bound.conversationId);
      final next = (await repo.claimConversationMutation(
        retry.value!.clientActionId,
      ))!;
      await repo.finishConversationMutation(
        next,
        outcome: HermesConversationOutcome.accepted,
        descriptor: entry(remoteId, 2, deleted: true),
      );
      expect(await db.select(db.messages).get(), isEmpty);
      expect(
        (await (db.select(
              db.conversations,
            )..where((t) => t.id.equals(bound.conversationId))).getSingle())
            .isDeleted,
        isTrue,
      );
    },
  );

  test(
    'delete supersedes an unconfirmed rename and clears its saved title payload only on tombstone',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      final rename = (await repo.renameConversation(
        bound.conversationId,
        title: 'Private pending name',
      )).value!;
      final deletion = (await repo.deleteConversation(
        bound.conversationId,
      )).value!;
      expect(deletion.clientActionId, isNot(rename.clientActionId));
      expect(
        await repo.claimConversationMutation(rename.clientActionId),
        isNull,
      );
      expect(
        (await db.select(db.hermesConversationMutations).get()).any(
          (m) => m.payload.contains('Private pending name'),
        ),
        isTrue,
      );
      final attempt = (await repo.claimConversationMutation(
        deletion.clientActionId,
      ))!;
      await repo.finishConversationMutation(
        attempt,
        outcome: HermesConversationOutcome.accepted,
        descriptor: entry(remoteId, 2, deleted: true),
      );
      expect(
        (await db.select(db.hermesConversationMutations).get()).every(
          (m) => m.payload == '{}',
        ),
        isTrue,
      );
      expect(await db.select(db.messages).get(), isEmpty);
    },
  );

  test(
    'a tombstone declines late media without bringing back chat content',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      await repo.applyConversationSnapshot(
        snapshot([entry(remoteId, 2, deleted: true)], 2),
      );
      final event = HermesRemoteEvent(
        kind: HermesRemoteEventKind.message,
        channelId: remoteId,
        eventId: otherId,
        relayMessageId: otherId,
        sequence: 1,
        direction: HermesMessageDirection.inbound,
        text: '',
        createdAt: DateTime.utc(2026),
        conversation: entry(remoteId, 1),
        media: const HermesMediaEvent(
          mediaId: otherId,
          kind: HermesMediaKind.document,
          mimeType: 'application/octet-stream',
          displayName: 'late.bin',
          size: 5,
          sha256:
              '0000000000000000000000000000000000000000000000000000000000000000',
          deviceId: epoch,
          deviceGeneration: epoch,
          capabilityRevision: 1,
          responsibility: HermesMediaResponsibility.mediaRequired,
        ),
      );
      final work = (await repo.prepareMediaReceipt(
        recovery: (await repo.loadGatewayRecovery(gatewayId))!.fence,
        identity: const HermesMediaRemoteIdentity(
          accountGeneration: rootId,
          gatewayGeneration: remoteId,
          deviceId: epoch,
          deviceGeneration: epoch,
        ),
        event: event,
      ))!;
      expect(work.userDeclined, isTrue);
      expect(work.asset.state, HermesMediaAssetState.staging);
      expect(await repo.finishMediaReceipt(work), isTrue);
      expect(await db.select(db.messages).get(), isEmpty);
    },
  );

  test(
    'late title snapshot reconciles the exact pending rename once',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      final mutation = (await repo.renameConversation(
        bound.conversationId,
        title: 'Late title',
      )).value!;
      final attempt = (await repo.claimConversationMutation(
        mutation.clientActionId,
      ))!;
      await repo.finishConversationMutation(
        attempt,
        outcome: HermesConversationOutcome.unknown,
      );
      // A different conversation or title cannot confirm this intent.
      await repo.applyConversationSnapshot(
        snapshot([
          entry(remoteId, 2, title: 'Other title'),
          entry(otherId, 2, title: 'Late title'),
        ], 2),
      );
      expect(
        (await repo.loadConversationMutation(mutation.clientActionId))!.outcome,
        HermesConversationOutcome.unknown,
      );
      await repo.applyConversationSnapshot(
        snapshot([
          entry(remoteId, 3, title: 'Late title'),
          entry(otherId, 2, title: 'Late title'),
        ], 3),
      );
      expect(
        (await db.select(db.hermesConversationMutations).getSingle()).stage,
        'commandPending',
      );
      await repo.resumeConversationTitle(mutation.clientActionId);
      await repo.resumeConversationTitle(mutation.clientActionId);
      final observed = await repo
          .watchConversationMutationAction(mutation.clientActionId)
          .first;
      expect(observed!.outcome, HermesConversationOutcome.accepted);
      expect(
        (await db.select(db.messages).getSingle()).content,
        '/title Late title',
      );
      expect(
        (await db.select(db.hermesMessageBindings).getSingle()).clientMessageId,
        mutation.clientActionId,
      );
      expect(
        await repo.claimConversationMutation(mutation.clientActionId),
        isNull,
      );
    },
  );

  test(
    'stock reply descriptor refreshes header and list title sources',
    () async {
      await repo.applyConversationSnapshot(
        snapshot([entry(remoteId, 1, title: 'QA renamed')], 1),
      );
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      await repo.applyRemoteEventBatch(
        gatewayId: gatewayId,
        nextCursor: 1,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: remoteId,
            eventId: otherId,
            relayMessageId: otherId,
            sequence: 1,
            direction: HermesMessageDirection.inbound,
            text: 'Stock title acknowledgement',
            createdAt: DateTime.utc(2026),
            conversation: entry(remoteId, 2, title: 'Third name'),
          ),
        ],
      );
      final channel = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.id.equals(bound.id))).getSingle();
      final conversation = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(bound.conversationId))).getSingle();
      expect(channel.displayName, 'Third name');
      expect(conversation.title, 'Third name');
    },
  );

  test(
    'chatapp-r6y67: rename waits for the durable outer wake reservation',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      final rename = (await repo.renameConversation(
        bound.conversationId,
        title: 'Once',
      )).value!;
      final attempt = (await repo.claimConversationMutation(
        rename.clientActionId,
      ))!;
      await repo.finishConversationMutation(
        attempt,
        outcome: HermesConversationOutcome.accepted,
        descriptor: entry(remoteId, 2, title: 'Once'),
      );
      final reserved = Completer<void>();
      final release = Completer<void>();
      var reservations = 0;
      final restarted = DriftHermesMessengerRepository(
        db,
        reserveOutboxWake: () async {
          reservations++;
          await reserved.future;
          return () {
            release.complete();
          };
        },
      );
      final pending = restarted.resumeConversationTitle(rename.clientActionId);
      await Future<void>.delayed(Duration.zero);
      expect(reservations, 1);
      expect(await db.select(db.messages).get(), isEmpty);
      expect(
        (await db.select(db.hermesConversationMutations).getSingle()).stage,
        'commandPending',
      );
      expect(release.isCompleted, isFalse);
      reserved.complete();
      await pending;
      expect(release.isCompleted, isTrue);
      expect(
        (await db.select(db.hermesConversationMutations).getSingle()).stage,
        'submitted',
      );
      expect(
        (await db.select(db.hermesMessageBindings).getSingle()).clientMessageId,
        rename.clientActionId,
      );
      // An idempotent resume cannot create a second command.
      await repo.resumeConversationTitle(rename.clientActionId);
      expect(await db.select(db.messages).get(), hasLength(1));
    },
  );

  for (final failure in [
    StateError('synthetic_reservation_failure'),
    TimeoutException('synthetic_reservation_timeout'),
  ]) {
    test(
      'chatapp-r6y67: ${failure.runtimeType} reservation leaves the title resumable',
      () async {
        await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
        final bound = await (db.select(
          db.hermesChannelBindings,
        )..where((t) => t.channelId.equals(remoteId))).getSingle();
        final rename = (await repo.renameConversation(
          bound.conversationId,
          title: 'Once',
        )).value!;
        final attempt = (await repo.claimConversationMutation(
          rename.clientActionId,
        ))!;
        await repo.finishConversationMutation(
          attempt,
          outcome: HermesConversationOutcome.accepted,
          descriptor: entry(remoteId, 2, title: 'Once'),
        );
        final events = <String>[];
        final restarted = DriftHermesMessengerRepository(
          db,
          historyDiagnostics: (event, {required fields}) =>
              events.add('${event.id} $fields'),
          reserveOutboxWake: () async {
            throw failure;
          },
        );
        await expectLater(
          restarted.resumeConversationTitle(rename.clientActionId),
          throwsA(same(failure)),
        );
        expect(events.join(), contains('chat.conversation_rename.started'));
        expect(
          events.join(),
          contains(
            failure is TimeoutException
                ? 'chat.conversation_rename.timed_out'
                : 'chat.conversation_rename.failed',
          ),
        );
        expect(
          events.join(),
          contains(
            failure is TimeoutException
                ? 'hermes_background_send_pending'
                : 'hermes_send_admission_failed',
          ),
        );
        expect(events.join(), contains(failure.runtimeType.toString()));
        expect(await db.select(db.messages).get(), isEmpty);
        expect(
          (await db.select(db.hermesConversationMutations).getSingle()).stage,
          'commandPending',
        );
        await repo.resumeConversationTitle(rename.clientActionId);
        expect(await db.select(db.messages).get(), hasLength(1));
      },
    );
  }

  test(
    'chatapp-r6y67: a rolled back title releases its reservation without admission',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      final rename = (await repo.renameConversation(
        bound.conversationId,
        title: 'Once',
      )).value!;
      final attempt = (await repo.claimConversationMutation(
        rename.clientActionId,
      ))!;
      await repo.finishConversationMutation(
        attempt,
        outcome: HermesConversationOutcome.accepted,
        descriptor: entry(remoteId, 2, title: 'Once'),
      );
      await db.customStatement(
        "CREATE TRIGGER reject_title BEFORE UPDATE OF stage ON hermes_conversation_mutations "
        "WHEN NEW.stage='submitted' BEGIN SELECT RAISE(ABORT, 'synthetic_storage_failure'); END",
      );
      var releases = 0;
      final events = <String>[];
      final restarted = DriftHermesMessengerRepository(
        db,
        historyDiagnostics: (event, {required fields}) =>
            events.add('${event.id} $fields'),
        reserveOutboxWake: () async => () {
          releases++;
        },
      );
      await expectLater(
        restarted.resumeConversationTitle(rename.clientActionId),
        throwsA(isA<Exception>()),
      );
      expect(releases, 1);
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await db.select(db.hermesConversationMutations).getSingle()).stage,
        'commandPending',
      );
      expect(events.join(), contains('chat.conversation_rename.failed'));
      expect(events.join(), isNot(contains('chat.conversation_rename.ok')));
    },
  );

  test(
    'chatapp-8haim: failed local tombstone rolls back the accepted receipt',
    () async {
      final draft = (await repo.createConversationWithText(
        gatewayId,
        'local',
      )).value!;
      final message = await db.select(db.messages).getSingle();
      await repo.cancelMessage(message.id);
      final events = <String>[];
      repo.historyDiagnostics = (event, {required fields}) =>
          events.add('${event.id} $fields');
      await db.customStatement(
        "CREATE TRIGGER reject_draft_delete BEFORE UPDATE OF is_deleted ON conversations "
        "WHEN NEW.is_deleted=1 BEGIN SELECT RAISE(ABORT, 'synthetic_storage_failure'); END",
      );
      await expectLater(
        repo.deleteConversation(draft.localConversationId),
        throwsA(isA<Exception>()),
      );
      expect(await db.select(db.hermesConversationMutations).get(), isEmpty);
      expect(await db.select(db.messages).get(), hasLength(1));
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
      expect(events.join(), isNot(contains('unattempted_draft_deleted')));
      final bound =
          await (db.select(db.hermesChannelBindings)..where(
                (t) => t.conversationId.equals(draft.localConversationId),
              ))
              .getSingle();
      expect(bound.remoteDeletedAt, isNull);
    },
  );

  test(
    'chatapp-8haim: cancelled unattempted first message permits local tombstone',
    () async {
      final draft = (await repo.createConversationWithText(
        gatewayId,
        'private-canary',
      )).value!;
      final message = await db.select(db.messages).getSingle();
      await repo.cancelMessage(message.id);
      // No live admission or reconnect should be necessary to clean up a local draft.
      final events = <String>[];
      repo = DriftHermesMessengerRepository(
        db,
        historyDiagnostics: (event, {required fields}) =>
            events.add('${event.id} $fields'),
      );
      final deletion = await repo.deleteConversation(draft.localConversationId);
      expect(deletion.outcome, HermesConversationOutcome.accepted);
      expect(events.join(), contains('unattempted_draft_deleted'));
      expect(events.join(), isNot(contains('private-canary')));
      expect(
        (await repo.loadConversationMutation(
          deletion.value!.clientActionId,
        ))!.outcome,
        HermesConversationOutcome.accepted,
      );
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
      // A chat delete keeps its channel tombstone and writes no message ones.
      expect(await db.select(db.hermesMessageTombstones).get(), isEmpty);
      final tombstone =
          await (db.select(db.hermesChannelBindings)..where(
                (t) => t.conversationId.equals(draft.localConversationId),
              ))
              .getSingle();
      expect(tombstone.remoteDeletedAt, isNotNull);
      expect(tombstone.channelId, draft.address.remoteConversationId);
      // Repeated Delete returns the same receipt, and a late descriptor cannot revive it.
      expect(
        (await repo.deleteConversation(draft.localConversationId)).value,
        deletion.value,
      );
      repo.setConversationAdmission(
        gatewayId,
        const HermesConversationGatewayAdmission(
          deviceGeneration: epoch,
          capabilityRevision: 1,
          rootChannelIds: [rootId],
        ),
      );
      await repo.applyConversationSnapshot(
        snapshot([entry(draft.address.remoteConversationId, 1)], 1),
      );
      expect(
        (await (db.select(db.conversations)
                  ..where((t) => t.id.equals(draft.localConversationId)))
                .getSingle())
            .isDeleted,
        isTrue,
      );
    },
  );

  for (final state in [
    'queued',
    'missing_cancel_receipt',
    'stopped_retrying_receipt',
    'later_message_cancelled',
    'attempting',
    'cancelled_attempt',
    'missing_outbox',
    'restored',
    'restored_then_cancelled',
  ]) {
    test('chatapp-8haim: $state never proves a purely local draft', () async {
      final draft = (await repo.createConversationWithText(
        gatewayId,
        'uncertain',
      )).value!;
      final message = await db.select(db.messages).getSingle();
      if (state == 'attempting' || state == 'cancelled_attempt') {
        await repo.claimEligibleOutboxAttempts(gatewayId);
      }
      if (state != 'attempting' &&
          state != 'queued' &&
          state != 'later_message_cancelled') {
        await repo.cancelMessage(message.id);
      }
      if (state == 'missing_cancel_receipt' ||
          state == 'stopped_retrying_receipt') {
        await db
            .update(db.hermesOutboxItems)
            .write(
              HermesOutboxItemsCompanion(
                reasonCode: Value(
                  state == 'missing_cancel_receipt'
                      ? null
                      : HermesOutboxReasonCode.userStoppedRetrying,
                ),
              ),
            );
      }
      if (state == 'later_message_cancelled') {
        final later = await repo.queueText(
          conversationId: draft.localConversationId,
          text: 'later',
        );
        await repo.cancelMessage(later.localMessageId);
      }
      if (state == 'missing_outbox') await db.delete(db.hermesOutboxItems).go();
      if (state == 'restored') await repo.quarantineRestoredCandidate();
      if (state == 'restored_then_cancelled') {
        await repo.quarantineRestoredCandidate();
        await db
            .update(db.hermesGatewayAccounts)
            .write(
              const HermesGatewayAccountsCompanion(
                restoredAwaitingRecipient: Value(false),
              ),
            );
        await repo.cancelMessage(message.id);
      }
      await repo.settleIconAssignments();
      Future<List<List<Map<String, dynamic>>>> savedRows() async => [
        for (final table in [
          'conversations',
          'messages',
          'hermes_channel_bindings',
          'hermes_message_bindings',
          'hermes_outbox_items',
          'hermes_conversation_mutations',
        ])
          (await db.customSelect('SELECT * FROM $table ORDER BY rowid').get())
              .map((row) => row.data)
              .toList(),
      ];
      final before = await savedRows();
      final deletion = await repo.deleteConversation(draft.localConversationId);
      expect(deletion.outcome, HermesConversationOutcome.rejected);
      expect(deletion.code, 'conversation_not_confirmed');
      expect(await savedRows(), before);
    });
  }

  for (final movedBinding in [null, 'first', 'later']) {
    test(
      movedBinding == null
          ? 'same-conversation bindings prove a cancelled local draft'
          : 'a foreign $movedBinding binding prevents local draft deletion',
      () async {
        final draft = (await repo.createConversationWithText(
          gatewayId,
          'first',
        )).value!;
        final first = await db.select(db.messages).getSingle();
        await repo.cancelMessage(first.id);
        final later = await repo.queueText(
          conversationId: draft.localConversationId,
          text: 'later',
        );
        if (movedBinding != null) {
          final other = (await repo.createConversationWithText(
            gatewayId,
            'other',
          )).value!;
          await (db.update(db.messages)..where(
                (t) => t.id.equals(
                  movedBinding == 'first' ? first.id : later.localMessageId,
                ),
              ))
              .write(
                MessagesCompanion(
                  conversationId: Value(other.localConversationId),
                ),
              );
        }
        await repo.settleIconAssignments();
        Future<List<List<Map<String, dynamic>>>> savedRows() async => [
          for (final table in [
            'conversations',
            'messages',
            'hermes_channel_bindings',
            'hermes_message_bindings',
            'hermes_outbox_items',
            'hermes_conversation_mutations',
          ])
            (await db.customSelect('SELECT * FROM $table ORDER BY rowid').get())
                .map((row) => row.data)
                .toList(),
        ];
        final before = await savedRows();
        final deletion = await repo.deleteConversation(
          draft.localConversationId,
        );
        if (movedBinding != null) {
          expect(deletion.outcome, HermesConversationOutcome.rejected);
          expect(deletion.code, 'conversation_not_confirmed');
          expect(await savedRows(), before);
        } else {
          expect(deletion.outcome, HermesConversationOutcome.accepted);
          expect(
            (await (db.select(db.conversations)
                      ..where((t) => t.id.equals(draft.localConversationId)))
                    .getSingle())
                .isDeleted,
            isTrue,
          );
        }
      },
    );
  }

  test(
    'rename metadata replay and crash recovery queue the stock title once',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      final rename = await repo.renameConversation(
        bound.conversationId,
        title: 'My title',
      );
      final attempt = (await repo.claimConversationMutation(
        rename.value!.clientActionId,
      ))!;
      await repo.finishConversationMutation(
        attempt,
        outcome: HermesConversationOutcome.accepted,
        descriptor: entry(remoteId, 2, title: 'My title'),
      );
      final restarted = DriftHermesMessengerRepository(db);
      await restarted.resumeConversationTitle(attempt.clientActionId);
      expect(
        await restarted.finishConversationMutation(
          attempt,
          outcome: HermesConversationOutcome.accepted,
          descriptor: entry(remoteId, 2, title: 'My title'),
        ),
        isFalse,
      );
      expect(
        (await db.select(db.messages).getSingle()).content,
        '/title My title',
      );
      expect(
        (await db.select(db.hermesMessageBindings).getSingle()).clientMessageId,
        attempt.clientActionId,
      );
      expect(
        (await db.select(db.hermesConversationMutations).getSingle()).stage,
        'submitted',
      );
    },
  );

  test(
    'lost metadata answer retains action ID and stale mutation fence cannot queue a title',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      final rename = (await repo.renameConversation(
        bound.conversationId,
        title: 'Once',
      )).value!;
      final first = (await repo.claimConversationMutation(
        rename.clientActionId,
      ))!;
      final restarted = DriftHermesMessengerRepository(db);
      final second = (await restarted.claimConversationMutation(
        rename.clientActionId,
      ))!;
      expect(second.clientActionId, first.clientActionId);
      expect(second.attemptFence, greaterThan(first.attemptFence));
      expect(
        await restarted.finishConversationMutation(
          first,
          outcome: HermesConversationOutcome.accepted,
          descriptor: entry(remoteId, 2, title: 'Once'),
        ),
        isFalse,
      );
      expect(await db.select(db.messages).get(), isEmpty);
      await restarted.finishConversationMutation(
        second,
        outcome: HermesConversationOutcome.accepted,
        descriptor: entry(remoteId, 2, title: 'Once'),
      );
      expect(
        (await db.select(db.hermesConversationMutations).getSingle()).stage,
        'commandPending',
      );
      await restarted.resumeConversationTitle(rename.clientActionId);
      await restarted.resumeConversationTitle(rename.clientActionId);
      expect((await db.select(db.messages).getSingle()).content, '/title Once');
    },
  );

  test(
    'draft and first queue are atomic and retry preserves both UUIDs across restart',
    () async {
      final before = (await db.select(db.conversations).get()).length;
      await expectLater(
        repo.createConversationWithText(gatewayId, ''),
        throwsA(isA<HermesMessengerException>()),
      );
      expect((await db.select(db.conversations).get()).length, before);
      final result = await repo.createConversationWithText(gatewayId, 'first');
      final draft = result.value!;
      final first = (await repo.claimEligibleOutboxAttempts(
        gatewayId,
      )).attempts.single;
      expect(first.channelId, draft.address.remoteConversationId);
      expect(first.rootChannelId, rootId);
      final restarted = DriftHermesMessengerRepository(db);
      await restarted.recoverInterruptedOutbox();
      await restarted.cancelMessage(first.localMessageId);
      await restarted.retryMessage(first.localMessageId);
      final retry = (await restarted.claimEligibleOutboxAttempts(
        gatewayId,
      )).attempts.single;
      expect(retry.channelId, first.channelId);
      expect(retry.clientMessageId, first.clientMessageId);
      expect(retry.attemptFence, greaterThan(first.attemptFence));
      final second = await repo.createConversationWithText(gatewayId, 'second');
      expect(
        await restarted.finishOutboxAttempt(
          first,
          const HermesOutboxOutcome.accepted(
            HermesOutboxAcceptance(
              relayMessageId: 'late-relay',
              eventId: 'late-event',
              sequence: 4,
            ),
          ),
        ),
        isTrue,
      );
      expect(
        await (db.select(
          db.hermesOutboxItems,
        )..where((t) => t.id.equals(retry.outboxId))).getSingleOrNull(),
        isNull,
      );
      final settled =
          await (db.select(db.hermesMessageBindings)
                ..where((t) => t.localMessageId.equals(first.localMessageId)))
              .getSingle();
      expect(settled.relayMessageId, 'late-relay');
      final secondBinding =
          await (db.select(db.hermesChannelBindings)..where(
                (t) =>
                    t.conversationId.equals(second.value!.localConversationId),
              ))
              .getSingle();
      final secondMessage = await (db.select(
        db.hermesMessageBindings,
      )..where((t) => t.channelBindingId.equals(secondBinding.id))).getSingle();
      expect(secondMessage.relayMessageId, isNull);
    },
  );

  test('draft metadata waits for a positive confirmed revision', () async {
    final draft = (await repo.createConversationWithText(
      gatewayId,
      'first',
    )).value!;
    final rename = (await repo.renameConversation(
      draft.localConversationId,
      title: 'Queued title',
    )).value!;
    expect(await repo.claimConversationMutation(rename.clientActionId), isNull);
    await repo.applyConversationSnapshot(
      snapshot([entry(draft.address.remoteConversationId, 1)], 1),
    );
    final attempt = (await repo.claimConversationMutation(
      rename.clientActionId,
    ))!;
    expect(attempt.expectedRevision, 1);
    expect(attempt.clientActionId, rename.clientActionId);
    expect(attempt.attemptFence, 1);

    final unsent = (await repo.createConversationDraft(gatewayId)).value!;
    final deletion = await repo.deleteConversation(unsent.localConversationId);
    expect(deletion.code, 'conversation_not_confirmed');
    expect(
      (await repo.loadConversationAddress(unsent.localConversationId)).outcome,
      HermesConversationOutcome.accepted,
    );
    expect(
      await (db.select(db.hermesConversationMutations)
            ..where((t) => t.conversationId.equals(unsent.localConversationId)))
          .get(),
      isEmpty,
    );
  });

  test(
    'restore quarantines new outbox work and mutations permanently until review',
    () async {
      final draft = (await repo.createConversationWithText(
        gatewayId,
        'restore',
      )).value!;
      final mutation = (await repo.renameConversation(
        draft.localConversationId,
        title: 'Pending',
      )).value!;
      await repo.quarantineRestoredCandidate();
      expect(
        (await repo.claimEligibleOutboxAttempts(gatewayId)).attempts,
        isEmpty,
      );
      expect(await repo.pendingConversationMutations(gatewayId), isEmpty);
      expect(
        (await db.select(db.hermesConversationMutations).getSingle())
            .restoreQuarantined,
        isTrue,
      );
      await (db.update(
        db.hermesGatewayAccounts,
      )..where((t) => t.gatewayId.equals(gatewayId))).write(
        const HermesGatewayAccountsCompanion(
          restoredAwaitingRecipient: Value(false),
          recoveryState: Value(HermesRecoveryState.normal),
        ),
      );
      expect(await repo.pendingConversationMutations(gatewayId), isEmpty);
      final retry = await repo.renameConversation(
        draft.localConversationId,
        title: 'Pending',
      );
      expect(retry.value!.clientActionId, mutation.clientActionId);
      final work = await repo.pendingConversationMutations(gatewayId);
      expect(work.single.clientActionId, mutation.clientActionId);
      expect(work.single.restoreQuarantined, isFalse);
      // Re-admitting metadata never releases uncertain restored message work.
      expect(
        (await repo.claimEligibleOutboxAttempts(gatewayId)).attempts,
        isEmpty,
      );
    },
  );

  test(
    'agent model request and stock command share one durable client ID without claiming execution',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      final bound = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      final queued = await repo.queueModelOverride(
        bound.conversationId,
        modelId: 'model-one',
        providerId: 'provider-one',
      );
      final request = (await repo
          .watchRequestedModel(bound.conversationId)
          .first)!;
      expect(request.clientMessageId, queued.clientMessageId);
      expect(request.modelId, 'model-one');
      expect(request.providerId, 'provider-one');
      expect(
        (await db.select(db.messages).getSingle()).content,
        '/model model-one --provider provider-one --session',
      );
      await repo.applyConversationSnapshot(
        snapshot([entry(remoteId, 2, deleted: true)], 2),
      );
      expect(
        await repo.watchRequestedModel(bound.conversationId).first,
        isNull,
      );
    },
  );

  test(
    'save rechecks delete admission at the durable write boundary',
    () async {
      await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
      final row = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(remoteId))).getSingle();
      var bindingReads = 0;
      reads.onBindingRead = () {
        if (++bindingReads == 3) repo.setConversationAdmission(gatewayId, null);
      };

      final result = await repo.deleteConversation(row.conversationId);

      expect(bindingReads, 3);
      expect(result.code, 'conversation_threads_unavailable');
      expect(await db.select(db.hermesConversationMutations).get(), isEmpty);
    },
  );

  for (final invalidation in ['deadline', 'owner', 'readiness']) {
    test(
      'delete rolls back when $invalidation changes during insert',
      () async {
        await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
        final bound = await (db.select(
          db.hermesChannelBindings,
        )..where((t) => t.channelId.equals(remoteId))).getSingle();
        var current = true;
        var notExpired = true;
        final token = HermesDeleteAdmission(
          deviceGeneration: epoch,
          capabilityRevision: 1,
          isCurrent: () => true,
        );
        repo.deleteAdmissions.publish(gatewayId, token);
        reads.onMutationInsert = () {
          switch (invalidation) {
            case 'deadline':
              notExpired = false;
            case 'owner':
              current = false;
            case 'readiness':
              repo.deleteAdmissions.publish(gatewayId, null);
          }
        };

        final result = await repo.persistGuardedConversationDelete(
          bound.conversationId,
          expected: (
            address: const HermesConversationAddress(
              gatewayId: gatewayId,
              rootChannelId: rootId,
              remoteConversationId: remoteId,
            ),
            admission: token,
          ),
          canWrite: () => current && notExpired,
        );

        expect(result, same(hermesDeleteAdmissionRefusal));
        expect(await db.select(db.hermesConversationMutations).get(), isEmpty);
        expect(
          (await (db.select(
                db.conversations,
              )..where((t) => t.id.equals(bound.conversationId))).getSingle())
              .isDeleted,
          isFalse,
        );
      },
    );
  }

  for (final quarantined in [false, true]) {
    test(
      'retired token cannot write a guarded delete quarantined=$quarantined',
      () async {
        await repo.applyConversationSnapshot(snapshot([entry(remoteId, 1)], 1));
        final bound = await (db.select(
          db.hermesChannelBindings,
        )..where((t) => t.channelId.equals(remoteId))).getSingle();
        if (quarantined) {
          await db
              .into(db.hermesConversationMutations)
              .insert(
                HermesConversationMutationsCompanion.insert(
                  clientActionId: otherId,
                  conversationId: bound.conversationId,
                  kind: 'delete',
                  expectedRevision: 1,
                  payload: '{"title":null}',
                  restoreQuarantined: const Value(true),
                  attemptFence: const Value(3),
                ),
              );
        }
        const address = HermesConversationAddress(
          gatewayId: gatewayId,
          rootChannelId: rootId,
          remoteConversationId: remoteId,
        );
        final token = HermesDeleteAdmission(
          deviceGeneration: epoch,
          capabilityRevision: 1,
          isCurrent: () => true,
        );
        repo.deleteAdmissions.publish(gatewayId, token);
        var readsObserved = 0;
        reads.onBindingRead = () {
          if (++readsObserved == (quarantined ? 1 : 3)) {
            repo.deleteAdmissions.publish(gatewayId, null);
          }
        };
        var handoffs = 0;
        final result = await repo.persistGuardedConversationDelete(
          bound.conversationId,
          expected: (address: address, admission: token),
          canWrite: () {
            handoffs++;
            return true;
          },
        );
        expect(result, same(hermesDeleteAdmissionRefusal));
        expect(handoffs, 0);
        final rows = await db.select(db.hermesConversationMutations).get();
        if (quarantined) {
          expect(rows.single.restoreQuarantined, isTrue);
          expect(rows.single.attemptFence, 3);
        } else {
          expect(rows, isEmpty);
        }
      },
    );
  }

  test(
    'old relay creation is unavailable while its existing chat still queues',
    () async {
      repo.setConversationAdmission(gatewayId, null);
      final result = await repo.createConversationDraft(gatewayId);
      expect(result.code, 'conversation_threads_unavailable');
      final legacy = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(rootId))).getSingle();
      await repo.queueText(
        conversationId: legacy.conversationId,
        text: 'old relay works',
      );
      expect(
        (await db.select(db.messages).getSingle()).content,
        'old relay works',
      );
    },
  );

  test(
    'Hermes remote and local title changes update the stored automatic icon',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      repo = DriftHermesMessengerRepository(
        db,
        iconClassifier: ConversationIconClassifier(
          loadAsset: () async => testIconAsset(),
        ),
      );
      repo.setConversationAdmission(
        gatewayId,
        const HermesConversationGatewayAdmission(
          deviceGeneration: epoch,
          capabilityRevision: 1,
          rootChannelIds: [rootId],
        ),
      );
      await repo.applyConversationSnapshot(
        snapshot([entry(remoteId, 1, title: 'Budget')], 1),
      );
      await repo.settleIconAssignments();
      var row = await (db.select(
        db.conversations,
      )..where((t) => t.title.equals('Budget'))).getSingle();
      expect(row.emoji, 'phosphor:briefcase@navy');
      final manual = ConversationIconChoice.chooseManual(
        'phosphor:heart@rose',
        row.emoji,
      );
      await (db.update(db.conversations)..where((t) => t.id.equals(row.id)))
          .write(ConversationsCompanion(emoji: Value(manual)));
      await repo.renameConversationLocally(row.id, 'Budget for next year');
      await repo.settleIconAssignments();
      row = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(row.id))).getSingle();
      expect(
        ConversationIconChoice.displayIcon(row.emoji),
        'phosphor:heart@rose',
      );
      expect(
        ConversationIconChoice.automaticIcon(row.emoji),
        'phosphor:briefcase@navy',
      );
      expect(logs.lines.join('\n'), contains('manual=true'));
    },
  );

  test(
    'Hermes never waits for the asset and rereads a late manual choice',
    () async {
      final asset = Completer<Uint8List>();
      repo = DriftHermesMessengerRepository(
        db,
        iconClassifier: ConversationIconClassifier(
          loadAsset: () => asset.future,
        ),
      );
      final binding = await repo.bindChannel(
        gatewayId: gatewayId,
        localDeviceId: epoch,
        channelId: otherId,
        displayName: 'Budget',
      );
      expect(asset.isCompleted, isFalse);
      final manual = ConversationIconChoice.chooseManual(
        'phosphor:heart@rose',
        null,
      );
      await (db.update(db.conversations)
            ..where((t) => t.id.equals(binding.conversationId)))
          .write(ConversationsCompanion(emoji: Value(manual)));
      asset.complete(testIconAsset());
      await repo.settleIconAssignments();
      final row = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(binding.conversationId))).getSingle();
      expect(
        ConversationIconChoice.displayIcon(row.emoji),
        'phosphor:heart@rose',
      );
      expect(
        ConversationIconChoice.automaticIcon(row.emoji),
        'phosphor:briefcase@navy',
      );
    },
  );

  test(
    'Hermes low confidence still replaces an earlier automatic icon',
    () async {
      repo = DriftHermesMessengerRepository(
        db,
        iconClassifier: ConversationIconClassifier(
          loadAsset: () async => testIconAsset(biasValue: 0),
        ),
      );
      final binding = await repo.bindChannel(
        gatewayId: gatewayId,
        localDeviceId: epoch,
        channelId: otherId,
        displayName: 'Budget',
      );
      await repo.settleIconAssignments();
      await (db.update(
        db.conversations,
      )..where((t) => t.id.equals(binding.conversationId))).write(
        const ConversationsCompanion(emoji: Value('phosphor:calculator@green')),
      );
      await repo.renameConversationLocally(binding.conversationId, 'Hi');
      await repo.settleIconAssignments();
      final row = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(binding.conversationId))).getSingle();
      expect(row.emoji, startsWith('phosphor:'));
      expect(row.emoji, isNot('phosphor:calculator@green'));
      expect(row.pendingSync, isFalse);
    },
  );

  test(
    'retired Hermes work is cancelled without a content-bearing log',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final asset = Completer<Uint8List>();
      final authority = HermesAccountAuthority();
      repo = DriftHermesMessengerRepository(
        db,
        accountAuthority: authority,
        iconClassifier: ConversationIconClassifier(
          loadAsset: () => asset.future,
        ),
      );
      final binding = await repo.bindChannel(
        gatewayId: gatewayId,
        localDeviceId: epoch,
        channelId: otherId,
        displayName: 'private-canary',
      );
      authority.observeTerminalAccount();
      asset.complete(testIconAsset());
      await repo.settleIconAssignments();
      final row = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(binding.conversationId))).getSingle();
      expect(row.emoji, isNull);
      expect(
        logs.lines.join('\n'),
        contains('model.icon_classifier_persist.cancelled'),
      );
      expect(logs.lines.join('\n'), isNot(contains('private-canary')));
    },
  );
}
