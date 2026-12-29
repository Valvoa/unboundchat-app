// SPDX-License-Identifier: MIT
import '../../core/local_data/local_data_identity.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Resolves scheduler preferences against the current device/account scope.
class SyncSchedulerPreferences {
  SyncSchedulerPreferences(this._identity);

  final LocalDataIdentity Function() _identity;

  Future<LocalDataPreferences> load() =>
      LocalDataPreferences.getInstance(_identity());

  String physicalKey(String logicalKey) =>
      localDataPreferenceKey(_identity(), logicalKey);

  Future<bool> takePendingSync(String pendingKey) async {
    final prefs = await load();
    final pending = prefs.getString(pendingKey);
    if (pending == null) return false;

    await prefs.remove(pendingKey);
    AppLogger.instance.event(
      LogEvents.syncPendingQueueObserved,
      fields: {'source': LogValue.token('background_flag')},
    );
    return true;
  }
}
