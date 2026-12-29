// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

import '../../../helpers/test_database.dart';

const _root = 'root';
const _sentinel = 'PRIVATE_TITLE_THREAD_NAME_JOB_SENTINEL';
const _remoteSentinel = 'remote-uuid-sentinel-7f3a';

HermesConversationSnapshotEntry _entry({
  String remoteId = _remoteSentinel,
  String? threadId = _remoteSentinel,
  String? legacy,
  String? parent = _root,
  HermesConversationOrigin origin = HermesConversationOrigin.cron,
  String? jobId = _sentinel,
  int revision = 3,
}) => HermesConversationSnapshotEntry(
  address: HermesConversationAddress(
    gatewayId: 'gateway',
    rootChannelId: _root,
    remoteConversationId: remoteId,
  ),
  threadId: threadId,
  legacyChannelId: legacy,
  parentConversationId: parent,
  title: _sentinel,
  origin: origin,
  jobId: jobId,
  deleted: false,
  createdAt: DateTime.utc(2026, 11, 17),
  updatedAt: DateTime.utc(2026, 11, 17, 6),
  revision: revision,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late List<({LogEvent event, Map<String, LogValue> fields})> events;

  setUp(() async {
    db = createTestDatabase();
    events = [];
    repository = DriftHermesMessengerRepository(
      db,
      historyDiagnostics: (event, {required fields}) =>
          events.add((event: event, fields: fields)),
    );
    await repository.bindChannel(
      gatewayId: 'gateway',
      localDeviceId: 'device',
      channelId: _root,
      displayName: 'Parent',
    );
    await db.customStatement(
      'UPDATE hermes_gateway_accounts SET device_generation=?',
      ['generation'],
    );
    repository.setConversationAdmission(
      'gateway',
      const HermesConversationGatewayAdmission(
        deviceGeneration: 'generation',
        capabilityRevision: 1,
        rootChannelIds: [_root],
      ),
    );
    events.clear();
  });
  tearDown(() async {
    await repository.settleIconAssignments();
    await db.close();
  });

  HermesConversationSnapshot snapshot(
    List<HermesConversationSnapshotEntry> entries,
  ) => HermesConversationSnapshot(
    gatewayId: 'gateway',
    deviceGeneration: 'generation',
    capabilityRevision: 1,
    topologyRevision: 1,
    conversations: entries,
  );

  Future<void> apply(HermesConversationSnapshotEntry entry) async {
    final result = await repository.applyConversationSnapshot(
      snapshot([entry]),
      complete: false,
    );
    expect(result.outcome, HermesConversationOutcome.accepted);
  }

  Iterable<({LogEvent event, Map<String, LogValue> fields})> created() =>
      events.where((e) => e.event.operation == 'hermes_conversation_created');

  Future<int> localId(String remoteId) async => (await (db.select(
    db.hermesChannelBindings,
  )..where((t) => t.channelId.equals(remoteId))).getSingle()).conversationId;

  void expectNoUserContent() {
    for (final event in events) {
      final text = event.fields.toString();
      expect(text, isNot(contains(_sentinel)));
      expect(text, isNot(contains(_remoteSentinel)));
      expect(text, isNot(contains('Parent')));
    }
  }

  test('a descriptor thread insert logs one creation after commit', () async {
    await apply(_entry());
    final event = created().single;
    expect(event.event.id, 'chat.hermes_conversation_created.observed');
    expect(event.fields, {
      'conversationId': LogValue.count(await localId(_remoteSentinel)),
      'gatewayAccountId': LogValue.count(
        (await db.select(db.hermesGatewayAccounts).getSingle()).id,
      ),
      'reason': LogValue.token('conversation_descriptor_thread'),
      'origin': LogValue.token('cron'),
      'routeKind': LogValue.token('thread'),
      'parentKnown': LogValue.flag(true),
      'parentResolved': LogValue.flag(true),
      'hasJobId': LogValue.flag(true),
    });
    expectNoUserContent();
  });

  test('an agent thread whose parent is not bound is unresolved', () async {
    await apply(
      _entry(
        parent: 'unbound-parent',
        origin: HermesConversationOrigin.agentThread,
        jobId: null,
      ),
    );
    final fields = created().single.fields;
    expect(fields['origin'], LogValue.token('agent_thread'));
    expect(fields['parentKnown'], LogValue.flag(true));
    expect(fields['parentResolved'], LogValue.flag(false));
    expect(fields['hasJobId'], LogValue.flag(false));
    expectNoUserContent();
  });

  test('legacy descriptor inserts log their own reasons', () async {
    await apply(
      _entry(
        remoteId: 'legacy-root',
        threadId: null,
        legacy: 'legacy-root',
        parent: null,
        origin: HermesConversationOrigin.legacy,
        jobId: null,
      ),
    );
    await apply(
      _entry(
        remoteId: 'legacy-child',
        threadId: 'legacy-thread',
        legacy: 'legacy-child',
        parent: null,
        origin: HermesConversationOrigin.user,
        jobId: null,
      ),
    );
    final logged = created().toList();
    expect(logged.map((e) => e.fields['reason']), [
      LogValue.token('conversation_descriptor_root'),
      LogValue.token('conversation_descriptor_legacy_child'),
    ]);
    expect(logged.map((e) => e.fields['routeKind']), [
      LogValue.token('legacy_root'),
      LogValue.token('legacy_child'),
    ]);
    expect(logged.map((e) => e.fields['origin']), [
      LogValue.token('legacy'),
      LogValue.token('user'),
    ]);
    expect(logged.map((e) => e.fields['parentKnown']), [
      LogValue.flag(false),
      LogValue.flag(false),
    ]);
  });

  test('re-applying or updating an existing row logs no creation', () async {
    await apply(_entry());
    events.clear();
    await apply(_entry());
    await apply(_entry(revision: 4));
    expect(created(), isEmpty);
  });

  test('a rolled-back snapshot logs neither creation nor parent', () async {
    await expectLater(
      repository.applyConversationSnapshotQuarantining(
        snapshot([_entry(), _entry(remoteId: 'refused', threadId: null)]),
        complete: false,
        quarantine: (_, _, error) async => throw error,
      ),
      throwsA(anything),
    );
    expect(
      await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(_remoteSentinel))).getSingleOrNull(),
      isNull,
    );
    expect(events, isEmpty);
  });
}
