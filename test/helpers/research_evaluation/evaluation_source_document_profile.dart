// SPDX-License-Identifier: MIT
// External operator configuration for fixed full-document preprocessing only.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

const documentReproductionContract = 'fixed_document_reproduction_v2';

String _digest(List<int> bytes) => sha256.convert(bytes).toString();
Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

/// Shape checking alone does not issue admission; the pinned helper must run.
final class DocumentInspectionProfile {
  DocumentInspectionProfile._(this._json);
  final String _json;
  Map get values => jsonDecode(_json) as Map;

  static DocumentInspectionProfile parse(Map raw, String expectedPython) {
    const keys = {
      'version',
      'profile',
      'python',
      'python_sha256',
      'helper_sha256',
      'resolver_sha256',
      'task_sha256',
      'boundary_sha256',
      'document_module_sha256',
      'graph_module_sha256',
      'profile_module_sha256',
      'representation_module_sha256',
      'owner_module_sha256',
      'namespace_tool',
      'namespace_owner_contract',
      'pdf_tool',
      'raw_parent_bindings',
    };
    const pdfKeys = {
      'executable',
      'executable_sha256',
      'version_response',
      'operator_authority_receipt',
    };
    final pdf = raw['pdf_tool'], parents = raw['raw_parent_bindings'];
    final namespace = raw['namespace_tool'];
    if (raw.length != keys.length ||
        raw.keys.any((key) => !keys.contains(key)) ||
        raw['version'] is! int ||
        raw['version'] != 2 ||
        raw['profile'] != documentReproductionContract ||
        raw['python'] != expectedPython ||
        raw['namespace_owner_contract'] !=
            'bounded_document_namespace_owner_v1' ||
        namespace is! Map ||
        namespace.length != 2 ||
        namespace.keys.any(
          (key) => !{'executable', 'executable_sha256'}.contains(key),
        ) ||
        namespace['executable'] is! String ||
        !File(namespace['executable'] as String).isAbsolute ||
        namespace['executable_sha256'] is! String ||
        !RegExp(
          r'^[0-9a-f]{64}$',
        ).hasMatch(namespace['executable_sha256'] as String) ||
        keys
            .where((key) => key.endsWith('_sha256'))
            .any(
              (key) =>
                  raw[key] is! String ||
                  !RegExp(r'^[0-9a-f]{64}$').hasMatch(raw[key] as String),
            ) ||
        pdf is! Map ||
        pdf.length != pdfKeys.length ||
        pdf.keys.any((key) => !pdfKeys.contains(key)) ||
        pdf['executable'] is! String ||
        !File(pdf['executable'] as String).isAbsolute ||
        pdf['executable_sha256'] is! String ||
        !RegExp(
          r'^[0-9a-f]{64}$',
        ).hasMatch(pdf['executable_sha256'] as String) ||
        ['version_response', 'operator_authority_receipt'].any(
          (key) =>
              pdf[key] is! String ||
              (pdf[key] as String).isEmpty ||
              (pdf[key] as String).length > 4096 ||
              (pdf[key] as String).contains('\u0000'),
        ) ||
        parents is! List ||
        parents.isEmpty ||
        parents.length > 128) {
      throw const FormatException('source_inspection_document_profile_shape');
    }
    return DocumentInspectionProfile._(jsonEncode(raw));
  }

  Map<File, String> modulePins(Directory parent) => {
    File('${parent.path}/document_source_reproduction.py'):
        values['document_module_sha256'] as String,
    File('${parent.path}/source_inspection_documents.py'):
        values['graph_module_sha256'] as String,
    File('${parent.path}/source_inspection_document_profile.py'):
        values['profile_module_sha256'] as String,
    File('${parent.path}/source_inspection_owner.py'):
        values['owner_module_sha256'] as String,
    File('${parent.path}/source_representation.py'):
        values['representation_module_sha256'] as String,
  };
  File get namespaceExecutable =>
      File((values['namespace_tool'] as Map)['executable'] as String);
  String get namespaceExecutableSha256 =>
      (values['namespace_tool'] as Map)['executable_sha256'] as String;
  File get pdfExecutable =>
      File((values['pdf_tool'] as Map)['executable'] as String);
  String get pdfExecutableSha256 =>
      (values['pdf_tool'] as Map)['executable_sha256'] as String;

