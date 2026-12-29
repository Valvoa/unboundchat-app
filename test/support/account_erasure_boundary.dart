// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:analyzer/file_system/overlay_file_system.dart';
import 'package:analyzer/file_system/physical_file_system.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../helpers/public_copy.dart';

const recordKey = 'unboundchat.pending_local_account_erasure_user_id_v1';
const intentType = 'SecureStorageLocalDataAccountErasureIntentPersistence';
const intentPath = 'lib/core/local_data/local_data_identity.dart';

const _mutationMembers = {'write', 'delete', 'deleteAll'};
const _channelMembers = {'invokeMethod', 'invokeListMethod', 'invokeMapMethod'};
const _messengerMembers = {'send', 'setMethodCallHandler', 'setMessageHandler'};
const _messengerTypes = {
  'MethodChannel',
  'OptionalMethodChannel',
  'BasicMessageChannel',
  'BinaryMessenger',
};
const _storageTypes = {
  'FlutterSecureStorage',
  'SharedSecureStorage',
  'SecureStorageService',
  'FlutterSecureStoragePlatform',
  'MethodChannelFlutterSecureStorage',
};

Map<String, String> dartSources() => {
  for (final file in Directory(
    'lib',
  ).listSync(recursive: true, followLinks: false).whereType<File>())
    if (file.path.endsWith('.dart'))
      file.path.replaceAll(Platform.pathSeparator, '/'): file
          .readAsStringSync(),
};

Future<T> withFixture<T>(
  Map<String, String> sources,
  Future<T> Function(BoundaryResolver) operation,
) async {
  final root = Directory.systemTemp.createTempSync('intent-writer-');
  try {
    for (final path in sources.keys) {
      File(_absolute(root.path, path)).parent.createSync(recursive: true);
    }
    return await withResolver(root.path, sources, operation);
  } finally {
    root.deleteSync(recursive: true);
  }
}

Future<T> withResolver<T>(
  String root,
  Map<String, String> sources,
  Future<T> Function(BoundaryResolver) operation,
) async {
  final overlay = OverlayResourceProvider(PhysicalResourceProvider.INSTANCE);
  void add(String path, String content) {
    overlay.setOverlay(
      _absolute(root, path),
      content: content,
      modificationStamp: 1,
    );
  }

  // The analysis projection resolves bindings against repository source and
  // API declarations only. It has no dependency on cached plugin sources.
  for (final entry in sources.entries) {
    add(entry.key, entry.value);
  }
  for (final entry in _apiDeclarations.entries) {
    add('.dart_tool/intent_surface/${entry.key}', entry.value);
  }
  add('analysis_options.yaml', 'analyzer:\n  exclude: []\n');
  add(
    '.dart_tool/package_config.json',
    jsonEncode({
      'configVersion': 2,
      'packages': [
        {'name': 'unboundchat', 'rootUri': '../', 'packageUri': 'lib/'},
        for (final name in [
          'flutter',
          'flutter_riverpod',
          'flutter_secure_storage',
          'flutter_secure_storage_platform_interface',
        ])
          {
            'name': name,
            'rootUri': 'intent_surface/$name/',
            'packageUri': 'lib/',
          },
      ],
    }),
  );
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  final collection = AnalysisContextCollection(
    includedPaths: [p.join(root, 'lib')],
    resourceProvider: overlay,
    sdkPath: flutterRoot == null
        ? null
        : p.join(flutterRoot, 'bin', 'cache', 'dart-sdk'),
  );
  try {
    return await operation(BoundaryResolver(root, collection));
  } finally {
    await collection.dispose();
  }
}

String _absolute(String root, String relative) =>
    p.joinAll([root, ...relative.split('/')]);

const _apiDeclarations = {
  'flutter_secure_storage/lib/flutter_secure_storage.dart': '''
class FlutterSecureStorage {
  const FlutterSecureStorage();
  Future<String?> read({required String key}) async => null;
  Future<void> write({required String key, required String? value}) async {}
  Future<void> delete({required String key}) async {}
  Future<void> deleteAll() async {}
}
''',
  'flutter_secure_storage_platform_interface/lib/flutter_secure_storage_platform_interface.dart':
      '''
abstract class FlutterSecureStoragePlatform {
  static FlutterSecureStoragePlatform get instance => throw UnimplementedError();
  Future<void> write({required String key, required Map<String, String> options, required String? value});
  Future<void> delete({required String key, required Map<String, String> options});
  Future<void> deleteAll({required Map<String, String> options});
}
''',
  'flutter_secure_storage_platform_interface/lib/src/method_channel_flutter_secure_storage.dart':
      '''
import '../flutter_secure_storage_platform_interface.dart';
abstract class MethodChannelFlutterSecureStorage extends FlutterSecureStoragePlatform {}
''',
  'flutter/lib/services.dart': '''
class MethodChannel {
  const MethodChannel(String name);
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) async => null;
  Future<List<T>?> invokeListMethod<T>(String method, [dynamic arguments]) async => null;
  Future<Map<K, V>?> invokeMapMethod<K, V>(String method, [dynamic arguments]) async => null;
  void setMethodCallHandler(Future<dynamic> Function(dynamic)? handler) {}
}
class BasicMessageChannel<T> {
  const BasicMessageChannel(String name, Object codec);
  Future<T?> send(T message) async => null;
  void setMessageHandler(Future<T> Function(T?)? handler) {}
}
class OptionalMethodChannel extends MethodChannel {
  const OptionalMethodChannel(super.name);
}
abstract class ServicesBinding {
  static ServicesBinding get instance => throw UnimplementedError();
  BinaryMessenger get defaultBinaryMessenger;
}
abstract class BinaryMessenger {
  Future<dynamic> send(String channel, dynamic message);
}
''',
  'flutter_riverpod/lib/flutter_riverpod.dart': '''
abstract class ProviderListenable<T> {}
class Provider<T> implements ProviderListenable<T> {
  Provider(T Function(Ref) create);
}
abstract class Ref {
  T read<T>(ProviderListenable<T> provider);
  T watch<T>(ProviderListenable<T> provider);
}
abstract class Notifier<T> {
  Ref get ref;
}
abstract class AsyncNotifier<T> extends Notifier<T> {}
''',
};

