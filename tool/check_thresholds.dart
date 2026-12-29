// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'check_thresholds/size_policy.dart';
import 'log_hygiene/rules.dart';

const debugPrintMetric = 'debugPrintCount';
const rawPrintMetric = 'rawPrintCount';
const silentCatchMetric = 'silentCatchCount';
const documentedSilentCatchMetric = 'documentedSilentCatchCount';
const scaffoldMessengerMetric = 'scaffoldMessengerDirectCalls';
const largeFileMetric = 'largeFileCount';
const statefulSingletonMetric = 'statefulSingletonCount';
const l10nTodoMetric = 'l10nTodoCount';
const coverageGlobalMetric = 'coverageGlobalPercent';
const coverageGeneratedMetric = 'coverageGeneratedLines';
const coverageAbsentFileMetric = 'coverageAbsentFileCount';
const coveragePerFileMetric = 'coveragePerFile';

const standardMetricNames = <String>[
  debugPrintMetric,
  rawPrintMetric,
  silentCatchMetric,
  documentedSilentCatchMetric,
  ...logHygieneMetricNames,
  scaffoldMessengerMetric,
  largeFileMetric,
  statefulSingletonMetric,
  l10nTodoMetric,
];

const coverageMetricNames = <String>[
  coverageGlobalMetric,
  coverageGeneratedMetric,
  coverageAbsentFileMetric,
  coveragePerFileMetric,
];

const _displayNames = <String, String>{
  debugPrintMetric: 'debugPrint() calls',
  rawPrintMetric: 'print() calls',
  silentCatchMetric: 'Silent catch (_) blocks',
  documentedSilentCatchMetric: 'Documented silent catch (_) blocks',
  logEventRegistryViolations: logEventRegistryViolations,
  logFieldLiteralViolations: logFieldLiteralViolations,
  errorCodeRegistryViolations: errorCodeRegistryViolations,
  legacyStructuredEmitterCalls: legacyStructuredEmitterCalls,
  legacyLogCallCount: 'Legacy prose log calls',
  proseInterpolationRisk: proseInterpolationRisk,
  unhandledCatchCount: unhandledCatchCount,
  silentErrorBranchCount: silentErrorBranchCount,
  unusedLogHygieneExemptions: 'Unused log-hygiene exemptions',
  scaffoldMessengerMetric: 'Direct ScaffoldMessenger.of() calls',
  largeFileMetric: 'Files > 1,500 lines',
  statefulSingletonMetric: 'Stateful singletons',
  l10nTodoMetric: 'L10n [TODO: Translate]',
  coverageGlobalMetric: 'Coverage % (global)',
  coverageGeneratedMetric: 'Coverage lines (generated, excluded)',
  coverageAbsentFileMetric: 'Coverage files (absent from LCOV)',
  coveragePerFileMetric: 'Coverage % (per-file)',
};

// This single definition is shared by the source inventory and LCOV parser.
// Keep the localization match under lib/l10n so the hand-written
// app_localizations_provider.dart remains measurable.
final _generatedCoveragePattern = RegExp(
  r'\.g\.dart$|[\\/]l10n[\\/]app_localizations(?:_[^\\/]*)?\.dart$|'
  r'[\\/]bip39_wordlist\.dart$',
  caseSensitive: false,
);

final _excludePatterns = <RegExp>[_generatedCoveragePattern];

final _logCallExemptPatterns = <RegExp>[
  RegExp(r'[\\/]logging[\\/]app_logger(?:\.dart|[\\/])', caseSensitive: false),
  RegExp(r'[\\/]logging[\\/]log_cleanup_service\.dart', caseSensitive: false),
  RegExp(
    r'[\\/]backup[\\/]backup_scheduler_isolate\.dart',
    caseSensitive: false,
  ),
  RegExp(r'[\\/]debug_control[\\/]session_logger\.dart', caseSensitive: false),
];

