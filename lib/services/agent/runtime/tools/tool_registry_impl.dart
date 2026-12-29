// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../api/model_server_tools.dart';
import '../contracts/tool_surface.dart';
import 'kernel_direct_adapter.dart';
import 'native_tool_catalog.dart';
import 'native_tool_discovery_schemas.dart';
import 'remote/mcp_connector_tool_family.dart';

import 'runtime_tool_vocabulary.dart';

export 'runtime_tool_vocabulary.dart';

const _childBlocked = <String>{
  'delegate_task',
  'clarify',
  'memory',
  'send_notification',
  'reminder',
  'tasks',
  'cronjob',
};
const _curatorAllowed = <String>{
  'skills_list',
  'skill_view',
  'skill_manage',
  'read_file',
  'search_files',
};

ToolParallelClass runtimeParallelClass(
  String name, {
  bool mcpReadOnly = false,
}) {
  if (name == 'read_file' || name == 'pdf_read' || name == 'search_files') {
    return ToolParallelClass.pathScopedReader;
  }
  if (name == 'write_file' || name == 'patch') {
    return ToolParallelClass.pathScopedWriter;
  }
  if ({
        'web_extract',
        'session_search',
        'skill_view',
        'skills_list',
        'vision_analyze',
        'image_generate',
        'tool_search',
        'tool_describe',
      }.contains(name) ||
      (name.startsWith('mcp__') && mcpReadOnly)) {
    return ToolParallelClass.parallelSafe;
  }
  return ToolParallelClass.barrier;
}

/// Stable, OpenAI-safe name for one MCP tool. Collisions are assigned below.
String mcpToolName(String server, String tool) {
  String slug(String value) => value
      .toLowerCase()
      .replaceAll(RegExp('[^a-z0-9_]+'), '_')
      .replaceAll(RegExp('^_+|_+\$'), '');
  final serverSlug = slug(
    server,
  ).substring(0, slug(server).length.clamp(0, 20));
  final toolSlug = slug(tool);
  final prefix = 'mcp__${serverSlug}__';
  final full = '$prefix$toolSlug';
  if (full.length <= 64) return full;
  final hash = sha256.convert(utf8.encode(tool)).toString().substring(0, 4);
  return '$prefix${toolSlug.substring(0, 64 - prefix.length - 5)}_$hash';
}

Map<String, String> assignMcpNames(
  Iterable<({String serverId, String server, String tool})> entries,
) {
  final sorted = entries.toList()
    ..sort((a, b) {
      final first = a.serverId.compareTo(b.serverId);
      return first != 0 ? first : a.tool.compareTo(b.tool);
    });
  final used = <String>{};
  final result = <String, String>{};
  for (final entry in sorted) {
    final base = mcpToolName(entry.server, entry.tool);
    var name = base;
    for (var n = 2; used.contains(name); n++) {
      final suffix = '_$n';
      name =
          '${base.substring(0, (64 - suffix.length).clamp(0, base.length))}$suffix';
    }
    used.add(name);
    result['${entry.serverId}:${entry.tool}'] = name;
  }
  return result;
}

bool useMcpBridge(Iterable<Map<String, Object?>> schemas) =>
    jsonEncode(schemas.toList()).length > 16000;

/// Freezes the available Hermes-named tools in a stable order per session.
class RuntimeToolRegistry implements ToolRegistry {
  RuntimeToolRegistry({
    required this.schemas,
    required List<RuntimeToolFamily> families,
    this.files,
  }) : families = List.unmodifiable(families);

  final ToolSchemaCatalog schemas;
  final List<RuntimeToolFamily> families;
  final WorkspaceFileStore Function()? files;

  @override
  ToolAdapter? adapter(String adapterId) {
    if (adapterId.startsWith('missing:')) return MissingToolAdapter(adapterId);
    for (final family in families) {
      final found = family.adapters[adapterId];
      if (found != null) return found;
    }
    if (adapterId.startsWith('direct:')) {
      return KernelDirectAdapter(
        adapterId.substring('direct:'.length),
        files: files,
      );
    }
    return null;
  }