class BoundaryResolver {
  BoundaryResolver(this.root, this.collection);

  final String root;
  final AnalysisContextCollection collection;
  final units = <String, CompilationUnit>{};
  final _declarations = <String, Map<Element, AstNode>>{};
  final _fingerprints = Expando<String>();
  final _identifiers = Expando<List<SimpleIdentifier>>();

  String fingerprint(AstNode node) => _fingerprints[node] ??= sha256
      .convert(utf8.encode(_normalized(node)))
      .toString();

  List<SimpleIdentifier> identifiers(CompilationUnit unit) =>
      _identifiers[unit] ??= nodes<SimpleIdentifier>(unit);

  Future<CompilationUnit> unit(String path) async {
    if (units[path] case final existing?) return existing;
    final absolute = _absolute(root, path);
    final session = collection.contextFor(absolute).currentSession;
    final result = await session.getResolvedUnit(absolute);
    if (result is! ResolvedUnitResult) {
      throw StateError('Could not resolve $path (${result.runtimeType})');
    }
    return units[path] = result.unit;
  }

  Future<AstNode?> declaration(Element element) async {
    final source = element.firstFragment.libraryFragment?.source.fullName;
    if (source == null || !p.isWithin(p.join(root, 'lib'), source)) return null;
    final path = p
        .relative(source, from: root)
        .replaceAll(Platform.pathSeparator, '/');
    final parsed = await unit(path);
    final declarations = _declarations.putIfAbsent(
      path,
      () => {
        for (final variable in nodes<VariableDeclaration>(parsed))
          if (variable.declaredFragment case final fragment?)
            fragment.element: variable,
        for (final method in nodes<MethodDeclaration>(parsed))
          if (method.declaredFragment case final fragment?)
            fragment.element: method,
        for (final function in nodes<FunctionDeclaration>(parsed))
          if (function.declaredFragment case final fragment?)
            fragment.element: function,
      },
    );
    return declarations[element is GetterElement
            ? element.variable
            : element] ??
        declarations[element];
  }
}

List<String> literalPaths(Map<String, String> sources) => [
  for (final entry in sources.entries)
    for (final literal in nodes<StringLiteral>(_parse(entry)))
      if (literal.parent is! AdjacentStrings &&
          literal.stringValue == recordKey)
        entry.key,
]..sort();

CompilationUnit _parse(MapEntry<String, String> entry) => parseString(
  content: entry.value,
  path: entry.key,
  throwIfDiagnostics: false,
).unit;

Future<List<String>> boundUses(BoundaryResolver resolver, String path) async {
  final owner = await resolver.unit(path);
  final declaration = nodes<VariableDeclaration>(owner).singleWhere(
    (node) =>
        node.name.lexeme == '_key' &&
        node.initializer is StringLiteral &&
        (node.initializer as StringLiteral).stringValue == recordKey,
  );
  final field = declaration.declaredFragment!.element;
  final paths = [
    path,
    for (final part in owner.directives.whereType<PartDirective>())
      Uri.parse(path).resolve(part.uri.stringValue!).path,
  ];
  final uses = <String>[];
  for (final file in paths) {
    for (final identifier in nodes<SimpleIdentifier>(
      await resolver.unit(file),
    )) {
      if (identifier.name != '_key') continue;
      final element = identifier.element;
      if (element == field ||
          (element is GetterElement && element.variable == field)) {
        final call = identifier.thisOrAncestorOfType<MethodInvocation>();
        uses.add(
          '$file#${_ownerName(identifier)}:${call?.methodName.name ?? 'reference'}',
        );
      }
    }
  }
  return uses..sort();
}

List<T> nodes<T extends AstNode>(AstNode node) {
  final visitor = _Nodes<T>();
  node.accept(visitor);
  return visitor.nodes;
}

class _Nodes<T extends AstNode> extends GeneralizingAstVisitor<void> {
  final nodes = <T>[];

  @override
  void visitNode(AstNode node) {
    if (node is T) nodes.add(node);
    super.visitNode(node);
  }
}

AstNode _owner(AstNode node) {
  for (AstNode? parent = node.parent; parent != null; parent = parent.parent) {
    if (parent is MethodDeclaration ||
        parent is ConstructorDeclaration ||
        parent is FunctionDeclaration ||
        parent is FieldDeclaration ||
        parent is TopLevelVariableDeclaration) {
      return parent;
    }
  }
  return node.root;
}

