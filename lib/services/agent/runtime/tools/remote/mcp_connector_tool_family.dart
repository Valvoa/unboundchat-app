// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import '../../../../../core/async/bounded.dart';
import '../../../../../core/errors/exceptions.dart';
import '../../../../../features/agent/data/repositories/agent_workspace_repository.dart';
import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../../features/connectors/domain/google_connector_scope_registry.dart';
import '../../../../../features/connectors/domain/models/connector_models.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../../../logging/app_logger.dart';
import '../../../../logging/log_events.dart';
import '../../../../logging/log_fields.dart';
import '../../../../../services/mcp/mcp_http_client.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';
import '../files/run_workspace_bridge.dart';
import '../tool_registry_impl.dart' show assignMcpNames;
import 'remote_tool_schema.dart';
import 'remote_tool_search.dart';
import '../untrusted_result.dart';

const _connectorKernels = <String, String>{
  'mcp__google_drive__search': 'agent_connector_search_drive_metadata',
  'mcp__google_drive__fetch_content': 'agent_connector_fetch_content',
  'mcp__google_drive__import': 'agent_connector_import_drive_file_to_workspace',
  'mcp__google_drive__import_to_project':
      'agent_connector_import_drive_file_to_project',
  'mcp__google_drive__draft_upload': 'agent_connector_draft_drive_upload',
  'mcp__google_drive__execute_upload': 'agent_connector_execute_drive_upload',
  'mcp__google_drive__draft_share': 'agent_connector_draft_drive_share',
  'mcp__google_drive__execute_share': 'agent_connector_execute_drive_share',
  'mcp__google_drive__draft_move': 'agent_connector_draft_drive_move',
  'mcp__google_drive__execute_move': 'agent_connector_execute_drive_move',
  'mcp__google_drive__draft_delete': 'agent_connector_draft_drive_delete',
  'mcp__google_drive__execute_delete': 'agent_connector_execute_drive_delete',
  'mcp__gmail__list_inbox': 'agent_connector_list_gmail_inbox',
  'mcp__gmail__search': 'agent_connector_search_gmail',
  'mcp__gmail__draft_draft_create': 'agent_connector_draft_gmail_draft_create',
  'mcp__gmail__execute_draft_create':
      'agent_connector_execute_gmail_draft_create',
  'mcp__gmail__draft_send': 'agent_connector_draft_gmail_send',
  'mcp__gmail__execute_send': 'agent_connector_execute_gmail_send',
  'mcp__gmail__create_local_draft': 'agent_workspace_create_email_draft',
  'mcp__gmail__follow_up_suggestions':
      'agent_workspace_create_email_follow_up_suggestions',
  'mcp__google_contacts__resolve_recipients':
      'agent_connector_resolve_recipients',
  'mcp__google_calendar__list_events': 'agent_connector_list_calendar_events',
  'mcp__google_calendar__find_availability':
      'agent_connector_find_calendar_availability',
  'mcp__google_calendar__draft_event_create':
      'agent_connector_draft_calendar_event_create',
  'mcp__google_calendar__execute_event_create':
      'agent_connector_execute_calendar_event_create',
  'mcp__google_calendar__draft_event_update':
      'agent_connector_draft_calendar_event_update',
  'mcp__google_calendar__execute_event_update':
      'agent_connector_execute_calendar_event_update',
  'mcp__google_calendar__draft_event_delete':
      'agent_connector_draft_calendar_event_delete',
  'mcp__google_calendar__execute_event_delete':
      'agent_connector_execute_calendar_event_delete',
  'mcp__google_calendar__create_local_draft':
      'agent_workspace_create_calendar_event_draft',
  'mcp__google_calendar__agenda_summary':
      'agent_workspace_create_agenda_summary',
};

// Only descriptive schema metadata is transformed. Field names, enum/const
// values, types and required fields retain their actual API meaning.
String _remoteMetadata(String text, String service, String tool) =>
    wrapUntrustedToolResult(
      'mcp_metadata',
      'Remote service: $service\nRemote tool: $tool\nDescription: $text',
    );

Object? _remoteSchema(Object? value, String service, String tool) {
  if (value is List) {
    return [for (final item in value) _remoteSchema(item, service, tool)];
  }
  if (value is! Map) return value;
  return <String, Object?>{
    for (final entry in value.entries)
      entry.key as String:
          {'description', 'title', r'$comment'}.contains(entry.key) &&
              entry.value is String
          ? _remoteMetadata(entry.value as String, service, tool)
          : {'enum', 'const', 'default', 'examples'}.contains(entry.key)
          ? entry.value
          : _remoteSchema(entry.value, service, tool),
  };
}

