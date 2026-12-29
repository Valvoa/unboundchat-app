// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/connectors/data/mcp_server_repository.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../services/api/model_server_tools.dart';
import '../../../privacy/ai_transfer_client_admission.dart';
import 'capability_gateway.dart';
import 'model_call.dart';
import 'turn_types.dart';
import 'frozen_tool_json.dart';

Object? _canonicalJson(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return <String, Object?>{
      for (final key in keys) key: _canonicalJson(value[key]),
    };
  }
  if (value is List) return value.map(_canonicalJson).toList();
  return value;
}

enum ToolParallelClass {
  parallelSafe,
  pathScopedReader,
  pathScopedWriter,
  barrier,
}

enum ToolEffectClass { readOnly, localWrite, external }

/// Advertised schemas never change the complete invocation authority.
enum ToolAdvertisementPolicy { eager, deferredNativeV1 }

/// Local discovery is interpreted by the ordinary round executor, not a kernel.
final class NativeDiscoveryBinding extends ToolBinding {
  const NativeDiscoveryBinding();
  @override
  String get bindingId => 'native_discovery:v1';
}

/// Identifies how a model-facing tool reaches an approved kernel capability.
sealed class ToolBinding {
  const ToolBinding();
  String get bindingId;
}

/// Passes model arguments unchanged to an existing kernel capability.
final class KernelDirectBinding extends ToolBinding {
  const KernelDirectBinding(this.kernelName);
  final String kernelName;
  @override
  String get bindingId => 'direct:$kernelName';
}

/// Routes Hermes arguments through an adapter before kernel invocation.
final class KernelAdapterBinding extends ToolBinding {
  const KernelAdapterBinding(this.adapterId);
  final String adapterId;
  @override
  String get bindingId => 'adapter:$adapterId';
}

/// Pairs a model-visible schema with its kernel scope and execution rules.
class RuntimeToolSpec {
  const RuntimeToolSpec({
    required this.name,
    required this.functionSchema,
    required this.binding,
    required this.parallelClass,
    required this.effectClass,
    required this.kernelNames,
    required this.familyId,
    this.untrustedOutput = false,
    this.resultSpillChars = 100000,
  });
  final String name;
  final Map<String, Object?> functionSchema;
  final ToolBinding binding;
  final ToolParallelClass parallelClass;
  final ToolEffectClass effectClass;
  final Set<String> kernelNames;
  final String familyId;
  final bool untrustedOutput;
  final int? resultSpillChars;
}

/// Exposes an adapter's expected kernel call for permission preview.
class PlannedKernelInvocation {
  const PlannedKernelInvocation(this.kernelName, this.arguments);
  final String kernelName;
  final Map<String, Object?> arguments;
}

abstract interface class KernelInvoker {
  Future<KernelInvocationResult> call(
    String kernelName,
    Map<String, Object?> arguments,
  );
  AgentPermissionDecision preview(
    String kernelName,
    Map<String, Object?> arguments,
  );
}

abstract interface class ToolAdapterState {
  Object? read(String key);
  Future<void> write(String key, Object? value);
}

/// Gives an adapter the turn, arguments, kernel, and persisted state it needs.
class ToolInvocationContext {
  const ToolInvocationContext({
    required this.toolCallId,
    required this.toolName,
    required this.arguments,
    required this.rawArguments,
    required this.turn,
    required this.kernel,
    required this.state,
  });
  final String toolCallId;
  final String toolName;
  final Map<String, Object?> arguments;
  final String rawArguments;
  final RuntimeTurnScope turn;
  final KernelInvoker kernel;
  final ToolAdapterState state;
}

/// Plans trusted adapter-local receipt state without publishing authority.
typedef ToolResultPersistenceStage =
    Future<Map<String, Object?>> Function(
      String content,
      Map<String, Object?> priorAdapterLocalUpdates,
    );

/// Records the model-visible result and whether a tool's effect is known.
class ToolExecutionOutcome {
  const ToolExecutionOutcome({
    required this.content,
    this.images = const [],
    required this.outcome,
    required this.effect,
    this.display = const {},
    this.admissionFailure,
    this.onResultConsumed,
    this.onResultPersisted,
    this.stageResultPersistence,
    this.deferResultConsumption = false,
  });
  final String content;
  final List<SessionImagePart> images;
  final SessionToolOutcome outcome;
  final SessionEffect effect;
  final Map<String, Object?> display;
  final AiTransferAdmissionFailure? admissionFailure;

  /// Records read authority from the exact unwrapped content consumed.
  final Future<void> Function(String content)? onResultConsumed;

