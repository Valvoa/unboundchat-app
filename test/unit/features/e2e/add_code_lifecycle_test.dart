// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/e2e/add_code_deadline.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'lifecycle visibility preserves consent; detached still fences it',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [
          hermesRelayBaseUriProvider.overrideWithValue(null),
          hermesE2eGatewaysProvider.overrideWith((_) async => {}),
        ],
      );
      addTearDown(container.dispose);
      container.read(addCodeRecoveryProvider);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final deadline = AddCodeDeadline.create(
        'focus-lifecycle',
        1000,
        601000,
        () => 1000,
      );
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(deadline.remaining, greaterThan(Duration.zero));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(deadline.remaining, greaterThan(Duration.zero));
      expect(logs.join(), isNot(contains('state=consent_witness_lost')));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
      expect(deadline.remaining, Duration.zero);
      expect(
        logs,
        contains(
          allOf(
            contains('state=consent_witness_lost'),
            contains('reason=recovery_blocked'),
            contains('errorRuntimeType=FormatException'),
            contains('errorCode=e2e_code_unavailable'),
          ),
        ),
      );
      expect(deadline.expired, isFalse);
    },
  );
  test('lifecycle checks both clocks even when only focus changes', () {
    final container = ProviderContainer(
      overrides: [
        hermesRelayBaseUriProvider.overrideWithValue(null),
        hermesE2eGatewaysProvider.overrideWith((_) async => {}),
      ],
    );
    addTearDown(container.dispose);
    container.read(addCodeRecoveryProvider);
    var wall = 1000, monotonic = 0;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final deadline = AddCodeDeadline.create(
      'clock-lifecycle',
      wall,
      wall + 600000,
      () => wall,
      monotonicNow: () => monotonic,
    );
    wall += 30000;
    monotonic += 30000;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(deadline.remaining, const Duration(seconds: 570));
    wall += 6001;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(logs.join(), contains('state=consent_witness_lost'));
    expect(deadline.remaining, Duration.zero);
  });
}
