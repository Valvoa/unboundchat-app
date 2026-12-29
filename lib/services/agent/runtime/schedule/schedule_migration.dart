// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../../core/database/database.dart';
import '../../../../features/agent/data/repositories/agent_schedule_job_repository.dart';
import '../../../../features/agent/data/repositories/agent_schedule_repository.dart';
import 'schedule_parser.dart';

/// Moves account-scoped legacy saved tasks into device-local cron rows once.
final class SchedulesToCronMigration {
  const SchedulesToCronMigration(this.database, this.legacy, this.jobs);

  final AppDatabase database;
  final AgentScheduleRepository legacy;
  final AgentScheduleJobRepository jobs;
  static const key = 'schedules_to_cron_v1';

  /// Returns the count imported by this call; a restored marker avoids repeats.
  Future<int> run() async {
    final prior = await (database.select(
      database.appDataMigrations,
    )..where((m) => m.migrationKey.equals(key))).getSingleOrNull();
    if (prior?.status == 'completed') return 0;
    final schedules = await legacy.list();
    var imported = 0;
    await database.transaction(() async {
      for (final old in schedules) {
        final exists = await (database.select(
          database.agentScheduleJobs,
        )..where((j) => j.legacyScheduleId.equals(old.id))).getSingleOrNull();
        if (exists != null) continue;
        final expression = _expression(old.rule);
        final parsed = parseSchedule(
          expression,
          timeZone: old.timezone,
          now: old.createdAt,
        );
        final due =
            old.nextDueAt ??
            parsed.nextAfter(DateTime.now().toUtc(), anchor: old.createdAt);
        if (due == null) continue;
        await jobs.create(
          prompt: old.prompt,
          name: old.title,
          scheduleExpr: expression,
          scheduleKind: parsed.kind,
          timeZone: old.timezone,
          nextDueAt: due,
          conversationId: old.conversationId,
          paused: !old.enabled,
          pausedReason: old.enabled ? null : 'legacy_disabled',
          repeatRemaining: parsed.kind == 'once' ? 1 : null,
          legacyScheduleId: old.id,
          createdBy: 'migration',
        );
        imported++;
      }
      await database
          .into(database.appDataMigrations)
          .insertOnConflictUpdate(
            AppDataMigrationsCompanion.insert(
              migrationKey: key,
              status: 'completed',
              attempts: Value((prior?.attempts ?? 0) + 1),
              detailsJson: Value(jsonEncode({'migrated': imported})),
              completedAt: Value(DateTime.now().toUtc()),
            ),
          );
    });
    return imported;
  }

  String _expression(AgentScheduleRule rule) {
    switch (rule.kind) {
      case 'once':
        return rule.at!.toUtc().toIso8601String();
      case 'interval':
        return 'every ${rule.everyHours}h';
      case 'daily':
        return 'every day at ${rule.time}';
      case 'weekly':
        final days = rule.weekdays
            .map(
              (day) => const [
                'monday',
                'tuesday',
                'wednesday',
                'thursday',
                'friday',
                'saturday',
                'sunday',
              ][day - 1],
            )
            .join(' ');
        return 'every $days at ${rule.time}';
      default:
        throw const FormatException('Unsupported legacy schedule');
    }
  }
}