  /// Public read receipt: stage state and commit it with the durable TOOL row.
  /// The commit receives adapter-local state updates; no stored format changes.
  final Future<void> Function(
    String content,
    Future<void> Function(Map<String, Object?> stateUpdates) commit,
  )?
  onResultPersisted;

  /// Used by an atomic outer batch to validate sequential receipt coverage.
  /// This callback must not write live adapter state or grant authority.
  final ToolResultPersistenceStage? stageResultPersistence;

  /// Internal batch staging; never serialized as tool or session metadata.
  final bool deferResultConsumption;

  /// Defers consumption until the enclosing public TOOL commits.
  ToolExecutionOutcome withDeferredResultConsumption() => ToolExecutionOutcome(
    content: content,
    images: images,
    outcome: outcome,
    effect: effect,
    display: display,
    admissionFailure: admissionFailure,
    onResultConsumed: onResultConsumed,
    onResultPersisted: onResultPersisted,
    stageResultPersistence: stageResultPersistence,
    deferResultConsumption: true,
  );

  factory ToolExecutionOutcome.fromKernel(
    KernelInvocationResult result, {
    Map<String, Object?> Function(Map<String, Object?> data)? mapData,
    List<SessionImagePart> images = const [],
    Future<void> Function(String content)? onResultConsumed,
    Future<void> Function(
      String content,
      Future<void> Function(Map<String, Object?>) commit,
    )?
    onResultPersisted,
    ToolResultPersistenceStage? stageResultPersistence,
  }) {
    final data = <String, Object?>{
      for (final entry in result.result.data.entries)
        if (!entry.key.startsWith('agent_failure_')) entry.key: entry.value,
    };
    if (result.result.error case final error?) {
      data.putIfAbsent('error', () => error);
    }
    final mapped = Map<String, Object?>.from(mapData?.call(data) ?? data);
    mapped.removeWhere((key, _) => key.startsWith('agent_failure_'));
    if (result.result.error case final error?) {
      mapped.putIfAbsent('error', () => error);
    }
    final errorType = data['error_type'] ?? mapped['error_type'];
    final reportedError =
        result.result.error ?? data['error'] ?? mapped['error'];
    final errorMessage = reportedError is String
        ? reportedError
        : reportedError is Map && reportedError['message'] is String
        ? reportedError['message'] as String
        : '';
    final errorText = errorMessage.toLowerCase();
    final hasError =
        result.result.hasError ||
        (reportedError != null &&
            reportedError != false &&
            reportedError != '');
    final timedOut =
        data['outcome_unknown'] == true ||
        errorType == 'timed_out' ||
        errorType == 'outcome_unknown' ||
        errorType == 'timeout';
    final denied =
        errorType == 'permission_denied' ||
        errorType == 'external_action_rejected' ||
        errorText.contains('permission denied') ||
        errorText.contains('approval denied') ||
        errorText.contains('action rejected');
    final cancelled =
        data['cancelled'] == true ||
        errorType == 'cancelled' ||
        errorType == 'canceled' ||
        errorText.contains('cancelled') ||
        errorText.contains('canceled');
    final outcome = timedOut
        ? SessionToolOutcome.unknown
        : denied
        ? SessionToolOutcome.denied
        : cancelled
        ? SessionToolOutcome.cancelled
        : hasError
        ? SessionToolOutcome.error
        : SessionToolOutcome.ok;
    final effect =
        !result.dispatched ||
            result.purity == AgentCapabilityPurity.pureRead ||
            denied
        ? SessionEffect.none
        : timedOut || cancelled || result.result.admissionFailure != null
        ? SessionEffect.unknown
        : SessionEffect.executed;
    return ToolExecutionOutcome(
      content: jsonEncode(mapped),
      images: images,
      onResultConsumed: onResultConsumed,
      onResultPersisted: onResultPersisted,
      stageResultPersistence: stageResultPersistence,
      outcome: outcome,
      effect: effect,
      admissionFailure: result.result.admissionFailure,
    );
  }
  factory ToolExecutionOutcome.error(
    String message, {
    String? code,
    SessionEffect effect = SessionEffect.none,
  }) {
    final data = <String, Object?>{'error': message};
    if (code != null) data['code'] = code;
    return ToolExecutionOutcome(
      content: jsonEncode(data),
      outcome: SessionToolOutcome.error,
      effect: effect,
    );
  }
}

abstract interface class ToolAdapter {
  String get adapterId;
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx);
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  });
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx);
}

