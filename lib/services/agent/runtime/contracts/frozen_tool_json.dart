// SPDX-License-Identifier: MIT
/// Copies bounded JSON values into immutable containers.
///
/// Cycles, references, unsupported object values and nonfinite numbers refuse.
Object? freezeNativeJson(Object? value, [int depth = 0]) {
  if (depth > 32) throw const FormatException('native_json_depth');
  if (value == null || value is String || value is bool || value is int) {
    return value;
  }
  if (value is double && value.isFinite) return value;
  if (value is Map) {
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      if (entry.key is! String || entry.key == r'$ref') {
        throw const FormatException('native_json_key');
      }
      result[entry.key as String] = freezeNativeJson(entry.value, depth + 1);
    }
    return Map<String, Object?>.unmodifiable(result);
  }
  if (value is List) {
    return List<Object?>.unmodifiable([
      for (final item in value) freezeNativeJson(item, depth + 1),
    ]);
  }
  throw const FormatException('native_json_value');
}