final _debugPrintPattern = RegExp(r'debugPrint\(', caseSensitive: false);
final _rawPrintPattern = RegExp(r'(?<![A-Za-z_])print\(', caseSensitive: false);
final _commentedLinePattern = RegExp(r'^\s*//', caseSensitive: false);
final _silentCatchPattern = RegExp(r'catch \(_\)', caseSensitive: false);
final _emptyCatchDocumentationPattern = RegExp(
  r'// ignore:\s*empty_catches',
  caseSensitive: false,
);
final _scaffoldMessengerPattern = RegExp(r'ScaffoldMessenger\.of\(');
// AppFeedback is the sanctioned wrapper; its own messenger calls are the
// implementation, not a bypass.
final _scaffoldMessengerExemptPatterns = <RegExp>[
  RegExp(
    r'[\\/]shared[\\/]widgets[\\/]app_feedback\.dart',
    caseSensitive: false,
  ),
];
final _singletonPattern = RegExp(
  r'static\s+(?:(?:final|[A-Za-z_]+\??)\s+_?instance|'
  r'final\s+[A-Za-z_]+\s+_?instance\s*=)',
  caseSensitive: false,
);

/// One metric row, including the detail sites shown by `--detail`.
final class ThresholdMetric {
  const ThresholdMetric({
    required this.name,
    required this.count,
    required this.detail,
  });

  final String name;
  final int count;
  final String detail;
}

/// All non-coverage threshold measurements for one repository root.
final class ThresholdMeasurements {
  ThresholdMeasurements(Map<String, ThresholdMetric> metrics)
    : _metrics = Map.unmodifiable(metrics);

  final Map<String, ThresholdMetric> _metrics;

  ThresholdMetric metric(String name) {
    final value = _metrics[name];
    if (value == null) {
      throw ArgumentError.value(name, 'name', 'Unknown threshold metric');
    }
    return value;
  }

  int countFor(String name) => metric(name).count;
}

/// Unified ratchet configuration loaded from `thresholds_baseline.json`.
final class ThresholdBaselines {
  ThresholdBaselines._({
    required Map<String, int> baselines,
    required this.coverageGlobalFloor,
    required Map<String, int> perFileCoverageFloors,
  }) : _baselines = Map.unmodifiable(baselines),
       perFileCoverageFloors = Map.unmodifiable(perFileCoverageFloors);

  final Map<String, int> _baselines;
  final int coverageGlobalFloor;
  final Map<String, int> perFileCoverageFloors;

  int valueFor(String metric) {
    final value = _baselines[metric];
    if (value == null) {
      throw StateError('Missing baseline for $metric');
    }
    return value;
  }
}

/// One tracked file's coverage roll-up.
final class PerFileCoverage {
  const PerFileCoverage({
    required this.path,
    required this.percent,
    required this.floor,
    required this.hasRecord,
  });

  final String path;
  final int percent;
  final int floor;
  final bool hasRecord;

  bool get passes => percent >= floor;
}

/// The four optional coverage rows emitted by `--check-coverage`.
final class CoverageMeasurements {
  const CoverageMeasurements({
    required this.globalPercent,
    required this.globalHit,
    required this.globalFound,
    required this.generatedFound,
    required this.absentFileCount,
    required this.absentEstimatedFound,
    required this.perFile,
  });

  final int globalPercent;
  final int globalHit;
  final int globalFound;
  final int generatedFound;
  final int absentFileCount;
  final int absentEstimatedFound;
  final List<PerFileCoverage> perFile;

  int get perFileFailureCount =>
      perFile.where((measurement) => !measurement.passes).length;
}

