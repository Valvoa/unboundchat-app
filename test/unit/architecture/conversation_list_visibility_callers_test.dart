// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:test/test.dart';

// Wiring policy only: widget and database tests cover observable visibility.
void main() {
  Map<String, String> scan(String source) => _scan('fixture.dart', source);
  const six = '''
void a() { ref.watch(conversationsProvider); }
void b() { ref.read(conversationListViewProvider); }
void c() { port.watchItems(); }
void d() { port.watchVisibleItems(); }
void e() { projection.watch(); }
void f() { ref.watch(visibleConversationListViewProvider); }
''';

  test('a seventh unreviewed reader fails the pinned table', () {
    final pinned = scan(six);
    final actual = scan(
      '$six void seventh() { ref.watch(conversationsProvider); }',
    );
    expect(() => expect(actual, pinned), throwsA(isA<TestFailure>()));
    expect(actual.keys.toSet().difference(pinned.keys.toSet()), {
      'fixture.dart#seventh:conversationsProvider',
    });
  });

  test('changing a reader mode fails the pinned table', () {
    final pinned = scan('void read() { projection.watch(); }');
    final actual = scan(
      'void read() { projection.watch(hideEmptyAgentChats: true); }',
    );
    expect(() => expect(actual, pinned), throwsA(isA<TestFailure>()));
    expect(scan('void read() { watch(); }').values.single, 'unfiltered');
    expect(pinned.values.single, 'unfiltered');
    expect(actual.values.single, 'filtered');
  });

  test('a disappearing pinned reader fails the pinned table', () {
    final pinned = scan(six);
    final actual = scan(
      six.replaceAll('ref.watch(conversationsProvider);', ''),
    );
    expect(() => expect(actual, pinned), throwsA(isA<TestFailure>()));
    expect(pinned.keys.toSet().difference(actual.keys.toSet()), {
      'fixture.dart#a:conversationsProvider',
    });
  });

  test(
    'scanner includes aliases, tear-offs, ports and direct projection calls',
    () {
      expect(
        scan('''
void read() {
  ref.watch(data.archivedConversationListItemsProvider);
  ref.read(filteredConversationListItemsProvider(filter));
  final read = port.watchItems;
  final visible = port.watchVisibleItems;
  ConversationListProjection(db).watch(hideEmptyAgentChats: true);
  final renamed = ConversationListProjection(db);
  renamed.watch();
  conversationListQuerySql();
  _watchConversationList(ref, hideEmptyAgentChats: false);
}
''').values,
        [
          'filtered',
          'filtered',
          'unfiltered',
          'filtered',
          'filtered',
          'unfiltered',
          'unfiltered',
          'unfiltered',
        ],
      );
      expect(
        scan('// ref.watch(conversationsProvider);\nvoid empty() {}'),
        isEmpty,
      );
    },
  );

  for (final route in [
    'watchAllConversations',
    'watchBookmarkedConversations',
    'watchConversationsByFolder',
    'watchConversationsByProject',
    'watchConversationsWithoutFolder',
    'watchConversation',
  ]) {
    test('$route detects new, changed and removed readers', () {
      final source = 'void read() { repository.$route(); }';
      final pinned = scan(source);
      expect(pinned, hasLength(1));
      for (final changed in [
        '$source void added() { alias.$route(); }',
        'void read() { repository.$route(hideEmptyAgentChats: true); }',
        'void read() {}',
      ]) {
        expect(
          () => expect(scan(changed), pinned),
          throwsA(isA<TestFailure>()),
        );
      }
      expect(
        scan(
          'void read() { final callback = repository.$route; }',
        ).values.single,
        'unfiltered',
      );
    });
  }

  test('every list reader in lib has an explicit reviewed mode', () {
    final readers = <String, String>{};
    for (final file in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      readers.addAll(_scan(file.path, file.readAsStringSync()));
    }
    final pinned =
        jsonDecode(
              File(
                'test/fixtures/conversation_list_readers.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    for (final entry in pinned.entries) {
      expect((entry.value as Map)['reason'], isNotEmpty, reason: entry.key);
    }
    expect(
      readers,
      pinned.map((key, value) => MapEntry(key, (value as Map)['mode'])),
    );
  });
}

Map<String, String> _scan(String path, String source) {
  final readers = <String, String>{};
  final unit = parseString(content: source, path: path).unit;
  final bindings = _ProjectionBindings();
  unit.accept(bindings);
  unit.accept(_ListReaders(path, readers, bindings.names));
  return readers;
}

class _ListReaders extends RecursiveAstVisitor<void> {
  _ListReaders(this.path, this.readers, this.projections);
  final Set<String> projections;
  final String path;
  final Map<String, String> readers;

  static const _providers = {
    'conversationsProvider': 'unfiltered',
    'conversationListViewProvider': 'unfiltered',
    'conversationListItemsProvider': 'unfiltered',
    'visibleConversationListViewProvider': 'filtered',
    'visibleConversationListItemsProvider': 'filtered',
    'archivedConversationListItemsProvider': 'filtered',
    'conversationListSearchProvider': 'filtered',
    'filteredConversationListItemsProvider': 'filtered',
    '_portItemsProvider': 'unfiltered',
    '_visiblePortItemsProvider': 'filtered',
  };
  // All watch methods on the repository contract (plus the record reader).
  // Discovering the contract keeps new watch APIs within the audit boundary.
  static final _repositoryMethods = {
    for (final declaration in parseString(
      content: File(
        'lib/features/chat/domain/repositories/conversation_repository.dart',
      ).readAsStringSync(),
    ).unit.declarations.whereType<ClassDeclaration>())
      for (final method
          in declaration.body.members.whereType<MethodDeclaration>())
        if (method.name.lexeme.startsWith('watch')) method.name.lexeme,
  };
  static const _methods = {
    'watchItems': 'unfiltered',
    'watchVisibleItems': 'filtered',
  };

  void record(AstNode node, String reader, String mode) {
    AstNode? parent = node.parent;
    var owner = '';
    while (parent != null) {
      if (parent is MethodDeclaration) {
        owner = parent.name.lexeme;
        AstNode? enclosing = parent.parent;
        while (enclosing != null) {
          if (enclosing is ClassDeclaration) {
            owner = '${enclosing.namePart.typeName.lexeme}.$owner';
            break;
          }
          enclosing = enclosing.parent;
        }
        break;
      }
      if (parent is FunctionDeclaration) {
        owner = parent.name.lexeme;
        break;
      }
      if (parent is VariableDeclaration &&
          parent.parent?.parent is TopLevelVariableDeclaration) {
        owner = parent.name.lexeme;
        break;
      }
      parent = parent.parent;
    }
    final key = '$path#$owner:$reader';
    var unique = key;
    for (var i = 2; readers.containsKey(unique); i++) {
      unique = '$key:$i';
    }
    readers[unique] = mode;
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    final target = node.target?.toSource() ?? '';
    if (_repositoryMethods.contains(name) ||
        name == '_watchConversationList' ||
        name == 'conversationListQuerySql' ||
        (name == 'watch' &&
            (target.isEmpty ||
                target == 'projection' ||
                target == '_projection' ||
                projections.contains(target) ||
                target.contains('ConversationListProjection(') ||
                target.contains('conversationListProjectionProvider')))) {
      final hiding = node.argumentList.arguments
          .whereType<NamedExpression>()
          .where(
            (argument) => argument.name.label.name == 'hideEmptyAgentChats',
          )
          .firstOrNull
          ?.expression
          .toSource();
      // Forwarding is deliberately unfiltered: its default remains bookkeeping.
      record(
        node,
        '${name == 'watch' ? 'projection.watch' : name}'
        '[hideEmptyAgentChats=${hiding ?? 'default'}]',
        hiding == 'true' ? 'filtered' : 'unfiltered',
      );
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    AstNode? ancestor = node.parent;
    while (ancestor != null) {
      if (ancestor is Comment || ancestor is CommentReference) return;
      ancestor = ancestor.parent;
    }
    final parent = node.parent;
    if (parent is ArgumentList) {
      final invocation = parent.parent;
      if (invocation is MethodInvocation &&
          invocation.methodName.name == 'invalidate') {
        return;
      }
    }
    if (!node.inDeclarationContext()) {
      final parent = node.parent;
      // Invocations include the mode in visitMethodInvocation; this branch
      // also catches repository tear-offs, which retain the default mode.
      if (_repositoryMethods.contains(node.name) &&
          !(parent is MethodInvocation && parent.methodName == node)) {
        record(node, '${node.name}[hideEmptyAgentChats=default]', 'unfiltered');
      }
      final mode = _providers[node.name] ?? _methods[node.name];
      if (mode != null) record(node, node.name, mode);
    }
    super.visitSimpleIdentifier(node);
  }
}

/// Track projection variables by their declared type or production constructor,
/// so callers cannot evade the scan by choosing a different local name.
class _ProjectionBindings extends RecursiveAstVisitor<void> {
  final names = <String>{};

  @override
  void visitVariableDeclarationList(VariableDeclarationList node) {
    for (final variable in node.variables) {
      final initializer = variable.initializer?.toSource() ?? '';
      if (node.type?.toSource() == 'ConversationListProjection' ||
          initializer.contains('ConversationListProjection(') ||
          initializer.contains('conversationListProjectionProvider')) {
        names.add(variable.name.lexeme);
      }
    }
    super.visitVariableDeclarationList(node);
  }

  @override
  void visitSimpleFormalParameter(SimpleFormalParameter node) {
    if (node.type?.toSource() == 'ConversationListProjection' &&
        node.name != null) {
      names.add(node.name!.lexeme);
    }
    super.visitSimpleFormalParameter(node);
  }
}