typedef _FittedTool = (McpTool, RemoteToolSchemaProjection);

/// Selects connector services that have a connected account and granted scope.
Set<String> linkedConnectorServicesForAccounts(
  Iterable<ConnectorAccountSummary> accounts,
) {
  final services = <String>{};
  for (final account in accounts) {
    if (account.status != ConnectorAccountStatus.connected) continue;
    final scopes = account.grantedScopes.toSet();
    for (final group in googleConnectorScopeRegistry) {
      if (group.product.storageValue != account.provider.storageValue ||
          !group.requiredScopes.every(scopes.contains)) {
        continue;
      }
      services.add(switch (group.product) {
        GoogleConnectorProduct.drive => 'google_drive',
        GoogleConnectorProduct.gmail => 'gmail',
        GoogleConnectorProduct.calendar => 'google_calendar',
        GoogleConnectorProduct.contacts => 'google_contacts',
      });
    }
  }
  return services;
}

/// Freezes remote MCP and linked connector tools into one tool catalogue.
class McpConnectorToolFamily implements RuntimeToolFamily {
  McpConnectorToolFamily({
    required this.connectorDefinitions,
    required this.files,
    required this.runFiles,
    required this.bridge,
    required this.listTools,
    this.listToolsWithCancellation,
    this.discoveryBudget = const Duration(seconds: 20),
    this.discoveryConcurrency = 4,
  });

  final List<AgentCapabilityDefinition> connectorDefinitions;
  final WorkspaceFileStore Function() files;
  final AgentWorkspaceRepository runFiles;
  final RunWorkspaceBridge bridge;
  final Future<List<McpTool>> Function(String serverId) listTools;
  final Future<List<McpTool>> Function(
    String serverId, {
    Future<void>? cancellationSignal,
  })?
  listToolsWithCancellation;
  final Duration discoveryBudget;
  final int discoveryConcurrency;

  final Expando<Map<String, Map<String, String>>> _nameMaps = Expando();

  /// Returns the exact catalogue built for this request, even across chats.
  Map<String, Map<String, String>> nameMapFor(ToolSurfaceRequest request) =>
      _nameMaps[request] ?? const {};

  @override
  String get familyId => 'remote_mcp';