/// Supplies the chat, model, and permission facts that gate tool availability.
class ToolSurfaceRequest {
  const ToolSurfaceRequest({
    required this.kind,
    required this.conversationId,
    required this.projectId,
    required this.model,
    required this.modelProfile,
    required this.privateChat,
    required this.memoryEnabled,
    required this.userProfileEnabled,
    required this.grantedSshTargets,
    this.activeSshTargetId,
    required this.mcpServers,
    required this.connectorAccountsLinked,
    this.linkedConnectorServices = const {},
    required this.platform,
    this.parentManifest,
    this.dispatchWhitelist,
    this.advertisementPolicy = ToolAdvertisementPolicy.eager,
    this.eagerToolNames = const {},
  });
  final ToolAdvertisementPolicy advertisementPolicy;
  final Set<String> eagerToolNames;
  final TurnKind kind;
  final int? conversationId;
  final int? projectId;
  final UnifiedModel model;
  final ModelCapabilityProfile modelProfile;
  final bool privateChat;
  final bool memoryEnabled;
  final bool userProfileEnabled;
  final List<SshTargetSummary> grantedSshTargets;
  final String? activeSshTargetId;
  final List<McpServer> mcpServers;
  final bool connectorAccountsLinked;

  /// Connector service names with a connected account and a granted scope.
  final Set<String> linkedConnectorServices;
  final TargetPlatform platform;
  final FrozenToolSurfaceManifest? parentManifest;
  final Set<String>? dispatchWhitelist;
}

/// Summarizes a granted SSH target for prompt and tool availability.
class SshTargetSummary {
  const SshTargetSummary(this.id, this.label);
  final String id;
  final String label;
}

/// Snapshots a tool's schema and binding so resumed turns keep the same tools.
class FrozenToolEntry {
  const FrozenToolEntry({
    required this.name,
    required this.bindingId,
    required this.familyId,
    required this.parallelClass,
    required this.effectClass,
    required this.kernelNames,
    required this.untrustedOutput,
    required this.resultSpillChars,
    required this.functionSchema,
  });
  final String name;
  final String bindingId;
  final String familyId;
  final ToolParallelClass parallelClass;
  final ToolEffectClass effectClass;
  final Set<String> kernelNames;
  final bool untrustedOutput;
  final int? resultSpillChars;
  final Map<String, Object?> functionSchema;
  Map<String, Object?> toJson() => {
    'name': name,
    'bindingId': bindingId,
    'familyId': familyId,
    'parallelClass': parallelClass.name,
    'effectClass': effectClass.name,
    'kernelNames': kernelNames.toList()..sort(),
    'untrustedOutput': untrustedOutput,
    'resultSpillChars': resultSpillChars,
    'functionSchema': functionSchema,
  };
  factory FrozenToolEntry.fromJson(Map<String, Object?> json) =>
      FrozenToolEntry(
        name: json['name'] as String,
        bindingId: json['bindingId'] as String,
        familyId: json['familyId'] as String,
        parallelClass: ToolParallelClass.values.byName(
          json['parallelClass'] as String,
        ),
        effectClass: ToolEffectClass.values.byName(
          json['effectClass'] as String,
        ),
        kernelNames: (json['kernelNames'] as List).cast<String>().toSet(),
        untrustedOutput: json['untrustedOutput'] as bool,
        resultSpillChars: json['resultSpillChars'] as int?,
        functionSchema: (json['functionSchema'] as Map).cast<String, Object?>(),
      );
}

