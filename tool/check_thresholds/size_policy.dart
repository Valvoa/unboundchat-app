// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/source/line_info.dart';
import 'package:path/path.dart' as p;

const sizeLimits = <String, int>{
  'libraryLines': 2000,
  'bodyLines': 120,
  'publicMembers': 40,
  'interfaces': 8,
  'extensionParts': 0,
  'fileLines': 1500,
};

/// Enable only after the planned split milestones earn global ceiling gates.
const blockExistingSizeCeilings = false;

/// Counts of oversized libraries, bodies, classes, and extension-bearing parts.
/// File-cap totals remain the existing largeFileCount row in the caller.
final class SizePolicyReport {
  SizePolicyReport(this.ceilings, this.totals, this.failures, this.existing);

  final Map<String, dynamic> ceilings;
  final Map<String, int> totals;
  final List<String> failures;
  final List<String> existing;
}

bool _generated(String path) =>
    path.endsWith('.g.dart') ||
    path.endsWith('.freezed.dart') ||
    path.startsWith('lib/l10n/app_localizations') && path.endsWith('.dart');

/// Measures handwritten lib/ source, matching the thresholds tool's scope.
/// Only violations receive ceilings. Unbaselined metrics use the published
/// limits; existing ceilings report until blocking is explicitly enabled.
SizePolicyReport measureSizePolicy(
  Directory root, {
  Map<String, dynamic>? baseline,
  bool blockExisting = blockExistingSizeCeilings,
}) {
  final paths = baseline?['paths'] as Map<String, dynamic>? ?? {};
  final exemptions =
      baseline?['libraryExemptions'] as Map<String, dynamic>? ?? {};
  for (final entry in exemptions.entries) {
    if (p.basename(entry.key) != 'log_events.dart' ||
        entry.value is! String ||
        (entry.value as String).trim().isEmpty) {
      throw FormatException('Invalid library exemption: ${entry.key}');
    }
  }
  final units = <String, _Source>{};
  final files =
      Directory(p.join(root.path, 'lib'))
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final file in files) {
    final path = p.relative(file.path, from: root.path).replaceAll(r'\', '/');
    if (!_generated(path)) units[path] = _Source(file);
  }
  final totals = <String, int>{
    'libraryLines': 0,
    'bodyLines': 0,
    'classSurface': 0,
    'extensionParts': 0,
  };
  final ceilings = <String, dynamic>{};
  final failures = <String>[];
  final existing = <String>[];
  for (final entry in units.entries) {
    final path = entry.key;
    final source = entry.value;
    final values = source.visitor.values;
    if (!source.isPart) {
      final library = <String, _Source>{path: source};
      for (final directive
          in source.unit.directives.whereType<PartDirective>()) {
        final uri = directive.uri.stringValue;
        if (uri == null) throw FormatException('Nonliteral part in $path');
        final partPath = p.posix.normalize(
          p.posix.join(p.posix.dirname(path), uri),
        );
        if (_generated(partPath)) continue;
        final part = units[partPath];
        if (part == null) {
          throw FormatException('Missing part $partPath in $path');
        }
        library[partPath] = part;
      }
      final classes = library.values.expand((s) => s.visitor.classes).toSet();
      values['libraryLines'] = exemptions.containsKey(path)
          ? 0
          : library.values.fold(0, (sum, s) => sum + s.lines);
      values['extensionParts'] = library.entries
          .where(
            (e) =>
                e.key != path &&
                e.value.visitor.extensionTypes.any(classes.contains),
          )
          .length;
      if (values['libraryLines']! > sizeLimits['libraryLines']!) {
        totals['libraryLines'] = totals['libraryLines']! + 1;
      }
      totals['extensionParts'] =
          totals['extensionParts']! + values['extensionParts']!;
    }
    totals['bodyLines'] = totals['bodyLines']! + source.visitor.largeBodies;
    totals['classSurface'] =
        totals['classSurface']! + source.visitor.largeClasses;
    final violations = <String, int>{};
    final previous = paths[path];
    if (previous != null && previous is! Map<String, dynamic>) {
      throw FormatException('Invalid size ceiling for $path');
    }
    for (final metric in sizeLimits.keys) {
      final ceiling = previous == null ? null : previous[metric];
      final limit = ceiling ?? sizeLimits[metric];
      if (limit is! int || limit < 0) {
        throw FormatException('Invalid $metric ceiling for $path');
      }
      // Keep the existing mechanical-catalog file-cap exemption unchanged.
      if (metric == 'fileLines' &&
          path == 'lib/services/logging/log_events.dart') {
        continue;
      }
      final current = values[metric]!;
      if (current > sizeLimits[metric]!) violations[metric] = current;
      if (ceiling != null) {
        final marker = current > limit ? 'OVER CEILING' : 'WITHIN CEILING';
        existing.add(
          'REPORT size policy: $path $metric current=$current '
          'ceiling=$limit [$marker]',
        );
      }
      if (current > limit && (ceiling == null || blockExisting)) {
        failures.add('$path $metric $current > $limit');
      }
    }
    if (violations.isNotEmpty) ceilings[path] = violations;
  }
  return SizePolicyReport(ceilings, totals, failures, existing);
}

/// Loads the required policy and measures it without mutating the baseline.
SizePolicyReport loadSizePolicy(Directory root, File baselineFile) {
  final policy =
      (jsonDecode(baselineFile.readAsStringSync())
          as Map<String, dynamic>)['sizePolicy'];
  if (policy is! Map<String, dynamic>) {
    throw const FormatException('Missing sizePolicy baseline');
  }
  return measureSizePolicy(root, baseline: policy);
}

