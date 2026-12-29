// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

const _register = 'docs/dependency_pin_owners.md';
const _version = r'\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?';
final _npmExact = RegExp('^(?:=\\s*)?v?$_version\$');
final _npmTag = RegExp(r'^[A-Za-z][A-Za-z0-9._-]*$');
final _caret = RegExp('^\\^$_version\$');
// Exempt only recognizable semver ranges. Unknown formats need review.
const _npmPartial =
    r'(?:\d+|[xX*])(?:\.(?:\d+|[xX*])){0,2}'
    r'(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?';
final _npmRange = RegExp(
  '^(?:[~^]|[<>]=?|=)? *v?$_npmPartial'
  '(?:(?: +| *\\|\\| *| +- +)(?:[~^]|[<>]=?|=)? *v?$_npmPartial)*\$',
);

/// Shipped first-party npm workspaces whose manifest pins require review.
///
/// The tracked-manifest contract rejects new unregistered workspaces. The
/// static claude_design lab is explicitly excluded; vendor manifests are
/// governed by the direct third_party inventory below.
const firstPartyNpmWorkspaces = [
  'admin',
  'website',
  'relay',
  'connector',
  'linux/browser',
];

/// Discovers review obligations from manifests, without resolving packages.
///
/// Keys use source paths plus JSON Pointer sections. Vendor keys are direct
/// directory paths; their specs record manifest names and package identities.
/// Throws with the input path on unreadable or malformed input.
/// [fileType] allows link rejection tests without OS symlink privileges.
Map<String, String> discoverDependencyPins(
  Directory root, {
  FileSystemEntityType Function(String) fileType = _fileType,
}) {
  final found = <String, String>{};
  const pubspec = 'pubspec.yaml';
  final dart = _readMap(root, pubspec, fileType);
  for (final section in [
    'dependencies',
    'dev_dependencies',
    'dependency_overrides',
  ]) {
    if (!dart.containsKey(section)) continue;
    final dependencies = _map(dart[section], '$pubspec#/$section');
    for (final entry in dependencies.entries) {
      final key = '$pubspec#/$section/${_pointer(entry.key)}';
      final spec = entry.value;
      _validateDartSpec(spec, key);
      if (section != 'dependency_overrides') {
        if (spec is Map && spec.containsKey('sdk')) continue;
        if (spec is String && _caret.hasMatch(spec)) continue;
      }
      // Unknown string constraints deliberately require review too.
      found[key] = _spec(spec, key);
    }
  }

  for (final app in firstPartyNpmWorkspaces) {
    final source = '$app/package.json';
    final data = _readMap(root, source, fileType);
    for (final section in [
      'dependencies',
      'devDependencies',
      'optionalDependencies',
      'peerDependencies',
    ]) {
      if (!data.containsKey(section)) continue;
      final dependencies = _map(data[section], '$source#/$section');
      for (final entry in dependencies.entries) {
        final key = '$source#/$section/${_pointer(entry.key)}';
        final spec = _text(entry.value, key);
        // Tags and workspace selectors are not exact release pins. Local
        // sources, git, URLs and unknown formats still need review.
        final constraint = spec.trim();
        final exempt =
            _npmRange.hasMatch(constraint) ||
            _npmTag.hasMatch(constraint) ||
            constraint.startsWith('workspace:');
        if (_npmExact.hasMatch(constraint) || !exempt) found[key] = spec;
      }
    }
    if (data.containsKey('overrides')) {
      void leaves(Object? value, String key) {
        if (value is Map) {
          final map = _map(value, key);
          if (map.isEmpty) _invalid(key, 'empty override has no spec');
          for (final entry in map.entries) {
            leaves(entry.value, '$key/${_pointer(entry.key)}');
          }
        } else {
          found[key] = _text(value, key);
        }
      }

      final key = '$source#/overrides';
      final overrides = _map(data['overrides'], key);
      for (final entry in overrides.entries) {
        leaves(entry.value, '$key/${_pointer(entry.key)}');
      }
    }
    if (data.containsKey('packageManager')) {
      final key = '$source#/packageManager';
      found[key] = _text(data['packageManager'], key);
    }
  }

  final vendorRoot = Directory(p.join(root.path, 'third_party'));
  if (fileType(vendorRoot.path) != FileSystemEntityType.directory) {
    _invalid('third_party', 'expected a readable directory, not a symlink');
  }
  final children = vendorRoot.listSync(followLinks: false)
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final child in children) {
    final source = 'third_party/${p.basename(child.path)}';
    if (fileType(child.path) == FileSystemEntityType.link) {
      _invalid(source, 'symlink is not a direct vendor root');
    }
    if (child is! Directory) continue;
    final manifests = <String, Object?>{};
    for (final name in ['pubspec.yaml', 'package.json']) {
      final path = '$source/$name';
      final type = fileType(p.join(root.path, path));
      if (type == FileSystemEntityType.notFound) continue;
      final manifest = _readMap(root, path, fileType);
      manifests[name] = {
        'name': _text(manifest['name'], '$path#/name'),
        'version': _text(manifest['version'], '$path#/version'),
      };
    }
    if (manifests.isEmpty) {
      _invalid(source, 'no recognizable pubspec.yaml or package.json');
    }
    found[source] = _spec(manifests, source);
  }
  return found;
}

