// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

typedef _Boundary = ({String group, String ownerRoot, List<String> src});

const _Boundary _capabilities = (
  group: 'capabilities_src_boundary',
  ownerRoot: 'lib/services/agent',
  src: ['capabilities', 'src'],
);
const _Boundary _hermesStore = (
  group: 'hermes_store_src_boundary',
  ownerRoot: 'lib/features/hermes',
  src: ['store', 'src'],
);
const _Boundary _relaySession = (
  group: 'relay_session_src_boundary',
  ownerRoot: 'lib/services/hermes',
  src: ['relay_session', 'src'],
);
const _boundaries = [_capabilities, _hermesStore, _relaySession];

typedef _Target = ({String target, String resolved});

String _ownerRoot(_Boundary boundary) =>
    p.normalize(p.absolute(boundary.ownerRoot));

bool _owns(_Boundary boundary, String path) =>
    p.isWithin(_ownerRoot(boundary), p.normalize(p.absolute(path)));

List<_Target> _targets(String path, String source) {
  final owner = p.normalize(p.absolute(path));
  final found = <_Target>[];
  final unit = parseString(content: source).unit;
  for (final directive in unit.directives.whereType<UriBasedDirective>()) {
    final targets = <String?>[
      directive.uri.stringValue,
      if (directive is NamespaceDirective)
        ...directive.configurations.map((entry) => entry.uri.stringValue),
    ];
    for (final target in targets.whereType<String>()) {
      final uri = Uri.parse(target);
      final Uri resolved;
      if (uri.scheme == 'package') {
        if (uri.pathSegments.first != 'unboundchat') continue;
        resolved = Directory(
          'lib',
        ).absolute.uri.resolve(uri.pathSegments.skip(1).join('/'));
      } else {
        resolved = File(owner).uri.resolveUri(uri);
      }
      if (resolved.scheme != 'file') continue;
      found.add((target: target, resolved: resolved.toFilePath()));
    }
  }
  return found;
}

List<String> _match(_Boundary boundary, String path, List<_Target> targets) {
  final srcRoot = p.joinAll([_ownerRoot(boundary), ...boundary.src]);
  return [
    for (final entry in targets)
      if (p.isWithin(srcRoot, p.normalize(entry.resolved)))
        '$path: ${entry.target}',
  ];
}

List<String> _violations(_Boundary boundary, String path, String source) {
  if (_owns(boundary, path)) return [];
  return _match(boundary, path, _targets(path, source));
}

typedef _Failure = ({Object error, StackTrace stackTrace});

/// One `lib/` file after reading and parsing it once: a read error, a parse
/// error, or the failures each boundary reports for it, in `_boundaries`
/// order. Source text and the syntax tree are not kept.
typedef _ScannedFile = ({
  String path,
  _Failure? readError,
  _Failure? parseError,
  List<List<String>> failures,
});

// Top-level finals initialise on first read, so only the scan tests build it.
final List<_ScannedFile> _scannedLib = [
  for (final file in Directory(
    'lib',
  ).listSync(recursive: true).whereType<File>())
    if (file.path.endsWith('.dart')) _scan(file),
];

_ScannedFile _scan(File file) {
  final String source;
  try {
    source = file.readAsStringSync();
  } catch (error, stackTrace) {
    return (
      path: file.path,
      readError: (error: error, stackTrace: stackTrace),
      parseError: null,
      failures: const [],
    );
  }
  final List<_Target> targets;
  try {
    targets = _targets(file.path, source);
  } catch (error, stackTrace) {
    return (
      path: file.path,
      readError: null,
      parseError: (error: error, stackTrace: stackTrace),
      failures: const [],
    );
  }
  return (
    path: file.path,
    readError: null,
    parseError: null,
    failures: [
      for (final boundary in _boundaries) _match(boundary, file.path, targets),
    ],
  );
}

