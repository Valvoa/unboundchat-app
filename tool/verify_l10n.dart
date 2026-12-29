// SPDX-License-Identifier: MIT
// L10n Verification Tool for UnboundChat
// Validates translation completeness across all ARB files
//
// Usage:
//   dart run tool/verify_l10n.dart           # Default mode (warn if <90%)
//   dart run tool/verify_l10n.dart --report  # Report only, never fail
//   dart run tool/verify_l10n.dart --strict  # Fail on ANY missing key
//   dart run tool/verify_l10n.dart --strict-pending --check-order
//   dart run tool/verify_l10n.dart --sort
//   dart run tool/verify_l10n.dart --fix     # Auto-add missing keys with TODO
//   dart run tool/verify_l10n.dart --report-identical-to-english
//                                            # Report unapproved English matches

// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';

const String l10nDir = 'lib/l10n';
const String sourceLocale = 'en';
const String todoPrefix = '[TODO: Translate] ';
const double defaultThreshold = 0.90; // 90% coverage required
const String identicalAllowlistPath = 'tool/l10n_identical_allowlist.json';

class L10nVerifier {
  final bool strictMode;
  final bool strictPendingMode;
  final bool checkOrder;
  final bool sortMode;
  final bool reportOnly;
  final bool fixMode;

  /// Opt-in: list keys whose translation is byte-identical to the English
  /// source. Present-but-untranslated strings are invisible to every other
  /// check here, which only looks at key presence, `[TODO: Translate]`
  /// prefixes and empty values.
  ///
  /// Some identical values are correct (proper nouns, "OK", units). The
  /// reviewed allowlist records those exceptions; strict mode checks the rest.
  final bool identicalToEnglishReport;

  late Map<String, dynamic> sourceArb;
  late Set<String> sourceKeys;
  late Map<String, Map<String, dynamic>> allArbs;
  late Set<String> globalIdenticalAllowlist;
  late Map<String, Set<String>> localeIdenticalAllowlist;

  L10nVerifier({
    this.strictMode = false,
    this.strictPendingMode = false,
    this.checkOrder = false,
    this.sortMode = false,
    this.reportOnly = false,
    this.fixMode = false,
    this.identicalToEnglishReport = false,
  });

  Future<int> run() async {
    print('');
    print('L10n Verification');
    print('=================');

    if (fixMode && (sortMode || checkOrder || strictPendingMode)) {
      print(
        'ERROR: --fix is incompatible with --sort, --check-order and --strict-pending.',
      );
      return 1;
    }

    // Load all ARB files
    final arbFiles = await _loadArbFiles();
    if (arbFiles.isEmpty) {
      print('ERROR: No ARB files found in $l10nDir');
      return 1;
    }

    // Find source (English) file
    final sourceFile = arbFiles.firstWhere(
      (f) => f.path.endsWith('app_$sourceLocale.arb'),
      orElse: () =>
          throw Exception('Source file app_$sourceLocale.arb not found'),
    );

    if (sortMode || checkOrder) {
      final orderPassed = await _processArbOrder(arbFiles, sort: sortMode);
      // Report mode never fails, including on an order error.
      if (!orderPassed && !reportOnly) return 1;
      if (!strictMode &&
          !strictPendingMode &&
          !reportOnly &&
          !fixMode &&
          !identicalToEnglishReport) {
        return 0;
      }
    }

    return _verifyTranslations(sourceFile, arbFiles);
  }

