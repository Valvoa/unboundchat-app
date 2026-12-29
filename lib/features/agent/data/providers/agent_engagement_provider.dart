// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../services/analytics/engagement_analytics_service.dart';

/// UI actions submit fixed counter names; consent remains owned by analytics.
final agentEngagementProvider = Provider<void Function(String)>((ref) {
  return ref.watch(engagementAnalyticsServiceProvider).recordFeatureDetached;
});

/// Fixed onboarding choices use the same telemetry boundary as feature usage.
final onboardingChoiceAnalyticsProvider = Provider<void Function(String)>((
  ref,
) {
  return ref.watch(engagementAnalyticsServiceProvider).recordOnboardingChoice;
});