void _expectLibStaysOutside(_Boundary boundary) {
  final index = _boundaries.indexOf(boundary);
  final failures = <String>[];
  for (final file in _scannedLib) {
    if (file.readError case final failure?) {
      Error.throwWithStackTrace(failure.error, failure.stackTrace);
    }
    if (_owns(boundary, file.path)) continue;
    if (file.parseError case final failure?) {
      Error.throwWithStackTrace(failure.error, failure.stackTrace);
    }
    failures.addAll(file.failures[index]);
  }
  expect(failures, isEmpty, reason: failures.join('\n'));
}

void main() {
  group(_capabilities.group, () {
    test('capabilities/src stays internal to services/agent', () {
      _expectLibStaysOutside(_capabilities);
    });

    test('boundary catches relative, package and conditional back-edges', () {
      const path = 'lib/features/capability_probe.dart';
      for (final source in [
        "import '../services/agent/capabilities/src/workspace_capability.dart';",
        "export 'package:unboundchat/services/agent/capabilities/src/workspace_capability.dart';",
        "import 'safe.dart' if (dart.library.io) '../services/agent/capabilities/src/workspace_capability.dart';",
        "part '../services/agent/capabilities/src/workspace_capability.dart';",
      ]) {
        expect(_violations(_capabilities, path, source), hasLength(1));
      }
    });

    test('boundary permits internal imports and unrelated paths', () {
      expect(
        _violations(
          _capabilities,
          'lib/services/agent/agent_capability_kernel.dart',
          "import 'capabilities/src/workspace_capability.dart';",
        ),
        isEmpty,
      );
      expect(
        _violations(
          _capabilities,
          'lib/features/capability_probe.dart',
          "import '../services/agent/capabilities/src_other/helper.dart';",
        ),
        isEmpty,
      );
    });
  });

  group(_hermesStore.group, () {
    test('store/src stays internal to features/hermes', () {
      _expectLibStaysOutside(_hermesStore);
    });

    test('boundary catches relative, package and conditional back-edges', () {
      const path = 'lib/features/capability_probe.dart';
      for (final source in [
        "import 'hermes/store/src/hermes_store_projections.dart';",
        "export 'package:unboundchat/features/hermes/store/src/hermes_store_projections.dart';",
        "import 'safe.dart' if (dart.library.io) 'hermes/store/src/hermes_store_projections.dart';",
        "part 'hermes/store/src/hermes_store_projections.dart';",
      ]) {
        expect(_violations(_hermesStore, path, source), hasLength(1));
      }
    });

    test('boundary permits internal imports and unrelated paths', () {
      expect(
        _violations(
          _hermesStore,
          'lib/features/hermes/drift_hermes_messenger_repository.dart',
          "import 'store/src/hermes_store_projections.dart';",
        ),
        isEmpty,
      );
      expect(
        _violations(
          _hermesStore,
          'lib/features/capability_probe.dart',
          "import 'hermes/store/src_other/helper.dart';",
        ),
        isEmpty,
      );
    });
  });

  group(_relaySession.group, () {
    test('relay_session/src stays internal to services/hermes', () {
      _expectLibStaysOutside(_relaySession);
    });

    test('boundary catches relative, package and conditional back-edges', () {
      const path = 'lib/features/relay_session_probe.dart';
      for (final source in [
        "import '../services/hermes/relay_session/src/gateway_session.dart';",
        "export 'package:unboundchat/services/hermes/relay_session/src/gateway_session.dart';",
        "import 'safe.dart' if (dart.library.io) '../services/hermes/relay_session/src/gateway_session.dart';",
        "part '../services/hermes/relay_session/src/gateway_session.dart';",
      ]) {
        expect(_violations(_relaySession, path, source), hasLength(1));
      }
    });

    test('boundary permits internal imports and unrelated paths', () {
      expect(
        _violations(
          _relaySession,
          'lib/services/hermes/hermes_relay_session.dart',
          "import 'relay_session/src/gateway_session.dart';",
        ),
        isEmpty,
      );
      expect(
        _violations(
          _relaySession,
          'lib/features/relay_session_probe.dart',
          "import '../services/hermes/relay_session/src_other/helper.dart';",
        ),
        isEmpty,
      );
    });
  });
}
