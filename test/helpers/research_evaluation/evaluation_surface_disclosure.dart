// SPDX-License-Identifier: MIT
import 'dart:convert';

/// Product support and the narrower, qualified own-reasoner transport differ.
const evaluationOcrUiDisclosure = <String, Object?>{
  'native_executors': true,
  'semantic_branches': {'workspace': true, 'project': true},
  'provider_boundary': 'same owned reasoner; native consent and parser',
  'product_ocr_supported_images': [
    'image/png',
    'image/jpeg',
    'image/webp',
    'image/gif',
  ],
  'product_ocr_supported_documents': ['application/pdf'],
  'product_ui_unsupported_documents': ['application/pdf'],
  'own_transport_supported_images': ['image/png', 'image/jpeg', 'image/webp'],
  'unqualified_own_transport_inputs': ['application/pdf', 'image/gif'],
};

const _legacyOcrUiDisclosure = <String, Object?>{
  'native_executors': true,
  'semantic_branches': {'workspace': true, 'project': true},
  'provider_boundary': 'same owned reasoner; native consent and parser',
  'supported_images': ['image/png', 'image/jpeg', 'image/webp'],
  'unsupported_images': ['application/pdf', 'image/gif'],
};

/// Derives a current test task without changing the sealed historical input.
/// Only the exact known OCR description and absent audio declaration migrate.
/// Actual executor admission and the exact owner comparison remain mandatory.
Map<String, Object?> rebindEvaluationSurfaceDisclosure(Map task) {
  final copy = (jsonDecode(jsonEncode(task)) as Map).cast<String, Object?>();
  final qualification = copy['qualification'] as Map;
  final surface = qualification['evaluation_surface_boundary'] as Map;
  final components = surface['components'] as Map;
  final ocr = components['ocr_ui'];
  if (surface['audio_transcription_provider'] == 'unconfigured' &&
      _same(ocr, evaluationOcrUiDisclosure)) {
    return copy;
  }
  if (surface.containsKey('audio_transcription_provider') ||
      !_same(ocr, _legacyOcrUiDisclosure)) {
    throw const FormatException('evaluation_surface_disclosure_rebinding');
  }
  surface['audio_transcription_provider'] = 'unconfigured';
  components['ocr_ui'] = evaluationOcrUiDisclosure;
  return copy;
}

bool _same(Object? a, Object? b) =>
    jsonEncode(_canonical(a)) == jsonEncode(_canonical(b));

Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}
