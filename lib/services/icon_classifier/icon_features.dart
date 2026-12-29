// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'unicode_normalization.dart';

/// Seeded FNV-1a on UTF-8, with explicit unsigned 32-bit wraparound.
int iconHash(String value, int seed) {
  var hash = 0x811c9dc5 ^ seed;
  for (final byte in utf8.encode(value)) {
    hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
  }
  return hash;
}

/// Punctuation splits words; scripts without spaces keep their character grams.
List<String> iconWords(String title) {
  final words = <String>[];
  final word = <int>[];
  for (final rune in normalizeIconTitle(title).runes) {
    if (isIconWordRune(rune)) {
      word.add(rune);
    } else if (word.isNotEmpty) {
      words.add(String.fromCharCodes(word));
      word.clear();
    }
  }
  if (word.isNotEmpty) words.add(String.fromCharCodes(word));
  return words;
}

/// Word unigrams and scalar n-grams, including short units in compact scripts.
/// Namespaces prevent a whole word colliding with its own character gram.
List<int> iconFeatures(
  String title, {
  required int buckets,
  required int seed,
}) {
  final features = <int>[];
  final words = iconWords(title);
  for (var i = 1; i < words.length; i++) {
    final feature = iconHash('b:${words[i - 1]} ${words[i]}', seed) % buckets;
    features.addAll([feature, feature]);
  }
  for (final word in words) {
    final whole = iconHash('w:$word', seed) % buckets;
    features.addAll([whole, whole, whole, whole]);
    final marked = [60, ...word.runes, 62];
    final minimum = word.runes
        .map(_minimumGram)
        .reduce((first, second) => first < second ? first : second);
    for (var start = 0; start < marked.length; start++) {
      for (
        var length = minimum;
        length <= (minimum == 1 ? 3 : 5) && start + length <= marked.length;
        length++
      ) {
        if (length < 3 &&
            (start == 0 ||
                start + length == marked.length ||
                (_minimumGram(marked[start]) > length &&
                    (length == 1 ||
                        _minimumGram(marked[start + 1]) > length)))) {
          continue;
        }
        final gram = String.fromCharCodes(
          marked.sublist(start, start + length),
        );
        final feature = iconHash('c:$gram', seed) % buckets;
        features.add(feature);
        // Compact scripts need reusable units more than long, sparse strings.
        if (minimum == 1 && length <= 2) features.add(feature);
        if (minimum == 1 && length == 2) features.add(feature);
        if (minimum == 2 && length == 2) features.add(feature);
      }
    }
  }
  return features;
}

int _minimumGram(int rune) {
  if (rune >= 0x3040 && rune <= 0x31ff ||
      rune >= 0x3400 && rune <= 0x9fff ||
      rune >= 0x20000 && rune <= 0x3134f ||
      rune >= 0x1100 && rune <= 0x11ff ||
      rune >= 0xac00 && rune <= 0xd7af) {
    return 1;
  }
  return rune >= 0x0e00 && rune <= 0x0e7f ? 2 : 3;
}