  Future<int> _verifyTranslations(File sourceFile, List<File> arbFiles) async {
    sourceArb = await _parseArb(sourceFile);
    sourceKeys = _extractTranslationKeys(sourceArb);

    print('English keys: ${sourceKeys.length}');
    print('Languages: ${arbFiles.length}');
    print('');

    // Parse all other ARB files
    allArbs = {};
    for (final file in arbFiles) {
      final locale = _extractLocale(file.path);
      if (locale != sourceLocale) {
        allArbs[locale] = await _parseArb(file);
      }
    }

    final allowPending = strictPendingMode && !strictMode;
    final runStrictChecks = strictMode || strictPendingMode;

    final allowlist =
        jsonDecode(await File(identicalAllowlistPath).readAsString())
            as Map<String, dynamic>;
    globalIdenticalAllowlist = Set<String>.from(
      allowlist['global'] as List<dynamic>,
    );
    localeIdenticalAllowlist = (allowlist['locales'] as Map<String, dynamic>)
        .map(
          (locale, keys) => MapEntry(locale, Set<String>.from(keys as List)),
        );
    final identicalIssues =
        <String, ({Set<String> unapproved, Set<String> stale})>{};
    for (final entry in allArbs.entries) {
      identicalIssues[entry.key] = checkIdenticalAllowlist(
        sourceArb,
        entry.value,
        globalKeys: globalIdenticalAllowlist,
        localeKeys: localeIdenticalAllowlist[entry.key] ?? const {},
      );
    }
    final unknownLocales = localeIdenticalAllowlist.keys.toSet().difference(
      allArbs.keys.toSet(),
    );
    final staleGlobalKeys = staleGlobalAllowlistKeys(
      sourceArb,
      allArbs,
      globalIdenticalAllowlist,
    );

    // Analyze coverage
    final results = <String, _LocaleReport>{};
    final missingInAll = <String>{};
    var firstLocale = true;

    for (final entry in allArbs.entries) {
      final locale = entry.key;
      final arb = entry.value;
      final localeKeys = _extractTranslationKeys(arb);

      final missing = sourceKeys.difference(localeKeys);
      final extra = localeKeys.difference(sourceKeys);
      final todoCount = _countTodoStrings(arb);
      final emptyKeys = _emptyValueKeys(arb);

      results[locale] = _LocaleReport(
        locale: locale,
        totalKeys: sourceKeys.length,
        missingKeys: missing,
        extraKeys: extra,
        todoCount: todoCount,
        emptyKeys: emptyKeys,
      );

      if (firstLocale) {
        missingInAll.addAll(missing);
        firstLocale = false;
      } else {
        missingInAll.retainAll(missing);
      }
    }

    // Print coverage summary
    print('Coverage Summary:');
    final sortedResults = results.entries.toList()
      ..sort((a, b) => b.value.coverage.compareTo(a.value.coverage));

    for (final entry in sortedResults) {
      final r = entry.value;
      final coverageStr = (r.coverage * 100).toStringAsFixed(1).padLeft(5);
      final missingStr = r.missingKeys.length.toString();
      final extraStr = r.extraKeys.length.toString();
      final todoStr = r.todoCount.toString();
      final emptyStr = r.emptyKeys.length.toString();
      print(
        '  ${r.locale.padRight(6)}: $coverageStr% '
        '($missingStr missing, $extraStr extra, $todoStr TODO, '
        '$emptyStr empty)',
      );
    }

    // Empty or whitespace-only values render as blank UI text (e.g. blank
    // button labels), so surface them explicitly — including in the source.
    final sourceEmptyKeys = _emptyValueKeys(sourceArb);
    final emptyByLocale = <String, Set<String>>{
      if (sourceEmptyKeys.isNotEmpty) sourceLocale: sourceEmptyKeys,
      for (final entry in results.entries)
        if (entry.value.emptyKeys.isNotEmpty) entry.key: entry.value.emptyKeys,
    };
    if (emptyByLocale.isNotEmpty) {
      print('');
      print('Empty or whitespace-only values (render as blank UI text):');
      for (final entry in emptyByLocale.entries) {
        for (final key in entry.value.take(10)) {
          print('  - ${entry.key}: $key');
        }
        if (entry.value.length > 10) {
          print('  - ${entry.key}: ... and ${entry.value.length - 10} more');
        }
      }
    }

    // Print keys missing in ALL languages
    if (allowPending) {
      print('');
      print('Pending translation: ${missingInAll.length} keys');
      for (final key in missingInAll.toList()..sort()) {
        print('  - $key');
      }
    } else if (missingInAll.isNotEmpty) {
      print('');
      print('Missing keys in ALL languages (add these first):');
      for (final key in missingInAll.take(10)) {
        print('  - $key');
      }
      if (missingInAll.length > 10) {
        print('  ... and ${missingInAll.length - 10} more');
      }
    }

    // Calculate totals
    final totalMissing = results.values.fold<int>(
      0,
      (sum, r) => sum + r.missingKeys.length,
    );
    final pendingOmissions = allowPending
        ? missingInAll.length * results.length
        : 0;
    final requiredMissing = totalMissing - pendingOmissions;
    final totalTodo = results.values.fold<int>(
      0,
      (sum, r) => sum + r.todoCount,
    );
    final totalExtra = results.values.fold<int>(
      0,
      (sum, r) => sum + r.extraKeys.length,
    );
    final totalEmpty = emptyByLocale.values.fold<int>(
      0,
      (sum, keys) => sum + keys.length,
    );

    print('');
    final issueCount = requiredMissing + totalExtra + totalTodo + totalEmpty;
    if (issueCount > 0) {
      print('⚠️  $issueCount l10n issues found');
    } else if (pendingOmissions == 0) {
      print('✓  All translations complete!');
    }

    // Auto-fix mode - fix ALL missing keys in each language
    if (fixMode && totalMissing > 0) {
      print('');
      print('Fixing missing keys...');
      var totalFixed = 0;
      for (final entry in results.entries) {
        if (entry.value.missingKeys.isNotEmpty) {
          await _fixMissingKeysForLocale(entry.key, entry.value.missingKeys);
          totalFixed += entry.value.missingKeys.length;
        }
      }
      print(
        '✓  Fixed $totalFixed missing keys across ${results.length} languages',
      );
    }

    if (identicalToEnglishReport) {
      _printIdenticalToEnglishReport(identicalIssues);
    }

    // Determine exit code
    if (reportOnly || (identicalToEnglishReport && !runStrictChecks)) {
      return 0;
    }

    if (runStrictChecks) {
      final unapprovedCount = identicalIssues.values.fold<int>(
        0,
        (sum, issue) => sum + issue.unapproved.length,
      );
      final staleCount = identicalIssues.values.fold<int>(
        0,
        (sum, issue) => sum + issue.stale.length,
      );
      // Fail on ANY missing, orphaned, placeholder, or empty translation.
      if (requiredMissing > 0 ||
          totalExtra > 0 ||
          totalTodo > 0 ||
          totalEmpty > 0 ||
          unapprovedCount > 0 ||
          staleCount > 0 ||
          staleGlobalKeys.isNotEmpty ||
          unknownLocales.isNotEmpty) {
        print('');
        print('STRICT MODE: Failing due to translation or allowlist issues');
        for (final entry in identicalIssues.entries) {
          if (entry.value.unapproved.isNotEmpty) {
            print(
              '  ${entry.key}: unapproved English matches: ${entry.value.unapproved.toList()..sort()}',
            );
          }
          if (entry.value.stale.isNotEmpty) {
            print(
              '  ${entry.key}: stale allowlist entries: ${entry.value.stale.toList()..sort()}',
            );
          }
        }
        if (unknownLocales.isNotEmpty) {
          print(
            '  unknown allowlist locales: ${unknownLocales.toList()..sort()}',
          );
        }
        if (staleGlobalKeys.isNotEmpty) {
          print(
            '  stale global allowlist entries: ${staleGlobalKeys.toList()..sort()}',
          );
        }
        if (totalExtra > 0) {
          for (final r in results.values.where((r) => r.extraKeys.isNotEmpty)) {
            print('  ${r.locale}: ${r.extraKeys.length} extra keys');
            for (final key in r.extraKeys.take(5)) {
              print('    - $key');
            }
          }
        }
        if (totalTodo > 0) {
          for (final r in results.values.where((r) => r.todoCount > 0)) {
            print('  ${r.locale}: ${r.todoCount} TODO translations');
          }
        }
        return 1;
      }
      return 0;
    }

    // Default mode: empty values are user-visible defects (blank labels),
    // so they fail regardless of coverage.
    if (totalEmpty > 0) {
      print('');
      print('Failing due to $totalEmpty empty or whitespace-only values');
      return 1;
    }

    // Default mode: fail if any language below threshold
    final belowThreshold = results.values.where(
      (r) => r.coverage < defaultThreshold,
    );

    if (belowThreshold.isNotEmpty) {
      print('');
      print('Languages below ${(defaultThreshold * 100).toInt()}% coverage:');
      for (final r in belowThreshold) {
        print('  - ${r.locale}: ${(r.coverage * 100).toStringAsFixed(1)}%');
      }
      return 1;
    }

    return 0;
  }