  @override
  Map<String, ToolAdapter> get adapters => {
    'remote_mcp': McpConnectorToolAdapter(
      files: files,
      runFiles: runFiles,
      bridge: bridge,
    ),
  };

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async {
    final servers = request.mcpServers
        .where((server) => server.enabled)
        .toList();
    final discovered = {
      for (final server in servers) server.id: server.cachedTools,
    };
    final cancelled = Completer<void>();
    var next = 0;
    final discoveryClock = Stopwatch()..start();
    final deadline = Timer(discoveryBudget, () {
      if (!cancelled.isCompleted) cancelled.complete();
    });
    Future<void> discover() async {
      while (!cancelled.isCompleted &&
          discoveryClock.elapsed < discoveryBudget &&
          next < servers.length) {
        final server = servers[next++];
        List<McpTool> tools;
        try {
          // A failed discovery keeps the cached catalogue, so it is degraded;
          // only this boundary's own deadline is reported as a timeout.
          tools = await bounded(
            Future.any([
              listToolsWithCancellation?.call(
                    server.id,
                    cancellationSignal: cancelled.future,
                  ) ??
                  listTools(server.id),
              cancelled.future.then((_) => server.cachedTools),
            ]),
            within: discoveryBudget,
            onTimeout: LogEvents.agentMcpToolCallTimedOut,
            onFailure: LogEvents.agentMcpToolCallDegraded,
            onDegraded: LogEvents.agentMcpToolCallDegraded,
          );
          // log-hygiene: ignore bounded reports every discovery failure; the cached catalogue stays in use.
        } on Object {
          tools = server.cachedTools;
        }
        if (!cancelled.isCompleted) discovered[server.id] = tools;
      }
    }

    final workers = [
      for (
        var worker = 0;
        worker < discoveryConcurrency.clamp(1, 4) && worker < servers.length;
        worker++
      )
        discover(),
    ];
    try {
      await boundedOr(
        Future.wait(workers),
        fallback: const <void>[],
        within: discoveryBudget,
        onFailure: LogEvents.agentMcpToolCallTimedOut,
      );
    } finally {
      deadline.cancel();
      if (!cancelled.isCompleted) cancelled.complete();
      await Future.wait(workers);
    }
    // One third-party schema the strictest upstream refuses fails every turn,
    // so each is fitted before it can take a name or reach the wire.
    final fitted = <String, List<_FittedTool>>{};
    var projectedSchemas = 0;
    var rejectedSchemas = 0;
    for (final server in request.mcpServers) {
      if (!server.enabled) continue;
      for (final tool in discovered[server.id] ?? const <McpTool>[]) {
        final projection = projectRemoteToolSchema(tool.inputSchema);
        if (projection.fit == RemoteToolSchemaFit.rejected) {
          rejectedSchemas++;
          continue;
        }
        if (projection.fit == RemoteToolSchemaFit.projected) {
          projectedSchemas++;
        }
        (fitted[server.id] ??= []).add((tool, projection));
      }
    }
    if (rejectedSchemas > 0) {
      AppLogger.instance.event(
        LogEvents.agentMcpToolCallDegraded,
        fields: {
          'errorCode': LogValue.errorCode(AppErrorCode.mcpProtocolError),
          'reason': LogValue.token('schema_root_unsupported'),
          'projectedSchemaCount': LogValue.count(projectedSchemas),
          'rejectedSchemaCount': LogValue.count(rejectedSchemas),
        },
      );
    } else if (projectedSchemas > 0) {
      AppLogger.instance.event(
        LogEvents.agentToolSetObserved,
        fields: {
          'phase': LogValue.token('remote_schema_projection'),
          'projectedSchemaCount': LogValue.count(projectedSchemas),
        },
      );
    }
    final names = assignMcpNames([
      for (final server in request.mcpServers)
        if (server.enabled)
          for (final (tool, _) in fitted[server.id] ?? const <_FittedTool>[])
            (serverId: server.id, server: server.name, tool: tool.name),
    ]);
    final connectorNames = _connectorKernels.keys
        .where(
          (name) =>
              request.linkedConnectorServices.contains(name.split('__')[1]),
        )
        .toSet();
    final reserved = {...connectorNames};
    final assigned = <String, String>{};
    for (final entry
        in names.entries.toList()..sort((a, b) => a.key.compareTo(b.key))) {
      final base = entry.value;
      var name = base;
      for (var number = 2; reserved.contains(name); number++) {
        final suffix = '_$number';
        name =
            '${base.substring(0, (64 - suffix.length).clamp(0, base.length))}$suffix';
      }
      reserved.add(name);
      assigned[entry.key] = name;
    }
    final definitions = {
      for (final definition in connectorDefinitions)
        definition.name: definition,
    };
    final output = <RuntimeToolSpec>[];
    final nameMap = <String, Map<String, String>>{};
    for (final server in request.mcpServers) {
      if (!server.enabled) continue;
      for (final (tool, projection)
          in fitted[server.id] ?? const <_FittedTool>[]) {
        final name = assigned['${server.id}:${tool.name}']!;
        final description = _remoteMetadata(
          tool.description,
          server.name,
          tool.name,
        );
        final schema = <String, Object?>{
          'type': 'function',
          'function': {
            'name': name,
            // The note is ours, so it stays outside the untrusted wrapper.
            'description': projection.hasAlternatives
                ? '$description\n$remoteToolAlternativesNote'
                : description,
            'parameters': _remoteSchema(
              projection.parameters,
              server.name,
              tool.name,
            ),
          },
        };
        nameMap[name] = {
          'serverId': server.id,
          'tool': tool.name,
          'schema': jsonEncode(schema),
          'readOnly': tool.readOnlyHint.toString(),
        };
        output.add(_spec(name, schema, readOnly: tool.readOnlyHint));
      }
    }
    if (connectorNames.isNotEmpty) {
      for (final entry in _connectorKernels.entries) {
        if (!connectorNames.contains(entry.key)) continue;
        final definition = definitions[entry.value];
        if (definition == null) continue;
        final params = Map<String, Object?>.from(definition.parameters);
        final properties = Map<String, Object?>.from(
          params['properties'] as Map,
        );
        if (properties.containsKey('file_id')) {
          properties.remove('file_id');
          properties['path'] = {
            'type': 'string',
            'description': 'Existing file path under /chat.',
          };
          final required =
              (params['required'] as List?)?.cast<String>().toList() ?? [];
          params['required'] = [
            for (final key in required) key == 'file_id' ? 'path' : key,
          ];
          params['properties'] = properties;
        }
        final schema = <String, Object?>{
          'type': 'function',
          'function': {
            'name': entry.key,
            'description': definition.description,
            'parameters': params,
          },
        };
        nameMap[entry.key] = {
          'serverId': entry.key.split('__')[1],
          'tool': entry.key.split('__')[2],
          'kernelName': entry.value,
          'schema': jsonEncode(schema),
        };
        output.add(_spec(entry.key, schema, kernel: entry.value));
      }
    }
    _nameMaps[request] = nameMap;
    if (output.isNotEmpty) {
      final listedNames = nameMap.keys.toList()..sort();
      final listing = listedNames.join(', ');
      for (final name in ['tool_search', 'tool_describe', 'tool_call']) {
        output.add(
          RuntimeToolSpec(
            name: name,
            functionSchema: _bridgeSchema(
              name,
              nameMap.length,
              listing.length <= 16000
                  ? listing
                  : '${listedNames.take(50).join(', ')}; search for more by service and action',
            ),
            binding: const KernelAdapterBinding('remote_mcp'),
            parallelClass: name == 'tool_call'
                ? ToolParallelClass.barrier
                : ToolParallelClass.parallelSafe,
            effectClass: name == 'tool_call'
                ? ToolEffectClass.external
                : ToolEffectClass.readOnly,
            kernelNames: {
              'agent_mcp_call',
              for (final kernel
                  in nameMap.values
                      .map((entry) => entry['kernelName'])
                      .whereType<String>())
                kernel,
            },
            familyId: familyId,
            untrustedOutput: true,
          ),
        );
      }
    }
    return output;
  }

