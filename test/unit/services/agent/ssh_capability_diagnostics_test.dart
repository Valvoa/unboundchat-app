// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_service.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _UnusedWorkspace extends Mock implements AgentWorkspaceRepository {}

void main() {
  for (final entry in [
    (
      const SshAuthorizationUnavailable(),
      'blocked',
      'ssh_authorization_unavailable',
      'grant_unavailable',
    ),
    (
      const SshAuthorizationUnavailable(syncNotReady: true),
      'blocked',
      'ssh_authorization_unavailable',
      'sync_not_ready',
    ),
    (
      const FormatException('PRIVATE_SSH_CANARY'),
      'failed',
      'operation_invalid_format',
      'invalid_format',
    ),
    (
      ArgumentError('PRIVATE_SSH_CANARY'),
      'failed',
      'operation_invalid_argument',
      'invalid_argument',
    ),
    (
      const FileSystemException('PRIVATE_SSH_CANARY'),
      'failed',
      'operation_file_system_failed',
      'file_system_error',
    ),
    (
      TimeoutException('PRIVATE_SSH_CANARY'),
      'timed_out',
      'operation_timed_out',
      'deadline_exceeded',
    ),
    (
      DioException(
        requestOptions: RequestOptions(),
        type: DioExceptionType.receiveTimeout,
      ),
      'timed_out',
      'provider_timeout',
      'deadline_exceeded',
    ),
    (
      const AgentRunCancelledException(),
      'cancelled',
      'agent_run_cancelled',
      'agent_run_cancelled',
    ),
    (
      Exception('PRIVATE_SSH_CANARY'),
      'failed',
      'agent_ssh_action_failed',
      'unclassified_exception',
    ),
  ]) {
    test('SSH ${entry.$4} retains ${entry.$2} and stable diagnosis', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final capability = AgentSshCapability(
        SshCapabilityAction.exec,
        () => throw entry.$1,
        () => throw StateError('transport must not be reached'),
        _UnusedWorkspace(),
      );
      final run = AgentRun(
        id: 1,
        conversationId: 2,
        title: 'private title',
        query: 'private query',
        runType: 'chat',
        status: AgentRunStatus.running,
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        localRevision: 0,
        pendingSync: false,
        isDeleted: false,
      );
      final result = await capability.execute(
        AgentCapabilityCall(
          run: run,
          name: capability.definition.name,
          arguments: const {
            'target_id': 'PRIVATE_TARGET',
            'command': 'PRIVATE_SSH_COMMAND',
          },
          executionScope: null,
        ),
      );
      expect(result.hasError, isTrue);
      final line = logs.single;
      expect(line, contains('event=agent.capability_execution.${entry.$2}'));
      expect(line, contains('reason=${entry.$4}'));
      expect(line, contains('errorCode=${entry.$3}'));
      expect(line, contains('errorRuntimeType='));
      expect(line, contains('name=agent_ssh_exec'));
      expect(logs.join(), isNot(contains('PRIVATE_')));
      expect(logs.join(), isNot(contains('private query')));
      expect(
        result.error,
        entry.$1 is SshAuthorizationUnavailable
            ? 'SSH grant unavailable. Check sync and target access.'
            : entry.$1 is FormatException || entry.$1 is ArgumentError
            ? 'Invalid SSH tool arguments.'
            : 'SSH action failed; remote outcome may be unknown.',
      );
    });
  }
}