String _ownerName(AstNode node) {
  final owner = _owner(node);
  final type = owner
      .thisOrAncestorOfType<ClassDeclaration>()
      ?.namePart
      .typeName
      .lexeme;
  final member = switch (owner) {
    MethodDeclaration() => owner.name.lexeme,
    ConstructorDeclaration() => owner.name?.lexeme ?? 'new',
    FunctionDeclaration() => owner.name.lexeme,
    _ => '',
  };
  return type == null ? member : '$type.$member';
}

String _siteSymbol(SimpleIdentifier id) {
  final names = <String>[];
  for (AstNode? node = id.parent; node != null; node = node.parent) {
    final name = switch (node) {
      ClassDeclaration() => node.namePart.typeName.lexeme,
      EnumDeclaration() => node.namePart.typeName.lexeme,
      MixinDeclaration() => node.name.lexeme,
      ExtensionDeclaration() =>
        node.name?.lexeme ??
            'extension on ${node.onClause?.extendedType.toSource()}',
      ExtensionTypeDeclaration() => node.primaryConstructor.typeName.lexeme,
      PrimaryConstructorDeclaration() =>
        node.constructorName?.name.lexeme ?? 'new',
      EnumConstantDeclaration() => node.name.lexeme,
      MethodDeclaration() => '${node.name.lexeme}${node.isSetter ? '=' : ''}',
      ConstructorDeclaration() => node.name?.lexeme ?? 'new',
      FunctionDeclaration() => '${node.name.lexeme}${node.isSetter ? '=' : ''}',
      VariableDeclaration()
          when node.parent?.parent is FieldDeclaration ||
              node.parent?.parent is TopLevelVariableDeclaration =>
        node.name.lexeme,
      _ => null,
    };
    if (name != null) names.add(name);
  }
  return names.isEmpty ? '<library>' : names.reversed.join('.');
}

String _normalized(AstNode node) {
  final tokens = <String>[];
  for (Token? token = node.beginToken; token != null; token = token.next) {
    tokens.add(token.lexeme);
    if (token == node.endToken) return jsonEncode(tokens);
  }
  return node.toSource();
}

String _digest(Iterable<String> evidence) => sha256
    .convert(utf8.encode(jsonEncode(evidence.toList()..sort())))
    .toString();

final _possibleSurface = RegExp(
  '\\b(${[..._mutationMembers, ..._channelMembers, ..._messengerMembers].join('|')})\\b',
);
final _storageHint = RegExp(r'secure_?storage', caseSensitive: false);

Future<Map<String, DartBoundarySite>> dartEvidence(
  BoundaryResolver resolver,
  Map<String, String> sources,
) async {
  final evidence = <String, Map<SimpleIdentifier, _SiteEvidence>>{};
  final forwarding = <Element>{};
  final keyParameters = <Element, Set<int>>{};
  for (final entry in sources.entries) {
    if (!_possibleSurface.hasMatch(entry.value) ||
        !nodes<SimpleIdentifier>(_parse(entry)).any(_hasBoundaryName)) {
      continue;
    }
    final unit = await resolver.unit(entry.key);
    final importsStorage = _storageHint.hasMatch(entry.value);
    for (final id in resolver.identifiers(unit)) {
      if (!_hasBoundaryName(id)) continue;
      final messenger = _messengerBoundary(id);
      final legacySurface = _isSurface(id, importsStorage: importsStorage);
      if (messenger == null && !legacySurface) continue;
      final site = _site(evidence, entry.key, id);
      if (messenger != null && _expressionElement(messenger.channel) == null) {
        final outsidePin = !legacySurface && id.element == null;
        site.finding(
          'unresolved messenger channel',
          fingerprint: outsidePin ? resolver.fingerprint(_owner(id)) : null,
        );
        if (outsidePin) continue;
      }
      await _collectSiteEvidence(
        resolver,
        id,
        forwarding,
        keyParameters,
        site: site,
        messenger: messenger,
        traceCallers: _mutationMembers.contains(id.name) || importsStorage,
      );
    }
  }
  await _pinForwarding(resolver, sources, forwarding, evidence, keyParameters);

  final sites = <String, DartBoundarySite>{};
  for (final entry in evidence.entries) {
    final ordinals = <String, int>{};
    // Offsets only establish lexical order among discovered sites. They never
    // enter the key or digest.
    final identifiers = entry.value.keys.toList()
      ..sort((left, right) => left.offset.compareTo(right.offset));
    for (final id in identifiers) {
      final owner = _siteSymbol(id);
      final ordinal = ordinals.update(
        owner,
        (value) => value + 1,
        ifAbsent: () => 1,
      );
      sites['${entry.key}#$owner#$ordinal'] = DartBoundarySite._(
        entry.key,
        id.name,
        entry.value[id]!,
      );
    }
  }
  return sites;
}

typedef _MessengerBoundary = ({Expression? channel, int? messageIndex});

_SiteEvidence _site(
  Map<String, Map<SimpleIdentifier, _SiteEvidence>> evidence,
  String path,
  SimpleIdentifier id,
) => evidence.putIfAbsent(path, () => {}).putIfAbsent(id, _SiteEvidence.new);

