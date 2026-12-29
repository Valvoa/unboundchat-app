// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/recovery_diagnostics.dart';

void main() {
  test('long recovery stages emit heartbeats and a terminal status', () async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-recovery-heartbeat-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/app_logs.txt');
    await file.create();
    final logger = AppLogger.forTesting(logFile: file);
    final elapsed = Stopwatch()..start();

    await traceRecoveryStage<void>(
      operation: RecoveryDiagnosticOperation.databaseReplacement,
      stage: 'waitingForExports',
      totalElapsed: elapsed,
      heartbeatInterval: const Duration(milliseconds: 10),
      logger: logger,
      action: () => Future<void>.delayed(const Duration(milliseconds: 35)),
    );
    await logger.waitForPendingWrites();

    final contents = await file.readAsString();
    expect(contents, contains('event=recovery.database_replacement.started'));
    expect(contents, contains('event=recovery.database_replacement.progress'));
    expect(contents, contains('event=recovery.database_replacement.ok'));
    expect(contents, contains('stage=waiting_for_exports status=started'));
    expect(contents, contains('stage=waiting_for_exports status=heartbeat'));
    expect(contents, contains('stage=waiting_for_exports status=completed'));
  });
}
