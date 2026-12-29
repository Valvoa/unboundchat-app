// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/page_transitions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/settings/data/providers/password_recovery_provider.dart';
import 'package:unboundchat/features/settings/presentation/navigation/password_recovery_navigation_observer.dart';
import 'package:unboundchat/features/settings/presentation/screens/password_recovery_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/shared/widgets/backup_restore_completion_host.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';
import 'package:unboundchat/shared/widgets/pending_identity_action_resumer.dart';

import '../../helpers/password_recovery_form_fixture.dart';
import '../../helpers/test_app.dart';

class _Lifecycle extends Mock implements AppLifecycleService {}

class _Partition extends LocalDataPartitionController {
  @override
  LocalDataPartitionState build() =>
      LocalDataPartitionState.ready(const LocalDataIdentity.guest());
}

class _RecoveryVisible extends Notifier<bool> {
  @override
  bool build() => true;
  void finish() => state = false;
  void recover() => state = true;
}

final _recoveryVisibleProvider = NotifierProvider<_RecoveryVisible, bool>(
  _RecoveryVisible.new,
);

final _navigationObserversProvider = Provider(
  createRecoveryNavigationObservers,
);

final _en = AppLocalizationsEn();

Future<GoRouter> _pumpShell(
  WidgetTester tester,
  RecoveryFormFixture form, {
  ValueNotifier<bool>? locked,
  bool onboardingComplete = false,
  bool recoveryVisible = true,
}) async {
  final lifecycle = _Lifecycle();
  when(lifecycle.initialize).thenReturn(null);
  final container = ProviderContainer(
    overrides: [
      appLifecycleServiceProvider.overrideWithValue(lifecycle),
      hermesAndroidFcmBridgeProvider.overrideWithValue(null),
      localDataPartitionControllerProvider.overrideWith(_Partition.new),
      pendingIdentityAuthenticatedUserIdProvider.overrideWithValue(null),
      onboardingCompletedProvider.overrideWith((_) async => onboardingComplete),
      passwordRecoveryVisibleProvider.overrideWith(
        (ref) => ref.watch(_recoveryVisibleProvider),
      ),
      passwordRecoveryAuthorityProvider.overrideWithValue(form),
    ],
  );
  if (!recoveryVisible) {
    container.read(_recoveryVisibleProvider.notifier).finish();
  }
  final observers = container.read(_navigationObserversProvider);
  final router = GoRouter(
    initialLocation: '/protected',
    observers: [observers[0]],
    routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => const Scaffold(body: Text('fixture-home')),
      ),
      ShellRoute(
        observers: [observers[1]],
        builder: (context, state, child) {
          final gate = HomeShellGate(location: state.uri, child: child);
          if (locked == null) return gate;
          return ValueListenableBuilder<bool>(
            valueListenable: locked,
            builder: (_, covered, _) => LockOverlay(
              locked: covered,
              lock: (_) => const Scaffold(body: Text('fixture-lock')),
              child: gate,
            ),
          );
        },
        routes: [
          ShellRoute(
            observers: [observers[2]],
            builder: (_, _, child) => child,
            routes: [
              GoRoute(
                path: '/protected',
                builder: (_, _) =>
                    const Scaffold(body: Text('fixture-protected')),
              ),
            ],
          ),
        ],
      ),
    ],
  );
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        routerConfig: router,
        theme: AppTheme.light,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
      ),
    ),
  );
  await tester.pump();
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    for (final observer in observers) {
      observer.dispose();
    }
    router.dispose();
    container.dispose();
  });
  return router;
}

