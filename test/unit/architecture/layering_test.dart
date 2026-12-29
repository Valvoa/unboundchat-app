// SPDX-License-Identifier: MIT
/// Architectural layering test.
///
/// Enforces the rule that files under `lib/features/*/presentation/` do
/// not import directly from `lib/services/`. Two escape hatches exist:
///
///   1. `_allowlist` — service targets that are architecturally fine to
///      import from presentation (type-only or Riverpod-provider-only
///      re-exports, or universal cross-cutting concerns like logging).
///      Adding an entry requires a one-line rationale comment. New
///      additions should be justified in the commit message that
///      introduces them.
///
///   2. `_pendingTriage` — known METHOD-CALL violations pinned to their
///      *specific* current importers. Adding here is acknowledging tech
///      debt: the import works today but the service should be
///      decoupled from presentation in a future session. Each block
///      carries a `// TODO:` describing the planned refactor.
///
/// Adding a new `import '.../services/foo.dart'` from a presentation
/// file that is not covered by either list fails the test with the
/// (importer, service) pair named.
///
/// Allowlist policy:
///   - Type-only re-exports (DTOs, enums, pure data classes) → allowlist.
///   - Provider-only re-exports (Riverpod providers, no service-class
///     method calls at the import site) → allowlist.
///   - Direct service-class instantiation or method call from
///     presentation → NOT allowlist; either fix the layering, or pin
///     in `_pendingTriage` with a TODO rationale.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'layering_rules.dart';

// Private aliases preserve the test's existing names and diagnostic messages.
const _maxPendingTriageCount = maxPendingTriageCount;
const _allowlist = layeringAllowlist;
const _pendingTriage = pendingLayeringTriage;
const _existingExtendedLeaks = existingExtendedLeaks;

// ─────────────────────────────────────────────────────────────────────
// Test body.
// ─────────────────────────────────────────────────────────────────────

