// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../../helpers/test_database.dart';

const _gateway = 'gw-fixture';
const _device = '11111111-1111-4111-8111-111111111111';
const _generation = '22222222-2222-4222-8222-222222222222';
const _root = '33333333-3333-4333-8333-333333333333';

HermesConversationSnapshotEntry _entry(
  String id, {
  HermesConversationDescriptorCheck? bad,
  int revision = 1,
  String root = _root,
  bool legacy = false,
}) => HermesConversationSnapshotEntry(
  address: HermesConversationAddress(
    gatewayId: bad == HermesConversationDescriptorCheck.gateway
        ? 'gw-other'
        : _gateway,
    rootChannelId: root,
    remoteConversationId: id,
  ),
  threadId: bad == HermesConversationDescriptorCheck.route || legacy
      ? null
      : id,
  legacyChannelId: bad == HermesConversationDescriptorCheck.legacyId
      ? 'wrong-id'
      : legacy
      ? id
      : null,
  parentConversationId: null,
  title: 'private-canary',
  origin: HermesConversationOrigin.agentThread,
  jobId: null,
  deleted: bad == HermesConversationDescriptorCheck.deletedFields,
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
  revision: bad == HermesConversationDescriptorCheck.revision ? 0 : revision,
);

HermesConversationSnapshot _snapshot(
  List<HermesConversationSnapshotEntry> entries,
  int revision,
) => HermesConversationSnapshot(
  gatewayId: _gateway,
  deviceGeneration: _generation,
  capabilityRevision: 1,
  topologyRevision: revision,
  conversations: entries,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final check in HermesConversationDescriptorCheck.values) {
    test(
      '${check.token}: strict refusal, isolated quarantine, valid tail',
      () async {
        final db = createTestDatabase();
        final repository = DriftHermesMessengerRepository(db);
        addTearDown(() async {
          await repository.settleIconAssignments();
          await db.close();
        });
        await repository.bindChannel(
          gatewayId: _gateway,
          localDeviceId: _device,
          channelId: _root,
          displayName: 'Fixture',
        );
        await repository.adoptE2eScope(_gateway, _device, _generation);
        repository.setConversationAdmission(
          _gateway,
          const HermesConversationGatewayAdmission(
            deviceGeneration: _generation,
            capabilityRevision: 1,
            rootChannelIds: [_root],
          ),
        );
        final snapshot = _snapshot([
          _entry('before'),
          _entry('bad', bad: check),
          _entry('after'),
        ], 1);
        await expectLater(
          repository.applyConversationSnapshot(snapshot),
          throwsA(
            isA<HermesMessengerException>().having(
              (e) => e.reason,
              'reason',
              HermesMessengerFailure.inconsistentRemoteEvent,
            ),
          ),
        );
        expect(await db.select(db.conversations).get(), hasLength(1));
        final refused = <HermesConversationDescriptorCheck>[];
        final result = await repository.applyConversationSnapshotQuarantining(
          snapshot,
          quarantine: (entry, reason, error) async {
            refused.add(reason);
            expect(
              error.reason,
              HermesMessengerFailure.inconsistentRemoteEvent,
            );
          },
        );
        expect(result.outcome, HermesConversationOutcome.accepted);
        expect(refused, [check]);
        expect(await db.select(db.conversations).get(), hasLength(3));
        expect(
          await repository.findConversationId(
            gatewayId: _gateway,
            channelId: 'bad',
          ),
          isNull,
        );
        expect(
          (await db.select(db.hermesGatewayAccounts).get())
              .single
              .conversationTopologyRevision,
          1,
        );
        // Refused-but-present rows must not be reconciled as remotely missing.
        final next = _snapshot([
          _entry('before', bad: check, revision: 2),
          _entry('after', revision: 2),
        ], 2);
        await repository.applyConversationSnapshotQuarantining(
          next,
          quarantine: (entry, reason, error) async => refused.add(reason),
        );
        final bindings = await db.select(db.hermesChannelBindings).get();
        expect(
          bindings
              .singleWhere((b) => b.channelId == 'before')
              .availability
              .name,
          'available',
        );
      },
    );
  }

  test(
    'duplicate and changed routes refuse without overwriting saved identity',
    () async {
      final db = createTestDatabase();
      final repository = DriftHermesMessengerRepository(db);
      addTearDown(() async {
        await repository.settleIconAssignments();
        await db.close();
      });
      await repository.bindChannel(
        gatewayId: _gateway,
        localDeviceId: _device,
        channelId: _root,
        displayName: 'Fixture',
      );
      await repository.adoptE2eScope(_gateway, _device, _generation);
      repository.setConversationAdmission(
        _gateway,
        const HermesConversationGatewayAdmission(
          deviceGeneration: _generation,
          capabilityRevision: 1,
          rootChannelIds: [_root],
        ),
      );
      await repository.applyConversationSnapshot(
        _snapshot([_entry('thread'), _entry('legacy', legacy: true)], 1),
      );
      final checks = <HermesConversationDescriptorCheck>[];
      await repository.applyConversationSnapshotQuarantining(
        _snapshot([
          _entry('thread', revision: 2, root: 'other-root'),
          _entry('legacy', revision: 2),
          _entry('tail'),
          _entry('tail', revision: 2),
        ], 2),
        quarantine: (entry, check, error) async => checks.add(check),
      );
      expect(checks, [
        HermesConversationDescriptorCheck.route,
        HermesConversationDescriptorCheck.legacyId,
        HermesConversationDescriptorCheck.route,
      ]);
      final saved = await db.select(db.hermesChannelBindings).get();
      expect(
        saved.singleWhere((b) => b.channelId == 'thread').rootChannelId,
        _root,
      );
      expect(
        saved.singleWhere((b) => b.channelId == 'legacy').legacyChannelId,
        'legacy',
      );
      expect(saved.singleWhere((b) => b.channelId == 'tail').remoteRevision, 1);
      await expectLater(
        repository.applyConversationSnapshotQuarantining(
          _snapshot([
            _entry('rollback'),
            _entry(
              'bad',
              revision: 0,
              bad: HermesConversationDescriptorCheck.revision,
            ),
          ], 3),
          quarantine: (entry, check, error) async =>
              throw StateError('receipt_unavailable'),
        ),
        throwsStateError,
      );
      expect(
        await repository.findConversationId(
          gatewayId: _gateway,
          channelId: 'rollback',
        ),
        isNull,
      );
    },
  );
}
