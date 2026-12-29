// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'evaluation_context_compressor.dart';

/// Explicit evaluation authority to claim full binding or a disclosed subset.
class EvaluationToolBindingContract {
  EvaluationToolBindingContract._(this.mode, this.declaredMissing);
  final String mode;
  final Map<String, List<String>> declaredMissing;

  static EvaluationToolBindingContract? fromQualification(Map qualification) {
    const key = 'tool_binding_contract';
    const missingKey = 'unbound_tool_branches';
    if (!qualification.containsKey(key)) {
      if (qualification.containsKey(missingKey)) {
        throw const FormatException('evaluation_binding_undeclared_subset');
      }
      return null;
    }
    final mode = qualification[key];
    if (mode != 'full_advertised_surface_v1' &&
        mode != 'controlled_subset_v1') {
      throw const FormatException('evaluation_binding_contract');
    }
    if (mode == 'full_advertised_surface_v1') {
      if (qualification.containsKey(missingKey)) {
        throw const FormatException('evaluation_binding_full_subset');
      }
      return EvaluationToolBindingContract._(mode, const {});
    }
    final raw = qualification[missingKey];
    if (raw is! Map || raw.length > 128) {
      throw const FormatException('evaluation_binding_subset');
    }
    final names = RegExp(r'^[A-Za-z0-9_]{1,128}$');
    final missing = <String, List<String>>{};
    for (final entry in raw.entries) {
      final value = entry.value;
      if (entry.key is! String ||
          !names.hasMatch(entry.key) ||
          value is! List ||
          value.isEmpty ||
          value.length > 128 ||
          value.any((name) => name is! String || !names.hasMatch(name)) ||
          value.toSet().length != value.length) {
        throw const FormatException('evaluation_binding_subset_branch');
      }
      missing[entry.key] = (value.cast<String>().toList()..sort());
    }
    return EvaluationToolBindingContract._(mode, Map.unmodifiable(missing));
  }

  /// Checks an actual native frozen manifest, not a separately copied schema.
  Map<String, Object?> admit({
    required FrozenToolSurfaceManifest manifest,
    required Iterable<AgentCapabilityDefinition> definitions,
    required List<Map<String, Object?>> outgoingTools,
    required Map<String, Object?> sessionProvenance,
    required Map<String, Object?> configuration,
    required String requestKind,
    TurnKind turnKind = TurnKind.live,
    FrozenToolSurfaceManifest? actualScopeManifest,
    bool trustedAuxiliaryPhase = false,
  }) {
    final installed = definitions.map((definition) => definition.name).toSet();
    final rows = <Map<String, Object?>>[];
    final missing = <String, List<String>>{};
    final unavailableAdapters = <String>[];
    for (final tool in manifest.tools) {
      // These identifiers are emitted by the native sealed ToolBinding types
      // and Registry.restore; an empty branch list cannot erase their target.
      final names = <String>{
        ...tool.kernelNames,
        if (tool.bindingId.startsWith('direct:'))
          tool.bindingId.substring('direct:'.length),
      }.toList()..sort();
      if (tool.bindingId.startsWith('adapter:missing:')) {
        unavailableAdapters.add(tool.name);
      }
      final absent = names.where((name) => !installed.contains(name)).toList();
      if (absent.isNotEmpty) missing[tool.name] = absent;
      rows.add({
        'public_tool': tool.name,
        'native_binding_id': tool.bindingId,
        'dispatch_allowed':
            manifest.dispatchWhitelist == null ||
            manifest.dispatchWhitelist!.contains(tool.name),
        'kernel_names': names,
        'bound_kernel_names': names.where(installed.contains).toList(),
        'missing_kernel_names': absent,
        'schema_sha256': _digest(tool.functionSchema),
      });
    }
    String? failure = unavailableAdapters.isEmpty
        ? null
        : 'evaluation_binding_missing_adapter';
    if (actualScopeManifest != null &&
        _digest(actualScopeManifest.toJson()) != _digest(manifest.toJson())) {
      failure = 'evaluation_binding_scope_manifest_mismatch';
    }

    if (failure == null && requestKind == 'main') {
      if (_digest(outgoingTools) !=
          _digest(manifest.tools.map((tool) => tool.functionSchema).toList())) {
        failure = 'evaluation_binding_schema_manifest_mismatch';
      }
    } else if (failure == null &&
        (outgoingTools.isNotEmpty ||
            (requestKind == 'compression'
                ? !trustedAuxiliaryPhase
                : !({'aux_ocr', 'aux_ui'}.contains(requestKind) &&
                      evaluationAuxiliaryPhaseIsCurrent(requestKind))))) {
      failure = 'evaluation_binding_unknown_request_phase';
    }
    if (failure == null &&
        mode == 'full_advertised_surface_v1' &&
        missing.isNotEmpty) {
      failure = 'evaluation_binding_missing_executor';
    }
    final advertisedNames = manifest.tools.map((tool) => tool.name).toSet();
    final expectedMissing = turnKind == TurnKind.live
        ? declaredMissing
        : {
            for (final entry in declaredMissing.entries)
              if (advertisedNames.contains(entry.key)) entry.key: entry.value,
          };
    if (failure == null &&
        mode == 'controlled_subset_v1' &&
        _digest(missing) != _digest(expectedMissing)) {
      failure = 'evaluation_binding_subset_disclosure_mismatch';
    }
    final receipt = <String, Object?>{
      'contract': mode,
      'status': failure == null ? 'admitted' : 'rejected',
      'error_type': ?failure,
      'full_advertised_surface_bound':
          missing.isEmpty && unavailableAdapters.isEmpty,
      'unavailable_native_adapters': unavailableAdapters,
      'full_tool_parity_credit': false,
      'full_surface_binding_eligible':
          mode == 'full_advertised_surface_v1' && failure == null,
      'session_provenance': sessionProvenance,
      'configuration': configuration,
      'request_kind': requestKind,
      'native_turn_kind': turnKind.name,
      'declared_branches_absent_from_native_scoped_surface':
          declaredMissing.keys
              .where((name) => !advertisedNames.contains(name))
              .toList()
            ..sort(),
      'trusted_auxiliary_phase': trustedAuxiliaryPhase,
      'frozen_manifest_sha256': _digest(manifest.toJson()),
      'outgoing_schema_sha256': _digest(outgoingTools),
      'registered_kernel_names': installed.toList()..sort(),
      'public_tool_bindings': rows,
      'missing_branches': missing,
      'boundary':
          'Registered native executor bindings, not successful execution or factual completion.',
    };
    if (failure != null) throw EvaluationToolBindingFailure(failure, receipt);
    return receipt;
  }
}

/// A failed admission with exact binding evidence retained before inference.
class EvaluationToolBindingFailure extends StateError {
  EvaluationToolBindingFailure(super.message, this.receipt);
  final Map<String, Object?> receipt;
}

String _digest(Object? value) =>
    sha256.convert(utf8.encode(jsonEncode(_canonical(value)))).toString();
Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}
