// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/features/desktop_takeover/application/desktop_attention_route.dart';
import 'package:unboundchat/features/desktop_takeover/domain/desktop_viewer.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  testWidgets('attention tap resolves encrypted help before opening the route', (
    tester,
  ) async {
    late BuildContext entry;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (context, _) {
            entry = context;
            return const SizedBox();
          },
        ),
        GoRoute(
          path: '/desktop-help/:binding/:help',
          builder: (context, state) => Text(
            '${state.pathParameters['binding']}/${state.pathParameters['help']}',
          ),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    var resolved = false;
    await openDesktopAttention(
      entry,
      resolveCurrentHelp: () async {
        resolved = true;
        return const DesktopHelpTarget('gw-help', 'opaque-help');
      },
    );
    await tester.pumpAndSettle();
    expect(resolved, isTrue);
    expect(find.text('gw-help/opaque-help'), findsOneWidget);
    expect(logs.join(), contains('operation=attention_route'));
    expect(logs.join(), isNot(contains('opaque-help')));
  });
  testWidgets('missing and failed help resolution log stable codes', (
    tester,
  ) async {
    late BuildContext entry;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            entry = context;
            return const SizedBox();
          },
        ),
      ),
    );
    await expectLater(
      openDesktopAttention(entry, resolveCurrentHelp: () async => null),
      throwsStateError,
    );
    await expectLater(
      openDesktopAttention(
        entry,
        resolveCurrentHelp: () async {
          throw StateError('private_help_reason');
        },
      ),
      throwsStateError,
    );
    expect(logs.join(), contains('agent.desktop_operation.failed'));
    expect(logs.join(), contains('errorCode=desktop_operation_failed'));
    expect(logs.join(), isNot(contains('private_help_reason')));
  });
}
