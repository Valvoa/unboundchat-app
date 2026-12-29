// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/mock_services.dart';

const _user = User(
  id: 'user-one',
  appMetadata: {},
  userMetadata: {},
  aud: 'authenticated',
  createdAt: '2026-11-20T00:00:00Z',
);

void main() {
  test('the app does not offer a cloud wipe by default', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(syncIdentityResetOfferedProvider), isFalse);
  });

  for (final forIdentityReset in [false, true]) {
    final kind = forIdentityReset ? 'identity reset' : 'privacy wipe';
    test(
      'a paused $kind runs nothing and logs one content-free refusal',
      () async {
        final auth = MockSyncAuthService();
        final sync = MockSyncService();
        final asked = <String>[];
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(() => auth.currentUser).thenReturn(_user);
        when(() => auth.prepareForAuthDeparture()).thenAnswer((_) async {});
        when(() => sync.beginLocalAccountReset()).thenAnswer((_) async {});
        when(() => sync.cancelLocalAccountReset()).thenReturn(null);
        when(
          () => auth.wipeAllRemoteData(
            forIdentityReset: any(named: 'forIdentityReset'),
          ),
        ).thenAnswer((_) async => WipeRemoteResult(success: true));
        final container = ProviderContainer(
          overrides: [
            syncAuthProvider.overrideWithValue(auth),
            syncServiceProvider.overrideWithValue(sync),
            identityResetSyncEntitlementReaderProvider.overrideWithValue((id) {
              asked.add(id);
              return Future.value(true);
            }),
          ],
        );
        addTearDown(container.dispose);

        final result = await container
            .read(settingsSyncControllerProvider)
            .wipeAllRemoteData(forIdentityReset: forIdentityReset);

        expect(result.success, isFalse);
        expect(
          result.refusedBeforeWipe,
          SettingsWipeRefusal.identityResetPaused,
        );
        expect(result.outcomeUnknown, isFalse);
        verifyNever(
          () => auth.wipeAllRemoteData(
            forIdentityReset: any(named: 'forIdentityReset'),
          ),
        );
        verifyNever(() => auth.prepareForAuthDeparture());
        verifyNever(() => sync.beginLocalAccountReset());
        verifyNever(() => sync.cancelLocalAccountReset());
        // The refusal comes before the entitlement check underneath it.
        expect(asked, isEmpty);
        final blocked = logs
            .where((line) => line.contains('event=sync.remote_wipe.blocked'))
            .toList();
        expect(blocked, hasLength(1));
        expect(blocked.single, contains('reason=identity_reset_paused'));
        expect(blocked.single, isNot(contains('user-one')));
      },
    );
  }
}
