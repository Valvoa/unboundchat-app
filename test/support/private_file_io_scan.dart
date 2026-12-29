// SPDX-License-Identifier: MIT
/// Finite source guard, not a data-flow or device-encryption proof.
///
/// Every Dart file, including parts and generated files, is parsed. Distinctive
/// file APIs are checked even on unresolved receivers. Ambiguous open/copy/
/// rename/write calls require individual review; an identifier's spelling never
/// grants permission. Local declarations help identify file-backed sinks.
/// In-memory collection add calls are not disk operations. Dynamic dispatch,
/// reflective method calls, FFI, plugin internals and OS persistence need device
/// checks on Windows, Android, iOS, macOS and Linux.
///
/// Covered families: File reads/writes/copy/rename/open/truncate (including
/// sync forms), RandomAccessFile writes, IOSink writes/add/addStream, preference
/// setters, SQLCipher open/export, picker/recorder/compressor/download/save,
/// image/media file readers, share/gallery, browser and crash SDK boundaries.
/// File construction, existence checks and memory streams are not banned.
library;

import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:path/path.dart' as p;

/// One AST call. Positions are diagnostics only; ordinals distinguish repeats.
///
/// The stable key is file + declaration + API + ordinal within that declaration
/// and API. Source tokens are checked separately so a replacement cannot inherit
/// approval. Blank lines and comments do not affect either check.
class PrivateIoSite {
  const PrivateIoSite({
    required this.file,
    required this.line,
    required this.column,
    required this.ordinal,
    required this.declaration,
    required this.operation,
    required this.anchor,
    required this.kind,
    this.keyExpression,
  });

  final String file;
  final int line;
  final int column;
  final int ordinal;
  final String declaration;
  final String operation;
  final String anchor;
  final String kind;
  final String? keyExpression;

  Map<String, dynamic> toJson() => {
    'file': file,
    'ordinal': ordinal,
    'declaration': declaration,
    'operation': operation,
    'anchor': anchor,
    'kind': kind,
    if (keyExpression != null) 'keyExpression': keyExpression,
  };

  String get identity => _identity(toJson());
  String get diagnostic => '$file:$line:$column $operation ($declaration)';
}

