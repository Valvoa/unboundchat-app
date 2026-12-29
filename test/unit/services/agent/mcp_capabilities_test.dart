// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/mcp_server_repository.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/mcp/mcp_http_client.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../../helpers/test_database.dart';

final class _Secure extends SecureStorageService {
  @override
  Future<String?> read(String key) async => null;
}

void main() {
  test(
    'agent lists servers and tools, then returns bounded mixed content',
    () async {
      SharedPreferences.setMockInitialValues({});
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        final method = body['method'];
        request.response.headers.contentType = ContentType.json;
        if (method != 'notifications/initialized') {
          request.response.write(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': body['id'],
              'result': switch (method) {
                'initialize' => {
                  'protocolVersion': '2025-06-18',
                  'capabilities': {},
                  'serverInfo': {'name': 'Test', 'version': '1'},
                },
                'tools/call' => {
                  'content': [
                    {'type': 'text', 'text': 'hello'},
                    {
                      'type': 'image',
                      'data': base64Encode([1, 2, 3]),
                      'mimeType': 'image/png',
                    },
                    {
                      'type': 'resource_link',
                      'uri': 'https://example.test/a',
                      'name': 'A',
                    },
                  ],
                  'structuredContent': {'ok': true},
                },
                _ => {'tools': []},
              },
            }),
          );
        } else {
          request.response.statusCode = 202;
        }
        await request.response.close();
      });
      final db = createTestDatabase();
      final runRepository = AgentRunRepository(db);
      final run = await runRepository.createRun(
        query: 'test',
        title: 'test',
        metadata: {
          agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
            AgentAutonomyMode.fullyAutonomous,
          ).toJson(),
        },
      );
      final prefs = await SharedPreferences.getInstance();
      final repo = McpServerRepository(
        Future.value(prefs),
        _Secure(),
        const LocalDataIdentity.guest(),
      );
      final saved = await repo.addServer(
        name: 'Local',
        url: Uri.parse('http://127.0.0.1:${server.port}/mcp'),
        initialTools: [
          const McpTool(
            name: 'mixed',
            description: 'Reads data',
            inputSchema: {'type': 'object'},
            readOnlyHint: true,
            destructiveHint: false,
          ),
        ],
      );
      final permissionService = AgentPermissionService(
        runRepository,
        mcpToolLookup: repo.cachedTool,
      );
      AgentCapabilityCall call(String name, Map<String, dynamic> arguments) =>
          AgentCapabilityCall(
            run: run,
            name: name,
            arguments: arguments,
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: [name],
            ),
          );
      final servers = await AgentMcpCapability(
        McpCapabilityAction.listServers,
        repo,
        permissionService,
      ).execute(call('agent_mcp_list_servers', {}));
      expect(servers.data['servers'][0]['name'], 'Local');
      final tools = await AgentMcpCapability(
        McpCapabilityAction.listTools,
        repo,
        permissionService,
      ).execute(call('agent_mcp_list_tools', {'server_id': saved.id}));
      expect(tools.data['tools'][0]['annotations']['readOnlyHint'], isTrue);
      final result =
          await AgentMcpCapability(
            McpCapabilityAction.call,
            repo,
            permissionService,
          ).execute(
            call('agent_mcp_call', {
              'server_id': saved.id,
              'tool': 'mixed',
              'arguments': <String, dynamic>{},
            }),
          );
      expect(result.data['text'], 'hello');
      expect(result.data['resource_links'], [
        {'uri': 'https://example.test/a', 'name': 'A'},
      ]);
      expect(result.data['structuredContent'], {'ok': true});
      expect(result.imageAttachments, hasLength(1));
      await db.close();
      await server.close(force: true);
    },
  );
}