  Future<List<File>> _loadArbFiles() async {
    final dir = Directory(l10nDir);
    if (!await dir.exists()) {
      return [];
    }

    final files = <File>[];
    await for (final entity in dir.list()) {
      if (entity is File && entity.path.endsWith('.arb')) {
        files.add(entity);
      }
    }

    return files..sort((a, b) => a.path.compareTo(b.path));
  }

  Future<Map<String, dynamic>> _parseArb(File file) async {
    final content = await file.readAsString();
    return jsonDecode(content) as Map<String, dynamic>;
  }

  Set<String> _extractTranslationKeys(Map<String, dynamic> arb) {
    return arb.keys
        .where((k) => !k.startsWith('@') && !k.startsWith('@@'))
        .toSet();
  }

  String _extractLocale(String path) {
    // Extract locale from path like "lib/l10n/app_de.arb" -> "de"
    // or "lib/l10n/app_zh_TW.arb" -> "zh_TW"
    final filename = path.split(Platform.pathSeparator).last;
    final match = RegExp(r'app_(.+)\.arb').firstMatch(filename);
    return match?.group(1) ?? 'unknown';
  }

  Set<String> _emptyValueKeys(Map<String, dynamic> arb) {
    return arb.entries
        .where(
          (entry) =>
              !entry.key.startsWith('@') &&
              entry.value is String &&
              (entry.value as String).trim().isEmpty,
        )
        .map((entry) => entry.key)
        .toSet();
  }

