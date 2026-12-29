// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import '../../../helpers/runtime_privacy_fixture.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_run_ownership.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_job_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_engine.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

class _Origin extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Origin(this.session, this.token);

  @override
  final AgentRunCancellationToken token;

  @override
  final AgentSessionRecord session;
}

class _Files extends Fake implements WorkspaceFileStore {}

class _Fire extends Fake implements ScheduleFireDelegate {}

class _Notifier extends Fake implements ScheduleDeliveryNotifier {}

void main() {
  test('v2 cron creates, lists, updates and removes a chat job', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final session = await DriftSessionStore(
      db,
    ).openChatSession(conversation.id);
    final token = AgentRunCancellationToken(
      runId: 1,
      syncId: 'synthetic-origin',
      localDataIdentity: db.localDataIdentity,
    );
    addTearDown(token.dispose);
    final origin = _Origin(session, token);
    final now = DateTime.utc(2026, 9, 28, 12);
    final jobs = AgentScheduleJobRepository(db, clock: () => now);
    final engine = DriftScheduleEngine(
      authority: ScheduleRunAuthority(
        privacyPolicy: runtimePrivacyPolicyFixture,
        identity: db.localDataIdentity,
        barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
        generation: 0,
        beginTransfer: () => null,
      ),
      registerOwner: (_, _, _) {},
      database: db,
      jobs: jobs,
      sessions: DriftSessionStore(db),
      runs: AgentRunRepository(db),
      messages: MessageRepositoryImpl(db),
      files: _Files(),
      fire: _Fire(),
      notifier: _Notifier(),
      timeZone: () => 'Europe/Zagreb',
      clock: () => now,
    );

    await expectLater(
      engine.manage(
        const CronJobCommand('create', {
          'name': 'Brief',
          'prompt': 'Summarize today',
          'schedule': '0 25 * * *',
        }),
        origin: origin,
      ),
      throwsA(isA<FormatException>()),
    );
    expect(await jobs.list(), isEmpty);

    final made = await engine.manage(
      const CronJobCommand('create', {
        'name': 'Brief',
        'prompt': 'Summarize today',
        'schedule': 'every 1h',
      }),
      origin: origin,
    );
    expect(made['success'], isTrue);
    final id = (made['job'] as Map)['id'] as String;
    expect((await jobs.list()).single.conversationId, conversation.id);

    final listed = await engine.manage(
      const CronJobCommand('list', {}),
      origin: origin,
    );
    expect((listed['jobs'] as List).single['id'], id);

    final changed = await engine.manage(
      CronJobCommand('update', {
        'job_id': id,
        'name': 'Evening brief',
        'paused': true,
      }),
      origin: origin,
    );
    expect(changed['success'], isTrue);
    expect((await jobs.list()).single.name, 'Evening brief');
    expect((await jobs.list()).single.paused, isTrue);

    final removed = await engine.manage(
      CronJobCommand('remove', {'job_id': id}),
      origin: origin,
    );
    expect(removed['success'], isTrue);
    expect(await jobs.list(), isEmpty);
  });
}
