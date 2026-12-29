// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/exceptions.dart';
import '../../features/e2e/data/e2e_runtime_provider.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Transport ownership and diagnostics stay outside the Hermes feature kernel.
final hermesDiscardRecoveryProvider =
    Provider.autoDispose<Future<void> Function(int)>((ref) {
      final runtime = ref.watch(hermesE2eRuntimeProvider).asData?.value;
      return (id) async {
        if (!ref.mounted || runtime == null) {
          final error = StateError('Crash decision owner is unavailable');
          AppLogger.instance.event(
            LogEvents.apiHermesCrashDiscardDegraded,
            fields: {
              'stage': LogValue.token('crash_discard_owner'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
          );
          throw error;
        }
        await runtime.discardRecovery(id);
      };
    });
