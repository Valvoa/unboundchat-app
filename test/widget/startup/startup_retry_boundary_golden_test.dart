// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/onboarding/presentation/widgets/startup_retry_boundary.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(
    () => PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'test.unboundchat',
      version: '1.5.198',
      buildNumber: '583',
      buildSignature: '',
    ),
  );
  for (final (name, platform, brightness, wide) in [
    ('en_light_phone', TargetPlatform.android, Brightness.light, false),
    ('en_dark_phone', TargetPlatform.android, Brightness.dark, false),
    ('ios_en_light_phone', TargetPlatform.iOS, Brightness.light, false),
    ('en_light_desktop', TargetPlatform.android, Brightness.light, true),
  ]) {
    testWidgets('restart_required $name', (tester) async {
      final factor = wide
          ? DesignGoldenFormFactor.desktop
          : DesignGoldenFormFactor.mobile;
      prepareDesignGoldenViewport(tester, factor);
      tester.view.physicalSize =
          (wide ? const Size(1280, 800) : const Size(360, 780)) * 2;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      debugDefaultTargetPlatformOverride = platform;
      try {
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: factor,
          home: StartupRetryBoundary(
            step: 'auth_restore',
            restartRequired: true,
            onCloseApp: () {},
            onRetry: () {},
          ),
        );
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/startup_restart_required_$name.png'),
        );
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
  for (final locale in ['en', 'ru']) {
    for (final brightness in Brightness.values) {
      for (final wide in [false, true]) {
        for (final variant in [
          'slow',
          'slow_long',
          'lost_key',
          'lost_retried',
          'dialog',
          'working',
          'fresh_failed',
          'other',
          'other_retried',
          'export',
          'account_dialog',
          'restore_previous',
          'restore_unavailable',
        ]) {
          testWidgets(
            '$variant $locale ${brightness.name} ${wide ? 'desktop' : 'phone'}',
            (tester) async {
              final factor = wide
                  ? DesignGoldenFormFactor.desktop
                  : DesignGoldenFormFactor.mobile;
              prepareDesignGoldenViewport(tester, factor);
              tester.view.physicalSize =
                  (wide ? const Size(1280, 800) : const Size(360, 780)) * 2;
              final locked = [
                'lost_key',
                'lost_retried',
                'dialog',
                'working',
                'fresh_failed',
                'account_dialog',
              ].contains(variant);
              final slow = variant.startsWith('slow');
              final working = Completer<bool>();
              await pumpDesignGolden(
                tester,
                brightness: brightness,
                formFactor: factor,
                locale: Locale(locale),
                home: Builder(
                  builder: (context) {
                    final l = AppLocalizations.of(context)!;
                    return StartupRetryBoundary(
                      isSlow: slow,
                      reason: locked ? 'missing_key' : null,
                      errorCode: variant == 'restore_previous'
                          ? 'database_restore_previous_database_available'
                          : variant == 'restore_unavailable'
                          ? 'database_restore_recovery_unavailable'
                          : 'async_read_failed',
                      body: variant.startsWith('restore_')
                          ? l.restoreFailed(l.agentFailureRecoveryRetryLater)
                          : null,
                      databaseFailure: locked
                          ? DatabaseEncryptionException(
                              'synthetic golden',
                              reason: DatabaseEncryptionReason.missingKey,
                              identity: variant == 'account_dialog'
                                  ? LocalDataIdentity.authenticated(
                                      'synthetic-account',
                                    )
                                  : const LocalDataIdentity.guest(),
                            )
                          : null,
                      failedAttempts: variant == 'lost_retried'
                          ? 2
                          : variant == 'other_retried'
                          ? 3
                          : 1,
                      onRetry: () {},
                      onStartFresh: () => variant == 'working'
                          ? working.future
                          : Future.value(false),
                    );
                  },
                ),
              );
              if (variant == 'slow_long') {
                await tester.pump(const Duration(seconds: 120));
                await tester.pump();
              }
              if ([
                'dialog',
                'account_dialog',
                'working',
                'fresh_failed',
              ].contains(variant)) {
                await tester.tap(
                  find.text(
                    locale == 'en'
                        ? 'Start fresh on this device…'
                        : 'Начать заново на этом устройстве…',
                  ),
                );
                await tester.pumpAndSettle();
                if (variant == 'working' || variant == 'fresh_failed') {
                  await tester.tap(
                    find.text(locale == 'en' ? 'Start fresh' : 'Начать заново'),
                  );
                  await tester.pumpAndSettle();
                }
              }
              if (variant == 'export') {
                final l = AppLocalizations.of(
                  tester.element(find.byType(StartupRetryBoundary)),
                )!;
                await tester.tap(
                  find.text(wide ? l.startupSaveLog : l.startupShareLog),
                );
                await tester.pumpAndSettle();
              }
              expect(tester.takeException(), isNull);
              final legacy =
                  locale == 'en' &&
                  !wide &&
                  ['lost_key', 'other', 'dialog'].contains(variant);
              final name = legacy
                  ? 'startup_${variant}_${brightness.name}_phone'
                  : 'startup_${variant}_${locale}_${brightness.name}_${wide ? 'desktop' : 'phone'}';
              await expectLater(
                find.byType(MaterialApp),
                matchesGoldenFile('goldens/$name.png'),
              );
            },
          );
        }
      }
    }
  }
}