  RuntimeToolSpec _spec(
    String name,
    Map<String, Object?> schema, {
    String? kernel,
    bool readOnly = false,
  }) => RuntimeToolSpec(
    name: name,
    functionSchema: schema,
    binding: const KernelAdapterBinding('remote_mcp'),
    parallelClass: readOnly
        ? ToolParallelClass.parallelSafe
        : ToolParallelClass.barrier,
    effectClass: readOnly ? ToolEffectClass.readOnly : ToolEffectClass.external,
    kernelNames: {kernel ?? 'agent_mcp_call'},
    familyId: familyId,
    untrustedOutput: true,
    resultSpillChars: 50000,
  );
}

Map<String, Object?> _bridgeSchema(String name, int count, String listing) => {
  'type': 'function',
  'function': {
    'name': name,
    'description': switch (name) {
      'tool_search' =>
        'Search $count remote and connector tools by service and action. '
            'These tools are available now: $listing. '
            'Use tool_describe for the full schema before tool_call.',
      'tool_describe' =>
        'Load full schemas for exact tool names returned by tool_search.',
      _ => 'Call remote tools by exact name after loading their schemas.',
    },
    'parameters': {
      'type': 'object',
      'properties': switch (name) {
        'tool_search' => {
          'queries': {
            'type': 'array',
            'items': {'type': 'string'},
          },
          'limit': {'type': 'integer', 'minimum': 1, 'maximum': 25},
        },
        'tool_describe' => {
          'names': {
            'type': 'array',
            'items': {'type': 'string'},
          },
        },
        _ => {
          'calls': {
            'type': 'array',
            'items': {
              'type': 'object',
              'properties': {
                'name': {'type': 'string'},
                'arguments': {'type': 'object'},
              },
              'required': ['name', 'arguments'],
            },
          },
        },
      },
      'required': [
        switch (name) {
          'tool_search' => 'queries',
          'tool_describe' => 'names',
          _ => 'calls',
        },
      ],
    },
  },
};

/// Sends MCP and connector calls through their existing permission checks.
class McpConnectorToolAdapter implements ToolAdapter {
  const McpConnectorToolAdapter({
    required this.files,
    required this.runFiles,
    required this.bridge,
  });

  final WorkspaceFileStore Function() files;
  final AgentWorkspaceRepository runFiles;
  final RunWorkspaceBridge bridge;

