// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Pins how both startup entry points gate on the Linux keyring probe.
void main() {
  final source = File('lib/main.dart').readAsStringSync();

  Iterable<int> offsetsOf(String pattern) =>
      RegExp(RegExp.escape(pattern)).allMatches(source).map((m) => m.start);

  test('the probe lives outside main.dart and keeps its startup step', () {
    expect(source, isNot(contains('_desktopKeyringIsAvailable')));
    expect(source, isNot(contains('unboundchat_keyring_availability_probe')));
    expect(source, matches(RegExp(r"waitLoggerStep\(\s*'keyring',")));
    expect(source, matches(RegExp(r"startup\.wait\(\s*'keyring',")));
  });

  test('headless Hermes registers before a PIN read can wait for Retry', () {
    final send = source.indexOf('container.read(hermesBackgroundSendProvider)');
    expect(send, isNonNegative);
    expect(source.indexOf("await startup.wait('app_lock'"), greaterThan(send));
  });

  test('both entry points resolve the lock after pending restore', () {
    final starts = source.split('void _agentTestMain() {');
    expect(starts, hasLength(2));
    for (final start in starts) {
      final cleanup = start.indexOf(
        'await clearPreviousInstallPin(preferences)',
      );
      final open = start.indexOf('() => initializeStartupLocalDataIdentity(');
      expect(cleanup, greaterThan(start.indexOf('probeDesktopKeyring()')));
      expect(open, greaterThan(cleanup));
      expect(start.indexOf("await startup.wait('app_lock'"), greaterThan(open));
    }
  });

  test('each recovery screen follows a probe on Linux only', () {
    final screens = offsetsOf('StartupStorageUnavailableApp(').toList();
    expect(screens, hasLength(2));
    for (final screen in screens) {
      // The probe, its Linux guard and the outcome check sit right above.
      final gate = source.substring(screen - 500, screen);
      expect(gate, contains('Platform.isLinux'));
      expect(gate, contains('probeDesktopKeyring()'));
      expect(gate, contains('!= DesktopKeyringProbeOutcome.available'));
    }
  });

  test(
    'a blocked start logs startup.blocked once and returns before startup.observed',
    () {
      final screen = source.indexOf('StartupStorageUnavailableApp(');
      final blocked = offsetsOf(
        'observeStartupBlockedBySecureStorage(',
      ).toList();
      final observed = offsetsOf(
        'LogEvents.performanceStartupObserved',
      ).toList();

      expect(blocked, hasLength(1));
      expect(observed, hasLength(1));
      expect(blocked.single, greaterThan(screen));
      final returned = source.indexOf('return;', blocked.single);
      expect(returned, greaterThan(blocked.single));
      expect(returned, lessThan(observed.single));
      // Nothing between the receipt and its return can log a startup outcome.
      expect(
        source.substring(blocked.single, returned),
        isNot(contains('AppLogger.instance.event(')),
      );
      expect(
        source.substring(screen, blocked.single),
        contains('startupTotal.stop();'),
      );
    },
  );
}
