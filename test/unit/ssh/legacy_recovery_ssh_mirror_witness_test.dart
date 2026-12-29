// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_remote.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/sync_fixtures.dart';
import '../../helpers/test_database.dart';
import '../sync/legacy_recovery/legacy_recovery_fixtures.dart';

const _target = '00000000-0000-4000-8000-000000000003';
const _grant = '00000000-0000-4000-8000-000000000004';
const _credentialSlot = 'ssh.target.v1.$_target';
const _credential = 'SENTINEL-SSH-SLOT-7f3a';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// Plan section 2, Keep saved SSH access, bypasses the destructive mirror
  /// during recovery and retains visible links with execution disabled.
  test(
    'an empty remote authority deletes the saved slot and chat link',
    () async {
      final calls = <(String, String)>[];
      final client = SupabaseClient(
        'http://localhost',
        'SENTINEL-SDK-KEY-7f3a',
        httpClient: MockClient((request) async {
          calls.add((request.method, request.url.path));
          return http.Response('[]', 200, request: request);
        }),
      );
      addTearDown(client.dispose);
      final storage = recoveryPlatformStorage();
      final db = createTestDatabase();
      addTearDown(db.close);
      final chatId = await seedRecoveryChat(db);
      final now = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      await db
          .into(db.sshTargets)
          .insert(
            SshTargetsCompanion.insert(
              id: _target,
              label: 'Saved target',
              host: 'host.invalid',
              port: 22,
              username: 'fixture',
              authentication: 'password',
              hostKeyType: 'ssh-ed25519',
              hostKeyFingerprint: 'SHA256:${'A' * 43}',
              updatedAt: now,
            ),
          );
      await db
          .into(db.sshChatGrants)
          .insert(
            SshChatGrantsCompanion.insert(
              id: _grant,
              conversationId: chatId,
              targetId: _target,
              createdAt: now,
            ),
          );
      await (db.update(
        db.conversations,
      )..where((row) => row.id.equals(chatId))).write(
        ConversationsCompanion(
          agentSettings: Value(
            jsonEncode(
              AgentChatSettingsOverride(
                sshTrustedTargetIds: {_target},
              ).toJson(),
            ),
          ),
        ),
      );
      await storage.write(_credentialSlot, _credential);
      final before = await readRecoveryChat(db, chatId);
      expect(await storage.read(_credentialSlot), _credential);
      expect((await db.select(db.sshTargets).get()).single.id, _target);
      expect((await db.select(db.sshChatGrants).get()).single.id, _grant);
      expect(
        AgentChatSettingsOverride.decode(
          before.agentSettings,
        ).sshTrustedTargetIds,
        {_target},
      );

      final identity = LocalDataIdentity.authenticated(recoveryOwner);
      final auth = MockSyncAuthService();
      when(() => auth.isSyncEnabled()).thenAnswer((_) async => true);
      when(
        () => auth.ensureCurrentResetGeneration(),
      ).thenAnswer((_) async => true);
      when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 1);
      final service = SshAuthorityService(
        database: db,
        storage: storage,
        identity: identity,
        auth: auth,
        encryption: await initTestEncryption(),
        currentSupabaseUserId: () => recoveryOwner,
        remote: SupabaseSshAuthorityRemote(() => client),
        identityGuard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => recoveryOwner,
        ),
      );
      addTearDown(service.dispose);
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);

      expect(await service.listTargets(), isEmpty);

      expect(calls, [('GET', '/rest/v1/user_ssh_authority')]);
      expect(await storage.read(_credentialSlot), isNull);
      expect(await db.select(db.sshTargets).get(), isEmpty);
      expect(await db.select(db.sshChatGrants).get(), isEmpty);
      final after = await readRecoveryChat(db, chatId);
      expect(
        AgentChatSettingsOverride.decode(
          after.agentSettings,
        ).sshTrustedTargetIds,
        isEmpty,
      );
      expect(after.title, recoveryChatTitle);
      expect(after.syncId, recoveryChatSyncId);
      expect(after.localRevision, before.localRevision + 1);
      expect(after.pendingSync, isTrue);
      expect(logs.lines, contains(contains('reason=ssh_target_changed')));
    },
  );
}
