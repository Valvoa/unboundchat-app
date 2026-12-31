// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:battery_plus/battery_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:battery_plus_platform_interface/battery_plus_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:upower/upower.dart';

/// A UPower service on a private D-Bus, asked by the real Linux plugin.
///
/// It starts with a discharging battery at 55 %. Without a battery it answers as
/// UPower does on a desktop: v1.91.6 `src/up-daemon.c`,
/// `up_daemon_update_display_battery`, starts from type 0 (unknown), percentage
/// 0.0 and is-present FALSE, skips every device that is not a present battery
/// or UPS, and turns "no battery" into state 0 (unknown).
class FakeUPowerBus {
  FakeUPowerBus._(this._daemon, this._display);

  static const _name = 'org.freedesktop.UPower';

  final DBusClient _daemon;
  final _FakeUPowerObject _display;
  int _clients = 0;
  int? _leaveBefore;

  /// Starts the bus and installs the plugin on it until the test ends.
  static Future<FakeUPowerBus> start({bool battery = true}) async {
    final directory = Directory.systemTemp.createTempSync('upower-bus-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final server = DBusServer();
    addTearDown(server.close);
    final address = await server.listenAddress(
      DBusAddress.unix(path: '${directory.path}/bus'),
    );
    final daemon = DBusClient(address);
    addTearDown(daemon.close);
    final display = _FakeUPowerObject(
      '/org/freedesktop/UPower/devices/DisplayDevice',
      battery
          ? _displayValues(present: true, percentage: 55, state: 2)
          : _noBattery,
    );
    await daemon.registerObject(
      _FakeUPowerObject('/org/freedesktop/UPower', {
        'DaemonVersion': const DBusString('1.91.6'),
      }),
    );
    await daemon.registerObject(display);
    await daemon.requestName(_name);

    final fake = FakeUPowerBus._(daemon, display);
    final previous = BatteryPlatform.instance;
    addTearDown(() => BatteryPlatform.instance = previous);
    BatteryPlatform.instance = BatteryPlusLinuxPlugin()
      ..createClient = () {
        fake._clients++;
        return _OwnBusClient(
          DBusClient(address),
          fake._clients == fake._leaveBefore ? fake.leave : null,
        );
      };
    return fake;
  }

  static final _noBattery = _displayValues(
    present: false,
    percentage: 0,
    state: 0,
  );

  static Map<String, DBusValue> _displayValues({
    required bool present,
    required double percentage,
    required int state,
  }) => {
    'Type': DBusUint32(present ? 2 : 0),
    'IsPresent': DBusBoolean(present),
    'Percentage': DBusDouble(percentage),
    'State': DBusUint32(state),
  };

  /// Inserts a discharging battery and signals the change.
  Future<void> insertBattery(double percentage) =>
      _change(_displayValues(present: true, percentage: percentage, state: 2));

  /// Removes the battery and signals the change.
  Future<void> removeBattery() => _change(_noBattery);

  Future<void> _change(Map<String, DBusValue> values) async {
    _display.values = values;
    await _display.emitPropertiesChanged(
      'org.freedesktop.UPower.Device',
      changedProperties: values,
    );
  }

  /// The service leaves the bus.
  Future<void> leave() => _daemon.releaseName(_name);

  /// The service leaves just before the plugin's [client]th client connects.
  void leaveBeforeClient(int client) => _leaveBefore = client;

  /// The service is back.
  Future<void> comeBack() => _daemon.requestName(_name);

  /// Every connection to the bus, the service's own included.
  Future<int> connections() async =>
      (await _daemon.listNames()).where((name) => name.startsWith(':')).length;

  /// Waits until the bus has held [expected] connections for 300 ms on end.
  ///
  /// A query opens a short connection of its own, and a new watch still has to
  /// subscribe after it connects. The count must therefore stay, not just pass
  /// by. A busy machine only makes this slower.
  Future<void> settle(int expected) async {
    final elapsed = Stopwatch()..start();
    final steady = Stopwatch();
    var last = -1;
    while (elapsed.elapsed < const Duration(seconds: 15)) {
      last = await connections();
      if (last == expected) {
        steady.start();
        if (steady.elapsedMilliseconds >= 300) return;
      } else {
        steady
          ..stop()
          ..reset();
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    throw StateError('Expected $expected bus connections, last seen $last');
  }
}

class _FakeUPowerObject extends DBusObject {
  _FakeUPowerObject(String path, this.values) : super(DBusObjectPath(path));

  Map<String, DBusValue> values;

  @override
  Future<DBusMethodResponse> getAllProperties(String interface) async =>
      DBusGetAllPropertiesResponse(values);

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall call) async =>
      call.name == 'EnumerateDevices'
      ? DBusMethodSuccessResponse([DBusArray.objectPath([])])
      : DBusMethodErrorResponse.unknownMethod();
}

/// Closes its connection, as the plugin's own client does.
class _OwnBusClient extends UPowerClient {
  _OwnBusClient(this._ownBus, this._beforeConnect) : super(bus: _ownBus);

  final DBusClient _ownBus;
  final Future<void> Function()? _beforeConnect;

  @override
  Future<void> connect() async {
    await _beforeConnect?.call();
    await super.connect();
  }

  @override
  Future<void> close() async {
    await super.close();
    await _ownBus.close();
  }
}
