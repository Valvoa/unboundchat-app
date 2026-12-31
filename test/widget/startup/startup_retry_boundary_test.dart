// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/onboarding/presentation/widgets/startup_retry_boundary.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

Future<void> _pump(
  WidgetTester tester, {
  String? reason,
  String? errorCode,
  Brightness brightness = Brightness.light,
  double scale = 1,
  VoidCallback? retry,
  Future<bool> Function()? fresh,
  int attempts = 1,
  bool slow = false,
  bool guest = true,
  bool reducedMotion = true,
  bool settle = true,
  bool restartRequired = false,
  VoidCallback? close,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            disableAnimations: reducedMotion,
          ),
          child: child!,
        ),
        home: StartupRetryBoundary(
          reason: reason,
          errorCode: errorCode,
          databaseFailure: reason == 'missing_key'
              ? DatabaseEncryptionException(
                  'synthetic fixture',
                  reason: DatabaseEncryptionReason.missingKey,
                  identity: guest
                      ? const LocalDataIdentity.guest()
                      : LocalDataIdentity.authenticated('synthetic-account'),
                )
              : null,
          failedAttempts: attempts,
          isSlow: slow,
          restartRequired: restartRequired,
          onCloseApp: close,
          onRetry: retry ?? () {},
          onStartFresh: fresh ?? () async => true,
        ),
      ),
    ),
  );
  if (settle) await tester.pumpAndSettle();
}

