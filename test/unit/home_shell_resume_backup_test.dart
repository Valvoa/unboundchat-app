// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/types.dart';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'warm resume refreshes a newly due marker before serialized dispatch',
    () async {
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      final dispatch = HomeShellBackupDispatchAuthority();
      final held = Completer<void>();
      final maintenance = Completer<void>();
      var dispatches = 0;
      var mobile = true;
      var current = true;
      Future<void> check() => checkHomeShellMobileBackup(
        isMobile: mobile,
        dispatch: dispatch,
        isCurrent: () => current,
        checkPendingBackup: () async {
          if (preferences.getString('pending_scheduled_backup') == null) return;
          dispatches++;
          await held.future;
        },
      );
      await check(); // Normal startup has already finished, with no due work.
      await SharedPreferencesStorePlatform.instance.setValue(
        'String',
        'flutter.pending_scheduled_backup',
        'due-window',
      );
      expect(preferences.getString('pending_scheduled_backup'), isNull);
      final resume = resumeHomeShellServices(
        isCurrent: () => current,
        checkPendingBackup: check,
        resumeServices: () => maintenance.future,
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        dispatches,
        1,
        reason: 'resume must dispatch without waiting on sync',
      );
      final duplicate = check();
      await Future<void>.delayed(Duration.zero);
      expect(dispatches, 1);
      held.complete();
      maintenance.complete();
      await Future.wait([resume, duplicate]);
      expect(
        preferences.getString('pending_scheduled_backup'),
        'due-window',
        reason:
            'dispatch must not consume the marker before confirmed completion',
      );
      mobile = false;
      await check();
      current = false;
      mobile = true;
      await check();
      await resumeHomeShellServices(
        isCurrent: () => current,
        checkPendingBackup: check,
        resumeServices: () async => fail('retired resume must not run'),
      );
      expect(dispatches, 1);
    },
  );

  test(
    'account retirement during reload cannot start a replacement backup',
    () async {
      SharedPreferences.setMockInitialValues({});
      await SharedPreferences.getInstance();
      final store = SharedPreferencesStorePlatform.instance;
      final held = _HeldReadStore();
      SharedPreferencesStorePlatform.instance = held;
      addTearDown(() => SharedPreferencesStorePlatform.instance = store);
      var current = true;
      var calls = 0;
      final operation = checkHomeShellMobileBackup(
        isMobile: true,
        dispatch: HomeShellBackupDispatchAuthority(),
        isCurrent: () => current,
        checkPendingBackup: () async => calls++,
      );
      await held.entered.future;
      current = false;
      held.release.complete({});
      await operation;
      expect(calls, 0);
    },
  );

  for (final timedOut in [false, true]) {
    test('failed preference refresh is diagnosed: timeout=$timedOut', () async {
      SharedPreferences.setMockInitialValues({});
      await SharedPreferences.getInstance();
      final store = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance = _FailedReadStore(timedOut);
      addTearDown(() => SharedPreferencesStorePlatform.instance = store);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await checkHomeShellMobileBackup(
        isMobile: true,
        dispatch: HomeShellBackupDispatchAuthority(),
        isCurrent: () => true,
        checkPendingBackup: () async => fail('stale cache must not dispatch'),
      );
      expect(
        logs.join(),
        contains(
          timedOut
              ? 'event=backup.async_operation.timed_out'
              : 'event=backup.scheduled_run.failed',
        ),
      );
      expect(
        logs.join(),
        contains(
          timedOut
              ? 'errorCode=operation_timed_out'
              : 'errorCode=operation_invalid_state',
        ),
      );
      expect(logs.join(), contains('errorRuntimeType='));
      expect(logs.join(), isNot(contains('PRIVATE_PREFERENCE_CANARY')));
    });
  }
}

class _FailedReadStore extends InMemorySharedPreferencesStore {
  _FailedReadStore(this.timedOut) : super.empty();
  final bool timedOut;
  @override
  Future<Map<String, Object>> getAllWithParameters(
    GetAllParameters parameters,
  ) async {
    if (timedOut) throw TimeoutException('PRIVATE_PREFERENCE_CANARY');
    throw StateError('PRIVATE_PREFERENCE_CANARY');
  }
}

class _HeldReadStore extends InMemorySharedPreferencesStore {
  _HeldReadStore() : super.empty();
  final entered = Completer<void>();
  final release = Completer<Map<String, Object>>();
  @override
  Future<Map<String, Object>> getAllWithParameters(
    GetAllParameters parameters,
  ) {
    entered.complete();
    return release.future;
  }
}