/// Loads every threshold and coverage floor from the unified JSON file.
ThresholdBaselines loadThresholdBaselines(File file) {
  final decoded = jsonDecode(file.readAsStringSync());
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('Threshold baseline must be a JSON object');
  }

  final baselines = <String, int>{};
  for (final metric in standardMetricNames) {
    baselines[metric] = _readNonNegativeInt(decoded, metric, 'baseline');
  }
  baselines[coveragePerFileMetric] = _readNonNegativeInt(
    decoded,
    coveragePerFileMetric,
    'baseline',
  );

  final globalFloor = _readNonNegativeInt(
    decoded,
    coverageGlobalMetric,
    'baseline',
  );
  final perFileEntry = decoded[coveragePerFileMetric];
  if (perFileEntry is! Map<String, dynamic>) {
    throw const FormatException('coveragePerFile must be a baseline object');
  }
  final files = perFileEntry['files'];
  if (files is! Map<String, dynamic>) {
    throw const FormatException('coveragePerFile.files must be an object');
  }
  final perFileFloors = <String, int>{};
  for (final entry in files.entries) {
    final config = entry.value;
    if (config is! Map<String, dynamic>) {
      throw FormatException('${entry.key} must be a coverage floor object');
    }
    final floor = config['floor'];
    if (floor is! int || floor < 0) {
      throw FormatException('${entry.key}.floor must be non-negative');
    }
    perFileFloors[entry.key] = floor;
  }

  return ThresholdBaselines._(
    baselines: baselines,
    coverageGlobalFloor: globalFloor,
    perFileCoverageFloors: perFileFloors,
  );
}

int _readNonNegativeInt(
  Map<String, dynamic> decoded,
  String metric,
  String field,
) {
  final entry = decoded[metric];
  if (entry is! Map<String, dynamic>) {
    throw FormatException('Missing baseline object for $metric');
  }
  final value = entry[field];
  if (value is! int || value < 0) {
    throw FormatException('$metric.$field must be a non-negative integer');
  }
  return value;
}

/// Measures every non-coverage row against an arbitrary repository [root].
ThresholdMeasurements measureThresholds(Directory root) {
  final libRoot = Directory(p.join(root.path, 'lib'));
  if (!libRoot.existsSync()) {
    throw ArgumentError.value(root.path, 'root', 'lib directory is missing');
  }

  final dartFiles =
      _dartFiles(libRoot)
          .where((file) => !_matchesAny(file.absolute.path, _excludePatterns))
          .toList()
        ..sort((left, right) => left.path.compareTo(right.path));
  final logCheckFiles = dartFiles
      .where((file) => !_matchesAny(file.absolute.path, _logCallExemptPatterns))
      .toList();

  final wildcardCatches = _measureWildcardCatches(root, dartFiles: dartFiles);
  final largeFiles = measureLargeFiles(root, dartFiles: dartFiles);
  final astReport = analyzeLogHygiene(libRoot: libRoot);
  final metrics = <String, ThresholdMetric>{
    debugPrintMetric: ThresholdMetric(
      name: debugPrintMetric,
      count: countDebugPrintCalls(root, dartFiles: logCheckFiles),
      detail: '',
    ),
    rawPrintMetric: ThresholdMetric(
      name: rawPrintMetric,
      count: countRawPrintCalls(root, dartFiles: logCheckFiles),
      detail: '',
    ),
    silentCatchMetric: wildcardCatches.silent,
    documentedSilentCatchMetric: wildcardCatches.documented,
    for (final metric in logHygieneMetricNames)
      metric: ThresholdMetric(
        name: metric,
        count: astReport.countFor(metric),
        detail: astReport
            .violationsFor(metric)
            .map((violation) => '${violation.site} ${violation.detail}')
            .join('; '),
      ),
    scaffoldMessengerMetric: measureScaffoldMessengerDirectCalls(
      root,
      dartFiles: dartFiles,
    ),
    largeFileMetric: largeFiles,
    statefulSingletonMetric: ThresholdMetric(
      name: statefulSingletonMetric,
      count: countStatefulSingletons(root),
      detail: '',
    ),
    l10nTodoMetric: ThresholdMetric(
      name: l10nTodoMetric,
      count: countL10nTodos(root),
      detail: '',
    ),
  };
  return ThresholdMeasurements(metrics);
}

/// Counts every `debugPrint(` occurrence in eligible source files.
int countDebugPrintCalls(Directory root, {List<File>? dartFiles}) {
  final files = dartFiles ?? _eligibleLogFiles(root);
  return _countMatches(files, _debugPrintPattern);
}