  void validateRuntimeReceipt(Map receipt, String profileSha256) {
    final profile = values;
    final expected = {
      for (final key in profile.keys.where(
        (key) => key is String && key.endsWith('_sha256'),
      ))
        key: profile[key],
      'external_profile_sha256': profileSha256,
      'pdf_tool_executable_sha256': pdfExecutableSha256,
      'namespace_tool_executable_sha256': namespaceExecutableSha256,
    };
    if (jsonEncode(_canonical(receipt['document_runtime'])) !=
        jsonEncode(_canonical(expected))) {
      throw const FormatException('source_inspection_document_runtime_receipt');
    }
  }

  void validateReceipt(Map task, Map receipt, Map<String, List<int>> seeds) {
    if (receipt['reproduction_contract'] != documentReproductionContract) {
      throw const FormatException(
        'source_inspection_document_receipt_contract',
      );
    }
    final parents = task['source_document_parents'];
    final nodes = task['local_source_companion_provenance'];
    final actual = receipt['sources'];
    if (parents is! List ||
        nodes is! List ||
        actual is! List ||
        parents.isEmpty ||
        nodes.isEmpty ||
        actual.length != nodes.length ||
        jsonEncode(_canonical(parents)) !=
            jsonEncode(_canonical(values['raw_parent_bindings']))) {
      throw const FormatException('source_inspection_document_receipt_graph');
    }
    final roots = <String, Map>{}, output = <String, Map>{};
    for (final raw in parents) {
      if (raw is! Map ||
          raw['source_url'] is! String ||
          raw['path'] is! String ||
          roots.containsKey(raw['source_url']) ||
          seeds[raw['path']] == null ||
          _digest(seeds[raw['path']]!) != raw['sha256'] ||
          seeds[raw['path']]!.length != raw['bytes']) {
        throw const FormatException(
          'source_inspection_document_receipt_parent',
        );
      }
      roots[raw['source_url'] as String] = raw;
    }
    for (final raw in nodes) {
      if (raw is! Map ||
          raw['path'] is! String ||
          output.containsKey(raw['path'])) {
        throw const FormatException('source_inspection_document_receipt_node');
      }
      output[raw['path'] as String] = raw;
    }
    final seen = <String>{};
    for (final raw in actual) {
      if (raw is! Map ||
          raw['seed_path'] is! String ||
          !seen.add(raw['seed_path'] as String)) {
        throw const FormatException(
          'source_inspection_document_receipt_output',
        );
      }
      final node = output[raw['seed_path']], root = roots[raw['source_url']];
      final data = seeds[raw['seed_path']];
      if (node == null ||
          root == null ||
          data == null ||
          node['origin_url'] != raw['source_url'] ||
          node['sha256'] != raw['derived_sha256'] ||
          node['bytes'] != raw['derived_bytes'] ||
          node['recipe'] != raw['transform'] ||
          node['parent_sha256'] != raw['derivation_parent_sha256'] ||
          node['full_source'] != true ||
          _digest(data) != raw['derived_sha256'] ||
          data.length != raw['derived_bytes'] ||
          root['sha256'] != raw['parent_raw_sha256'] ||
          root['bytes'] != raw['parent_raw_bytes'] ||
          root['capture_provenance_sha256'] !=
              raw['capture_provenance_sha256'] ||
          raw['complete_transform_reproduced'] != true ||
          raw['network_acquisition_qualified'] != false) {
        throw const FormatException('source_inspection_document_receipt_join');
      }
    }
  }
}
