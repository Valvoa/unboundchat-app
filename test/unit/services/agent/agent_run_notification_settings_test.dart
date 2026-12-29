// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/agent/agent_run_notification_settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('defaults agent-run notifications to enabled', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(container.read(agentRunNotificationsEnabledProvider), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(container.read(agentRunNotificationsEnabledProvider), isTrue);
  });

  test('persists disabled agent-run notifications', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container
        .read(agentRunNotificationsEnabledProvider.notifier)
        .setEnabled(false);

    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getBool('agent_run_notifications_enabled'), isFalse);
    expect(container.read(agentRunNotificationsEnabledProvider), isFalse);
  });
}
