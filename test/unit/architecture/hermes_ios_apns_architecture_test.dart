// SPDX-License-Identifier: MIT
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  String source(String path) => File(path).readAsStringSync();
  test('interrupted owned candidates recover behind durable resync debt', () {
    final store = source('ios/Runner/HermesApnsSignalStore.swift');
    expect(store, contains('private func readCandidate('));
    expect(store, contains('completePrefix'));
    expect(store, contains('apns.journal.degraded'));
    expect(
      store.indexOf('try publish(merged)'),
      lessThan(store.indexOf('for candidate in candidates { try FileManager')),
    );
  });
  test('capacity conservation prefers wakes and retains the incoming tap', () {
    final store = source('ios/Runner/HermesApnsSignalStore.swift');
    expect(store, isNot(contains('return records.first(where:')));
    expect(
      store,
      contains(r'records.firstIndex(where: { $0["type"] == "wake" })'),
    );
    expect(store, contains('apns.journal.overflow'));
  });
  test('replacement engine detaches channels and fences old streams', () {
    final bridge = source('ios/Runner/HermesApnsBridge.swift');
    expect(bridge, isNot(contains('guard methods == nil else { return }')));
    expect(bridge, contains('methods?.setMethodCallHandler(nil)'));
    expect(bridge, contains('events?.setStreamHandler(nil)'));
    expect(bridge, contains('owner.installation === installation'));
    expect(bridge, contains('StreamRegistration(owner: self'));
  });
  test(
    'foreground APNs adapter stays independent of headless scheduling and scene privacy',
    () {
      final app = source('ios/Runner/AppDelegate.swift');
      final scene = source('ios/Runner/SceneDelegate.swift');
      expect(
        app,
        contains(
          'hermesApns.attach(engineBridge.applicationRegistrar.messenger())',
        ),
      );
      final headless = app.substring(
        app.indexOf('private func runScheduleTask'),
      );
      expect(headless, isNot(contains('hermesApns.attach')));
      expect(headless, contains('lifetime.finish(false)'));
      expect(scene, contains('privacy?.deactivate()'));
      expect(scene, contains('privacy?.acknowledge(response)'));
      expect(scene, contains('connectionOptions.notificationResponse'));
      expect(app, contains('super.userNotificationCenter'));
    },
  );
  test(
    'current source cannot silently enable APNs or request permission at startup',
    () {
      final project = source('ios/Runner.xcodeproj/project.pbxproj');
      expect(
        RegExp('HERMES_APNS_ENVIRONMENT = "";').allMatches(project).length,
        3,
      );
      final entitlements = source(
        'ios/Runner/Runner.entitlements',
      ).replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
      expect(entitlements, isNot(contains('<key>aps-environment</key>')));
      final app = source('ios/Runner/AppDelegate.swift');
      expect(app, isNot(contains('requestAuthorization(')));
      final bridge = source('ios/Runner/HermesApnsBridge.swift');
      expect(bridge, contains('case "requestAuthorization":'));
      expect(
        bridge,
        contains('UIApplication.shared.applicationState == .active'),
      );
      expect(bridge, isNot(contains('URLSession')));
      expect(bridge, isNot(contains('UserDefaults')));
    },
  );
  test(
    'owned native hints retain finite byte/record limits and actual native settlement',
    () {
      final store = source('ios/Runner/HermesApnsSignalStore.swift');
      expect(store, contains('maximumRecords = 64'));
      expect(store, contains('maximumBytes = 65536'));
      expect(store, contains('try handle.synchronize(); try handle.close()'));
      expect(store, contains(r'{ Darwin.fsync($0) }'));
      expect(store, contains(r'{ Darwin.close($0) }'));
      expect(
        store,
        contains(
          'let synchronizationResult = synchronizeDescriptor(descriptor)',
        ),
      );
      expect(store, contains('let closeResult = closeDescriptor(descriptor)'));
      expect(
        store,
        contains('if synchronizationError != nil || closeError != nil'),
      );
      expect(store, contains('directoryFailure = failure'));
      expect(store, contains('maximumInFlightOperations = 64'));
      expect(
        store,
        contains('guard inFlight < Self.maximumInFlightOperations'),
      );
      expect(
        store,
        contains(
          'defer {\n          self.admission.lock()\n          self.inFlight -= 1',
        ),
      );
      expect(store, contains('completeUntilFirstUserAuthentication'));
      expect(store, contains('isExcludedFromBackup = true'));
      expect(store, contains('records.firstIndex(of: original)'));
      expect(store, isNot(contains('NSLog')));
    },
  );
}
