// SPDX-License-Identifier: MIT
// Generates shipped schemas/bindings; catalogue generation is not tool execution.
import 'package:flutter/foundation.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/connectors/data/mcp_server_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/tools/runtime_tool_families.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/mcp/mcp_http_client.dart';

import 'research_evaluation_harness.dart';

class CatalogCondition {
  const CatalogCondition(
    this.id, {
    this.platform = TargetPlatform.linux,
    this.kind = TurnKind.live,
    this.tools = true,
    this.vision = false,
    this.serverSearch = false,
    this.provider = ApiProviderType.chatGpt,
    this.privateChat = false,
    this.memory = true,
    this.profile = true,
    this.project = false,
    this.ssh = false,
    this.mcp = false,
    this.connectors = const {},
    this.code = false,
    this.image = false,
    this.speech = false,
  });
  final String id;
  final TargetPlatform platform;
  final TurnKind kind;
  final bool tools,
      vision,
      serverSearch,
      privateChat,
      memory,
      profile,
      project,
      ssh,
      mcp,
      code,
      image,
      speech;
  final ApiProviderType provider;
  final Set<String> connectors;
}

/// Covers every declared axis and selected coupled branches, not the Cartesian
/// product of every account/device combination. MCP registration is synthetic.
Future<Map<String, Object?>> generateCapabilityMatrix(
  ResearchEvaluationHarness h, {
  List<AgentCapabilityDefinition>? connectorDefinitions,
}) async {
  const remoteTool = McpTool(
    name: 'fixture_public_metadata',
    description: 'Synthetic metadata catalogue registration.',
    inputSchema: {'type': 'object', 'properties': {}},
    readOnlyHint: true,
    destructiveHint: false,
  );
  final remote = McpServer(
    id: 'fixture-server',
    name: 'Synthetic fixture server',
    url: Uri.parse('https://example.org/mcp'),
    enabled: true,
    addedAt: DateTime.utc(2026),
    cachedTools: const [remoteTool],
  );
  final conditions = <CatalogCondition>[
    const CatalogCondition('baseline'),
    for (final platform in TargetPlatform.values)
      CatalogCondition(
        'platform-${platform.name}',
        platform: platform,
        code: true,
      ),
    for (final kind in TurnKind.values)
      CatalogCondition('turn-${kind.name}', kind: kind, code: true),
    const CatalogCondition('no-function-tools', tools: false),
    const CatalogCondition('vision', vision: true),
    const CatalogCondition('chatgpt-server-search', serverSearch: true),
    const CatalogCondition(
      'openrouter-server-search',
      provider: ApiProviderType.openRouter,
      serverSearch: true,
    ),
    const CatalogCondition('private', privateChat: true),
    const CatalogCondition('memory-off-profile-on', memory: false),
    const CatalogCondition('memory-on-profile-off', profile: false),
    const CatalogCondition(
      'memory-and-profile-off',
      memory: false,
      profile: false,
    ),
    const CatalogCondition('project-attached', project: true),
    const CatalogCondition('ssh-granted', ssh: true),
    const CatalogCondition('mcp-registered', mcp: true),
    for (final service in [
      'google_drive',
      'gmail',
      'google_calendar',
      'google_contacts',
    ])
      CatalogCondition('connector-$service', connectors: {service}),
    const CatalogCondition(
      'all-connector-services',
      connectors: {
        'google_drive',
        'gmail',
        'google_calendar',
        'google_contacts',
      },
    ),
    for (final code in [false, true])
      for (final image in [false, true])
        for (final speech in [false, true])
          CatalogCondition(
            'native-$code-$image-$speech',
            code: code,
            image: image,
            speech: speech,
          ),
    const CatalogCondition(
      'private-child',
      privateChat: true,
      kind: TurnKind.child,
      code: true,
    ),
    const CatalogCondition(
      'private-review',
      privateChat: true,
      kind: TurnKind.review,
      code: true,
    ),
    const CatalogCondition(
      'remote-child',
      kind: TurnKind.child,
      ssh: true,
      mcp: true,
      code: true,
    ),
    const CatalogCondition(
      'all-gates',
      vision: true,
      serverSearch: true,
      project: true,
      ssh: true,
      mcp: true,
      code: true,
      image: true,
      speech: true,
      connectors: {
        'google_drive',
        'gmail',
        'google_calendar',
        'google_contacts',
      },
    ),
  ];
  final installed = {
    for (final definition in h.kernel.definitions) definition.name: definition,
  };
  final rows = <Map<String, Object?>>[];
  for (final c in conditions) {
    final registry = RuntimeToolRegistry(
      schemas: const HermesToolSchemaCatalog(),
      families: buildRuntimeToolFamilies(
        files: () => h.files,
        runFiles: AgentWorkspaceRepository(h.db),
        connectorDefinitions: connectorDefinitions ?? h.kernel.definitions,
        listMcpTools: (_) async => const [remoteTool],
        codeAvailable: c.code,
        imageAvailable: () => c.image,
        speechAvailable: () => c.speech,
      ),
      files: () => h.files,
    );
    final model = UnifiedModel(
      id: 'catalog-only',
      name: 'Catalogue only',
      provider: c.provider,
      supportsTools: c.tools,
      supportsVision: c.vision,
    );
    final profile = ModelCapabilityProfile(
      supportsTools: c.tools,
      supportsVision: c.vision,
      supportsServerWebSearch: c.serverSearch,
      replayKind: ProviderReplayKind.none,
      contextLength: 128000,
      cacheRoute: PromptCacheRoute.none,
    );
    ToolSurfaceRequest request(
      TurnKind kind, {
      FrozenToolSurfaceManifest? parent,
    }) => ToolSurfaceRequest(
      kind: kind,
      conversationId: 1,
      projectId: c.project ? 1 : null,
      model: model,
      modelProfile: profile,
      privateChat: c.privateChat,
      memoryEnabled: c.memory,
      userProfileEnabled: c.profile,
      grantedSshTargets: c.ssh
          ? const [
              SshTargetSummary('fixture-target', 'Synthetic granted computer'),
            ]
          : const [],
      mcpServers: c.mcp ? [remote] : const [],
      connectorAccountsLinked: c.connectors.isNotEmpty,
      linkedConnectorServices: c.connectors,
      platform: c.platform,
      parentManifest: parent,
    );
    final parent = c.kind == TurnKind.child || c.kind == TurnKind.review
        ? await registry.build(request(TurnKind.live))
        : null;
    final surface = await registry.build(
      request(c.kind, parent: parent?.toManifest()),
    );
    rows.add({
      'condition_id': c.id,
      'condition': {
        'platform': c.platform.name,
        'turn_kind': c.kind.name,
        'model_tools': c.tools,
        'model_vision': c.vision,
        'model_server_search': c.serverSearch,
        'model_provider': c.provider.name,
        'private_chat': c.privateChat,
        'memory_enabled': c.memory,
        'profile_enabled': c.profile,
        'project_attached': c.project,
        'ssh_granted': c.ssh,
        'mcp_registered': c.mcp,
        'connector_services': c.connectors.toList(),
        'code_available': c.code,
        'image_available': c.image,
        'speech_available': c.speech,
      },
      'server_tools': surface.serverTools
          .map((t) => t.toOpenRouterJson())
          .toList(),
      'function_tools': [
        for (final tool in surface.tools)
          {
            'name': tool.name,
            'family': tool.familyId,
            'schema': tool.functionSchema,
            'kernel_names': tool.kernelNames.toList(),
            'harness_wiring': tool.kernelNames.every(installed.containsKey)
                ? 'actual_executor'
                : 'harness_not_wired',
            'kernel_metadata': [
              for (final name in tool.kernelNames)
                {
                  'name': name,
                  'definition_available': installed.containsKey(name),
                  if (installed[name] case final definition?)
                    'permissions': definition.requiredPermissionCategories
                        .map((p) => p.jsonName)
                        .toList(),
                  if (installed[name] case final definition?)
                    'purity': definition.purity.name,
                },
            ],
            'autonomy_seed_decisions': {
              for (final autonomy in AgentAutonomyMode.values)
                autonomy.jsonName: [
                  for (final name in tool.kernelNames)
                    {
                      'kernel_name': name,
                      'seed': installed[name] == null
                          ? 'metadata_not_wired'
                          : installed[name]!.requiredPermissionCategories.every(
                              agentAutonomyGrants[autonomy]!.contains,
                            )
                          ? 'allow'
                          : 'ask_first',
                    },
                ],
            },
          },
      ],
    });
  }
  return {
    'coverage_kind':
        'generated_axis_and_targeted_interactions_not_execution_not_cartesian',
    'condition_count': rows.length,
    'conditions': rows,
    'metadata_gaps': [
      if (connectorDefinitions == null)
        'Connected-account connector definitions need production account composition; baseline kernel is not a complete connector catalogue.',
    ],
    'mcp_registration': 'synthetic_schema_only_no_remote_transport',
    'permission_decisions':
        'autonomy_seed_only; actual kernel also enforces tier, privacy, URL, account and runtime state',
  };
}
