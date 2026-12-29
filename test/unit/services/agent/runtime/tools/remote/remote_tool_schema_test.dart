// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/connectors/data/mcp_server_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/run_workspace_bridge.dart';
import 'package:unboundchat/services/agent/runtime/tools/remote/mcp_connector_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/remote/remote_tool_schema.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_request_builder.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/mcp/mcp_http_client.dart';

class _Files extends Mock implements WorkspaceFileStore {}

class _RunFiles extends Mock implements AgentWorkspaceRepository {}

class _Bridge extends Mock implements RunWorkspaceBridge {}

/// The real dart:io client; a test binding would fake every reply as 400.
final class _LoopbackHttp extends HttpOverrides {}

const _combinators = {'oneOf', 'anyOf', 'allOf'};

// A Zod `z.union` of two argument objects, as MCP TypeScript servers emit it.
const _unionSchema = <String, Object?>{
  'type': 'object',
  'properties': {
    'query': {'type': 'string', 'description': 'Search text'},
  },
  'required': ['query'],
  'anyOf': [
    {
      'properties': {
        'page': {'type': 'integer'},
      },
      'required': ['page'],
    },
    {
      'properties': {
        'cursor': {'type': 'string'},
        'query': {'type': 'number'},
      },
      'required': ['cursor'],
    },
  ],
  r'$schema': 'http://json-schema.org/draft-07/schema#',
};

// No description or title, so the untrusted-metadata wrap leaves it intact.
const _cleanSchema = <String, Object?>{
  'type': 'object',
  'properties': {
    'id': {'type': 'string'},
    'mode': {
      'anyOf': [
        {'type': 'string'},
        {'type': 'integer'},
      ],
    },
  },
  'required': ['id'],
  'additionalProperties': false,
};

const _refSchema = <String, Object?>{
  r'$ref': '#/definitions/Args',
  'definitions': {
    'Args': {'type': 'object'},
  },
};

ToolSurfaceRequest _request(List<McpServer> servers) => ToolSurfaceRequest(
  kind: TurnKind.live,
  conversationId: 1,
  projectId: null,
  model: const UnifiedModel(
    id: 'anthropic/claude-haiku-5.5',
    name: 'Claude Haiku 5.5',
    provider: ApiProviderType.openRouter,
  ),
  modelProfile: const ModelCapabilityProfile(
    supportsTools: true,
    supportsServerWebSearch: false,
    supportsVision: false,
    replayKind: ProviderReplayKind.none,
    contextLength: 200000,
    cacheRoute: PromptCacheRoute.anthropicExplicit,
  ),
  privateChat: false,
  memoryEnabled: true,
  userProfileEnabled: true,
  grantedSshTargets: const [],
  activeSshTargetId: null,
  mcpServers: servers,
  connectorAccountsLinked: false,
  linkedConnectorServices: const {},
  platform: TargetPlatform.android,
);

/// A real Streamable HTTP MCP server on loopback that lists [tools].
Future<HttpServer> _fixtureServer(List<Map<String, Object?>> tools) async {
  final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  http.listen((request) async {
    final rpc =
        jsonDecode(await utf8.decoder.bind(request).join())
            as Map<String, dynamic>;
    final result = switch (rpc['method']) {
      'initialize' => {
        'protocolVersion': McpHttpClient.protocolVersion,
        'capabilities': <String, Object?>{},
        'serverInfo': {'name': 'Fixture', 'version': '1'},
      },
      'tools/list' => {'tools': tools},
      _ => null,
    };
    if (result == null) {
      request.response.statusCode = 202;
    } else {
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({'jsonrpc': '2.0', 'id': rpc['id'], 'result': result}),
      );
    }
    await request.response.close();
  });
  return http;
}

Future<ToolSurface> _discover(List<Map<String, Object?>> tools) async {
  final http = await _fixtureServer(tools);
  addTearDown(() => http.close(force: true));
  final server = McpServer(
    id: '1_1',
    name: 'Fixture',
    url: Uri.parse('http://127.0.0.1:${http.port}/mcp'),
    enabled: true,
    addedAt: DateTime.utc(2026),
  );
  final family = McpConnectorToolFamily(
    connectorDefinitions: const [],
    files: () => _Files(),
    runFiles: _RunFiles(),
    bridge: _Bridge(),
    listTools: (_) async {
      final client = McpHttpClient(server.url);
      try {
        return await client.listTools();
      } finally {
        await client.close();
      }
    },
  );
  return HttpOverrides.runWithHttpOverrides(
    () => RuntimeToolRegistry(
      schemas: const HermesToolSchemaCatalog(),
      families: [family],
    ).build(_request([server])),
    _LoopbackHttp(),
  );
}