/// Persists the tool surface for restart and review-fork cache parity.
class FrozenToolSurfaceManifest {
  const FrozenToolSurfaceManifest({
    this.version = 1,
    required this.tools,
    required this.serverTools,
    required this.aliases,
    this.dispatchWhitelist,
    this.mcpNameMap = const {},
    this.advertisementPolicy = ToolAdvertisementPolicy.eager,
    this.advertisedToolNames,
  });
  final ToolAdvertisementPolicy advertisementPolicy;
  final List<String>? advertisedToolNames;
  final int version;
  final List<FrozenToolEntry> tools;
  final List<Map<String, Object?>> serverTools;
  final Map<String, String> aliases;
  final Set<String>? dispatchWhitelist;
  final Map<String, Map<String, String>> mcpNameMap;
  Map<String, Object?> toJson() => {
    'version': version,
    'tools': tools.map((tool) => tool.toJson()).toList(),
    'serverTools': serverTools,
    'aliases': aliases,
    if (dispatchWhitelist != null)
      'dispatchWhitelist': dispatchWhitelist!.toList()..sort(),
    'mcpNameMap': mcpNameMap,
    if (version == 2) ...{
      'advertisementPolicy': 'deferred_native_v1',
      'advertisedToolNames': advertisedToolNames,
    },
  };
  factory FrozenToolSurfaceManifest.fromJson(Map<String, Object?> json) {
    final version = json['version'] ?? 1;
    if (version == 2 &&
        json.keys.any(
          (key) => !{
            'version',
            'tools',
            'serverTools',
            'aliases',
            'dispatchWhitelist',
            'mcpNameMap',
            'advertisementPolicy',
            'advertisedToolNames',
          }.contains(key),
        )) {
      throw const FormatException('frozen_tool_surface_fields');
    }

    if (version is! int ||
        (version != 1 && version != 2) ||
        (version == 1 &&
            (json.containsKey('advertisementPolicy') ||
                json.containsKey('advertisedToolNames'))) ||
        (version == 2 &&
            (json['advertisementPolicy'] != 'deferred_native_v1' ||
                json['advertisedToolNames'] is! List))) {
      throw const FormatException('frozen_tool_surface_version');
    }
    final result = FrozenToolSurfaceManifest(
      version: version,
      advertisementPolicy: version == 2
          ? ToolAdvertisementPolicy.deferredNativeV1
          : ToolAdvertisementPolicy.eager,
      advertisedToolNames: version == 2
          ? (json['advertisedToolNames'] as List).cast<String>()
          : null,
      tools: (json['tools'] as List)
          .map(
            (tool) =>
                FrozenToolEntry.fromJson((tool as Map).cast<String, Object?>()),
          )
          .toList(),
      serverTools: (json['serverTools'] as List)
          .map((tool) => (tool as Map).cast<String, Object?>())
          .toList(),
      aliases: (json['aliases'] as Map).cast<String, String>(),
      dispatchWhitelist: (json['dispatchWhitelist'] as List?)
          ?.cast<String>()
          .toSet(),
      mcpNameMap: (json['mcpNameMap'] as Map? ?? const {}).map(
        (key, value) =>
            MapEntry(key as String, (value as Map).cast<String, String>()),
      ),
    );
    final names = result.tools.map((t) => t.name).toList();
    if (names.toSet().length != names.length ||
        (version == 2 &&
            (result.advertisedToolNames!.toSet().length !=
                    result.advertisedToolNames!.length ||
                result.advertisedToolNames!.any((n) => !names.contains(n))))) {
      throw const FormatException('frozen_tool_surface_catalog');
    }
    return result;
  }
}

ModelServerTool _freezeServerTool(ModelServerTool tool) => switch (tool) {
  ModelWebFetch() => ModelWebFetch(
    engine: tool.engine,
    maxContentTokens: tool.maxContentTokens,
  ),
  ModelWebSearch() => ModelWebSearch(
    engine: tool.engine,
    maxResults: tool.maxResults,
    maxTotalResults: tool.maxTotalResults,
    searchContextSize: tool.searchContextSize,
    allowedDomains: tool.allowedDomains == null
        ? null
        : List.unmodifiable(tool.allowedDomains!),
    excludedDomains: tool.excludedDomains == null
        ? null
        : List.unmodifiable(tool.excludedDomains!),
  ),
};