  @override
  Future<ToolSurface> build(ToolSurfaceRequest request) async {
    if (!request.modelProfile.supportsTools) return ToolSurface.empty;
    if (request.kind == TurnKind.review || request.kind == TurnKind.child) {
      final parent = request.parentManifest;
      if (parent == null) return ToolSurface.empty;
      final reviewWhitelist = request.kind == TurnKind.review
          ? (request.dispatchWhitelist ?? _curatorAllowed).intersection({
              ..._curatorAllowed,
              'memory',
            })
          : request.dispatchWhitelist;
      final inherited = restore(parent, dispatchWhitelist: reviewWhitelist);
      if (request.kind == TurnKind.review) return inherited;
      return ToolSurface(
        advertisementPolicy: inherited.advertisementPolicy,
        advertisedToolNames: inherited.advertisedToolNames
            .where((name) => !_childBlocked.contains(name))
            .toList(),
        tools: inherited.tools
            .where((tool) => !_childBlocked.contains(tool.name))
            .toList(),
        serverTools: inherited.serverTools,
        aliases: inherited.advertisementPolicy == ToolAdvertisementPolicy.eager
            ? inherited.aliases
            : {
                for (final entry in inherited.aliases.entries)
                  if (!_childBlocked.contains(entry.value))
                    entry.key: entry.value,
              },
        dispatchWhitelist: inherited.dispatchWhitelist,
        mcpNameMap: inherited.mcpNameMap,
      );
    }
    final all = <RuntimeToolSpec>[];
    final mcpNameMap = <String, Map<String, String>>{};
    for (final family in families) {
      all.addAll(await family.tools(request, schemas));
      if (family is McpConnectorToolFamily) {
        mcpNameMap.addAll(family.nameMapFor(request));
      }
    }
    final filtered = all
        .where((tool) => _available(tool.name, request))
        .toList();
    final mcp = filtered
        .where((tool) => tool.name.startsWith('mcp__'))
        .toList();
    if (request.advertisementPolicy ==
        ToolAdvertisementPolicy.deferredNativeV1) {
      filtered.removeWhere(
        (tool) => NativeToolCatalog.discoveryNames.contains(tool.name),
      );
    } else if (useMcpBridge(mcp.map((tool) => tool.functionSchema))) {
      final bridgeNames = {'tool_search', 'tool_describe', 'tool_call'};
      if (!bridgeNames.every(
        (name) => filtered.any((tool) => tool.name == name),
      )) {
        throw StateError('MCP bridge bindings are missing');
      }
      filtered.removeWhere((tool) => tool.name.startsWith('mcp__'));
    } else {
      filtered.removeWhere(
        (tool) =>
            {'tool_search', 'tool_describe', 'tool_call'}.contains(tool.name),
      );
    }
    filtered.sort((a, b) {
      final ai = runtimeToolOrder.indexOf(a.name);
      final bi = runtimeToolOrder.indexOf(b.name);
      if (ai < 0 && bi < 0) return a.name.compareTo(b.name);
      if (ai < 0) return 1;
      if (bi < 0) return -1;
      return ai.compareTo(bi);
    });
    List<String>? advertised;
    if (request.advertisementPolicy ==
        ToolAdvertisementPolicy.deferredNativeV1) {
      final catalog = NativeToolCatalog.fromFilteredSpecs(filtered);
      if (request.eagerToolNames.any((name) => !catalog.names.contains(name))) {
        throw const FormatException('deferred_eager_tool_unavailable');
      }
      filtered.clear();
      filtered.addAll(catalog.names.map(catalog.resolve));
      filtered.addAll(_nativeDiscoverySpecs());
      advertised = [
        ...filtered
            .where((spec) => request.eagerToolNames.contains(spec.name))
            .map((spec) => spec.name),
        ...NativeToolCatalog.discoveryNames,
      ];
    }
    final serverTools = <ModelServerTool>[];
    if (request.modelProfile.supportsServerWebSearch &&
        (request.model.provider == ApiProviderType.openRouter ||
            request.model.provider == ApiProviderType.chatGpt)) {
      serverTools.add(
        const ModelServerTool.webSearch(
          engine: 'auto',
          maxResults: 5,
          maxTotalResults: 20,
        ),
      );
      if (request.model.provider == ApiProviderType.openRouter) {
        serverTools.add(const ModelServerTool.webFetch(engine: 'auto'));
      }
    }
    return ToolSurface(
      tools: filtered,
      advertisementPolicy: request.advertisementPolicy,
      advertisedToolNames: advertised,
      serverTools: serverTools,
      aliases: request.advertisementPolicy == ToolAdvertisementPolicy.eager
          ? runtimeToolAliases
          : {
              for (final entry in runtimeToolAliases.entries)
                if (filtered.any((tool) => tool.name == entry.value))
                  entry.key: entry.value,
            },
      dispatchWhitelist: request.dispatchWhitelist,
      mcpNameMap: mcpNameMap,
    );
  }