/// Counts every standalone `print(` occurrence on uncommented source lines.
int countRawPrintCalls(Directory root, {List<File>? dartFiles}) {
  final files = dartFiles ?? _eligibleLogFiles(root);
  var count = 0;
  for (final file in files) {
    for (final line in _readLines(file)) {
      if (_commentedLinePattern.hasMatch(line)) continue;
      count += _rawPrintPattern.allMatches(line).length;
    }
  }
  return count;
}

/// Counts direct `ScaffoldMessenger.of(` calls on uncommented lines.
///
/// AppFeedback exists so feedback is consistent, dismissible and countable; a
/// direct messenger call bypasses it. The only exempt file is AppFeedback's
/// own implementation.
ThresholdMetric measureScaffoldMessengerDirectCalls(
  Directory root, {
  List<File>? dartFiles,
}) {
  final files = (dartFiles ?? _eligibleDartFiles(root))
      .where(
        (file) =>
            !_matchesAny(file.absolute.path, _scaffoldMessengerExemptPatterns),
      )
      .toList();
  var count = 0;
  final locations = <String>[];
  for (final file in files) {
    final lines = _readLines(file);
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index];
      if (_commentedLinePattern.hasMatch(line)) continue;
      final matches = _scaffoldMessengerPattern.allMatches(line).length;
      if (matches == 0) continue;
      count += matches;
      locations.addAll(
        List.filled(matches, '${_relative(root, file)}:${index + 1}'),
      );
    }
  }
  return ThresholdMetric(
    name: scaffoldMessengerMetric,
    count: count,
    detail: locations.join('; '),
  );
}

/// Measures undocumented `catch (_)` lines, preserving the two-line lookback.
ThresholdMetric measureSilentCatches(Directory root, {List<File>? dartFiles}) =>
    _measureWildcardCatches(root, dartFiles: dartFiles).silent;

/// Measures `catch (_)` lines exempted by an `empty_catches` marker.
ThresholdMetric measureDocumentedSilentCatches(
  Directory root, {
  List<File>? dartFiles,
}) => _measureWildcardCatches(root, dartFiles: dartFiles).documented;

({ThresholdMetric silent, ThresholdMetric documented}) _measureWildcardCatches(
  Directory root, {
  List<File>? dartFiles,
}) {
  final files = dartFiles ?? _eligibleDartFiles(root);
  var silentCount = 0;
  var documentedCount = 0;
  final silentLocations = <String>[];
  final documentedLocations = <String>[];
  for (final file in files) {
    final lines = _readLines(file);
    for (var index = 0; index < lines.length; index++) {
      final matches = _silentCatchPattern.allMatches(lines[index]).length;
      if (matches == 0) continue;
      var documented = false;
      final firstLookback = index - 2 < 0 ? 0 : index - 2;
      for (var previous = firstLookback; previous < index; previous++) {
        if (_emptyCatchDocumentationPattern.hasMatch(lines[previous])) {
          documented = true;
          break;
        }
      }
      if (documented) {
        documentedCount += matches;
        documentedLocations.addAll(
          List.filled(matches, '${_relative(root, file)}:${index + 1}'),
        );
      } else {
        silentCount += matches;
        silentLocations.addAll(
          List.filled(matches, '${_relative(root, file)}:${index + 1}'),
        );
      }
    }
  }
  return (
    silent: ThresholdMetric(
      name: silentCatchMetric,
      count: silentCount,
      detail: silentLocations.join('; '),
    ),
    documented: ThresholdMetric(
      name: documentedSilentCatchMetric,
      count: documentedCount,
      detail: documentedLocations.join('; '),
    ),
  );
}

