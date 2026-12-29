// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/navigation/app_router.dart';

// ignore: avoid_relative_lib_imports
import '../../../packages/platform_foss/lib/unbound_platform.dart' as foss;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('router uses the observer from the selected fake port', () {
    final port = _Port();
    final container = ProviderContainer(
      overrides: [diagnosticsNavigationPortProvider.overrideWithValue(port)],
    );
    addTearDown(container.dispose);
    final router = container.read(appRouterProvider);
    expect(router.routerDelegate.builder.observers, contains(port.observer));
    expect(port.creations, 1);
  });

  test('FOSS router has no vendor diagnostics observer', () {
    final container = ProviderContainer(
      overrides: [
        diagnosticsNavigationPortProvider.overrideWithValue(
          foss.platformDiagnostics,
        ),
      ],
    );
    addTearDown(container.dispose);
    final router = container.read(appRouterProvider);
    expect(router.routerDelegate.builder.observers, hasLength(3));
  });
}

class _Port extends Fake implements DiagnosticsSessionPort {
  final observer = NavigatorObserver();
  int creations = 0;
  @override
  Object createNavigationObserver() {
    creations++;
    return observer;
  }
}
