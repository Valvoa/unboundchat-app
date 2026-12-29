// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('every engine source stays outside the UI and provider graph', () {
    final files = Directory('lib/services/backup')
        .listSync()
        .whereType<File>()
        .where((file) => file.path.split('/').last.startsWith('backup_job_'));
    expect(files.map((file) => file.path.split('/').last).toSet(), {
      'backup_job_engine.dart',
      'backup_job_context.dart',
      'backup_job_capture.dart',
      'backup_job_legacy_sources.dart',
      'backup_job_workspace_capture.dart',
      'backup_job_upload.dart',
      'backup_job_scheduled.dart',
    });
    for (final file in files) {
      final source = file.readAsStringSync();
      expect(source, isNot(contains('package:flutter/')), reason: file.path);
      expect(source, isNot(contains('riverpod')), reason: file.path);
      expect(source, isNot(contains('/presentation/')), reason: file.path);
      expect(source, isNot(contains('WidgetRef')), reason: file.path);
      expect(source, isNot(contains('BuildContext')), reason: file.path);
      expect(source, isNot(contains('backup_service.dart')), reason: file.path);
      expect(
        source.split('\n').length - 1,
        lessThanOrEqualTo(1500),
        reason: file.path,
      );
    }
  });

  test('legacy callers delegate and only the engine owns capture', () {
    final service = File(
      'lib/services/backup/backup_service.dart',
    ).readAsStringSync();
    final scheduler = File(
      'lib/services/backup/backup_scheduler.dart',
    ).readAsStringSync();
    final home = File('lib/home_shell_gate.dart').readAsStringSync();
    final preparation = File(
      'lib/home_shell_backup_preparation.dart',
    ).readAsStringSync();
    expect(service, contains('_engine.createBackup('));
    expect(service, contains('_engine.uploadBackup('));
    expect(service, isNot(contains('createConsistentSnapshot(')));
    expect(scheduler, contains('executeMobileCompatibility('));
    expect(scheduler, contains('executeDesktopCompatibility('));
    expect(home, contains('runHomeShellForegroundBackup('));
    expect(preparation, contains('.runForegroundBackup('));
    expect(home, contains('_backupLifetime.invalidate()'));
    expect(home, isNot(contains('.createBackup(')));
    expect(preparation, contains('engine.prepareHomeShellPendingBackup('));
    expect(preparation, isNot(contains('isAuthenticated()')));
    expect(service.split('\n').length - 1, lessThanOrEqualTo(1500));
  });
}
