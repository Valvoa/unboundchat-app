// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

import 'dart:async';

import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';

/// Representative credentials protocol; no live agent or provider is contacted.
class FakeModelCredentials {
  final calls = <({Map<String, dynamic> body, String? requestId})>[];
  final configured = <String, String>{
    'openrouter': 'api_key',
    'openai-codex': 'oauth',
  };
  String? defaultProvider = 'openrouter';
  String defaultModel = 'representative/model';
  String credentialRevision = '11' * 32;
  AgentVerificationState verificationState = AgentVerificationState.verified;
  final receipts = <String, Map<String, dynamic>>{};
  AgentCredentialsFailure? failure;
  String? failureCommand;
  AgentCredentialsFailure? pollFailure;
  Completer<void>? mutationGate;
  bool restartFails = false;
  bool loseMutationReply = false;
  final unknownActions = <String>{};
  bool expired = false;
  bool authorized = false;
  String verificationUri = 'https://auth.openai.com/codex/device';
  int starts = 0;
  int cancels = 0;
  late final client = HermesAgentCredentialsClient(
    request: request,
    readOpenRouterKey: () async => 'saved-key-canary',
    requireCurrent: () {},
    encryptedConnectorAvailable: () => true,
  );

  Future<Map<String, dynamic>> request(
    Map<String, dynamic> body, {
    String? requestId,
  }) async {
    calls.add((body: Map.of(body), requestId: requestId));
    if (requestId != null && receipts.containsKey(requestId)) {
      return receipts[requestId]!;
    }
    if (failure case final reason?) {
      if (failureCommand == null || body['command'] == failureCommand) {
        throw AgentCredentialsException(reason);
      }
    }
    final command = body['command'];
    if (command == 'set_default' ||
        command == 'remove' ||
        command == 'set_api_key') {
      await mutationGate?.future;
    }
    if (command == 'oauth_poll' && pollFailure != null) {
      throw AgentCredentialsException(pollFailure!);
    }
    final result = switch (command) {
      'providers' => {
        'command': command,
        'providers': [
          for (final id in ['openrouter', 'anthropic', 'openai-codex'])
            {
              'provider': id,
              'auth_types': [id == 'openai-codex' ? 'oauth' : 'api_key'],
              'remote_oauth': id == 'openai-codex',
              'oauth_unavailable_code': null,
            },
        ],
      },
      'status' => {
        'command': command,
        'providers': [
          for (final entry in configured.entries)
            {'provider': entry.key, 'auth': entry.value},
        ],
        'default_provider': defaultProvider,
        'default_model': defaultModel,
        'credential_revision': credentialRevision,
        if (body.containsKey('action_id'))
          'action': {
            'state': unknownActions.contains(body['action_id'])
                ? 'unknown'
                : receipts.containsKey(body['action_id'])
                ? 'done'
                : 'not_found',
            'result': unknownActions.contains(body['action_id'])
                ? null
                : receipts[body['action_id']],
            'code': null,
          },
      },
      'verify' => {
        'command': 'verify',
        'state': verificationState.wire,
        'provider': defaultProvider,
        'model': defaultModel,
        'credential_revision': credentialRevision,
      },
      'oauth_start' => _start(),
      'oauth_poll' => {
        'command': command,
        'session': body['session'],
        'state': expired
            ? 'failed'
            : authorized
            ? 'ok'
            : 'pending',
        'code': expired ? 'credentials_oauth_expired' : null,
      },
      'oauth_cancel' => _cancel(body),
      'set_default' => _default(body),
      'remove' => _remove(body),
      'set_api_key' => _setKey(body),
      _ => {'command': command, 'state': 'ok'},
    };
    if (requestId != null &&
        !{'providers', 'status', 'oauth_poll'}.contains(command)) {
      if (restartFails && {'set_default', 'remove'}.contains(command)) {
        result['state'] = 'applied_restart_failed';
      }
      receipts[requestId] = result;
      if (loseMutationReply) {
        loseMutationReply = false;
        throw const AgentCredentialsException(AgentCredentialsFailure.timedOut);
      }
    }
    return result;
  }

  Map<String, dynamic> _start() {
    starts++;
    return {
      'command': 'oauth_start',
      'session': starts.toRadixString(16).padLeft(32, '0'),
      'user_code': 'TEST-CODE',
      'verification_uri': verificationUri,
      'expires_at': DateTime.now()
          .add(const Duration(minutes: 14))
          .millisecondsSinceEpoch,
    };
  }

  Map<String, dynamic> _cancel(Map<String, dynamic> body) {
    cancels++;
    return {
      'command': 'oauth_cancel',
      'session': body['session'],
      'state': 'cancelled',
      'code': null,
    };
  }

  Map<String, dynamic> _setKey(Map<String, dynamic> body) {
    configured[body['provider'] as String] = 'api_key';
    if (body['makeDefault'] == true) {
      defaultProvider = body['provider'] as String;
    }
    return {'command': 'set_api_key', 'state': 'ok'};
  }

  Map<String, dynamic> _default(Map<String, dynamic> body) {
    defaultProvider = body['provider'] as String;
    defaultModel = body['model'] as String? ?? 'stock/default';
    return {'command': 'set_default', 'state': 'ok'};
  }

  Map<String, dynamic> _remove(Map<String, dynamic> body) {
    configured.remove(body['provider']);
    return {'command': 'remove', 'state': 'ok'};
  }
}

// Catalog entries are representative and never contact a provider.
const setupCatalogModel = UnifiedModel(
  id: 'representative/model',
  name: 'Representative model',
  provider: ApiProviderType.openRouter,
);
const setupDirectModel = UnifiedModel(
  id: 'direct-model',
  name: 'Direct provider model',
  provider: ApiProviderType.openAi,
);

class SetupModelsNotifier extends ModelsNotifier {
  @override
  ModelsState build() {
    super.build();
    return const ModelsState(models: [setupCatalogModel, setupDirectModel]);
  }
}