void main() {
  late List<String> logs;
  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'test.unboundchat',
      version: '1.5.198',
      buildNumber: '583',
      buildSignature: '',
    );
    PlatformUI.debugIsDesktopOverride = false;
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppLogger.instance.clearSessionSink();
  });

  for (final code in [
    AppErrorCode.remoteAccountDeletionPending,
    AppErrorCode.localAccountDeletionCutoverFailed,
    AppErrorCode.startupFailed,
  ]) {
    testWidgets('account deletion message on startup retry for $code', (
      tester,
    ) async {
      var retries = 0;
      await _pump(tester, errorCode: code, retry: () => retries++);
      final l = AppLocalizations.of(
        tester.element(find.byType(StartupRetryBoundary)),
      )!;
      final ordinary = code == AppErrorCode.startupFailed;
      expect(
        find.text(l.startupNothingDeleted),
        ordinary ? findsOneWidget : findsNothing,
      );
      expect(
        find.text(l.startupFailedFact),
        ordinary ? findsOneWidget : findsNothing,
      );
      expect(
        find.text(l.syncAccountWipeHandlingFailed),
        ordinary ? findsNothing : findsOneWidget,
      );
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(retries, 1);
    });
  }

  for (final brightness in Brightness.values) {
    for (final reason in [
      'missing_key',
      'malformed_key',
      'decrypt_failed',
      'key_store_unreadable',
      null,
    ]) {
      testWidgets('cause, code, semantics and targets: $reason $brightness', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final semantics = tester.ensureSemantics();
        await _pump(
          tester,
          reason: reason,
          brightness: brightness,
          errorCode: 'database_encryption_failed',
        );
        final lost = [
          'missing_key',
          'malformed_key',
          'decrypt_failed',
        ].contains(reason);
        final title = lost
            ? "Can't open your data"
            : "UnboundChat couldn't start";
        expect(find.text(title), findsOneWidget);
        expect(
          tester.getSemantics(find.text(title)),
          matchesSemantics(label: title, isHeader: true),
        );
        expect(find.text('Nothing has been deleted'), findsOneWidget);
        expect(
          find.text('Start fresh on this device…'),
          lost ? findsOneWidget : findsNothing,
        );
        final code = reason ?? 'database_encryption_failed';
        expect(find.textContaining(code, findRichText: true), findsOneWidget);
        expect(find.text('1.5.198 (583)'), findsOneWidget);
        expect(
          logs,
          contains(
            allOf(
              contains(
                reason == 'missing_key'
                    ? 'event=ui.startup_database.failed'
                    : 'event=ui.startup_failure.observed',
              ),
              contains('reason=$code'),
              contains('attempt=1'),
              contains('cause=${lost ? 'lost_key' : 'unknown'}'),
            ),
          ),
        );
        for (final button in find.byType(CtaButton).evaluate()) {
          expect(
            tester.getSize(find.byWidget(button.widget)).height,
            greaterThanOrEqualTo(48),
          );
        }
        expect(
          tester.getSize(find.byType(IconButton)).height,
          greaterThanOrEqualTo(44),
        );
        expect(
          tester
              .widget<CtaButton>(find.byKey(const ValueKey('startup_retry')))
              .autofocus,
          isTrue,
        );
        expect(find.bySemanticsLabel('Copy error code $code'), findsOneWidget);
        semantics.dispose();
      });
    }
    for (final lost in [false, true]) {
      testWidgets('200% 320x480 scrolls all content: $lost $brightness', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(320, 480);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await _pump(
          tester,
          reason: lost ? 'missing_key' : 'key_store_unreadable',
          brightness: brightness,
          scale: 2,
          attempts: 3,
        );
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.byType(IconButton));
        await tester.pumpAndSettle();
        expect(
          tester.getBottomRight(find.byType(IconButton)).dy,
          lessThanOrEqualTo(480),
        );
        if (lost) {
          await tester.ensureVisible(find.text('Start fresh on this device…'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Start fresh on this device…'));
          await tester.pumpAndSettle();
          expect(find.text('Start fresh on this device?'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      });
    }
  }

  testWidgets(
    'lost retry swaps emphasis, notice receives focus; unknown waits for 3',
    (tester) async {
      await _pump(tester, reason: 'missing_key', attempts: 2);
      expect(
        find.text(
          "Still locked after 2 attempts. Trying again won't fix this.",
        ),
        findsOneWidget,
      );
      final fresh = tester.widget<CtaButton>(
        find.byKey(const ValueKey('startup_fresh')),
      );
      expect(fresh.variant, CtaVariant.primary);
      expect(
        tester
            .widget<CtaButton>(find.byKey(const ValueKey('startup_retry')))
            .autofocus,
        isFalse,
      );
      expect(FocusManager.instance.primaryFocus?.context?.widget, isA<Focus>());
      await _pump(tester, errorCode: 'async_read_failed', attempts: 2);
      expect(find.textContaining('Still failing'), findsNothing);
      await _pump(tester, errorCode: 'async_read_failed', attempts: 3);
      expect(
        find.textContaining('Still failing after 3 attempts.'),
        findsOneWidget,
      );
      expect(find.text('Start fresh on this device…'), findsNothing);
    },
  );

  for (final guest in [true, false]) {
    testWidgets('consent is truthful for guest=$guest and Escape cancels', (
      tester,
    ) async {
      var sets = 0;
      await _pump(
        tester,
        reason: 'missing_key',
        guest: guest,
        fresh: () async {
          sets++;
          return true;
        },
      );
      await tester.tap(find.text('Start fresh on this device…'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          guest
              ? 'Chats synced to your account, after you sign in'
              : 'Chats synced to your account, downloaded again',
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          'Anything in a backup: restore it in Settings › Backup & Restore',
        ),
        findsOneWidget,
      );
      final buttons = tester
          .widgetList<AppDialogButton>(find.byType(AppDialogButton))
          .toList();
      expect(buttons.map((b) => b.variant), [
        AppDialogButtonVariant.ghost,
        AppDialogButtonVariant.destructive,
      ]);
      expect(buttons.first.autofocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(sets, 0);
      expect(logs, contains(contains('event=ui.startup_fresh.observed')));
      expect(logs, contains(contains('event=ui.startup_fresh.cancelled')));
    });
  }

  testWidgets(
    'confirmation waits for preservation and disables competing actions',
    (tester) async {
      var sets = 0;
      var restarts = 0;
      final done = Completer<bool>();
      await _pump(
        tester,
        reason: 'missing_key',
        retry: () => restarts++,
        fresh: () {
          sets++;
          return done.future;
        },
      );
      await tester.tap(find.text('Start fresh on this device…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start fresh'));
      await tester.pumpAndSettle();
      expect(sets, 1);
      expect(restarts, 0);
      expect(find.text('Setting old data aside…'), findsOneWidget);
      expect(
        tester
            .widget<CtaButton>(find.byKey(const ValueKey('startup_retry')))
            .onPressed,
        isNull,
      );
      expect(
        tester.widget<TextButton>(find.byType(TextButton)).onPressed,
        isNull,
      );
      expect(logs, contains(contains('event=ui.startup_fresh.started')));
      done.complete(true);
      await tester.pumpAndSettle();
      expect(restarts, 1);
    },
  );

  for (final throws in [false, true]) {
    testWidgets('set-aside failure remains usable and logged; throws=$throws', (
      tester,
    ) async {
      var restarts = 0;
      await _pump(
        tester,
        reason: 'missing_key',
        retry: () => restarts++,
        fresh: () async {
          if (throws) throw StateError('fixture failure');
          return false;
        },
      );
      await tester.tap(find.text('Start fresh on this device…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start fresh'));
      await tester.pumpAndSettle();
      expect(restarts, 0);
      expect(
        find.textContaining("Couldn't move the old data aside"),
        findsOneWidget,
      );
      expect(
        find.textContaining('local_data_set_aside_failed', findRichText: true),
        findsOneWidget,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.startup_fresh.failed'),
            contains('errorCode=local_data_set_aside_failed'),
          ),
        ),
      );
      if (throws) {
        expect(logs, contains(contains('errorRuntimeType=StateError')));
      }
      expect(
        tester.widget<TextButton>(find.byType(TextButton)).onPressed,
        isNotNull,
      );
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(restarts, 1);
      await tester.tap(find.text('Share diagnostic log'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
    });
  }

  testWidgets(
    'slow switches after 120s; never offers retry; logs both stages',
    (tester) async {
      await _pump(tester, slow: true);
      expect(find.text('Try again'), findsNothing);
      expect(find.byType(IconButton), findsNothing);
      await tester.pump(const Duration(seconds: 119));
      expect(find.textContaining('much longer'), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining('Close UnboundChat'), findsOneWidget);
      expect(find.text('Share diagnostic log'), findsOneWidget);
      expect(
        find.textContaining('startup_slow · local_data', findRichText: true),
        findsOneWidget,
      );
      expect(logs, contains(contains('event=ui.startup_slow.observed')));
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.startup_slow.degraded'),
            contains('step=local_data'),
            contains('elapsedMs='),
          ),
        ),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final reason in ['missing_key', null]) {
    testWidgets('restart required offers Close and no retry: $reason', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      var closes = 0;
      var retries = 0;
      var freshStarts = 0;
      await _pump(
        tester,
        reason: reason,
        restartRequired: true,
        close: () => closes++,
        retry: () => retries++,
        fresh: () async {
          freshStarts++;
          return true;
        },
      );
      expect(find.text('Close and reopen UnboundChat'), findsOneWidget);
      expect(
        find.text(
          "UnboundChat couldn't read your sign-in from this device's secure "
          "storage. Trying again inside the app can't fix this. Closing the "
          'app completely and opening it again starts over.',
        ),
        findsOneWidget,
      );
      expect(find.text('Nothing has been deleted'), findsOneWidget);
      expect(
        find.text("UnboundChat doesn't delete data when it can't start."),
        findsOneWidget,
      );
      expect(
        find.text(
          'If this screen comes back, restart your device. If it still '
          'happens, share the diagnostic log with the developer.',
        ),
        findsOneWidget,
      );
      expect(find.text('Then open UnboundChat again.'), findsOneWidget);
      expect(find.text('How to close it'), findsNothing);
      expect(find.text('Try again'), findsNothing);
      expect(find.byKey(const ValueKey('startup_retry')), findsNothing);
      expect(find.text('Start fresh on this device…'), findsNothing);
      expect(find.byKey(const ValueKey('startup_fresh')), findsNothing);
      expect(find.text('Share diagnostic log'), findsOneWidget);
      expect(
        find.textContaining(reason ?? 'startup_failed', findRichText: true),
        findsOneWidget,
      );
      final cta = find.byKey(const ValueKey('startup_close_app'));
      final button = tester.widget<CtaButton>(cta);
      expect(button.label, 'Close UnboundChat');
      expect(button.variant, CtaVariant.primary);
      expect(button.icon, AppIcons.close);
      expect(button.autofocus, isTrue);
      expect(
        logs,
        contains(
          allOf(
            contains(
              reason == null
                  ? 'event=ui.startup_failure.observed'
                  : 'event=ui.startup_database.failed',
            ),
            contains('step=local_data'),
          ),
        ),
      );
      await tester.tap(cta);
      await tester.pump();
      expect(closes, 1);
      expect(retries, 0);
      expect(freshStarts, 0);
      expect(logs, isNot(contains(contains('event=ui.startup_retry.started'))));
    });
  }

  for (final width in [390.0, 820.0]) {
    testWidgets('restart required on iOS shows steps, no Close: $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final semantics = tester.ensureSemantics();
      var closes = 0;
      var retries = 0;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        await _pump(
          tester,
          restartRequired: true,
          close: () => closes++,
          retry: () => retries++,
        );
        const steps =
            'Swipe up from the bottom edge and pause to see your open apps '
            '(on an iPhone with a Home button, double-press it). Then swipe '
            'UnboundChat up and open it again.';
        expect(find.text('Close and reopen UnboundChat'), findsOneWidget);
        expect(find.text('Nothing has been deleted'), findsOneWidget);
        expect(find.text('How to close it'), findsOneWidget);
        expect(find.text(steps), findsOneWidget);
        expect(
          find.bySemanticsLabel('How to close it. $steps'),
          findsOneWidget,
        );
        expect(
          find.textContaining('If this screen comes back'),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('startup_close_app')), findsNothing);
        expect(find.text('Close UnboundChat'), findsNothing);
        expect(find.text('Then open UnboundChat again.'), findsNothing);
        expect(find.text('Try again'), findsNothing);
        expect(find.byKey(const ValueKey('startup_retry')), findsNothing);
        expect(logs, contains(contains('event=ui.startup_failure.observed')));
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(closes, 0);
        expect(retries, 0);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
      semantics.dispose();
    });
  }

  testWidgets('copy contains code and build; keyboard Try again logs attempt', (
    tester,
  ) async {
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    var retries = 0;
    await _pump(tester, retry: () => retries++);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(retries, 1);
    expect(logs, contains(contains('event=ui.startup_retry.started')));
    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    expect(clipboard, 'startup_failed · 1.5.198 (583)');
    expect(find.text('Error code copied'), findsOneWidget);
    expect(logs, contains(contains('event=ui.startup_code_copy.ok')));
  });

  testWidgets('clipboard platform failure has stable exported diagnostics', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          throw PlatformException(code: 'fixture');
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await _pump(tester);
    await tester.tap(find.byType(IconButton));
    await tester.pumpAndSettle();
    expect(
      logs,
      contains(
        allOf(
          contains('event=ui.startup_code_copy.failed'),
          contains('errorCode=startup_code_copy_failed'),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
  });
  for (final width in [360.0, 599.0, 600.0, 1280.0]) {
    testWidgets(
      'width $width preserves primary traversal and platform log label',
      (tester) async {
        tester.view.physicalSize = Size(width, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        PlatformUI.debugIsDesktopOverride = width >= 600;
        var retries = 0;
        await _pump(tester, reason: 'missing_key', retry: () => retries++);
        final primary = find.byKey(const ValueKey('startup_retry'));
        final secondary = find.byKey(const ValueKey('startup_fresh'));
        if (width >= 600) {
          expect(
            tester.getTopLeft(primary).dx,
            greaterThan(tester.getTopLeft(secondary).dx),
          );
          expect(find.text('Save diagnostic log'), findsOneWidget);
        } else {
          expect(
            tester.getTopLeft(primary).dy,
            lessThan(tester.getTopLeft(secondary).dy),
          );
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(retries, 1);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.text('Start fresh on this device?'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(
          find.text('Start fresh on this device?'),
          findsNothing,
          reason: 'Cancel must have the default dialog focus',
        );
      },
    );
  }

  testWidgets('slow long at 200% scrolls the log and code together', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await _pump(tester, slow: true, scale: 2);
    await tester.pump(const Duration(seconds: 120));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.byType(IconButton));
    await tester.pumpAndSettle();
    expect(
      tester.getBottomRight(find.byType(IconButton)).dy,
      lessThanOrEqualTo(480),
    );
    expect(find.text('Try again'), findsNothing);
  });
  testWidgets('package-info failure is diagnosed without blocking recovery', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: StartupRetryBoundary(
            onRetry: () {},
            packageInfoLoader: () async =>
                throw StateError('fixture version unavailable'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Try again'), findsOneWidget);
    expect(
      logs,
      contains(
        allOf(
          contains('event=ui.startup_version.degraded'),
          contains('errorCode=startup_version_unavailable'),
          contains('errorRuntimeType=StateError'),
        ),
      ),
    );
  });

  testWidgets('retiring the view cancels a hung version observation', (
    tester,
  ) async {
    final pending = Completer<PackageInfo>();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: StartupRetryBoundary(
            onRetry: () {},
            packageInfoLoader: () => pending.future,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(
      logs,
      contains(
        allOf(
          contains('event=performance.bounded_operation.cancelled'),
          contains('reason=startup_view_retired'),
        ),
      ),
    );
  });
  testWidgets(
    'desktop recovery is static even when ambient motion is enabled',
    (tester) async {
      AppMotionFx.debugAmbientLoopsEnabled = true;
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await _pump(tester, reducedMotion: false, settle: false);
      await tester.pump(const Duration(seconds: 1));
      tester.binding.debugAssertNoTransientCallbacks(
        'Startup must remain static',
      );
      final settled = await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 2),
      );
      expect(settled, lessThan(20));
      expect(find.text('Try again'), findsOneWidget);
    },
  );
}
