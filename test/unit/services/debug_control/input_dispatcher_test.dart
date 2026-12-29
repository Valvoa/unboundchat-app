// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/services/debug_control/input_dispatcher.dart';
import 'package:unboundchat/services/debug_control/log_ring_buffer.dart';
import 'package:unboundchat/services/debug_control/session_logger.dart';
import 'package:unboundchat/services/debug_control/widget_inspector.dart'
    as agent;

void main() {
  testWidgets('typing applies formatters and callbacks before submitting', (
    tester,
  ) async {
    final controller = TextEditingController();
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    String? changed;
    String? submitted;
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: TextField(
            controller: controller,
            focusNode: focus,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            onChanged: (value) => changed = value,
            onSubmitted: (value) => submitted = value,
          ),
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    final dispatcher = InputDispatcher(navigatorKey: GlobalKey());
    await dispatcher.type(text: 'a12b', submit: true);
    expect(controller.text, '12');
    expect(changed, '12');
    expect(submitted, '12');
  });

  testWidgets(
    'route acknowledges activation before pop and inspection sees top page',
    (tester) async {
      final key = GlobalKey<NavigatorState>();
      final router = GoRouter(
        navigatorKey: key,
        routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => const Scaffold(body: Text('home')),
          ),
          GoRoute(
            path: '/second',
            builder: (_, _) => const Scaffold(body: Text('second')),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(MaterialApp.router(routerConfig: router));
      final dispatcher = InputDispatcher(navigatorKey: key);
      var acknowledged = false;
      final navigation = dispatcher
          .route('/second')
          .then((_) => acknowledged = true);
      await tester.pumpAndSettle();
      expect(find.text('second'), findsOneWidget);
      expect(
        acknowledged,
        isTrue,
        reason: 'RPC must finish with the destination still mounted',
      );
      await navigation;
      final inspector = agent.WidgetInspector(
        repaintBoundaryKey: GlobalKey(),
        sessionLogger: SessionLogger(ringBuffer: LogRingBuffer()),
      );
      final snapshot = inspector.snapshot(
        withTree: false,
        withScreenshot: false,
      );
      await tester.pumpAndSettle();
      expect((await snapshot)['route'], '/second');
      router.pop();
      await tester.pumpAndSettle();
    },
  );
}
