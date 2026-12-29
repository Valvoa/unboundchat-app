// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/icon_classifier/icon_features.dart';
import 'package:unboundchat/services/icon_classifier/unicode_normalization.dart';

void main() {
  test('word bigrams preserve order and compact bigrams get extra weight', () {
    final forward = iconFeatures('new york', buckets: 65536, seed: 42);
    final reverse = iconFeatures('york new', buckets: 65536, seed: 42);
    final bigram = iconHash('b:new york', 42) % 65536;
    expect(forward.where((f) => f == bigram), hasLength(2));
    expect(reverse, isNot(contains(bigram)));
    final chinese = iconFeatures('中文', buckets: 65536, seed: 42);
    final pair = iconHash('c:中文', 42) % 65536;
    expect(chinese.where((f) => f == pair), hasLength(3));
  });

  test('compact scripts retain meaningful one- and two-scalar units', () {
    List<int> features(String title) =>
        iconFeatures(title, buckets: 65536, seed: 42);
    int gram(String value) => iconHash('c:$value', 42) % 65536;
    expect(features('中文'), containsAll([gram('中'), gram('文'), gram('中文')]));
    expect(features('ギター'), containsAll([gram('ギタ'), gram('ター')]));
    expect(features('기타'), contains(gram('기타')));
    expect(features('ภาษาไทย'), contains(gram('ภา')));
    expect(features('ภาษาไทย'), isNot(contains(gram('ภ'))));
    expect(features('中文'), isNot(contains(gram('<'))));
  });

  test('CJK short grams outweigh sparse long grams without boundary units', () {
    final features = iconFeatures('中文旅行計画', buckets: 65536, seed: 42);
    int count(String gram) =>
        features.where((f) => f == iconHash('c:$gram', 42) % 65536).length;
    expect(count('中'), 2);
    expect(count('中文'), 3);
    expect(count('中文旅'), 1);
    expect(count('中文旅行'), 0);
    expect(count('<'), 0);
    expect(count('<中'), 0);
  });

  test(
    'NFC handles marks, Hangul, reordered marks and composition exclusions',
    () {
      expect(normalizeIconTitle('CAFE\u0301'), 'café');
      expect(normalizeIconTitle('\u1100\u1161\u11a8'), '각');
      expect(normalizeIconTitle('a\u0315\u0300'), 'à\u0315');
      expect(normalizeIconTitle('\u0344'), '\u0308\u0301');
      expect(normalizeIconTitle('\u212b'), 'å');
      expect(
        normalizeIconTitle('किताब العربية ภาษาไทย 中文'),
        'किताब العربية ภาษาไทย 中文',
      );
    },
  );

  test('shared feature hashes match independently worked FNV-1a vectors', () {
    expect(iconHash('hello', 0), 1335831723);
    expect(iconHash('hello', 42), 2085072277);
    expect(iconFeatures('Cat', buckets: 1024, seed: 42), [
      762,
      762,
      762,
      762,
      70,
      694,
      24,
      206,
      464,
      707,
    ]);
    expect(
      iconFeatures('CAFÉ', buckets: 65536, seed: 42),
      iconFeatures('cafe\u0301', buckets: 65536, seed: 42),
    );
    expect(iconWords('Hello, world! 你好。שלום'), [
      'hello',
      'world',
      '你好',
      'שלום',
    ]);
    expect(iconFeatures('   ', buckets: 1024, seed: 42), isEmpty);
    expect(iconFeatures('🐕', buckets: 1024, seed: 42), isEmpty);
  });
}
