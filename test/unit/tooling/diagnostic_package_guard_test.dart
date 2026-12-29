// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../../integration_test/diagnostic_package_guard.dart';

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('non-Android guard needs no initialized package metadata', () async {
    await requireDiagnosticPackage(isAndroid: false);
  });

  test('guard uses the host OS even if Flutter targets Android', () async {
    if (Platform.isAndroid) return;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await requireDiagnosticPackage();
  });

  for (final platform in TargetPlatform.values) {
    if (platform == TargetPlatform.android) continue;
    test('diagnostic package guard is a no-op on $platform', () async {
      debugDefaultTargetPlatformOverride = platform;
      PackageInfo.setMockInitialValues(
        appName: 'Synthetic desktop or Apple target',
        packageName: 'com.marko.unboundchat',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
      await requireDiagnosticPackage(isAndroid: false);
    });
  }

  for (final package in [
    'com.marko.unboundchat',
    'com.marko.unboundchat.researchdiagnostic.extra',
    'com.marko.unboundchat.researchdiagnostic',
  ]) {
    test('Android package guard checks exact identity: $package', () async {
      PackageInfo.setMockInitialValues(
        appName: 'Synthetic diagnostic',
        packageName: package,
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
      if (package == 'com.marko.unboundchat.researchdiagnostic') {
        await requireDiagnosticPackage(isAndroid: true);
      } else {
        await expectLater(
          requireDiagnosticPackage(isAndroid: true),
          throwsA(isA<TestFailure>()),
        );
      }
    });
  }

  test('every real-device test guards its package before any body runs', () {
    final files = Directory('integration_test')
        .listSync()
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'))
        .toList();
    final unguarded = <String>[];
    var deviceTests = 0;
    for (final file in files) {
      final unit = parseString(content: file.readAsStringSync()).unit;
      if (!unit.directives.whereType<ImportDirective>().any(
        (directive) =>
            directive.uri.stringValue ==
            'package:integration_test/integration_test.dart',
      )) {
        continue;
      }
      deviceTests++;
      if (!_hasPackageGuard(unit)) unguarded.add(file.path);
    }
    expect(deviceTests, greaterThan(0));
    expect(
      unguarded,
      isEmpty,
      reason:
          'Real-device tests must register requireDiagnosticPackage in '
          'setUpAll before registering test bodies.',
    );
  });

  test('guard scan rejects comments and a guard inside a test body', () {
    for (final body in [
      '// setUpAll(requireDiagnosticPackage);',
      "testWidgets('late', (tester) async { await requireDiagnosticPackage(); });",
      'setUpAll(() { requireDiagnosticPackage(); });',
    ]) {
      final unit = parseString(
        content:
            "import 'diagnostic_package_guard.dart'; void main() { $body\n}",
      ).unit;
      expect(_hasPackageGuard(unit), isFalse);
    }
  });

  test('guard scan accepts a direct or awaited setup guard', () {
    for (final body in [
      'setUpAll(requireDiagnosticPackage);',
      'setUpAll(() async { await requireDiagnosticPackage(); });',
    ]) {
      final unit = parseString(
        content:
            "import 'diagnostic_package_guard.dart'; void main() { $body }",
      ).unit;
      expect(_hasPackageGuard(unit), isTrue);
    }
  });
}

bool _hasPackageGuard(CompilationUnit unit) {
  if (!unit.directives.whereType<ImportDirective>().any(
    (directive) => directive.uri.stringValue == 'diagnostic_package_guard.dart',
  )) {
    return false;
  }
  final main = unit.declarations
      .whereType<FunctionDeclaration>()
      .where((function) => function.name.lexeme == 'main')
      .firstOrNull;
  final body = main?.functionExpression.body;
  if (body is! BlockFunctionBody) return false;
  // Only a top-level setup registration protects all tests in this entrypoint.
  for (final statement in body.block.statements) {
    if (statement is! ExpressionStatement) continue;
    final call = statement.expression;
    if (call is! MethodInvocation) continue;
    if (call.methodName.name == 'testWidgets' ||
        call.methodName.name == 'test') {
      return false;
    }
    if (call.methodName.name != 'setUpAll' ||
        call.argumentList.arguments.length != 1) {
      continue;
    }
    final callback = call.argumentList.arguments.single;
    if (callback is SimpleIdentifier &&
        callback.name == 'requireDiagnosticPackage') {
      return true;
    }
    if (callback is! FunctionExpression || !callback.body.isAsynchronous) {
      continue;
    }
    final setupBody = callback.body;
    if (setupBody is! BlockFunctionBody) continue;
    for (final setupStatement in setupBody.block.statements) {
      if (setupStatement is! ExpressionStatement) continue;
      final expression = setupStatement.expression;
      if (expression is! AwaitExpression) continue;
      final guarded = expression.expression;
      if (guarded is MethodInvocation &&
          guarded.target == null &&
          guarded.methodName.name == 'requireDiagnosticPackage') {
        return true;
      }
    }
  }
  return false;
}
