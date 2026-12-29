// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';

import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../repositories/model_repository.dart';

/// Device-local, account-partitioned MRU, with the model MRU's exact cap.
final recentAgentsProvider =
    NotifierProvider<RecentModelsNotifier, List<String>>(
      () =>
          RecentModelsNotifier(storageKey: 'recent_agent_keys', kind: 'agent'),
    );
final pickerRecentAgentsProvider = Provider<List<String>>(
  (ref) => ref.watch(recentAgentsProvider),
);

/// A preference failure must never misreport an already queued chat as unsent.
Future<void> recordRecentAgent(
  RecentModelsNotifier recents,
  String id, {
  bool Function()? isCurrent,
}) async {
  final watch = Stopwatch()..start();
  AppLogger.instance.event(
    LogEvents.modelAgentPrefsStarted,
    fields: {
      'step': LogValue.token('recent'),
      'gatewayId': LogValue.ref(LogRef.gateway(id)),
    },
  );
  try {
    if (isCurrent?.call() == false) {
      throw StateError('agent_recents_owner_retired');
    }
    await bounded(
      recents.addRecentModel(id),
      within: InteractionBudgets.storage,
      onTimeout: LogEvents.modelAgentPrefsTimedOut,
      fields: {
        'step': LogValue.token('recent'),
        'gatewayId': LogValue.ref(LogRef.gateway(id)),
      },
    );
    if (!recents.isLoaded) {
      throw StateError('agent_recents_unresolved');
    }
    AppLogger.instance.event(
      LogEvents.modelAgentPrefsOk,
      fields: {
        'step': LogValue.token('recent'),
        'gatewayId': LogValue.ref(LogRef.gateway(id)),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
      },
    );
  } catch (error) {
    AppLogger.instance.event(
      error is TimeoutException
          ? LogEvents.modelAgentPrefsTimedOut
          : LogEvents.modelAgentPrefsFailed,
      fields: {
        'step': LogValue.token('recent'),
        'gatewayId': LogValue.ref(LogRef.gateway(id)),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          stableDiagnosticErrorCode(error, 'storage'),
        ),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
      },
    );
  }
}
