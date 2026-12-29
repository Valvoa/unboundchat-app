// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/analytics/analytics_providers.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';

void main() {
  test('consent signal seeds from its service and resets on replacement', () {
    final disabled = AnalyticsService(
      defaultEnabled: false,
      emitRemotely: false,
    );
    final enabled = AnalyticsService(defaultEnabled: true, emitRemotely: false);
    final container = ProviderContainer(
      overrides: [analyticsServiceProvider.overrideWithValue(disabled)],
    );
    addTearDown(container.dispose);
    final changes = <bool>[];
    container.listen(analyticsEnabledProvider, (_, next) => changes.add(next));
    expect(container.read(analyticsEnabledProvider), isFalse);
    final notifier = container.read(analyticsEnabledProvider.notifier);
    notifier.state = true;
    notifier.state = true;
    notifier.state = false;
    expect(changes, [true, false]);
    container.updateOverrides([
      analyticsServiceProvider.overrideWithValue(enabled),
    ]);
    expect(container.read(analyticsEnabledProvider), isTrue);
    notifier.state = false;
    expect(container.read(analyticsEnabledProvider), isFalse);
    expect(enabled.isEnabled, isTrue);
  });
}