/// Checks the register and prints actionable errors. The only IO is reading.
///
/// The CLI accepts --root for temporary fixture checks; callers can instead
/// inject a directory and sink. A nonzero result always means review is needed.
int runDependencyPinCheck(
  List<String> arguments, {
  Directory? root,
  StringSink? output,
  FileSystemEntityType Function(String) fileType = _fileType,
}) {
  final sink = output ?? stdout;
  if (arguments.isNotEmpty &&
      (arguments.length != 2 || arguments.first != '--root')) {
    sink.writeln(
      'Usage: dart run tool/check_dependency_pins.dart [--root PATH]',
    );
    return 64;
  }
  final directory = arguments.isEmpty
      ? root ?? Directory.current
      : Directory(arguments[1]);
  try {
    final obligations = discoverDependencyPins(directory, fileType: fileType);
    final document = _read(directory, _register, fileType);
    final blocks = RegExp(
      r'^\x60{3}yaml\s*\r?\n([\s\S]*?)^\x60{3}\s*$',
      multiLine: true,
    ).allMatches(document).toList();
    if (blocks.length != 1) {
      _invalid(_register, 'expected exactly one fenced YAML register');
    }
    final data = _yaml(blocks.single.group(1)!, _register);
    if (data is! List) {
      _invalid(_register, 'register must be a list of entries');
    }
    final seen = <String>{};
    final errors = <String>[];
    for (var index = 0; index < data.length; index++) {
      final location = '$_register entry ${index + 1}';
      final entry = _map(data[index], location);
      final key = _text(entry['key'], '$location key');
      if (!seen.add(key)) errors.add('$key: duplicate entry');
      for (final field in ['owner', 'rationale', 'removal']) {
        final value = entry[field];
        if (value is! String || value.trim().isEmpty || _placeholder(value)) {
          errors.add('$key: missing, empty or placeholder $field');
        }
      }
      if (!entry.containsKey('spec')) {
        errors.add('$key: missing spec');
      } else {
        final actual = _spec(entry['spec'], '$key spec');
        if (obligations.containsKey(key) && actual != obligations[key]) {
          errors.add(
            '$key: spec mismatch; review current source ${obligations[key]}',
          );
        }
      }
      if (!obligations.containsKey(key)) errors.add('$key: stale entry');
      final unknown = entry.keys.toSet().difference({
        'key',
        'spec',
        'owner',
        'rationale',
        'removal',
      });
      if (unknown.isNotEmpty) errors.add('$key: unknown fields $unknown');
    }
    for (final key in obligations.keys) {
      if (!seen.contains(key)) errors.add('$key: missing register entry');
    }
    for (final error in errors) {
      sink.writeln('FAIL: $error');
    }
    if (errors.isNotEmpty) return 1;
    sink.writeln(
      'Dependency pin ownership passed (${obligations.length} obligations).',
    );
    return 0;
  } on FileSystemException catch (error) {
    sink.writeln('FAIL: ${error.path}: ${error.message}');
    return 1;
  } on FormatException catch (error) {
    sink.writeln('FAIL: ${error.message}');
    return 1;
  }
}

