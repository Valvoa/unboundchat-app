// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show AsyncData, Consumer;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/anon_account_setup_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/auth_method_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/email_auth_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/recovery_phrase_entry_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/anon_email_display_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_hero.dart';
import 'package:unboundchat/features/settings/presentation/widgets/recovery_phrase_confirm_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'package:unboundchat/services/sync/sync_providers.dart'
    show isAnonymousSyncAccountProvider;
import 'package:unboundchat/features/subscription/presentation/widgets/subscription_api_key_required_sheet.dart';
import 'package:unboundchat/features/subscription/presentation/screens/device_management_screen.dart';
import 'package:unboundchat/features/subscription/data/providers/device_management_provider.dart';
import 'package:unboundchat/features/tip_jar/data/tip_jar_repository.dart';
import 'package:unboundchat/features/tip_jar/data/tip_product.dart';
import 'package:unboundchat/features/tip_jar/presentation/providers/tip_jar_providers.dart';
import 'package:unboundchat/features/tip_jar/presentation/screens/tip_jar_sheet.dart';
import 'package:unboundchat/services/anon_auth/anon_auth_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/auth/sync_sign_in_service.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/mock_settings_sync_controller.dart';
import '../../helpers/test_app.dart';

const _phrase = [
  'abandon',
  'ability',
  'able',
  'about',
  'above',
  'absent',
  'absorb',
  'abstract',
  'absurd',
  'abuse',
  'access',
  'accident',
];

class _FixedCreation extends AnonAccountCreationNotifier {
  @override
  AnonAccountCreationState build() =>
      const AnonAccountCreationState(phrase: _phrase);

  @override
  void generatePhrase() {}
}

class _TipRepository extends Mock implements TipJarRepository {}

enum _BrowserSurface {
  authGoogleLinkRefused,
  authGoogleLinkUnconfirmed,
  authGoogleSignInExpired,
  authGoogleSignInFinishing,
}

void _browserGolden(
  _BrowserSurface surface,
  Brightness brightness,
  DesignGoldenFormFactor formFactor, {
  bool rtl = false,
}) {
  final name =
      '${surface.name}_${brightness.name}_${formFactor.name}${rtl ? '_rtl' : ''}';
  testWidgets('$name golden', (tester) async {
    prepareDesignGoldenViewport(tester, formFactor);
    final settings = MockSettingsSyncController();
    when(settings.signInWithGoogle).thenAnswer((_) async {
      if (surface == _BrowserSurface.authGoogleSignInExpired) {
        return const SettingsSyncAuthResult(
          success: false,
          errorCode: AppErrorCode.syncAuthCallbackTimedOut,
          isNewUser: false,
        );
      }
      final request = AuthBrowserFallbackRequest.current!;
      request.onFallback((
        unconfirmed: surface == _BrowserSurface.authGoogleLinkUnconfirmed,
        copyPendingSignInLink: () async => AuthBrowserCopyResult.copied,
      ));
      if (surface == _BrowserSurface.authGoogleSignInFinishing) {
        request.onCallbackSelected!();
      }
      return Completer<SettingsSyncAuthResult>().future;
    });
    await pumpDesignGolden(
      tester,
      home: rtl
          ? const Directionality(
              textDirection: TextDirection.rtl,
              child: AuthMethodScreen(),
            )
          : const AuthMethodScreen(),
      brightness: brightness,
      formFactor: formFactor,
      overrides: [settingsSyncControllerProvider.overrideWithValue(settings)],
    );
    await tester.tap(find.text('Continue with Google'));
    await tester.pump();
    await tester.pump();
    await expectLater(
      find.byType(AuthMethodScreen),
      matchesGoldenFile('goldens/$name.png'),
    );
  });
}

