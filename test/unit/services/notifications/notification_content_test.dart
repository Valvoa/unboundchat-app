// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('visibility defaults to content and round trips both values', () async {
    SharedPreferences.setMockInitialValues({});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(
      notificationContentVisibilityProvider.notifier,
    );
    expect(await notifier.current(), NotificationContentVisibility.showContent);
    for (final value in NotificationContentVisibility.values.reversed) {
      await notifier.setVisibility(value);
      final fresh = ProviderContainer();
      expect(
        await fresh
            .read(notificationContentVisibilityProvider.notifier)
            .current(),
        value,
      );
      fresh.dispose();
    }
  });

  test('a choice made during load wins', () async {
    SharedPreferences.setMockInitialValues({
      'notification_content_visibility': 'anonymous',
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(
      notificationContentVisibilityProvider.notifier,
    );
    await notifier.setVisibility(NotificationContentVisibility.showContent);
    expect(await notifier.current(), NotificationContentVisibility.showContent);
  });
}
