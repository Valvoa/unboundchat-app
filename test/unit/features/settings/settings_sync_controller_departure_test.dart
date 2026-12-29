// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/mock_services.dart';

void main() {
  test(
    'sign-out wipe prepares departure before local reset or remote wipe',
    () async {
      final events = <String>[];
      final auth = MockSyncAuthService();
      final sync = MockSyncService();
      when(() => auth.prepareForAuthDeparture()).thenAnswer((_) async {
        events.add('departure');
      });
      when(() => sync.beginLocalAccountReset()).thenAnswer((_) async {
        events.add('local-reset');
      });
      when(() => auth.wipeAllRemoteData(forIdentityReset: false)).thenAnswer((
        _,
      ) async {
        events.add('remote-wipe');
        return WipeRemoteResult(success: true);
      });
      when(() => sync.cancelLocalAccountReset()).thenReturn(null);
      final container = ProviderContainer(
        overrides: [
          syncIdentityResetOfferedProvider.overrideWithValue(true),
          syncAuthProvider.overrideWithValue(auth),
          syncServiceProvider.overrideWithValue(sync),
        ],
      );
      addTearDown(container.dispose);

      final result = await container
          .read(settingsSyncControllerProvider)
          .wipeAllRemoteData();

      expect(result.success, isTrue);
      expect(events, ['departure', 'local-reset', 'remote-wipe']);
    },
  );

  test(
    'same-account identity reset neither prepares departure nor drops its flag',
    () async {
      final auth = MockSyncAuthService();
      final sync = MockSyncService();
      when(() => sync.beginLocalAccountReset()).thenAnswer((_) async {});
      when(
        () => auth.wipeAllRemoteData(forIdentityReset: true),
      ).thenAnswer((_) async => WipeRemoteResult(success: true));
      final container = ProviderContainer(
        overrides: [
          syncIdentityResetOfferedProvider.overrideWithValue(true),
          syncAuthProvider.overrideWithValue(auth),
          syncServiceProvider.overrideWithValue(sync),
        ],
      );
      addTearDown(container.dispose);

      final result = await container
          .read(settingsSyncControllerProvider)
          .wipeAllRemoteData(forIdentityReset: true);

      expect(result.success, isTrue);
      verifyNever(() => auth.prepareForAuthDeparture());
      verify(() => auth.wipeAllRemoteData(forIdentityReset: true)).called(1);
    },
  );
}
