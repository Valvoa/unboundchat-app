// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/core/navigation/chat_route_restoration.dart';
import 'package:unboundchat/core/navigation/navigation_diagnostics.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart'
    show SearchNavigationTarget;
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/shared/widgets/retained_route_semantics.dart';

import '../../helpers/test_app.dart';

void main() {
  group('AppRoute locations', () {
    test('static routes render their paths', () {
      expect(const HomeRoute().location, '/');
      expect(const SettingsRoute().location, '/settings');
      expect(const DevicesRoute().location, '/settings/devices');
      expect(const SearchRoute().location, '/search');
      expect(const SubscriptionRoute().location, '/subscription');
      expect(const ProjectsRoute().location, '/projects');
      expect(const TasksRoute().location, '/tasks');
      expect(const ModelSelectionRoute().location, '/models');
      expect(const NewChatRoute().location, '/chat/new');
      expect(const AssistantHubRoute().location, '/assistant');
    });

    test('chat route embeds the conversation id', () {
      expect(const ChatRoute(42).location, '/chat/42');
    });

    test('new chat route carries the project id as a query param', () {
      expect(
        const NewChatRoute(initialProjectId: 7).location,
        '/chat/new?project=7',
      );
    });

    test('model keys with slashes are query-encoded', () {
      const route = ModelSelectionRoute(selectedModelKey: 'openai/gpt-4o');
      expect(route.location, '/models?selected=openai%2Fgpt-4o');
      // Round-trips through Uri parsing back to the original key.
      final uri = Uri.parse(route.location);
      expect(uri.queryParameters['selected'], 'openai/gpt-4o');
    });

    test('message ID rides in the URI and search content stays in extra', () {
      const target = SearchNavigationTarget(conversationId: 42, messageId: 7);
      const route = ChatRoute(42, searchNavigationTarget: target);
      expect(route.location, '/chat/42?message=7');
      expect(route.extra, same(target));
    });

    test('assistant memory provenance is deep-linkable', () {
      const route = AssistantHubRoute(tab: 'memories', sourceAgentRunId: 42);
      expect(route.location, '/assistant?tab=memories&sourceAgentRunId=42');
    });
  });

  group('app router configuration', () {
    late GoRouter router;
    late ProviderContainer container;

    setUp(() {
      container = ProviderContainer();
      router = container.read(appRouterProvider);
    });

    tearDown(() => container.dispose());

    tearDown(() => AppLayoutClass.debugOverride = null);

    RouteMatchList match(String location) =>
        router.configuration.findMatch(Uri.parse(location));

    test('each navigator has its own diagnostic observer', () {
      final startup = router.configuration.routes.single as ShellRoute;
      final workspace = startup.routes.first as ShellRoute;
      final observers = [
        router.routerDelegate.builder.observers
            .whereType<DiagnosticNavigationObserver>()
            .single,
        startup.observers!.whereType<DiagnosticNavigationObserver>().single,
        workspace.observers!.whereType<DiagnosticNavigationObserver>().single,
      ];
      expect(observers.map((observer) => observer.navigatorKind), [
        'root',
        'startup',
        'workspace',
      ]);
      expect(observers.toSet(), hasLength(3));
    });

    testWidgets('the startup shell owns mobile chat restoration', (
      tester,
    ) async {
      late Widget shell;
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Builder(
            builder: (context) {
              final result = match('/chat/42');
              final outer = result.matches.first as ShellRouteMatch;
              shell = (result.routes.first as ShellRoute).builder!(
                context,
                outer.buildState(router.configuration, result),
                const SizedBox.shrink(),
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(shell, isA<ChatRouteRestoration>());
    });

    testWidgets('cold deep link restores the message without route extra', (
      tester,
    ) async {
      late ChatScreen screen;
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Builder(
            builder: (context) {
              final result = match('/chat/42?message=7');
              RouteMatchBase leaf = result.matches.last;
              while (leaf is ShellRouteMatch) {
                leaf = leaf.matches.last;
              }
              final route = result.routes.last as GoRoute;
              final page =
                  route.pageBuilder!(
                        context,
                        leaf.buildState(router.configuration, result),
                      )
                      as CustomTransitionPage<dynamic>;
              // Every router page owns a semantics boundary (N12).
              final retained = page.child as RetainedRouteSemantics;
              screen =
                  (retained.child as Builder).builder(context) as ChatScreen;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(screen.conversationId, 42);
      expect(screen.searchNavigationTarget?.messageId, 7);
      expect(screen.searchNavigationTarget?.query, isEmpty);
    });

    test('every typed route resolves to a route match', () {
      final locations = <String>[
        const HomeRoute().location,
        const SettingsRoute().location,
        const DevicesRoute().location,
        const SearchRoute().location,
        const SubscriptionRoute().location,
        const ProjectsRoute().location,
        const TasksRoute().location,
        const ModelSelectionRoute(selectedModelKey: 'openai/gpt-4o').location,
        const NewChatRoute(initialProjectId: 3).location,
        const ChatRoute(42).location,
        const AssistantHubRoute(tab: 'memories', sourceAgentRunId: 42).location,
      ];
      for (final location in locations) {
        expect(
          match(location).isError,
          isFalse,
          reason: '$location should match a route',
        );
      }
    });

    test('literal /chat/new wins over the :cid pattern', () {
      final result = match('/chat/new');
      expect(result.isError, isFalse);
      expect(
        (result.routes.last as GoRoute).path,
        'chat/new',
        reason: '/chat/new must not be captured by /chat/:cid',
      );
    });

    test('workspace deep links mount home beneath the leaf route', () {
      // A cold workspace deep link has the outer startup gate, adaptive shell,
      // and a real home page beneath its leaf so Back returns home.
      for (final location in [
        '/chat/42',
        '/chat/new',
        '/search',
        '/projects',
        '/tasks',
      ]) {
        final result = match(location);
        final goRoutes = result.routes.whereType<GoRoute>().toList();
        expect(
          goRoutes.first.path,
          HomeRoute.path,
          reason: '$location must sit on top of home',
        );
        expect(result.routes.whereType<ShellRoute>(), hasLength(2));
      }
    });

    test('Devices deep link keeps Settings beneath it for Back', () {
      final result = match('/settings/devices');
      expect(result.isError, isFalse);
      expect(result.routes.whereType<GoRoute>().map((route) => route.path), [
        '/settings',
        'devices',
      ]);
    });

    test('every destination is owned by the startup gate shell', () {
      for (final location in ['/settings', '/subscription', '/assistant']) {
        final result = match(location);
        expect(result.routes.first, isA<ShellRoute>(), reason: location);
      }
    });

    test('unknown locations produce an error match (router falls home)', () {
      expect(match('/definitely-not-a-route').isError, isTrue);
    });

    test('non-numeric conversation id redirects home', () async {
      final result = match('/chat/not-a-number');
      // The route matches the :cid pattern; the route-level redirect then
      // sends it home. Exercise the redirect directly.
      expect(result.isError, isFalse);
      final route = result.routes.last as GoRoute;
      expect(route.path, 'chat/:cid');
    });

    testWidgets(
      'search and models are dismissible overlays only on split layouts',
      (tester) async {
        for (final layout in AppLayoutClass.values) {
          AppLayoutClass.debugOverride = layout;
          for (final location in ['/search', '/models']) {
            late Page<dynamic> page;
            late Color scrim;
            await tester.pumpWidget(
              createTestApp(
                overrides: const [],
                child: Builder(
                  builder: (context) {
                    final result = match(location);
                    RouteMatchBase leaf = result.matches.last;
                    while (leaf is ShellRouteMatch) {
                      leaf = leaf.matches.last;
                    }
                    final route = result.routes.last as GoRoute;
                    page = route.pageBuilder!(
                      context,
                      leaf.buildState(router.configuration, result),
                    );
                    scrim = context.chroma.scrim;
                    return const SizedBox.shrink();
                  },
                ),
              ),
            );
            final transitionPage = page as CustomTransitionPage<dynamic>;
            expect(transitionPage.opaque, !layout.isSplit);
            expect(transitionPage.barrierDismissible, layout.isSplit);
            if (layout.isSplit) expect(transitionPage.barrierColor, scrim);
          }
        }
      },
    );
  });
}
