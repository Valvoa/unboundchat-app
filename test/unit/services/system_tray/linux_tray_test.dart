// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'package:flutter/foundation.dart';

import 'package:flutter/services.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:unboundchat/services/system_tray/system_tray_service.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const desktop = MethodChannel('com.marko.unboundchat/desktop');
  const tray = MethodChannel('tray_manager');
  const window = MethodChannel('window_manager');
  final calls = <String>[];
  late SystemTrayService service;
  var available = true;
  var rejectIcon = false;

  setUp(() async {
    calls.clear();
    available = true;
    rejectIcon = false;
    SharedPreferences.setMockInitialValues({'minimize_to_tray': true});
    messenger.setMockMethodCallHandler(desktop, (call) async => available);
    messenger.setMockMethodCallHandler(tray, (call) async {
      calls.add(call.method);
      if (call.method == 'setIcon') {
        expect(
          (call.arguments as Map)['iconPath'],
          endsWith('/data/flutter_assets/assets/icons/logo.png'),
        );
        if (rejectIcon) throw PlatformException(code: 'unavailable');
      }
      return true;
    });
    messenger.setMockMethodCallHandler(window, (call) async {
      calls.add(call.method);
      return true;
    });
    service = SystemTrayService();
    await service.initialize();
  });
  tearDown(() {
    trayManager.removeListener(service);
    desktop.setMethodCallHandler(null);
    for (final channel in [desktop, tray, window]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  test('macOS tray icon loads from the Flutter bundle before hiding', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    messenger.setMockMethodCallHandler(tray, (call) async {
      calls.add(call.method);
      if (call.method == 'setIcon') {
        final encoded = (call.arguments as Map)['base64Icon'] as String;
        expect(base64Decode(encoded), isNotEmpty);
      }
      return true;
    });
    final macService = SystemTrayService();
    addTearDown(() => trayManager.removeListener(macService));
    await macService.initialize();
    calls.clear();
    expect(await macService.handleCloseRequest(), isTrue);
    expect(calls.indexOf('setIcon'), lessThan(calls.indexOf('hide')));
  });

  test('tray quit closes the selected fake diagnostics port', () async {
    final diagnostics = _Diagnostics();
    final tray = SystemTrayService(diagnostics: diagnostics);
    await tray.flushDiagnosticsBeforeExit();
    expect(diagnostics.closes, 1);
  });

  test('desktop exit awaits owned speech cleanup exactly once', () async {
    final finished = Completer<void>();
    var called = 0;
    final tray = SystemTrayService(
      beforeExit: () {
        called++;
        return finished.future;
      },
    );
    var ready = false;
    final first = tray.prepareToExit().then((_) => ready = true);
    final second = tray.prepareToExit();
    expect(called, 1);
    expect(ready, isFalse);
    finished.complete();
    await Future.wait([first, second]);
    expect(ready, isTrue);
  });

  test(
    'no tray host leaves the window visible for ordinary close',
    () async {
      available = false;
      expect(await service.handleCloseRequest(), isFalse);
      expect(calls, isNot(contains('hide')));
    },
    skip: !Platform.isLinux,
  );

  test('failed icon does not hide the window', () async {
    rejectIcon = true;
    expect(await service.handleCloseRequest(), isFalse);
    expect(calls, isNot(contains('hide')));
  }, skip: !Platform.isLinux);

  test(
    'restore control exists before hide and host loss restores the window',
    () async {
      final logs = captureServiceFailureLogs();
      expect(await service.handleCloseRequest(), isTrue);
      expect(calls.indexOf('setContextMenu'), lessThan(calls.indexOf('hide')));
      expect(calls, isNot(contains('setToolTip')));
      await messenger.handlePlatformMessage(
        desktop.name,
        desktop.codec.encodeMethodCall(const MethodCall('onTrayUnavailable')),
        (_) {},
      );
      expect(calls, containsAllInOrder(['hide', 'show', 'focus', 'destroy']));
      expect(
        logs,
        contains(contains('event=${LogEvents.uiSystemTrayWindowShowOk.id}')),
      );
    },
    skip: !Platform.isLinux,
  );
}

class _Diagnostics extends Fake implements CrashReportingPort {
  int closes = 0;
  @override
  Future<void> close() async {
    closes++;
  }
}
