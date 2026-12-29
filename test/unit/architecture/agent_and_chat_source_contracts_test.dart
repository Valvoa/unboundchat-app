// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/presentation/agent_l10n_helpers.dart';

const _directory = 'lib/features/chat/presentation/controllers';
const _parent = '$_directory/chat_sender.dart';
const _audio = '$_directory/chat_sender_audio.dart';

void main() {
  test(
    'sendAudio keeps its acceptance contract and same-library delegation',
    () {
      final parent = parseString(
        content: File(_parent).readAsStringSync(),
      ).unit;
      final sender = parent.declarations
          .whereType<ClassDeclaration>()
          .singleWhere((node) => node.namePart.typeName.lexeme == 'ChatSender');
      final method = sender.body.members
          .whereType<MethodDeclaration>()
          .singleWhere((node) => node.name.lexeme == 'sendAudio');
      expect(method.isStatic, isFalse);
      expect(_type(method.returnType), 'Future<bool>');
      expect(method.parameters!.parameters.map((p) => _parameter(p)).toList(), [
        'AppLocalizations l10n',
        'String audioPath',
        'List<PickedAttachment> attachments',
        'void Function(int conversationId)? onAccepted',
      ]);
      expect(method.body, isA<BlockFunctionBody>());
      expect(method.body.isAsynchronous, isTrue);
      final calls = <MethodInvocation>[];
      calls.addAll(_nodes<MethodInvocation>(method.body));
      final delegate = calls.singleWhere(
        (call) => call.methodName.name == '_sendAudio',
      );
      expect(delegate.target, isNull);
      expect(
        delegate.argumentList.arguments.take(3).map((arg) => _identifier(arg)),
        ['l10n', 'audioPath', 'attachments'],
      );
      expect(
        delegate.argumentList.arguments
            .whereType<NamedExpression>()
            .single
            .name
            .label
            .name,
        'onHandoff',
      );
      expect(
        parent.directives.whereType<PartDirective>().map(
          (d) => d.uri.stringValue,
        ),
        contains('chat_sender_audio.dart'),
      );
      final audio = parseString(content: File(_audio).readAsStringSync()).unit;
      expect(audio.directives, hasLength(1));
      expect(
        (audio.directives.single as PartOfDirective).uri!.stringValue,
        'chat_sender.dart',
      );
      final extension = audio.declarations
          .whereType<ExtensionDeclaration>()
          .singleWhere((node) => node.name?.lexeme == '_ChatSenderAudio');
      expect(extension.name!.lexeme, startsWith('_'));
      expect(_type(extension.onClause!.extendedType), 'ChatSender');
      expect(
        extension.body.members
            .whereType<MethodDeclaration>()
            .single
            .name
            .lexeme,
        '_sendAudio',
      );
      final attached = audio.declarations
          .whereType<ExtensionDeclaration>()
          .singleWhere(
            (node) => node.name?.lexeme == 'ChatSenderAttachedAudio',
          );
      expect(_type(attached.onClause!.extendedType), 'ChatSender');
      final attachedMethod = attached.body.members
          .whereType<MethodDeclaration>()
          .singleWhere((node) => node.name.lexeme == 'sendAttachedAudio');
      expect(_type(attachedMethod.returnType), 'Future<bool>');
      expect(attachedMethod.body.isAsynchronous, isTrue);
      expect(
        attachedMethod.parameters!.parameters
            .map((p) => _parameter(p))
            .toList(),
        [
          'AppLocalizations l10n',
          'String content',
          'List<PickedAttachment> attachments',
          'void Function(int conversationId)? onAccepted',
        ],
      );
      final attachedCalls = <MethodInvocation>[];
      attachedCalls.addAll(_nodes<MethodInvocation>(attachedMethod.body));
      final attachedDelegate = attachedCalls.singleWhere(
        (call) => call.methodName.name == '_sendAudio',
      );
      expect(attachedDelegate.target, isNull);
      final namedArguments = {
        for (final arg
            in attachedDelegate.argumentList.arguments
                .whereType<NamedExpression>())
          arg.name.label.name: arg.expression,
      };
      expect(
        namedArguments.keys,
        unorderedEquals(['content', 'attachedAudio', 'onHandoff']),
      );
      expect(_identifier(namedArguments['content']), 'content');
      expect(_identifier(namedArguments['attachedAudio']), 'primary');
      expect(
        _nodes<ReturnStatement>(
          method.body,
        ).map((n) => _identifier(n.expression)),
        contains('handedOver'),
      );
      expect(
        _nodes<ReturnStatement>(
          attachedMethod.body,
        ).map((n) => _identifier(n.expression)),
        contains('accepted'),
      );
      final handoff = namedArguments['onHandoff']!;
      expect(
        _nodes<AssignmentExpression>(handoff).any(
          (n) =>
              _identifier(n.leftHandSide) == 'accepted' &&
              n.operator.lexeme == '=' &&
              n.rightHandSide is BooleanLiteral &&
              (n.rightHandSide as BooleanLiteral).value,
        ),
        isTrue,
      );
      expect(
        _nodes<MethodInvocation>(handoff).any(
          (n) =>
              n.isNullAware &&
              _identifier(n.target) == 'onAccepted' &&
              n.methodName.name == 'call' &&
              n.argumentList.arguments.length == 1 &&
              _identifier(n.argumentList.arguments.single) == 'id',
        ),
        isTrue,
      );
    },
  );

  test('every registered capability maps to an activity family', () {
    final constants = {
      for (final variable in _nodes<VariableDeclaration>(
        _unit('lib/features/agent/domain/agent_memory.dart'),
      ))
        if (variable.initializer is StringLiteral)
          variable.name.lexeme:
              (variable.initializer as StringLiteral).stringValue,
    };
    expect(constants['agentMemoryRememberCapabilityName'], isNotNull);
    final names = <String>{};
    for (final file in Directory(
      'lib/services/agent',
    ).listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart') ||
          file.path.endsWith('/agent_browser_capabilities.dart')) {
        continue;
      }
      for (final argument in _nodes<NamedExpression>(_unit(file.path))) {
        if (!{'name', 'capabilityName'}.contains(argument.name.label.name)) {
          continue;
        }
        final expression = argument.expression;
        final name = expression is StringLiteral
            ? expression.stringValue
            : constants[_identifier(expression)];
        if (name != null && name.startsWith('agent_')) {
          names.add(name);
        }
      }
    }
    // Memory registration lives outside the services tree; resolve its shared name.
    names.add(constants['agentMemoryRememberCapabilityName']!);
    names.removeWhere((name) => name.startsWith('agent_orchestrator'));
    names.remove('agent_research_plan');
    expect(names, contains(constants['agentMemoryRememberCapabilityName']));
    expect(names, isNotEmpty);
    expect(
      names.where((name) => !agentActivityFamilyByCapability.containsKey(name)),
      isEmpty,
    );
  });

  test('all provider families use the guarded helper', () {
    expect(
      _nodes<MethodInvocation>(
        _unit('lib/services/api/gemini_service.dart'),
      ).any(
        (call) =>
            call.methodName.name == 'systemPromptWithAiSafetyPolicy' &&
            call.argumentList.arguments.length == 1 &&
            _identifier(call.argumentList.arguments.single) == 'systemPrompt',
      ),
      isTrue,
    );
    for (final path in [
      'lib/services/api/openai_service.dart',
      'lib/services/api/openrouter/openrouter_request_builder.dart',
    ]) {
      expect(
        _nodes<IfStatement>(_unit(path)).any((statement) {
          final condition = statement.expression;
          return condition is PrefixExpression &&
              condition.operator.lexeme == '!' &&
              _identifier(condition.operand) == 'includeAiSafetyPolicy' &&
              statement.thenStatement is ReturnStatement &&
              _identifier(
                    (statement.thenStatement as ReturnStatement).expression,
                  ) ==
                  'messages';
        }),
        isTrue,
        reason: path,
      );
    }
    expect(
      _nodes<MethodInvocation>(
        _unit('lib/services/api/openrouter/audio_speech.dart'),
      ).map((call) => call.methodName.name),
      contains('jsonMessagesWithAiSafetyPolicy'),
    );
  });

  test('approval presentation has one source: the persisted run timeline', () {
    expect(
      _nodes<SimpleIdentifier>(
        _unit('lib/features/agent/data/runtime/agent_runtime_api.dart'),
      ).map((node) => node.name),
      isNot(contains('RuntimeWaitKind')),
    );
    expect(
      _nodes<NamedType>(
        _unit('lib/features/agent/data/runtime/agent_runtime_api.dart'),
      ).map((node) => node.name.lexeme),
      isNot(contains('RuntimeWaitKind')),
    );
    final events = _unit('lib/features/agent/domain/runtime/turn_event.dart');
    expect(
      events.declarations.whereType<ClassDeclaration>().map(
        (node) => node.namePart.typeName.lexeme,
      ),
      isNot(anyOf(contains('WaitingForUser'), contains('WaitResolved'))),
    );
    expect(
      events.declarations.whereType<EnumDeclaration>().map(
        (node) => node.namePart.typeName.lexeme,
      ),
      isNot(contains('RuntimeWaitKind')),
    );
  });

  test('chat screen support widgets live in their own part', () {
    const directory = 'lib/features/chat/presentation/screens';
    final root = _unit('$directory/chat_screen.dart');
    final routes = _unit('$directory/chat_screen_routes.dart');
    final surfaces = _unit('$directory/chat_screen_surfaces.dart');
    expect(
      root.directives.whereType<PartDirective>().map(
        (node) => node.uri.stringValue,
      ),
      contains('chat_screen_routes.dart'),
    );
    expect(
      routes.directives.whereType<PartOfDirective>().map(
        (node) => node.uri?.stringValue,
      ),
      contains('chat_screen.dart'),
    );
    final classes = surfaces.declarations.whereType<ClassDeclaration>();
    expect(
      _type(
        classes
            .singleWhere(
              (node) => node.namePart.typeName.lexeme == 'ChatScreen',
            )
            .extendsClause!
            .superclass,
      ),
      'ConsumerWidget',
    );
    expect(
      routes.declarations.whereType<ClassDeclaration>().map(
        (node) => node.namePart.typeName.lexeme,
      ),
      containsAll([
        '_RestrictedConversationSurface',
        '_HermesTopBar',
        '_LocalChatScreen',
      ]),
    );
    expect(
      classes.map((node) => node.namePart.typeName.lexeme),
      contains('_HermesChatScreenState'),
    );
  });
}

