// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show ProviderScope;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show MessageRole, MessageStatus;
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/features/byoc/data/agent_setup_policy.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart'
    show chatNowProvider;
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/api_key_required_sheet.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_page_head.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/widgets/unbound_logo.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/list_stagger.dart';
import 'package:unboundchat/shared/widgets/open_rail/animated_ub_logo.dart';
import 'package:unboundchat/shared/providers/easter_eggs_provider.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

import '../../helpers/deployment_fixtures.dart';
import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_app.dart';
import '../../helpers/real_icon_model.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void testConversationsWidgets(
  String description,
  WidgetTesterCallback callback,
) {
  testWidgets(description, (tester) async {
    try {
      await callback(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    }
  });
}

void main() {
  group('ConversationsListScreen', () {
    late AppDatabase db;
    late List<Override> overrides;
    late SilentErrorLogCapture logs;

    setUp(() async {
      await initTestPreferences();
      // The real agent catalog now reads protected storage before BYOK admission.
      FlutterSecureStorage.setMockInitialValues({});
      logs = SilentErrorLogCapture()..install();
      final result = createTestOverrides();
      overrides = result.overrides;
      db = result.db;
    });

    tearDown(() async {
      logs.clear();
      await db.close();
    });

    testConversationsWidgets(
      'Hermes row keeps its compact title and one-line plain preview',
      (tester) async {
        await warmRealIconModel();
        final repository = DriftHermesMessengerRepository(db);
        final binding = await repository.bindChannel(
          gatewayId: 'preview-gateway',
          localDeviceId: 'preview-device',
          channelId: 'preview-channel',
          displayName: 'Hermes news',
        );
        await repository.queueText(
          conversationId: binding.conversationId,
          text: '**Latest** Hermes news',
        );
        final conversation = await (db.select(
          db.conversations,
        )..where((row) => row.id.equals(binding.conversationId))).getSingle();
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              ...streamOverrides(conversations: [conversation]),
            ],
            child: const ConversationsListScreen(),
          ),
        );
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        final preview = find.text('Latest Hermes news');
        expect(preview, findsOneWidget);
        final previewText = tester.widget<Text>(preview);
        expect(previewText.maxLines, 1);
        expect(previewText.overflow, TextOverflow.ellipsis);
        expect(find.text('Hermes news'), findsOneWidget);
        expect(find.text('**Latest** Hermes news'), findsNothing);
      },
    );

    Widget buildSubject({
      List<Conversation> conversations = const [],
      bool? effectivePro,
      Locale locale = const Locale('en'),
      Future<bool> Function()? canSend,
      bool? agentSetupOffered,
      List<ChatAgentEngine>? agents,
      GoRouter? router,
      bool bouncing = false,
      DateTime? now,
      List<Project> projects = const [],
    }) {
      Widget child = const ConversationsListScreen();
      if (bouncing) {
        child = ScrollConfiguration(
          behavior: const ScrollBehavior().copyWith(
            physics: const BouncingScrollPhysics(
              parent: AlwaysScrollableScrollPhysics(),
            ),
          ),
          child: child,
        );
      }
      final childOverrides = <Override>[
        if (effectivePro != null)
          effectiveProProvider.overrideWithValue(effectivePro),
        if (canSend != null)
          canSendMessagesProvider.overrideWith((_) => canSend()),
      ];
      if (childOverrides.isNotEmpty) {
        child = ProviderScope(overrides: childOverrides, child: child);
      }
      // The screen opens a new chat through the router; this records it.
      if (router != null) {
        child = InheritedGoRouter(goRouter: router, child: child);
      }
      return createTestApp(
        overrides: <Override>[
          isAppLockedProvider.overrideWithValue(false),
          if (now != null) chatNowProvider.overrideWithValue(now),
          // Root scope: pushed routes such as Agents read the same policy.
          if (agentSetupOffered != null)
            agentSetupOfferedProvider.overrideWithValue(agentSetupOffered),
          if (agents != null)
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(ChatEngineCatalog(agents: agents)),
            ),
          ...overrides,
          ...streamOverrides(
            // The redesigned screen filters from the full conversation list
            // (conversationsProvider), not the folder-less subset.
            conversations: conversations,
            conversationsWithoutFolder: conversations,
            projects: projects,
          ),
        ],
        locale: locale,
        child: child,
      );
    }

    /// Pump enough frames for Stream.value() to propagate through
    /// Riverpod's rebuild cycle without hanging on animations.
    Future<void> pumpFrames(WidgetTester tester) async {
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    testConversationsWidgets('shows empty state when no conversations', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);

      expect(find.byIcon(AppIcons.chatBubbleOutline), findsOneWidget);
    });

    testConversationsWidgets(
      'top touch overscroll finds the pull egg at 110px',
      (tester) async {
        await tester.pumpWidget(buildSubject());
        await pumpFrames(tester);
        final scrollContext = tester.element(find.byType(CustomScrollView));
        final metrics = tester
            .state<ScrollableState>(
              find.descendant(
                of: find.byType(CustomScrollView),
                matching: find.byType(Scrollable),
              ),
            )
            .position;
        final container = ProviderScope.containerOf(scrollContext);
        OverscrollNotification(
          metrics: metrics,
          context: scrollContext,
          overscroll: -60,
        ).dispatch(scrollContext);
        expect(container.read(easterEggsProvider), isNot(contains(EggId.pull)));
        OverscrollNotification(
          metrics: metrics,
          context: scrollContext,
          overscroll: -50,
        ).dispatch(scrollContext);
        expect(container.read(easterEggsProvider), contains(EggId.pull));
      },
    );

    testConversationsWidgets(
      'pull opens a gap above the list and springs back',
      (tester) async {
        await tester.pumpWidget(buildSubject());
        await pumpFrames(tester);
        final scrollContext = tester.element(find.byType(CustomScrollView));
        final metrics = tester
            .state<ScrollableState>(
              find.descendant(
                of: find.byType(CustomScrollView),
                matching: find.byType(Scrollable),
              ),
            )
            .position;
        final gap = find.byKey(const ValueKey('conversation-pull-gap'));
        double gapHeight() => tester.getSize(gap).height;
        double logoSize() => tester
            .widget<AnimatedUbLogo>(
              find.descendant(of: gap, matching: find.byType(AnimatedUbLogo)),
            )
            .dimension;

        expect(gapHeight(), 0);
        OverscrollNotification(
          metrics: metrics,
          context: scrollContext,
          overscroll: -60,
        ).dispatch(scrollContext);
        await tester.pump();
        expect(gapHeight(), 30);
        expect(logoSize(), 24);
        OverscrollNotification(
          metrics: metrics,
          context: scrollContext,
          overscroll: -60,
        ).dispatch(scrollContext);
        await tester.pump();
        expect(gapHeight(), 60);
        expect(logoSize(), 40);
        ScrollEndNotification(
          metrics: metrics,
          context: scrollContext,
        ).dispatch(scrollContext);
        await tester.pump();
        expect(gapHeight(), greaterThan(0));
        await tester.pump(const Duration(milliseconds: 320));
        expect(gapHeight(), 0);
      },
    );

    testConversationsWidgets(
      'upward wheel pull finds the egg only at the top',
      (tester) async {
        await tester.pumpWidget(buildSubject());
        await pumpFrames(tester);
        final scroll = find.byType(CustomScrollView);
        final container = ProviderScope.containerOf(tester.element(scroll));
        tester.binding.handlePointerEvent(
          PointerScrollEvent(
            position: tester.getCenter(scroll),
            scrollDelta: const Offset(0, -901),
          ),
        );
        await tester.pump();
        expect(container.read(easterEggsProvider), contains(EggId.pull));
      },
    );

    testConversationsWidgets('bouncing scroll discovers the touch pull egg', (
      tester,
    ) async {
      await tester.pumpWidget(buildSubject(bouncing: true));
      await pumpFrames(tester);
      final scroll = find.byType(CustomScrollView);
      final container = ProviderScope.containerOf(tester.element(scroll));
      await tester.drag(scroll, const Offset(0, 300));
      await tester.pump();
      expect(container.read(easterEggsProvider), contains(EggId.pull));
    });

    testConversationsWidgets(
      'wheel pull below list top does not discover the egg',
      (tester) async {
        final conversations = <Conversation>[];
        for (var i = 0; i < 30; i++) {
          conversations.add(
            await insertTestConversation(db, title: 'Conversation $i'),
          );
        }
        await tester.pumpWidget(buildSubject(conversations: conversations));
        await pumpFrames(tester);
        final scroll = find.byType(CustomScrollView);
        final container = ProviderScope.containerOf(tester.element(scroll));
        await tester.drag(scroll, const Offset(0, -500));
        await tester.pumpAndSettle();
        tester.binding.handlePointerEvent(
          PointerScrollEvent(
            position: tester.getCenter(scroll),
            scrollDelta: const Offset(0, -901),
          ),
        );
        await tester.pump();
        expect(container.read(easterEggsProvider), isNot(contains(EggId.pull)));
      },
    );

    testConversationsWidgets('displays conversations from database', (
      tester,
    ) async {
      final conv1 = await insertTestConversation(db, title: 'Hello World');
      final conv2 = await insertTestConversation(db, title: 'Flutter Chat');

      await tester.pumpWidget(buildSubject(conversations: [conv2, conv1]));
      await pumpFrames(tester);

      expect(find.text('Hello World'), findsOneWidget);
      expect(find.text('Flutter Chat'), findsOneWidget);
    });

    testConversationsWidgets(
      'first reveal ends before later phone rows scroll into view',
      (tester) async {
        FirstViewOnce.clearForTesting();
        final conversations = [
          for (var i = 0; i < 60; i++)
            buildTestConversation(id: i + 1, title: 'Phone row $i'),
        ];
        await tester.pumpWidget(buildSubject(conversations: conversations));
        await pumpFrames(tester);
        expect(
          tester
              .widget<StaggeredReveal>(find.byType(StaggeredReveal).first)
              .enabled,
          isTrue,
        );
        await tester.pump(const Duration(seconds: 2));
        await tester.drag(find.byType(Scrollable).last, const Offset(0, -1500));
        await tester.pump();
        final reveals = find.byType(StaggeredReveal);
        expect(
          tester.widgetList<StaggeredReveal>(reveals).every((r) => !r.enabled),
          isTrue,
        );
        expect(
          tester
              .widgetList<Opacity>(
                find.descendant(of: reveals, matching: find.byType(Opacity)),
              )
              .every((opacity) => opacity.opacity == 1),
          isTrue,
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(buildSubject(conversations: conversations));
        await pumpFrames(tester);
        expect(
          tester
              .widget<StaggeredReveal>(find.byType(StaggeredReveal).first)
              .enabled,
          isFalse,
        );
      },
    );

    testConversationsWidgets(
      'reduced motion shows rows and logo at rest immediately',
      (tester) async {
        FirstViewOnce.clearForTesting();
        AnimatedUbLogo.debugResetIntroductions();
        final conversation = buildTestConversation(title: 'Visible now');
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              isAppLockedProvider.overrideWithValue(false),
              ...streamOverrides(conversations: [conversation]),
            ],
            child: const MediaQuery(
              data: MediaQueryData(disableAnimations: true),
              child: ConversationsListScreen(),
            ),
          ),
        );
        await tester.pump();
        final reveals = find.byType(StaggeredReveal);
        expect(tester.widget<StaggeredReveal>(reveals).enabled, isTrue);
        expect(
          tester
              .widget<Opacity>(
                find.descendant(of: reveals, matching: find.byType(Opacity)),
              )
              .opacity,
          1,
        );
        expect(find.byType(AnimatedUbLogo), findsOneWidget);
        expect(tester.binding.transientCallbackCount, 0);
        final scrollContext = tester.element(find.byType(CustomScrollView));
        final metrics = tester
            .state<ScrollableState>(
              find.descendant(
                of: find.byType(CustomScrollView),
                matching: find.byType(Scrollable),
              ),
            )
            .position;
        OverscrollNotification(
          metrics: metrics,
          context: scrollContext,
          overscroll: -110,
        ).dispatch(scrollContext);
        await tester.pump();
        expect(
          tester
              .getSize(find.byKey(const ValueKey('conversation-pull-gap')))
              .height,
          0,
        );
        expect(
          ProviderScope.containerOf(scrollContext).read(easterEggsProvider),
          contains(EggId.pull),
        );
      },
    );

    testConversationsWidgets('+ New chat button is visible', (tester) async {
      await tester.pumpWidget(buildSubject());
      await pumpFrames(tester);

      // The drawer-style page replaces the FAB with an in-page Interactive
      // pill. We verify by finding the localized "New Chat" label.
      expect(find.text('New Chat'), findsOneWidget);
    });

    testConversationsWidgets('failed can-send check shows the API-key sheet', (
      tester,
    ) async {
      await tester.pumpWidget(
        buildSubject(
          canSend: () => Future<bool>.error(StateError('check failed')),
        ),
      );
      await pumpFrames(tester);

      await tester.tap(find.text('New Chat'));
      await tester.pumpAndSettle();

      expect(find.byType(ApiKeyRequiredSheet), findsOneWidget);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=chat.new_chat_admission.degraded'),
            contains('timedOut=false'),
            contains('errorType=StateError'),
          ),
        ),
      );
    });

    testConversationsWidgets(
      'hanging can-send check times out into the API-key sheet',
      (tester) async {
        final never = Completer<bool>();
        await tester.pumpWidget(buildSubject(canSend: () => never.future));
        await pumpFrames(tester);

        await tester.tap(find.text('New Chat'));
        await tester.pump();
        expect(find.byType(ApiKeyRequiredSheet), findsNothing);

        await tester.pump(const Duration(seconds: 8));
        await tester.pumpAndSettle();

        expect(find.byType(ApiKeyRequiredSheet), findsOneWidget);
        final timeoutLines = logs.lines.where(
          (line) =>
              line.contains('event=performance.bounded_operation.timed_out'),
        );
        expect(timeoutLines, hasLength(1));
        expect(
          timeoutLines.single,
          allOf(
            contains('WARNING'),
            contains('boundedEvent=chat_new_chat_admission_degraded'),
            contains('reason=deadline_exceeded'),
            contains('errorCode=operation_timed_out'),
            contains('timedOut=true'),
            contains('errorType=TimeoutException'),
          ),
        );
        expect(
          logs.lines.where(
            (line) => line.contains('event=chat.new_chat_admission.degraded'),
          ),
          isEmpty,
        );
      },
    );

    testConversationsWidgets(
      'Apple New Chat without a saved agent opens Agents, not the key sheet',
      (tester) async {
        await tester.pumpWidget(
          buildSubject(agentSetupOffered: false, canSend: () async => false),
        );
        await pumpFrames(tester);

        await tester.tap(find.text('New Chat'));
        await pumpFrames(tester);
        await pumpFrames(tester);

        expect(find.byType(HermesManagementScreen), findsOneWidget);
        expect(find.byType(ApiKeyRequiredSheet), findsNothing);
      },
    );

    testConversationsWidgets(
      'Apple New Chat with a usable key but no saved agent opens Agents',
      (tester) async {
        await tester.pumpWidget(
          buildSubject(agentSetupOffered: false, canSend: () async => true),
        );
        await pumpFrames(tester);

        await tester.tap(find.text('New Chat'));
        await pumpFrames(tester);
        await pumpFrames(tester);

        expect(find.byType(HermesManagementScreen), findsOneWidget);
        expect(find.byType(ApiKeyRequiredSheet), findsNothing);
      },
    );

    testConversationsWidgets(
      'Apple New Chat with a saved agent opens a new chat directly',
      (tester) async {
        final router = GoRouter(
          routes: [
            for (final path in [HomeRoute.path, NewChatRoute.path])
              GoRoute(path: path, builder: (_, _) => const SizedBox.shrink()),
          ],
        );
        addTearDown(router.dispose);
        await tester.pumpWidget(
          buildSubject(
            agentSetupOffered: false,
            canSend: () async => false,
            router: router,
            agents: const [
              ChatAgentEngine(
                engine: HermesEngine(gatewayId: 'saved-gateway'),
                label: 'Saved agent',
                availability: ConversationListAvailability.available,
                canCreateDraft: true,
              ),
            ],
          ),
        );
        await pumpFrames(tester);

        await tester.tap(find.text('New Chat'));
        await pumpFrames(tester);
        await pumpFrames(tester);

        expect(find.byType(HermesManagementScreen), findsNothing);
        expect(find.byType(ApiKeyRequiredSheet), findsNothing);
        expect(
          router.routeInformationProvider.value.uri.path,
          NewChatRoute.path,
        );
      },
    );

    testConversationsWidgets(
      'non-Apple New Chat without a key or agent keeps the API-key sheet',
      (tester) async {
        await tester.pumpWidget(
          buildSubject(agentSetupOffered: true, canSend: () async => false),
        );
        await pumpFrames(tester);

        await tester.tap(find.text('New Chat'));
        await tester.pumpAndSettle();

        expect(find.byType(ApiKeyRequiredSheet), findsOneWidget);
        expect(find.byType(HermesManagementScreen), findsNothing);
      },
    );

    testConversationsWidgets(
      'header uses one Open SVG as the rightmost LTR element',
      (tester) async {
        await tester.pumpWidget(buildSubject(effectivePro: true));
        await pumpFrames(tester);

        expect(find.byType(UnboundLogo), findsOneWidget);
        expect(find.byType(SvgPicture), findsOneWidget);
        expect(find.byType(Image), findsNothing);
        expect(find.text('PRO'), findsOneWidget);

        final titleX = tester.getCenter(find.text('UnboundChat')).dx;
        final tierX = tester.getCenter(find.text('PRO')).dx;
        final logoX = tester.getCenter(find.byType(UnboundLogo)).dx;
        expect(titleX, lessThan(tierX));
        expect(tierX, lessThan(logoX));
      },
    );

    testConversationsWidgets(
      'header preserves FREE tier and mirrors normally in RTL',
      (tester) async {
        await tester.pumpWidget(
          buildSubject(effectivePro: false, locale: const Locale('ar')),
        );
        await pumpFrames(tester);

        final free = lookupAppLocalizations(const Locale('ar')).tierPillFree;
        expect(find.text(free), findsOneWidget);
        final logoX = tester.getCenter(find.byType(UnboundLogo)).dx;
        final tierX = tester.getCenter(find.text(free)).dx;
        expect(logoX, lessThan(tierX));
      },
    );

    for (final (flavor, configured, foss) in [
      ('local BYOK', false, false),
      ('FOSS', true, true),
    ]) {
      for (final pro in [false, true]) {
        testConversationsWidgets(
          '$flavor header hides paid tier copy with effectivePro=$pro',
          (tester) async {
            BackendBuildProfile.debugSelectedOverride = configured
                ? DeploymentFixtures.production
                : BackendBuildProfile.unconfigured;
            AppConfig.debugFossOverride = foss;
            addTearDown(() => AppConfig.debugFossOverride = null);
            await tester.pumpWidget(buildSubject(effectivePro: pro));
            await pumpFrames(tester);

            expect(find.text('PRO'), findsNothing);
            expect(find.text('FREE'), findsNothing);
            expect(find.byType(UnboundLogo), findsOneWidget);
            expect(find.byType(SvgPicture), findsOneWidget);
            final titleX = tester.getCenter(find.text('UnboundChat')).dx;
            final logoX = tester.getCenter(find.byType(UnboundLogo)).dx;
            expect(titleX, lessThan(logoX));
          },
        );
      }
    }

    testConversationsWidgets(
      'header remains laid out at narrow width with large text',
      (tester) async {
        tester.view.physicalSize = const Size(320, 720);
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: const TextScaler.linear(2)),
                child: const Scaffold(body: ConversationsPageHead()),
              ),
            ),
          ),
        );
        await pumpFrames(tester);

        expect(find.byType(UnboundLogo), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testConversationsWidgets('bookmarked conversations show bookmark icon', (
      tester,
    ) async {
      final conv = await insertTestConversation(
        db,
        title: 'Bookmarked Chat',
        isBookmarked: true,
      );

      await tester.pumpWidget(buildSubject(conversations: [conv]));
      await pumpFrames(tester);

      expect(find.text('Bookmarked Chat'), findsOneWidget);
      // Bookmarked conversations show a star icon
      // (may appear in both section header and list item)
      expect(find.byIcon(AppIcons.starFilled), findsWidgets);
    });

    testConversationsWidgets(
      'conversation with mapped emoji renders the Phosphor tile',
      (tester) async {
        // 🚀 is in the legacy emoji map → rocket / violet. The redesign
        // renders that as a tinted tile with a Phosphor icon, not the
        // literal emoji glyph.
        final conv = await insertTestConversation(
          db,
          title: 'Emoji Chat',
          emoji: '🚀',
        );

        await tester.pumpWidget(buildSubject(conversations: [conv]));
        await pumpFrames(tester);

        expect(find.text('Emoji Chat'), findsOneWidget);
        // No literal emoji in the rendered tree.
        expect(find.text('🚀'), findsNothing);
      },
    );

    testConversationsWidgets(
      'conversation with unmapped emoji keeps the emoji as text',
      (tester) async {
        // Cheese isn't in the curated map → falls through to the literal
        // emoji rendered on the navy tile.
        final conv = await insertTestConversation(
          db,
          title: 'Crackers',
          emoji: '🥨', // pretzel — not in the map
        );

        await tester.pumpWidget(buildSubject(conversations: [conv]));
        await pumpFrames(tester);

        expect(find.text('🥨'), findsOneWidget);
      },
    );

    testConversationsWidgets('multiple conversations display in order', (
      tester,
    ) async {
      final old = await insertTestConversation(db, title: 'Older Thread');
      final newer = await insertTestConversation(db, title: 'Newer Thread');

      await tester.pumpWidget(buildSubject(conversations: [newer, old]));
      await pumpFrames(tester);

      final oldY = tester.getTopLeft(find.text('Older Thread')).dy;
      final newY = tester.getTopLeft(find.text('Newer Thread')).dy;

      expect(newY, lessThan(oldY));
    });

    testConversationsWidgets(
      'all-chats tab keeps the repository order, not updatedAt',
      (tester) async {
        // The repository orders by last message and does not lift bookmarks.
        // A bookmarked chat renamed later has the newer `updatedAt`, which
        // must not move it above a chat with a newer message (phone check
        // 4.2).
        final active = await insertTestConversation(
          db,
          title: 'Newer Message',
          updatedAt: DateTime(2025, 1, 1, 10),
        );
        final renamed = await insertTestConversation(
          db,
          title: 'Renamed Bookmark',
          isBookmarked: true,
          updatedAt: DateTime(2025, 6, 1, 10),
        );

        await tester.pumpWidget(buildSubject(conversations: [active, renamed]));
        await pumpFrames(tester);

        final activeY = tester.getTopLeft(find.text('Newer Message')).dy;
        final renamedY = tester.getTopLeft(find.text('Renamed Bookmark')).dy;
        expect(activeY, lessThan(renamedY));
      },
    );

    testConversationsWidgets(
      'a project filter pins favorites like the project Chats tab',
      (tester) async {
        // Phone check 1.5.158, 1.6: the home filter for a project kept the
        // last-message order but did not pin favorites, unlike the tab.
        tester.view.physicalSize = const Size(800, 1600);
        tester.view.devicePixelRatio = 1;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final project = await insertTestProject(db, name: 'Health');
        Future<Conversation> projectChat(
          String title, {
          bool isBookmarked = false,
        }) async => (await insertTestConversation(
          db,
          title: title,
          isBookmarked: isBookmarked,
        )).copyWith(projectId: Value(project.id));
        // Repository order: last message, newest first.
        final conversations = [
          await projectChat('Newest Plain'),
          await projectChat('Newer Favorite', isBookmarked: true),
          await projectChat('Older Plain'),
          await insertTestConversation(db, title: 'Unfiled Plain'),
          await projectChat('Oldest Favorite', isBookmarked: true),
        ];

        await tester.pumpWidget(
          buildSubject(conversations: conversations, projects: [project]),
        );
        await pumpFrames(tester);
        List<String> rowOrder(List<String> titles) {
          final present = titles
              .where((title) => find.text(title).evaluate().isNotEmpty)
              .toList();
          return present..sort(
            (a, b) => tester
                .getTopLeft(find.text(a))
                .dy
                .compareTo(tester.getTopLeft(find.text(b)).dy),
          );
        }

        const titles = [
          'Newest Plain',
          'Newer Favorite',
          'Older Plain',
          'Unfiled Plain',
          'Oldest Favorite',
        ];
        expect(rowOrder(titles), titles, reason: 'All chats does not pin');

        await tester.tap(find.text('Health'));
        await pumpFrames(tester);
        expect(rowOrder(titles), [
          'Newer Favorite',
          'Oldest Favorite',
          'Newest Plain',
          'Older Plain',
        ]);

        await tester.tap(find.text('All chats'));
        await pumpFrames(tester);
        expect(rowOrder(titles), titles, reason: 'All chats is unchanged');
      },
    );

    testConversationsWidgets('a row shows its last message time', (
      tester,
    ) async {
      final conversation = await insertTestConversation(db, title: 'Zadar');
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conversation.id,
              content: 'Forecast',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              createdAt: Value(DateTime(2026, 10, 1, 9, 5)),
            ),
          );
      // A later rename moves only `updatedAt`.
      await ConversationRepositoryImpl(db).updateTitle(conversation.id, 'Q4');
      final renamed = await (db.select(
        db.conversations,
      )..where((row) => row.id.equals(conversation.id))).getSingle();

      await tester.pumpWidget(
        buildSubject(conversations: [renamed], now: DateTime(2026, 10, 1, 12)),
      );
      await pumpFrames(tester);

      expect(find.text('Q4'), findsOneWidget);
      expect(find.text('09:05'), findsOneWidget);
    });

    // Note: the previous "popup menu shows actions" test was tied to the
    // more-vert button on each row. The redesign drops that button — actions
    // are accessed via long-press (mobile) or right-click (desktop), both
    // routed through _showConversationContextMenu. The gesture handlers are
    // platform-gated (`PlatformUI.isMobile` / `PlatformUI.isDesktop`) which
    // makes them awkward to drive deterministically from a unit-test
    // environment. The menu items themselves are exercised by the action
    // dialogs (rename / move / delete confirmation) that already have
    // coverage; that's enough for now.
  });
}
