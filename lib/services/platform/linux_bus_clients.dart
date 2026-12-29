// SPDX-License-Identifier: MIT
import 'package:battery_plus/battery_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:battery_plus_platform_interface/battery_plus_platform_interface.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../logging/log_event.dart';
import '../logging/log_fields.dart';

/// Owns the system-bus clients that one Linux plugin query opens.
///
/// connectivity_plus closes its client only after a success, battery_plus never
/// the one behind `batteryState`, and the bus allows a person about 256. The
/// caller runs one query and calls [close] once it has settled: with a value, an
/// error or at its deadline. Other platforms use the plugin unchanged.
final class LinuxBusClients {
  final _open = <Future<void> Function()>[];

  bool get ownsConnectivity =>
      ConnectivityPlatform.instance is ConnectivityPlusLinuxPlugin;

  Future<List<ConnectivityResult>> checkConnectivity() async {
    final platform = ConnectivityPlatform.instance;
    if (platform is! ConnectivityPlusLinuxPlugin) {
      return Connectivity().checkConnectivity();
    }
    final query = ConnectivityPlusLinuxPlugin();
    // The factory is the plugin's only access to its client.
    // ignore: invalid_use_of_visible_for_testing_member
    query.createClient = () => _own(platform.createClient(), (c) => c.close());
    final results = await query.checkConnectivity();
    _open.clear(); // The plugin closed it.
    return results;
  }

  Future<int> batteryLevel(Battery battery) =>
      _batteryQuery()?.batteryLevel ?? battery.batteryLevel;

  Future<BatteryState> batteryState(Battery battery) =>
      _batteryQuery()?.batteryState ?? battery.batteryState;

  BatteryPlatform? _batteryQuery() {
    final platform = BatteryPlatform.instance;
    if (platform is! BatteryPlusLinuxPlugin) return null;
    final query = BatteryPlusLinuxPlugin();
    // ignore: invalid_use_of_visible_for_testing_member
    query.createClient = () => _own(platform.createClient(), (c) => c.close());
    return query;
  }

  T _own<T>(T client, Future<void> Function(T client) closeClient) {
    _open.add(() => closeClient(client));
    return client;
  }

  /// Closes what is still open. A failed or unanswered close is one [event].
  void close(LogEvent event) {
    for (final closeClient in _open) {
      runDetachedAction(
        event: event,
        within: InteractionBudgets.storage,
        fields: {'phase': LogValue.token('client_cleanup')},
        action: closeClient,
      );
    }
    _open.clear();
  }
}