/// The event-registry facade is a pure mechanical index (one alias line per
/// event plus the aggregated values list) whose length tracks the registry's
/// completeness, not code complexity. A class body cannot span Dart part
/// files, so the facade cannot be structurally split without abandoning the
/// LogEvents access pattern. It is exempt from the large-file ceiling ONLY;
/// every other metric still scans it, and the facade-purity architecture test
/// guarantees it contains nothing but alias lines, so this exemption can
/// never shelter real logic. 2026-07-31 measurement-policy correction,
/// recorded on chatapp-pyrp.7.
final _largeFileExemptPatterns = <RegExp>[
  RegExp(r'[\\/]logging[\\/]log_events\.dart$', caseSensitive: false),
];

/// Measures files with more than 1,500 newline-terminated real lines.
ThresholdMetric measureLargeFiles(Directory root, {List<File>? dartFiles}) {
  final files = dartFiles ?? _eligibleDartFiles(root);
  final largeFiles = <String>[];
  for (final file in files) {
    if (file.path.endsWith('.freezed.dart') ||
        _matchesAny(file.absolute.path, _largeFileExemptPatterns)) {
      continue;
    }
    final lines = countRealLines(file);
    if (lines > 1500) {
      largeFiles.add('$lines ${_relative(root, file)}');
    }
  }
  return ThresholdMetric(
    name: largeFileMetric,
    count: largeFiles.length,
    detail: largeFiles.join('; '),
  );
}

/// Counts newline bytes, which is the same definition used by `wc -l`.
int countRealLines(File file) =>
    file.readAsBytesSync().where((byte) => byte == 0x0a).length;

/// Counts files in `lib/services` matching either singleton declaration form.
int countStatefulSingletons(Directory root) {
  final services = Directory(p.join(root.path, 'lib', 'services'));
  if (!services.existsSync()) return 0;
  var count = 0;
  for (final file in _allFiles(services, extension: '.dart')) {
    if (_readLines(file).any(_singletonPattern.hasMatch)) count++;
  }
  return count;
}

/// Counts translation-placeholder occurrences in immediate `app_*.arb` files.
int countL10nTodos(Directory root) {
  final l10n = Directory(p.join(root.path, 'lib', 'l10n'));
  if (!l10n.existsSync()) return 0;
  final marker = RegExp(r'\[TODO: Translate\]', caseSensitive: false);
  var count = 0;
  for (final entity in l10n.listSync(followLinks: false)) {
    if (entity is! File) continue;
    final name = p.basename(entity.path).toLowerCase();
    if (!name.startsWith('app_') || !name.endsWith('.arb')) continue;
    for (final line in _readLines(entity)) {
      count += marker.allMatches(line).length;
    }
  }
  return count;
}