  /// Keys whose value in [target] is exactly the value in [source].
  ///
  /// Pure and static so it can be unit-tested without touching `lib/l10n`.
  static Set<String> identicalToSourceKeys(
    Map<String, dynamic> source,
    Map<String, dynamic> target,
  ) {
    final identical = <String>{};
    for (final entry in target.entries) {
      if (entry.key.startsWith('@')) continue;
      final value = entry.value;
      if (value is! String) continue;
      if (value.trim().isEmpty) continue;
      if (value.startsWith(todoPrefix)) continue;
      if (source[entry.key] == value) identical.add(entry.key);
    }
    return identical;
  }

  /// Splits matching strings into unapproved values and obsolete exceptions.
  static ({Set<String> unapproved, Set<String> stale}) checkIdenticalAllowlist(
    Map<String, dynamic> source,
    Map<String, dynamic> target, {
    required Set<String> globalKeys,
    required Set<String> localeKeys,
  }) {
    final identical = identicalToSourceKeys(source, target);
    return (
      unapproved: identical.difference(globalKeys).difference(localeKeys),
      stale: {
        for (final key in globalKeys)
          if (!source.containsKey(key)) key,
        for (final key in localeKeys)
          if (!identical.contains(key)) key,
      },
    );
  }

  /// Global exceptions must still match English in at least one locale.
  static Set<String> staleGlobalAllowlistKeys(
    Map<String, dynamic> source,
    Map<String, Map<String, dynamic>> targets,
    Set<String> globalKeys,
  ) {
    final stillIdentical = <String>{
      for (final target in targets.values)
        ...identicalToSourceKeys(source, target),
    };
    return globalKeys.difference(stillIdentical);
  }

  void _printIdenticalToEnglishReport(
    Map<String, ({Set<String> unapproved, Set<String> stale})> issues,
  ) {
    final byLocale = <String, Set<String>>{};
    for (final entry in issues.entries) {
      if (entry.value.unapproved.isNotEmpty) {
        byLocale[entry.key] = entry.value.unapproved;
      }
    }

    print('');
    print('Unapproved identical-to-English values:');
    if (byLocale.isEmpty) {
      print('  none');
    } else {
      final sorted = byLocale.entries.toList()
        ..sort((a, b) => b.value.length.compareTo(a.value.length));
      for (final entry in sorted) {
        final sample = (entry.value.toList()..sort()).take(5).join(', ');
        print(
          '  ${entry.key.padRight(6)}: ${entry.value.length} keys  '
          '(e.g. $sample)',
        );
      }
    }

    final affected = <String>{for (final keys in byLocale.values) ...keys};
    final total = byLocale.values.fold<int>(
      0,
      (sum, keys) => sum + keys.length,
    );
    print('');
    print(
      'Identical-to-English: $total values, ${affected.length} distinct keys, '
      '${byLocale.length} locales',
    );
    print('Strict mode fails on these values and stale allowlist entries.');
  }

