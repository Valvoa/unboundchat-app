// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'dart:convert';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_search.dart';

void main() {
  test(
    'every visible settings tile title is searchable in every locale',
    () async {
      final titles = _TileTitles();
      for (final file
          in Directory('lib/features/settings/presentation')
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => f.path.endsWith('.dart'))) {
        parseString(content: file.readAsStringSync()).unit.accept(titles);
      }
      // Transient error actions are not settings. Product controls must never
      // be added to this exclusion set to make this coverage check pass.
      titles.keys.removeAll({
        'retry',
        'failed',
        'loading',
        'errorBoundaryTitle',
      });
      expect(titles.keys.length, greaterThan(60));
      for (final locale in AppLocalizations.supportedLocales) {
        final l10n = await AppLocalizations.delegate.load(locale);
        final arb =
            jsonDecode(
                  File(
                    'lib/l10n/app_${locale.toString()}.arb',
                  ).readAsStringSync(),
                )
                as Map;
        final missing = <String>[];
        for (final key in titles.keys) {
          final title = arb[key] as String;
          if (!searchableSettings.any(
            (item) => [
              item.title(l10n),
              ...item.keywords(l10n),
            ].any((value) => value.toLowerCase().contains(title.toLowerCase())),
          )) {
            missing.add(key);
          }
        }
        expect(
          missing,
          isEmpty,
          reason: 'Unindexed visible tile titles for $locale',
        );
      }
    },
  );
  test('every screen the router builds is swept or explicitly skipped', () {
    // Read the actual sweep manifest so additions/removals cannot drift from it.
    final sweep = _unit('test/widget/apple_no_paywall_copy_anywhere_test.dart');
    final destinations = _nodes<VariableDeclaration>(
      sweep,
    ).singleWhere((node) => node.name.lexeme == 'destinations');
    final swept = _nodes<MapLiteralEntry>(
      destinations.initializer!,
    ).map((entry) => (entry.key as StringLiteral).stringValue).toSet();
    const skippedRouterScreens = {
      'HomeShellGate': 'startup gate: owns platform singletons and onboarding',
      'AdaptiveWorkspaceShell': 'layout shell: hosts the swept children',
      'DesktopSettingsShell': 'desktop variant of the swept SettingsScreen',
    };
    final router = _unit('lib/core/navigation/app_router.dart');
    final constructed = {
      ..._nodes<InstanceCreationExpression>(
        router,
      ).map((node) => node.constructorName.type.name.lexeme),
      ..._nodes<MethodInvocation>(router)
          .where((node) => node.target == null)
          .map((node) => node.methodName.name),
    };
    final routed = constructed.where(
      (name) =>
          name.endsWith('Screen') ||
          name.endsWith('Shell') ||
          name == 'HomeShellGate',
    );
    expect(routed, isNotEmpty);
    expect(
      routed.where(
        (name) =>
            !swept.contains(name) && !skippedRouterScreens.containsKey(name),
      ),
      isEmpty,
    );
  });

  test('keypad has no unreachable biometric branch', () {
    expect(
      _nodes<NamedExpression>(
        _unit('lib/features/settings/presentation/screens/lock_screen.dart'),
      ).map((node) => node.name.label.name),
      isNot(contains('biometricsAvailable')),
    );
  });

  test('theme reveal uses no debug-only render getter', () {
    expect(
      _nodes<SimpleIdentifier>(
        _unit('lib/shared/widgets/open_rail/theme_reveal.dart'),
      ).map((node) => node.name),
      isNot(contains('debugNeedsPaint')),
    );
  });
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

class _TileTitles extends RecursiveAstVisitor<void> {
  final keys = <String>{};
  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (const {
      'SettingsRow',
      'SettingsToggleRow',
      'PremiumGatedRow',
    }.contains(node.methodName.name)) {
      collect(node.argumentList);
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (const {
      'SettingsRow',
      'SettingsToggleRow',
      'PremiumGatedRow',
    }.contains(node.constructorName.type.name.lexeme)) {
      collect(node.argumentList);
    }
    super.visitInstanceCreationExpression(node);
  }

  void collect(ArgumentList arguments) {
    for (final arg in arguments.arguments.whereType<NamedExpression>()) {
      if (arg.name.label.name == 'title') {
        final expression = arg.expression;
        if (expression is PrefixedIdentifier &&
            expression.prefix.name == 'l10n') {
          keys.add(expression.identifier.name);
        } else if (expression is PropertyAccess &&
            _identifier(expression.target) == 'l10n') {
          keys.add(expression.propertyName.name);
        }
      }
    }
  }
}
