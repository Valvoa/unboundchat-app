// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';

import '../../../helpers/test_database.dart';
import 'legacy_recovery_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// Plan section 6, Dark parity, preserves this order and these local effects
  /// for an untouched installation while the recovery switch is off.
  /// The partition callback is a spy disconnected from the fixture DB.
  /// The row assertions describe that DB after sign-in returns.
  test('untouched account follows ordinary sign-in and bootstrap', () async {
    final fixture = RecoveryAuthFixture(recordHttpRequests: true);
    final db = createTestDatabase();
    addTearDown(db.close);
    final chatId = await seedRecoveryChat(db);
    fixture.secrets['sync_encryption_salt'] = recoverySalt;
    await seedActiveRecoveryProfile(fixture.client);
    fixture.secrets['sync_enabled'] = 'true';
    expect(fixture.client.isEncryptionResetPending, isFalse);
    expect(fixture.client.resetGeneration, 0);

    final result = await fixture.signIn();

    expect(fixture.calls, [
      'POST /auth/v1/token',
      'POST /rest/v1/rpc/$bootstrapRpc',
      'POST /rest/v1/rpc/$pendingResetRpc',
      'GET /rest/v1/$profileTable',
      'local:activate owner',
    ]);
    expect(result.success, isTrue);
    expect(result.isNewUser, isFalse);
    expect(fixture.service.currentState, SyncAuthState.authenticated);
    expect(fixture.service.isAuthenticated, isTrue);
    expect(fixture.activeIdentity, recoveryOwner);
    expect(fixture.localEffects, ['activate owner']);
    expect(fixture.deletedKeys, isEmpty);
    expect(await fixture.service.isSyncEnabled(), isTrue);
    expect(fixture.secrets, {
      'sync_encryption_salt': recoverySalt,
      'sync_enabled': 'true',
    });
    final chat = await readRecoveryChat(db, chatId);
    expect(chat.title, recoveryChatTitle);
    expect(chat.syncId, recoveryChatSyncId);
    expect(chat.isDeleted, isFalse);
    final messages = await readVisibleRecoveryMessages(db, chatId);
    expect(messages.map((message) => message.content), [recoveryMessageBody]);
  });
}