/// Parses LCOV using the same SF/LF/LH/end_of_record state machine as the PS1.
CoverageMeasurements measureCoverage(
  File lcovFile, {
  required Map<String, int> perFileFloors,
  Directory? sourceRoot,
}) {
  var generatedFound = 0;
  var currentPath = '';
  var currentFound = 0;
  var currentHit = 0;
  final records = <String, ({int found, int hit})>{};

  for (final line in _readLines(lcovFile)) {
    if (line.startsWith('SF:')) {
      currentPath = line.substring(3).replaceAll(r'\', '/');
      currentFound = 0;
      currentHit = 0;
    } else if (line.startsWith('LF:')) {
      currentFound = int.parse(line.substring(3));
    } else if (line.startsWith('LH:')) {
      currentHit = int.parse(line.substring(3));
    } else if (line == 'end_of_record') {
      if (_generatedCoveragePattern.hasMatch(currentPath)) {
        generatedFound += currentFound;
      }
      records[_normalizeCoveragePath(currentPath)] = (
        found: currentFound,
        hit: currentHit,
      );
      currentPath = '';
    }
  }

  final root = sourceRoot ?? lcovFile.parent.parent;
  var globalFound = 0;
  var globalHit = 0;
  var absentFileCount = 0;
  var absentEstimatedFound = 0;
  for (final file in _eligibleDartFiles(root)) {
    final record = records[_relative(root, file).toLowerCase()];
    if (record != null) {
      globalFound += record.found;
      globalHit += record.hit;
      continue;
    }

    // LCOV cannot reveal executable lines for a file it never instrumented.
    // This deliberate approximation only keeps such files in the denominator;
    // it is not intended to reproduce the Dart coverage instrumenter's LF.
    final estimatedFound = estimateExecutableLines(file.readAsStringSync());
    absentFileCount++;
    absentEstimatedFound += estimatedFound;
    globalFound += estimatedFound;
  }

  final perFile = <PerFileCoverage>[
    for (final entry in perFileFloors.entries)
      PerFileCoverage(
        path: entry.key,
        percent: _coveragePercent(records[_normalizeCoveragePath(entry.key)]),
        floor: entry.value,
        hasRecord: records.containsKey(_normalizeCoveragePath(entry.key)),
      ),
  ];
  return CoverageMeasurements(
    globalPercent: globalFound > 0
        ? (globalHit / globalFound * 100).floor()
        : 0,
    globalHit: globalHit,
    globalFound: globalFound,
    generatedFound: generatedFound,
    absentFileCount: absentFileCount,
    absentEstimatedFound: absentEstimatedFound,
    perFile: List.unmodifiable(perFile),
  );
}

String _normalizeCoveragePath(String path) {
  var normalized = path.replaceAll(r'\', '/');
  while (normalized.startsWith('./')) {
    normalized = normalized.substring(2);
  }
  final lower = normalized.toLowerCase();
  final libMarker = lower.lastIndexOf('/lib/');
  if (libMarker >= 0) normalized = normalized.substring(libMarker + 1);
  return normalized.toLowerCase();
}

final _coverageDirectivePattern = RegExp(r'^(?:import|export|library|part)\b');
final _structuralOnlyPattern = RegExp(r'^[{}\[\]();,]+$');

/// Estimates executable lines only to represent source absent from LCOV.
///
/// The estimate deliberately ignores blank/comment-only lines, directives and
/// structural-only lines. It is an approximation, not a substitute for LF;
/// its sole purpose is to stop wholly untested files disappearing from the
/// coverage denominator.
int estimateExecutableLines(String source) {
  var count = 0;
  var inBlockComment = false;
  var inDirective = false;
  for (final line in const LineSplitter().convert(source)) {
    final stripped = _stripCoverageComments(
      line,
      inBlockComment: inBlockComment,
    );
    inBlockComment = stripped.inBlockComment;
    final content = stripped.content.trim();
    if (content.isEmpty) continue;

    if (inDirective) {
      if (content.contains(';')) inDirective = false;
      continue;
    }
    if (_coverageDirectivePattern.hasMatch(content)) {
      if (!content.contains(';')) inDirective = true;
      continue;
    }
    if (_structuralOnlyPattern.hasMatch(content)) continue;
    count++;
  }
  return count;
}

({String content, bool inBlockComment}) _stripCoverageComments(
  String line, {
  required bool inBlockComment,
}) {
  final content = StringBuffer();
  var index = 0;
  while (index < line.length) {
    if (inBlockComment) {
      final end = line.indexOf('*/', index);
      if (end < 0) return (content: content.toString(), inBlockComment: true);
      inBlockComment = false;
      index = end + 2;
      continue;
    }

    final lineComment = line.indexOf('//', index);
    final blockComment = line.indexOf('/*', index);
    if (lineComment >= 0 && (blockComment < 0 || lineComment < blockComment)) {
      content.write(line.substring(index, lineComment));
      break;
    }
    if (blockComment >= 0) {
      content.write(line.substring(index, blockComment));
      inBlockComment = true;
      index = blockComment + 2;
      continue;
    }
    content.write(line.substring(index));
    break;
  }
  return (content: content.toString(), inBlockComment: inBlockComment);
}

int _coveragePercent(({int found, int hit})? record) {
  if (record == null || record.found == 0) return 0;
  return (record.hit / record.found * 100).floor();
}

List<File> _eligibleDartFiles(Directory root) {
  final libRoot = Directory(p.join(root.path, 'lib'));
  if (!libRoot.existsSync()) return const [];
  return _dartFiles(libRoot)
      .where((file) => !_matchesAny(file.absolute.path, _excludePatterns))
      .toList();
}

List<File> _eligibleLogFiles(Directory root) => _eligibleDartFiles(root)
    .where((file) => !_matchesAny(file.absolute.path, _logCallExemptPatterns))
    .toList();

Iterable<File> _dartFiles(Directory directory) =>
    _allFiles(directory, extension: '.dart');

Iterable<File> _allFiles(
  Directory directory, {
  required String extension,
}) sync* {
  for (final entity in directory.listSync(
    recursive: true,
    followLinks: false,
  )) {
    if (entity is File && entity.path.endsWith(extension)) yield entity;
  }
}

int _countMatches(List<File> files, RegExp pattern) {
  var count = 0;
  for (final file in files) {
    for (final line in _readLines(file)) {
      count += pattern.allMatches(line).length;
    }
  }
  return count;
}

List<String> _readLines(File file) {
  final source = utf8.decode(file.readAsBytesSync(), allowMalformed: true);
  return const LineSplitter().convert(source);
}

bool _matchesAny(String path, List<RegExp> patterns) =>
    patterns.any((pattern) => pattern.hasMatch(path));

String _relative(Directory root, File file) => p
    .relative(file.absolute.path, from: root.absolute.path)
    .replaceAll(r'\', '/');

void main(List<String> arguments) {
  final unknown = arguments
      .where(
        (argument) =>
            argument != '--detail' &&
            argument != '--check-coverage' &&
            argument != '--write-size-baseline',
      )
      .toList();
  if (unknown.isNotEmpty) {
    stderr.writeln(
      'Usage: dart run tool/check_thresholds.dart '
      '[--detail] [--check-coverage] [--write-size-baseline]',
    );
    exitCode = 64;
    return;
  }

  try {
    final root = File.fromUri(Platform.script).parent.parent;
    final baselineFile = File('${root.path}/tool/thresholds_baseline.json');
    if (arguments.contains('--write-size-baseline')) {
      writeSizeBaseline(root, baselineFile);
      return;
    }
    final sizes = loadSizePolicy(root, baselineFile);
    final baselines = loadThresholdBaselines(baselineFile);
    final measurements = measureThresholds(root);
    final rows = <_ResultRow>[
      for (final metric in standardMetricNames)
        _ResultRow.gated(
          name: metric,
          current: measurements.countFor(metric),
          threshold: baselines.valueFor(metric),
          detail: measurements.metric(metric).detail,
        ),
    ];
    var perFileCoverage = const <PerFileCoverage>[];
    if (arguments.contains('--check-coverage')) {
      final lcov = File(p.join(root.path, 'coverage', 'lcov.info'));
      if (!lcov.existsSync()) {
        stderr
          ..writeln()
          ..writeln(
            '  --check-coverage requested but coverage/lcov.info is missing.',
          )
          ..writeln('  Run: flutter test --coverage')
          ..writeln();
        exitCode = 1;
        return;
      }
      final coverage = measureCoverage(
        lcov,
        perFileFloors: baselines.perFileCoverageFloors,
        sourceRoot: root,
      );
      perFileCoverage = coverage.perFile;
      rows
        ..add(
          _ResultRow.gated(
            name: coverageGlobalMetric,
            current: coverage.globalPercent,
            threshold: baselines.coverageGlobalFloor,
            detail:
                '${coverage.globalHit} / ${coverage.globalFound} '
                'lines (non-generated); ${coverage.absentFileCount} absent '
                'files add ${coverage.absentEstimatedFound} estimated misses',
            minimum: true,
          ),
        )
        ..add(
          _ResultRow.info(
            name: coverageGeneratedMetric,
            current: coverage.generatedFound,
            detail: 'regex: ${_generatedCoveragePattern.pattern}',
          ),
        )
        ..add(
          _ResultRow.info(
            name: coverageAbsentFileMetric,
            current: coverage.absentFileCount,
            detail:
                '${coverage.absentEstimatedFound} estimated uncovered lines',
          ),
        )
        ..add(
          _ResultRow.gated(
            name: coveragePerFileMetric,
            current: coverage.perFileFailureCount,
            threshold: baselines.valueFor(coveragePerFileMetric),
            detail: coverage.perFile
                .where((entry) => !entry.passes)
                .map(
                  (entry) => entry.hasRecord
                      ? '${entry.path} ${entry.percent}% < floor '
                            '${entry.floor}%'
                      : '${entry.path} (no coverage block found)',
                )
                .join('; '),
          ),
        );
    }

    printSizePolicy(sizes, measurements.countFor(largeFileMetric));
    _printReport(
      rows,
      detail: arguments.contains('--detail'),
      perFileCoverage: perFileCoverage,
      sizePolicyPasses: sizes.failures.isEmpty,
    );
    if (rows.any((row) => !row.passes) || sizes.failures.isNotEmpty) {
      exitCode = 1;
    }
  } on Object catch (error, stackTrace) {
    stderr
      ..writeln('Threshold analysis failed: $error')
      ..writeln(stackTrace);
    exitCode = 1;
  }
}

final class _ResultRow {
  const _ResultRow._({
    required this.name,
    required this.current,
    required this.threshold,
    required this.detail,
    required this.minimum,
    required this.isInfo,
  });

  factory _ResultRow.gated({
    required String name,
    required int current,
    required int threshold,
    required String detail,
    bool minimum = false,
  }) => _ResultRow._(
    name: name,
    current: current,
    threshold: threshold,
    detail: detail,
    minimum: minimum,
    isInfo: false,
  );

  factory _ResultRow.info({
    required String name,
    required int current,
    required String detail,
  }) => _ResultRow._(
    name: name,
    current: current,
    threshold: null,
    detail: detail,
    minimum: false,
    isInfo: true,
  );

  final String name;
  final int current;
  final int? threshold;
  final String detail;
  final bool minimum;
  final bool isInfo;

  bool get passes =>
      isInfo || (minimum ? current >= threshold! : current <= threshold!);
}

void _printReport(
  List<_ResultRow> rows, {
  required bool detail,
  required List<PerFileCoverage> perFileCoverage,
  required bool sizePolicyPasses,
}) {
  stdout
    ..writeln()
    ..writeln('Codebase Cleanup Thresholds')
    ..writeln('---------------------------');
  for (final row in rows) {
    final status = row.isInfo ? 'INFO' : (row.passes ? 'OK  ' : 'FAIL');
    final threshold = row.isInfo ? '(info)' : '${row.threshold}';
    stdout.writeln(
      '  ${status.padRight(6)} '
      '${_displayNames[row.name]!.padRight(38)} '
      '${row.current.toString().padLeft(7)} / ${threshold.padLeft(5)}',
    );
    if (detail && row.detail.isNotEmpty) {
      stdout.writeln('         ${row.detail}');
    }
  }

  if (detail && perFileCoverage.isNotEmpty) {
    stdout
      ..writeln()
      ..writeln('  Per-file coverage:');
    for (final row in perFileCoverage) {
      final marker = row.passes ? 'OK  ' : 'FAIL';
      stdout.writeln(
        '    $marker  ${row.path.padRight(58)} '
        '${row.percent.toString().padLeft(3)}% / '
        '${row.floor.toString().padLeft(3)}%',
      );
    }
  }

  final allPass = sizePolicyPasses && rows.every((row) => row.passes);
  stdout.writeln();
  if (allPass) {
    stdout
      ..writeln('  All thresholds within baseline.')
      ..writeln();
  } else {
    stdout
      ..writeln('  THRESHOLD REGRESSION.')
      ..writeln('  A tracked metric got worse. Fix the regression or,')
      ..writeln('  if intentional, update tool/thresholds_baseline.json')
      ..writeln('  with a note in the cleanup plan.')
      ..writeln();
  }
}