/// Accept Windows separators in caller input, but store only normalized paths.
String normalizePrivateIoPath(String path) =>
    p.posix.normalize(path.replaceAll(r'\', '/'));

String _identity(Map<String, dynamic> row) => jsonEncode([
  normalizePrivateIoPath(row['file'] as String),
  row['ordinal'],
  row['declaration'],
  row['operation'],
]);

/// AST token spelling pins arguments and receivers without pinning whitespace.
String privateIoAnchor(AstNode node) {
  final tokens = <String>[];
  var token = node.beginToken;
  while (true) {
    tokens.add(token.lexeme);
    if (token == node.endToken) break;
    token = token.next!;
  }
  return tokens.join(' ');
}

String _declaration(AstNode node) {
  final names = <String>[];
  String? variable;
  for (AstNode? parent = node.parent; parent != null; parent = parent.parent) {
    if (parent is MethodDeclaration) names.add(parent.name.lexeme);
    if (parent is FunctionDeclaration) names.add(parent.name.lexeme);
    if (parent is ConstructorDeclaration) {
      names.add(parent.name?.lexeme ?? 'new');
    }
    if (parent is ClassDeclaration) {
      if (names.isEmpty && variable != null) names.add(variable);
      names.add(parent.namePart.typeName.lexeme);
    }
    if (parent is MixinDeclaration) names.add(parent.name.lexeme);
    if (parent is ExtensionDeclaration) {
      names.add(parent.name?.lexeme ?? '<extension>');
    }
    if (parent is VariableDeclaration && names.isEmpty) {
      variable ??= parent.name.lexeme;
    }
  }
  return names.isEmpty ? variable ?? '<top-level>' : names.reversed.join('.');
}

/// The scan never grants permissions; see [updatePrivateFileInventory].
List<PrivateIoSite> scanPrivateFileIo({required Directory sourceRoot}) {
  final lib = Directory(p.join(sourceRoot.path, 'lib'));
  if (!lib.existsSync()) {
    throw ArgumentError('Missing source root: ${lib.path}');
  }
  final files =
      lib
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  final sites = <PrivateIoSite>[];
  for (final file in files) {
    final parsed = parseString(
      content: file.readAsStringSync(),
      path: file.path,
      throwIfDiagnostics: false,
    );
    // Syntax diagnostics are handled by flutter analyze. Parts are deliberately
    // parsed on their own; unresolved operations still need exact review.
    final bindings = _Bindings()..collect(parsed.unit);
    final ordinals = <String, int>{};
    parsed.unit.accept(
      _IoVisitor(bindings, (node, operation, kind, key) {
        final location = parsed.lineInfo.getLocation(node.offset);
        final declaration = _declaration(node);
        final ordinalKey = jsonEncode([declaration, operation]);
        final ordinal = ordinals.update(
          ordinalKey,
          (n) => n + 1,
          ifAbsent: () => 1,
        );
        sites.add(
          PrivateIoSite(
            file: normalizePrivateIoPath(
              p.relative(file.absolute.path, from: sourceRoot.absolute.path),
            ),
            line: location.lineNumber,
            column: location.columnNumber,
            declaration: declaration,
            ordinal: ordinal,
            operation: operation,
            anchor: privateIoAnchor(node),
            kind: kind,
            keyExpression: key,
          ),
        );
      }),
    );
  }
  sites.sort((a, b) => a.identity.compareTo(b.identity));
  return sites;
}

class _Bindings extends RecursiveAstVisitor<void> {
  final declarations = <String, List<AstNode>>{};

  void collect(CompilationUnit unit) => unit.accept(this);

  void _add(String name, AstNode node) =>
      declarations.putIfAbsent(name, () => []).add(node);

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    _add(node.name.lexeme, node);
    super.visitVariableDeclaration(node);
  }

  @override
  void visitSimpleFormalParameter(SimpleFormalParameter node) {
    if (node.name != null) _add(node.name!.lexeme, node);
    super.visitSimpleFormalParameter(node);
  }

  AstNode _scope(AstNode node) {
    for (var parent = node.parent; parent != null; parent = parent.parent) {
      if (parent is Block ||
          parent is FunctionExpression ||
          parent is MethodDeclaration ||
          parent is ClassDeclaration ||
          parent is CompilationUnit) {
        return parent;
      }
    }
    return node.root;
  }

  AstNode? lookup(String name, AstNode use) {
    final candidates = (declarations[name] ?? []).where((node) {
      final scope = _scope(node);
      return scope.offset <= use.offset && scope.end >= use.end;
    }).toList()..sort((a, b) => _scope(a).length.compareTo(_scope(b).length));
    return candidates.isEmpty ? null : candidates.first;
  }

  String typeOf(Expression? value, AstNode use, [int depth = 0]) {
    if (value == null || depth > 12) return '';
    if (value is AwaitExpression) {
      return typeOf(value.expression, use, depth + 1);
    }
    if (value is ParenthesizedExpression) {
      return typeOf(value.expression, use, depth + 1);
    }
    if (value is PostfixExpression) {
      return typeOf(value.operand, use, depth + 1);
    }
    if (value is CascadeExpression) return typeOf(value.target, use, depth + 1);
    if (value is InstanceCreationExpression) {
      return value.constructorName.type
          .toSource()
          .split('<')
          .first
          .split('.')
          .last;
    }
    if (value is MethodInvocation) {
      final name = value.methodName.name;
      if (name == 'openWrite') return 'IOSink';
      if (name == 'open' || name == 'openSync') {
        final receiver = typeOf(value.realTarget, use, depth + 1);
        if (receiver == 'File') return 'RandomAccessFile';
      }
      // parseString represents unresolved constructor calls as method calls.
      if (const {
        'File',
        'Directory',
        'StringBuffer',
        'BytesBuilder',
        'StreamController',
        'IOSink',
        'XmlElement',
      }.contains(name)) {
        return name;
      }
      if (const {
        'copy',
        'rename',
        'writeAsBytes',
        'writeAsString',
      }.contains(name)) {
        return typeOf(value.realTarget, use, depth + 1);
      }
    }
    String? name;
    if (value is SimpleIdentifier) name = value.name;
    if (value is PrefixedIdentifier) {
      if (value.identifier.name == 'sink' &&
          typeOf(value.prefix, use, depth + 1) == 'StreamController') {
        return 'MemorySink';
      }
      name = value.identifier.name;
    }
    if (value is PropertyAccess) {
      if (value.propertyName.name == 'sink' &&
          typeOf(value.realTarget, use, depth + 1) == 'StreamController') {
        return 'MemorySink';
      }
      name = value.propertyName.name;
    }
    if (name == null) return '';
    final definition = lookup(name, use);
    if (definition is SimpleFormalParameter) {
      return definition.type
              ?.toSource()
              .replaceAll('?', '')
              .split('<')
              .first
              .split('.')
              .last ??
          '';
    }
    if (definition is VariableDeclaration) {
      final list = definition.parent;
      if (list is VariableDeclarationList && list.type != null) {
        return list.type!
            .toSource()
            .replaceAll('?', '')
            .split('<')
            .first
            .split('.')
            .last;
      }
      return typeOf(definition.initializer, definition, depth + 1);
    }
    return '';
  }
}

typedef _Record =
    void Function(AstNode node, String operation, String kind, String? key);

class _IoVisitor extends RecursiveAstVisitor<void> {
  _IoVisitor(this.bindings, this.record);
  final _Bindings bindings;
  final _Record record;

  static const preferences = {
    'setBool',
    'setInt',
    'setDouble',
    'setString',
    'setStringList',
  };
  static const raw = {
    'writeAsBytes',
    'writeAsBytesSync',
    'writeAsString',
    'writeAsStringSync',
    'copy',
    'copySync',
    'rename',
    'renameSync',
    'openWrite',
    'open',
    'openSync',
    'writeFrom',
    'writeFromSync',
    'writeByte',
    'writeByteSync',
    'writeString',
    'writeStringSync',
    'truncate',
    'truncateSync',
    'readAsBytes',
    'readAsBytesSync',
    'readAsString',
    'readAsStringSync',
    'readAsLines',
    'readAsLinesSync',
    'openRead',
  };
  static const plugins = {
    'saveTo',
    'saveFile',
    'download',
    'downloadUri',
    'compressAndGetFile',
    'pickFiles',
    'pickImage',
    'pickMultiImage',
    'pickVideo',
    'retrieveLostData',
    'setFilePath',
    'setSourceDeviceFile',
    'shareXFiles',
    'putImage',
    'putVideo',
    'putImageBytes',
    'setAudioSource',
    'setAsset',
  };
  static const constructors = {
    'Image.file',
    'FileImage',
    'DeviceFileSource',
    'AudioSource.file',
    'VideoPlayerController.file',
    'CachedNetworkImage',
    'AssistantRemoteImage',
    'HeadlessInAppWebView',
    'InAppWebViewSettings',
  };

  void _call(AstNode node, String name, Expression? target, ArgumentList args) {
    final type = bindings.typeOf(target, node);
    final receiver = target?.toSource() ?? '';
    final qualified = receiver.isEmpty ? name : '$receiver.$name';
    if (preferences.contains(name)) {
      record(
        node,
        name,
        'preference',
        args.arguments.isEmpty
            ? '<missing>'
            : privateIoAnchor(args.arguments.first),
      );
    } else if (constructors.contains(qualified) ||
        constructors.contains(name) ||
        qualified == 'SentryFlutter.init' ||
        qualified == 'NativeDatabase.createInBackground' ||
        (name == 'invokeMethod' &&
            args.arguments.isNotEmpty &&
            args.arguments.first is SimpleStringLiteral &&
            const {
              'export',
              'saveFile',
              'shareFile',
              'openFile',
              'record',
            }.contains((args.arguments.first as SimpleStringLiteral).value)) ||
        (name == 'share' && args.toSource().contains('ShareParams'))) {
      record(node, qualified, 'plugin', null);
    } else if (plugins.contains(name) ||
        (name == 'start' &&
            args.arguments.whereType<NamedExpression>().any(
              (arg) => arg.name.label.name == 'path',
            ))) {
      record(node, name, 'plugin', null);
    } else if (const {'create', 'createSync'}.contains(name) &&
        type == 'File') {
      record(node, name, 'disk-or-review', null);
    } else if (raw.contains(name)) {
      record(
        node,
        name,
        name.startsWith('read') || name == 'openRead'
            ? 'read'
            : 'disk-or-review',
        null,
      );
    } else if (const {
      'write',
      'writeln',
      'writeAll',
      'addStream',
    }.contains(name)) {
      if (!const {
        'StringBuffer',
        'BytesBuilder',
        'StreamController',
        'MemorySink',
      }.contains(type)) {
        record(node, name, 'sink-or-boundary', null);
      }
    } else if (const {'add', 'addError'}.contains(name) &&
        const {'IOSink', 'RandomAccessFile'}.contains(type)) {
      record(node, name, 'sink', null);
    } else if (name == 'backup' ||
        (name == 'execute' &&
            RegExp(
              r'ATTACH DATABASE|VACUUM\s+INTO',
            ).hasMatch(args.toSource()))) {
      record(node, name, 'sqlcipher', null);
    } else if (name == 'read' && type == 'RandomAccessFile') {
      record(node, name, 'read', null);
    } else if (name == 'select' &&
        args.toSource().contains('sqlcipher_export')) {
      record(node, 'sqlcipher_export', 'sqlcipher', null);
    }
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    _call(node, node.methodName.name, node.realTarget, node.argumentList);
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final name = node.constructorName.toSource();
    if (constructors.contains(name)) {
      record(node, name, 'plugin', null);
    }
    super.visitInstanceCreationExpression(node);
  }
}

/// Load once, with errors surfaced as fixture failures rather than permissions.
Map<String, dynamic> loadPrivateFileInventory(File file) =>
    (jsonDecode(file.readAsStringSync()) as Map).cast<String, dynamic>();

bool _text(Object? value) => value is String && value.trim().isNotEmpty;
bool _phases(Object? value) =>
    value is List &&
    value.isNotEmpty &&
    value.every((item) => item is int && item >= 2 && item <= 15);

bool _sourcePath(Object? value) =>
    _text(value) &&
    !value.toString().contains(RegExp(r'[*?{}]')) &&
    !p.posix.isAbsolute(normalizePrivateIoPath(value.toString())) &&
    !normalizePrivateIoPath(value.toString()).startsWith('../');

/// Shared schema validation. No count baseline or broad source permission.
List<String> validatePrivateFileInventory(Map<String, dynamic> inventory) {
  final errors = <String>[];
  if (inventory['version'] != 2) errors.add('inventory: version must be 2');
  final classes = inventory['classes'];
  final entries = inventory['entries'];
  if (classes is! List || entries is! List) {
    return [...errors, 'inventory: classes and entries must be lists'];
  }
  final ids = <String>{};
  for (final value in classes) {
    if (value is! Map) {
      errors.add('inventory: malformed class');
      continue;
    }
    final row = value.cast<String, dynamic>();
    for (final key in [
      'id',
      'payload',
      'ownership',
      'lifetime',
      'protection',
      'treatment',
    ]) {
      if (!_text(row[key])) errors.add('class ${row['id']}: missing $key');
    }
    if (row['id'] is String &&
        !RegExp(r'^[a-z][a-z0-9-]*$').hasMatch(row['id'] as String)) {
      errors.add('class ${row['id']}: invalid ID');
    }
    if (row['id'] is String && !ids.add(row['id'] as String)) {
      errors.add('duplicate class ${row['id']}');
    }
  }
  final evidence = inventory['evidence'] ?? <Object>[];
  final evidenceIds = <String>{};
  if (evidence is! List) {
    errors.add('inventory: evidence must be a list');
  } else {
    for (final value in evidence) {
      if (value is! Map) {
        errors.add('inventory: malformed evidence');
        continue;
      }
      final label = 'evidence ${value['id']}';
      if (!_text(value['id']) || !evidenceIds.add(value['id'] as String)) {
        errors.add('$label: missing or duplicate ID');
      }
      if (!_sourcePath(value['file']) ||
          !_text(value['source']) ||
          !_text(value['declaration']) ||
          !_text(value['reason']) ||
          value.containsKey('line') ||
          value.containsKey('column')) {
        errors.add('$label: exact source evidence required');
      }
      if (!const {
        'source',
        'key-definition',
        'plugin',
        'native',
      }.contains(value['kind'])) {
        errors.add('$label: invalid evidence kind');
      }
      final native = value['kind'] == 'native' || value['kind'] == 'plugin';
      if (native
          ? value['status'] != 'unverified'
          : value['status'] != 'source-confirmed') {
        errors.add(
          '$label: invalid evidence status; native proof is unverified',
        );
      }
      final refs = value['classes'];
      if (refs is! List ||
          refs.isEmpty ||
          refs.any((id) => !ids.contains(id))) {
        errors.add('$label: unknown or missing class IDs');
      }
      if (value['disposition'] == 'route') {
        if (!_phases(value['phases'])) {
          errors.add('$label: invalid routing phase');
        }
      } else if (value['disposition'] != 'retained' ||
          value['phases'] is! List ||
          (value['phases'] as List).isNotEmpty) {
        errors.add('$label: invalid retained disposition');
      }
    }
  }
  final identities = <String>{};
  for (var index = 0; index < entries.length; index++) {
    final value = entries[index];
    if (value is! Map) {
      errors.add('entry $index: malformed record');
      continue;
    }
    final row = value.cast<String, dynamic>();
    final label = '${row['file']} ${row['declaration']} ${row['operation']}';
    if (row.containsKey(privateFileReviewField)) {
      // Placeholders are expected to be incomplete; one error says why.
      errors.add(
        '$label #${row['ordinal']}: $_needsReview — '
        '${row[privateFileReviewField]}; ${row['anchor']}',
      );
      if (_text(row['file']) && row['ordinal'] is int) {
        identities.add(_identity(row));
      }
      continue;
    }
    var valid = true;
    for (final key in [
      'file',
      'declaration',
      'operation',
      'anchor',
      'kind',
      'reason',
      'disposition',
    ]) {
      if (!_text(row[key])) {
        errors.add('$label: missing $key');
        valid = false;
      }
    }
    if (!_sourcePath(row['file']) ||
        !normalizePrivateIoPath(row['file'].toString()).startsWith('lib/') ||
        !row['file'].toString().endsWith('.dart') ||
        [
          'declaration',
          'operation',
        ].any((key) => row[key].toString().contains(RegExp(r'[*?]'))) ||
        row.keys.any(
          (key) =>
              const {'count', 'glob', 'pattern', 'directory'}.contains(key),
        )) {
      errors.add('$label: broad or invalid source permission');
      valid = false;
    }
    if (row['ordinal'] is! int ||
        (row['ordinal'] as int) <= 0 ||
        row.containsKey('line') ||
        row.containsKey('column')) {
      errors.add('$label: positive ordinal required; positions are not keys');
      valid = false;
    }
    final references = row['classes'];
    if (references is! List ||
        references.isEmpty ||
        references.any((id) => !ids.contains(id))) {
      errors.add('$label: unknown or missing class IDs');
    }
    if (row['disposition'] == 'route') {
      if (!_phases(row['phases'])) errors.add('$label: invalid routing phase');
    } else if (row['disposition'] == 'retained') {
      if (row['phases'] is! List || (row['phases'] as List).isNotEmpty) {
        errors.add('$label: retained boundary must not claim removal');
      }
    } else {
      errors.add('$label: invalid disposition');
    }
    if (!const {
      'preference',
      'plugin',
      'read',
      'disk-or-review',
      'sink-or-boundary',
      'sink',
      'sqlcipher',
    }.contains(row['kind'])) {
      errors.add('$label: unknown operation kind');
    }
    if (row['kind'] == 'preference') {
      final key = row['preference'];
      if (key is! Map ||
          !_text(key['domain']) ||
          !const {
            'content',
            'private-metadata',
            'safe-bootstrap-public',
            'secure-storage',
            'reviewed-domain',
          }.contains(key['classification']) ||
          key['definitions'] is! List ||
          (key['definitions'] as List).isEmpty ||
          (key['definitions'] as List).any((id) => !evidenceIds.contains(id)) ||
          key['keys'] is! List ||
          (key['keys'] as List).isEmpty ||
          !(key['keys'] as List).every(_text) ||
          !_text(row['keyExpression'])) {
        errors.add(
          '$label: preference needs a key domain and source definitions',
        );
      }
    }
    if (row['kind'] == 'preference' && row['preference'] is Map) {
      final key = row['preference'] as Map;
      final keys = key['keys'];
      final classifications = key['keyClassifications'];
      if (keys is! List ||
          classifications is! Map ||
          classifications.length != keys.length ||
          keys.any(
            (name) => !const {
              'content',
              'private-metadata',
              'safe-bootstrap-public',
              'secure-storage',
            }.contains(classifications[name]),
          )) {
        errors.add('$label: every preference key needs its own classification');
      }
    }
    if (valid && !identities.add(_identity(row))) {
      errors.add('$label: duplicate exact permission');
    }
  }
  return errors..sort();
}

/// The same check is used for the checkout and throwaway source trees.
List<String> checkPrivateFileIo({
  required Directory sourceRoot,
  required Map<String, dynamic> inventory,
}) {
  final errors = validatePrivateFileInventory(inventory);
  final entries = inventory['entries'];
  // Review placeholders still pin their site, so the scan stays meaningful.
  if (errors.any((e) => !e.contains(_needsReview)) || entries is! List) {
    return errors;
  }
  final evidenceSources = <String, String>{};
  for (final value in (inventory['evidence'] as List? ?? <Object>[])) {
    final row = (value as Map).cast<String, dynamic>();
    final file = File(
      p.join(sourceRoot.path, normalizePrivateIoPath(row['file'] as String)),
    );
    if (!file.existsSync()) {
      errors.add('${row['file']}: missing evidence ${row['id']}');
      continue;
    }
    // Evidence spans can cross declarations (including native code). They
    // are reviewed source excerpts, not permissions for scanner findings.
    final source = row['source'] as String;
    final isDart = file.path.endsWith('.dart');
    final actual = evidenceSources.putIfAbsent(file.path, () {
      final content = file.readAsStringSync();
      return isDart ? _sourceTokens(content) : content;
    });
    final expected = isDart ? _sourceTokens(source) : source;
    if (!actual.contains(expected)) {
      errors.add('${row['file']}: STALE source evidence ${row['id']}');
    }
  }
  final pending = <String, Map<String, dynamic>>{
    for (final row in entries)
      _identity((row as Map).cast<String, dynamic>()): row
          .cast<String, dynamic>(),
  };
  for (final site in scanPrivateFileIo(sourceRoot: sourceRoot)) {
    final allowed = pending[site.identity];
    if (allowed == null ||
        allowed['anchor'] != site.anchor ||
        allowed['kind'] != site.kind ||
        allowed['keyExpression'] != site.keyExpression) {
      errors.add(
        '${site.diagnostic}: UNLISTED ${site.kind}; '
        'class/reason required; ${site.anchor}',
      );
    } else {
      pending.remove(site.identity);
    }
  }
  for (final row in pending.values) {
    errors.add(
      '${row['file']} ${row['declaration']} '
      '${row['operation']} #${row['ordinal']}: STALE ${row['classes']} — ${row['reason']}',
    );
  }
  return errors..sort();
}

// Token boundaries preserve string contents while ignoring layout and comments.
// Use the scanner token chain, even for evidence excerpts that are not units.
String _sourceTokens(String source) {
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  final tokens = <String>[];
  var token = unit.beginToken;
  while (!token.isEof) {
    if (!token.isSynthetic) tokens.add(jsonEncode(token.lexeme));
    token = token.next!;
  }
  return tokens.join(' ');
}

const privateFileInventoryPath = 'test/fixtures/private_file_io_inventory.json';

/// Environment switch read by the architecture contract test.
const privateFileInventoryUpdateEnv = 'UPDATE_PRIVATE_FILE_INVENTORY';

const privateFileInventoryUpdateCommand =
    '$privateFileInventoryUpdateEnv=1 flutter test --no-pub '
    'test/unit/architecture/private_file_io_contract_test.dart';

/// Present only on entries a human still has to classify or confirm.
const privateFileReviewField = 'review';

const _needsReview = 'NEEDS REVIEW';

const _newSiteReview =
    'NEW call: classify this entry (classes, reason, disposition, phases; '
    'preferences also need the preference block and key-definition '
    'evidence), then delete "review"';

const _changedSiteReview =
    'CHANGED call: the previous classification was carried over; confirm it '
    'still holds for the new tokens, then delete "review"';

/// Actionable failure text for the checked-in inventory.
String privateFileInventoryFailure(List<String> errors) => [
  'Private file I/O inventory is out of date (${errors.length} ${errors.length == 1 ? 'problem' : 'problems'}):',
  for (final error in errors) '  $error',
  '',
  'Fix: run',
  '  $privateFileInventoryUpdateCommand',
  'then classify every entry that has a "review" field in '
      '$privateFileInventoryPath and delete that field. STALE source evidence '
      '(native/plugin excerpts, key definitions) must be re-copied by hand.',
  'Rule: AGENTS.md Quality Gates, "Private file I/O inventory": every '
      'persisted write or pinned-source edit updates the inventory in the '
      'same PR.',
].join('\n');

/// Result of a mechanical refresh. Only derivable fields were written.
class PrivateFileInventoryUpdate {
  PrivateFileInventoryUpdate({
    required this.inventory,
    required this.added,
    required this.changed,
    required this.moved,
    required this.removed,
    required this.remaining,
  });

  final Map<String, dynamic> inventory;
  final List<String> added;
  final List<String> changed;
  final List<String> moved;
  final List<String> removed;

  /// Errors left after the refresh: review placeholders and stale evidence.
  final List<String> remaining;

  String get summary => [
    'Private file I/O inventory refreshed: ${added.length} new, '
        '${changed.length} changed, ${moved.length} moved, '
        '${removed.length} removed.',
    for (final line in added) '  NEW (classify): $line',
    for (final line in changed) '  CHANGED (confirm): $line',
    for (final line in moved) '  MOVED (classification kept): $line',
    for (final line in removed) '  REMOVED: $line',
    if (remaining.isNotEmpty) ...[
      'Still to do by hand:',
      for (final line in remaining) '  $line',
    ],
  ].join('\n');
}

/// Stable JSON with a trailing newline; entry order comes from the updater.
String encodePrivateFileInventory(Map<String, dynamic> inventory) =>
    '${const JsonEncoder.withIndent('  ').convert(inventory)}\n';

bool _sameCall(Map<String, dynamic> row, PrivateIoSite site) =>
    row['operation'] == site.operation &&
    row['anchor'] == site.anchor &&
    row['kind'] == site.kind &&
    row['keyExpression'] == site.keyExpression;

Map<String, dynamic> _relocate(Map<String, dynamic> row, PrivateIoSite site) {
  final moved = Map<String, dynamic>.of(row);
  final previous = row['declaration'];
  for (final entry in site.toJson().entries) {
    if (entry.key != 'keyExpression') moved[entry.key] = entry.value;
  }
  if (site.keyExpression == null) {
    moved.remove('keyExpression');
  } else {
    moved['keyExpression'] = site.keyExpression;
  }
  final reason = row['reason'];
  if (reason is String && previous is String) {
    moved['reason'] = reason.replaceFirst(
      'Enclosing entry: $previous',
      'Enclosing entry: ${site.declaration}',
    );
  }
  return moved;
}

Map<String, dynamic> _placeholder(PrivateIoSite site) => {
  privateFileReviewField: _newSiteReview,
  'file': site.file,
  'declaration': site.declaration,
  'operation': site.operation,
  'anchor': site.anchor,
  'kind': site.kind,
  if (site.keyExpression != null) 'keyExpression': site.keyExpression,
  'classes': <String>[],
  'reason': '',
  'disposition': '',
  'phases': <int>[],
  if (site.kind == 'preference')
    'preference': {
      'domain': '',
      'classification': '',
      'keys': <String>[],
      'definitions': <String>[],
      'keyClassifications': <String, String>{},
    },
  'ordinal': site.ordinal,
};

String _describe(Map<String, dynamic> row) =>
    '${row['file']} ${row['declaration']} ${row['operation']} '
    '#${row['ordinal']}: ${row['anchor']}';

/// Rewrites only what the scanner can derive. Unchanged sites keep their
/// entries verbatim, an identical call that moved keeps its classification,
/// removed sites are dropped, and new or edited calls get a [privateFileReviewField]
/// marker that fails validation until a human classifies them. Evidence is
/// never rewritten: excerpts are reviewed source, not scanner output.
PrivateFileInventoryUpdate updatePrivateFileInventory({
  required Directory sourceRoot,
  required Map<String, dynamic> inventory,
}) {
  final leftovers = [
    for (final row in (inventory['entries'] as List? ?? const []))
      (row as Map).cast<String, dynamic>(),
  ];
  // Entries follow source order (file, then position) so diffs stay local.
  final entries = <(PrivateIoSite, Map<String, dynamic>)>[];
  final added = <String>[];
  final changed = <String>[];
  final moved = <String>[];
  var pending = <PrivateIoSite>[];
  for (final site in scanPrivateFileIo(sourceRoot: sourceRoot)) {
    final index = leftovers.indexWhere(
      (row) => _identity(row) == site.identity && _sameCall(row, site),
    );
    if (index < 0) {
      pending.add(site);
    } else {
      entries.add((site, leftovers.removeAt(index)));
    }
  }
  // Token-identical calls are the same reviewed write in a new place.
  final unmoved = <PrivateIoSite>[];
  for (final site in pending) {
    final index = leftovers.indexWhere((row) => _sameCall(row, site));
    if (index < 0) {
      unmoved.add(site);
      continue;
    }
    final row = _relocate(leftovers.removeAt(index), site);
    entries.add((site, row));
    moved.add(_describe(row));
  }
  pending = unmoved;
  for (final site in pending) {
    final index = leftovers.indexWhere(
      (row) => _identity(row) == site.identity,
    );
    if (index < 0) {
      final row = _placeholder(site);
      entries.add((site, row));
      added.add(_describe(row));
    } else {
      final row = {
        privateFileReviewField: _changedSiteReview,
        ..._relocate(leftovers.removeAt(index), site),
      };
      entries.add((site, row));
      changed.add(_describe(row));
    }
  }
  entries.sort((a, b) {
    final (x, _) = a;
    final (y, _) = b;
    final byFile = x.file.compareTo(y.file);
    if (byFile != 0) return byFile;
    final byLine = x.line.compareTo(y.line);
    if (byLine != 0) return byLine;
    // Chained calls can share a start offset; identity breaks the tie.
    final byColumn = x.column.compareTo(y.column);
    return byColumn != 0 ? byColumn : x.identity.compareTo(y.identity);
  });
  final updated = {
    ...inventory,
    'entries': [for (final (_, row) in entries) row],
  };
  return PrivateFileInventoryUpdate(
    inventory: updated,
    added: added,
    changed: changed,
    moved: moved,
    removed: [for (final row in leftovers) _describe(row)],
    remaining: checkPrivateFileIo(sourceRoot: sourceRoot, inventory: updated),
  );
}
