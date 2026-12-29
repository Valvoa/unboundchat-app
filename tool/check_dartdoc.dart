// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:path/path.dart' as p;

const baselineUndocumented = 0;
const minimumCoveragePercent = 80.0;

final _classPattern = RegExp(
  r'^(?:abstract\s+|sealed\s+|final\s+|base\s+)?class\s+([A-Z]\w*)',
  caseSensitive: false,
);

final class UndocumentedClass {
  const UndocumentedClass({
    required this.path,
    required this.line,
    required this.name,
  });

  final String path;
  final int line;
  final String name;

  @override
  String toString() => '$path:$line $name';
}

final class DartdocCoverageReport {
  const DartdocCoverageReport({
    required this.totalClasses,
    required this.documentedClasses,
    required this.undocumented,
  });

  final int totalClasses;
  final int documentedClasses;
  final List<UndocumentedClass> undocumented;

  int get undocumentedCount => totalClasses - documentedClasses;

  double get coveragePercent {
    if (totalClasses == 0) return 100;
    return ((documentedClasses / totalClasses) * 1000).round() / 10;
  }

  bool get passes =>
      undocumentedCount <= baselineUndocumented &&
      coveragePercent >= minimumCoveragePercent;
}

DartdocCoverageReport measureDartdocCoverage(Directory root) {
  final targets =
      <File>[
          ..._dartFiles(Directory(p.join(root.path, 'lib', 'services'))),
          ..._dartFiles(
            Directory(p.join(root.path, 'lib', 'features')),
          ).where((file) => _isFeatureRepository(root, file)),
        ].where((file) => !_isExcluded(file.path)).toList()
        ..sort((left, right) => left.path.compareTo(right.path));

  var totalClasses = 0;
  var documentedClasses = 0;
  final undocumented = <UndocumentedClass>[];

  for (final file in targets) {
    final lines = file.readAsLinesSync();
    for (var index = 0; index < lines.length; index++) {
      final match = _classPattern.firstMatch(lines[index]);
      if (match == null) continue;
      final className = match.group(1)!;
      totalClasses++;

      final firstDocLine = index < 3 ? 0 : index - 3;
      final hasDoc = lines
          .sublist(firstDocLine, index)
          .any((line) => RegExp(r'^\s*///').hasMatch(line));
      if (hasDoc) {
        documentedClasses++;
      } else {
        undocumented.add(
          UndocumentedClass(
            path: p.relative(file.path, from: root.path),
            line: index + 1,
            name: className,
          ),
        );
      }
    }
  }

  return DartdocCoverageReport(
    totalClasses: totalClasses,
    documentedClasses: documentedClasses,
    undocumented: List.unmodifiable(undocumented),
  );
}

int runDartdocCheck(
  List<String> arguments, {
  Directory? root,
  StringSink? output,
}) {
  final sink = output ?? stdout;
  final invalid = arguments.where((argument) => argument != '--detail');
  if (invalid.isNotEmpty ||
      arguments.where((arg) => arg == '--detail').length > 1) {
    sink.writeln('Usage: dart run tool/check_dartdoc.dart [--detail]');
    return 64;
  }

  final report = measureDartdocCoverage(root ?? Directory.current);
  sink
    ..writeln()
    ..writeln('Class-level Dartdoc Coverage')
    ..writeln('----------------------------')
    ..writeln('  Total public classes : ${report.totalClasses}')
    ..writeln('  Documented           : ${report.documentedClasses}')
    ..writeln(
      '  Undocumented         : ${report.undocumentedCount} '
      '(baseline floor: $baselineUndocumented)',
    )
    ..writeln(
      '  Coverage             : ${report.coveragePercent}% '
      '(minimum: $minimumCoveragePercent%)',
    );

  if (arguments.contains('--detail') && report.undocumented.isNotEmpty) {
    sink
      ..writeln()
      ..writeln('  Undocumented classes:');
    for (final entry in report.undocumented) {
      sink.writeln('    $entry');
    }
  }

  if (report.undocumentedCount > baselineUndocumented) {
    sink
      ..writeln()
      ..writeln(
        '  REGRESSION: ${report.undocumentedCount} undocumented classes, '
        'baseline allows $baselineUndocumented.',
      );
  }
  if (report.coveragePercent < minimumCoveragePercent) {
    sink
      ..writeln()
      ..writeln(
        '  COVERAGE: ${report.coveragePercent}% is below the '
        '$minimumCoveragePercent% floor.',
      );
  }

  sink.writeln();
  if (!report.passes) return 1;
  sink
    ..writeln('  Dartdoc coverage within baseline.')
    ..writeln();
  return 0;
}

void main(List<String> arguments) {
  exitCode = runDartdocCheck(arguments);
}

Iterable<File> _dartFiles(Directory directory) sync* {
  if (!directory.existsSync()) return;
  for (final entity in directory.listSync(
    recursive: true,
    followLinks: false,
  )) {
    if (entity is File && entity.path.endsWith('.dart')) yield entity;
  }
}

bool _isFeatureRepository(Directory root, File file) {
  final relative = p.relative(
    file.path,
    from: p.join(root.path, 'lib', 'features'),
  );
  final segments = p.split(relative);
  for (var index = 0; index < segments.length - 1; index++) {
    if (segments[index].toLowerCase() == 'data' &&
        segments[index + 1].toLowerCase() == 'repositories') {
      return true;
    }
  }
  return false;
}

bool _isExcluded(String path) {
  final normalized = path.replaceAll('\\', '/').toLowerCase();
  return normalized.endsWith('.g.dart') ||
      normalized.endsWith('.freezed.dart') ||
      normalized.contains('/app_localizations');
}
