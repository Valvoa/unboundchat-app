// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';

void main() {
  test('id renders subsystem, operation, and outcome', () {
    expect(LogEvents.syncPushTimedOut.id, 'sync.push.timed_out');
    expect(
      const LogEvent(
        LogSubsystem.tools,
        'diagnostic',
        LogOutcome.trace,
        category: LogCategory.tools,
      ).id,
      'tools.diagnostic.trace',
    );
  });

  test('outcome determines level for every outcome', () {
    const expectedLevels = {
      LogOutcome.started: LogLevel.info,
      LogOutcome.progress: LogLevel.info,
      LogOutcome.ok: LogLevel.info,
      LogOutcome.degraded: LogLevel.warning,
      LogOutcome.failed: LogLevel.error,
      LogOutcome.timedOut: LogLevel.warning,
      LogOutcome.cancelled: LogLevel.warning,
      LogOutcome.blocked: LogLevel.warning,
      LogOutcome.observed: LogLevel.info,
      LogOutcome.firstToken: LogLevel.info,
      LogOutcome.trace: LogLevel.debug,
    };

    expect(expectedLevels.keys, unorderedEquals(LogOutcome.values));
    for (final entry in expectedLevels.entries) {
      final event = LogEvent(
        LogSubsystem.sync,
        'test_operation',
        entry.key,
        category: LogCategory.sync,
      );
      expect(event.level, entry.value, reason: entry.key.name);
    }
  });

  test('remote defaults false', () {
    const event = LogEvent(
      LogSubsystem.sync,
      'default_remote_probe',
      LogOutcome.observed,
      category: LogCategory.sync,
    );

    expect(event.remote, isFalse);
  });

  test('only reviewed content-free events opt in to remote telemetry', () {
    final remoteIds = LogEvents.values
        .where((event) => event.remote)
        .map((event) => event.id)
        .toSet();

    expect(remoteIds, {
      'agent.browser_erase.failed',
      'agent.browser_erase.timed_out',
      'agent.browser_erase_pending.observed',
      'agent.browser_erase_cleared.ok',
      'performance.startup.observed',
      'performance.logger_storage.observed',
      'storage.schema_migration.observed',
      'settings.snapshot.observed',
      'chat.turn.first_token',
      'performance.session_summary.observed',
      'ui.notification_open.ok',
    });
  });

  test('upload plumbing never emits remotely or becomes a breadcrumb', () {
    for (final event in [
      LogEvents.analyticsAsyncOperationDegraded,
      LogEvents.analyticsAsyncOperationTimedOut,
      LogEvents.analyticsLogBufferPersistDegraded,
      LogEvents.analyticsLogBufferDrainObserved,
      LogEvents.analyticsLogBufferDrainDegraded,
      LogEvents.analyticsLogBufferDrainTimedOut,
      LogEvents.analyticsRemoteUploadDegraded,
      LogEvents.analyticsRemoteUploadTimedOut,
      LogEvents.analyticsRemoteUploadObserved,
      LogEvents.analyticsRemoteUploadOk,
    ]) {
      expect(event.localOnly, isTrue, reason: event.id);
      expect(event.remote, isFalse, reason: event.id);
    }
  });

  test('registry ids, operations, and support categories are valid', () {
    final operationPattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
    final ids = <String>{};

    expect(LogEvents.values, isNotEmpty);
    for (final event in LogEvents.values) {
      expect(
        operationPattern.hasMatch(event.operation),
        isTrue,
        reason: event.id,
      );
      expect(ids.add(event.id), isTrue, reason: 'duplicate id: ${event.id}');
      final category = event.category.name.toUpperCase();
      final level = event.level.name.toUpperCase();
      final line =
          '[2026-07-27 10:11:12.345] $level [$category] event=${event.id}';
      expect(
        AppLogger.projectSupportLogMetadata(line),
        line,
        reason: '${event.id} must survive support-log projection',
      );
    }
  });
}
