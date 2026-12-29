// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/settings/data/providers/auth_browser_fallback_controller.dart'
    show SettingsBrowserCopyResult;
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/auth_method_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/email_auth_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/auth_browser_fallback_panel.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/sync/auth/sync_sign_in_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/shared/widgets/google_sign_in_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';

import '../_harness/scenario_harness.dart';
import '../../helpers/password_recovery_sdk_fixture.dart';

void main() {
  test('Google callback expiry has authentication-specific copy', () {
    final l10n = AppLocalizationsEn();
    expect(
      settingsAuthFailureMessage(
        l10n,
        AppErrorCode.syncAuthCallbackTimedOut,
        fallback: l10n.signInFailed,
      ),
      'Sign-in took too long. Try again.',
    );
    expect(
      settingsAuthFailureMessage(
        l10n,
        AppErrorCode.syncAuthOutcomeUnknown,
        fallback: l10n.signInFailed,
      ),
      l10n.hermesProblemTimedOut,
    );
  });

  group('AuthMethodScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('one pending auth method disables every alternative', (
      tester,
    ) async {
      final controller = _MockSettingsSyncController();
      final googleResult = Completer<SettingsSyncAuthResult>();
      when(
        () => controller.signInWithGoogle(),
      ).thenAnswer((_) => googleResult.future);
      final (overrides: overrides, db: _) = createTestOverrides();

      await pumpScreen(
        tester,
        child: const AuthMethodScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          settingsSyncControllerProvider.overrideWithValue(controller),
        ],
      );

      await tester.tap(find.text('Continue with Google'));
      await tester.pump();
      expect(
        tester
            .widget<GoogleSignInButton>(find.byType(GoogleSignInButton))
            .isLoading,
        isTrue,
      );

      await tester.tap(find.text('Use Email'));
      await tester.pump();
      expect(find.byType(EmailAuthScreen), findsNothing);

      await tester.tap(find.text('Anonymous Account'));
      await tester.pump();
      expect(find.text('Create New Account'), findsNothing);
      verify(() => controller.signInWithGoogle()).called(1);

      googleResult.complete(
        const SettingsSyncAuthResult(
          success: false,
          error: 'cancelled',
          isNewUser: false,
        ),
      );
      await tester.pump();
      await drainAnimations(tester);
    });

    testWidgets('native Google sign-in keeps X disabled until it returns', (
      tester,
    ) async {
      final controller = _MockSettingsSyncController();
      final googleResult = Completer<SettingsSyncAuthResult>();
      when(controller.signInWithGoogle).thenAnswer((_) => googleResult.future);
      final (overrides: overrides, db: _) = createTestOverrides();
      await pumpScreen(
        tester,
        child: const AuthMethodScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          settingsSyncControllerProvider.overrideWithValue(controller),
        ],
      );

      await tester.tap(find.text('Continue with Google'));
      await tester.pump();
      // Only the desktop loopback flow can be cancelled from this screen.
      expect(
        tester
            .widget<IconButton>(find.widgetWithIcon(IconButton, AppIcons.close))
            .onPressed,
        isNull,
      );

      googleResult.complete(
        const SettingsSyncAuthResult(success: false, isNewUser: false),
      );
      await tester.pump();
      await drainAnimations(tester);
    });

    testWidgets('Google dispatch announces browser opening in a live region', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final controller = _MockSettingsSyncController();
      final dispatch = Completer<SettingsSyncAuthResult>();
      when(controller.signInWithGoogle).thenAnswer((_) => dispatch.future);
      final (overrides: overrides, db: _) = createTestOverrides();
      await pumpScreen(
        tester,
        child: const AuthMethodScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          settingsSyncControllerProvider.overrideWithValue(controller),
        ],
      );
      await tester.tap(find.text('Continue with Google'));
      await tester.pump();
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.properties.liveRegion == true &&
              widget.properties.label == 'Opening your browser…',
        ),
        findsOneWidget,
      );
      dispatch.complete(
        const SettingsSyncAuthResult(success: false, isNewUser: false),
      );
      await tester.pump();
      await drainAnimations(tester);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('email navigation keeps OAuth disabled until it returns', (
      tester,
    ) async {
      final controller = _MockSettingsSyncController();
      final (overrides: overrides, db: _) = createTestOverrides();

      await pumpScreen(
        tester,
        child: const AuthMethodScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          settingsSyncControllerProvider.overrideWithValue(controller),
        ],
      );

      await tester.tap(find.text('Use Email'));
      await tester.pump();
      await tester.pump(AppMotion.fast);

      expect(find.byType(EmailAuthScreen), findsOneWidget);
      expect(
        tester
            .widget<GoogleSignInButton>(
              find.byType(GoogleSignInButton, skipOffstage: false),
            )
            .onPressed,
        isNull,
      );

      await drainAnimations(tester);
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const AuthMethodScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'AuthMethodScreen',
      );
    });

    testWidgets('fallback wraps at 2x text scale and keeps waiting visible', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await pumpScreen(
        tester,
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: true,
              textScaler: const TextScaler.linear(2),
            ),
            child: Scaffold(
              body: SingleChildScrollView(
                child: Center(
                  child: SizedBox(
                    width: 344,
                    child: AuthBrowserFallbackPanel(
                      unconfirmed: true,
                      onCopy: () async => SettingsBrowserCopyResult.copied,
                      onCancel: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        overrides: [...overrides, ...streamOverrides()],
      );
      final indicator = find.byType(PixelHopIndicator);
      final pixels = find.descendant(
        of: indicator,
        matching: find.byType(PositionedDirectional),
      );
      List<(double?, double?)> positions() => tester
          .widgetList<PositionedDirectional>(pixels)
          .map((pixel) => (pixel.start, pixel.bottom))
          .toList();
      expect(pixels, findsNWidgets(3));
      final initial = positions();
      await tester.pump(const Duration(milliseconds: 250));
      expect(positions(), initial);
      expect(find.text('Waiting for sign-in…'), findsOneWidget);
      expect(find.text('Did your browser open?'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    for (final exit in ['Cancel', 'Escape', 'Close', 'leave']) {
      testWidgets(
        '$exit retires the real fallback and returns focus or closes',
        (tester) async {
          debugDefaultTargetPlatformOverride = TargetPlatform.linux;
          final harness = _FallbackScenario();
          try {
            await harness.open(tester);
            final panel = tester.widget<AuthBrowserFallbackPanel>(
              find.byType(AuthBrowserFallbackPanel),
            );
            if (exit == 'Escape') {
              final semantics = tester.ensureSemantics();
              try {
                await harness.verifyCopyAndKeyboard(tester);
              } finally {
                semantics.dispose();
              }
            }
            switch (exit) {
              case 'Cancel':
                await tester.tap(find.text('Cancel'));
              case 'Escape':
                await tester.sendKeyEvent(LogicalKeyboardKey.escape);
              case 'Close':
                await tester.tap(find.byIcon(AppIcons.close).first);
              case 'leave':
                await tester.pumpWidget(const SizedBox.shrink());
            }
            await harness.join(tester);
            harness.expectUrlPrivate();
            expect(await panel.onCopy(), SettingsBrowserCopyResult.notLive);
            expect(harness.writes, hasLength(exit == 'Escape' ? 2 : 0));
            expect(find.byType(AuthBrowserFallbackPanel), findsNothing);
            expect(
              find.text(AppLocalizationsEn().googleConnectorAuthCancelled),
              findsNothing,
            );
            if (exit == 'Cancel' || exit == 'Escape') {
              expect(find.byType(AuthMethodScreen), findsOneWidget);
              expect(
                _hasFocus(tester, find.text('Continue with Google')),
                isTrue,
              );
            } else {
              expect(find.byType(AuthMethodScreen), findsNothing);
            }
          } finally {
            await harness.dispose(tester);
            debugDefaultTargetPlatformOverride = null;
          }
        },
      );
    }

    testWidgets('selected fallback finishes and cannot be cancelled', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final release = (await tester.runAsync(() async => Completer<void>()))!;
      final harness = _FallbackScenario()
        ..fixture.tokenRelease = release.future;
      Future<void>? callback;
      final semantics = tester.ensureSemantics();
      try {
        await harness.open(tester);
        final cancel = tester
            .widget<TextButton>(find.widgetWithText(TextButton, 'Cancel'))
            .onPressed!;
        await tester.runAsync(() async {
          callback = harness.sendCallback();
          await harness.fixture.tokenEntered.future;
        });
        await tester.pump();
        // A control from the previous frame can still receive an activation.
        cancel();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.tap(
          find.byIcon(AppIcons.close).first,
          warnIfMissed: false,
        );
        await tester.pump();
        final finishing = find.text('Finishing sign-in…').evaluate().length;
        final liveRegion = find
            .byWidgetPredicate(
              (widget) =>
                  widget is Semantics &&
                  widget.properties.liveRegion == true &&
                  widget.properties.label == 'Finishing sign-in…',
            )
            .evaluate()
            .length;
        final copy = find.text('Copy sign-in link').evaluate().length;
        final privacy = find
            .text('Use this link only on this computer. It works once.')
            .evaluate()
            .length;
        final cancels = find.text('Cancel').evaluate().length;
        final close = tester
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, AppIcons.close).first,
            )
            .onPressed;
        await tester.runAsync(() async {
          release.complete();
          await callback;
        });
        await harness.finishCallback(tester);
        expect(
          harness.routeResult.isCompleted,
          isTrue,
          reason: 'selected sign-in must deliver its result',
        );
        expect(await harness.routeResult.future, isTrue);
        expect(harness.navigator.pops, 1);
        expect(finishing, 1);
        expect(liveRegion, 1);
        expect(copy, 0);
        expect(privacy, 0);
        expect(cancels, 0);
        expect(close, isNull);
      } finally {
        semantics.dispose();
        await tester.runAsync(() async {
          if (!release.isCompleted) release.complete();
          await callback;
        });
        await harness.dispose(tester);
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('a failed finishing exchange shows the existing error card', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final release = (await tester.runAsync(() async => Completer<void>()))!;
      final harness = _FallbackScenario()
        ..fixture.tokenRelease = release.future
        ..fixture.tokenErrorCode = 'otp_expired';
      Future<void>? callback;
      try {
        await harness.open(tester);
        await tester.runAsync(() async {
          callback = harness.sendCallback();
          await harness.fixture.tokenEntered.future;
        });
        await tester.pump();
        expect(find.text('Finishing sign-in…'), findsOneWidget);

        await tester.runAsync(() async {
          release.complete();
          await callback;
        });
        await harness.finishCallback(tester, success: false);
        expect(find.byType(AuthBrowserFallbackPanel), findsNothing);
        expect(find.byIcon(AppIcons.errorOutline), findsOneWidget);
        expect(harness.navigator.pops, 0);
        expect(harness.logs, contains(contains('stage=code_exchange')));
      } finally {
        await tester.runAsync(() async {
          if (!release.isCompleted) release.complete();
          await callback;
        });
        await harness.dispose(tester);
        debugDefaultTargetPlatformOverride = null;
      }
    });

    for (final action in [
      'Close',
      'Escape',
      'back',
      'retry',
      'late success',
      'late failure',
    ]) {
      testWidgets('finishing expires at the OAuth deadline: $action', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final release = (await tester.runAsync(() async => Completer<void>()))!;
        final harness = _FallbackScenario()
          ..fixture.tokenRelease = release.future
          ..fixture.tokenErrorCode = action == 'late failure'
              ? 'otp_expired'
              : null;
        Future<void>? callback;
        try {
          await harness.open(tester, fakeDeadline: true);
          harness.fixture.now = harness.fixture.now.add(
            const Duration(minutes: 4),
          );
          await tester.pump(const Duration(minutes: 4));
          await tester.runAsync(() async {
            callback = harness.sendCallback();
            await harness.fixture.tokenEntered.future;
            await callback;
          });
          harness.fixture.now = harness.fixture.now.add(
            const Duration(seconds: 59),
          );
          await tester.pump(const Duration(seconds: 59));
          expect(find.text('Finishing sign-in…'), findsOneWidget);
          harness.fixture.now = harness.fixture.now.add(
            const Duration(seconds: 1),
          );
          await tester.pump(const Duration(seconds: 1));
          await tester.pump();

          final expiry = find.text(
            AppLocalizationsEn().authGoogleSignInExpired,
          );
          expect(expiry, findsOneWidget);
          expect(find.byType(AuthBrowserFallbackPanel), findsNothing);
          expect(
            harness.logs.where(
              (line) =>
                  line.contains('event=auth.google_sign_in.timed_out') &&
                  line.contains('errorCode=sync_auth_callback_timed_out'),
            ),
            hasLength(1),
          );
          final close = find.widgetWithIcon(IconButton, AppIcons.close).first;
          expect(tester.widget<IconButton>(close).onPressed, isNotNull);
          switch (action) {
            case 'Close':
              await tester.tap(close);
            case 'Escape':
              await tester.sendKeyEvent(LogicalKeyboardKey.escape);
            case 'back':
              expect(
                await Navigator.of(
                  tester.element(find.byType(AuthMethodScreen)),
                ).maybePop(),
                isTrue,
              );
            case 'retry':
              final retry = Completer<SettingsSyncAuthResult>();
              when(
                harness.settings.signInWithGoogle,
              ).thenAnswer((_) => retry.future);
              await tester.tap(find.text('Continue with Google'));
              await tester.pump();
              verify(harness.settings.signInWithGoogle).called(2);
              final result = (await tester.runAsync(
                harness.fixture.service.signInWithGoogle,
              ))!;
              expect(result.errorCode, AppErrorCode.syncAuthInProgress);
              retry.complete(SettingsSyncAuthResult.fromService(result));
              await tester.pump();
              expect(
                find.text(AppLocalizationsEn().authInProgress),
                findsOneWidget,
              );
          }
          final closed = ['Close', 'Escape', 'back'].contains(action);
          if (closed) {
            await tester.pump();
            expect(harness.routeResult.isCompleted, isTrue);
            expect(await harness.routeResult.future, isNull);
          }

          await tester.runAsync(() async => release.complete());
          await harness.finishCallback(
            tester,
            success: switch (action) {
              'late success' => false,
              'late failure' => false,
              _ => null,
            },
          );
          if (action == 'late success' || action == 'late failure') {
            final outcome = action == 'late success'
                ? 'success_discarded'
                : 'failure_ignored';
            expect(
              harness.logs.where(
                (line) =>
                    line.contains('event=sync.authentication.blocked') &&
                    line.contains('stage=callback_late_result') &&
                    line.contains('outcome=$outcome'),
              ),
              hasLength(1),
            );
            expect(
              harness.logs.join(),
              isNot(contains('synthetic-google-code')),
            );
          }
          if (action == 'late success') {
            // The late success changed nothing: the screen still shows the
            // expiry and stays open, and no account, SDK session, stored
            // token or callback journal remains.
            expect(expiry, findsOneWidget);
            expect(harness.routeResult.isCompleted, isFalse);
            expect(harness.navigator.pops, 0);
            final fixture = harness.fixture;
            expect(fixture.client.auth.currentSession, isNull);
            expect(fixture.client.auth.currentUser, isNull);
            expect(fixture.service.currentState, SyncAuthState.unauthenticated);
            expect(fixture.secrets.values, isEmpty);
            expect(
              await tester.runAsync(fixture.storage.readCallbackIntent),
              isNull,
            );

            // A fresh sign-in after the discarded one still works.
            // Created in the real zone: fake-async microtasks never run
            // while the retry is awaited inside runAsync.
            final retryLink = (await tester.runAsync(
              () async => Completer<Uri>(),
            ))!;
            fixture.launch = (link) async {
              fixture.googleCodeChallenge =
                  link.queryParameters['code_challenge'];
              retryLink.complete(link);
              return true;
            };
            final retried = (await tester.runAsync(() async {
              final retry = fixture.service.signInWithGoogle();
              final link = await Future.any<Uri?>([
                retryLink.future,
                retry.then((_) => null),
              ]);
              if (link == null) fail('Retry ended before opening the browser');
              final redirect = Uri.parse(link.queryParameters['redirect_to']!);
              await HttpOverrides.runWithHttpOverrides(
                () => http.get(
                  redirect.replace(
                    query: '${redirect.query}&code=synthetic-retry-code',
                  ),
                ),
                _LoopbackHttpOverrides(),
              );
              return retry;
            }))!;
            expect(retried.success, isTrue);
            expect(fixture.client.auth.currentUser?.id, 'candidate');
          } else if (action == 'late failure') {
            expect(expiry, findsOneWidget);
            expect(find.byIcon(AppIcons.errorOutline), findsOneWidget);
            expect(harness.routeResult.isCompleted, isFalse);
            expect(harness.navigator.pops, 0);
            expect(
              harness.logs,
              contains(
                allOf(
                  contains('event=sync.authentication.blocked'),
                  contains('stage=code_exchange'),
                  contains('reason=link_expired_or_used'),
                ),
              ),
            );
          } else if (closed) {
            expect(harness.routeResult.isCompleted, isTrue);
            expect(await harness.routeResult.future, isNull);
            expect(harness.navigator.pops, 1);
          }
        } finally {
          await tester.runAsync(() async {
            if (!release.isCompleted) release.complete();
            await callback;
            await harness.flow;
          });
          await harness.dispose(tester);
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }

    testWidgets(
      'an opened browser with no callback shows the unconfirmed link, then completes',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final harness = _FallbackScenario();
        try {
          await harness.open(tester, launchOpened: true);
          await tester.pump(const Duration(seconds: 9));
          expect(find.byType(AuthBrowserFallbackPanel), findsNothing);
          await tester.pump(const Duration(seconds: 1));
          await tester.pump();
          expect(find.text('Did your browser open?'), findsOneWidget);
          expect(find.text("Your browser didn't open"), findsNothing);
          expect(
            harness.logs.where(
              (line) => line.contains('event=auth.browser_fallback.degraded'),
            ),
            [
              allOf(
                contains('reason=callback_not_seen'),
                contains('launchOutcome=opened'),
                isNot(contains('errorCode=')),
              ),
            ],
          );
          await tester.tap(find.text('Copy sign-in link'));
          await tester.pump();
          expect(harness.writes, [harness.dispatched.toString()]);
          await harness.completeCallback(tester);
          expect(await harness.routeResult.future, isTrue);
          expect(harness.fixture.exchanges, 1);
          expect(find.byType(AuthMethodScreen), findsNothing);
          expect(harness.logs.join(), isNot(contains(harness.dispatched.host)));
        } finally {
          await harness.dispose(tester);
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets('a callback inside the opened grace leaves no timer behind', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final harness = _FallbackScenario();
      try {
        await harness.open(tester, launchOpened: true);
        await tester.pump(const Duration(seconds: 5));
        await harness.completeCallback(tester);
        expect(await harness.routeResult.future, isTrue);
        expect(find.byType(AuthBrowserFallbackPanel), findsNothing);
        // The test never pumps past the grace: an uncancelled grace timer
        // stays pending on the widget clock and fails this test.
        expect(harness.graceTimer!.isActive, isFalse);
      } finally {
        await harness.dispose(tester);
        debugDefaultTargetPlatformOverride = null;
      }
    });

    for (final exit in ['Close', 'Escape']) {
      testWidgets('$exit cancels an opened browser before the fallback', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final harness = _FallbackScenario();
        final semantics = tester.ensureSemantics();
        try {
          await harness.open(tester, launchOpened: true);
          // Inside the opened grace: the callback is still awaited.
          await tester.pump(const Duration(seconds: 5));
          expect(find.byType(AuthBrowserFallbackPanel), findsNothing);
          final close = find.byIcon(AppIcons.close).first;
          expect(
            tester
                .widget<IconButton>(
                  find.widgetWithIcon(IconButton, AppIcons.close).first,
                )
                .onPressed,
            isNotNull,
          );
          // Before the fallback panel, X is the only visible Cancel: it needs
          // an accessible name, not just an icon.
          expect(
            tester.getSemantics(close),
            isSemantics(
              isButton: true,
              isEnabled: true,
              hasTapAction: true,
              tooltip: AppLocalizationsEn().close,
            ),
          );
          if (exit == 'Close') {
            await tester.tap(close);
          } else {
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
            expect(_hasFocus(tester, close), isTrue);
            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          }
          await harness.join(tester);
          // Cancelling settled the sign-in, so its grace timer ended with it.
          expect(harness.graceTimer!.isActive, isFalse);
          expect(harness.fixture.exchanges, 0);
          expect(find.byType(AuthBrowserFallbackPanel), findsNothing);
          expect(
            find.text(AppLocalizationsEn().googleConnectorAuthCancelled),
            findsNothing,
          );
          expect(
            harness.logs,
            contains(
              allOf(
                contains('event=auth.google_sign_in.cancelled'),
                contains('errorCode=sync_auth_cancelled'),
              ),
            ),
          );
          if (exit == 'Escape') {
            expect(harness.routeResult.isCompleted, isFalse);
            expect(harness.navigator.pops, 0);
            expect(
              _hasFocus(tester, find.text('Continue with Google')),
              isTrue,
            );
            // The wait is over, so X is the plain route exit again.
            await tester.tap(close);
            await tester.pump();
            await tester.pump(AppMotion.slow);
          }
          // An X that cancels but never pops fails here instead of hanging.
          expect(harness.routeResult.isCompleted, isTrue);
          expect(await harness.routeResult.future, isNull);
          expect(harness.navigator.pops, 1);
          expect(find.byType(AuthMethodScreen), findsNothing);
        } finally {
          semantics.dispose();
          await harness.dispose(tester);
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }

    for (final exit in ['Escape', 'Close']) {
      testWidgets('$exit cannot hide a provider error held in retirement', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final harness = _FallbackScenario();
        final release = (await tester.runAsync(() async => Completer<void>()))!;
        try {
          await harness.open(tester, launchOpened: true);
          // Inside the opened grace, where X and Escape cancel the wait.
          await tester.pump(const Duration(seconds: 5));
          final retiring = (await tester.runAsync(
            () async => Completer<void>(),
          ))!;
          harness.fixture.secrets.beforeDelete = (key) async {
            if (key != SecureAuthCallbackIntentStorage.intentStorageKey) return;
            if (!retiring.isCompleted) retiring.complete();
            await release.future;
          };
          await tester.runAsync(() async {
            await harness.sendCallback(query: 'error=server_error');
            await retiring.future.timeout(const Duration(seconds: 20));
          });
          await tester.pump();
          final close = tester
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, AppIcons.close).first,
              )
              .onPressed;
          if (exit == 'Close') {
            await tester.tap(find.byIcon(AppIcons.close).first);
          } else {
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          }
          await tester.pump();
          final terminal = await tester.runAsync(() async {
            release.complete();
            return harness.flow!.timeout(const Duration(seconds: 20));
          });
          expect(terminal!.errorCode, isNot(AppErrorCode.syncAuthCancelled));
          harness.result.complete(SettingsSyncAuthResult.fromService(terminal));
          await tester.pump();
          await tester.pump(AppMotion.slow);
          await tester.pump();
          final l10n = AppLocalizationsEn();
          expect(
            find.text(
              settingsAuthFailureMessage(
                l10n,
                terminal.errorCode,
                fallback: l10n.signInFailed,
              ),
            ),
            findsOneWidget,
          );
          expect(find.byIcon(AppIcons.errorOutline), findsOneWidget);
          expect(harness.navigator.pops, 0);
          // The selected callback closed cancellation before its retirement.
          expect(close, isNull);
          expect(
            harness.logs,
            contains(
              allOf(
                contains('event=auth.google_sign_in.failed'),
                contains('errorCode=sync_auth_callback_rejected'),
              ),
            ),
          );
          expect(
            harness.logs,
            isNot(contains(contains('event=auth.google_sign_in.cancelled'))),
          );
        } finally {
          harness.fixture.secrets.beforeDelete = null;
          await tester.runAsync(() async {
            if (!release.isCompleted) release.complete();
            await harness.flow;
          });
          await harness.dispose(tester);
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }

    for (final exit in ['Escape', 'Close']) {
      testWidgets('$exit cannot hide a listener failure held in retirement', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final harness = _FallbackScenario();
        final release = (await tester.runAsync(() async => Completer<void>()))!;
        final accepts = (await tester.runAsync(
          () async => StreamController<Socket>(),
        ))!;
        try {
          await harness.open(
            tester,
            launchOpened: true,
            server: _FailingAcceptServer(accepts),
          );
          await tester.pump(const Duration(seconds: 5));
          final retiring = (await tester.runAsync(
            () async => Completer<void>(),
          ))!;
          harness.fixture.secrets.beforeDelete = (key) async {
            if (key != SecureAuthCallbackIntentStorage.intentStorageKey) return;
            if (!retiring.isCompleted) retiring.complete();
            await release.future;
          };
          await tester.runAsync(() async {
            accepts.addError(const SocketException('synthetic accept failure'));
            await retiring.future.timeout(const Duration(seconds: 20));
          });
          await tester.pump();
          final close = tester
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, AppIcons.close).first,
              )
              .onPressed;
          if (exit == 'Close') {
            await tester.tap(find.byIcon(AppIcons.close).first);
          } else {
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          }
          await tester.pump();
          final terminal = await tester.runAsync(() async {
            release.complete();
            return harness.flow!.timeout(const Duration(seconds: 20));
          });
          expect(terminal!.errorCode, AppErrorCode.syncAuthListenerFailed);
          harness.result.complete(SettingsSyncAuthResult.fromService(terminal));
          await tester.pump();
          await tester.pump(AppMotion.slow);
          await tester.pump();
          final l10n = AppLocalizationsEn();
          expect(
            find.text(
              settingsAuthFailureMessage(
                l10n,
                AppErrorCode.syncAuthListenerFailed,
                fallback: l10n.signInFailed,
              ),
            ),
            findsOneWidget,
          );
          expect(find.byIcon(AppIcons.errorOutline), findsOneWidget);
          expect(harness.navigator.pops, 0);
          expect(close, isNull);
          expect(
            harness.logs,
            contains(
              allOf(
                contains('stage=listener_stream'),
                contains('errorCode=sync_auth_listener_failed'),
              ),
            ),
          );
          expect(
            harness.logs,
            contains(
              allOf(
                contains('event=auth.google_sign_in.failed'),
                contains('errorCode=sync_auth_listener_failed'),
              ),
            ),
          );
          expect(
            harness.logs,
            isNot(contains(contains('event=auth.google_sign_in.cancelled'))),
          );
        } finally {
          harness.fixture.secrets.beforeDelete = null;
          await tester.runAsync(() async {
            if (!release.isCompleted) release.complete();
            await harness.flow?.timeout(const Duration(seconds: 20));
          });
          await harness.dispose(tester);
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }

    testWidgets('a Google provider error reads as a refused sign-in', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final harness = _FallbackScenario();
      try {
        await harness.open(tester);
        await tester.runAsync(
          () => harness.sendCallback(query: 'error=server_error'),
        );
        await harness.finishCallback(tester, success: false);
        final terminal = await tester.runAsync(() => harness.flow!);
        expect(terminal!.errorCode, AppErrorCode.syncAuthCallbackRejected);
        final l10n = AppLocalizationsEn();
        expect(find.text(l10n.authCallbackRejected), findsOneWidget);
        expect(find.text(l10n.authCallbackUnavailable), findsNothing);
        expect(harness.navigator.pops, 0);
        expect(
          harness.logs,
          contains(
            allOf(
              contains('event=auth.google_sign_in.failed'),
              contains('errorCode=sync_auth_callback_rejected'),
            ),
          ),
        );
      } finally {
        await harness.dispose(tester);
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('X and external pop produce exactly one route exit', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final harness = _FallbackScenario();
      try {
        await harness.open(tester);
        await tester.tap(find.byIcon(AppIcons.close).first);
        Navigator.of(tester.element(find.byType(AuthMethodScreen))).pop();
        // Keep the outgoing screen mounted during its reverse transition.
        await harness.join(tester);
        expect(harness.navigator.pops, 1);
        expect(find.text('Open authentication'), findsOneWidget);
      } finally {
        await harness.dispose(tester);
        debugDefaultTargetPlatformOverride = null;
      }
    });

    for (final exit in ['Cancel', 'Escape', 'Close']) {
      testWidgets('$exit completes when journal retirement fails', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final harness = _FallbackScenario();
        try {
          await harness.open(tester);
          harness.fixture.secrets.beforeDelete = (key) async {
            if (key == SecureAuthCallbackIntentStorage.intentStorageKey) {
              throw const AuthCallbackStorageUnavailable();
            }
          };
          switch (exit) {
            case 'Cancel':
              await tester.tap(find.text('Cancel'));
            case 'Escape':
              await tester.sendKeyEvent(LogicalKeyboardKey.escape);
            case 'Close':
              await tester.tap(find.byIcon(AppIcons.close).first);
          }
          await harness.join(tester, failedRetirement: true);
          expect(find.byType(AuthBrowserFallbackPanel), findsNothing);
          expect(
            find.byType(AuthMethodScreen),
            exit == 'Close' ? findsNothing : findsOneWidget,
          );
          expect(
            harness.logs,
            contains(
              allOf(
                contains('event=sync.authentication.failed'),
                contains('flow=google_cancellation'),
                contains('errorCode='),
              ),
            ),
          );
        } finally {
          harness.fixture.secrets.beforeDelete = null;
          await tester.runAsync(harness.fixture.callbacks.dispose);
          await harness.dispose(tester);
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }

    testWidgets('copy on a dead fallback has no feedback or side effect', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final harness = _FallbackScenario();
      try {
        await harness.open(tester);
        final panel = tester.widget<AuthBrowserFallbackPanel>(
          find.byType(AuthBrowserFallbackPanel),
        );
        harness.request.close();
        expect(await panel.onCopy(), SettingsBrowserCopyResult.notLive);
        await tester.tap(find.text('Copy sign-in link'));
        await tester.pump();
        expect(find.text("Couldn't copy the link. Try again."), findsNothing);
        expect(find.text('Sign-in link copied'), findsNothing);
        expect(harness.writes, isEmpty);
        expect(
          harness.logs.where(
            (line) => line.contains('event=auth.browser_fallback_copy.'),
          ),
          isEmpty,
        );
      } finally {
        await harness.dispose(tester);
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('copied fallback completes one exchange and pops true', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final harness = _FallbackScenario();
      try {
        await harness.open(tester);
        await tester.tap(find.text('Copy sign-in link'));
        await tester.pump();
        expect(harness.writes, [harness.dispatched.toString()]);
        expect(find.text('Sign-in link copied'), findsOneWidget);
        await harness.completeCallback(tester);
        expect(await harness.routeResult.future, isTrue);
        expect(harness.fixture.exchanges, 1);
        expect(find.byType(AuthMethodScreen), findsNothing);
      } finally {
        await harness.dispose(tester);
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });
}

bool _hasFocus(WidgetTester tester, Finder control) =>
    Focus.of(tester.element(control)).hasPrimaryFocus;

class _FallbackScenario {
  final fixture = RecoverySdkFixture()..now = DateTime.utc(2026);
  final settings = _MockSettingsSyncController();
  final result = Completer<SettingsSyncAuthResult>();
  final routeResult = Completer<bool?>();
  final offered = Completer<void>.sync();
  final navigator = _PopObserver();
  final logs = <String>[];
  final writes = <String>[];
  final journalWrites = <String>[];
  late AuthBrowserFallbackRequest request;
  late final Uri dispatched;
  Future<SyncAuthResult>? flow;
  bool clipboardRefuses = false;

  /// With `launchOpened`, the first timer the sign-in creates after its
  /// "opened" acknowledgement: it runs on the widget clock.
  Timer? graceTimer;

  Future<void> open(
    WidgetTester tester, {
    bool fakeDeadline = false,
    bool launchOpened = false,
    ServerSocket? server,
  }) async {
    AppLogger.instance.installSessionSink((line) {
      logs.add(line);
      if (line.contains('event=auth.browser_fallback.degraded') &&
          !offered.isCompleted) {
        offered.complete();
      }
    });
    final clipboard = tester.binding.defaultBinaryMessenger;
    const appLinks = EventChannel('com.llfbandit.app_links/events');
    clipboard.setMockStreamHandler(
      appLinks,
      MockStreamHandler.inline(onListen: (_, _) {}, onCancel: (_) {}),
    );
    addTearDown(() => clipboard.setMockStreamHandler(appLinks, null));
    clipboard.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.setData') return null;
      writes.add((call.arguments as Map)['text'] as String);
      if (clipboardRefuses) {
        throw PlatformException(
          code: 'synthetic_clipboard_refusal',
          message: 'private-clipboard-error',
        );
      }
      return null;
    });
    addTearDown(
      () => clipboard.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final launchCalled = (await tester.runAsync(
      () async => Completer<void>(),
    ))!;
    final acknowledgement = (await tester.runAsync(
      () async => Completer<bool>(),
    ))!;
    fixture.launch = (link) {
      dispatched = link;
      fixture.googleCodeChallenge = link.queryParameters['code_challenge'];
      if (!launchOpened) return Future.value(false);
      launchCalled.complete();
      return acknowledgement.future;
    };
    fixture.secrets.beforeWrite = (key, value) async {
      if (key == SecureAuthCallbackIntentStorage.intentStorageKey) {
        journalWrites.add(value);
      }
    };
    await tester.runAsync(() => fixture.initialize(signedOut: true));
    when(settings.signInWithGoogle).thenAnswer((_) {
      request = AuthBrowserFallbackRequest.current!;
      return result.future;
    });
    final (overrides: overrides, db: _) = createTestOverrides();
    await pumpScreen(
      tester,
      navigatorObservers: [navigator],
      child: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async {
              final value = await Navigator.of(context).push<bool>(
                MaterialPageRoute(builder: (_) => const AuthMethodScreen()),
              );
              routeResult.complete(value);
            },
            child: const Text('Open authentication'),
          ),
        ),
      ),
      overrides: [
        ...overrides,
        ...streamOverrides(),
        settingsSyncControllerProvider.overrideWithValue(settings),
      ],
    );
    await tester.tap(find.text('Open authentication'));
    await tester.pump();
    await tester.pump(AppMotion.slow);
    await tester.tap(find.text('Continue with Google'));
    await tester.pump();
    final widgetClock = Zone.current;
    // Timers created while the launch waits for its acknowledgement.
    final launchTimers = <Timer>[];
    var acknowledged = false;
    final graceCreated = (await tester.runAsync(
      () async => Completer<void>(),
    ))!;
    Timer createTimer(
      Zone self,
      ZoneDelegate parent,
      Zone zone,
      Duration duration,
      void Function() callback,
    ) {
      if (fakeDeadline && duration == const Duration(minutes: 5)) {
        return widgetClock.createTimer(duration, zone.bindCallback(callback));
      }
      if (launchOpened && duration > Duration.zero) {
        if (acknowledged && graceTimer == null) {
          graceCreated.complete();
          return graceTimer = widgetClock.createTimer(
            duration,
            zone.bindCallback(callback),
          );
        }
        final timer = parent.createTimer(zone, duration, callback);
        if (launchCalled.isCompleted && !acknowledged) launchTimers.add(timer);
        return timer;
      }
      return parent.createTimer(zone, duration, callback);
    }

    await tester.runAsync(() async {
      Future<SyncAuthResult> start() =>
          request.run(fixture.service.signInWithGoogle);
      final active = runZoned(
        server == null
            ? start
            : () => IOOverrides.runZoned(
                start,
                serverSocketBind:
                    (
                      _,
                      _, {
                      backlog = 0,
                      v6Only = false,
                      shared = false,
                    }) async => server,
              ),
        zoneSpecification: ZoneSpecification(createTimer: createTimer),
      );
      flow = active;
      Future<void> ended() => active.then(
        (failure) =>
            fail('Sign-in ended before fallback: ${failure.errorCode}'),
      );
      if (!launchOpened) {
        await Future.any([offered.future, ended()]);
        return;
      }
      await Future.any([launchCalled.future, ended()]);
      acknowledged = true;
      acknowledgement.complete(true);
      await Future.any([graceCreated.future, ended()]).timeout(
        const Duration(seconds: 20),
        onTimeout: () => fail('No timer followed the opened acknowledgement'),
      );
    });
    await tester.pump();
    await tester.pump();
    if (!launchOpened) {
      expect(find.text("Your browser didn't open"), findsOneWidget);
      return;
    }
    // The grace timer is its own handle, not the launch acknowledgement's
    // deadline, which the acknowledgement already cancelled.
    expect(launchTimers, isNotEmpty);
    expect(launchTimers.where((timer) => timer.isActive), isEmpty);
    expect(launchTimers, isNot(contains(graceTimer)));
    expect(graceTimer!.isActive, isTrue);
    expect(find.byType(AuthBrowserFallbackPanel), findsNothing);
  }

  Future<void> verifyCopyAndKeyboard(WidgetTester tester) async {
    final copy = find.text('Copy sign-in link');
    expect(_hasFocus(tester, copy), isTrue);
    expect(
      find.descendant(
        of: find.byType(AuthBrowserFallbackPanel),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.container &&
              widget.properties.liveRegion == true,
        ),
      ),
      findsOneWidget,
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(_hasFocus(tester, find.byIcon(AppIcons.close).first), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_hasFocus(tester, copy), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(writes, [dispatched.toString()]);
    expect(find.text('Sign-in link copied'), findsOneWidget);
    clipboardRefuses = true;
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(find.text("Couldn't copy the link. Try again."), findsOneWidget);
    expect(
      logs,
      contains(
        allOf(
          contains('auth.browser_fallback_copy.ok'),
          contains('fallbackCopied=true'),
        ),
      ),
    );
    expect(
      logs,
      contains(
        allOf(
          contains('auth.browser_fallback_copy.failed'),
          contains('fallbackCopied=false'),
          contains('errorCode=clipboard_write_failed'),
        ),
      ),
    );
    for (final sentinel in [
      dispatched.toString(),
      dispatched.host,
      dispatched.queryParameters['code_challenge']!,
      'private-clipboard-error',
    ]) {
      expect(find.textContaining(sentinel), findsNothing);
      expect(
        find.bySemanticsLabel(RegExp(RegExp.escape(sentinel))),
        findsNothing,
      );
      expect(logs.join(), isNot(contains(sentinel)));
    }
    final exported = AppLogger.projectSupportLogMetadata(logs.join('\n'));
    expect(exported, contains('event=auth.browser_fallback.degraded'));
    expect(exported, isNot(contains(dispatched.host)));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_hasFocus(tester, find.text('Cancel')), isTrue);
  }

  void expectUrlPrivate() {
    expect(journalWrites, isNotEmpty);
    final evidence = [
      fixture.service.currentState.name,
      ...journalWrites,
      ...fixture.secrets.values.values,
    ];
    for (final sentinel in [
      dispatched.toString(),
      dispatched.queryParameters['code_challenge']!,
      dispatched.queryParameters['redirect_to']!,
    ]) {
      expect(evidence.any((entry) => entry.contains(sentinel)), isFalse);
    }
  }

  Future<void> join(
    WidgetTester tester, {
    bool failedRetirement = false,
  }) async {
    final terminal = await tester.runAsync(
      () => flow!.timeout(
        const Duration(seconds: 20),
        onTimeout: () =>
            fail('Sign-in waits for expiry after journal retirement failed'),
      ),
    );
    expect(terminal!.errorCode, AppErrorCode.syncAuthCancelled);
    result.complete(SettingsSyncAuthResult.fromService(terminal));
    await tester.pump();
    await tester.pump(AppMotion.slow);
    await tester.pump();
    if (!failedRetirement) {
      expect(await tester.runAsync(fixture.storage.readCallbackIntent), isNull);
    }
  }

  Future<void> completeCallback(WidgetTester tester) async {
    await tester.runAsync(sendCallback);
    await finishCallback(tester);
  }

  Future<void> sendCallback({
    String query = 'code=synthetic-google-code',
  }) async {
    final redirect = Uri.parse(dispatched.queryParameters['redirect_to']!);
    final address = redirect.replace(query: '${redirect.query}&$query');
    final response = await HttpOverrides.runWithHttpOverrides(
      () => http.get(address),
      _LoopbackHttpOverrides(),
    );
    expect(response.statusCode, 200);
  }

  Future<void> finishCallback(
    WidgetTester tester, {
    bool? success = true,
  }) async {
    final terminal = await tester.runAsync(() => flow!);
    if (success != null) expect(terminal!.success, success);
    result.complete(SettingsSyncAuthResult.fromService(terminal!));
    await tester.pump();
    await tester.pump(AppMotion.slow);
  }

  Future<void> dispose(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(fixture.close);
    AppLogger.instance.clearSessionSink();
  }
}

class _PopObserver extends NavigatorObserver {
  int pops = 0;

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => pops++;
}

class _LoopbackHttpOverrides extends HttpOverrides {}

class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {}

/// A bound loopback listener whose accept stream fails on demand.
final class _FailingAcceptServer extends StreamView<Socket>
    implements ServerSocket {
  _FailingAcceptServer(this.accepts) : super(accepts.stream);
  final StreamController<Socket> accepts;
  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;
  @override
  int get port => 9;
  @override
  Future<ServerSocket> close() async {
    unawaited(accepts.close());
    return this;
  }
}
