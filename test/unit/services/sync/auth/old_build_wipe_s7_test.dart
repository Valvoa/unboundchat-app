// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';

import '../../../../helpers/fake_supabase_adapter.dart';
import '../../../../helpers/fake_sync_server.dart';
import '../../../../helpers/mock_services.dart';

void main() {
  test('updated device reports accountWiped after build 434 wipe', () async {
    const userId = 'sync-owner';
    final localIdentity = LocalDataIdentity.authenticated(userId);
    final server = FakeSyncServer.entitled();
    final legacy = server.newClient(userId: userId);
    await legacy.writeProfile({
      'id': userId,
      'encryption_salt': 'previous-salt',
      'is_deleted': false,
    });
    await legacy.writeProfileAsClient({
      'encryption_salt': 'DELETED',
      'is_deleted': true,
      'sync_version': 0,
      'failed_decryption_attempts': 0,
    });

    // The updated device has a fresh session that can read this generation.
    final updated = server.newClient(userId: userId);
    final storage = MockSecureStorageService();
    when(() => storage.localDataIdentity).thenReturn(localIdentity);
    when(() => storage.read(any())).thenAnswer((_) async => null);
    when(
      () => storage.read('sync_reset_generation'),
    ).thenAnswer((_) async => '0');
    when(() => storage.delete(any())).thenAnswer((_) async {});

    final guestActivations = <String?>[];
    final auth = SyncAuthService(
      supabaseClient: FakeSupabaseAdapter(updated),
      secureStorage: storage,
      deviceSessionProbe: () async => true,
      deviceRegistration: () async {},
      switchLocalDataIdentity: (identity) async {
        guestActivations.add(identity);
        return true;
      },
    );
    addTearDown(auth.dispose);

    // The public read maps SyncSignInProfileStatus.accountWiped to this state.
    expect(
      await auth.getCloudAccountState(),
      SyncCloudAccountState.accountWiped,
    );
    expect(updated.isAuthenticated, isTrue);

    // The wipe recovery path performs the local sign-out and opens Guest.
    expect(await auth.ensureCurrentResetGeneration(), isFalse);
    expect(updated.isAuthenticated, isFalse);
    expect(auth.currentState, SyncAuthState.unauthenticated);
    expect(guestActivations, [null]);
  });
}
