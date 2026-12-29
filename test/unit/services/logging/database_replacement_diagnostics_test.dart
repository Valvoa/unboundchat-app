// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/logging/recovery_diagnostics.dart';

void main() {
  for (final error in [
    StateError('PRIVATE_PROVIDER_DETAIL'),
    const LocalDataWorkAdmissionException(),
    TimeoutException('PRIVATE_PROVIDER_DETAIL'),
  ]) {
    test('provider rebuild exports cause ${error.runtimeType}', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final settings = AppLogger.instance.settings;
      AppLogger.instance.updateSettings(
        const LogSettings(loggingEnabled: false),
      );
      addTearDown(() => AppLogger.instance.updateSettings(settings));
      await expectLater(
        traceProviderRebuild<void>(
          provider: 'tasks_repository',
          action: () => throw error,
        ),
        throwsA(same(error)),
      );
      final exported = AppLogger.projectSupportLogMetadata(lines.join('\n'));
      final terminal = exported.split('\n').last;
      expect(terminal, contains('provider=tasks_repository'));
      expect(terminal, contains('elapsedMs='));
      expect(terminal, contains('errorRuntimeType='));
      expect(
        terminal,
        contains(
          'errorCode=${error is LocalDataWorkAdmissionException
              ? AppErrorCode.localDataWorkAdmissionBlocked
              : error is TimeoutException
              ? AppErrorCode.localDataProviderRebuildTimedOut
              : AppErrorCode.localDataProviderRebuildFailed}',
        ),
      );
      expect(
        terminal,
        contains(
          'event=recovery.provider_rebuild.${error is TimeoutException ? 'timed_out' : 'failed'}',
        ),
      );
      expect(lines.join('\n'), isNot(contains('PRIVATE_PROVIDER_DETAIL')));
      expect(exported, isNot(contains('PRIVATE_PROVIDER_DETAIL')));
    });
  }
  for (final known in [true, false]) {
    test('replacement failure has a stable code known=$known', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final error = known
          ? const LocalDataWorkAdmissionException()
          : StateError('private error detail');
      await expectLater(
        traceRecoveryStage<void>(
          operation: RecoveryDiagnosticOperation.databaseReplacement,
          stage: 'rebuildingProviders',
          totalElapsed: Stopwatch()..start(),
          action: () async => throw error,
        ),
        throwsA(same(error)),
      );
      expect(
        lines.join('\n'),
        contains(
          'errorCode=${known ? AppErrorCode.localDataWorkAdmissionBlocked : AppErrorCode.databaseRestoreRecoveryUnavailable}',
        ),
      );
      expect(
        lines.join('\n'),
        contains(
          'errorRuntimeType=${known ? 'ApplicationError' : 'StateError'}',
        ),
      );
      expect(lines.join('\n'), isNot(contains('private error detail')));
    });
  }
}
