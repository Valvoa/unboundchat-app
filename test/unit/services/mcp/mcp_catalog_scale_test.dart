// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/connectors/data/mcp_server_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/run_workspace_bridge.dart';
import 'package:unboundchat/services/agent/runtime/tools/remote/mcp_connector_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

class _SecureStorage extends SecureStorageService {
  @override
  Future<String?> read(String key) async => null;
}

class _Files extends Mock implements WorkspaceFileStore {}

class _RunFiles extends Mock implements AgentWorkspaceRepository {}

class _Bridge extends Mock implements RunWorkspaceBridge {}

void main() {
  test(
    'twenty paginated catalogues obey the bounded production surface',
    () async {
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      final repository = McpServerRepository(
        Future.value(preferences),
        _SecureStorage(),
        const LocalDataIdentity.guest(),
      );
      final endpoint = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => endpoint.close(force: true));
      var active = 0;
      var peakActive = 0;
      var listingRequests = 0;
      final asynchronousErrors = <Object>[];
      final description = List.filled(512, 'd').join();
      endpoint.listen((request) async {
        try {
          final rpc =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          final method = rpc['method'];
          if (method == 'notifications/initialized') {
            request.response.statusCode = 202;
          } else {
            Object result;
            if (method == 'initialize') {
              result = {
                'protocolVersion': '2025-06-18',
                'capabilities': {},
                'serverInfo': {'name': 'Scale fixture', 'version': '1'},
              };
            } else {
              expect(method, 'tools/list');
              active++;
              if (active > peakActive) peakActive = active;
              listingRequests++;
              final page = int.parse(
                rpc['params']?['cursor'] as String? ?? '0',
              );
              // Yield so simultaneous production discovery workers are observable.
              await Future<void>.delayed(const Duration(milliseconds: 2));
              result = {
                'tools': [
                  for (
                    var index = page * 100;
                    index < (page + 1) * 100;
                    index++
                  )
                    {
                      'name': 'tool_$index',
                      'description': description,
                      'inputSchema': {
                        'type': 'object',
                        'properties': {
                          'query': {'type': 'string', 'maxLength': 256},
                        },
                      },
                    },
                ],
                if (page < 9) 'nextCursor': '${page + 1}',
              };
              active--;
            }
            request.response.headers.contentType = ContentType.json;
            request.response.write(
              jsonEncode({'jsonrpc': '2.0', 'id': rpc['id'], 'result': result}),
            );
          }
          await request.response.close();
        } catch (error) {
          asynchronousErrors.add(error);
          request.response.statusCode = 500;
          await request.response.close();
        }
      });
      for (var index = 0; index < McpServerRepository.maxServers; index++) {
        await repository.addServer(
          name: 'Server $index',
          url: Uri.parse('http://127.0.0.1:${endpoint.port}/server-$index'),
        );
      }
      final family = McpConnectorToolFamily(
        connectorDefinitions: const [],
        files: () => _Files(),
        runFiles: _RunFiles(),
        bridge: _Bridge(),
        listTools: repository.listTools,
        listToolsWithCancellation: (id, {cancellationSignal}) =>
            repository.listTools(id, cancellationSignal: cancellationSignal),
      );
      final baselineRss = ProcessInfo.currentRss;
      var sampledPeakRss = baselineRss;
      final sampler = Timer.periodic(const Duration(milliseconds: 10), (_) {
        final current = ProcessInfo.currentRss;
        if (current > sampledPeakRss) sampledPeakRss = current;
      });
      addTearDown(sampler.cancel);
      final clock = Stopwatch()..start();
      final tools = await family.tools(
        ToolSurfaceRequest(
          kind: TurnKind.live,
          conversationId: 1,
          projectId: null,
          model: const UnifiedModel(
            id: 'scale-fixture',
            name: 'Scale fixture',
            provider: ApiProviderType.openRouter,
          ),
          modelProfile: const ModelCapabilityProfile(
            supportsTools: true,
            supportsServerWebSearch: false,
            supportsVision: false,
            replayKind: ProviderReplayKind.none,
            contextLength: 8000,
            cacheRoute: PromptCacheRoute.none,
          ),
          privateChat: false,
          memoryEnabled: true,
          userProfileEnabled: true,
          grantedSshTargets: const [],
          connectorAccountsLinked: false,
          mcpServers: await repository.listServers(),
          platform: TargetPlatform.linux,
        ),
        const HermesToolSchemaCatalog(),
      );
      clock.stop();
      sampler.cancel();
      expect(asynchronousErrors, isEmpty);
      expect(listingRequests, 200);
      expect(peakActive, inInclusiveRange(2, 4));
      expect(
        tools.length,
        20003,
      ); // Catalogues plus search/describe/call bridges.
      expect(tools.map((tool) => tool.name).toSet(), hasLength(20003));
      expect(
        tools.map((tool) => tool.name),
        containsAll(['tool_search', 'tool_describe', 'tool_call']),
      );
      expect(
        await repository.listServers(),
        everyElement(
          isA<McpServer>().having(
            (server) => server.toolCountCached,
            'count',
            1000,
          ),
        ),
      );
      // Observed workload evidence, not a machine-specific speed/memory gate.
      stdout.writeln(
        jsonEncode({
          'fixture': 'mcp_catalog_scale',
          'servers': 20,
          'catalogTools': 20000,
          'surfaceTools': tools.length,
          'pages': listingRequests,
          'maxConcurrentPages': peakActive,
          'elapsedMs': clock.elapsedMilliseconds,
          'baselineRssBytes': baselineRss,
          'sampledPeakRssBytes': sampledPeakRss,
          'processLifetimeMaxRssBytes': ProcessInfo.maxRss,
        }),
      );
    },
  );
}