  bool _available(String name, ToolSurfaceRequest request) {
    if (request.kind == TurnKind.child && _childBlocked.contains(name)) {
      return false;
    }
    if (request.kind == TurnKind.scheduled && name == 'clarify') return false;
    if (name.startsWith('browser_') || name == 'browser_select') {
      if (!{
        'android',
        'iOS',
        'macOS',
        'windows',
        'linux',
      }.contains(request.platform.name)) {
        return false;
      }
    }
    if (name == 'execute_code' && request.platform.name == 'fuchsia') {
      return false;
    }
    if (request.kind == TurnKind.curator && !_curatorAllowed.contains(name)) {
      return false;
    }
    if (request.privateChat && {'memory', 'session_search'}.contains(name)) {
      return false;
    }
    if (name == 'memory' &&
        !request.memoryEnabled &&
        !request.userProfileEnabled) {
      return false;
    }
    if ({'terminal', 'process', 'ssh_download', 'ssh_upload'}.contains(name) &&
        request.grantedSshTargets.isEmpty) {
      return false;
    }
    if ({'vision_analyze', 'browser_vision'}.contains(name) &&
        !request.modelProfile.supportsVision) {
      return false;
    }
    if (name.startsWith('mcp__') &&
        request.mcpServers.isEmpty &&
        !request.connectorAccountsLinked) {
      return false;
    }
    return true;
  }

