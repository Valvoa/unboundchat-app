// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/security_privacy_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/audio/audio_cue_service.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

void main() {
  for (final paidReminders in [true, false]) {
    testWidgets('saved privacy OFF remains accessible without Pro '
        'paidReminders=$paidReminders', (tester) async {
      PaywallCopy.debugShowPaidFeatureRemindersOverride = paidReminders;
      addTearDown(
        () => PaywallCopy.debugShowPaidFeatureRemindersOverride = null,
      );
      SharedPreferences.setMockInitialValues({'privacy_zdr_enabled': true});
      final preferences = await SharedPreferences.getInstance();
      final container = ProviderContainer(
        overrides: [
          // Catalog recovery now observes the offline re-probe monitor even
          // with a fixed catalog. Privacy persistence needs no native polling.
          connectivityStreamProvider.overrideWith(
            (_) => Stream.value(NetworkStatus.online),
          ),
          localDataSharedPreferencesProvider(
            const LocalDataIdentity.guest(),
          ).overrideWithValue(Future.value(preferences)),
          entitlementAccessProvider.overrideWithValue(
            const EntitlementAccessState(
              pro: EntitlementDecision.denied,
              sync: EntitlementDecision.denied,
            ),
          ),
          featureUnlockedProvider(
            PremiumFeature.zeroDataRetention,
          ).overrideWithValue(false),
          modelsNotifierProvider.overrideWith(_FixedModels.new),
          audioCueServiceProvider.overrideWithValue(_SilentCue()),
        ],
      );
      addTearDown(container.dispose);
      await container.read(privacySettingsProvider.notifier).waitForLoad();
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: securityPrivacySectionTiles()[1]),
          ),
        ),
      );
      final row = find.byType(SettingsToggleRow);
      expect(
        row,
        findsOneWidget,
        reason: 'A saved privacy choice cannot become an inaccessible paywall.',
      );
      expect(tester.widget<SettingsToggleRow>(row).value, isTrue);
      expect(tester.widget<SettingsToggleRow>(row).onChanged, isNotNull);
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(container.read(privacySettingsProvider).zdrEnabled, isFalse);
      expect(preferences.getBool('privacy_zdr_enabled'), isFalse);
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets('failed saved privacy OFF offers explicit retry without Pro', (
    tester,
  ) async {
    PaywallCopy.debugShowPaidFeatureRemindersOverride = true;
    addTearDown(() => PaywallCopy.debugShowPaidFeatureRemindersOverride = null);
    SharedPreferences.setMockInitialValues({});
    final preferences = _RefusingOffPreferences();
    final container = ProviderContainer(
      overrides: [
        connectivityStreamProvider.overrideWith(
          (_) => Stream.value(NetworkStatus.online),
        ),
        localDataSharedPreferencesProvider(
          const LocalDataIdentity.guest(),
        ).overrideWithValue(Future.value(preferences)),
        entitlementAccessProvider.overrideWithValue(
          const EntitlementAccessState(
            pro: EntitlementDecision.denied,
            sync: EntitlementDecision.denied,
          ),
        ),
        featureUnlockedProvider(
          PremiumFeature.zeroDataRetention,
        ).overrideWithValue(false),
        modelsNotifierProvider.overrideWith(_FixedModels.new),
        audioCueServiceProvider.overrideWithValue(_SilentCue()),
      ],
    );
    addTearDown(container.dispose);
    await container.read(privacySettingsProvider.notifier).waitForLoad();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: securityPrivacySectionTiles()[1]),
        ),
      ),
    );
    await tester.tap(find.byType(SettingsToggleRow));
    await tester.pumpAndSettle();
    expect(preferences.value, isTrue);
    expect(
      container.read(privacySettingsProvider).resolution,
      PrivacyPolicyResolution.failed,
    );
    final retry = AppLocalizations.of(
      tester.element(find.byType(Scaffold)),
    )!.retry;
    expect(
      find.text(retry),
      findsOneWidget,
      reason: 'Failed explicit OFF must remain recoverable without buying Pro.',
    );
    preferences.acknowledge = true;
    await tester.tap(find.text(retry));
    await tester.pumpAndSettle();
    expect(preferences.value, isFalse);
    expect(container.read(privacySettingsProvider).isResolved, isTrue);
    expect(tester.takeException(), isNull);
  });
}

class _FixedModels extends ModelsNotifier {
  @override
  ModelsState build() {
    super.build();
    return const ModelsState();
  }

  @override
  Future<void> fetchModels({
    bool forceRefresh = false,
    bool isAppStart = false,
  }) async {}
}

class _SilentCue extends AudioCueService {
  @override
  Future<void> playToggle() async {}
}

class _RefusingOffPreferences implements SharedPreferences {
  bool value = true;
  bool acknowledge = false;
  @override
  bool? getBool(String key) => key == 'privacy_zdr_enabled' ? value : null;
  @override
  String? getString(String key) => null;
  @override
  Future<bool> setBool(String key, bool proposed) async {
    if (!acknowledge) return false;
    value = proposed;
    return true;
  }

  @override
  Future<void> reload() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