/// What the user's exported support log keeps of the formatted lines.
List<String> Function() _captureExportedLog() {
  final printed = <String>[];
  final previous = debugPrint;
  debugPrint = (String? line, {int? wrapWidth}) {
    if (line != null) printed.add(line);
  };
  addTearDown(() => debugPrint = previous);
  return () => const LineSplitter().convert(
    AppLogger.projectSupportLogMetadata(printed.join('\n')),
  );
}

Map<String, Object?> _function(Map<String, Object?> body, String name) =>
    ((body['tools'] as List).cast<Map<String, Object?>>().singleWhere(
              (tool) => (tool['function'] as Map?)?['name'] == name,
            )['function']
            as Map)
        .cast<String, Object?>();

void main() {
  group('projectRemoteToolSchema', () {
    test('a oneOf of required sets becomes optional top-level fields', () {
      final projection = projectRemoteToolSchema(const {
        'type': 'object',
        'properties': {
          'url': {'type': 'string'},
          'urls': {
            'type': 'array',
            'items': {'type': 'string'},
          },
        },
        'oneOf': [
          {
            'required': ['url'],
          },
          {
            'required': ['urls'],
          },
        ],
      });
      expect(projection.fit, RemoteToolSchemaFit.projected);
      expect(projection.hasAlternatives, isTrue);
      expect(projection.parameters, {
        'type': 'object',
        'properties': {
          'url': {'type': 'string'},
          'urls': {
            'type': 'array',
            'items': {'type': 'string'},
          },
        },
      });
    });

    test('anyOf branch properties merge without overwriting', () {
      final projection = projectRemoteToolSchema(_unionSchema);
      expect(projection.fit, RemoteToolSchemaFit.projected);
      expect(projection.hasAlternatives, isTrue);
      expect(projection.parameters, {
        'type': 'object',
        'properties': {
          'query': {'type': 'string', 'description': 'Search text'},
          'page': {'type': 'integer'},
          'cursor': {'type': 'string'},
        },
        'required': ['query'],
        r'$schema': 'http://json-schema.org/draft-07/schema#',
      });
    });

    test('allOf branches merge and keep what every call requires', () {
      final projection = projectRemoteToolSchema(const {
        'allOf': [
          {
            'type': 'object',
            'properties': {
              'a': {'type': 'string'},
            },
            'required': ['a'],
          },
          {
            'properties': {
              'b': {'type': 'integer'},
            },
            'required': ['b'],
            'anyOf': [
              {
                'properties': {
                  'c': {'type': 'string'},
                },
                'required': ['c'],
              },
              {
                'required': ['b'],
              },
            ],
          },
        ],
      });
      expect(projection.fit, RemoteToolSchemaFit.projected);
      // The nested anyOf is an alternative, so `c` stays optional.
      expect(projection.hasAlternatives, isTrue);
      expect(projection.parameters, {
        'type': 'object',
        'properties': {
          'a': {'type': 'string'},
          'b': {'type': 'integer'},
          'c': {'type': 'string'},
        },
        'required': ['a', 'b'],
      });
    });

    test('a pure allOf adds no alternatives note', () {
      final projection = projectRemoteToolSchema(const {
        'type': 'object',
        'allOf': [
          {
            'properties': {
              'a': {'type': 'string'},
            },
            'required': ['a'],
          },
        ],
      });
      expect(projection.hasAlternatives, isFalse);
      expect(projection.parameters!['required'], ['a']);
    });

    test('combinators nested inside properties are untouched', () {
      final projection = projectRemoteToolSchema(_cleanSchema);
      expect(projection.fit, RemoteToolSchemaFit.unchanged);
      expect(projection.hasAlternatives, isFalse);
      expect(identical(projection.parameters, _cleanSchema), isTrue);

      final lifted = projectRemoteToolSchema({
        ..._cleanSchema,
        'oneOf': [
          {
            'required': ['mode'],
          },
          {
            'required': ['id'],
          },
        ],
      });
      expect(
        (lifted.parameters!['properties'] as Map)['mode'],
        (_cleanSchema['properties'] as Map)['mode'],
      );
      expect(lifted.parameters!['additionalProperties'], false);
      expect(lifted.parameters!.keys, isNot(contains('oneOf')));
    });

    test('a clean schema is returned as the same instance', () {
      for (final schema in <Map<String, Object?>>[
        const {},
        const {'type': 'object'},
        _cleanSchema,
      ]) {
        final projection = projectRemoteToolSchema(schema);
        expect(projection.fit, RemoteToolSchemaFit.unchanged);
        expect(identical(projection.parameters, schema), isTrue);
      }
    });

    test('a top-level not is dropped and the root stays an object', () {
      final projection = projectRemoteToolSchema(const {
        'type': 'object',
        'properties': {
          'a': {'type': 'string'},
        },
        'not': {
          'required': ['a', 'b'],
        },
      });
      expect(projection.fit, RemoteToolSchemaFit.projected);
      expect(projection.hasAlternatives, isFalse);
      expect(projection.parameters, {
        'type': 'object',
        'properties': {
          'a': {'type': 'string'},
        },
      });
    });

    test('a root that is not an object schema is rejected', () {
      for (final schema in <Map<String, Object?>>[
        _refSchema,
        const {'type': 'string'},
        const {
          'type': ['object', 'null'],
        },
        const {
          'type': 'object',
          'properties': ['a'],
          'anyOf': <Object?>[],
        },
      ]) {
        final projection = projectRemoteToolSchema(schema);
        expect(projection.fit, RemoteToolSchemaFit.rejected, reason: '$schema');
        expect(projection.parameters, isNull);
      }
    });
  });

  test(
    'an MCP tool with a top-level anyOf reaches an Anthropic request without one',
    () async {
      final lines = _captureExportedLog();
      final surface = await _discover([
        {
          'name': 'search',
          'description': 'Search records',
          'inputSchema': _unionSchema,
        },
        {'name': 'lookup', 'inputSchema': _cleanSchema},
      ]);
      final body = buildStreamRequest(
        modelId: 'anthropic/claude-haiku-5.5',
        messages: const [ChatMessage(role: 'user', content: 'Hi')],
        tools: [
          for (final schema in surface.functionSchemas)
            Map<String, dynamic>.from(schema),
        ],
        promptCache: const PromptCacheDirectives(
          explicitBreakpoints: true,
          trailingMessageBreakpoints: 1,
          ttl: PromptCacheTtl.oneHour,
        ),
      );
      final wire = jsonDecode(jsonEncode(body)) as Map<String, Object?>;
      final tools = (wire['tools'] as List).cast<Map<String, Object?>>();
      expect(tools, hasLength(2));
      for (final tool in tools) {
        final parameters = (tool['function'] as Map)['parameters'] as Map;
        expect(parameters['type'], 'object', reason: '${tool['function']}');
        expect(
          parameters.keys.toSet().intersection(_combinators),
          isEmpty,
          reason: '${tool['function']}',
        );
      }

      final search = _function(wire, 'mcp__fixture__search');
      final searchParameters = search['parameters'] as Map;
      expect((searchParameters['properties'] as Map).keys, [
        'query',
        'page',
        'cursor',
      ]);
      expect(searchParameters['required'], ['query']);
      final description = search['description'] as String;
      expect(description, endsWith('\n$remoteToolAlternativesNote'));
      expect('<untrusted_tool_result '.allMatches(description), hasLength(1));
      expect('</untrusted_tool_result>'.allMatches(description), hasLength(1));

      final lookup = _function(wire, 'mcp__fixture__lookup');
      expect(jsonEncode(lookup['parameters']), jsonEncode(_cleanSchema));
      expect(
        lookup['description'],
        isNot(contains(remoteToolAlternativesNote)),
      );

      final observed = lines()
          .where(
            (line) =>
                line.contains('event=${LogEvents.agentToolSetObserved.id} '),
          )
          .toList();
      expect(observed, hasLength(1), reason: lines().join('\n'));
      expect(observed.single, contains('phase=remote_schema_projection'));
      expect(observed.single, contains('projectedSchemaCount=1'));
      expect(observed.single, isNot(contains('search')));
    },
  );

  test(
    'an MCP tool whose root is not an object is withheld and logged',
    () async {
      final lines = _captureExportedLog();
      final surface = await _discover([
        {'name': 'by_ref', 'inputSchema': _refSchema},
        {'name': 'search', 'inputSchema': _unionSchema},
        {'name': 'lookup', 'inputSchema': _cleanSchema},
      ]);
      expect(surface.tools.map((tool) => tool.name), [
        'mcp__fixture__lookup',
        'mcp__fixture__search',
      ]);
      expect(surface.mcpNameMap.keys, isNot(contains('mcp__fixture__by_ref')));
      final rows = lines()
          .where(
            (line) => line.contains(
              'event=${LogEvents.agentMcpToolCallDegraded.id} ',
            ),
          )
          .toList();
      expect(rows, hasLength(1), reason: lines().join('\n'));
      expect(rows.single, contains('errorCode=mcp_protocol_error'));
      expect(rows.single, contains('reason=schema_root_unsupported'));
      expect(rows.single, contains('projectedSchemaCount=1'));
      expect(rows.single, contains('rejectedSchemaCount=1'));
      expect(rows.single, isNot(contains('by_ref')));
      expect(
        lines().where(
          (line) =>
              line.contains('event=${LogEvents.agentToolSetObserved.id} '),
        ),
        isEmpty,
      );
    },
  );
}