class _SiteEvidence {
  final pins = <String>[];
  final findings = <(int?, String), String?>{};

  void finding(String classification, {int? inputOffset, String? fingerprint}) {
    findings[(inputOffset, classification)] = fingerprint;
  }
}

class DartBoundarySite {
  DartBoundarySite._(this.path, this.member, _SiteEvidence evidence)
    : _pins = evidence.pins,
      classifications = [
        for (final finding in evidence.findings.keys) finding.$2,
      ]..sort(),
      digest = _digest([
        ...evidence.pins,
        for (final finding in evidence.findings.entries)
          'finding:${jsonEncode([finding.key.$2, finding.value])}',
      ]);

  final String path;
  final String member;
  final List<String> classifications;
  final String digest;
  final List<String> _pins;

  String get callDigest => _digest(_pins);
}

const _fixturesPath = 'test/fixtures/account_erasure_boundary';
// A reviewed site can have zero findings. An empty list records that decision,
// while this marker always requires an explicit classification.
const _review = 'review';

String _fixtureName(String path) => '${path.replaceAll('/', '__')}.json';

typedef _Pin = ({String member, String digest, Object classifications});

String _encodePins(Map<String, _Pin> pins) {
  final json = {
    for (final id in pins.keys.toList()..sort())
      id: {
        'member': pins[id]!.member,
        'digest': pins[id]!.digest,
        'classifications': pins[id]!.classifications,
      },
  };
  return '${const JsonEncoder.withIndent('  ').convert(json)}\n';
}

final _siteId = RegExp(r'^lib/.+\.dart#[^#]+#[1-9]\d*$');
final _sha256 = RegExp(r'^[a-f0-9]{64}$');

Map<String, _Pin> _readPins(File file, String name) {
  final text = file.readAsStringSync();
  final decoded = jsonDecode(text);
  if (decoded is! Map<String, Object?> || decoded.isEmpty) {
    throw FormatException('Expected a non-empty object in ${file.path}');
  }
  final pins = <String, _Pin>{};
  for (final entry in decoded.entries) {
    final id = entry.key;
    if (!_siteId.hasMatch(id) || _fixtureName(id.split('#').first) != name) {
      throw FormatException('Unexpected site $id in ${file.path}');
    }
    if (entry.value
        case {
          'member': final String member,
          'digest': final String digest,
          'classifications': final Object classifications,
        }
        when _sha256.hasMatch(digest) &&
            (classifications == _review ||
                (classifications is List<Object?> &&
                    classifications.every((value) => value is String)))) {
      pins[id] = (
        member: member,
        digest: digest,
        classifications: classifications,
      );
    } else {
      throw FormatException('Invalid pin $id in ${file.path}');
    }
  }
  // Also reject duplicate JSON keys, which jsonDecode would otherwise discard.
  // A checkout with core.autocrlf=true hands back CRLF line endings.
  if (_encodePins(pins) != text.replaceAll('\r\n', '\n')) {
    throw FormatException('Expected canonical pin JSON in ${file.path}');
  }
  return pins;
}

/// Returns review issues after optionally rewriting the mechanical digests.
///
/// [update] and [fixturesPath] default to the `UPDATE_ERASURE_BOUNDARY=1`
/// environment switch and the tracked fixture directory; tests pass both.
List<String> checkDartPins(
  Map<String, DartBoundarySite> sites, {
  bool? update,
  String fixturesPath = _fixturesPath,
}) {
  update ??= Platform.environment['UPDATE_ERASURE_BOUNDARY'] == '1';
  final directory = Directory(fixturesPath);
  final reviewed = <String, Map<String, _Pin>>{};
  if (directory.existsSync()) {
    for (final file in directory.listSync(followLinks: false)) {
      final name = p.basename(file.path);
      if (file is! File || !name.endsWith('.json')) {
        throw FormatException('Unexpected pin fixture ${file.path}');
      }
      reviewed[name] = _readPins(file, name);
    }
  }

  final issues = <String>[];
  final updated = {
    for (final entry in reviewed.entries) entry.key: {...entry.value},
  };
  for (final entry in sites.entries) {
    final id = entry.key;
    final site = entry.value;
    final name = _fixtureName(site.path);
    final old = reviewed[name]?[id];
    final observed = '${site.member} | ${jsonEncode(site.classifications)}';
    if (old == null || old.classifications == _review) {
      issues.add('review | $id | $observed');
    } else if (old.member != site.member ||
        jsonEncode(old.classifications) != jsonEncode(site.classifications)) {
      issues.add('Classification changed | $id | $observed');
    } else if (old.digest != site.digest) {
      // The evidence behind a reviewed site changed. A refresh records the new
      // digest but never keeps the old approval: the site goes back to review.
      issues.add(
        update
            ? 'review | $id | $observed | digest changed: confirm the guard '
                  'is intact, then restore the classification'
            : 'Digest changed | $id | ${site.member}',
      );
    }

    if (update) {
      final keepsApproval =
          old != null &&
          old.classifications != _review &&
          old.digest == site.digest;
      updated.putIfAbsent(name, () => {})[id] = (
        member: old?.member ?? site.member,
        digest: site.digest,
        classifications: keepsApproval ? old.classifications : _review,
      );
    }
  }
  for (final pins in reviewed.values) {
    for (final id in pins.keys) {
      if (!sites.containsKey(id)) {
        issues.add('Missing site | $id | remove its classification explicitly');
      }
    }
  }

  if (update) {
    directory.createSync(recursive: true);
    for (final name in updated.keys.toList()..sort()) {
      final text = _encodePins(updated[name]!);
      final previous = reviewed[name];
      if (previous != null && text == _encodePins(previous)) continue;
      final file = File(p.join(directory.path, name));
      file.writeAsStringSync(text);
      // The isolated test container discards writes to its copy of the repo.
      final payload = jsonEncode([file.path, text]);
      stdout.writeln('ERASURE_BOUNDARY_FIXTURE $payload');
    }
  }
  return issues..sort();
}

