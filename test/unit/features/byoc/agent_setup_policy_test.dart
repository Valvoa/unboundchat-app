// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/byoc/data/agent_setup_policy.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  // Log tokens are normalized to snake_case.
  for (final (platform, offered, token) in [
    (TargetPlatform.android, true, 'android'),
    (TargetPlatform.linux, true, 'linux'),
    (TargetPlatform.windows, true, 'windows'),
    (TargetPlatform.iOS, false, 'i_os'),
    (TargetPlatform.macOS, false, 'mac_os'),
  ]) {
    test('${platform.name}: agent setup offered=$offered, and logged', () {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      debugDefaultTargetPlatformOverride = platform;
      final container = ProviderContainer();
      addTearDown(container.dispose);

      expect(container.read(agentSetupOfferedProvider), offered);
      final entries = logs
          .where((line) => line.contains('agent_setup_policy'))
          .toList();
      expect(entries, hasLength(1));
      expect(entries.single, contains(offered ? 'offered' : 'withheld'));
      expect(entries.single, contains('platform=$token'));
    });
  }
}
