// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/services/icon_classifier/icon_features.dart';
import 'package:unboundchat/services/icon_classifier/unicode_normalization.dart';

const iconTrainingSeed = 17642;
const iconDatasetPath = 'tool/icon_classifier/data/titles.jsonl.gz';

/// Synthetic row with a preserved split and an optional generation cohort.
final class IconExample {
  const IconExample(
    this.locale,
    this.key,
    this.title,
    this.split, {
    this.cohort = 'old',
    bool? wasGeneric,
  }) : wasGeneric = wasGeneric ?? (key == null);
  factory IconExample.fromJson(Map<String, dynamic> row) => IconExample(
    row['locale'] as String,
    row['key'] as String?,
    row['title'] as String,
    row['split'] as String,
    cohort: row['cohort'] as String? ?? 'old',
    wasGeneric: row['wasGeneric'] as bool? ?? row['key'] == null,
  );
  final String locale;
  final String? key;
  final String title;
  final String split;
  final String cohort;
  final bool wasGeneric;
  Map<String, dynamic> toJson() => {
    'locale': locale,
    'key': key,
    'title': title,
    'split': split,
    'cohort': cohort,
    'wasGeneric': wasGeneric,
  };
}

List<IconExample> readIconDataset([String path = iconDatasetPath]) =>
    const LineSplitter()
        .convert(utf8.decode(gzip.decode(File(path).readAsBytesSync())))
        .where((line) => line.isNotEmpty)
        .map(
          (line) =>
              IconExample.fromJson(jsonDecode(line) as Map<String, dynamic>),
        )
        .toList();

void writeIconDataset(List<IconExample> rows, [String path = iconDatasetPath]) {
  File(path).writeAsBytesSync(
    gzip.encode(
      utf8.encode(
        '${rows.map((row) => jsonEncode(row.toJson())).join('\n')}\n',
      ),
    ),
  );
}

/// Deduplication is global across labels AND languages to avoid split leakage.
/// Exactly 10% (rounded) of topical rows per language are held out. Half of
/// that held-out set calibrates; the other half is untouched final evaluation.
List<IconExample> splitIconDataset(List<IconExample> input) {
  final seen = <String>{};
  final byLocale = <String, List<IconExample>>{};
  for (final row in input) {
    final title = iconWords(row.title).join(' ');
    if (title.isEmpty || !seen.add(title)) continue;
    byLocale.putIfAbsent(row.locale, () => []).add(row);
  }
  final result = <IconExample>[];
  for (final locale in byLocale.keys.toList()..sort()) {
    final topical = byLocale[locale]!.where((row) => row.key != null).toList();
    final generic = byLocale[locale]!.where((row) => row.key == null).toList();
    int compare(IconExample a, IconExample b) {
      final first = normalizeIconTitle(a.title).trim();
      final second = normalizeIconTitle(b.title).trim();
      final hashOrder = iconHash(
        first,
        iconTrainingSeed,
      ).compareTo(iconHash(second, iconTrainingSeed));
      return hashOrder == 0 ? first.compareTo(second) : hashOrder;
    }

    topical.sort(compare);
    generic.sort(compare);
    final heldOut = (topical.length * 0.1).round();
    for (var i = 0; i < topical.length; i++) {
      final row = topical[i];
      result.add(
        IconExample(
          locale,
          row.key,
          row.title,
          i >= heldOut
              ? 'train'
              : i.isEven
              ? 'calibration'
              : 'test',
        ),
      );
    }
    for (var i = 0; i < generic.length; i++) {
      final row = generic[i];
      result.add(
        IconExample(locale, null, row.title, i.isEven ? 'calibration' : 'test'),
      );
    }
  }
  return result;
}

/// New generic training examples cannot overlap any original split.
List<IconExample> prepareIconRejectExamples(
  List<IconExample> base,
  List<IconExample> extra,
) {
  final seen = {for (final row in base) iconWords(row.title).join(' ')};
  final counts = <String, int>{};
  final result = <IconExample>[];
  for (final row in extra) {
    if (row.key != null || (counts[row.locale] ?? 0) >= 100) continue;
    final title = iconWords(row.title).join(' ');
    if (title.isEmpty || !seen.add(title)) continue;
    result.add(IconExample(row.locale, null, row.title, 'train'));
    counts[row.locale] = (counts[row.locale] ?? 0) + 1;
  }
  return result;
}

/// Refuse training leakage even if a generated file was edited externally.
void validateIconRejectExamples(
  List<IconExample> base,
  List<IconExample> rejects,
) {
  if (rejects.isEmpty) throw StateError('No independent generic training rows');
  final seen = {for (final row in base) iconWords(row.title).join(' ')};
  for (final row in rejects) {
    final title = iconWords(row.title).join(' ');
    if (row.key != null ||
        row.split != 'train' ||
        title.isEmpty ||
        !seen.add(title)) {
      throw StateError('Generic training data overlaps or has invalid labels');
    }
  }
}

/// Bound each generated topic/language group after global deduplication.
/// Recompute the split after trimming so each language still holds out 10%.
List<IconExample> prepareGeneratedIconDataset(List<IconExample> input) {
  final counts = <String, int>{};
  final bounded = <IconExample>[];
  for (final row in splitIconDataset(input)) {
    final group = '${row.locale}:${row.key ?? 'generic'}';
    final count = counts[group] ?? 0;
    if (count >= (row.key == null ? 100 : 15)) continue;
    counts[group] = count + 1;
    bounded.add(row);
  }
  return splitIconDataset(bounded);
}

/// Add training coverage while keeping the original held-out rows immutable.
List<IconExample> appendIconTrainingExamples(
  List<IconExample> base,
  List<IconExample> extra, {
  Iterable<String> excludedTitles = const [],
}) {
  String identity(String title) => iconWords(title).join(' ');
  final seen = {
    ...base.map((row) => identity(row.title)),
    ...excludedTitles.map(identity),
  };
  final counts = <String, int>{};
  for (final row in base) {
    final group = '${row.locale}:${row.key}';
    counts[group] = (counts[group] ?? 0) + 1;
  }
  final result = [...base];
  for (final row in extra) {
    if (row.key == null) continue;
    final group = '${row.locale}:${row.key}';
    if ((counts[group] ?? 0) >= 15) continue;
    final title = identity(row.title);
    if (title.isEmpty || !seen.add(title)) continue;
    result.add(IconExample(row.locale, row.key, row.title, 'train'));
    counts[group] = (counts[group] ?? 0) + 1;
  }
  return result;
}
