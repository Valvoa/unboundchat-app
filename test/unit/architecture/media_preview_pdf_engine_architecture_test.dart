// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The one file allowed to touch PDFium.
const _engineFile = 'lib/shared/widgets/media_preview/media_preview_pdfrx.dart';

/// The routes a reader opens by tapping a file. Nothing else may construct
/// the engine.
const _engineHosts = {
  'lib/features/chat/presentation/widgets/hermes_media_preview_route.dart',
  'lib/features/workspace/presentation/screens/workspace_file_viewer_screen.dart',
};

const _pdfiumPackages = {
  'pdfrx',
  'pdfrx_engine',
  'pdfium_dart',
  'pdfium_flutter',
};

List<File> _dartFiles(String root) =>
    Directory(root)
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));

String _relative(String path) => p.posix.joinAll(p.split(p.relative(path)));

/// Every URI a file depends on: imports, exports, parts and their
/// configurable variants.
List<String> _uris(CompilationUnit unit) => [
  for (final directive in unit.directives.whereType<UriBasedDirective>()) ...[
    ?directive.uri.stringValue,
    if (directive is NamespaceDirective)
      for (final configuration in directive.configurations)
        ?configuration.uri.stringValue,
  ],
];

/// The `lib/` file [uri] names from [from], or null outside the app.
String? _resolve(String from, String uri) {
  if (uri.startsWith('package:unboundchat/')) {
    return 'lib/${uri.substring('package:unboundchat/'.length)}';
  }
  if (uri.contains(':')) return null;
  return p.posix.normalize(p.posix.join(p.posix.dirname(from), uri));
}

void main() {
  final sources = {
    for (final file in _dartFiles('lib'))
      _relative(file.path): file.readAsStringSync(),
  };
  final units = {
    for (final entry in sources.entries)
      entry.key: parseString(content: entry.value, path: entry.key).unit,
  };

  test('only the preview engine file imports PDFium', () {
    final importers = <String>{};
    for (final entry in units.entries) {
      for (final uri in _uris(entry.value)) {
        if (!uri.startsWith('package:')) continue;
        final package = uri.substring('package:'.length).split('/').first;
        if (_pdfiumPackages.contains(package)) importers.add(entry.key);
      }
    }
    expect(importers, {_engineFile});
  });

  test('only the reader-opened preview routes construct the engine', () {
    // pdfrx 2.4.8 runs PDFium on one worker isolate per Dart isolate and has
    // no guard against a second Flutter engine in the same process, so it
    // must never run in a workmanager, foreground-task or headless engine.
    // A route the reader pushes by tapping a file is never built there.
    final users = {
      for (final entry in sources.entries)
        if (entry.key != _engineFile &&
            entry.value.contains('PdfrxMediaPreviewPdfEngine'))
          entry.key,
    };
    expect(users, _engineHosts);
  });

  test('no headless entry point can reach the engine', () {
    // Every `vm:entry-point` except main.dart starts a background engine
    // with its own small import graph; none of them may contain PDFium.
    // main.dart's background send runs the whole app, which is why the
    // construction sites above are pinned to user-opened routes as well.
    final entryPoints = [
      for (final entry in sources.entries)
        if (entry.key != 'lib/main.dart' &&
            entry.value.contains("@pragma('vm:entry-point')"))
          entry.key,
    ];
    expect(
      entryPoints,
      containsAll([
        'lib/services/backup/backup_scheduler_isolate.dart',
        'lib/services/background/streaming_notification_task_handler.dart',
        'lib/services/agent/runtime/schedule/schedule_headless.dart',
        'lib/services/e2e/device_key_headless.dart',
      ]),
    );
    for (final entryPoint in entryPoints) {
      final seen = <String>{};
      final pending = [entryPoint];
      while (pending.isNotEmpty) {
        final file = pending.removeLast();
        if (!seen.add(file)) continue;
        final unit = units[file];
        if (unit == null) continue;
        for (final uri in _uris(unit)) {
          final target = _resolve(file, uri);
          if (target != null) pending.add(target);
        }
      }
      expect(
        seen,
        isNot(contains(_engineFile)),
        reason: '$entryPoint reaches the PDFium preview engine',
      );
    }
  });

  test('the printing plugin is retired everywhere', () {
    // It fetched Roboto from fonts.gstatic.com on every PDF export and
    // shipped a second, 2022 PDFium on desktop.
    final importers = <String>[
      for (final root in ['lib', 'tool', 'test'])
        for (final file in _dartFiles(root))
          if (_uris(
            parseString(content: file.readAsStringSync(), path: file.path).unit,
          ).any((uri) => uri.startsWith('package:printing/')))
            _relative(file.path),
    ];
    expect(importers, isEmpty);
  });
}