// Render the type grammar from nodes, never from source spelling/whitespace.
String _type(TypeAnnotation? type) {
  if (type is NamedType) {
    final arguments = type.typeArguments?.arguments;
    return '${type.name.lexeme}${arguments == null ? '' : '<${arguments.map(_type).join(', ')}>'}${type.question == null ? '' : '?'}';
  }
  if (type is GenericFunctionType) {
    expect(type.typeParameters, isNull);
    return '${_type(type.returnType)} Function(${type.parameters.parameters.map(_parameter).join(', ')})${type.question == null ? '' : '?'}';
  }
  fail('Unsupported type node: ${type.runtimeType}');
}

String _parameter(FormalParameter parameter) {
  if (parameter is DefaultFormalParameter) {
    expect(parameter.isOptionalNamed, isTrue);
    expect(parameter.defaultValue, isNull);
    return _parameter(parameter.parameter);
  }
  expect(parameter, isA<SimpleFormalParameter>());
  final simple = parameter as SimpleFormalParameter;
  return '${_type(simple.type)} ${simple.name!.lexeme}';
}

CompilationUnit _unit(String path) => parseString(
  content: File(path).readAsStringSync(),
  path: path,
  featureSet: FeatureSet.latestLanguageVersion(),
  throwIfDiagnostics: true,
).unit;

Iterable<T> _nodes<T extends AstNode>(AstNode node) sync* {
  if (node is T) {
    yield node;
  }
  for (final child in node.childEntities.whereType<AstNode>()) {
    yield* _nodes<T>(child);
  }
}

String? _identifier(Expression? expression) =>
    expression is SimpleIdentifier ? expression.name : null;
