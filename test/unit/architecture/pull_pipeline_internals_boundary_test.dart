// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _pipelineRoot = 'lib/services/sync/sync_pipeline';
const _applier = '$_pipelineRoot/local_row_applier.dart';
const _context = '$_pipelineRoot/pull_pipeline_context.dart';

// These files implement the pull cycle, behind its requireOwner() guard.
// Keep membership explicit: a matching filename or part-of claim is not enough.
const _pullCycleFiles = {
  '$_pipelineRoot/pull_pipeline.dart',
  '$_pipelineRoot/entity_pull_loop.dart',
  '$_pipelineRoot/pull_pipeline_folders.dart',
  '$_pipelineRoot/pull_pipeline_conversations.dart',
  '$_pipelineRoot/pull_pipeline_messages.dart',
  '$_pipelineRoot/pull_pipeline_tool_data.dart',
  '$_pipelineRoot/pull_pipeline_agent_runs.dart',
  '$_pipelineRoot/pull_pipeline_agent_memories.dart',
  '$_pipelineRoot/pull_pipeline_cost_events.dart',
};

const _allowedImporters = {
  '$_pipelineRoot/pull_pipeline_folders.dart': {
    '$_pipelineRoot/pull_pipeline.dart',
  },
  '$_pipelineRoot/pull_pipeline_cost_events.dart': {
    '$_pipelineRoot/pull_pipeline.dart',
  },
  '$_pipelineRoot/pull_pipeline_tool_data.dart': {
    '$_pipelineRoot/pull_pipeline.dart',
  },
  '$_pipelineRoot/pull_pipeline_agent_memories.dart': {
    '$_pipelineRoot/pull_pipeline.dart',
  },
  '$_pipelineRoot/entity_pull_loop.dart': {
    '$_pipelineRoot/pull_pipeline_tool_data.dart',
    '$_pipelineRoot/pull_pipeline_agent_memories.dart',
    '$_pipelineRoot/pull_pipeline.dart',
    '$_pipelineRoot/pull_pipeline_folders.dart',
    '$_pipelineRoot/pull_pipeline_cost_events.dart',
  },
  _applier: _pullCycleFiles,
  _context: {
    ..._pullCycleFiles,
    // Orphan repair retains the pull cycle's database and ownership fences.
    '$_pipelineRoot/pull_pipeline_orphan_cleanup.dart',
    // Legacy metadata reconciliation retains the cycle's owner and cursors.
    '$_pipelineRoot/legacy_bootstrap_reconciler.dart',
    // Row application uses the owner-guarded context supplied by the pull cycle.
    _applier,
  },
};
// Scan tests too; no test currently needs an exception for either internal.

String _normalize(String path) => p.normalize(p.absolute(path));

String? _resolve(String importer, String target) {
  final uri = Uri.parse(target);
  final Uri resolved;
  if (uri.scheme == 'package') {
    if (uri.pathSegments.first != 'unboundchat') return null;
    resolved = Directory(
      'lib',
    ).absolute.uri.resolve(uri.pathSegments.skip(1).join('/'));
  } else {
    resolved = File(_normalize(importer)).uri.resolveUri(uri);
  }
  return resolved.scheme == 'file' ? _normalize(resolved.toFilePath()) : null;
}

List<String> _violations(Map<String, String> sources) {
  final allowed = {
    for (final entry in _allowedImporters.entries)
      _normalize(entry.key): entry.value.map(_normalize).toSet(),
  };
  final failures = <String>[];
  for (final entry in sources.entries) {
    final unit = parseString(content: entry.value, path: entry.key).unit;
    for (final directive in unit.directives) {
      final targets = <String?>[
        if (directive is UriBasedDirective) directive.uri.stringValue,
        if (directive is NamespaceDirective)
          ...directive.configurations.map((config) => config.uri.stringValue),
        if (directive is PartOfDirective) directive.uri?.stringValue,
      ];
      for (final target in targets.whereType<String>()) {
        final importers = allowed[_resolve(entry.key, target)];
        if (importers != null &&
            (directive is ExportDirective ||
                !importers.contains(_normalize(entry.key)))) {
          failures.add('${entry.key}: ${directive.toSource()}');
        }
      }
    }
  }
  return failures;
}

void main() {
  test('pull pipeline internals stay inside the owner-guarded pull cycle', () {
    final failures = _violations({
      for (final root in ['lib', 'test'])
        for (final file in Directory(
          root,
        ).listSync(recursive: true, followLinks: false).whereType<File>())
          if (file.path.endsWith('.dart')) file.path: file.readAsStringSync(),
    });
    expect(failures, isEmpty, reason: failures.join('\n'));
  });

  test('boundary reports forbidden directives from an in-memory file set', () {
    for (final internal in [
      'local_row_applier',
      'pull_pipeline_context',
      'entity_pull_loop',
      'pull_pipeline_folders',
      'pull_pipeline_cost_events',
      'pull_pipeline_tool_data',
      'pull_pipeline_agent_memories',
    ]) {
      for (final directive in [
        "import 'package:unboundchat/services/sync/sync_pipeline/$internal.dart';",
        "export './sync_pipeline/../sync_pipeline/$internal.dart';",
        "import 'safe.dart' if (dart.library.io) 'sync_pipeline/$internal.dart';",
        "export 'safe.dart' if (dart.library.io) 'sync_pipeline/$internal.dart';",
        "part 'sync_pipeline/$internal.dart';",
        "part of 'sync_pipeline/$internal.dart';",
      ]) {
        const importer = 'lib/services/sync/forbidden_importer.dart';
        expect(_violations({importer: directive}), ['$importer: $directive']);
      }
      const testImporter = 'test/forbidden_importer_test.dart';
      final directive = "import '../$_pipelineRoot/$internal.dart';";
      expect(_violations({testImporter: directive}), [
        '$testImporter: $directive',
      ]);
    }
  });

  test('allowlisted files cannot re-export internal libraries', () {
    for (final internal in [
      'local_row_applier',
      'pull_pipeline_context',
      'entity_pull_loop',
      'pull_pipeline_folders',
      'pull_pipeline_cost_events',
      'pull_pipeline_tool_data',
      'pull_pipeline_agent_memories',
    ]) {
      for (final directive in [
        "export '$internal.dart';",
        "export '$internal.dart' show InternalType;",
        "export '$internal.dart' hide InternalType;",
        "export 'safe.dart' if (dart.library.io) '$internal.dart';",
        "export '$internal.dart' if (dart.library.io) 'safe.dart';",
      ]) {
        for (final importer
            in _allowedImporters['$_pipelineRoot/$internal.dart']!) {
          expect(_violations({importer: directive}), ['$importer: $directive']);
        }
      }
    }
  });

  test(
    'allowlist permits only the declared pull cycle and context consumers',
    () {
      expect(
        _violations({
          for (final file in _pullCycleFiles)
            file:
                "import 'local_row_applier.dart';\n"
                "import 'pull_pipeline_context.dart';",
          _applier: "import 'pull_pipeline_context.dart';",
          'lib/unrelated.dart':
              "import 'package:other/local_row_applier.dart';\n"
              "// import '$_context';\n"
              "const text = \"import '$_applier';\";",
        }),
        isEmpty,
      );

      const directive = "import 'local_row_applier.dart';";
      for (final importer in [
        _applier,
        _context,
        '$_pipelineRoot/pull_pipeline_unlisted.dart',
      ]) {
        expect(_violations({importer: directive}), ['$importer: $directive']);
      }
    },
  );
}