Element? _expressionElement(Expression? expression) => switch (expression) {
  SimpleIdentifier() => expression.element,
  PrefixedIdentifier() => expression.identifier.element,
  PropertyAccess() => expression.propertyName.element,
  ParenthesizedExpression() => _expressionElement(expression.expression),
  _ => null,
};

Expression? _channelReference(Expression? receiver) => switch (receiver) {
  ParenthesizedExpression() => _channelReference(receiver.expression),
  InstanceCreationExpression() => receiver.argumentList.arguments.firstOrNull,
  _ => receiver,
};

_MessengerBoundary? _messengerBoundary(SimpleIdentifier id) {
  if (!_channelMembers.contains(id.name) &&
      !_messengerMembers.contains(id.name)) {
    return null;
  }
  final parent = id.parent;
  final receiver = switch (parent) {
    MethodInvocation() when parent.methodName == id => parent.realTarget,
    PropertyAccess() when parent.propertyName == id => parent.realTarget,
    PrefixedIdentifier() when parent.identifier == id => parent.prefix,
    _ => null,
  };
  final type = receiver?.staticType;
  final receiverTypes = {
    id.element?.enclosingElement?.displayName,
    if (type is InterfaceType) ...[
      type.element.name,
      for (final supertype in type.element.allSupertypes)
        supertype.element.name,
    ],
  };
  if (receiverTypes.contains('BinaryMessenger')) {
    final first = parent is MethodInvocation
        ? parent.argumentList.arguments.firstOrNull
        : null;
    return (channel: first, messageIndex: 1);
  }
  if (receiverTypes.any(_messengerTypes.contains)) {
    return (
      channel: _channelReference(receiver),
      messageIndex: _channelMembers.contains(id.name)
          ? 1
          : (id.name == 'send' ? 0 : null),
    );
  }
  // The projection is deliberately incomplete. An unbound receiver can be
  // a messenger obtained through an import, a getter or a dynamic value.
  final sendsArguments =
      parent is MethodInvocation &&
      parent.methodName == id &&
      parent.argumentList.arguments.isNotEmpty;
  if (id.element == null && (receiver != null || sendsArguments)) {
    return (channel: null, messageIndex: null);
  }
  return null;
}

bool _hasBoundaryName(SimpleIdentifier id) =>
    !id.inDeclarationContext() &&
    id.thisOrAncestorOfType<Comment>() == null &&
    (_mutationMembers.contains(id.name) ||
        _channelMembers.contains(id.name) ||
        _messengerMembers.contains(id.name));

bool _isSurface(SimpleIdentifier id, {required bool importsStorage}) {
  final element = id.element;
  final type = element?.enclosingElement?.displayName;
  if (_channelMembers.contains(id.name)) return true;
  if (_messengerMembers.contains(id.name)) {
    return _messengerTypes.contains(type) ||
        (element == null && importsStorage);
  }
  if (_storageTypes.contains(type)) return true;
  // The plugin's mutation API takes a named key. A dynamic receiver can
  // obscure the type at that boundary, so the named argument is sufficient.
  if (_hasKeyArgument(id)) return true;

  // A wrapper can use positional arguments. Preserve ambiguous calls and
  // tear-offs when there is storage construction, import or usage nearby.
  return element == null && (id.name == 'deleteAll' || importsStorage);
}

bool _hasKeyArgument(SimpleIdentifier id) {
  final parent = id.parent;
  return parent is MethodInvocation &&
      parent.methodName == id &&
      parent.argumentList.arguments.whereType<NamedExpression>().any(
        (arg) => arg.name.label.name == 'key',
      );
}

