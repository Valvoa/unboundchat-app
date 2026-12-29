// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/e2e/data/verified_engine_snapshot_diagnostics.dart';
import 'package:unboundchat/services/e2e/agent_profile.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

const _openclaw = AgentProfile(
  engine: AgentEngineKind.openclaw,
  displayName: 'private-profile-name-sentinel',
  engineVersion: '1.2.3',
  state: AgentProfileState.ready,
  capabilities: AgentCapabilities.openclaw,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late List<String> logs;
  setUp(() {
    db = createTestDatabase();
    repository = DriftHermesMessengerRepository(
      db,
      now: () => DateTime.utc(2026, 10, 28),
      historyDiagnostics: AppLogger.instance.event,
    );
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    await repository.settleIconAssignments();
    AppLogger.instance.clearSessionSink();
    await db.close();
  });

  Future<int> bind(String channel) async => (await repository.bindChannel(
    gatewayId: 'gateway',
    localDeviceId: 'device',
    channelId: channel,
    displayName: 'Hermes editable label',
  )).conversationId;

  Future<Conversation> load(int id) =>
      (db.select(db.conversations)..where((t) => t.id.equals(id))).getSingle();

  test(
    'lazy backfill merges settings, keeps timestamp, and omits identity',
    () async {
      final id = await bind('old');
      await (db.update(db.conversations)..where((t) => t.id.equals(id))).write(
        const ConversationsCompanion(
          agentSettings: Value(
            '{"autonomy":"ask_every_time","historyImport":{"state":"ready"}}',
          ),
        ),
      );
      await repository.recordVerifiedAgentProfile('gateway', _openclaw);
      final first = (await load(id)).agentSettings;
      final settings = jsonDecode(first!) as Map<String, dynamic>;
      expect(settings['autonomy'], 'ask_every_time');
      expect(settings['historyImport'], {'state': 'ready'});
      expect(settings['verifiedEngine'], {
        'engineKind': 'openclaw',
        'verifiedAt': '2026-10-28T00:00:00.000Z',
      });
      expect(first, isNot(contains('private-profile-name-sentinel')));
      expect(first, isNot(contains('1.2.3')));
      await repository.recordVerifiedAgentProfile('gateway', _openclaw);
      expect((await load(id)).agentSettings, first);
      expect(logs.join(), contains('reason=backfilled'));
      expect(logs.join(), isNot(contains('private-profile-name-sentinel')));
    },
  );

  test('new conversation atomically receives the last verified kind', () async {
    repository.setE2eGateways({'gateway'});
    await repository.recordVerifiedAgentProfile('gateway', _openclaw);
    final id = await bind('new');
    expect(
      VerifiedEngineSnapshot.parse((await load(id)).agentSettings)?.engineKind,
      AgentEngineKind.openclaw,
    );
    expect(logs.join(), contains('reason=recorded'));
    repository.setE2eGateways({});
    final unknown = await bind('unknown');
    expect((await load(unknown)).agentSettings, isNull);
  });

  test(
    'H2PAIR adding an encrypted route preserves the first Simple engine',
    () async {
      await repository.recordVerifiedAgentProfile('gateway', _openclaw);
      repository.setE2eGateways({'gw-second'});
      final id = await bind('after-pairing');
      expect(
        VerifiedEngineSnapshot.parse(
          (await load(id)).agentSettings,
        )?.engineKind,
        AgentEngineKind.openclaw,
      );
    },
  );

  for (final raw in ['private-invalid-json', '[]', 'null', '17']) {
    test(
      'invalid settings $raw skip one row and backfill two others',
      () async {
        final first = await bind('first');
        final invalid = await bind('invalid');
        final last = await bind('last');
        await (db.update(db.conversations)..where((t) => t.id.equals(invalid)))
            .write(ConversationsCompanion(agentSettings: Value(raw)));
        await (db.update(
          db.conversations,
        )..where((t) => t.id.equals(last))).write(
          const ConversationsCompanion(agentSettings: Value('{"keep":1}')),
        );

        await repository.recordVerifiedAgentProfile('gateway', _openclaw);

        for (final id in [first, last]) {
          expect(
            VerifiedEngineSnapshot.parse(
              (await load(id)).agentSettings,
            )?.engineKind,
            AgentEngineKind.openclaw,
          );
        }
        expect(jsonDecode((await load(last)).agentSettings!)['keep'], 1);
        expect((await load(invalid)).agentSettings, raw);
        final degraded = logs.where(
          (line) => line.contains('event=api.agent_profile.degraded'),
        );
        expect(degraded, hasLength(1));
        expect(degraded.single, contains('count=1'));
        expect(degraded.single, contains('errorRuntimeType='));
        expect(
          degraded.single,
          contains('errorCode=agent_engine_snapshot_invalid'),
        );
        expect(
          logs.singleWhere((line) => line.contains('reason=backfilled')),
          contains('count=2'),
        );
        expect(logs.join(), isNot(contains('private-invalid-json')));
      },
    );
  }

  test(
    'failed transaction preserves verification for a newly bound chat',
    () async {
      final old = await bind('old');
      await db.customStatement('''CREATE TRIGGER fail_snapshot
      BEFORE UPDATE OF agent_settings ON conversations
      BEGIN SELECT RAISE(ABORT, 'snapshot_test_failure'); END''');

      final escaped = <Object>[];
      // Keep observing the cache even if storage incorrectly escapes its boundary.
      await repository.recordVerifiedAgentProfile('gateway', _openclaw).onError(
        (Object error, StackTrace stack) {
          escaped.add(error);
        },
      );

      expect((await load(old)).agentSettings, isNull);
      final failed = logs.where(
        (line) => line.contains('reason=snapshot_store_failed'),
      );
      expect(failed, hasLength(1));
      expect(failed.single, contains('errorRuntimeType='));
      expect(
        failed.single,
        contains('errorCode=agent_engine_snapshot_store_failed'),
      );
      await db.customStatement('DROP TRIGGER fail_snapshot');
      final fresh = await bind('fresh');
      expect(
        VerifiedEngineSnapshot.parse(
          (await load(fresh)).agentSettings,
        )?.engineKind,
        AgentEngineKind.openclaw,
      );
      expect(escaped, isEmpty);
    },
  );

  test('invalid snapshot cannot assert an engine and reports its reason', () {
    expect(
      readVerifiedEngineSnapshot('{"verifiedEngine":{"engineKind":"alien"}}'),
      isNull,
    );
    expect(logs.join(), contains('reason=invalid_snapshot'));
    expect(logs.join(), contains('errorCode=agent_engine_snapshot_invalid'));
  });
}
