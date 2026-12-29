// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'analytics_service.dart';

/// Provider for analytics service.
final analyticsServiceProvider = Provider<AnalyticsService>((ref) {
  final service = AnalyticsService();
  ref.onDispose(service.dispose);
  return service;
});

/// Provider for analytics enabled state.
final analyticsEnabledProvider =
    NotifierProvider<AnalyticsEnabledNotifier, bool>(
      AnalyticsEnabledNotifier.new,
    );

/// Mutable state with the existing identity-based notification contract.
class AnalyticsEnabledNotifier extends Notifier<bool> {
  @override
  bool build() => ref.watch(analyticsServiceProvider).isEnabled;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  bool get state => super.state;

  @override
  set state(bool value) => super.state = value;

  @override
  bool updateShouldNotify(bool previous, bool next) =>
      !identical(previous, next);
}