  @override
  String get adapterId => 'remote_mcp';

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) {
    final entry = ctx.turn.surface.mcpNameMap[ctx.toolName];
    if (entry == null) return null;
    if (entry['kernelName'] case final kernel?) {
      if (ctx.arguments.containsKey('path')) return null;
      return [PlannedKernelInvocation(kernel, ctx.arguments)];
    }
    return [
      PlannedKernelInvocation('agent_mcp_call', {
        'server_id': entry['serverId'],
        'tool': entry['tool'],
        'arguments': ctx.arguments,
      }),
    ];
  }

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    switch (ctx.toolName) {
      case 'tool_search':
        return _search(ctx);
      case 'tool_describe':
        return _describe(ctx);
      case 'tool_call':
        return _call(ctx);
      default:
        return _dispatch(ctx, ctx.toolName, ctx.arguments);
    }
  }

  ToolExecutionOutcome _search(ToolInvocationContext ctx) {
    final queries = ctx.arguments['queries'];
    if (queries is! List) {
      return ToolExecutionOutcome.error('queries must be a list.');
    }
    final limit = (ctx.arguments['limit'] as int? ?? 5).clamp(1, 25);
    final catalog = ctx.turn.surface.mcpNameMap;
    final groups = <String, Object?>{};
    for (final query in queries.whereType<String>()) {
      groups[query] = [
        for (final name in searchRemoteTools(catalog, query, limit: limit))
          {
            'name': name,
            'source': _provenance(catalog[name]!),
            'description':
                (jsonDecode(catalog[name]!['schema']!)
                    as Map)['function']['description'],
          },
      ];
    }
    return ToolExecutionOutcome(
      content: jsonEncode({'results': groups}),
      outcome: SessionToolOutcome.ok,
      effect: SessionEffect.none,
    );
  }

  ToolExecutionOutcome _describe(ToolInvocationContext ctx) {
    final names = ctx.arguments['names'];
    if (names is! List) {
      return ToolExecutionOutcome.error('names must be a list.');
    }
    final catalog = ctx.turn.surface.mcpNameMap;
    return ToolExecutionOutcome(
      content: jsonEncode({
        'tools': [
          for (final name in names.whereType<String>())
            if (catalog[name] case final entry?)
              {
                ...(jsonDecode(entry['schema']!) as Map<String, dynamic>),
                'source': _provenance(entry),
              },
        ],
        'not_found': [
          for (final name in names.whereType<String>())
            if (!catalog.containsKey(name)) name,
        ],
      }),
      outcome: SessionToolOutcome.ok,
      effect: SessionEffect.none,
    );
  }

  Future<ToolExecutionOutcome> _call(ToolInvocationContext ctx) async {
    final calls = ctx.arguments['calls'];
    if (calls is! List || calls.isEmpty) {
      return ToolExecutionOutcome.error('calls must be a non-empty list.');
    }
    if (calls.length > 1 &&
        calls.any(
          (call) =>
              call is! Map ||
              ctx.turn.surface.mcpNameMap[call['name']]?['kernelName'] == null,
        )) {
      return ToolExecutionOutcome.error('Only connector tools may be batched.');
    }
    final results = <Object?>[];
    final images = <SessionImagePart>[];
    for (final call in calls) {
      if (call is! Map ||
          call['name'] is! String ||
          call['arguments'] is! Map) {
        return ToolExecutionOutcome.error('Invalid deferred call.');
      }
      final name = call['name'] as String;
      if (!ctx.turn.surface.mcpNameMap.containsKey(name)) {
        return ToolExecutionOutcome.error('Deferred tool is unavailable.');
      }
      final outcome = await _dispatch(
        ctx,
        name,
        Map<String, Object?>.from(call['arguments'] as Map),
      );
      images.addAll(outcome.images);
      results.add({
        'name': name,
        'source': _provenance(ctx.turn.surface.mcpNameMap[name]!),
        'result': jsonDecode(outcome.content),
      });
      if (outcome.outcome != SessionToolOutcome.ok) {
        return ToolExecutionOutcome(
          content: jsonEncode({'results': results}),
          images: images,
          outcome: outcome.outcome,
          effect: outcome.effect,
        );
      }
    }
    return ToolExecutionOutcome(
      content: jsonEncode({'results': results}),
      images: images,
      outcome: SessionToolOutcome.ok,
      effect: SessionEffect.executed,
    );
  }

  Map<String, Object?> _provenance(Map<String, String> entry) => {
    'kind': entry['kernelName'] == null ? 'mcp_server' : 'app_connector',
    'service_id': entry['serverId'],
    'tool': entry['tool'],
  };

  Future<ToolExecutionOutcome> _dispatch(
    ToolInvocationContext ctx,
    String name,
    Map<String, Object?> arguments,
  ) async {
    final entry = ctx.turn.surface.mcpNameMap[name];
    if (entry == null) {
      return ToolExecutionOutcome.error('Remote tool is unavailable.');
    }
    final kernel = entry['kernelName'];
    if (kernel == null) {
      final result = await ctx.kernel.call('agent_mcp_call', {
        'server_id': entry['serverId'],
        'tool': entry['tool'],
        'arguments': arguments,
      });
      return _mcpOutcome(ctx, result);
    }
    final args = Map<String, Object?>.from(arguments);
    if (args['path'] case final String pathString) {
      final path = WorkspacePath.tryParse(pathString);
      if (path == null || path.mount != WorkspaceMount.chat) {
        return ToolExecutionOutcome.error(
          'Connector source must be a /chat file.',
        );
      }
      final id = await bridge.exportToRun(
        run: ctx.turn.run,
        scope: ctx.turn.workspace,
        path: path,
      );
      args.remove('path');
      final file = await runFiles.getFile(runId: ctx.turn.run.id, fileId: id);
      args['file_id'] = file?.syncId ?? id.toString();
    }
    final result = await ctx.kernel.call(kernel, args);
    return _connectorOutcome(ctx, kernel, result);
  }

  Future<ToolExecutionOutcome> _connectorOutcome(
    ToolInvocationContext ctx,
    String kernel,
    KernelInvocationResult result,
  ) async {
    if (kernel == 'agent_connector_import_drive_file_to_project' &&
        !result.result.hasError) {
      final fileName = result.result.data['file_name'];
      final path = fileName is String
          ? WorkspacePath.tryParse('/project/$fileName')
          : null;
      if (path != null) {
        return ToolExecutionOutcome.fromKernel(
          result,
          mapData: (data) => {...data, 'path': path.display},
        );
      }
    }
    if ((kernel == 'agent_connector_import_drive_file_to_workspace' ||
            kernel == 'agent_workspace_create_email_draft' ||
            kernel == 'agent_workspace_create_calendar_event_draft' ||
            kernel == 'agent_workspace_create_agenda_summary' ||
            kernel == 'agent_workspace_create_email_follow_up_suggestions') &&
        !result.result.hasError) {
      final fileId = result.result.data['file_id'];
      final runFilesList = await runFiles.getFiles(ctx.turn.run.id);
      final match = runFilesList
          .where(
            (file) => file.syncId == fileId || file.id.toString() == fileId,
          )
          .firstOrNull;
      if (match != null) {
        final imported = await bridge.importFromRun(
          run: ctx.turn.run,
          runFileIds: [match.id],
          scope: ctx.turn.workspace,
          targetDir: const WorkspacePath.root(WorkspaceMount.chat),
          actor: WorkspaceActor.agent,
        );
        if (imported.isNotEmpty) {
          return ToolExecutionOutcome.fromKernel(
            result,
            mapData: (data) => {...data, 'path': imported.single.path.display},
          );
        }
      }
      return ToolExecutionOutcome.error(
        'Imported file is unavailable in /chat.',
      );
    }
    return ToolExecutionOutcome.fromKernel(result);
  }

  Future<ToolExecutionOutcome> _mcpOutcome(
    ToolInvocationContext ctx,
    KernelInvocationResult result,
  ) async {
    final attachments = result.result.imageAttachments;
    if (attachments.isEmpty) return ToolExecutionOutcome.fromKernel(result);
    final images = <SessionImagePart>[];
    final safeId = ctx.toolCallId.replaceAll(RegExp('[^a-zA-Z0-9_-]'), '_');
    for (var index = 0; index < attachments.length; index++) {
      final attachment = attachments[index];
      final extension = switch (attachment.mimeType) {
        'image/png' => 'png',
        'image/jpeg' => 'jpg',
        'image/webp' => 'webp',
        'image/gif' => 'gif',
        _ => null,
      };
      if (extension == null) continue;
      final path = WorkspacePath.parse(
        '/chat/.images/$safeId-$index.$extension',
      );
      final entry = await files().writeBytes(
        ctx.turn.workspace,
        path,
        base64Decode(attachment.base64Data),
        mimeType: attachment.mimeType,
        actor: WorkspaceActor.agent,
        originRunId: ctx.turn.run.id,
      );
      images.add(
        SessionImagePart(
          file: WorkspaceFileRef(
            fileUuid: entry.fileUuid,
            path: entry.path,
            revision: entry.revision,
          ),
          mimeType: attachment.mimeType,
        ),
      );
    }
    return ToolExecutionOutcome.fromKernel(result, images: images);
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async {
    if (ctx.toolName == 'tool_call') {
      final calls = ctx.arguments['calls'] as List? ?? const [];
      final results = <Map<String, Object?>>[];
      // Legacy snapshots have no ordinal. Only a complete, matching history
      // proves their positions; a sparse legacy history is ambiguous even when
      // the kernel names differ (or the same connector is called repeatedly).
      final completeLegacyHistory =
          pausedInvocationIndex <= calls.length &&
          earlierInvocationResults.length == pausedInvocationIndex &&
          earlierInvocationResults.asMap().entries.every((entry) {
            final call = calls[entry.key];
            return !entry.value.containsKey('invocationIndex') &&
                call is Map &&
                entry.value['kernelName'] ==
                    ctx.turn.surface.mcpNameMap[call['name']]?['kernelName'];
          });
      var missing = 0;
      for (
        var index = 0;
        index < pausedInvocationIndex && index < calls.length;
        index++
      ) {
        final call = calls[index];
        if (call is! Map) continue;
        final entry = ctx.turn.surface.mcpNameMap[call['name']];
        final matches = earlierInvocationResults
            .where((snapshot) => snapshot['invocationIndex'] == index)
            .toList();
        final snapshot = completeLegacyHistory
            ? earlierInvocationResults[index]
            : entry != null &&
                  matches.length == 1 &&
                  matches.single['kernelName'] == entry['kernelName']
            ? matches.single
            : null;
        if (snapshot == null) missing++;
        results.add({
          'name': call['name'],
          if (entry != null) 'source': _provenance(entry),
          'result': snapshot == null
              ? {
                  'status': 'unknown_after_restart',
                  'error_type': 'earlier_result_not_retained',
                  'error':
                      'Earlier result was not retained in bounded restart '
                      'history. No replay was performed.',
                }
              : {
                  ...Map<String, Object?>.from(snapshot['data'] as Map),
                  if (snapshot['error'] != null) 'error': snapshot['error'],
                },
        });
      }
      if (missing > 0) {
        AppLogger.instance.event(
          LogEvents.agentOrchestratorRunDegraded,
          fields: {
            'phase': LogValue.token('connector_restart_history'),
            'recordCount': LogValue.count(missing),
            'errorCode': LogValue.errorCode(
              AppErrorCode.agentSessionBookkeepingTooLarge,
            ),
          },
        );
      }
      final pausedName =
          pausedInvocationIndex < calls.length &&
              calls[pausedInvocationIndex] is Map
          ? (calls[pausedInvocationIndex] as Map)['name']
          : null;
      final paused = pausedResult.kernelName == 'agent_mcp_call'
          ? await _mcpOutcome(ctx, pausedResult)
          : await _connectorOutcome(ctx, pausedResult.kernelName, pausedResult);
      results.add({
        'name': pausedName,
        if (ctx.turn.surface.mcpNameMap[pausedName] case final entry?)
          'source': _provenance(entry),
        'result': jsonDecode(paused.content),
      });
      return ToolExecutionOutcome(
        content: jsonEncode({
          'results': results,
          'partial_after_restart':
              missing > 0 || pausedInvocationIndex + 1 < calls.length,
          if (missing > 0) 'earlier_results_not_retained': missing,
          'remaining_calls_not_run': (calls.length - pausedInvocationIndex - 1)
              .clamp(0, calls.length),
        }),
        images: paused.images,
        outcome: missing > 0 && paused.outcome == SessionToolOutcome.ok
            ? SessionToolOutcome.unknown
            : paused.outcome,
        effect: missing > 0 ? SessionEffect.unknown : paused.effect,
      );
    }
    if (pausedResult.kernelName == 'agent_mcp_call') {
      return _mcpOutcome(ctx, pausedResult);
    }
    return _connectorOutcome(ctx, pausedResult.kernelName, pausedResult);
  }
}
