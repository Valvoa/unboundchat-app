// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

enum McpCapabilityAction { listServers, listTools, call }

/// Agent-facing remote tools. Every request rechecks the selected server.
final class AgentMcpCapability implements AgentCapabilityExecutor {
  const AgentMcpCapability(
    this.action,
    this.repository,
    this.permissionService,
  );

  final McpCapabilityAction action;
  final McpServerRepository repository;
  final AgentPermissionService permissionService;

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: switch (action) {
      McpCapabilityAction.listServers => 'agent_mcp_list_servers',
      McpCapabilityAction.listTools => 'agent_mcp_list_tools',
      McpCapabilityAction.call => 'agent_mcp_call',
    },
    description: switch (action) {
      McpCapabilityAction.listServers =>
        'List enabled remote MCP servers saved on this device.',
      McpCapabilityAction.listTools =>
        'List available tools on one remote MCP server. Read annotations before calling.',
      McpCapabilityAction.call =>
        'Call a named tool on one saved MCP server. The arguments leave this device.',
    },
    parameters: {
      'type': 'object',
      'properties': switch (action) {
        McpCapabilityAction.listServers => <String, dynamic>{},
        McpCapabilityAction.listTools => <String, dynamic>{
          'server_id': {'type': 'string'},
          'query': {'type': 'string'},
        },
        McpCapabilityAction.call => <String, dynamic>{
          'server_id': {'type': 'string'},
          'tool': {'type': 'string'},
          'arguments': {'type': 'object'},
        },
      },
      'required': switch (action) {
        McpCapabilityAction.listServers => <String>[],
        McpCapabilityAction.listTools => <String>['server_id'],
        McpCapabilityAction.call => <String>['server_id', 'tool', 'arguments'],
      },
      'additionalProperties': false,
    },
    requiredPermissionCategory: action == McpCapabilityAction.call
        ? AgentPermissionCategory.mcpToolCall
        : AgentPermissionCategory.connectorMetadataRead,
    purity: action == McpCapabilityAction.call
        ? AgentCapabilityPurity.sideEffecting
        : AgentCapabilityPurity.pureRead,
    costClass: action == McpCapabilityAction.listServers
        ? AgentCapabilityCostClass.cheap
        : AgentCapabilityCostClass.expensive,
    egress: action == McpCapabilityAction.call
        ? const [
            AgentEgressField(
              argument: 'arguments',
              kind: AgentEgressKind.requestBody,
            ),
          ]
        : const [],
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    try {
      if (action == McpCapabilityAction.listServers) {
        final servers = await repository.listServers();
        return AgentCapabilityResult.ok({
          'servers': [
            for (final server in servers)
              if (server.enabled)
                {
                  'id': server.id,
                  'name': server.name,
                  'host': server.url.host,
                  'tool_count': server.toolCountCached,
                },
          ],
        });
      }
      final serverId = call.arguments['server_id'];
      if (serverId is! String || serverId.isEmpty) {
        return AgentCapabilityResult.failure('MCP server ID is required.');
      }
      final server = await repository.getServer(serverId);
      if (server == null || !server.enabled) {
        return AgentCapabilityResult.failure('MCP server is not enabled.');
      }
      if (action == McpCapabilityAction.listTools) {
        final query = call.arguments['query']?.toString().toLowerCase().trim();
        final tools = await repository.listTools(
          serverId,
          isCancelled: call.isCancelled,
          cancellationSignal: call.cancellationSignal,
        );
        return AgentCapabilityResult.ok({
          'tools': [
            for (final tool in tools)
              if (query == null ||
                  query.isEmpty ||
                  tool.name.toLowerCase().contains(query) ||
                  tool.description.toLowerCase().contains(query))
                {
                  'name': tool.name,
                  'description': _boundedText(tool.description, 400),
                  'input_schema': _boundedUtf8(
                    jsonEncode(tool.inputSchema),
                    4096,
                  ),
                  'annotations': {
                    'readOnlyHint': tool.readOnlyHint,
                    'destructiveHint': tool.destructiveHint,
                  },
                },
          ],
        });
      }
      final tool = call.arguments['tool'];
      final arguments = call.arguments['arguments'];
      if (tool is! String ||
          tool.isEmpty ||
          arguments is! Map<String, dynamic>) {
        return AgentCapabilityResult.failure(
          'MCP tool and arguments are required.',
        );
      }
      if (!await permissionService.claimMcpCallApproval(
        run: call.run,
        capability: definition,
        arguments: call.arguments,
      )) {
        return AgentCapabilityResult.failure(
          'This MCP call needs a fresh approval.',
        );
      }
      final result = await repository.callTool(
        serverId,
        tool,
        arguments,
        isCancelled: call.isCancelled,
        cancellationSignal: call.cancellationSignal,
      );
      final textParts = <String>[];
      final links = <Map<String, String>>[];
      final images = <AgentCapabilityImageAttachment>[];
      final content = result['content'];
      if (content is List) {
        for (final part in content) {
          if (part is! Map) continue;
          if (part['type'] == 'text' && part['text'] is String) {
            textParts.add(part['text'] as String);
          } else if (part['type'] == 'image' &&
              part['data'] is String &&
              part['mimeType'] is String) {
            images.add(
              AgentCapabilityImageAttachment(
                base64Data: part['data'] as String,
                mimeType: part['mimeType'] as String,
                fileName: 'mcp-image-${images.length + 1}',
              ),
            );
          } else if (part['type'] == 'resource_link' &&
              part['uri'] is String &&
              part['name'] is String) {
            links.add({
              'uri': part['uri'] as String,
              'name': part['name'] as String,
            });
          }
        }
      }
      return AgentCapabilityResult.ok({
        'text': _boundedText(textParts.join('\n'), 16000),
        'resource_links': links,
        if (result['structuredContent'] != null)
          'structuredContent': result['structuredContent'],
      }, imageAttachments: images);
    } on McpException catch (error) {
      AppLogger.instance.event(
        error.outcomeUnknown
            ? LogEvents.agentMcpToolCallTimedOut
            : LogEvents.agentMcpToolCallDegraded,
        fields: {'errorCode': LogValue.errorCode(error.code)},
      );
      return AgentCapabilityResult(
        data: {
          'error_code': error.code,
          'hint': error.hint,
          if (error.outcomeUnknown) 'outcome_unknown': true,
        },
        error: error.hint,
      );
    }
  }

  String _boundedText(String value, int max) =>
      value.length <= max ? value : '${value.substring(0, max)}…';

  String _boundedUtf8(String value, int maxBytes) {
    final bytes = utf8.encode(value);
    if (bytes.length <= maxBytes) return value;
    var end = maxBytes - 3; // Leave room for the ellipsis.
    while (end > 0 && (bytes[end] & 0xc0) == 0x80) {
      end--;
    }
    return '${utf8.decode(bytes.sublist(0, end))}…';
  }
}
