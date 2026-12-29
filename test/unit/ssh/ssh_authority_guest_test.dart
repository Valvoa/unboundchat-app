// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_remote.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_service.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/test_database.dart';

class _UnusedRemote implements SshAuthorityRemote {
  @override
  Future<SshAuthorityRow?> read(String owner) =>
      throw StateError('Guest must not read cloud authority');

  @override
  Future<bool> write(
    String owner, {
    required int expectedRevision,
    required SshAuthorityRow next,
  }) => throw StateError('Guest must not write cloud authority');
}

void main() {
  late AppDatabase db;
  late SshAuthorityService authority;
  late MockSecureStorageService storage;
  late Map<String, String> secrets;
  var appLocked = false;

  setUp(() {
    db = createTestDatabase();
    secrets = {};
    appLocked = false;
    storage = MockSecureStorageService();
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
    authority = SshAuthorityService(
      database: db,
      storage: storage,
      identity: const LocalDataIdentity.guest(),
      auth: MockSyncAuthService(),
      encryption: MockSyncEncryptionService(),
      isAppLocked: () => appLocked,
      currentSupabaseUserId: () => null,
      remote: _UnusedRemote(),
    );
  });

  tearDown(() async {
    authority.dispose();
    await db.close();
  });

  Future<int> chat(String title) => db
      .into(db.conversations)
      .insert(ConversationsCompanion.insert(title: title));

  Future<String> target({String host = 'host.example'}) async {
    final saved = await authority.saveTarget(
      label: 'Test machine',
      host: host,
      port: 22,
      username: 'runner',
      authentication: 'password',
      credential: jsonEncode({'kind': 'password', 'password': 'test-secret'}),
      hostKeyType: 'ssh-ed25519',
      hostKeyFingerprint: 'SHA256:${'A' * 43}',
      confirmedFingerprint: 'SHA256:${'A' * 43}',
    );
    return saved.id;
  }

  test(
    'guest grants are isolated per chat and revocation blocks authority',
    () async {
      final first = await chat('First');
      final second = await chat('Second');
      final id = await target();
      await authority.setGrant(
        conversationId: first,
        targetId: id,
        granted: true,
      );

      expect((await authority.grantedTargets(first)).single.id, id);
      expect(await authority.grantedTargets(second), isEmpty);
      expect(
        (await authority.authorize(first, id)).target.host,
        'host.example',
      );
      await expectLater(
        authority.authorize(second, id),
        throwsA(isA<SshAuthorizationUnavailable>()),
      );

      await authority.setGrant(
        conversationId: first,
        targetId: id,
        granted: false,
      );
      await expectLater(
        authority.authorize(first, id),
        throwsA(isA<SshAuthorizationUnavailable>()),
      );
    },
  );

  test('editing connection identity revokes all grants', () async {
    final conversationId = await chat('First');
    final id = await target();
    await authority.setGrant(
      conversationId: conversationId,
      targetId: id,
      granted: true,
    );
    await authority.saveTarget(
      id: id,
      label: 'Test machine',
      host: 'other.example',
      port: 22,
      username: 'runner',
      authentication: 'password',
      credential: jsonEncode({'kind': 'password', 'password': 'test-secret'}),
      hostKeyType: 'ssh-ed25519',
      hostKeyFingerprint: 'SHA256:${'A' * 43}',
      confirmedFingerprint: 'SHA256:${'A' * 43}',
    );
    await expectLater(
      authority.authorize(conversationId, id),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
  });

  test('label edit keeps the stored credential and grant', () async {
    final conversationId = await chat('First');
    final id = await target();
    await authority.setGrant(
      conversationId: conversationId,
      targetId: id,
      granted: true,
    );
    await authority.saveTarget(
      id: id,
      label: 'Renamed machine',
      host: 'host.example',
      port: 22,
      username: 'runner',
      authentication: 'password',
      hostKeyType: 'ssh-ed25519',
      hostKeyFingerprint: 'SHA256:${'A' * 43}',
      confirmedFingerprint: 'SHA256:${'A' * 43}',
    );
    final authorized = await authority.authorize(conversationId, id);
    expect(authorized.target.label, 'Renamed machine');
    expect(authorized.credential, contains('test-secret'));
  });

  test(
    'credential replacement revokes grants before writing the new secret',
    () async {
      final conversationId = await chat('First');
      final id = await target();
      await authority.setGrant(
        conversationId: conversationId,
        targetId: id,
        granted: true,
      );
      var checked = false;
      when(() => storage.write(any(), any())).thenAnswer((call) async {
        if (call.positionalArguments[0] == 'ssh.target.v1.$id') {
          final grants = await db.select(db.sshChatGrants).get();
          expect(grants, isEmpty);
          checked = true;
        }
        secrets[call.positionalArguments[0] as String] =
            call.positionalArguments[1] as String;
      });
      await authority.saveTarget(
        id: id,
        label: 'Test machine',
        host: 'host.example',
        port: 22,
        username: 'runner',
        authentication: 'password',
        credential: jsonEncode({'kind': 'password', 'password': 'new-secret'}),
        hostKeyType: 'ssh-ed25519',
        hostKeyFingerprint: 'SHA256:${'A' * 43}',
        confirmedFingerprint: 'SHA256:${'A' * 43}',
      );
      expect(checked, isTrue);
      await expectLater(
        authority.authorize(conversationId, id),
        throwsA(isA<SshAuthorizationUnavailable>()),
      );
    },
  );

  test('app lock blocks a previously granted target', () async {
    final conversationId = await chat('First');
    final id = await target();
    await authority.setGrant(
      conversationId: conversationId,
      targetId: id,
      granted: true,
    );
    appLocked = true;
    await expectLater(
      authority.authorize(conversationId, id),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
    await expectLater(
      authority.grantedTargets(conversationId),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
  });

  test('fingerprint confirmation and deleted targets fail closed', () async {
    final conversationId = await chat('First');
    await expectLater(
      authority.saveTarget(
        label: 'Invalid',
        host: 'host.example',
        port: 22,
        username: 'runner',
        authentication: 'password',
        credential: jsonEncode({'kind': 'password', 'password': 'test-secret'}),
        hostKeyType: 'ssh-ed25519',
        hostKeyFingerprint: 'SHA256:${'A' * 43}',
        confirmedFingerprint: 'SHA256:${'B' * 43}',
      ),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
    final id = await target();
    await authority.setGrant(
      conversationId: conversationId,
      targetId: id,
      granted: true,
    );
    await authority.deleteTarget(id);
    await expectLater(
      authority.authorize(conversationId, id),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
    expect(secrets, isEmpty);
  });

  test('grant revocation and target change clear chat and run trust', () async {
    final conversationId = await chat('Trusted chat');
    final id = await target();
    final runs = AgentRunRepository(db);

    Future<void> storeTrust() async {
      await (db.update(
        db.conversations,
      )..where((table) => table.id.equals(conversationId))).write(
        ConversationsCompanion(
          agentSettings: Value(
            jsonEncode(
              AgentChatSettingsOverride(sshTrustedTargetIds: {id}).toJson(),
            ),
          ),
        ),
      );
    }

    Future<void> expectCleared() async {
      final chat = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(conversationId))).getSingle();
      expect(
        AgentChatSettingsOverride.decode(
          chat.agentSettings,
        ).sshTrustedTargetIds,
        isEmpty,
      );
      final active = (await runs.getActiveRuns()).single;
      final metadata = runs.decodeMetadata(active.metadata);
      expect(
        (metadata[agentChatSettingsMetadataKey] as Map)['sshTrustedTargetIds'],
        isEmpty,
      );
    }

    await authority.setGrant(
      conversationId: conversationId,
      targetId: id,
      granted: true,
    );
    await storeTrust();
    final run = await runs.createRun(
      query: 'test',
      title: 'test',
      conversationId: conversationId,
      metadata: {
        agentChatSettingsMetadataKey: {
          'sshTrustedTargetIds': [id],
        },
      },
    );
    expect(run.id, greaterThan(0));
    await authority.setGrant(
      conversationId: conversationId,
      targetId: id,
      granted: false,
    );
    await expectCleared();

    await authority.setGrant(
      conversationId: conversationId,
      targetId: id,
      granted: true,
    );
    await storeTrust();
    await runs.updateMetadata(
      id: run.id,
      update: (metadata) => {
        ...metadata,
        agentChatSettingsMetadataKey: {
          'sshTrustedTargetIds': [id],
        },
      },
    );
    await authority.saveTarget(
      id: id,
      label: 'Test machine',
      host: 'changed.example',
      port: 22,
      username: 'runner',
      authentication: 'password',
      credential: jsonEncode({'kind': 'password', 'password': 'test-secret'}),
      hostKeyType: 'ssh-ed25519',
      hostKeyFingerprint: 'SHA256:${'A' * 43}',
      confirmedFingerprint: 'SHA256:${'A' * 43}',
    );
    await expectCleared();
  });
}
