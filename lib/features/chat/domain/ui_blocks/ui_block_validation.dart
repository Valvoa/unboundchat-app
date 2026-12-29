// SPDX-License-Identifier: MIT
import 'ui_block_base.dart';

// Shared scalar checks. Each type owns its collection bounds and shape.
Object? required(Map<String, dynamic> map, String key) {
  if (!map.containsKey(key)) throw UiBlockInvalidReason.missingField;
  return map[key];
}

String trim(String value, int cap) {
  final text = value.trim();
  if (text.length <= cap) return text;
  final runes = text.runes.iterator;
  var count = 0;
  var cut = 0;
  while (runes.moveNext()) {
    count++;
    if (count == cap) cut = runes.rawIndex;
    if (count > cap) return '${text.substring(0, cut)}…';
  }
  return text;
}

String text(
  Map<String, dynamic> map,
  String key, {
  int cap = 200,
  bool truncate = true,
}) {
  final value = required(map, key);
  if (value is! String) throw UiBlockInvalidReason.wrongType;
  return truncate ? trim(value, cap) : value.trim();
}

String? optionalText(Map<String, dynamic> map, String key, {int cap = 200}) =>
    map.containsKey(key) ? text(map, key, cap: cap) : null;

String? unit(Map<String, dynamic> map) {
  if (!map.containsKey('unit')) return null;
  final unit = text(map, 'unit', truncate: false);
  if (unit.runes.length > 8) throw UiBlockInvalidReason.outOfRange;
  return unit;
}

List<dynamic> list(Map<String, dynamic> map, String key, int min, int max) {
  final value = required(map, key);
  if (value is! List) throw UiBlockInvalidReason.wrongType;
  if (value.length > max) throw UiBlockInvalidReason.tooMany;
  if (value.length < min) throw UiBlockInvalidReason.outOfRange;
  return value;
}

List<Map<String, dynamic>> objects(
  Map<String, dynamic> map,
  String key,
  int min,
  int max,
) => list(map, key, min, max).map((item) {
  if (item is! Map<String, dynamic>) throw UiBlockInvalidReason.wrongType;
  return item;
}).toList();

List<String> strings(Map<String, dynamic> map, String key, int min, int max) =>
    list(map, key, min, max).map((item) {
      if (item is! String) throw UiBlockInvalidReason.wrongType;
      return trim(item, 200);
    }).toList();

List<String> optionalStrings(Map<String, dynamic> map, String key, int max) =>
    map.containsKey(key) ? strings(map, key, 0, max) : const [];

T enumValue<T extends Enum>(
  Map<String, dynamic> map,
  String key,
  List<T> values,
) {
  final name = text(map, key, truncate: false);
  for (final value in values) {
    if (name == value.name) return value;
  }
  throw UiBlockInvalidReason.outOfRange;
}

final _decimalString = RegExp(
  r'^(-?)(0|[1-9]\d*)(?:\.(\d+))?(?:[eE]([+-]?\d+))?$',
);

// Compare decimal values, ignoring only redundant zeroes and exponent spelling.
// This rejects strings that would silently round, overflow or become zero.
(String, int) _decimalParts(RegExpMatch match) {
  final fraction = match[3] ?? '';
  final digits = '${match[2]}$fraction'.replaceFirst(RegExp(r'^0+'), '');
  if (digits.isEmpty) return ('0', 0);
  final exponent = int.tryParse(match[4] ?? '0');
  if (exponent == null) throw UiBlockInvalidReason.outOfRange;
  final significant = digits.replaceFirst(RegExp(r'0+$'), '');
  return (
    '${match[1]}$significant',
    exponent - fraction.length + digits.length - significant.length,
  );
}

double number(Object? value) {
  if (value is String) {
    final match = _decimalString.firstMatch(value);
    if (match == null || match.end != value.length) {
      throw UiBlockInvalidReason.wrongType;
    }
    final parsed = double.tryParse(value);
    if (parsed == null ||
        !parsed.isFinite ||
        _decimalParts(match) !=
            _decimalParts(_decimalString.firstMatch(parsed.toString())!)) {
      throw UiBlockInvalidReason.outOfRange;
    }
    return parsed;
  }
  if (value is! num) throw UiBlockInvalidReason.wrongType;
  final result = value.toDouble();
  if (!result.isFinite) throw UiBlockInvalidReason.outOfRange;
  return result;
}

double? optionalNumber(Map<String, dynamic> map, String key) =>
    map.containsKey(key) ? number(map[key]) : null;

double? step(Map<String, dynamic> map) {
  final step = optionalNumber(map, 'step');
  if (step != null && step <= 0) throw UiBlockInvalidReason.outOfRange;
  return step;
}

void inRange(double value, double? min, double? max) {
  if ((min != null && value < min) || (max != null && value > max)) {
    throw UiBlockInvalidReason.outOfRange;
  }
}

bool boolean(Map<String, dynamic> map, String key) {
  if (!map.containsKey(key)) return false;
  final value = map[key];
  if (value is! bool) throw UiBlockInvalidReason.wrongType;
  return value;
}

final _idPattern = RegExp(r'^[a-z][a-z0-9_]{0,31}$');
String id(Map<String, dynamic> map, Set<String> ids) {
  final value = required(map, 'id');
  if (value is! String) throw UiBlockInvalidReason.wrongType;
  if (_idPattern.firstMatch(value)?.end != value.length || !ids.add(value)) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return value;
}