/// Holds the tools a model may see and the kernel calls they may make.
class ToolSurface {
  ToolSurface({
    required List<RuntimeToolSpec> tools,
    required List<ModelServerTool> serverTools,
    required Map<String, String> aliases,
    Set<String>? dispatchWhitelist,
    Map<String, Map<String, String>> mcpNameMap = const {},
    this.advertisementPolicy = ToolAdvertisementPolicy.eager,
    List<String>? advertisedToolNames,
  }) : serverTools = advertisementPolicy == ToolAdvertisementPolicy.eager
           ? serverTools
           : List.unmodifiable(serverTools.map(_freezeServerTool)),
       tools = advertisementPolicy == ToolAdvertisementPolicy.eager
           ? tools
           : List.unmodifiable(
               tools.map(
                 (spec) => RuntimeToolSpec(
                   name: spec.name,
                   functionSchema:
                       freezeNativeJson(spec.functionSchema)
                           as Map<String, Object?>,
                   binding: spec.binding,
                   parallelClass: spec.parallelClass,
                   effectClass: spec.effectClass,
                   kernelNames: Set.unmodifiable(spec.kernelNames),
                   familyId: spec.familyId,
                   untrustedOutput: spec.untrustedOutput,
                   resultSpillChars: spec.resultSpillChars,
                 ),
               ),
             ),
       aliases = advertisementPolicy == ToolAdvertisementPolicy.eager
           ? aliases
           : Map.unmodifiable(aliases),
       dispatchWhitelist = dispatchWhitelist == null
           ? null
           : advertisementPolicy == ToolAdvertisementPolicy.eager
           ? dispatchWhitelist
           : Set.unmodifiable(dispatchWhitelist),
       mcpNameMap = advertisementPolicy == ToolAdvertisementPolicy.eager
           ? mcpNameMap
           : Map.unmodifiable(
               mcpNameMap.map(
                 (key, value) =>
                     MapEntry(key, Map<String, String>.unmodifiable(value)),
               ),
             ),
       advertisedToolNames = List.unmodifiable(
         advertisedToolNames ?? tools.map((tool) => tool.name),
       ) {
    final names = tools.map((tool) => tool.name).toSet();
    if (this.advertisedToolNames.toSet().length !=
            this.advertisedToolNames.length ||
        this.advertisedToolNames.any((name) => !names.contains(name))) {
      throw const FormatException('tool_surface_advertisement');
    }
  }
  final ToolAdvertisementPolicy advertisementPolicy;
  final List<String> advertisedToolNames;
  final List<RuntimeToolSpec> tools;
  final List<ModelServerTool> serverTools;
  final Map<String, String> aliases;
  final Set<String>? dispatchWhitelist;
  final Map<String, Map<String, String>> mcpNameMap;
  List<Map<String, Object?>> get functionSchemas =>
      advertisedToolNames.map((name) => resolve(name)!.functionSchema).toList();
  Set<String> get modelVisibleToolNames => {
    ...tools.map((tool) => tool.name),
    ...serverTools.map(
      (tool) => switch (tool) {
        ModelWebSearch() => 'web_search',
        ModelWebFetch() => 'web_fetch',
      },
    ),
  };
  Set<String> get kernelScope =>
      tools.expand((tool) => tool.kernelNames).toSet();
  RuntimeToolSpec? resolve(String modelName) {
    final name = aliases[modelName] ?? modelName;
    for (final tool in tools) {
      if (tool.name == name) return tool;
    }
    return null;
  }

  bool dispatchAllowed(String modelName) =>
      (advertisementPolicy == ToolAdvertisementPolicy.deferredNativeV1 &&
          resolve(modelName)?.binding is NativeDiscoveryBinding) ||
      dispatchWhitelist == null ||
      dispatchWhitelist!.contains(aliases[modelName] ?? modelName);
  FrozenToolSurfaceManifest toManifest() => FrozenToolSurfaceManifest(
    version: advertisementPolicy == ToolAdvertisementPolicy.eager ? 1 : 2,
    advertisementPolicy: advertisementPolicy,
    advertisedToolNames: advertisementPolicy == ToolAdvertisementPolicy.eager
        ? null
        : advertisedToolNames,
    tools: tools
        .map(
          (tool) => FrozenToolEntry(
            name: tool.name,
            bindingId: tool.binding.bindingId,
            familyId: tool.familyId,
            parallelClass: tool.parallelClass,
            effectClass: tool.effectClass,
            kernelNames: tool.kernelNames,
            untrustedOutput: tool.untrustedOutput,
            resultSpillChars: tool.resultSpillChars,
            functionSchema: tool.functionSchema,
          ),
        )
        .toList(),
    serverTools: serverTools
        .map((tool) => tool.toOpenRouterJson().cast<String, Object?>())
        .toList(),
    aliases: aliases,
    dispatchWhitelist: dispatchWhitelist,
    mcpNameMap: mcpNameMap,
  );
  String get fingerprint => sha256
      .convert(utf8.encode(jsonEncode(_canonicalJson(toManifest().toJson()))))
      .toString();
  static final empty = ToolSurface(
    tools: const [],
    serverTools: const [],
    aliases: const {},
  );
}

abstract interface class ToolSchemaCatalog {
  bool has(String hermesName);
  Map<String, Object?> functionSchema(
    String hermesName, {
    Map<String, Object?> dynamicContext = const {},
  });
}

abstract interface class RuntimeToolFamily {
  String get familyId;
  Map<String, ToolAdapter> get adapters;
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  );
}

abstract interface class ToolRegistry {
  Future<ToolSurface> build(ToolSurfaceRequest request);
  ToolSurface restore(
    FrozenToolSurfaceManifest manifest, {
    Set<String>? dispatchWhitelist,
  });
  ToolAdapter? adapter(String adapterId);
}
