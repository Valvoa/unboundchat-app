// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/agent/data/providers/agent_schedule_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/features/agent/data/providers/runtime_hub_providers.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_repository.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_provider.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/runtime/migration/runtime_v2_migration_providers.dart';
import 'package:unboundchat/services/agent/runtime/tools/runtime_v2_executors.dart';
import 'package:unboundchat/services/agent/runtime/learning/learning_coordinator_impl.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';

import '../../../../../helpers/test_database.dart';

class _Facade extends Fake implements AgentRuntimeFacade {
  _Facade(this.turns);
  final StreamController<RuntimeTurnState> turns;

  @override
  Stream<RuntimeTurnState> watchTurn(int conversationId) => turns.stream;
}

class _Skills extends Fake implements SkillRepository {
  @override
  Future<List<SkillPackage>> all({
    bool includeArchived = false,
    int? projectId,
  }) async => [];
}

class _Files extends Fake implements WorkspaceFileStore {
  @override
  Stream<List<WorkspaceEntry>> watch(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) => Stream.value([]);
}

class _Coordinator extends Fake implements LearningCoordinatorImpl {
  @override
  Stream<List<LearningReceipt>> watchPendingProposals() => Stream.value([]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final source in <String, StreamProvider<dynamic>>{
    'tasks': agentSchedulesProvider,
    'jobs': agentScheduleJobsProvider,
    'skills': runtimeHubSkillsProvider,
    'archive': runtimeHubMemoryArchiveProvider,
    'proposals': runtimeHubPendingProposalsProvider,
    'revisions': agentRunWorkspaceRevisionsProvider((7, 'run-7', 0)),
  }.entries) {
    test(
      '${source.key} stream captures dependencies before disposal',
      () async {
        SharedPreferences.setMockInitialValues({});
        final database = createTestDatabase();
        addTearDown(database.close);
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(database),
            workspaceFileStoreProvider.overrideWith((ref) async => _Files()),
            runtimeHubSkillRepositoryProvider.overrideWith(
              (ref) async => _Skills(),
            ),
            runtimeScheduleMigrationProvider.overrideWith((ref) async {}),
            agentLearningCoordinatorProvider.overrideWith(
              (ref) async => _Coordinator(),
            ),
          ],
        );
        await container.read(workspaceFileStoreProvider.future);
        await container.read(runtimeHubSkillRepositoryProvider.future);
        await container.read(agentScheduleRepositoryProvider.future);
        await container.read(runtimeScheduleMigrationProvider.future);
        await container.read(agentLearningCoordinatorProvider.future);
        final deferred = Provider((ref) {
          // Pin the build/listen gap without replacing the production factory.
          // ignore: invalid_use_of_internal_member
          return source.value.create(ref);
        });
        final stream = container.read(deferred);
        container.dispose();
        if (source.key == 'revisions') {
          expect(await stream.isEmpty, isTrue);
        } else if (source.key == 'archive') {
          expect(await stream.first, isNull);
        } else {
          expect(await stream.first, isEmpty);
        }
      },
    );
  }

  test(
    'async migration refuses a disposed owner after its first await',
    () async {
      SharedPreferences.setMockInitialValues({});
      final database = createTestDatabase();
      addTearDown(database.close);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          workspaceFileStoreProvider.overrideWith((ref) async => _Files()),
        ],
      );
      await container.read(workspaceFileStoreProvider.future);
      await container.read(runtimeV2SkillRepositoryProvider.future);
      await container.read(
        localDataSharedPreferencesProvider(const LocalDataIdentity.guest()),
      );
      final deferred = Provider((ref) {
        // Exercise the real async factory while controlling its owner lifetime.
        // ignore: invalid_use_of_internal_member
        return runtimeV2DataMigratorProvider.create(ref);
      });
      final future = container.read(deferred);
      container.dispose();
      await expectLater(
        future,
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
    },
  );

  test('session stream can start after its provider is disposed', () async {
    final database = createTestDatabase();
    addTearDown(database.close);
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(database)],
    );
    final deferred = Provider((ref) {
      final provider = sessionRunMessagesProvider((
        conversationId: 7,
        runId: 3,
      ));
      // Pin the gap between Riverpod building and listening to the stream.
      // ignore: invalid_use_of_internal_member
      return provider.create(ref);
    });
    final stream = container.read(deferred);
    container.dispose();
    expect(await stream.first, isEmpty);
  });

  test(
    'turn and session watchers release when their last listener leaves',
    () async {
      final database = createTestDatabase();
      addTearDown(database.close);
      var turnCancelled = false;
      final turns = StreamController<RuntimeTurnState>.broadcast(
        onCancel: () => turnCancelled = true,
      );
      addTearDown(turns.close);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          agentRuntimeFacadeProvider.overrideWithValue(_Facade(turns)),
        ],
      );
      addTearDown(container.dispose);
      final turn = runtimeTurnStateProvider(7);
      final rows = sessionRunMessagesProvider((conversationId: 7, runId: 3));
      final turnSubscription = container.listen(turn, (_, _) {});
      final rowsSubscription = container.listen(rows, (_, _) {});
      await container.pump();
      expect(container.exists(turn), isTrue);
      expect(container.exists(rows), isTrue);
      turnSubscription.close();
      rowsSubscription.close();
      await container.pump();
      expect(container.exists(turn), isFalse);
      expect(container.exists(rows), isFalse);
      expect(turnCancelled, isTrue);
    },
  );
}
