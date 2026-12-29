// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/navigation/chat_transition_diagnostics.dart';
import 'package:unboundchat/core/navigation/navigation_diagnostics.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  final logs = <String>[];
  setUp(() {
    logs.clear();
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  testWidgets('shell forwarding starts one visit and mounts one chat', (
    tester,
  ) async {
    var mounts = 0;
    final router = GoRouter(
      observers: [DiagnosticNavigationObserver('root')],
      routes: [
        ShellRoute(
          observers: [DiagnosticNavigationObserver('workspace')],
          builder: (_, _, child) => child,
          routes: [
            GoRoute(
              path: '/',
              builder: (_, _) => const SizedBox(),
              routes: [
                GoRoute(
                  path: 'chat/:id',
                  pageBuilder: (_, state) => MaterialPage<void>(
                    name: state.uri.path,
                    child: _MountedChat(onMount: () => mounts++),
                  ),
                ),
              ],
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    unawaited(router.push('/chat/42'));
    await tester.pumpAndSettle();
    expect(mounts, 1);
    expect(
      logs.where((line) => line.contains('event=chat.open_frame.started')),
      hasLength(1),
    );
    expect(
      logs.where((line) => line.contains('event=chat.open_frame.ok')),
      hasLength(1),
    );
    await tester.pumpWidget(const SizedBox());
  });

  for (final remove in [false, true]) {
    testWidgets(
      'leaving an unready chat reports cancellation (remove=$remove)',
      (tester) async {
        final key = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: key,
            navigatorObservers: [DiagnosticNavigationObserver('workspace')],
            home: const SizedBox(),
          ),
        );
        final route = MaterialPageRoute<void>(
          settings: const RouteSettings(name: '/chat/42'),
          builder: (context) {
            ChatTransitionDiagnostics.identify(context, engine: 'hermesRelay');
            return const Text('PRIVATE transcript');
          },
        );
        unawaited(key.currentState!.push(route));
        await tester.pumpAndSettle();
        if (remove) {
          key.currentState!.removeRoute(route);
        } else {
          key.currentState!.pop();
        }
        await tester.pumpAndSettle();
        expect(
          logs.where(
            (line) => line.contains('event=chat.open_frame.cancelled'),
          ),
          hasLength(1),
        );
        expect(logs.join('\n'), contains('engine=hermes_relay'));
        expect(logs.join('\n'), isNot(contains('event=chat.open_frame.ok')));
        expect(logs.join('\n'), isNot(contains('PRIVATE')));
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('ready transcript logs one frame receipt across rebuilds', (
    tester,
  ) async {
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: key,
        navigatorObservers: [DiagnosticNavigationObserver('workspace')],
        home: const SizedBox(),
      ),
    );
    late StateSetter rebuild;
    unawaited(
      key.currentState!.push(
        MaterialPageRoute<void>(
          settings: const RouteSettings(name: '/chat/42'),
          builder: (_) => StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              ChatTransitionDiagnostics.messagesReady(
                context,
                engine: 'local',
                messageCount: 20,
              );
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    rebuild(() {});
    await tester.pump();
    expect(
      logs.where((line) => line.contains('event=chat.open_frame.ok')),
      hasLength(1),
    );
    key.currentState!.pop();
    await tester.pumpAndSettle();
    expect(logs.join('\n'), contains('firstMessageCount=20'));
    expect(logs.join('\n'), contains('transitionId='));
    expect(logs.join('\n'), contains('phase=first_frame'));
    expect(logs.join('\n'), contains('phase=revealed'));
    expect(logs.join('\n'), isNot(contains('event=chat.open_frame.cancelled')));
    await tester.pumpWidget(const SizedBox());
  });
}

class _MountedChat extends StatefulWidget {
  const _MountedChat({required this.onMount});
  final VoidCallback onMount;
  @override
  State<_MountedChat> createState() => _MountedChatState();
}

class _MountedChatState extends State<_MountedChat> {
  @override
  void initState() {
    super.initState();
    widget.onMount();
  }

  @override
  Widget build(BuildContext context) {
    ChatTransitionDiagnostics.messagesReady(
      context,
      engine: 'local',
      messageCount: 3,
    );
    return const Text('saved transcript');
  }
}