  int _countTodoStrings(Map<String, dynamic> arb) {
    var count = 0;
    for (final entry in arb.entries) {
      if (!entry.key.startsWith('@') &&
          entry.value is String &&
          (entry.value as String).startsWith(todoPrefix)) {
        count++;
      }
    }
    return count;
  }

  Future<void> _fixMissingKeysForLocale(
    String locale,
    Set<String> missingKeys,
  ) async {
    final file = File('$l10nDir/app_$locale.arb');
    if (!await file.exists()) return;

    final content = await file.readAsString();
    final arb = jsonDecode(content) as Map<String, dynamic>;

    for (final key in missingKeys) {
      // Get the English value
      final englishValue = sourceArb[key];
      if (englishValue is String) {
        arb[key] = '$todoPrefix$englishValue';
      }

      // Copy metadata if exists
      final metaKey = '@$key';
      if (sourceArb.containsKey(metaKey) && !arb.containsKey(metaKey)) {
        arb[metaKey] = sourceArb[metaKey];
      }
    }

    // Write back with proper formatting
    const encoder = JsonEncoder.withIndent('    ');
    await file.writeAsString('${encoder.convert(arb)}\n');
  }
}

Future<bool> _processArbOrder(List<File> files, {required bool sort}) async {
  final rewrites = <File, String>{};
  var ordered = true;
  for (final file in files) {
    final bytes = await file.readAsBytes();
    final content = utf8.decode(bytes);
    final arb = jsonDecode(content) as Map<String, dynamic>;
    final entries = _arbMembers(content);
    final sorted = [...entries]
      ..sort((a, b) {
        final comparison = _compareArbKeys(a.key, b.key, arb);
        // Keep repeated keys in their original relative order, so the last
        // value still wins when read as a JSON map.
        return comparison == 0 ? a.start.compareTo(b.start) : comparison;
      });
    var firstDifference = -1;
    var differenceCount = 0;
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].start == sorted[i].start) continue;
      if (firstDifference == -1) firstDifference = i;
      differenceCount++;
    }
    if (firstDifference == -1) continue;
    if (!sort) {
      ordered = false;
      print(
        '${file.path}: ${entries[firstDifference].key} is the first '
        'out-of-order key (expected ${sorted[firstDifference].key}; '
        '$differenceCount keys out of place)',
      );
      continue;
    }

    final rewritten = StringBuffer();
    // Dart's UTF-8 decoder consumes a leading BOM.
    if (bytes.length >= 3 &&
        bytes[0] == 0xef &&
        bytes[1] == 0xbb &&
        bytes[2] == 0xbf) {
      rewritten.write('\uFEFF');
    }
    var cursor = 0;
    for (var i = 0; i < entries.length; i++) {
      rewritten
        ..write(content.substring(cursor, entries[i].start))
        ..write(content.substring(sorted[i].start, sorted[i].end));
      cursor = entries[i].end;
    }
    rewritten.write(content.substring(cursor));
    rewrites[file] = rewritten.toString();
  }
  if (sort) {
    for (final entry in rewrites.entries) {
      await entry.key.writeAsString(entry.value);
    }
    print('Sorted ${rewrites.length} of ${files.length} ARB files.');
  } else if (ordered) {
    print('All ${files.length} ARB files are in canonical order.');
  }
  return ordered;
}

int _compareArbKeys(String a, String b, Map<String, dynamic> arb) {
  int group(String key) {
    if (key == '@@locale') return 0;
    if (key.startsWith('@@')) return 1;
    if (!key.startsWith('@') || arb.containsKey(key.substring(1))) return 2;
    return 3;
  }

  String messageKey(String key) => key.startsWith('@') ? key.substring(1) : key;

  final aGroup = group(a);
  final groupOrder = aGroup.compareTo(group(b));
  if (groupOrder != 0) return groupOrder;
  if (aGroup != 2) return a.compareTo(b);

  final messageOrder = messageKey(a).compareTo(messageKey(b));
  if (messageOrder != 0) return messageOrder;
  return (a.startsWith('@') ? 1 : 0).compareTo(b.startsWith('@') ? 1 : 0);
}

