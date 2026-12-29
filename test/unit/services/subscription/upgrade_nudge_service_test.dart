// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/subscription/data/providers/server_alert_providers.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/services/subscription/upgrade_nudge_service.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  // More calls than paid features, so a full turn of the rotation is seen.
  Future<List<PremiumFeature>> rotate({required bool alertsLive}) async {
    final container = ProviderContainer(
      overrides: [cloudPlansLiveProvider.overrideWithValue(alertsLive)],
    );
    addTearDown(container.dispose);
    final controller = container.read(sharedSubscriptionControllerProvider);
    final calls = PremiumFeatureList.paidFeatures.length * 2 + 1;
    return [
      for (var i = 0; i < calls; i++)
        await controller.getNextHighlightFeature(),
    ];
  }

  test('the nudge never highlights server alerts while they are not '
      'live', () async {
    final shown = await rotate(alertsLive: false);

    expect(shown, isNot(contains(PremiumFeature.serverAlerts)));
    expect(
      shown.toSet(),
      PremiumFeatureList.paidFeatures.toSet()
        ..remove(PremiumFeature.serverAlerts),
    );
  });

  test('the nudge highlights every paid feature once server alerts are '
      'live', () async {
    final shown = await rotate(alertsLive: true);

    expect(shown.toSet(), PremiumFeatureList.paidFeatures.toSet());
  });

  test('a stored position past the shortened rotation wraps around', () async {
    SharedPreferences.setMockInitialValues({
      'nudge_last_feature_index': PremiumFeatureList.paidFeatures.length - 1,
    });

    final next = await UpgradeNudgeService().getNextHighlightFeature(
      exclude: const {PremiumFeature.serverAlerts},
    );

    expect(next, PremiumFeature.cloudSync);
  });

  test('excluding every paid feature falls back to cloud sync', () async {
    final next = await UpgradeNudgeService().getNextHighlightFeature(
      exclude: PremiumFeatureList.paidFeatures.toSet(),
    );

    expect(next, PremiumFeature.cloudSync);
  });
}
