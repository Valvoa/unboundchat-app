// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:drift/drift.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_remote.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/sync_fixtures.dart';
import '../../helpers/test_database.dart';

const _owner = 'a79250f1-7349-4a43-ae1b-ef05a526f69c';
const _conversationSyncId = '9c6e3fd0-879d-4f72-bac8-f07bc0e00f8c';

class _MemoryAuthorityRemote implements SshAuthorityRemote {
  SshAuthorityRow? row;
  bool offline = false;
  Object? readError;
  bool conflictOnWrite = false;

  @override
  Future<SshAuthorityRow?> read(String owner) async {
    if (readError case final error?) throw error;
    if (offline) throw StateError('offline');
    return row;
  }

  @override
  Future<bool> write(
    String owner, {
    required int expectedRevision,
    required SshAuthorityRow next,
  }) async {
    if (offline) throw StateError('offline');
    if (conflictOnWrite || (row?.revision ?? 0) != expectedRevision) {
      return false;
    }
    row = next;
    return true;
  }
}

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false);
  late AppDatabase firstDb;
  late AppDatabase secondDb;
  late SshAuthorityService first;
  late SshAuthorityService second;
  late _MemoryAuthorityRemote remote;
  late int firstChat;
  late int secondChat;

  Future<SshAuthorityService> device(
    AppDatabase db, {
    Object? authFailure,
    bool syncEnabled = true,
  }) async {
    final auth = MockSyncAuthService();
    when(() => auth.isSyncEnabled()).thenAnswer((_) async => syncEnabled);
    when(() => auth.ensureCurrentResetGeneration()).thenAnswer((_) async {
      if (authFailure != null) throw authFailure;
      return true;
    });
    when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 1);
    final storage = MockSecureStorageService();
    final secrets = <String, String>{};
    when(
      () => storage.read(any()),
    ).thenAnswer((call) async => secrets[call.positionalArguments.first]);
    when(() => storage.write(any(), any())).thenAnswer((call) async {
      secrets[call.positionalArguments[0] as String] =
          call.positionalArguments[1] as String;
    });
    when(() => storage.delete(any())).thenAnswer((call) async {
      secrets.remove(call.positionalArguments.first);
    });
    return SshAuthorityService(
      database: db,
      storage: storage,
      identity: LocalDataIdentity.authenticated(_owner),
      auth: auth,
      encryption: await initTestEncryption(),
      currentSupabaseUserId: () => _owner,
      remote: remote,
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated(_owner),
        currentSupabaseUserId: () => _owner,
      ),
    );
  }

  setUp(() async {
    remote = _MemoryAuthorityRemote();
    firstDb = createTestDatabase();
    secondDb = createTestDatabase();
    firstChat = await firstDb
        .into(firstDb.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'First',
            syncId: const Value(_conversationSyncId),
          ),
        );
    secondChat = await secondDb
        .into(secondDb.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Second',
            syncId: const Value(_conversationSyncId),
          ),
        );
    first = await device(firstDb);
    second = await device(secondDb);
  });

  tearDown(() async {
    first.dispose();
    second.dispose();
    await firstDb.close();
    await secondDb.close();
  });

  Future<String> createTarget() async {
    final target = await first.saveTarget(
      label: 'Remote',
      host: 'host.example',
      port: 22,
      username: 'runner',
      authentication: 'password',
      credential: jsonEncode({'kind': 'password', 'password': 'test-secret'}),
      hostKeyType: 'ssh-ed25519',
      hostKeyFingerprint: 'SHA256:${'A' * 43}',
      confirmedFingerprint: 'SHA256:${'A' * 43}',
    );
    return target.id;
  }

  test(
    'successful cloud listing returns and mirrors the same target',
    () async {
      final id = await createTarget();
      final targets = await second.listTargets();
      expect(targets.single.id, id);
      expect(targets.single.label, 'Remote');
      final rows = await secondDb.select(secondDb.sshTargets).get();
      expect(rows.single.id, id);
      expect(rows.single.host, targets.single.host);
      expect(remote.row?.revision, 1);
    },
  );

  test(
    'grant activates on another device and remote revocation blocks next action',
    () async {
      final id = await createTarget();
      await first.setGrant(
        conversationId: firstChat,
        targetId: id,
        granted: true,
      );
      expect((await second.grantedTargets(secondChat)).single.id, id);
      expect(
        (await second.authorize(secondChat, id)).credential,
        contains('test-secret'),
      );

      await first.setGrant(
        conversationId: firstChat,
        targetId: id,
        granted: false,
      );
      await expectLater(
        second.authorize(secondChat, id),
        throwsA(isA<SshAuthorizationUnavailable>()),
      );
    },
  );

  for (final change in [
    'host',
    'port',
    'username',
    'authentication',
    'hostKeyType',
    'hostKeyFingerprint',
    'credential',
    'deleted',
    'label',
    'unchanged',
  ]) {
    test('remote $change mirror handles chat and active run trust', () async {
      final id = await createTarget();
      await first.setGrant(
        conversationId: firstChat,
        targetId: id,
        granted: true,
      );
      await second.grantedTargets(secondChat);
      const unrelated = 'unrelated-target';
      await (secondDb.update(
        secondDb.conversations,
      )..where((table) => table.id.equals(secondChat))).write(
        ConversationsCompanion(
          agentSettings: Value(
            jsonEncode(
              AgentChatSettingsOverride(
                sshTrustedTargetIds: {id, unrelated},
              ).toJson(),
            ),
          ),
        ),
      );
      final runs = AgentRunRepository(secondDb);
      final run = await runs.createRun(
        query: 'test',
        title: 'test',
        conversationId: secondChat,
        metadata: {
          agentChatSettingsMetadataKey: {
            'sshTrustedTargetIds': [id, unrelated],
          },
        },
      );
      if (change == 'deleted') {
        await first.deleteTarget(id);
      } else if (change != 'unchanged') {
        final fingerprint =
            'SHA256:${(change == 'hostKeyFingerprint' ? 'B' : 'A') * 43}';
        await first.saveTarget(
          id: id,
          label: change == 'label' ? 'Renamed' : 'Remote',
          host: change == 'host' ? 'changed.example' : 'host.example',
          port: change == 'port' ? 2222 : 22,
          username: change == 'username' ? 'other' : 'runner',
          authentication: change == 'authentication' ? 'key' : 'password',
          credential: jsonEncode(
            change == 'authentication'
                ? {'kind': 'key', 'privateKey': 'synthetic-key'}
                : {
                    'kind': 'password',
                    'password': change == 'credential'
                        ? 'changed-secret'
                        : 'test-secret',
                  },
          ),
          hostKeyType: change == 'hostKeyType' ? 'ssh-rsa' : 'ssh-ed25519',
          hostKeyFingerprint: fingerprint,
          confirmedFingerprint: fingerprint,
        );
        // A new grant must not revive command trust for the old destination.
        await first.setGrant(
          conversationId: firstChat,
          targetId: id,
          granted: true,
        );
      }
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final revoked = <String>[];
      final subscription = second.revokedTargets.listen(revoked.add);
      addTearDown(subscription.cancel);
      await second.listTargets();
      final chat = await (secondDb.select(
        secondDb.conversations,
      )..where((table) => table.id.equals(secondChat))).getSingle();
      final keepTrust = change == 'label' || change == 'unchanged';
      final expected = {if (keepTrust) id, unrelated};
      expect(
        AgentChatSettingsOverride.decode(
          chat.agentSettings,
        ).sshTrustedTargetIds,
        expected,
      );
      final active = (await runs.getActiveRuns()).single;
      expect(active.id, run.id);
      expect(
        (runs.decodeMetadata(active.metadata)[agentChatSettingsMetadataKey]
            as Map)['sshTrustedTargetIds'],
        unorderedEquals(expected),
      );
      if (!keepTrust) {
        expect(chat.pendingSync, isTrue);
        expect(chat.localRevision, 1);
        await Future<void>.delayed(Duration.zero);
        expect(revoked, contains(id));
        expect(logs.join(), contains('reason=ssh_target_changed'));
      } else {
        expect(revoked, isEmpty);
      }
    });
  }

  test(
    'local-only conversation does not probe unavailable cloud authority',
    () async {
      final localChat = await firstDb
          .into(firstDb.conversations)
          .insert(ConversationsCompanion.insert(title: 'local only'));
      remote.readError = StateError('cloud must not be read');
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(
        await first.grantedTargets(localChat, optionalDiscovery: true),
        isEmpty,
      );
      expect(logs.join(), isNot(contains('ssh_target_discovery')));
    },
  );

  test('disabled sync is expected optional SSH unavailability', () async {
    final service = await device(firstDb, syncEnabled: false);
    addTearDown(service.dispose);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    expect(
      await service.grantedTargets(firstChat, optionalDiscovery: true),
      isEmpty,
    );
    expect(logs.join(), contains('reason=sync_not_ready'));
    expect(
      logs.join(),
      isNot(contains('event=agent.orchestrator_run.degraded')),
    );
    await expectLater(
      service.grantedTargets(firstChat),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
  });

  test(
    'offline discovery omits cloud targets without authorizing cached grants',
    () async {
      final id = await createTarget();
      await first.setGrant(
        conversationId: firstChat,
        targetId: id,
        granted: true,
      );
      remote.offline = true;
      await expectLater(first.grantedTargets(firstChat), throwsA(anything));
      expect(
        await first.grantedTargets(firstChat, optionalDiscovery: true),
        isEmpty,
      );
      await expectLater(first.authorize(firstChat, id), throwsA(anything));
    },
  );

  for (final error in [
    const SocketException('offline'),
    const PostgrestException(message: 'offline'),
  ]) {
    test(
      'discovery tolerates ${error.runtimeType} without cached access',
      () async {
        remote.readError = error;
        expect(
          await first.grantedTargets(firstChat, optionalDiscovery: true),
          isEmpty,
        );
      },
    );
  }

  test(
    'offline reset-generation check cannot block optional discovery',
    () async {
      final service = await device(
        firstDb,
        authFailure: const SocketException('offline'),
      );
      addTearDown(service.dispose);
      expect(
        await service.grantedTargets(firstChat, optionalDiscovery: true),
        isEmpty,
      );
    },
  );

  test(
    'remote revoke and regrant changes incarnation without connection edits',
    () async {
      final id = await createTarget();
      await first.setGrant(
        conversationId: firstChat,
        targetId: id,
        granted: true,
      );
      final before = await second.authorize(secondChat, id);
      expect(before.grantId, isNot(null));
      await first.saveTarget(
        id: id,
        label: 'Renamed',
        host: 'host.example',
        port: 22,
        username: 'runner',
        authentication: 'password',
        hostKeyType: 'ssh-ed25519',
        hostKeyFingerprint: 'SHA256:${'A' * 43}',
        confirmedFingerprint: 'SHA256:${'A' * 43}',
      );
      expect(
        before.sameIncarnation(await second.authorize(secondChat, id)),
        isTrue,
      );
      await first.setGrant(
        conversationId: firstChat,
        targetId: id,
        granted: false,
      );
      await first.setGrant(
        conversationId: firstChat,
        targetId: id,
        granted: true,
      );
      final after = await second.authorize(secondChat, id);
      expect(after.grantId, isNot(before.grantId));
      expect(before.sameIncarnation(after), isFalse);
    },
  );

  test('offline and revision conflict fail closed', () async {
    final id = await createTarget();
    await first.setGrant(
      conversationId: firstChat,
      targetId: id,
      granted: true,
    );
    remote.offline = true;
    await expectLater(first.authorize(firstChat, id), throwsA(anything));
    remote.offline = false;
    remote.conflictOnWrite = true;
    await expectLater(
      first.setGrant(conversationId: firstChat, targetId: id, granted: false),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
  });
}