  @override
  ToolSurface restore(
    FrozenToolSurfaceManifest manifest, {
    Set<String>? dispatchWhitelist,
  }) {
    if (manifest.version != 1 && manifest.version != 2) {
      throw const FormatException('frozen_tool_surface_version');
    }
    if ((manifest.version == 2) !=
            (manifest.advertisementPolicy ==
                ToolAdvertisementPolicy.deferredNativeV1) ||
        (manifest.version == 2 && manifest.advertisedToolNames == null)) {
      throw const FormatException('frozen_tool_surface_policy');
    }
    if (manifest.version == 2 &&
        dispatchWhitelist != null &&
        manifest.dispatchWhitelist != null &&
        dispatchWhitelist.any(
          (name) => !manifest.dispatchWhitelist!.contains(name),
        )) {
      throw const FormatException('frozen_deferred_whitelist_expansion');
    }
    if (manifest.version == 2) {
      final names = manifest.tools.map((entry) => entry.name).toList();
      if (manifest.aliases.entries.any(
        (entry) =>
            names.contains(entry.key) ||
            !names.contains(entry.value) ||
            NativeToolCatalog.discoveryNames.contains(entry.key) ||
            NativeToolCatalog.discoveryNames.contains(entry.value) ||
            manifest.aliases.containsKey(entry.value),
      )) {
        throw const FormatException('frozen_deferred_alias');
      }
      if (names.toSet().length != names.length ||
          !NativeToolCatalog.discoveryNames.every(
            (name) => names.contains(name),
          ) ||
          !NativeToolCatalog.discoveryNames.every(
            (name) => manifest.advertisedToolNames!.contains(name),
          )) {
        throw const FormatException('frozen_deferred_catalog');
      }
    }
    final familyIds = families.map((family) => family.familyId).toSet();
    final tools = manifest.tools.map((entry) {
      if (manifest.version == 2 &&
          (entry.functionSchema['function'] is! Map ||
              (entry.functionSchema['function'] as Map)['name'] !=
                  entry.name)) {
        throw const FormatException('frozen_deferred_schema_name');
      }
      if (entry.bindingId == 'native_discovery:v1' &&
          (manifest.version != 2 ||
              !NativeToolCatalog.discoveryNames.contains(entry.name) ||
              entry.familyId != 'native_discovery' ||
              entry.kernelNames.isNotEmpty ||
              entry.parallelClass != ToolParallelClass.barrier ||
              entry.effectClass != ToolEffectClass.readOnly ||
              entry.untrustedOutput ||
              entry.resultSpillChars != 100000)) {
        throw const FormatException('frozen_discovery_binding');
      }
      final binding = entry.bindingId == 'native_discovery:v1'
          ? const NativeDiscoveryBinding()
          : entry.bindingId.startsWith('direct:')
          ? KernelDirectBinding(entry.bindingId.substring('direct:'.length))
          : KernelAdapterBinding(
              entry.bindingId.startsWith('adapter:')
                  ? entry.bindingId.substring('adapter:'.length)
                  : entry.bindingId,
            );
      if (manifest.version == 2 &&
          binding is KernelDirectBinding &&
          !entry.kernelNames.contains(binding.kernelName)) {
        throw const FormatException('frozen_deferred_kernel_binding');
      }
      if (binding is NativeDiscoveryBinding &&
          jsonEncode(entry.functionSchema) !=
              jsonEncode(
                _nativeDiscoverySpecs()
                    .firstWhere((spec) => spec.name == entry.name)
                    .functionSchema,
              )) {
        throw const FormatException('frozen_discovery_schema');
      }
      final available =
          (entry.familyId == 'native_discovery' &&
              binding is NativeDiscoveryBinding) ||
          familyIds.contains(entry.familyId) &&
              (binding is KernelDirectBinding ||
                  adapter((binding as KernelAdapterBinding).adapterId) != null);
      if (manifest.version == 2 && !available) {
        throw const FormatException('frozen_deferred_binding_unavailable');
      }
      return RuntimeToolSpec(
        name: entry.name,
        functionSchema: entry.functionSchema,
        binding: available
            ? binding
            : KernelAdapterBinding('missing:${entry.name}'),
        parallelClass: entry.parallelClass,
        effectClass: entry.effectClass,
        kernelNames: available ? entry.kernelNames : const {},
        familyId: entry.familyId,
        untrustedOutput: entry.untrustedOutput,
        resultSpillChars: entry.resultSpillChars,
      );
    }).toList();
    if (manifest.version == 2 &&
        manifest.serverTools.any(
          (raw) => !{
            'openrouter:web_search',
            'openrouter:web_fetch',
          }.contains(raw['type']),
        )) {
      throw const FormatException('frozen_deferred_server_tool');
    }
    final serverTools = <ModelServerTool>[
      for (final raw in manifest.serverTools)
        if (raw['type'] == 'openrouter:web_search')
          ModelServerTool.webSearch(
            engine:
                ((raw['parameters'] as Map?)?['engine'] as String?) ?? 'auto',
            maxResults: (raw['parameters'] as Map?)?['max_results'] as int?,
            maxTotalResults:
                (raw['parameters'] as Map?)?['max_total_results'] as int?,
            searchContextSize:
                (raw['parameters'] as Map?)?['search_context_size'] as String?,
            allowedDomains:
                ((raw['parameters'] as Map?)?['allowed_domains'] as List?)
                    ?.cast<String>(),
            excludedDomains:
                ((raw['parameters'] as Map?)?['excluded_domains'] as List?)
                    ?.cast<String>(),
          )
        else if (raw['type'] == 'openrouter:web_fetch')
          ModelServerTool.webFetch(
            engine:
                ((raw['parameters'] as Map?)?['engine'] as String?) ?? 'auto',
            maxContentTokens:
                (raw['parameters'] as Map?)?['max_content_tokens'] as int?,
          ),
    ];
    return ToolSurface(
      advertisementPolicy: manifest.advertisementPolicy,
      advertisedToolNames: manifest.advertisedToolNames,
      tools: tools,
      serverTools: serverTools,
      aliases: manifest.aliases,
      dispatchWhitelist: dispatchWhitelist ?? manifest.dispatchWhitelist,
      mcpNameMap: manifest.mcpNameMap,
    );
  }
}

List<RuntimeToolSpec> _nativeDiscoverySpecs() => [
  for (final schema in NativeToolDiscoverySchemas.schemas)
    RuntimeToolSpec(
      name: (schema['function'] as Map)['name'] as String,
      functionSchema: schema,
      binding: const NativeDiscoveryBinding(),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.readOnly,
      kernelNames: const {},
      familyId: 'native_discovery',
      resultSpillChars: 100000,
    ),
];
