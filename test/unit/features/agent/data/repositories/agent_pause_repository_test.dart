// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import '../../../../../helpers/test_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';

void main() {
  test(
    'atomic ownership rejects siblings, stale deletes and claimed effects',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final other = AgentPauseRepository(db);
      final run = await runs.createRun(query: 'Test', title: 'Test');
      AgentPauseRecord pause(String id, {DateTime? claimedAt}) {
        final digest = AgentPauseRepository.digestArguments({});
        return AgentPauseRecord(
          runId: run.id,
          accountNamespace: 'guest',
          capability: 'v2_test',
          arguments: const {},
          argumentsDigest: digest,
          payloadDigest: digest,
          permissionCategory: 'workspace_content_read',
          permissionScope: null,
          deadline: DateTime.utc(2030),
          stepId: 1,
          toolCallId: id,
          claimedAt: claimedAt,
          continuation: const {'version': 2},
        );
      }

      final a = pause('a');
      final b = pause('b');
      final saved = await Future.wait([
        runs.pauses.saveIfOwned(a, expected: null, canWrite: () => true),
        other.saveIfOwned(b, expected: null, canWrite: () => true),
      ]);
      expect(saved.where((value) => value), hasLength(1));
      final winner = saved.first ? a : b;
      final loser = saved.first ? b : a;
      expect(await other.deleteIfOwned(loser, canWrite: () => true), isFalse);
      expect(
        await other.saveIfOwned(loser, expected: loser, canWrite: () => true),
        isFalse,
      );
      final claimed = pause(winner.toolCallId, claimedAt: DateTime.utc(2026));
      await runs.pauses.save(claimed);
      expect(await other.deleteIfOwned(winner, canWrite: () => true), isFalse);
      expect(
        await other.saveIfOwned(loser, expected: winner, canWrite: () => true),
        isFalse,
      );
      expect(
        await other.saveIfOwned(loser, expected: claimed, canWrite: () => true),
        isFalse,
      );
      expect((await other.get(run.id))?.claimedAt?.toUtc(), claimed.claimedAt);
      var admissionChecks = 0;
      await expectLater(
        other.deleteIfOwned(claimed, canWrite: () => ++admissionChecks == 1),
        throwsA(isA<AgentRunCancelledException>()),
      );
      expect(await other.get(run.id), isNotNull);
      expect(await other.deleteIfOwned(claimed, canWrite: () => true), isTrue);
      // An unreadable row still occupies the durable slot: do not repair it by
      // replacing an uncertain effect with a new replayable continuation.
      await runs.pauses.save(a);
      await (db.update(
        db.agentPermissionPauses,
      )).write(const AgentPermissionPausesCompanion(argumentsJson: Value('{')));
      expect(
        await other.saveIfOwned(b, expected: null, canWrite: () => true),
        isFalse,
      );
    },
  );

  test('v2 pause validates the same call payload as v1', () {
    final arguments = <String, dynamic>{'path': '/chat/file.txt'};
    final digest = AgentPauseRepository.digestArguments(arguments);
    AgentPauseRecord pause(int version, Map<String, dynamic> savedArguments) =>
        AgentPauseRecord(
          runId: 1,
          accountNamespace: 'guest',
          capability: 'v2_read_file',
          arguments: arguments,
          argumentsDigest: digest,
          payloadDigest: digest,
          permissionCategory: 'workspace_content_read',
          permissionScope: null,
          deadline: DateTime(2030),
          stepId: 2,
          toolCallId: 'call#0',
          continuation: {
            'version': version,
            'pendingTools': [
              {
                'id': 'call#0',
                'type': 'function',
                'function': {
                  'name': 'v2_read_file',
                  'arguments': '{"path":"${savedArguments['path']}"}',
                },
              },
            ],
          },
        );
    expect(pause(1, arguments).isStructurallyValid, isTrue);
    expect(pause(2, arguments).isStructurallyValid, isTrue);
    expect(pause(3, arguments).isStructurallyValid, isFalse);
    expect(pause(2, {'path': '/chat/other.txt'}).isStructurallyValid, isFalse);
  });
}