void main() {
  setUp(initTestPreferences);

  for (final available in [true, false]) {
    testWidgets(
      'real shell retains identity and backup hosts for ${available ? 'ready' : 'unavailable'} recovery',
      (tester) async {
        final form = RecoveryFormFixture()..current = available;
        final router = await _pumpShell(tester, form);
        expect(find.byType(PasswordRecoveryScreen), findsOneWidget);
        expect(find.byType(BackupRestoreCompletionHost), findsOneWidget);
        expect(find.byType(PendingIdentityActionResumer), findsOneWidget);
        expect(find.byType(LegacyGuestWorkspaceOffer), findsOneWidget);
        expect(find.text('fixture-protected'), findsNothing);
        expect(router.routeInformationProvider.value.uri.path, '/protected');
        expect(find.byType(OnboardingScreen), findsNothing);
        if (!available) {
          expect(find.text(_en.passwordRecoveryUnavailable), findsOneWidget);
        }
      },
    );
  }

  testWidgets(
    'real Back and Close retain route and join one exact refused dismissal',
    (tester) async {
      final release = Completer<bool>();
      final form = RecoveryFormFixture()..dismissalResult = release.future;
      final router = await _pumpShell(tester, form);
      await router.routerDelegate.popRoute();
      await tester.pump();
      try {
        expect(form.dismissals, 1);
        expect(router.routeInformationProvider.value.uri.path, '/protected');
        expect(
          tester
              .widget<IconButton>(
                find.byWidgetPredicate(
                  (widget) =>
                      widget is IconButton && widget.tooltip == _en.close,
                ),
              )
              .onPressed,
          isNull,
        );
        await router.routerDelegate.popRoute();
        await tester.pump();
        await tester.tap(
          find.byWidgetPredicate(
            (widget) => widget is IconButton && widget.tooltip == _en.close,
          ),
        );
        await tester.pump();
        expect(form.dismissals, 1);
      } finally {
        release.complete(false);
      }
      await tester.pump();
      expect(find.text(_en.passwordRecoveryUnavailable), findsOneWidget);
      expect(router.routeInformationProvider.value.uri.path, '/protected');
      await tester.tap(
        find.byWidgetPredicate(
          (widget) => widget is IconButton && widget.tooltip == _en.close,
        ),
      );
      await tester.pump();
      expect(form.dismissals, 2);
      expect(router.routeInformationProvider.value.uri.path, '/protected');
    },
  );

  testWidgets(
    'existing lock overlay excludes recovery focus semantics and pointer input',
    (tester) async {
      final locked = ValueNotifier(false);
      addTearDown(locked.dispose);
      final form = RecoveryFormFixture();
      final semantics = tester.ensureSemantics();
      try {
        await _pumpShell(tester, form, locked: locked);
        expect(find.bySemanticsLabel(_en.showPassword), findsOneWidget);
        final field = find.descendant(
          of: find.byKey(const ValueKey('passwordRecovery.password')),
          matching: find.byType(EditableText),
        );
        await tester.tap(field);
        await tester.pump();
        final focus = tester.widget<EditableText>(field).focusNode;
        expect(focus.hasFocus, isTrue);
        locked.value = true;
        await tester.pump();
        expect(find.text('fixture-lock'), findsOneWidget);
        expect(focus.hasFocus, isFalse);
        // Check the tree sent to accessibility, not detached debug render nodes.
        expect(find.semantics.byLabel(_en.showPassword), findsNothing);
        expect(find.semantics.byLabel(_en.passwordRecoveryTitle), findsNothing);
        final formIgnoresPointer = find.ancestor(
          of: find.byType(PasswordRecoveryScreen),
          matching: find.byWidgetPredicate(
            (w) => w is IgnorePointer && w.ignoring,
          ),
        );
        expect(formIgnoresPointer, findsWidgets);
        final formExcludesFocus = find.ancestor(
          of: find.byType(PasswordRecoveryScreen),
          matching: find.byWidgetPredicate(
            (w) => w is ExcludeFocus && w.excluding,
          ),
        );
        expect(formExcludesFocus, findsWidgets);
        expect(form.submissions, 0);
        expect(form.dismissals, 0);
      } finally {
        semantics.dispose();
      }
    },
  );
  testWidgets(
    'recovery retains the real Navigator and restores the same route',
    (tester) async {
      final router = await _pumpShell(
        tester,
        RecoveryFormFixture(),
        onboardingComplete: true,
      );
      final navigator = tester.state<NavigatorState>(
        find.byType(Navigator, skipOffstage: false).last,
      );
      expect(find.text('fixture-protected'), findsNothing);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(PasswordRecoveryScreen)),
      );
      container.read(_recoveryVisibleProvider.notifier).finish();
      await tester.pump();
      expect(find.text('fixture-protected'), findsOneWidget);
      expect(
        tester.state<NavigatorState>(find.byType(Navigator).last),
        same(navigator),
      );
      expect(find.byType(PasswordRecoveryScreen), findsNothing);
      expect(router.routeInformationProvider.value.uri.path, '/protected');
    },
  );

  for (final dialog in [false, true]) {
    testWidgets(
      'actual ${dialog ? 'root dialog' : 'imperative page'} Back is leased without popping the hidden route',
      (tester) async {
        final release = Completer<bool>();
        final form = RecoveryFormFixture()..dismissalResult = release.future;
        final router = await _pumpShell(
          tester,
          form,
          onboardingComplete: true,
          recoveryVisible: false,
        );
        final context = tester.element(find.text('fixture-protected'));
        final container = ProviderScope.containerOf(context);
        final navigator = Navigator.of(context, rootNavigator: dialog);
        final Route<void> route = dialog
            ? DialogRoute<void>(
                context: context,
                builder: (_) => const Text('fixture-existing-dialog'),
              )
            : platformPageRoute<void>(
                builder: (_) =>
                    const Scaffold(body: Text('fixture-existing-page')),
              );
        final settled = navigator.push<void>(route);
        await tester.pump();
        container.read(_recoveryVisibleProvider.notifier).recover();
        await tester.pump();
        try {
          expect(route.popDisposition, RoutePopDisposition.doNotPop);
          expect(await router.routerDelegate.popRoute(), isTrue);
          await tester.pump();
          expect(form.dismissals, 1);
          expect(route.isCurrent, isTrue);
          expect(route.isActive, isTrue);
          expect(router.routeInformationProvider.value.uri.path, '/protected');
          await router.routerDelegate.popRoute();
          await tester.pump();
          expect(form.dismissals, 1);
        } finally {
          release.complete(false);
        }
        await tester.pump();
        container.read(_recoveryVisibleProvider.notifier).finish();
        await tester.pump();
        expect(route.popDisposition, RoutePopDisposition.pop);
        navigator.removeRoute(route);
        await tester.pump();
        await settled;
        expect(tester.takeException(), isNull);
      },
    );
  }
}
