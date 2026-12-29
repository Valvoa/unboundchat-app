// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/services/agent/runtime/tools/native_tool_catalog.dart';

/// Explicit evaluator-only availability intersection, not semantic parity.
final class EvaluationCommonToolProfile {
  const EvaluationCommonToolProfile._();

  static const protocol = 'common_seven_tool_v1';
  static const names = {
    'execute_code',
    'patch',
    'read_file',
    'search_files',
    'web_extract',
    'web_search',
    'write_file',
  };

  /// Unknown or malformed opt-ins refuse; absent opt-in preserves legacy setup.
  static EvaluationCommonToolProfile? fromQualification(Map qualification) {
    if (qualification.containsKey('common_tool_profile')) {
      throw const FormatException('evaluation_common_tool_profile_legacy_key');
    }
    if (!qualification.containsKey('tool_availability_profile')) return null;
    if (qualification['tool_availability_profile'] != protocol) {
      throw const FormatException('evaluation_common_tool_profile');
    }
    return const EvaluationCommonToolProfile._();
  }

  ToolRegistry wrap(ToolRegistry registry) => _CommonRegistry(registry);

  /// Parent admission needs all seven actual native tools, never a fallback.
  static void requireParentSurface(ToolSurface surface) {
    if (surface.tools.length != names.length ||
        surface.modelVisibleToolNames.length != names.length ||
        surface.serverTools.isNotEmpty ||
        surface.aliases.isNotEmpty ||
        surface.mcpNameMap.isNotEmpty ||
        !surface.modelVisibleToolNames.containsAll(names) ||
        !names.every(surface.dispatchAllowed)) {
      throw const FormatException('evaluation_common_parent_unavailable');
    }
  }
}

const _kernels = {
  'execute_code': {'v2_execute_code'},
  'patch': {'v2_patch', 'v2_project_patch'},
  'read_file': {'v2_read_file', 'v2_project_read_file'},
  'search_files': {'v2_search_files', 'v2_project_search_files'},
  'web_extract': {'v2_web_extract_url'},
  'web_search': {'v2_web_search'},
  'write_file': {'v2_write_file', 'v2_project_write_file'},
};

final class _CommonRegistry implements ToolRegistry {
  _CommonRegistry(this.delegate);
  final ToolRegistry delegate;

  @override
  Future<ToolSurface> build(ToolSurfaceRequest request) async {
    if (request.dispatchWhitelist != null &&
        !EvaluationCommonToolProfile.names.containsAll(
          request.dispatchWhitelist!,
        )) {
      throw const FormatException('evaluation_common_foreign_whitelist');
    }
    if (request.parentManifest case final parent?) _validateManifest(parent);
    final raw = await delegate.build(request);
    final surface = _project(raw);
    if (request.kind == TurnKind.live || request.kind == TurnKind.scheduled) {
      EvaluationCommonToolProfile.requireParentSurface(surface);
    }
    return surface;
  }

  @override
  ToolSurface restore(
    FrozenToolSurfaceManifest manifest, {
    Set<String>? dispatchWhitelist,
  }) {
    _validateManifest(manifest);
    if (dispatchWhitelist != null &&
        !EvaluationCommonToolProfile.names.containsAll(dispatchWhitelist)) {
      throw const FormatException('evaluation_common_foreign_whitelist');
    }
    return _project(
      delegate.restore(manifest, dispatchWhitelist: dispatchWhitelist),
    );
  }

  @override
  ToolAdapter? adapter(String adapterId) =>
      EvaluationCommonToolProfile.names.contains(adapterId)
      ? delegate.adapter(adapterId)
      : null;

  ToolSurface _project(ToolSurface surface) {
    final selected = surface.tools
        .where((spec) => EvaluationCommonToolProfile.names.contains(spec.name))
        .where((spec) => surface.dispatchAllowed(spec.name))
        .toList();
    for (final spec in selected) {
      _validateSpec(spec);
    }
    final catalog = NativeToolCatalog.fromFilteredSpecs(selected);
    final tools = [for (final name in catalog.names) catalog.resolve(name)];
    return ToolSurface(
      tools: List.unmodifiable(tools),
      serverTools: const [],
      aliases: const {},
      dispatchWhitelist: Set.unmodifiable(tools.map((spec) => spec.name)),
      mcpNameMap: const {},
    );
  }

  void _validateManifest(FrozenToolSurfaceManifest manifest) {
    if (manifest.version != 1 ||
        manifest.serverTools.isNotEmpty ||
        manifest.aliases.isNotEmpty ||
        manifest.mcpNameMap.isNotEmpty ||
        manifest.tools.map((entry) => entry.name).toSet().length !=
            manifest.tools.length ||
        (manifest.dispatchWhitelist != null &&
            !EvaluationCommonToolProfile.names.containsAll(
              manifest.dispatchWhitelist!,
            ))) {
      throw const FormatException('evaluation_common_foreign_manifest');
    }
    for (final entry in manifest.tools) {
      _validateRules(
        entry.name,
        entry.parallelClass,
        entry.effectClass,
        entry.untrustedOutput,
        entry.resultSpillChars,
      );
      _validateAuthority(
        entry.name,
        entry.bindingId,
        entry.familyId,
        entry.kernelNames,
      );
      final function = entry.functionSchema['function'];
      if (entry.functionSchema['type'] != 'function' ||
          function is! Map ||
          function['name'] != entry.name) {
        throw const FormatException('evaluation_common_foreign_schema');
      }
    }
  }

  void _validateSpec(RuntimeToolSpec spec) {
    _validateRules(
      spec.name,
      spec.parallelClass,
      spec.effectClass,
      spec.untrustedOutput,
      spec.resultSpillChars,
    );
    _validateAuthority(
      spec.name,
      spec.binding.bindingId,
      spec.familyId,
      spec.kernelNames,
    );
  }

  void _validateRules(
    String name,
    ToolParallelClass parallel,
    ToolEffectClass effect,
    bool untrusted,
    int? spill,
  ) {
    final expectedParallel = switch (name) {
      'read_file' || 'search_files' => ToolParallelClass.pathScopedReader,
      'patch' || 'write_file' => ToolParallelClass.pathScopedWriter,
      'web_extract' => ToolParallelClass.parallelSafe,
      _ => ToolParallelClass.barrier,
    };
    final expectedEffect = switch (name) {
      'execute_code' => ToolEffectClass.external,
      'patch' || 'write_file' => ToolEffectClass.localWrite,
      _ => ToolEffectClass.readOnly,
    };
    if (parallel != expectedParallel ||
        effect != expectedEffect ||
        untrusted != (name == 'web_extract' || name == 'web_search') ||
        spill != 100000) {
      throw const FormatException('evaluation_common_foreign_rules');
    }
  }

  void _validateAuthority(
    String name,
    String binding,
    String family,
    Set<String> kernels,
  ) {
    final expected = _kernels[name];
    final expectedFamily = switch (name) {
      'execute_code' => 'code',
      'web_search' || 'web_extract' => 'web',
      _ => 'files',
    };
    if (expected == null ||
        binding != 'adapter:$name' ||
        family != expectedFamily ||
        kernels.length != expected.length ||
        !kernels.containsAll(expected)) {
      throw const FormatException('evaluation_common_foreign_authority');
    }
  }
}
