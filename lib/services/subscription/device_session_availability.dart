// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Backend capability remembered for this client's app lifetime, not persisted.
/// Shared by auth polling and device screens so rollback cannot flood requests.
final class DeviceSessionAvailability {
  static final _clients = Expando<DeviceSessionAvailability>();

  static DeviceSessionAvailability forClient(SupabaseClient client) =>
      _clients[client] ??= DeviceSessionAvailability();

  bool unavailable = false;
  bool legacyListing = false;

  static bool isMissingRpc(Object error) =>
      error is PostgrestException &&
      (error.code == 'PGRST202' ||
          (error.code == '404' &&
              error.message.toLowerCase().contains(
                'could not find the function',
              )));

  void markUnavailable() {
    if (unavailable) return;
    unavailable = true;
    AppLogger.instance.event(
      LogEvents.subscriptionDeviceSessionAvailabilityObserved,
      fields: {'reason': LogValue.token('rpc_missing')},
    );
  }
}