void main() {
  for (final widgets in [false, true]) {
    test(
      widgets
          ? 'shared and core widgets do not leak services through imports or exports'
          : 'presentation does not leak services through re-exports',
      () {
        final leaks = _extendedLeaks(widgets: widgets);
        stdout.writeln(
          '${widgets ? 'Shared/core widgets' : 'Presentation exports'}: '
          '${leaks.length} pinned importer/service pairs',
        );
        final unexpected = leaks
            .where(
              (leak) => !_existingExtendedLeaks.contains(
                '${leak.importer} -> ${leak.service}',
              ),
            )
            .toList();
        final current = {
          for (final leak in leaks) '${leak.importer} -> ${leak.service}',
        };
        final stale = _existingExtendedLeaks.where(
          (pin) =>
              pin.startsWith('lib/features/') != widgets &&
              !current.contains(pin),
        );
        if (stale.isNotEmpty) {
          stdout.writeln(
            'Prune stale extended layering pins: ${stale.join('\n')}',
          );
        }
        expect(unexpected, isEmpty, reason: _formatViolations(unexpected));
      },
    );
  }
  test('export traversal rejects barrels, cycles and conditional widget leaks', () {
    const sources = {
      'lib/features/example/presentation/view.dart':
          "import '../data/barrel.dart';",
      'lib/features/example/data/barrel.dart':
          "export 'cycle.dart'; export '../../../services/planted.dart';",
      'lib/features/example/data/cycle.dart': "export 'barrel.dart';",
      'lib/shared/widgets/view.dart': "import '../../core/barrel.dart';",
      'lib/core/barrel.dart':
          "export 'clean.dart' if (dart.library.io) '../services/planted.dart';",
      'lib/core/clean.dart': '',
      'lib/core/widgets/view.dart': "import '../../services/another.dart';",
    };
    expect(
      _extendedLeaks(widgets: false, sources: sources).map((e) => e.toString()),
      ['lib/features/example/presentation/view.dart  →  services/planted.dart'],
    );
    expect(_extendedLeaks(widgets: true, sources: sources), hasLength(2));
    final windowsSources = {
      for (final entry in sources.entries)
        entry.key.replaceAll('/', r'\'): entry.value,
    };
    for (final widgets in [false, true]) {
      expect(
        _extendedLeaks(
          widgets: widgets,
          sources: windowsSources,
        ).map((leak) => leak.toString()),
        _extendedLeaks(
          widgets: widgets,
          sources: sources,
        ).map((leak) => leak.toString()),
      );
    }
    final clean = {
      ...sources,
      'lib/features/example/data/barrel.dart': "export 'cycle.dart';",
      'lib/core/barrel.dart': "export 'clean.dart';",
      'lib/core/widgets/view.dart': '',
    };
    expect(_extendedLeaks(widgets: false, sources: clean), isEmpty);
    expect(_extendedLeaks(widgets: true, sources: clean), isEmpty);
    expect(
      _extendedLeaks(
        widgets: true,
        sources: {
          'lib/shared/widgets/view.dart':
              "import 'package:unboundchat/services/logging/app_logger.dart';",
        },
      ),
      isEmpty,
      reason: 'Preserve the universal service allowlist',
    );
  });

  test('presentation layer does not leak service imports', () {
    final featuresDir = Directory(p.join('lib', 'features'));
    expect(
      featuresDir.existsSync(),
      isTrue,
      reason: 'expected lib/features to exist (run from repo root)',
    );

    final violations = <_Leak>[];
    final pendingHits = <_Leak>[];
    final pendingSeen = <String, Set<String>>{};

    for (final file in _presentationDartFiles(featuresDir)) {
      final importerPath = _toPosix(file.path);
      final imports = _serviceImports(file);
      for (final servicePath in imports) {
        if (_allowlist.containsKey(servicePath)) continue;

        final pinned = _pendingTriage[servicePath];
        if (pinned != null && pinned.contains(importerPath)) {
          pendingHits.add(_Leak(importerPath, servicePath));
          pendingSeen
              .putIfAbsent(servicePath, () => <String>{})
              .add(importerPath);
          continue;
        }
        violations.add(_Leak(importerPath, servicePath));
      }
    }

    // Stale-pin warning: importers listed in _pendingTriage that no
    // longer reference the service. Surface as a non-fatal warning to
    // encourage pruning the triage list as decoupling work lands.
    final stalePins = <_Leak>[];
    for (final entry in _pendingTriage.entries) {
      final seen = pendingSeen[entry.key] ?? const <String>{};
      for (final importer in entry.value) {
        if (!seen.contains(importer)) {
          stalePins.add(_Leak(importer, entry.key));
        }
      }
    }

    if (pendingHits.isNotEmpty) {
      stdout.writeln(
        '⚠ PENDING TRIAGE: ${pendingHits.length} pinned layering leaks '
        '(see _pendingTriage in this file).',
      );
    }
    if (stalePins.isNotEmpty) {
      stdout.writeln(
        '⚠ STALE TRIAGE PINS: ${stalePins.length} entries in '
        '_pendingTriage no longer correspond to real imports — prune '
        'them:',
      );
      for (final s in stalePins) {
        stdout.writeln('    ${s.importer} → ${s.service}');
      }
    }

    expect(
      pendingHits.length,
      lessThanOrEqualTo(_maxPendingTriageCount),
      reason:
          'Layering pending triage count regressed. Decouple the new '
          'presentation/service import or explicitly update the ratchet.',
    );

    expect(violations, isEmpty, reason: _formatViolations(violations));
  });
}

// ─────────────────────────────────────────────────────────────────────
// Helpers (private to this test file).
// ─────────────────────────────────────────────────────────────────────

class _Leak {
  final String importer;
  final String service;
  const _Leak(this.importer, this.service);

  @override
  String toString() => '$importer  →  $service';
}

Iterable<File> _presentationDartFiles(Directory featuresDir) sync* {
  for (final entity in featuresDir.listSync(
    recursive: true,
    followLinks: false,
  )) {
    if (entity is! File) continue;
    final posix = _toPosix(entity.path);
    if (!posix.endsWith('.dart')) continue;
    if (!posix.contains('/presentation/')) continue;
    yield entity;
  }
}

/// Returns the set of `services/...` paths imported by [file]. Uses the
/// analyzer package for AST-accurate directive parsing.
Set<String> _serviceImports(File file) {
  final result = <String>{};
  final parsed = parseFile(
    path: file.absolute.path,
    featureSet: FeatureSet.latestLanguageVersion(),
    throwIfDiagnostics: false,
  );
  for (final directive in parsed.unit.directives) {
    if (directive is! ImportDirective) continue;
    final uri = directive.uri.stringValue;
    if (uri == null) continue;
    final resolved = _resolveToServicePath(_toPosix(file.path), uri);
    if (resolved != null) result.add(resolved);
  }
  return result;
}

/// Maps an import URI to a `services/foo/bar.dart` path, or null if the
/// import does not resolve into `lib/services/`.
String? _resolveToServicePath(String importerPosixPath, String uri) {
  const pkgPrefix = 'package:unboundchat/';
  if (uri.startsWith(pkgPrefix)) {
    final rest = uri.substring(pkgPrefix.length);
    if (rest.startsWith('services/')) return rest;
    return null;
  }
  if (uri.startsWith('dart:') || uri.startsWith('package:')) return null;

  final importerSegments = importerPosixPath.split('/')..removeLast();
  final uriSegments = uri.split('/');
  final combined = <String>[...importerSegments, ...uriSegments];
  final normalized = <String>[];
  for (final seg in combined) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (normalized.isNotEmpty) normalized.removeLast();
      continue;
    }
    normalized.add(seg);
  }
  final resolved = normalized.join('/');
  const libServicesPrefix = 'lib/services/';
  if (resolved.startsWith(libServicesPrefix)) {
    return resolved.substring('lib/'.length);
  }
  return null;
}

