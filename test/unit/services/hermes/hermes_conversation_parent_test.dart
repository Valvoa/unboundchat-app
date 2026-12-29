// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

import '../../../helpers/test_database.dart';

const _root = 'root';
const _thread = 'thread';
const _sentinel = 'PRIVATE_TITLE_JOB_SENTINEL';

HermesConversationSnapshotEntry _entry({
  String? parent = _root,
  int revision = 5,
  String root = _root,
  String? legacy,
  String id = _thread,
}) => HermesConversationSnapshotEntry(
  address: HermesConversationAddress(
    gatewayId: 'gateway',
    rootChannelId: root,
    remoteConversationId: id,
  ),
  threadId: id,
  legacyChannelId: legacy,
  parentConversationId: parent,
  title: _sentinel,
  origin: HermesConversationOrigin.agentThread,
  jobId: _sentinel,
  deleted: false,
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026, 2),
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
  });
  tearDown(() async {
    await repository.settleIconAssignments();
    await db.close();
  });

  Future<void> apply(HermesConversationSnapshotEntry entry) async {
    final result = await repository.applyConversationSnapshot(
      HermesConversationSnapshot(
        gatewayId: 'gateway',
        deviceGeneration: 'generation',
        capabilityRevision: 1,
        topologyRevision: 1,
        conversations: [entry],
      ),
      complete: false,
    );
    expect(result.outcome, HermesConversationOutcome.accepted);
  }

  Future<HermesChannelBinding> binding() => (db.select(
    db.hermesChannelBindings,
  )..where((t) => t.channelId.equals(_thread))).getSingle();

  void expectEvent(String result) {
    final parentEvents = events.where(
      (e) => e.event.operation == 'hermes_conversation_parent',
    );
    expect(parentEvents, hasLength(1));
    final event = parentEvents.single;
    expect(event.event.outcome, LogOutcome.observed);
    expect(event.fields.keys, unorderedEquals(['conversationId', 'result']));
    expect(event.fields['result'], LogValue.token(result));
    expect(event.fields.toString(), isNot(contains(_sentinel)));
  }

  test(
    'thread descriptor insert persists its parent and reports set',
    () async {
      await apply(_entry());
      final row = await binding();
      expect(row.remoteParentKnown, isTrue);
      expect(row.remoteParentChannelId, _root);
      expectEvent('set');
    },
  );

  test(
    'same revision backfills only parent fields from pre-fix state',
    () async {
      await apply(_entry());
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(_thread))).write(
        const HermesChannelBindingsCompanion(
          remoteParentKnown: Value(false),
          remoteParentChannelId: Value(null),
          availability: Value(HermesChannelAvailability.archived),
        ),
      );
      final before = await binding();
      final conversation = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(before.conversationId))).getSingle();
      events.clear();
      await apply(_entry());
      final after = await binding();
      expect(after.remoteParentKnown, isTrue);
      expect(after.remoteParentChannelId, _root);
      expect(
        after.copyWith(
          remoteParentKnown: false,
          remoteParentChannelId: const Value(null),
        ),
        before,
      );
      expect(
        await (db.select(
          db.conversations,
        )..where((t) => t.id.equals(before.conversationId))).getSingle(),
        conversation,
      );
      expectEvent('backfilled');
      events.clear();
      await apply(_entry());
      expect(events, isEmpty);
    },
  );

  test(
    'an older replayed descriptor never backfills the parent of a newer row',
    () async {
      // Revision 2 cleared the parent; the row was saved before the parent
      // bridge existed, so its parent is unknown.
      await apply(_entry(parent: null, revision: 2));
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(_thread))).write(
        const HermesChannelBindingsCompanion(
          remoteParentKnown: Value(false),
          remoteParentChannelId: Value(null),
        ),
      );
      final before = await binding();
      events.clear();
      await apply(_entry(revision: 1));
      final after = await binding();
      expect(after.remoteParentKnown, isFalse);
      expect(after.remoteParentChannelId, isNull);
      expect(after, before);
      expect(
        events.where((e) => e.event.operation == 'hermes_conversation_parent'),
        isEmpty,
      );
    },
  );

  test(
    'conflicting known parent is refused through route quarantine',
    () async {
      await apply(_entry());
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(_thread))).write(
        const HermesChannelBindingsCompanion(
          remoteParentKnown: Value(true),
          remoteParentChannelId: Value('different-parent'),
        ),
      );
      final before = await binding();
      events.clear();
      final checks = <HermesConversationDescriptorCheck>[];
      await repository.applyConversationSnapshotQuarantining(
        HermesConversationSnapshot(
          gatewayId: 'gateway',
          deviceGeneration: 'generation',
          capabilityRevision: 1,
          topologyRevision: 1,
          conversations: [_entry(revision: 6)],
        ),
        complete: false,
        quarantine: (_, check, _) async => checks.add(check),
      );
      expect(checks, [HermesConversationDescriptorCheck.route]);
      expect(await binding(), before);
      expectEvent('refused_conflict');
      final refusal = events.singleWhere(
        (event) => event.event.id == 'chat.hermes_conversation_parent.observed',
      );
      expect(refusal.fields, {
        'conversationId': LogValue.count(before.conversationId),
        'result': LogValue.token('refused_conflict'),
      });
    },
  );

  Future<HermesChannelBinding> conflictingParent() async {
    await apply(_entry());
    await (db.update(
      db.hermesChannelBindings,
    )..where((t) => t.channelId.equals(_thread))).write(
      const HermesChannelBindingsCompanion(
        remoteParentKnown: Value(true),
        remoteParentChannelId: Value('different-parent'),
      ),
    );
    events.clear();
    return binding();
  }

  int refusedConflicts() => events
      .where(
        (e) =>
            e.event.operation == 'hermes_conversation_parent' &&
            e.fields['result'] == LogValue.token('refused_conflict'),
      )
      .length;

  test('an old update whose parent conflicts is skipped by the strict snapshot '
      'path, not rolled back', () async {
    final before = await conflictingParent();
    final result = await repository.applyConversationSnapshot(
      HermesConversationSnapshot(
        gatewayId: 'gateway',
        deviceGeneration: 'generation',
        capabilityRevision: 1,
        topologyRevision: 1,
        conversations: [
          _entry(),
          _entry(id: 'second-thread'),
        ],
      ),
      complete: false,
    );
    expect(result.outcome, HermesConversationOutcome.accepted);
    expect(await binding(), before);
    final second = await (db.select(
      db.hermesChannelBindings,
    )..where((t) => t.channelId.equals('second-thread'))).getSingleOrNull();
    expect(second, isNotNull);
    expect(second!.remoteParentChannelId, _root);
    expect(refusedConflicts(), 1);
  });

  test(
    'an old update with a different legacy id is ignored, as in 238',
    () async {
      await apply(_entry());
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.equals(_thread))).write(
        const HermesChannelBindingsCompanion(legacyChannelId: Value(_thread)),
      );
      final before = await binding();
      events.clear();
      final checks = <HermesConversationDescriptorCheck>[];
      final result = await repository.applyConversationSnapshotQuarantining(
        HermesConversationSnapshot(
          gatewayId: 'gateway',
          deviceGeneration: 'generation',
          capabilityRevision: 1,
          topologyRevision: 1,
          conversations: [_entry()],
        ),
        complete: false,
        quarantine: (_, check, _) async => checks.add(check),
      );
      expect(result.outcome, HermesConversationOutcome.accepted);
      expect(checks, isEmpty);
      expect(await binding(), before);
      expect(events, isEmpty);
    },
  );

  test('a repeated parent conflict is logged once per session', () async {
    final before = await conflictingParent();
    final checks = <HermesConversationDescriptorCheck>[];
    for (var i = 0; i < 2; i++) {
      await repository.applyConversationSnapshotQuarantining(
        HermesConversationSnapshot(
          gatewayId: 'gateway',
          deviceGeneration: 'generation',
          capabilityRevision: 1,
          topologyRevision: 1,
          conversations: [_entry(revision: 6)],
        ),
        complete: false,
        quarantine: (_, check, _) async => checks.add(check),
      );
    }
    expect(checks, [
      HermesConversationDescriptorCheck.route,
      HermesConversationDescriptorCheck.route,
    ]);
    expect(await binding(), before);
    expect(refusedConflicts(), 1);
  });

  test('native top-level descriptor records a known null parent', () async {
    await apply(_entry(parent: null));
    final row = await binding();
    expect(row.remoteParentKnown, isTrue);
    expect(row.remoteParentChannelId, isNull);
    expectEvent('set');
  });

  test('newer descriptor without a parent preserves a known parent', () async {
    await apply(_entry());
    events.clear();
    await apply(_entry(parent: null, revision: 6));
    expect((await binding()).remoteParentChannelId, _root);
    expect(events, isEmpty);
  });

  test('legacy descriptor preserves topology parent fields', () async {
    await apply(_entry(legacy: _thread));
    final row = await binding();
    expect(row.remoteParentKnown, isFalse);
    expect(row.remoteParentChannelId, isNull);
    expect(
      events.where((e) => e.event.operation == 'hermes_conversation_parent'),
      isEmpty,
    );
  });

  test(
    'backfill updates only the child in the descriptor gateway account',
    () async {
      await apply(_entry());
      final foreign = await repository.bindChannel(
        gatewayId: 'foreign',
        localDeviceId: 'device',
        channelId: _thread,
        displayName: 'Foreign thread',
      );
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.conversationId.equals(foreign.conversationId))).write(
        const HermesChannelBindingsCompanion(
          remoteParentKnown: Value(true),
          remoteParentChannelId: Value('foreign-parent'),
        ),
      );
      final foreignBefore =
          await (db.select(db.hermesChannelBindings)
                ..where((t) => t.conversationId.equals(foreign.conversationId)))
              .getSingle();
      // Select the qualified row explicitly; the remote identity is shared.
      final rows = await db.select(db.hermesChannelBindings).get();
      final local = rows.singleWhere(
        (r) =>
            r.channelId == _thread &&
            r.conversationId != foreign.conversationId,
      );
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.id.equals(local.id))).write(
        const HermesChannelBindingsCompanion(
          remoteParentKnown: Value(false),
          remoteParentChannelId: Value(null),
        ),
      );
      events.clear();
      await apply(_entry());
      final localAfter = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.id.equals(local.id))).getSingle();
      expect(localAfter.remoteParentChannelId, _root);
      expect(localAfter.remoteParentKnown, isTrue);
      expect(
        await (db.select(
          db.hermesChannelBindings,
        )..where((t) => t.id.equals(foreignBefore.id))).getSingle(),
        foreignBefore,
      );
      expectEvent('backfilled');
    },
  );
  test(
    'three saved agent threads named like their parent all get the parent back',
    () async {
      HermesConversationSnapshotEntry twin(String id) =>
          HermesConversationSnapshotEntry(
            address: HermesConversationAddress(
              gatewayId: 'gateway',
              rootChannelId: _root,
              remoteConversationId: id,
            ),
            threadId: id,
            legacyChannelId: null,
            parentConversationId: _root,
            title: 'Parent',
            origin: HermesConversationOrigin.agentThread,
            jobId: null,
            deleted: false,
            createdAt: DateTime.utc(2026, 11, 15),
            updatedAt: DateTime.utc(2026, 11, 15, 6),
            revision: 2,
          );
      final twins = [twin('twin-a'), twin('twin-b'), twin('twin-c')];
      Future<void> applyTwins() async {
        final result = await repository.applyConversationSnapshot(
          HermesConversationSnapshot(
            gatewayId: 'gateway',
            deviceGeneration: 'generation',
            capabilityRevision: 1,
            topologyRevision: 1,
            conversations: twins,
          ),
          complete: false,
        );
        expect(result.outcome, HermesConversationOutcome.accepted);
      }

      await applyTwins();
      // The rows as saved before the parent bridge existed.
      await db.customStatement(
        'UPDATE hermes_channel_bindings SET remote_parent_known=0, '
        "remote_parent_channel_id=NULL WHERE channel_id LIKE 'twin-%'",
      );
      events.clear();
      await applyTwins();
      final rows = await (db.select(
        db.hermesChannelBindings,
      )..where((t) => t.channelId.isIn(['twin-a', 'twin-b', 'twin-c']))).get();
      expect(rows, hasLength(3));
      for (final row in rows) {
        expect(row.remoteParentKnown, isTrue);
        expect(row.remoteParentChannelId, _root);
        expect(row.remoteRevision, 2);
      }
      expect(
        events
            .where((e) => e.event.operation == 'hermes_conversation_parent')
            .map((e) => e.fields['result']),
        List.filled(3, LogValue.token('backfilled')),
      );
    },
  );
  test(
    'same revision cannot backfill a row without matching route identity',
    () async {
      await apply(_entry());
      final local = await binding();
      await (db.update(
        db.hermesChannelBindings,
      )..where((t) => t.id.equals(local.id))).write(
        const HermesChannelBindingsCompanion(
          remoteParentKnown: Value(false),
          remoteParentChannelId: Value(null),
          rootChannelId: Value(null),
          threadId: Value(null),
          routeKind: Value(HermesConversationRouteKind.legacyUnresolved),
        ),
      );
      final before = await binding();
      events.clear();
      await apply(_entry());
      expect(await binding(), before);
      expect(events, isEmpty);
    },
  );
}
