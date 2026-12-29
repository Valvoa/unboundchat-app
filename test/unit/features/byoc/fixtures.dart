// SPDX-License-Identifier: MIT
// Representative API fixtures; these do not assert live availability.
import 'package:unboundchat/features/byoc/data/byoc_setup_controller.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/features/byoc/domain/model_access_choice.dart';
import 'package:unboundchat/features/e2e/data/agent_credentials_provider.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';

class SetupFixture {
  final store = MemoryProgress();
  final cloud = FakeCloud();
  final ocean = FakeCloud(ByocProvider.digitalOcean);
  final tokens = MemoryTokens();
  final reachability = FakeReachability();
  final modelStore = MemoryModelStore();
  final credentialCalls = <({Map<String, dynamic> body, String? requestId})>[];
  final credentialReceipts = <String, Map<String, dynamic>>{};
  AgentCredentialsFailure? credentialFailure;
  HermesAgentCredentialsClient get credentials => HermesAgentCredentialsClient(
    requireCurrent: () {},
    encryptedConnectorAvailable: () => true,
    readOpenRouterKey: () async => 'saved-key-canary',
    request: (body, {requestId}) async {
      credentialCalls.add((body: Map.of(body), requestId: requestId));
      if (body['command'] != 'providers' && credentialFailure != null) {
        throw AgentCredentialsException(credentialFailure!);
      }
      final result = switch (body['command']) {
        'status' => {
          'command': 'status',
          'providers': [],
          'default_provider': 'openrouter',
          'default_model': 'representative/model',
          if (body.containsKey('action_id'))
            'action': {
              'state': credentialReceipts.containsKey(body['action_id'])
                  ? 'done'
                  : 'not_found',
              'result': credentialReceipts[body['action_id']],
              'code': null,
            },
        },
        'providers' => {
          'command': 'providers',
          'providers': [
            for (final id in ['openrouter', 'anthropic'])
              {
                'provider': id,
                'auth_types': ['api_key'],
                'remote_oauth': false,
                'oauth_unavailable_code': null,
              },
          ],
        },
        'verify' => {
          'command': 'verify',
          'state': 'verified',
          'provider': 'openrouter',
          'model': 'representative/model',
        },
        _ => {'command': body['command'], 'state': 'ok'},
      };
      if (requestId != null &&
          !{'status', 'providers', 'oauth_poll'}.contains(body['command'])) {
        credentialReceipts[requestId] = result;
      }
      return result;
    },
  );

  ByocSetupController controller({
    HermesAgentCredentialsClient? modelClient,
    ProvisioningStore? progressStore,
    ByocModelAccessStore? accessStore,
    ConnectorReachability? pairing,
    Future<void> Function(String)? removeEncryptedBinding,
  }) => ByocSetupController(
    store: progressStore ?? store,
    removeEncryptedBinding: removeEncryptedBinding,
    clients: {CloudChoice.hetzner: cloud, CloudChoice.digitalOcean: ocean},
    tokens: tokens,
    modelStore: accessStore ?? modelStore,
    credentialsForGateway: (_) => modelClient ?? credentials,
    reachability: pairing ?? reachability,
    bootstrap: (plan, limit) async => '#cloud-config',
  );
}

class MemoryProgress implements ProvisioningStore {
  ProvisioningState? state;
  bool locked = false;
  @override
  Future<T> exclusive<T>(Future<T> Function() action) async {
    if (locked) throw const ByocException(ByocFailure.stateConflict);
    locked = true;
    try {
      return await action();
    } finally {
      locked = false;
    }
  }

  @override
  Future<ProvisioningState?> read() async => state;
  @override
  Future<void> save(ProvisioningState value) async => state = value;
}

class MemoryTokens implements ByocTokenStore {
  final values = <CloudChoice, String>{};
  int writes = 0;
  @override
  Future<String?> read(CloudChoice provider) async => values[provider];
  @override
  Future<void> save(CloudChoice provider, String token) async {
    writes++;
    values[provider] = token;
  }

  @override
  Future<void> delete(CloudChoice provider) async => values.remove(provider);
}

class FakeReachability implements ConnectorReachability {
  Future<void> Function()? wait;
  @override
  Future<void> waitForConnector(ProvisioningPlan plan, String serverId) async {
    await wait?.call();
  }
}