Future<void> _collectSiteEvidence(
  BoundaryResolver resolver,
  SimpleIdentifier id,
  Set<Element> forwarding,
  Map<Element, Set<int>> keyParameters, {
  required _SiteEvidence site,
  required bool traceCallers,
  _MessengerBoundary? messenger,
  bool forwardingCall = false,
}) async {
  final owner = _owner(id);
  final dependencies = _PinnedDependencies(resolver);
  final parent = id.parent;
  final args = switch (parent) {
    MethodInvocation() when parent.methodName == id =>
      parent.argumentList.arguments,
    FunctionExpressionInvocation() when parent.function == id =>
      parent.argumentList.arguments,
    _ => null,
  };
  if (args != null) {
    final keys = _keyArguments(
      id,
      args,
      keyParameters,
      messenger,
      forwardingCall,
    );
    final deepDefinitions = <String>{};
    final keyTrace = _KeyTrace(resolver, deepDefinitions);
    for (final key in keys) {
      final opaque = await keyTrace.opaqueSource(key);
      if (opaque != null) {
        site.finding('opaque key: $opaque', inputOffset: key.offset);
      }
    }
    _recordKeyParameters(owner, keyTrace.parameters, keyParameters);
    for (final arg in args) {
      if (forwardingCall ||
          _channelMembers.contains(id.name) ||
          _messengerMembers.contains(id.name) ||
          (arg is NamedExpression && arg.name.label.name == 'key') ||
          (arg == args.first && arg is! NamedExpression)) {
        await dependencies.follow(arg);
      }
    }
    if (parent is MethodInvocation && parent.realTarget != null) {
      final receiver = parent.realTarget!;
      await dependencies.follow(
        receiver,
        followMethods: false,
        trackParameters: false,
      );
    }
    // Dependencies reached beyond the original pin get their own fingerprint.
    final additionalDefinitions = deepDefinitions.difference(
      dependencies.definitions,
    );
    if (additionalDefinitions.isNotEmpty) {
      site.finding(
        'recursive key dependencies',
        fingerprint: _digest(additionalDefinitions),
      );
    }
  }
  if (_tearOffAlias(id) case final alias? when args == null) {
    forwarding.add(alias);
    final callable = id.element;
    if (callable is ExecutableElement && _mutationMembers.contains(id.name)) {
      keyParameters[alias] = {
        for (final (index, parameter) in callable.formalParameters.indexed)
          if (parameter.name == 'key') index,
      };
    }
  }

  if (traceCallers && dependencies.parameters.isNotEmpty) {
    final declaration = switch (owner) {
      MethodDeclaration() => owner.declaredFragment?.element,
      FunctionDeclaration() => owner.declaredFragment?.element,
      _ => null,
    };
    if (declaration != null &&
        dependencies.parameters.any(
          (parameter) => parameter.enclosingElement == declaration,
        )) {
      _recordForwarder(declaration, forwarding);
    }
  }
  final pin = jsonEncode([
    _ownerName(id),
    id.name,
    id.element?.enclosingElement?.displayName,
    resolver.fingerprint(owner),
    dependencies.definitions.toList()..sort(),
  ]);
  site.pins.add('${forwardingCall ? 'forward' : 'direct'}:$pin');
}

List<Expression> _keyArguments(
  SimpleIdentifier id,
  NodeList<Expression> args,
  Map<Element, Set<int>> keyParameters,
  _MessengerBoundary? messenger,
  bool forwardingCall,
) {
  final element = id.element;
  if (forwardingCall) {
    final target = element is GetterElement ? element.variable : element;
    final indices = keyParameters[target] ?? const <int>{};
    final formals = switch (target) {
      ExecutableElement() => target.formalParameters,
      VariableElement(type: final FunctionType type) => type.formalParameters,
      _ => const <FormalParameterElement>[],
    };
    final positional = args.where((arg) => arg is! NamedExpression).toList();
    return [
      for (final index in indices)
        if (index < formals.length)
          ...(formals[index].isNamed
              ? args
                    .whereType<NamedExpression>()
                    .where((arg) => arg.name.label.name == formals[index].name)
                    .map((arg) => arg.expression)
              : positional.skip(index).take(1)),
    ];
  }
  if (_mutationMembers.contains(id.name)) {
    final named = args
        .whereType<NamedExpression>()
        .where((arg) => arg.name.label.name == 'key')
        .map((arg) => arg.expression)
        .toList();
    if (named.isNotEmpty) return named;
    final first = args.firstOrNull;
    return id.name != 'deleteAll' && first != null && first is! NamedExpression
        ? [first]
        : [];
  }
  final messageIndex = messenger?.messageIndex;
  if (messageIndex == null || messageIndex >= args.length) return [];
  final message = args[messageIndex];
  if (message is NullLiteral) return [];
  if (message is SetOrMapLiteral &&
      message.elements.every(
        (entry) =>
            entry is MapLiteralEntry &&
            entry.key is StringLiteral &&
            (entry.key as StringLiteral).stringValue != null,
      )) {
    return [
      for (final entry in nodes<MapLiteralEntry>(message))
        if (entry.key is StringLiteral &&
            (entry.key as StringLiteral).stringValue == 'key')
          entry.value,
    ];
  }
  // A nonliteral or encoded message can conceal the key or its map entry.
  return [message];
}

void _recordKeyParameters(
  AstNode owner,
  Set<FormalParameterElement> referenced,
  Map<Element, Set<int>> keyParameters,
) {
  final element = switch (owner) {
    MethodDeclaration() => owner.declaredFragment?.element,
    FunctionDeclaration() => owner.declaredFragment?.element,
    _ => null,
  };
  if (element == null || referenced.isEmpty) return;
  final indices = {
    for (final (index, parameter) in element.formalParameters.indexed)
      if (referenced.contains(parameter)) index,
  };
  if (indices.isEmpty) return;
  final linked = <Element>{};
  _recordForwarder(element, linked);
  for (final target in linked) {
    keyParameters.putIfAbsent(target, () => {}).addAll(indices);
  }
}