String _toPosix(String path) => path.replaceAll('\\', '/');

String _formatViolations(List<_Leak> violations) {
  if (violations.isEmpty) return '';
  final buf = StringBuffer()
    ..writeln(
      'LAYERING VIOLATION: ${violations.length} unaccepted service '
      'imports from presentation.',
    )
    ..writeln();
  for (final v in violations) {
    buf
      ..writeln('  ${v.importer}')
      ..writeln('    →  ${v.service}')
      ..writeln();
  }
  buf
    ..writeln('Resolutions:')
    ..writeln(
      '  - Decouple: route through a feature-local repository or '
      'Riverpod provider.',
    )
    ..writeln(
      '  - Allowlist: if the import is a type-only or provider-only '
      're-export, add the service path to _allowlist in this file with '
      'a one-line rationale.',
    )
    ..writeln(
      '  - Pending triage: if this is acknowledged tech debt to fix '
      'later, add the (importer, service) pair to _pendingTriage with '
      'a TODO comment describing the planned refactor.',
    );
  return buf.toString();
}

/// Follow namespace URIs, including every conditional branch, through exports.
/// Like the existing direct-import policy, this checks file dependencies rather
/// than resolving individual symbols: show/hide never exempts a service edge.
/// Stop at the first service target so its existing allowlist semantics hold.
List<_Leak> _extendedLeaks({
  required bool widgets,
  Map<String, String>? sources,
}) {
  if (sources != null) {
    sources = {
      for (final entry in sources.entries) _toPosix(entry.key): entry.value,
    };
  }
  final units = <String, CompilationUnit>{};
  CompilationUnit? unit(String path) {
    if (sources != null) {
      final source = sources[path];
      if (source == null) return null;
      return units.putIfAbsent(
        path,
        () => parseString(content: source, throwIfDiagnostics: false).unit,
      );
    }
    if (!File(path).existsSync()) return null;
    return units.putIfAbsent(
      path,
      () => parseFile(
        path: File(path).absolute.path,
        featureSet: FeatureSet.latestLanguageVersion(),
        throwIfDiagnostics: false,
      ).unit,
    );
  }

  Set<String> exportedServices(String path, Set<String> visited) {
    if (!visited.add(path)) return {};
    if (path.startsWith('lib/services/')) {
      return {path.substring('lib/'.length)};
    }
    return {
      for (final directive in unit(path)?.directives ?? <Directive>[])
        if (directive is ExportDirective)
          for (final uri in _namespaceUris(directive))
            if (_resolveLibPath(path, uri) case final String target)
              ...exportedServices(target, visited),
    };
  }

  final importers = sources != null
      ? [
          for (final path in sources.keys)
            if (widgets
                ? (path.startsWith('lib/shared/') ||
                          path.startsWith('lib/core/')) &&
                      path.contains('/widgets/')
                : path.startsWith('lib/features/') &&
                      path.contains('/presentation/'))
              File(path),
        ]
      : widgets
      ? [
          for (final root in ['lib/shared', 'lib/core'])
            ...Directory(root)
                .listSync(recursive: true, followLinks: false)
                .whereType<File>()
                .map((file) => File(_toPosix(file.path)))
                .where(
                  (file) =>
                      file.path.endsWith('.dart') &&
                      file.path.contains('/widgets/'),
                ),
        ]
      : _presentationDartFiles(Directory('lib/features')).toList();
  final leaks = <_Leak>[];
  for (final file in importers) {
    final importer = _toPosix(file.path);
    final services = <String>{};
    for (final directive in unit(importer)!.directives) {
      if (directive is! NamespaceDirective) continue;
      for (final uri in _namespaceUris(directive)) {
        final target = _resolveLibPath(importer, uri);
        if (target == null) continue;
        services.addAll(exportedServices(target, {}));
      }
    }
    for (final service in services.toList()..sort()) {
      if (_allowlist.containsKey(service) ||
          (_pendingTriage[service]?.contains(importer) ?? false)) {
        continue;
      }
      leaks.add(_Leak(importer, service));
    }
  }
  return leaks..sort((a, b) => a.toString().compareTo(b.toString()));
}

Iterable<String> _namespaceUris(NamespaceDirective directive) sync* {
  final uri = directive.uri.stringValue;
  if (uri != null) yield uri;
  for (final config in directive.configurations) {
    final conditional = config.uri.stringValue;
    if (conditional != null) yield conditional;
  }
}

String? _resolveLibPath(String importer, String uri) {
  const prefix = 'package:unboundchat/';
  final resolved = uri.startsWith(prefix)
      ? p.posix.normalize('lib/${uri.substring(prefix.length)}')
      : uri.contains(':')
      ? null
      : p.posix.normalize(p.posix.join(p.posix.dirname(importer), uri));
  return resolved != null && resolved.startsWith('lib/') ? resolved : null;
}