final _jsonTokens = RegExp(r'"(?:[^"\\]|\\.)*"|[{}\[\],]|[^\s"{}\[\],]+');
typedef _ArbMember = ({String key, int start, int end});

/// Split a validated JSON object into top-level members without re-encoding
/// their keys or values. Whitespace and separators between members stay in
/// their original slots, including the final newline if there is one.
List<_ArbMember> _arbMembers(String content) {
  final entries = <_ArbMember>[];
  var depth = 0;
  RegExpMatch? key;
  var end = 0;
  for (final token in _jsonTokens.allMatches(content)) {
    final text = token[0]!;
    if (depth == 1 && (text == ',' || text == '}') && key != null) {
      entries.add((
        key: jsonDecode(key[0]!) as String,
        start: key.start,
        end: end,
      ));
      key = null;
    } else if (depth == 1 && key == null && text.startsWith('"')) {
      key = token;
    }
    if (text == '{' || text == '[') depth++;
    if (text == '}' || text == ']') depth--;
    end = token.end;
  }
  return entries;
}

class _LocaleReport {
  final String locale;
  final int totalKeys;
  final Set<String> missingKeys;
  final Set<String> extraKeys;
  final int todoCount;
  final Set<String> emptyKeys;

  _LocaleReport({
    required this.locale,
    required this.totalKeys,
    required this.missingKeys,
    required this.extraKeys,
    required this.todoCount,
    this.emptyKeys = const {},
  });

  double get coverage => (totalKeys - missingKeys.length) / totalKeys;
}

void main(List<String> args) async {
  final strictMode = args.contains('--strict');
  final reportOnly = args.contains('--report');
  final fixMode = args.contains('--fix');
  final identicalToEnglishReport = args.contains(
    '--report-identical-to-english',
  );

  if (args.contains('--help') || args.contains('-h')) {
    print('''
L10n Verification Tool

Usage: dart run tool/verify_l10n.dart [options]

Options:
  --report    Report only, never fail (for /verify workflow)
  --strict    Fail on ANY missing translation key
  --strict-pending
              Apply strict checks, but allow and list keys missing from
              every non-English ARB. Passing --strict as well requires every
              key. Message syntax is checked by flutter gen-l10n.
  --check-order
              Check canonical ARB order. Can be combined with --strict or
              --strict-pending.
  --sort      Rewrite ARBs into canonical order, preserving entry text.
  The three modes above are incompatible with --fix.
  --fix       Auto-add missing keys with [TODO: Translate] prefix
  --report-identical-to-english
              List English matches that are not on the reviewed allowlist.
              On its own this reports without failing; --strict gates them.
  --help, -h  Show this help message

Canonical ARB order:
  @@locale first, then other @@ keys. Sort message keys by Dart String.compareTo
  (case-sensitive UTF-16 code-unit order), with each @key immediately after
  its message. Sort the other @@ keys by the same comparison. Put orphaned
  @key entries last, sorted by key name.

Exit codes:
  0  All checks passed (or --report mode)
  1  Translation, allowlist or ARB order issues found

Examples:
  dart run tool/verify_l10n.dart           # Default: fail if <90% coverage
  dart run tool/verify_l10n.dart --report  # Just show status
  dart run tool/verify_l10n.dart --strict  # Fail on any missing key
  dart run tool/verify_l10n.dart --fix     # Add missing keys with TODO
  dart run tool/verify_l10n.dart --report-identical-to-english
''');
    exit(0);
  }

  final verifier = L10nVerifier(
    strictMode: strictMode,
    strictPendingMode: args.contains('--strict-pending'),
    checkOrder: args.contains('--check-order'),
    sortMode: args.contains('--sort'),
    reportOnly: reportOnly,
    fixMode: fixMode,
    identicalToEnglishReport: identicalToEnglishReport,
  );

  final exitCode = await verifier.run();
  exit(exitCode);
}
