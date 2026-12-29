// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';

import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/silent_error_log_capture.dart';
import '../../../helpers/test_database.dart';
import 'legacy_recovery_fixtures.dart';

const _syncMetadata = {
  'sync_encryption_salt': recoverySalt,
  'sync_enabled': 'true',
  'sync_key_material_v2': 'SENTINEL-LOCAL-KEY-7f3a',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final scenario in [
    'positive guard',
    'bootstrap refusal',
    'lost guard read',
  ]) {
    /// Plan section 2, Open local chats, changes the admission and departure
    /// decisions before stock bootstrap or profile classification can act.
    /// The partition callback is a spy disconnected from the fixture DB.
    /// The row assertions describe that DB after sign-in returns.
    test('guard-only sign-in with $scenario', () async {
      final server = FakeSyncServer.entitled();
      final peer = server.newClient(userId: recoveryOwner);
      await seedActiveRecoveryProfile(peer);
      await peer.wipeAllSyncData();
      peer.removeProfileAfterLegacyWipe();
      final fixture = RecoveryAuthFixture(server: server);
      final db = createTestDatabase();
      addTearDown(db.close);
      final chatId = await seedRecoveryChat(db);
      fixture.secrets.addAll(_syncMetadata);
      expect(fixture.client.resetGeneration, 1);
      expect(fixture.client.isEncryptionResetPending, isTrue);
      expect(await fixture.client.readProfile(), isNull);
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);

      if (scenario == 'bootstrap refusal') {
        // The fake guard and the bootstrap outcome are independent.
        fixture.adapter.aadCiphertextMigrationStatus = 'wait';
      }
      if (scenario == 'lost guard read') {
        final recordRpc = fixture.adapter.beforeRpc!;
        fixture.adapter.beforeRpc = (rpc) {
          recordRpc(rpc);
          if (rpc == pendingResetRpc) throw const SocketException('offline');
        };
      }

      final result = await fixture.signIn();

      expect(result.success, isFalse);
      expect(fixture.service.isAuthenticated, isFalse);
      expect(fixture.service.currentState, SyncAuthState.unauthenticated);
      expect(fixture.activeIdentity, isNull);
      expect(fixture.calls, [
        'auth:signInWithPassword',
        'rpc:$bootstrapRpc',
        if (scenario != 'bootstrap refusal') ...[
          'rpc:$pendingResetRpc',
          'select:$profileTable',
        ],
        'auth:signOut:local',
        'local:activate Guest',
      ]);
      final blocked = logs.lines.where(
        (line) => line.contains('event=sync.authentication.blocked'),
      );
      expect(fixture.localEffects, ['prepare departure', 'activate Guest']);
      if (scenario == 'positive guard') {
        expect(result.errorCode, AppErrorCode.syncAuthSessionRejected);
        expect(blocked, contains(contains('reason=profile_wiped')));
        expect(fixture.deletedKeys, [
          'sync_enabled',
          'sync_encryption_salt',
          'sync_pending_encryption_identity',
          'sync_key_material_v2',
          'sync_derived_key',
          'sync_key_salt',
        ]);
        expect(fixture.secrets, isEmpty);
      } else {
        expect(blocked, contains(contains('reason=profile_unavailable')));
        expect(
          result.errorCode,
          scenario == 'bootstrap refusal'
              ? AppErrorCode.syncAuthProfileUnavailable
              : AppErrorCode.syncAuthNetworkUnavailable,
        );
        expect(fixture.deletedKeys, isEmpty);
        expect(fixture.secrets, _syncMetadata);
      }
      final chat = await readRecoveryChat(db, chatId);
      expect(chat.title, recoveryChatTitle);
      expect(chat.syncId, recoveryChatSyncId);
      expect(chat.isDeleted, isFalse);
      final messages = await readVisibleRecoveryMessages(db, chatId);
      expect(messages.map((message) => message.content), [recoveryMessageBody]);
    });
  }
}
