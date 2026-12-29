// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/test_models.dart';

void main() {
  setUp(() {
    AppMotionFx.debugAmbientLoopsEnabled = false;
    AppLayoutClass.debugOverride = AppLayoutClass.phone;
  });
  tearDown(() {
    AppMotionFx.debugAmbientLoopsEnabled = true;
    AppLayoutClass.debugOverride = null;
  });

  for (final scenario in [
    (
      onboarding: true,
      rebuild: false,
      delayed: false,
      elsewhere: false,
      firstFrame: false,
      covered: false,
    ),
    (
      onboarding: true,
      rebuild: false,
      delayed: false,
      elsewhere: false,
      firstFrame: true,
      covered: false,
    ),
    (
      onboarding: true,
      rebuild: true,
      delayed: true,
      elsewhere: false,
      firstFrame: false,
      covered: false,
    ),
    (
      onboarding: true,
      rebuild: false,
      delayed: true,
      elsewhere: true,
      firstFrame: false,
      covered: false,
    ),
    (
      onboarding: false,
      rebuild: false,
      delayed: false,
      elsewhere: false,
      firstFrame: false,
      covered: false,
    ),
    (
      onboarding: true,
      rebuild: true,
      delayed: false,
      elsewhere: false,
      firstFrame: false,
      covered: false,
    ),
    (
      onboarding: true,
      rebuild: false,
      delayed: true,
      elsewhere: false,
      firstFrame: false,
      covered: true,
    ),
  ]) {
    final (:onboarding, :rebuild, :delayed, :elsewhere, :firstFrame, :covered) =
        scenario;
    testWidgets(
      covered
          ? 'leaving a pending handoff does not focus the composer on return'
          : firstFrame
          ? 'model resolving on the opening frame focuses the composer once'
          : elsewhere
          ? 'pending onboarding focus yields to another control'
          : delayed
          ? 'fresh install focuses once when its model resolves later'
          : rebuild
          ? 'rebuilding the new chat does not re-focus the composer'
          : onboarding
          ? 'free Start chatting completes onboarding and focuses the composer'
          : 'ordinary /chat/new entry does not focus the composer',
      (tester) async {
        await initTestPreferences(values: {'app_locale': 'en'});
        final (:overrides, :db) = createTestOverrides(
          onboardingCompleted: !onboarding,
          models: [testModelGpt4o],
        );
        addTearDown(db.close);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final otherFocus = FocusNode();
        addTearDown(otherFocus.dispose);
        var completed = false;
        var focusCount = 0;
        void recordComposerFocus() {
          final focus = FocusManager.instance.primaryFocus;
          if (focus?.context?.findAncestorWidgetOfExactType<ChatInput>() !=
              null) {
            focusCount++;
          }
        }

        FocusManager.instance.addListener(recordComposerFocus);
        addTearDown(
          () => FocusManager.instance.removeListener(recordComposerFocus),
        );
        final configuration = ProviderContainer();
        final production = configuration.read(appRouterProvider);
        final startup = production.configuration.routes.single as ShellRoute;
        final workspace = startup.routes.whereType<ShellRoute>().single;
        final home = workspace.routes.whereType<GoRoute>().singleWhere(
          (route) => route.path == HomeRoute.path,
        );
        final newChat = home.routes.whereType<GoRoute>().singleWhere(
          (route) => route.path == 'chat/new',
        );
        final router = GoRouter(
          initialLocation: onboarding ? '/' : NewChatRoute.path,
          routes: [
            GoRoute(
              path: '/',
              builder: (_, _) => OnboardingScreen(
                initialPage: 1,
                debugServerFreeTierEnabled: true,
                onComplete: () => completed = true,
              ),
            ),
            GoRoute(path: NewChatRoute.path, pageBuilder: newChat.pageBuilder),
            GoRoute(
              path: '/other',
              builder: (_, _) => const Scaffold(body: Text('Other route')),
            ),
          ],
        );
        addTearDown(() {
          router.dispose();
          configuration.dispose();
        });
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              ...overrides,
              ...streamOverrides(),
              selectedModelKeyProvider.overrideWithBuild(
                (_, notifier) =>
                    delayed || firstFrame ? null : testModelGpt4o.uniqueKey,
              ),
              guestAdmissionEnabledProvider.overrideWithValue(true),
              bootAdmissionKeyAvailableProvider.overrideWithValue(
                const AsyncData(true),
              ),
            ],
            child: MaterialApp.router(
              routerConfig: router,
              theme: AppTheme.light,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(disableAnimations: true),
                child: Material(
                  child: Column(
                    children: [
                      if (elsewhere)
                        TextButton(
                          key: const ValueKey('other field'),
                          focusNode: otherFocus,
                          onPressed: otherFocus.requestFocus,
                          child: const Text('Other control'),
                        ),
                      Expanded(child: child!),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (onboarding) {
          final container = ProviderScope.containerOf(
            tester.element(find.byType(OnboardingScreen)),
          );
          final start = find.widgetWithText(OptionCard, 'Start chatting');
          await tester.ensureVisible(start);
          await tester.tap(start);
          if (firstFrame) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              container.read(selectedModelKeyProvider.notifier).state =
                  testModelGpt4o.uniqueKey;
            });
          }
          await tester.pumpAndSettle();
          expect(completed, isTrue);
          expect(container.read(onboardingNotifierProvider), isTrue);
        }
        expect(
          router.routeInformationProvider.value.uri.path,
          NewChatRoute.path,
        );
        expect(find.byType(ChatInput), findsOneWidget);
        final composer = find.descendant(
          of: find.byType(ChatInput),
          matching: find.byType(EditableText),
        );
        final initialFocus = tester.widget<EditableText>(composer).focusNode;
        if (delayed) {
          expect(
            tester.widget<ChatInput>(find.byType(ChatInput)).enabled,
            isFalse,
          );
          expect(initialFocus.hasFocus, isFalse);
          if (elsewhere) {
            await tester.tap(find.byKey(const ValueKey('other field')));
            await tester.pump();
          }
          final container = ProviderScope.containerOf(
            tester.element(find.byType(ChatInput)),
          );
          final otherRoute = covered ? router.push<void>('/other') : null;
          if (covered) await tester.pumpAndSettle();
          container.read(selectedModelKeyProvider.notifier).state =
              testModelGpt4o.uniqueKey;
          await tester.pumpAndSettle();
          if (covered) {
            router.pop();
            await otherRoute;
            await tester.pumpAndSettle();
          }
        }
        expect(initialFocus.hasFocus, onboarding && !elsewhere && !covered);
        expect(focusCount, onboarding && !elsewhere && !covered ? 1 : 0);
        final handoffLogs = logs.where(
          (line) => line.contains('onboarding_composer_autofocus'),
        );
        if (onboarding) {
          expect(
            handoffLogs.where((line) => line.contains('pending')),
            hasLength(1),
          );
          expect(
            handoffLogs.where(
              (line) => line.contains(
                covered
                    ? 'route_hidden'
                    : elsewhere
                    ? 'focus_elsewhere'
                    : 'focused',
              ),
            ),
            hasLength(1),
          );
        } else {
          expect(handoffLogs, isEmpty);
        }
        if (rebuild) {
          var inputState = tester.state(find.byType(ChatInput));
          final focusNode = tester.widget<EditableText>(composer).focusNode;
          focusNode.unfocus();
          await tester.pumpAndSettle();
          expect(focusNode.hasFocus, isFalse);

          tester.element(find.byType(ChatScreen)).markNeedsBuild();
          await tester.pumpAndSettle();
          expect(tester.state(find.byType(ChatInput)), same(inputState));
          expect(focusNode.hasFocus, isFalse);

          final container = ProviderScope.containerOf(
            tester.element(find.byType(ChatInput)),
          );
          container.read(selectedModelKeyProvider.notifier).state = null;
          await tester.pumpAndSettle();
          container.read(selectedModelKeyProvider.notifier).state =
              testModelGpt4o.uniqueKey;
          await tester.pumpAndSettle();
          expect(focusNode.hasFocus, isFalse);

          addTearDown(tester.view.resetPhysicalSize);
          tester.view.physicalSize = const Size(900, 1200);
          await tester.pumpAndSettle();
          expect(tester.state(find.byType(ChatInput)), same(inputState));
          expect(focusNode.hasFocus, isFalse);

          // Crossing the phone/split layout seam remounts the composer.
          AppLayoutClass.debugOverride = AppLayoutClass.splitTouch;
          tester
              .element(
                find
                    .ancestor(
                      of: find.byType(ChatScreen),
                      matching: find.byType(Builder),
                    )
                    .first,
              )
              .markNeedsBuild();
          await tester.pumpAndSettle();
          final resizedFocus = tester.widget<EditableText>(composer).focusNode;
          expect(resizedFocus.hasFocus, isFalse);
          inputState = tester.state(find.byType(ChatInput));

          final otherRoute = router.push<void>('/other');
          await tester.pumpAndSettle();
          router.pop();
          await otherRoute;
          await tester.pumpAndSettle();
          expect(tester.state(find.byType(ChatInput)), same(inputState));
          expect(resizedFocus.hasFocus, isFalse);
          expect(focusCount, 1);
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );
  }
}