// Follow a key independently of the breadth of the existing call pins.
// Any expression outside these traceable forms needs a classified row.
class _KeyTrace {
  _KeyTrace(this.resolver, this.definitions);

  final BoundaryResolver resolver;
  final Set<String> definitions;
  final parameters = <FormalParameterElement>{};
  final _active = <Element>{};

  Future<String?> opaqueSource(Expression expression) async {
    switch (expression) {
      case StringLiteral(:final stringValue) when stringValue != null:
        return null;
      case ParenthesizedExpression(:final expression):
        return opaqueSource(expression);
      case MethodInvocation(:final methodName, :final argumentList)
          when argumentList.arguments.isEmpty:
        return _follow(methodName.element);
      case FunctionExpressionInvocation(:final function, :final argumentList)
          when argumentList.arguments.isEmpty:
        return _follow(_expressionElement(function));
      case SimpleIdentifier() || PrefixedIdentifier() || PropertyAccess():
        return _follow(_expressionElement(expression));
      default:
        for (final id in nodes<SimpleIdentifier>(expression)) {
          if (id.element case final FormalParameterElement parameter) {
            parameters.add(parameter);
          }
        }
        return 'computed expression';
    }
  }

  Future<String?> _follow(Element? element) async {
    if (element is FormalParameterElement) {
      parameters.add(element);
      return 'parameter';
    }
    if (element == null) return 'unresolved element';
    if (!_active.add(element)) return 'cyclic definition';
    try {
      final declaration = await resolver.declaration(element);
      final body = switch (declaration) {
        MethodDeclaration() => declaration.body,
        FunctionDeclaration() => declaration.functionExpression.body,
        _ => null,
      };
      final dependency =
          body ??
          switch (declaration) {
            VariableDeclaration() => declaration.initializer,
            _ => null,
          };
      if (dependency != null) {
        definitions.add(
          '${element.displayName}:${resolver.fingerprint(dependency)}',
        );
      }
      final returned = switch (body) {
        ExpressionFunctionBody(isAsynchronous: false, :final expression) =>
          expression,
        BlockFunctionBody(isAsynchronous: false, :final block)
            when block.statements.length == 1 =>
          switch (block.statements.single) {
            ReturnStatement(:final expression) => expression,
            _ => null,
          },
        _ => null,
      };
      final value = switch (declaration) {
        VariableDeclaration()
            when declaration.parent is VariableDeclarationList &&
                ((declaration.parent as VariableDeclarationList).isFinal ||
                    (declaration.parent as VariableDeclarationList).isConst) =>
          declaration.initializer,
        MethodDeclaration() when declaration.isStatic => returned,
        FunctionDeclaration() => returned,
        _ => null,
      };
      if (value == null) return 'unproven declaration';
      return await opaqueSource(value);
    } finally {
      _active.remove(element);
    }
  }
}

void _recordForwarder(Element declaration, Set<Element> forwarding) {
  forwarding.add(declaration);
  final owner = declaration.enclosingElement;
  if (declaration is! MethodElement || owner is! InterfaceElement) return;

  // Calls through an interface bind to the contract rather than the
  // implementation that sends the key to storage.
  for (final supertype in owner.allSupertypes) {
    if (supertype.element.getMethod(declaration.displayName)
        case final method?) {
      forwarding.add(method);
    }
  }
}

Element? _tearOffAlias(SimpleIdentifier identifier) {
  final parent = identifier.parent;
  final reference = switch (parent) {
    final PropertyAccess access => access,
    final PrefixedIdentifier prefixed => prefixed,
    _ => identifier,
  };
  final declaration = reference.parent;
  return declaration is VariableDeclaration &&
          identical(declaration.initializer, reference)
      ? declaration.declaredFragment?.element
      : null;
}

// The existing per-file pins include these normalized call dependencies.
class _PinnedDependencies {
  _PinnedDependencies(this.resolver);

  final BoundaryResolver resolver;
  final parameters = <Element>{};
  final definitions = <String>{};
  final _visited = <Element>{};

  Future<void> follow(
    AstNode node, {
    bool followMethods = true,
    bool trackParameters = true,
  }) async {
    for (final id in nodes<SimpleIdentifier>(node)) {
      final element = id.element;
      if (element == null || !_visited.add(element)) continue;
      if (trackParameters && element is FormalParameterElement) {
        parameters.add(element);
      }
      final declaration = await resolver.declaration(element);
      final value = switch (declaration) {
        VariableDeclaration() => declaration.initializer,
        MethodDeclaration() when followMethods => declaration.body,
        FunctionDeclaration() when followMethods =>
          declaration.functionExpression.body,
        _ => null,
      };
      if (value == null) continue;
      definitions.add('${element.displayName}:${resolver.fingerprint(value)}');
      await follow(
        value,
        followMethods: false,
        trackParameters: trackParameters,
      );
    }
  }
}

