// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:drift/drift.dart' show Value;

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../services/agent/runtime/schedule/schedule_platform.dart';
import '../../../../services/agent/runtime/schedule/schedule_provider.dart';
import '../../../../shared/providers/app_localizations_provider.dart';
import '../repositories/agent_schedule_job_repository.dart';
import '../repositories/agent_schedule_repository.dart';

/// Current account's task list, refreshed after every saved change.
final agentSchedulesProvider = StreamProvider<List<AgentSchedule>>((ref) {
  final repository = ref.watch(agentScheduleRepositoryProvider.future);
  return Stream.fromFuture(repository).asyncExpand((repository) async* {
    yield await repository.list();
    yield* repository.changes.asyncMap((_) => repository.list());
  });
});

/// Device-local cron rows are the only live scheduled jobs after cutover.
final agentScheduleJobRepositoryProvider = Provider<AgentScheduleJobRepository>(
  (ref) => AgentScheduleJobRepository(ref.watch(databaseProvider)),
);

final agentScheduleJobsProvider = StreamProvider<List<AgentScheduleJob>>((ref) {
  final jobs = ref.watch(agentScheduleJobRepositoryProvider);
  final migration = ref.watch(runtimeScheduleMigrationProvider.future);
  return Stream.fromFuture(migration).asyncExpand((_) => jobs.watch());
});

final agentScheduleJobControlsProvider = Provider<AgentScheduleJobControls>((
  ref,
) {
  final jobs = ref.watch(agentScheduleJobRepositoryProvider);
  return AgentScheduleJobControls(
    jobs,
    SchedulePlatform(
      jobs,
      wakeTitle: () =>
          ref.read(appLocalizationsProvider).agentScheduleNotificationTitle,
      wakeBody: () => ref
          .read(appLocalizationsProvider)
          .agentScheduleNotificationBody('UnboundChat'),
    ).register,
  );
});

final class AgentScheduleJobControls {
  const AgentScheduleJobControls(this.jobs, this.registerPlatform);

  final AgentScheduleJobRepository jobs;
  final Future<void> Function() registerPlatform;

  Future<void> setPaused(AgentScheduleJob job, bool paused) async {
    await jobs.update(
      job,
      AgentScheduleJobsCompanion(
        paused: Value(paused),
        pausedReason: Value(paused ? 'paused' : null),
      ),
    );
    await registerPlatform();
  }

  Future<void> remove(AgentScheduleJob job) async {
    await jobs.remove(job.id);
    await registerPlatform();
  }
}
