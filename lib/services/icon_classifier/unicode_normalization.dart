// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'unicode_tables.dart' as data;

List<int> _unpack(String packed) {
  final result = <int>[];
  var value = 0;
  var shift = 0;
  for (final byte in base64Decode(packed)) {
    value |= (byte & 127) << shift;
    if (byte < 128) {
      result.add(value);
      value = 0;
      shift = 0;
    } else {
      shift += 7;
    }
  }
  return result;
}

final _decompositions = () {
  final packed = _unpack(data.canonicalDecompositions);
  final result = <int, List<int>>{};
  for (var i = 0; i < packed.length;) {
    final code = packed[i++];
    final length = packed[i++];
    result[code] = packed.sublist(i, i + length);
    i += length;
  }
  return result;
}();
final _combining = () {
  final packed = _unpack(data.combiningClasses);
  return {for (var i = 0; i < packed.length; i += 2) packed[i]: packed[i + 1]};
}();
final _compositions = () {
  final packed = _unpack(data.canonicalCompositions);
  return {
    for (var i = 0; i < packed.length; i += 3)
      (packed[i] << 21) | packed[i + 1]: packed[i + 2],
  };
}();
final _wordRanges = _unpack(data.wordRanges);

/// Unicode letters, marks and numbers form words in every app locale.
bool isIconWordRune(int rune) {
  var lo = 0;
  var hi = _wordRanges.length ~/ 2;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    if (rune < _wordRanges[mid * 2]) {
      hi = mid;
    } else if (rune > _wordRanges[mid * 2 + 1]) {
      lo = mid + 1;
    } else {
      return true;
    }
  }
  return false;
}

void _decompose(int rune, List<int> output) {
  final syllable = rune - 0xac00;
  if (syllable >= 0 && syllable < 11172) {
    output.add(0x1100 + syllable ~/ 588);
    output.add(0x1161 + (syllable % 588) ~/ 28);
    final tail = syllable % 28;
    if (tail != 0) output.add(0x11a7 + tail);
    return;
  }
  final parts = _decompositions[rune];
  if (parts == null) {
    output.add(rune);
  } else {
    for (final part in parts) {
      _decompose(part, output);
    }
  }
}

int? _compose(int first, int second) {
  final leading = first - 0x1100;
  final vowel = second - 0x1161;
  if (leading >= 0 && leading < 19 && vowel >= 0 && vowel < 21) {
    return 0xac00 + (leading * 21 + vowel) * 28;
  }
  final syllable = first - 0xac00;
  final tail = second - 0x11a7;
  if (syllable >= 0 &&
      syllable < 11172 &&
      syllable % 28 == 0 &&
      tail > 0 &&
      tail < 28) {
    return first + tail;
  }
  return _compositions[(first << 21) | second];
}

/// NFC followed by lowercase, shared by generation, training and inference.
/// Work is bounded to 256 input scalars because titles are short UI labels.
String normalizeIconTitle(String title) {
  final decomposed = <int>[];
  for (final rune in title.runes.take(256)) {
    _decompose(rune, decomposed);
  }
  for (var i = 1; i < decomposed.length; i++) {
    final cc = _combining[decomposed[i]] ?? 0;
    if (cc == 0) continue;
    var j = i;
    while (j > 0 && (_combining[decomposed[j - 1]] ?? 0) > cc) {
      final swap = decomposed[j];
      decomposed[j] = decomposed[j - 1];
      decomposed[--j] = swap;
    }
  }
  if (decomposed.isEmpty) return '';
  final result = <int>[decomposed.first];
  var starter = 0;
  var lastClass = _combining[decomposed.first] ?? 0;
  for (final rune in decomposed.skip(1)) {
    final cc = _combining[rune] ?? 0;
    final composed = _compose(result[starter], rune);
    if (composed != null && (lastClass == 0 || lastClass < cc)) {
      result[starter] = composed;
    } else {
      if (cc == 0) starter = result.length;
      result.add(rune);
      lastClass = cc;
    }
  }
  return String.fromCharCodes(result).toLowerCase();
}
