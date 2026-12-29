// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_remote.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_service.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';

import '../../../../../helpers/mock_services.dart';
import '../../../../../helpers/test_provider_overrides.dart';

class _UnusedRemote implements SshAuthorityRemote {
  @override
  Future<SshAuthorityRow?> read(String owner) =>
      throw StateError('Guest cannot use cloud authority');

  @override
  Future<bool> write(
    String owner, {
    required int expectedRevision,
    required SshAuthorityRow next,
  }) => throw StateError('Guest cannot use cloud authority');
}

void main() {
  test(
    'the SSH chat action saves trust and approves the pending call',
    () async {
      final storage = MockSecureStorageService();
      final secrets = <String, String>{};
      when(
        () => storage.read(any()),
      ).thenAnswer((call) async => secrets[call.positionalArguments.first]);
      when(() => storage.write(any(), any())).thenAnswer((call) async {
        secrets[call.positionalArguments[0] as String] =
            call.positionalArguments[1] as String;
      });
      final (:overrides, :db) = createTestOverrides(secureStorage: storage);
      addTearDown(db.close);
      final authority = SshAuthorityService(
        database: db,
        storage: storage,
        identity: const LocalDataIdentity.guest(),
        auth: MockSyncAuthService(),
        encryption: MockSyncEncryptionService(),
        currentSupabaseUserId: () => null,
        remote: _UnusedRemote(),
      );
      addTearDown(authority.dispose);
      final container = ProviderContainer(
        overrides: [
          ...overrides,
          sshAuthorityServiceProvider.overrideWithValue(authority),
        ],
      );
      addTearDown(container.dispose);
      final conversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'SSH chat'));
      final target = await authority.saveTarget(
        label: 'My PC',
        host: 'host.example',
        port: 22,
        username: 'marko',
        authentication: 'password',
        credential: jsonEncode({'kind': 'password', 'password': 'test-secret'}),
        hostKeyType: 'ssh-ed25519',
        hostKeyFingerprint: 'SHA256:${'A' * 43}',
        confirmedFingerprint: 'SHA256:${'A' * 43}',
      );
      await authority.setGrant(
        conversationId: conversationId,
        targetId: target.id,
        granted: true,
      );
      final repository = container.read(agentRunRepositoryProvider);
      final permissionService = container.read(agentPermissionServiceProvider);
      final run = await repository.createRun(
        query: 'test',
        title: 'test',
        conversationId: conversationId,
        metadata: {
          agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
            AgentAutonomyMode.semiAutonomous,
          ).toJson(),
        },
      );
      final otherRun = await repository.createRun(
        query: 'other task',
        title: 'other task',
        conversationId: conversationId,
        metadata: {
          agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
            AgentAutonomyMode.semiAutonomous,
          ).toJson(),
        },
      );
      const capability = AgentCapabilityDefinition(
        name: 'agent_ssh_exec',
        description: 'Execute',
        parameters: {'type': 'object'},
        requiredPermissionCategory: AgentPermissionCategory.sshAccess,
        egress: [
          AgentEgressField(
            argument: 'command',
            kind: AgentEgressKind.requestBody,
          ),
        ],
        purity: AgentCapabilityPurity.sideEffecting,
        costClass: AgentCapabilityCostClass.expensive,
      );
      final args = {'target_id': target.id, 'command': 'make test'};
      final check = permissionService.check(
        run: run,
        capability: capability,
        arguments: args,
      );
      await permissionService.requestConfirmation(
        run: run,
        capability: capability,
        category: check.category,
        scope: check.scope,
      );
      await container
          .read(agentRunPermissionActionsProvider)
          .allowSshTargetForChat(
            runId: run.id,
            conversationId: conversationId,
            scope: check.scope!,
          );
      final conversation = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(conversationId))).getSingle();
      expect(
        AgentChatSettingsOverride.decode(
          conversation.agentSettings,
        ).sshTrustedTargetIds,
        contains(target.id),
      );
      final current = await repository.getRun(run.id);
      expect(
        permissionService
            .check(
              run: current,
              capability: capability,
              arguments: {'target_id': target.id, 'command': 'another command'},
            )
            .decision,
        AgentPermissionDecision.allow,
      );
      final otherCurrent = await repository.getRun(otherRun.id);
      expect(
        permissionService
            .check(
              run: otherCurrent,
              capability: capability,
              arguments: {'target_id': target.id, 'command': 'another command'},
            )
            .decision,
        AgentPermissionDecision.allow,
      );
    },
  );
}