class FakeCloud implements CloudProviderClient {
  FakeCloud([this.provider = ByocProvider.hetzner]);
  ByocException? failure;
  String regionName = 'Falkenstein';
  List<CloudServerType>? catalog;
  List<CloudImage>? images;
  int serverCreates = 0;
  int deletes = 0;
  ByocException? deleteFailure;
  ByocException? firewallDeleteFailure;
  CloudServer? server;
  Future<void> Function()? boot;
  @override
  final ByocProvider provider;
  @override
  int get userDataLimit => 32768;
  @override
  Future<List<CloudLocation>> listLocations(String token) async {
    if (failure != null) throw failure!;
    return [CloudLocation('fsn1', regionName)];
  }

  @override
  Future<List<CloudServerType>> listServerTypes(String token) async =>
      catalog ??
      [
        const CloudServerType(
          id: 'cx23',
          cores: 2,
          memoryGb: 4,
          architecture: 'x86',
          prices: [
            CloudPrice(hourly: '0.01', monthly: '4.50', currency: 'EUR'),
          ],
          locations: ['fsn1'],
        ),
        const CloudServerType(
          id: 'compact',
          cores: 1,
          memoryGb: 2,
          architecture: 'x86',
          prices: [
            CloudPrice(hourly: '0.005', monthly: '3.00', currency: 'EUR'),
          ],
          locations: ['fsn1'],
        ),
        const CloudServerType(
          id: 'tiny',
          cores: 1,
          memoryGb: 1,
          architecture: 'x86',
          prices: [
            CloudPrice(hourly: '0.001', monthly: '1.00', currency: 'EUR'),
          ],
          locations: ['fsn1'],
        ),
      ];
  @override
  Future<List<CloudImage>> listImages(String token) async =>
      images ?? [const CloudImage('ubuntu-24.04', 'Ubuntu 24.04', 'x86')];
  @override
  Future<String?> findFirewall(String token, String operationId) async {
    if (failure != null) throw failure!;
    return provider == ByocProvider.hetzner
        ? '7'
        : '12345678-1234-1234-1234-123456789abc';
  }

  @override
  Future<String> createFirewall(String token, String operationId) async =>
      provider == ByocProvider.hetzner
      ? '7'
      : '12345678-1234-1234-1234-123456789abc';
  @override
  Future<CloudServer?> findServer(String token, String operationId) async =>
      server;
  @override
  Future<CloudServer> createServer(
    String token,
    CloudCreateRequest request,
  ) async {
    serverCreates++;
    return server = const CloudServer('42', CloudServerStatus.starting);
  }

  @override
  Future<CloudServer?> readServer(String token, String serverId) async {
    if (failure != null) throw failure!;
    return server;
  }

  @override
  Future<CloudServer> waitUntilRunning(String token, CloudServer server) async {
    await boot?.call();
    return const CloudServer('42', CloudServerStatus.running);
  }

  @override
  Future<void> deleteServer(String token, String serverId) async {
    deletes++;
    if (deleteFailure != null) throw deleteFailure!;
    server = null;
  }

  @override
  Future<void> deleteFirewall(String token, String firewallId) async {
    if (firewallDeleteFailure != null) throw firewallDeleteFailure!;
  }

  @override
  Future<void> deleteOperationMetadata(
    String token,
    String operationId,
  ) async {}
}

Future<void> chooseFixtureModel(ByocSetupController controller) async {
  if (controller.stage != SetupStage.model) return;
  await controller.selectModelAccess(
    kind: ModelAccessKind.savedOpenRouterKey,
    providerId: 'openrouter',
    modelId: 'representative/model',
  );
}

class MemoryModelStore implements ByocModelAccessStore {
  final choices = <String, ModelAccessChoice>{};
  final keys = <String, String>{};
  final versions = <String, Map<String, String>>{};
  bool failDeletion = false;
  bool failChoiceSaveOnce = false;
  @override
  Future<ModelAccessChoice?> read(String operationId) async =>
      choices[operationId];
  @override
  Future<void> save(String operationId, ModelAccessChoice choice) async {
    if (failChoiceSaveOnce) {
      failChoiceSaveOnce = false;
      throw StateError('choice_storage_unavailable');
    }
    choices[operationId] = choice;
  }

  @override
  Future<String?> readKey(String operationId, {String? version}) async =>
      version == null ? keys[operationId] : versions[operationId]?[version];
  @override
  Future<void> saveKey(
    String operationId,
    String key, {
    String? version,
  }) async {
    if (version == null) {
      keys[operationId] = key;
    } else {
      (versions[operationId] ??= {})[version] = key;
    }
  }

  @override
  Future<void> deleteKey(String operationId) async {
    if (failDeletion) throw StateError('storage_unavailable');
    keys.remove(operationId);
    versions.remove(operationId);
  }
}