/// Runs the read-only ownership checker.
void main(List<String> arguments) {
  exitCode = runDependencyPinCheck(arguments);
}

Never _invalid(String key, String message) =>
    throw FormatException('$key: $message');

FileSystemEntityType _fileType(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false);

String _read(
  Directory root,
  String source,
  FileSystemEntityType Function(String) fileType,
) {
  final file = File(p.join(root.path, source));
  if (fileType(file.path) != FileSystemEntityType.file) {
    _invalid(source, 'missing or unreadable regular file (symlinks rejected)');
  }
  return file.readAsStringSync();
}

Object? _yaml(String contents, String source) {
  try {
    return loadYaml(contents);
  } on YamlException catch (error) {
    _invalid(source, 'bad YAML: ${error.message}');
  }
}

Map<String, Object?> _readMap(
  Directory root,
  String source,
  FileSystemEntityType Function(String) fileType,
) {
  final contents = _read(root, source, fileType);
  Object? value;
  if (source.endsWith('.json')) {
    try {
      value = jsonDecode(contents);
    } on FormatException catch (error) {
      _invalid(source, 'bad JSON: ${error.message}');
    }
  } else {
    value = _yaml(contents, source);
  }
  return _map(value, source);
}

Map<String, Object?> _map(Object? value, String key) {
  if (value is! Map) _invalid(key, 'expected a map');
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    final name = _text(entry.key, key);
    result[name] = entry.value;
  }
  return result;
}

String _text(Object? value, String key) {
  if (value is! String || value.trim().isEmpty) {
    _invalid(key, 'expected a nonempty string');
  }
  return value;
}

void _validateDartSpec(Object? value, String key) {
  if (value is String) {
    _text(value, key);
    return;
  }
  final map = _map(value, key);
  final sources = [
    'sdk',
    'git',
    'path',
    'hosted',
  ].where(map.containsKey).toList();
  if (sources.length != 1 ||
      map.keys.any((field) => ![...sources, 'version'].contains(field))) {
    _invalid(
      key,
      'expected one sdk/git/path/hosted source with optional version',
    );
  }
  if (map.containsKey('version')) _text(map['version'], key);
  final source = sources.single;
  final detail = map[source];
  if (source == 'git' && detail is Map) {
    final git = _map(detail, key);
    _text(git['url'], '$key git.url');
    for (final entry in git.entries) {
      if (!['url', 'ref', 'path'].contains(entry.key)) {
        _invalid(key, 'unknown git field ${entry.key}');
      }
      _text(entry.value, '$key git.${entry.key}');
    }
  } else if (source == 'hosted' && detail is Map) {
    final hosted = _map(detail, key);
    _text(hosted['url'], '$key hosted.url');
    for (final entry in hosted.entries) {
      if (!['url', 'name'].contains(entry.key)) {
        _invalid(key, 'unknown hosted field ${entry.key}');
      }
      _text(entry.value, key);
    }
  } else {
    _text(detail, '$key $source');
  }
}

String _spec(Object? value, String key) {
  if (value is String) return _text(value, key);
  Object normalize(Object? node) {
    if (node is String) return _text(node, key);
    final map = _map(node, key);
    if (map.isEmpty) _invalid(key, 'empty spec map');
    final keys = map.keys.toList()..sort();
    return {for (final name in keys) name: normalize(map[name])};
  }

  return jsonEncode(normalize(value));
}

String _pointer(String value) =>
    value.replaceAll('~', '~0').replaceAll('/', '~1');

bool _placeholder(String value) {
  final text = value.trim().toLowerCase();
  return RegExp(
        r'\b(todo|tbd|fixme|placeholder|unassigned|unknown)\b',
      ).hasMatch(text) ||
      {
        'n/a',
        'na',
        'none',
        '-',
        '?',
        'later',
        'someone',
        'eventually',
        'when possible',
      }.contains(text);
}