const _tips = [
  TipProduct(
    tier: TipTier.small,
    storeProduct: BillingProduct(
      'tip.small',
      'Coffee',
      'Coffee',
      1.99,
      '€1.99',
      'EUR',
    ),
  ),
  TipProduct(
    tier: TipTier.medium,
    storeProduct: BillingProduct(
      'tip.medium',
      'Lunch',
      'Lunch',
      4.99,
      '€4.99',
      'EUR',
    ),
  ),
  TipProduct(
    tier: TipTier.large,
    storeProduct: BillingProduct(
      'tip.large',
      'Dinner',
      'Dinner',
      9.99,
      '€9.99',
      'EUR',
    ),
  ),
];

enum _Surface {
  authMethod,
  anonOptions,
  anonEmail,
  emailSignin,
  emailCreate,
  anonHidden,
  anonRevealed,
  recoveryEntry,
  recoveryConfirm,
  subscriptionKey,
  devices,
  tipChoose,
  tipThanks,
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async => initTestPreferences());

  for (final surface in [
    _BrowserSurface.authGoogleLinkRefused,
    _BrowserSurface.authGoogleLinkUnconfirmed,
  ]) {
    for (final brightness in Brightness.values) {
      for (final formFactor in DesignGoldenFormFactor.values) {
        _browserGolden(surface, brightness, formFactor);
      }
    }
  }
  _browserGolden(
    _BrowserSurface.authGoogleLinkRefused,
    Brightness.light,
    DesignGoldenFormFactor.mobile,
    rtl: true,
  );
  _browserGolden(
    _BrowserSurface.authGoogleLinkUnconfirmed,
    Brightness.light,
    DesignGoldenFormFactor.mobile,
    rtl: true,
  );
  _browserGolden(
    _BrowserSurface.authGoogleSignInExpired,
    Brightness.light,
    DesignGoldenFormFactor.desktop,
  );

  _browserGolden(
    _BrowserSurface.authGoogleSignInFinishing,
    Brightness.light,
    DesignGoldenFormFactor.mobile,
  );

  for (final (brightness, language) in [
    (Brightness.light, 'en'),
    (Brightness.dark, 'en'),
    (Brightness.light, 'fr'),
    (Brightness.light, 'el'),
    (Brightness.light, 'ar'),
  ]) {
    testWidgets(
      'Cloud Sync scope at 320 dp and double text ${brightness.name} $language',
      (tester) async {
        const mobile = DesignGoldenFormFactor.mobile;
        prepareDesignGoldenViewport(tester, mobile);
        tester.view.physicalSize = const Size(640, 1520);
        final locale = Locale(language);
        final l10n = lookupAppLocalizations(locale);
        await pumpDesignGolden(
          tester,
          home: Scaffold(
            body: ListView(
              children: [
                SyncHero(
                  enabled: false,
                  busy: false,
                  status: l10n.syncNotConfigured,
                  onSyncNow: () {},
                  showAccountScope: true,
                ),
              ],
            ),
          ),
          locale: locale,
          brightness: brightness,
          formFactor: mobile,
          textScale: 2,
        );
        final scope = find.text(l10n.legacyGuestWorkspaceSyncAccountScope);
        expect(
          tester.renderObject<RenderParagraph>(scope).didExceedMaxLines,
          isFalse,
        );
        expect(tester.getRect(scope).left, greaterThanOrEqualTo(0));
        expect(tester.getRect(scope).right, lessThanOrEqualTo(320));
        expect(find.text(l10n.syncNow).hitTestable(), findsOneWidget);
        if (language == 'en') {
          await expectLater(
            find.byType(SyncHero),
            matchesGoldenFile(
              'goldens/anonCloudSync_${brightness.name}_mobile.png',
            ),
          );
        }
      },
    );
  }

  for (final (anonymous, enabled, language) in [
    (true, false, 'en'),
    (true, true, 'en'),
    (false, false, 'en'),
    (true, false, 'fr'),
    (true, false, 'el'),
    (true, false, 'ar'),
    (true, null, 'en'),
  ]) {
    testWidgets(
      'Guest sync scope anonymous=$anonymous enabled=$enabled $language',
      (tester) async {
        const mobile = DesignGoldenFormFactor.mobile;
        prepareDesignGoldenViewport(tester, mobile);
        final narrow = language != 'en';
        final lines = <String>[];
        if (enabled == null) {
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
        }
        final locale = Locale(language);
        final l10n = lookupAppLocalizations(locale);
        if (narrow) tester.view.physicalSize = const Size(640, 1520);
        await pumpDesignGolden(
          tester,
          home: Consumer(
            builder: (context, ref, _) => Scaffold(
              body: TextButton(
                onPressed: () =>
                    showLegacyGuestSyncConfirmation(context: context, ref: ref),
                child: const Text('Import'),
              ),
            ),
          ),
          locale: locale,
          textScale: narrow ? 2 : 1,
          brightness: Brightness.light,
          formFactor: mobile,
          retry: (_, _) => null,
          overrides: [
            isAnonymousSyncAccountProvider.overrideWithValue(anonymous),
            syncUnlockEnablementProvider.overrideWith((_) async {
              if (enabled == null) throw StateError('unreadable choice');
              return enabled
                  ? SyncUnlockEnablement.enabled
                  : SyncUnlockEnablement.disabled;
            }),
          ],
        );
        await tester.tap(find.text('Import'));
        await tester.pumpAndSettle();
        expect(find.text(l10n.legacyGuestWorkspaceSyncTitle), findsOneWidget);
        final scope = find.textContaining(
          l10n.legacyGuestWorkspaceSyncAccountScope,
        );
        if (narrow) {
          expect(
            tester.renderObject<RenderParagraph>(scope).didExceedMaxLines,
            isFalse,
          );
          expect(tester.getRect(scope).left, greaterThanOrEqualTo(0));
          expect(tester.getRect(scope).right, lessThanOrEqualTo(320));
          await Scrollable.ensureVisible(tester.element(scope), alignment: 1);
          await tester.pumpAndSettle();
          expect(tester.getBottomLeft(scope).dy, lessThanOrEqualTo(760));
          expect(find.text(l10n.syncNow).hitTestable(), findsOneWidget);
          expect(find.text(l10n.keepLocal).hitTestable(), findsOneWidget);
        } else if (enabled == null) {
          expect(scope, findsOneWidget);
          expect(lines, contains(contains('phase=read_sync_choice')));
        } else if (anonymous && !enabled) {
          expect(
            l10n.legacyGuestWorkspaceSyncAccountScope,
            'Sync Now turns on Cloud Sync for this whole account: chats, projects, skills, memories, workspace files, settings, API keys and more. Contents are encrypted on this device before upload; usage and cost records are not.',
          );
          expect(scope, findsOneWidget);
          await expectLater(
            find.byType(AlertDialog),
            matchesGoldenFile('goldens/anonGuestSync_light_mobile.png'),
          );
        } else {
          expect(scope, findsNothing);
        }
      },
    );
  }

  testWidgets('auth method light phone RTL golden', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      home: const Directionality(
        textDirection: TextDirection.rtl,
        child: AuthMethodScreen(),
      ),
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
    );
    await expectLater(
      find.byType(AuthMethodScreen),
      matchesGoldenFile('goldens/authMethod_light_mobile_rtl.png'),
    );
  });

  for (final surface in _Surface.values) {
    for (final brightness in Brightness.values) {
      for (final formFactor in DesignGoldenFormFactor.values) {
        testWidgets(
          '${surface.name} ${brightness.name} ${formFactor.name} golden',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            final tipRepository = _TipRepository();
            when(
              () => tipRepository.purchase(_tips.first),
            ).thenAnswer((_) async => TipPurchaseResult.success);
            final overrides = <Override>[
              anonAccountCreationProvider.overrideWith(_FixedCreation.new),
              tipJarRepositoryProvider.overrideWithValue(tipRepository),
              tipProductsProvider.overrideWithValue(const AsyncData(_tips)),
              userDevicesProvider.overrideWithValue(
                const AsyncData([
                  DeviceInfo(
                    id: '1',
                    deviceId: 'pixel',
                    deviceName: 'Pixel 9 Pro',
                    platform: 'android',
                    isCurrentDevice: true,
                  ),
                  DeviceInfo(
                    id: '2',
                    deviceId: 'studio',
                    deviceName: 'Studio desktop',
                    platform: 'windows',
                  ),
                  DeviceInfo(
                    id: '3',
                    deviceId: 'thinkpad',
                    deviceName: 'ThinkPad X1',
                    platform: 'linux',
                  ),
                ]),
              ),
            ];
            final home = switch (surface) {
              _Surface.authMethod => const AuthMethodScreen(),
              _Surface.anonOptions => const AuthMethodScreen(),
              _Surface.anonEmail => const Scaffold(body: SizedBox.expand()),
              _Surface.emailSignin => const EmailAuthScreen(),
              _Surface.emailCreate => const EmailAuthScreen(
                initiallySignUp: true,
              ),
              _Surface.anonHidden ||
              _Surface.anonRevealed => const AnonAccountSetupScreen(),
              _Surface.recoveryEntry => const RecoveryPhraseEntryScreen(),
              _Surface.recoveryConfirm => const Scaffold(
                body: SizedBox.expand(),
              ),
              _Surface.subscriptionKey => const Scaffold(
                body: SizedBox.expand(),
              ),
              _Surface.devices => const DeviceManagementScreen(),
              _Surface.tipChoose || _Surface.tipThanks => const Scaffold(
                body: Align(
                  alignment: Alignment.bottomCenter,
                  child: TipJarSheet(),
                ),
              ),
            };
            await pumpDesignGolden(
              tester,
              home: home,
              brightness: brightness,
              formFactor: formFactor,
              overrides: overrides,
            );
            if (surface == _Surface.anonRevealed) {
              await tester.tap(find.text('Show'));
              await tester.pump();
            } else if (surface == _Surface.anonOptions) {
              await tester.tap(find.text('Anonymous Account'));
              await tester.pumpAndSettle();
            } else if (surface == _Surface.anonEmail) {
              unawaited(
                AnonEmailDisplayDialog.show(
                  tester.element(find.byType(Scaffold)),
                  'u-7f3k2q@anon.unboundchat.net',
                ),
              );
              await tester.pumpAndSettle();
            } else if (surface == _Surface.subscriptionKey) {
              unawaited(
                showAppSheet<void>(
                  context: tester.element(find.byType(Scaffold)),
                  builder: (_) => const SubscriptionApiKeyRequiredSheet(),
                ),
              );
              await tester.pumpAndSettle();
            } else if (surface == _Surface.tipThanks) {
              await tester.tap(find.text('€1.99'));
              await tester.pump();
            } else if (surface == _Surface.recoveryConfirm) {
              unawaited(
                showAppDialog<void>(
                  context: tester.element(find.byType(Scaffold)),
                  builder: (_) => RecoveryPhraseConfirmDialog(
                    phrase: _phrase,
                    random: Random(7),
                  ),
                ),
              );
              await tester.pumpAndSettle();
              final decoys = tester
                  .widgetList<Text>(find.byType(Text))
                  .map((widget) => widget.data)
                  .whereType<String>()
                  .where((text) => RegExp(r'^[a-z]+$').hasMatch(text))
                  .where((text) => !_phrase.contains(text))
                  .take(3);
              for (final word in decoys) {
                await tester.ensureVisible(find.text(word));
                await tester.tap(find.text(word));
                await tester.pump();
              }
              await tester.pumpAndSettle();
            }
            await expectLater(
              surface == _Surface.anonOptions ||
                      surface == _Surface.anonEmail ||
                      surface == _Surface.recoveryConfirm ||
                      surface == _Surface.subscriptionKey
                  ? find.byType(Overlay).first
                  : find.byType(home.runtimeType),
              matchesGoldenFile(
                'goldens/${surface.name}_${brightness.name}_${formFactor.name}.png',
              ),
            );
          },
        );
      }
    }
  }
}
