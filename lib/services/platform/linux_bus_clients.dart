// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:battery_plus/battery_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:battery_plus_platform_interface/battery_plus_platform_interface.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:dbus/dbus.dart' show DBusServiceUnknownException;
// ignore: depend_on_referenced_packages
import 'package:upower/upower.dart' show UPowerClient;

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../logging/log_event.dart';
import '../logging/log_fields.dart';

/// No system bus: its socket file does not exist (ENOENT).
bool isLinuxBusMissing(Object error) =>
    error is SocketException && error.osError?.errorCode == 2;

/// Nothing provides the asked service, an expected state of a Linux system.
bool isLinuxServiceAbsent(Object error) =>
    error is DBusServiceUnknownException || isLinuxBusMissing(error);

/// Owns the system-bus clients that one Linux plugin query or watch opens.
///
/// connectivity_plus closes its client only after a success, battery_plus never
/// the one behind `batteryState`, and the bus allows a person about 256. The
/// caller runs one query and calls [close] once it has settled: with a value, an
/// error or at its deadline, or once a watch is cancelled. Other platforms use the plugin unchanged.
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

  /// The battery level, or null when UPower has no battery present.
  ///
  /// UPower then gives its display device 0 %, which the plugin returns as a
  /// level. The client still holds the properties the plugin has just read.
  Future<int?> batteryLevel(Battery battery) async {
    UPowerClient? asked;
    final query = _batteryQuery(onClient: (client) => asked = client);
    if (query == null) return battery.batteryLevel;
    final level = await query.batteryLevel;
    return asked!.displayDevice.isPresent ? level : null;
  }

  Future<BatteryState> batteryState(Battery battery) =>
      _batteryQuery()?.batteryState ?? battery.batteryState;

  /// A new change stream. The Linux plugin instance cannot listen again after
  /// a failed connect, so each stream gets its own instance. The plugin never
  /// hears of a cancel; the caller cancels and then calls [close].
  Stream<BatteryState> batteryChanges(Battery battery) =>
      _batteryQuery()?.onBatteryStateChanged ?? battery.onBatteryStateChanged;

  BatteryPlatform? _batteryQuery({void Function(UPowerClient)? onClient}) {
    final platform = BatteryPlatform.instance;
    if (platform is! BatteryPlusLinuxPlugin) return null;
    final query = BatteryPlusLinuxPlugin();
    // ignore: invalid_use_of_visible_for_testing_member
    query.createClient = () {
      // ignore: invalid_use_of_visible_for_testing_member
      final client = _own(platform.createClient(), (c) => c.close());
      onClient?.call(client);
      return client;
    };
    return query;
  }

  T _own<T>(T client, Future<void> Function(T client) closeClient) {
    _open.add(() => closeClient(client));
    return client;
  }

  /// Forgets clients that never got a socket: closing them never completes.
  void abandon() => _open.clear();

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