Future<void> _pinForwarding(
  BoundaryResolver resolver,
  Map<String, String> sources,
  Set<Element> forwarding,
  Map<String, Map<SimpleIdentifier, _SiteEvidence>> evidence,
  Map<Element, Set<int>> keyParameters,
) async {
  final forwarded = <Element>{};
  while (forwarding.difference(forwarded).isNotEmpty) {
    final active = forwarding.difference(forwarded);
    forwarded.addAll(active);
    final names = RegExp(
      '\\b(${active.map((element) => RegExp.escape(element.displayName)).join('|')})\\b',
    );
    for (final entry in sources.entries) {
      if (!names.hasMatch(entry.value)) continue;
      final unit = await resolver.unit(entry.key);
      for (final id in resolver.identifiers(unit)) {
        final element = id.element;
        if (id.inDeclarationContext() ||
            id.thisOrAncestorOfType<Comment>() != null ||
            !(active.contains(element) ||
                (element is GetterElement &&
                    active.contains(element.variable)))) {
          continue;
        }
        await _collectSiteEvidence(
          resolver,
          id,
          forwarding,
          keyParameters,
          site: _site(evidence, entry.key, id),
          traceCallers: true,
          forwardingCall: true,
        );
      }
    }
  }
}

const _nativeRoots = ['linux', 'android', 'ios', 'macos', 'windows'];
final _nativeSource = RegExp(r'\.(c|cc|cpp|h|hpp|m|mm|swift|kt|java|cs)$');
final _nativeBoundary = RegExp(
  r'flutter_secure_storage|KeyStore|EncryptedSharedPreferences|MasterKey|'
  r'getSharedPreferences|SharedPreferences\.Editor|Keychain|'
  r'\bSec(?:Item|Keychain)[A-Za-z]+|\bCred(?:Write|Delete|Read|Enumerate)[AW]?\b|'
  r'\bsecret_(?:password|service|item|collection)_\w+|\bpassword_(?:vault|safe)\b',
);
final _nativeTokens = RegExp(
  r'''//[^\r\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\w+|[^\s]''',
);

Map<String, String> nativeSources() {
  final arguments = ['ls-files', '--cached', '-z', '--', ..._nativeRoots];
  final result = Process.runSync('git', arguments, stdoutEncoding: null);
  if (result.exitCode != 0) {
    throw ProcessException(
      'git',
      arguments,
      '${result.stderr}',
      result.exitCode,
    );
  }

  final excluded = RegExp(
    r'[/\\](test|androidTest|ephemeral|build|\.gradle|\.cxx)[/\\]',
  );
  final sources = <String, String>{};
  paths:
  for (final path in utf8.decode(result.stdout as List<int>).split('\u0000')) {
    if (!_nativeSource.hasMatch(path) || excluded.hasMatch(path)) continue;

    // A no-follow check on the file alone can still traverse a linked parent.
    final components = p.split(path);
    var current = '';
    for (var index = 0; index < components.length; index++) {
      current = p.join(current, components[index]);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        throw FileSystemException(
          'Cannot determine tracked source type',
          current,
        );
      }
      final expected = index == components.length - 1
          ? FileSystemEntityType.file
          : FileSystemEntityType.directory;
      if (type != expected) continue paths;
    }
    // The review names line numbers of the private checkout.
    sources[path] = withoutLicenceLine(File(current).readAsStringSync());
  }
  return sources;
}

// Scan the entire token stream, including signatures, declarations, aliases
// and function bodies. A candidate does not need to mention the record key
// or match a known function declaration shape to enter the inventory.
const _nativeSecretTypes = {
  'SecretStorage',
  'SecretSchema',
  'SecretService',
  'SecretCollection',
  'SecretItem',
  'KeyStore',
  'SecKeychainRef',
  'EncryptedSharedPreferences',
};
const _nativeKeyringWrites = {
  'addItem',
  'storeToKeyring',
  'deleteKeyring',
  'setEntry',
  'setKeyEntry',
  'setCertificateEntry',
  'deleteEntry',
};
final _nativeWriteApi = RegExp(
  r'^(?:SecItem(?:Add|Update|Delete)|SecKeychain(?:Add|ItemModify|ItemDelete)\w*|'
  r'Cred(?:Write|Delete)[AW]?|secret_(?:password|item|collection|service)_'
  r'(?:store|clear|create|set|delete)\w*)$',
);

Map<String, String> nativeEvidence(
  Map<String, String> sources, {
  List<String>? classifications,
}) {
  final evidence = <String, String>{};
  for (final entry in sources.entries) {
    final tokens = <String>[];
    final newlines = RegExp(r'\n').allMatches(entry.value).iterator;
    var hasNextLine = newlines.moveNext();
    var line = 1;
    var boundary = false;
    for (final token in _nativeTokens.allMatches(entry.value)) {
      final text = token[0]!;
      if (text.startsWith('//') || text.startsWith('/*')) continue;
      tokens.add(text);
      final classification = switch (text) {
        _ when _nativeSecretTypes.contains(text) =>
          'native secret-storage type',
        _
            when _nativeKeyringWrites.contains(text) ||
                _nativeWriteApi.hasMatch(text) =>
          'native keyring write',
        _ => null,
      };
      if (classification != null) {
        while (hasNextLine && newlines.current.start < token.start) {
          line++;
          hasNextLine = newlines.moveNext();
        }
        classifications?.add('${entry.key}:$line | $text | $classification');
      }
      boundary =
          boundary ||
          classification != null ||
          text.contains(recordKey) ||
          _nativeBoundary.hasMatch(text);
    }
    if (boundary) evidence[entry.key] = _digest([jsonEncode(tokens)]);
  }
  return evidence;
}
