// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';

class _DesktopBilling extends Mock implements DesktopSubscriptionService {}

void main() {
  for (final verification in [
    EntitlementVerification.store,
    EntitlementVerification.unknown,
  ]) {
    for (final isPro in [false, true]) {
      test('desktop restore preserves $verification (Pro: $isPro)', () async {
        final billing = _DesktopBilling();
        when(() => billing.checkEntitlement('user-1')).thenAnswer(
          (_) async => SubscriptionStatus.free(
            userId: 'user-1',
            verification: verification,
          ).copyWith(isPro: isPro),
        );
        final container = ProviderContainer(
          overrides: [
            desktopSubscriptionServiceProvider.overrideWithValue(billing),
          ],
        );
        addTearDown(container.dispose);

        final result = await container
            .read(sharedSubscriptionControllerProvider)
            .checkDesktopEntitlement('user-1');

        expect(
          result,
          verification == EntitlementVerification.unknown
              ? SharedDesktopRestoreResult.unavailable
              : isPro
              ? SharedDesktopRestoreResult.restored
              : SharedDesktopRestoreResult.empty,
        );
        verify(() => billing.checkEntitlement('user-1')).called(1);
      });
    }
  }
}