/// Five summary lines shared by normal and detailed static gate output.
void printSizePolicy(
  SizePolicyReport report,
  int largeFileCount, {
  void Function(String)? writeLine,
}) {
  final write = writeLine ?? stdout.writeln;
  for (final entry in report.totals.entries) {
    write('Size policy ${entry.key}: ${entry.value}');
  }
  write('Size policy largeFileCount: $largeFileCount');
  for (final line in report.existing) {
    write(line);
  }
  for (final failure in report.failures) {
    write('FAIL size policy: $failure');
  }
}

/// Explicit initial measurement command; never rewrites other ratchets.
void writeSizeBaseline(Directory root, File file) {
  final original = file.readAsStringSync().trimRight();
  final decoded = jsonDecode(original) as Map<String, dynamic>;
  if (decoded.containsKey('sizePolicy')) {
    throw StateError(
      'sizePolicy already initialized; tighten individual ceilings instead',
    );
  }
  final exemptions = <String, dynamic>{
    'lib/services/logging/log_events.dart':
        'Mechanical event data catalog; aliases and values, not library logic.',
  };
  final report = measureSizePolicy(
    root,
    baseline: {'libraryExemptions': exemptions},
  );
  final policy = <String, dynamic>{
    '_comment':
        'Measured with dart run tool/check_thresholds.dart --write-size-baseline. '
        'Handwritten lib/ only; generated *.g.dart, *.freezed.dart and '
        'lib/l10n/app_localizations*.dart excluded, including generated parts. '
        'Per-path maxima: physical library/file lines, body span including braces, '
        'declared public members (fields individually, constructors, accessors, '
        'methods), explicit implemented interfaces, same-library extension parts. '
        'Only over-limit metrics receive ceilings; unbaselined metrics use '
        '2000/120/40/8/0/1500. Existing ceilings report only by default '
        '(blockExistingSizeCeilings=false), including growth beyond ceilings. '
        'RATCHET RULE: ceilings may only move DOWN after initial measurement; '
        'do not rerun this initialization command to accept growth.',
    'libraryExemptions': exemptions,
  };
  final header = const JsonEncoder.withIndent(
    '  ',
  ).convert(policy).replaceAll('\n', '\n  ');
  final entries = report.ceilings.entries
      .map(
        (entry) => '      ${jsonEncode(entry.key)}: ${jsonEncode(entry.value)}',
      )
      .join(',\n');
  file.writeAsStringSync(
    '${original.substring(0, original.length - 1).trimRight()},\n'
    '  "sizePolicy": ${header.substring(0, header.length - 4)},\n'
    '    "paths": {\n$entries\n    }\n  }\n}\n',
  );
}

final class _Source {
  _Source(File file) {
    final text = file.readAsStringSync();
    final parsed = parseString(
      content: text,
      path: file.path,
      throwIfDiagnostics: false,
    );
    if (parsed.errors.isNotEmpty) {
      throw FormatException(
        'Cannot measure ${file.path}: ${parsed.errors.first}',
      );
    }
    unit = parsed.unit;
    lines =
        '\n'.allMatches(text).length +
        (text.isNotEmpty && !text.endsWith('\n') ? 1 : 0);
    visitor = _Sizes(parsed.lineInfo)..values['fileLines'] = lines;
    unit.accept(visitor);
  }
  late final CompilationUnit unit;
  late final int lines;
  late final _Sizes visitor;
  bool get isPart => unit.directives.any((d) => d is PartOfDirective);
}

final class _Sizes extends RecursiveAstVisitor<void> {
  _Sizes(this.lineInfo);
  final LineInfo lineInfo;
  final values = <String, int>{for (final key in sizeLimits.keys) key: 0};
  final classes = <String>{};
  final extensionTypes = <String>{};
  int largeBodies = 0;
  int largeClasses = 0;

  void _maximum(String metric, int value) {
    if (value > values[metric]!) values[metric] = value;
  }

  @override
  void visitBlockFunctionBody(BlockFunctionBody node) {
    _body(node);
    super.visitBlockFunctionBody(node);
  }

  @override
  void visitExpressionFunctionBody(ExpressionFunctionBody node) {
    _body(node);
    super.visitExpressionFunctionBody(node);
  }

  void _body(FunctionBody node) {
    final span =
        lineInfo.getLocation(node.end - 1).lineNumber -
        lineInfo.getLocation(node.offset).lineNumber +
        1;
    _maximum('bodyLines', span);
    if (span > sizeLimits['bodyLines']!) largeBodies++;
  }

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    classes.add(node.namePart.typeName.lexeme);
    var public = 0;
    for (final member in node.body.members) {
      if (member is FieldDeclaration) {
        public += member.fields.variables
            .where((v) => !v.name.lexeme.startsWith('_'))
            .length;
      } else if (member is MethodDeclaration &&
          !member.name.lexeme.startsWith('_')) {
        public++;
      } else if (member is ConstructorDeclaration &&
          !(member.name?.lexeme ?? '').startsWith('_')) {
        public++;
      }
    }
    final interfaces = node.implementsClause?.interfaces.length ?? 0;
    _maximum('publicMembers', public);
    _maximum('interfaces', interfaces);
    if (public > sizeLimits['publicMembers']! ||
        interfaces > sizeLimits['interfaces']!) {
      largeClasses++;
    }
    super.visitClassDeclaration(node);
  }

  @override
  void visitExtensionDeclaration(ExtensionDeclaration node) {
    final type = node.onClause?.extendedType;
    if (type is NamedType && type.importPrefix == null) {
      extensionTypes.add(type.name.lexeme);
    }
    super.visitExtensionDeclaration(node);
  }
}
