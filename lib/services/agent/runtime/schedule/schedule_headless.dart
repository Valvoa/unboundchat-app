// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show Platform;
import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../subscription/subscription_providers.dart';
import 'schedule_engine.dart';
import 'schedule_diagnostics.dart';
import 'schedule_headless_context.dart';
import 'schedule_platform.dart';
import 'schedule_provider.dart';
import '../../../logging/platform_failure_diagnosis.dart';

/// Entry point launched by Android WorkManager and iOS BGProcessingTask.
@pragma('vm:entry-point')
Future<void> agentScheduleHeadlessMain() async {
  // Headless entrypoints bypass main(); install the same failure diagnosis.
  installPlatformFailureClassifier();
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  ProviderContainer? container;
  var loggerReady = false;
  var succeeded = false;
  try {
    await AppLogger.instance.init();
    loggerReady = true;
    container = createAgentScheduleHeadlessContainer();
    await runAgentScheduleHeadless(
      container,
      trigger: Platform.isIOS
          ? ScheduleRunTrigger.iosBackgroundTask
          : ScheduleRunTrigger.androidWorker,
    );
    succeeded = true;
  } catch (error, stackTrace) {
    if (loggerReady) {
      AppLogger.instance.event(
        scheduleTickErrorEvent(error),
        fields: {
          'trigger': LogValue.token('headless'),
          'phase': LogValue.token(
            scheduleErrorPhase(error, fallback: 'headless_startup'),
          ),
          'reason': LogValue.token(scheduleFailureReason(error)),
          'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
        },
        error: scheduleUnderlyingError(error),
        stackTrace: stackTrace,
      );
    }
  } finally {
    container?.dispose();
    try {
      await SchedulePlatform.channel.invokeMethod<void>('complete', {
        'success': succeeded,
      });
    } catch (error, stackTrace) {
      if (loggerReady) {
        AppLogger.instance.event(
          scheduleTickErrorEvent(error),
          fields: {
            'trigger': LogValue.token('headless'),
            'phase': LogValue.token('headless_reply'),
            'reason': LogValue.token(scheduleFailureReason(error)),
            'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
          },
          error: scheduleUnderlyingError(error),
          stackTrace: stackTrace,
        );
      }
    }
  }
}

/// Runs account-bound startup in [createAgentScheduleHeadlessContainer].
/// The platform entry owns the container and the native completion reply.
Future<void> runAgentScheduleHeadless(
  ProviderContainer container, {
  required ScheduleRunTrigger trigger,
}) async {
  if (!container.read(scheduleHeadlessLocalOnlyProvider)) {
    throw StateError('Schedule worker requires its local-only container');
  }
  // Restore only the local owner. Auth restoration can rotate the foreground
  // isolate's refresh token and must never run in this independent engine.
  await schedulePhase(
    'headless_identity',
    () => container
        .read(localDataIdentityProvider.notifier)
        .initializeFromPersistedIdentity(),
  );
  // There is no UI listener in this engine. Keep the local plan read active
  // and settle it before privacy admission checks the saved Pro preference.
  final plan = container.listen(subscriptionStatusProvider, (_, _) {});
  try {
    await schedulePhase(
      'headless_entitlements',
      () => container.read(subscriptionStatusProvider.future),
    );
    final engine = await schedulePhase(
      'headless_graph',
      () => container.read(runtimeScheduleEngineProvider.future),
    );
    await schedulePhase('headless_scan', () => engine.runDue(trigger: trigger));
  } finally {
    plan.close();
  }
}
