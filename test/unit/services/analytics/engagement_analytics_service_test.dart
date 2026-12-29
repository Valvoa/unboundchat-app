// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/engagement_analytics_service.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'analytics_platform_fix_applied': true,
    });
  });

  for (final milestone in [true, false]) {
    testWidgets('RPC deadline settles telemetry: milestone=$milestone', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final pending = Completer<dynamic>();
      var calls = 0;
      final service = _service(
        rpc: (name, parameters) {
          calls++;
          return calls == 1 ? pending.future : Future.value('recorded');
        },
        authIdentity: () => null,
      );
      addTearDown(service.dispose);
      await service.initialize();
      var completed = false;
      final operation =
          (milestone
                  ? service.recordApiKeyAdded('openRouter')
                  : service.onSessionStart())
              .then((_) => completed = true);
      await tester.pump();
      expect(completed, isFalse);
      await tester.pump(InteractionBudgets.network);
      expect(completed, isTrue);
      await operation;
      expect(logs.join(), contains('performance.bounded_operation.timed_out'));
      expect(logs.join(), contains('errorCode=operation_timed_out'));
      expect(logs.join(), contains('errorRuntimeType='));
      expect(service.hasMilestone('api_key_added'), isFalse);
      pending.complete('late success');
      await tester.pump();
      // A local timeout cannot certify remote success, even after late delivery.
      expect(service.hasMilestone('api_key_added'), isFalse);
      if (milestone) {
        await service.recordApiKeyAdded('openRouter');
        expect(service.hasMilestone('api_key_added'), isTrue);
        expect(calls, 2);
      }
    });
  }

  test('debug build gate drops every engagement RPC path', () async {
    final calls = <String>[];
    final service = EngagementAnalyticsService(
      analytics: _EnabledAnalyticsService(),
      rpc: (name, parameters) async {
        calls.add(name);
        return 'recorded';
      },
      authIdentity: () => null,
      eventSink: (event, fields) {},
      warningSink: (message, error) {},
    );
    await service.initialize();

    await service.recordInstall();
    await service.incrementMessages();
    await service.recordFeature('voice_input');

    expect(calls, isEmpty);
    expect(service.hasMilestone('install'), isFalse);
  });

  test(
    'anonymous 42501 attempts once, opens circuit, and emits no warning stream',
    () async {
      var rpcAttempts = 0;
      final events = <_CapturedEvent>[];
      final warnings = <String>[];
      final service = _service(
        rpc: (name, parameters) async {
          rpcAttempts += 1;
          throw _permissionDenied;
        },
        authIdentity: () => null,
        eventSink: (event, fields) {
          events.add(_CapturedEvent(event.id, fields));
        },
        warningSink: (message, error) => warnings.add(message),
      );
      await service.initialize();

      await service.recordInstall();
      await service.recordInstall();
      await service.incrementMessages();

      expect(rpcAttempts, 1);
      expect(warnings, isEmpty);
      expect(events, hasLength(1));
      expect(events.single.id, 'analytics.engagement_rpc.degraded');
      expect(events.single.fields.keys, {'authState', 'rpcFamily'});
      expect(events.single.fields['authState']?.encoded, 'anonymous');
      expect(events.single.fields['rpcFamily']?.encoded, 'milestone');
      expect(service.hasMilestone('install'), isFalse);
    },
  );

  test('auth identity change resets anonymous circuit and retries', () async {
    String? authIdentity;
    var rpcAttempts = 0;
    final events = <_CapturedEvent>[];
    final service = _service(
      rpc: (name, parameters) async {
        rpcAttempts += 1;
        if (rpcAttempts == 1) throw _permissionDenied;
        return 'recorded';
      },
      authIdentity: () => authIdentity,
      eventSink: (event, fields) {
        events.add(_CapturedEvent(event.id, fields));
      },
    );
    await service.initialize();

    await service.incrementMessages();
    await service.incrementMessages();
    authIdentity = 'authenticated-user';
    await service.incrementMessages();

    expect(rpcAttempts, 2);
    expect(events, hasLength(1));
  });

  test('authenticated 42501 stays visible with bounded retries', () async {
    var now = DateTime.utc(2026, 7, 31, 12);
    var rpcAttempts = 0;
    final warnings = <String>[];
    final events = <_CapturedEvent>[];
    final service = _service(
      rpc: (name, parameters) async {
        rpcAttempts += 1;
        throw _permissionDenied;
      },
      authIdentity: () => 'authenticated-user',
      clock: () => now,
      eventSink: (event, fields) {
        events.add(_CapturedEvent(event.id, fields));
      },
      warningSink: (message, error) => warnings.add(message),
    );
    await service.initialize();

    await service.incrementMessages();
    await service.incrementMessages();
    await service.recordFeature('voice_input');

    expect(rpcAttempts, 1);
    expect(warnings, hasLength(1));
    expect(events, isEmpty);

    now = now.add(const Duration(minutes: 15));
    await service.recordFeature('voice_input');

    expect(rpcAttempts, 2);
    expect(warnings, hasLength(2));
  });

  test('anonymous successful RPC still sends', () async {
    final calls = <String>[];
    final service = _service(
      rpc: (name, parameters) async {
        calls.add(name);
        return 'recorded';
      },
      authIdentity: () => null,
    );
    await service.initialize();

    await service.incrementMessages();
    await service.recordFeature('voice_input');

    expect(calls, ['upsert_daily_metric', 'upsert_feature_usage']);
  });

  test(
    'failed milestone is not cached and successful milestone is cached once',
    () async {
      var rpcAttempts = 0;
      final warnings = <String>[];
      final service = _service(
        rpc: (name, parameters) async {
          rpcAttempts += 1;
          if (rpcAttempts == 1) throw StateError('offline');
          return 'recorded';
        },
        authIdentity: () => null,
        warningSink: (message, error) => warnings.add(message),
      );
      await service.initialize();

      await service.recordInstall();
      var preferences = await SharedPreferences.getInstance();
      expect(service.hasMilestone('install'), isFalse);
      expect(preferences.getBool('analytics_install_recorded'), isNot(true));

      await service.recordInstall();
      await service.recordInstall();
      preferences = await SharedPreferences.getInstance();

      expect(rpcAttempts, 2);
      expect(warnings, hasLength(1));
      expect(service.hasMilestone('install'), isTrue);
      expect(preferences.getBool('analytics_install_recorded'), isTrue);
    },
  );

  test(
    'daily and feature calls share one anonymous permission circuit',
    () async {
      var rpcAttempts = 0;
      final events = <_CapturedEvent>[];
      final service = _service(
        rpc: (name, parameters) async {
          rpcAttempts += 1;
          throw _permissionDenied;
        },
        authIdentity: () => null,
        eventSink: (event, fields) {
          events.add(_CapturedEvent(event.id, fields));
        },
      );
      await service.initialize();

      await service.incrementMessages();
      await service.recordFeature('voice_input');

      expect(rpcAttempts, 1);
      expect(events, hasLength(1));
      expect(events.single.fields['rpcFamily']?.encoded, 'daily');
    },
  );

  test(
    'other daily and feature failures keep separate warning throttles',
    () async {
      var now = DateTime.utc(2026, 7, 31, 12);
      var rpcAttempts = 0;
      final warnings = <String>[];
      final service = _service(
        rpc: (name, parameters) async {
          rpcAttempts += 1;
          throw StateError('offline');
        },
        authIdentity: () => null,
        clock: () => now,
        warningSink: (message, error) => warnings.add(message),
      );
      await service.initialize();

      await service.incrementMessages();
      await service.incrementMessages();
      await service.recordFeature('voice_input');
      await service.recordFeature('voice_input');

      expect(rpcAttempts, 4);
      expect(warnings, hasLength(2));
      expect(warnings.first, contains('daily metric'));
      expect(warnings.last, contains('feature usage'));

      now = now.add(const Duration(minutes: 15));
      await service.incrementMessages();

      expect(rpcAttempts, 5);
      expect(warnings, hasLength(3));
      expect(warnings.last, contains('suppressed 1 similar failures'));
    },
  );
}

EngagementAnalyticsService _service({
  required EngagementAnalyticsRpc rpc,
  required EngagementAnalyticsAuthIdentity authIdentity,
  DateTime Function()? clock,
  EngagementAnalyticsEventSink? eventSink,
  EngagementAnalyticsWarningSink? warningSink,
}) {
  return EngagementAnalyticsService(
    analytics: _EnabledAnalyticsService(),
    emitRemotely: true,
    rpc: rpc,
    authIdentity: authIdentity,
    clock: clock,
    eventSink: eventSink ?? (event, fields) {},
    warningSink: warningSink ?? (message, error) {},
  );
}

const _permissionDenied = PostgrestException(
  message: 'permission denied',
  code: '42501',
);

final class _EnabledAnalyticsService extends AnalyticsService {
  @override
  bool get isEnabled => true;

  @override
  String? get deviceId => 'anonymous-device';

  @override
  String? get appVersion => '1.0.0+1';

  @override
  String? get osVersion => 'test-os';
}

final class _CapturedEvent {
  const _CapturedEvent(this.id, this.fields);

  final String id;
  final Map<String, LogValue> fields;
}
