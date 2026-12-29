// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import '../../../../../helpers/service_failure_logs.dart';

void main() {
  test(
    'selection release waits for active work, retries retain ownership',
    () async {
      var cleanups = 0;
      final handle = SettingsImportedBackupFile.owned(
        filePath: '/synthetic',
        cleanup: () async {
          cleanups++;
        },
      );
      for (var retry = 0; retry < 2; retry++) {
        await handle.withLease(
          () async =>
              RestoreResult.failure('key', BackupErrorType.invalidSecurityKey),
        );
        expect(cleanups, 0);
      }
      final finished = Completer<void>();
      final active = handle.withLease(() => finished.future);
      await handle.release();
      expect(cleanups, 0);
      finished.complete();
      await active;
      expect(cleanups, 1);
      await handle.release();
      expect(cleanups, 1);
    },
  );
  test('cleanup failure is diagnosed without leaking a path', () async {
    final logs = captureServiceFailureLogs();
    final handle = SettingsImportedBackupFile.owned(
      filePath: 'private-failure-content',
      cleanup: () async {
        throw StateError('private-failure-content');
      },
    );
    await expectLater(handle.release(), throwsStateError);
    expect(
      logs,
      contains(
        allOf(
          contains('event=backup.restore_cleanup.degraded'),
          contains('errorCode=operation_invalid_state'),
          contains('errorRuntimeType=StateError'),
        ),
      ),
    );
    expect(logs.join('\n'), isNot(contains('private-failure-content')));
  });
}
