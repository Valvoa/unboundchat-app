// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_empty_state.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/open_rail/animated_ub_logo.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    AnimatedUbLogo.debugResetIntroductions();
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppLayoutClass.debugOverride = null;
  });

  final scenarios = [
    (
      size: const Size(320, 740),
      layout: AppLayoutClass.phone,
      locale: const Locale('en'),
      seed: AccentPresets.defaultSeed,
    ),
    (
      size: const Size(884, 1104),
      layout: AppLayoutClass.splitTouch,
      locale: const Locale('ar'),
      seed: AccentPresets.all[6].color,
    ),
    (
      size: const Size(1180, 820),
      layout: AppLayoutClass.splitTouch,
      locale: const Locale('hu'),
      seed: AccentPresets.all[5].color,
    ),
    (
      size: const Size(720, 900),
      layout: AppLayoutClass.desktop,
      locale: const Locale('hu'),
      seed: AccentPresets.all[5].color,
    ),
    (
      size: const Size(1280, 800),
      layout: AppLayoutClass.desktop,
      locale: const Locale('ar'),
      seed: AccentPresets.defaultSeed,
    ),
  ];
  for (final scenario in scenarios) {
    for (final brightness in Brightness.values) {
      for (final reduced in [false, true]) {
        testWidgets(
          'model setup ${scenario.layout} ${scenario.locale} $brightness reduced=$reduced',
          (tester) async {
            _viewport(tester, scenario.size);
            PlatformUI.debugIsDesktopOverride =
                scenario.layout == AppLayoutClass.desktop;
            AppLayoutClass.debugOverride = scenario.layout;
            final (:overrides, :db) = createTestOverrides(
              models: [testModelClaude35],
            );
            addTearDown(db.close);
            final semantics = tester.ensureSemantics();
            try {
              await tester.pumpWidget(
                _createSetupApp(
                  locale: scenario.locale,
                  theme: AppTheme.fromSeed(scenario.seed, brightness),
                  overrides: overrides,
                  child: Builder(
                    builder: (context) => MediaQuery(
                      data: MediaQuery.of(context).copyWith(
                        disableAnimations: reduced,
                        textScaler: const TextScaler.linear(2),
                      ),
                      child: const Scaffold(
                        body: ChatEmptyState(hasModel: false),
                      ),
                    ),
                  ),
                ),
              );
              await tester.pump(const Duration(seconds: 3));
              final action = find.byKey(
                const ValueKey('chat-model-setup-action'),
              );
              final context = tester.element(action);
              final l10n = AppLocalizations.of(context)!;
              expect(
                tester.getSemantics(action).getSemanticsData(),
                isSemantics(
                  isButton: true,
                  hasEnabledState: true,
                  isEnabled: true,
                  isFocusable: true,
                  hasTapAction: true,
                  hasFocusAction: true,
                  label: l10n.chooseModel,
                ),
              );
              expect(
                tester.getSize(action).height,
                greaterThanOrEqualTo(AppLayout.hitTarget),
              );
              expect(find.byIcon(AppIcons.arrowOutward), findsNothing);
              expect(find.byIcon(AppIcons.bot), findsNothing);
              expect(
                tester.binding.transientCallbackCount,
                0,
                reason: 'The introduction settles instead of pulsing forever.',
              );
              expect(tester.takeException(), isNull);
              await tester.sendKeyEvent(LogicalKeyboardKey.tab);
              await tester.pump();
              await tester.sendKeyEvent(LogicalKeyboardKey.enter);
              await tester.pumpAndSettle();
              expect(find.byType(ModelSelectionScreen), findsOneWidget);
              expect(find.text(testModelClaude35.name), findsOneWidget);
              await tester.tap(find.text(testModelClaude35.name));
              await tester.pumpAndSettle();
              final container = ProviderScope.containerOf(
                tester.element(action),
              );
              expect(find.byType(ModelSelectionScreen), findsNothing);
              expect(
                container.read(selectedModelKeyProvider),
                testModelClaude35.uniqueKey,
              );
              expect(
                container.read(lastUsedModelProvider),
                testModelClaude35.uniqueKey,
              );
              expect(container.read(recentModelsProvider), [
                testModelClaude35.uniqueKey,
              ]);
            } finally {
              semantics.dispose();
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pump(const Duration(seconds: 1));
            }
          },
        );
      }
    }
  }

  for (final retirement in [
    'account',
    'account-return',
    'readiness-return',
    'lock-return',
    'graph-return',
  ]) {
    testWidgets('retired picker result cannot choose a model after $retirement', (
      tester,
    ) async {
      _viewport(tester, const Size(412, 892));
      PlatformUI.debugIsDesktopOverride = false;
      AppLayoutClass.debugOverride = AppLayoutClass.phone;
      final (:overrides, :db) = createTestOverrides(
        models: [testModelClaude35],
      );
      addTearDown(db.close);
      final locked = ValueNotifier(false);
      addTearDown(locked.dispose);
      await tester.pumpWidget(
        _createSetupApp(
          overrides: overrides,
          locked: locked,
          child: const Scaffold(body: ChatEmptyState(hasModel: false)),
        ),
      );
      await tester.pumpAndSettle();
      final action = find.byKey(const ValueKey('chat-model-setup-action'));
      final container = ProviderScope.containerOf(tester.element(action));
      await tester.tap(action);
      await tester.pumpAndSettle();

      switch (retirement) {
        case 'account':
        case 'account-return':
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(
                LocalDataIdentity.authenticated('synthetic-replacement'),
              );
          await tester.pump();
          if (retirement == 'account-return') {
            container
                .read(localDataIdentityProvider.notifier)
                .setForTesting(const LocalDataIdentity.guest());
            await tester.pump();
          }
        case 'readiness-return':
          final access = container.read(
            localDataPartitionAccessProvider.notifier,
          );
          access.setAccess(LocalDataPartitionAccess.switching);
          await tester.pump();
          access.setAccess(LocalDataPartitionAccess.ready);
          await tester.pump();
        case 'lock-return':
          locked.value = true;
          await tester.pump();
          locked.value = false;
          await tester.pumpAndSettle();
        case 'graph-return':
          final barrier = container.read(localDataWorkAdmissionBarrierProvider);
          await barrier.closeAndWait();
          barrier.open(container.read(localDataIdentityProvider));
          await tester.pump();
      }
      // Deliver the exact picker route's result after its original owner retired.
      Navigator.of(
        tester.element(find.byType(ModelSelectionScreen)),
      ).pop(testModelClaude35);
      await tester.pumpAndSettle();
      expect(container.read(selectedModelKeyProvider), isNull);
      expect(container.read(lastUsedModelProvider), isNull);
      expect(container.read(recentModelsProvider), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWidgets(
    'account change during recent-model persistence cannot write successor last-used model',
    (tester) async {
      _viewport(tester, const Size(412, 892));
      PlatformUI.debugIsDesktopOverride = false;
      AppLayoutClass.debugOverride = AppLayoutClass.phone;
      final prefs = await SharedPreferences.getInstance();
      final guestPreferences = Completer<SharedPreferences>();
      final (:overrides, :db) = createTestOverrides(
        models: [testModelClaude35],
      );
      addTearDown(db.close);
      await tester.pumpWidget(
        _createSetupApp(
          overrides: [
            ...overrides,
            localDataSharedPreferencesProvider.overrideWith(
              (_, identity) => identity.isGuest
                  ? guestPreferences.future
                  : Future.value(prefs),
            ),
          ],
          child: const Scaffold(body: ChatEmptyState(hasModel: false)),
        ),
      );
      await tester.pumpAndSettle();
      final action = find.byKey(const ValueKey('chat-model-setup-action'));
      final container = ProviderScope.containerOf(tester.element(action));
      await tester.tap(action);
      await tester.pumpAndSettle();

      expect(find.byType(ModelSelectionScreen), findsOneWidget);
      Navigator.of(
        tester.element(find.byType(ModelSelectionScreen)),
      ).pop(testModelClaude35);
      await tester.pump(const Duration(seconds: 1));
      expect(
        container.read(selectedModelKeyProvider),
        testModelClaude35.uniqueKey,
      );
      expect(container.read(recentModelsProvider.notifier).isLoaded, false);
      final successor = LocalDataIdentity.authenticated('synthetic-successor');
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(successor);
      await tester.pump();
      guestPreferences.complete(prefs);
      await tester.pumpAndSettle();
      expect(container.read(selectedModelKeyProvider), isNull);
      expect(container.read(lastUsedModelProvider), isNull);
      expect(container.read(recentModelsProvider), isEmpty);
      expect(
        prefs.getString(
          localDataPreferenceKey(successor, 'last_used_model_key'),
        ),
        isNull,
      );
      expect(
        prefs.getStringList(
          localDataPreferenceKey(successor, 'recent_model_keys'),
        ),
        isNull,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets('a hidden duplicate picker request preserves the active choice', (
    tester,
  ) async {
    _viewport(tester, const Size(412, 892));
    final (:overrides, :db) = createTestOverrides(models: [testModelClaude35]);
    addTearDown(db.close);
    late WidgetRef launchRef;
    late BuildContext launchContext;
    await tester.pumpWidget(
      _createSetupApp(
        overrides: overrides,
        child: Consumer(
          builder: (context, ref, _) {
            launchRef = ref;
            launchContext = context;
            return const Scaffold(body: ChatEmptyState(hasModel: false));
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('chat-model-setup-action')));
    await tester.pumpAndSettle();

    await openChatModelPicker(launchContext, launchRef);
    await tester.pump();
    expect(
      find.byType(ModelSelectionScreen, skipOffstage: false),
      findsOneWidget,
    );
    await tester.tap(find.text(testModelClaude35.name));
    await tester.pumpAndSettle();
    expect(
      launchRef.read(selectedModelKeyProvider),
      testModelClaude35.uniqueKey,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('canceling the actual picker keeps model preferences empty', (
    tester,
  ) async {
    _viewport(tester, const Size(412, 892));
    final (:overrides, :db) = createTestOverrides(models: [testModelClaude35]);
    addTearDown(db.close);
    await tester.pumpWidget(
      _createSetupApp(
        overrides: overrides,
        child: const Scaffold(body: ChatEmptyState(hasModel: false)),
      ),
    );
    await tester.pumpAndSettle();
    final action = find.byKey(const ValueKey('chat-model-setup-action'));
    final container = ProviderScope.containerOf(tester.element(action));
    await tester.tap(action);
    await tester.pumpAndSettle();

    Navigator.of(tester.element(find.byType(ModelSelectionScreen))).pop();
    await tester.pumpAndSettle();
    expect(container.read(selectedModelKeyProvider), isNull);
    expect(container.read(lastUsedModelProvider), isNull);
    expect(container.read(recentModelsProvider), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });
}

void _viewport(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Widget _createSetupApp({
  required Widget child,
  required List<Override> overrides,
  Locale locale = const Locale('en'),
  ThemeData? theme,
  ValueNotifier<bool>? locked,
}) {
  final router = GoRouter(
    routes: [
      GoRoute(path: '/', builder: (_, _) => child),
      GoRoute(
        path: ModelSelectionRoute.path,
        builder: (_, state) => ModelSelectionScreen(
          selectedModelKey:
              state.uri.queryParameters[ModelSelectionRoute.selectedParam],
        ),
      ),
    ],
  );
  addTearDown(router.dispose);
  return ProviderScope(
    overrides: overrides,
    child: MaterialApp.router(
      routerConfig: router,
      theme: theme ?? AppTheme.light,
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (_, routedChild) => locked == null
          ? routedChild!
          : ValueListenableBuilder<bool>(
              valueListenable: locked,
              builder: (_, value, _) => LockOverlay(
                locked: value,
                lock: (_) => const ColoredBox(color: Colors.black),
                child: routedChild!,
              ),
            ),
    ),
  );
}
