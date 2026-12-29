// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/settings/domain/entities/api_key.dart';
import 'package:unboundchat/features/settings/domain/repositories/api_key_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/update_dialog.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/features/tip_jar/data/tip_jar_repository.dart';
import 'package:unboundchat/features/tip_jar/data/tip_product.dart';
import 'package:unboundchat/features/tip_jar/presentation/providers/tip_jar_providers.dart';
import 'package:unboundchat/features/tip_jar/presentation/screens/tip_jar_sheet.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/update/update_info.dart';
import 'package:unboundchat/services/update/update_provider.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

import '../../helpers/test_app.dart';
import '../../scenarios/_harness/scenario_harness.dart';

const _marker = 'RAW_MARKER_8f1b';
const _yearlyPackage = BillingPackage(
  r'$rc_annual',
  BillingPeriod.annual,
  BillingProduct(
    'pro_subscription:yearly-plan',
    'Yearly Pro',
    'Yearly Pro',
    96,
    r'$96.00',
    'USD',
    subscriptionPeriod: 'P1Y',
  ),
);
const _tipProduct = TipProduct(
  tier: TipTier.small,
  storeProduct: BillingProduct(
    'tip.small',
    'Coffee tip',
    'Coffee tip',
    1.99,
    r'$1.99',
    'USD',
  ),
);

class _ErrorModelsNotifier extends ModelsNotifier {
  _ErrorModelsNotifier(this.error, {this.failure});

  final String error;
  final ModelCatalogFailure? failure;

  @override
  ModelsState build() {
    super.build();
    return ModelsState(error: error, failure: failure);
  }

  @override
  Future<void> fetchModels({
    bool forceRefresh = false,
    bool isAppStart = false,
  }) async {}
}

class _FakeApiKeyRepository implements ApiKeyRepository {
  _FakeApiKeyRepository({this.validationError});

  final ApiKeyValidationResult validationResult = const ApiKeyValidationError(
    _marker,
  );
  final Object? validationError;

  @override
  Future<void> deleteApiKey(ApiProvider provider) async {}

  @override
  Future<List<ApiKey>> getConfiguredKeys() async => const [];

  @override
  Future<String?> getApiKey(ApiProvider provider) async => null;

  @override
  Future<bool> hasApiKey(ApiProvider provider) async => false;

  @override
  Future<void> saveApiKey(ApiProvider provider, String key) async {}

  @override
  Future<ApiKeyValidationResult> validateApiKey(
    ApiProvider provider,
    String key,
  ) async {
    final error = validationError;
    if (error != null) {
      Error.throwWithStackTrace(error, StackTrace.current);
    }
    return validationResult;
  }
}

class _TestUpdateNotifier extends UpdateNotifier {
  _TestUpdateNotifier(this.initialState);

  final UpdateState initialState;

  @override
  UpdateState build() => initialState;
}

class _RestoreNotifier extends SubscriptionNotifier {
  _RestoreNotifier(this.result);

  final AppPurchaseResult result;

  @override
  Future<SubscriptionStatus> build() async => SubscriptionStatus.free();

  @override
  Future<AppPurchaseResult> restorePurchases() async => result;
}

class _MockSharedSubscriptionController extends Mock
    implements SharedSubscriptionController {}

class _MockTipJarRepository extends Mock implements TipJarRepository {}

void main() {
  final l10n = AppLocalizationsEn();
  late List<String> logLines;

  setUp(() async {
    await initTestPreferences();
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
    AppConfig.debugApplePureByokOverride = false;
    AppConfig.debugSubscriptionsEnabledOverride = true;
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    AppConfig.debugApplePureByokOverride = null;
    AppConfig.debugSubscriptionsEnabledOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
  });

  testWidgets('model load hides provider-assembled raw error and logs it', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          modelsNotifierProvider.overrideWith(
            () => _ErrorModelsNotifier(
              _marker,
              failure: ModelCatalogFailure.providerErrors,
            ),
          ),
        ],
        child: const ModelSelectionScreen(),
      ),
    );
    await tester.pump();

    expect(find.text(_marker), findsNothing);
    expect(find.text(l10n.couldNotLoadThisSection), findsOneWidget);
    expect(
      logLines.where((line) => line.contains('event=model.list_load.failed')),
      hasLength(1),
    );
    expect(
      logLines.where(
        (line) => line.contains('event=model.catalog_load.observed'),
      ),
      isEmpty,
    );
    expect(logLines.join(), contains('reason=provider_errors'));
    expect(
      logLines.join(),
      contains('errorCode=model_catalog_provider_errors'),
    );
    expect(logLines.join(), isNot(contains(_marker)));
  });

  testWidgets('missing API key is an actionable setup state, not an error', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          modelsNotifierProvider.overrideWith(
            () => _ErrorModelsNotifier(
              'No API key configured',
              failure: ModelCatalogFailure.missingApiKey,
            ),
          ),
        ],
        child: const ModelSelectionScreen(),
      ),
    );
    await tester.pump();

    expect(find.text('No API key configured'), findsNothing);
    expect(find.text(l10n.couldNotLoadThisSection), findsNothing);
    expect(find.text(l10n.setUpApiKey), findsOneWidget);
    expect(
      logLines.any((line) => line.contains('event=model.list_load.failed')),
      isFalse,
    );
  });

  testWidgets('missing-API-key branch survives a reworded error message', (
    tester,
  ) async {
    // The repository's diagnostic string is not a contract: rewording it must
    // not turn the setup affordance into a generic load error.
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          modelsNotifierProvider.overrideWith(
            () => _ErrorModelsNotifier(
              'Keine Zugangsdaten hinterlegt',
              failure: ModelCatalogFailure.missingApiKey,
            ),
          ),
        ],
        child: const ModelSelectionScreen(),
      ),
    );
    await tester.pump();

    expect(find.text('Keine Zugangsdaten hinterlegt'), findsNothing);
    expect(find.text(l10n.couldNotLoadThisSection), findsNothing);
    expect(find.text(l10n.setUpApiKey), findsOneWidget);
    expect(
      logLines.any((line) => line.contains('event=model.list_load.failed')),
      isFalse,
    );
    expect(
      ModelCatalogFailure.missingApiKey.errorCode,
      'model_catalog_missing_api_key',
    );
  });

  testWidgets('API-key validation error is localized and key-safe in logs', (
    tester,
  ) async {
    const secretMarker = 'sk-proj-RAW_MARKER_8f1b_secret';
    final repository = _FakeApiKeyRepository(
      validationError: StateError(secretMarker),
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [apiKeyRepositoryProvider.overrideWithValue(repository)],
        child: const ApiKeySetupScreen(provider: ApiProvider.openRouter),
      ),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'valid-test-key-123');
    await tester.tap(find.text(l10n.saveAndValidate));
    await tester.pump();

    expect(find.textContaining(secretMarker), findsNothing);
    // The field keeps the error visible after the warning toast disappears.
    expect(find.text(l10n.apiKeyValidationFailed), findsNWidgets(2));
    final validationLogs = logLines.where(
      (line) => line.contains('event=settings.api_key_validate.degraded'),
    );
    expect(validationLogs, hasLength(1));
    expect(validationLogs.single, isNot(contains(secretMarker)));
  });

  testWidgets('update dialog hides raw error and logs the displayed failure', (
    tester,
  ) async {
    final state = UpdateState(
      error: _marker,
      lastResult: UpdateCheckResult.available(
        updateInfo: UpdateInfo.fromLegacyAndroidJson({
          'version': '1.2.0',
          'build_number': 42,
          'download_url': 'https://example.com/update.exe',
        }),
        currentVersion: '1.1.0',
        currentBuildNumber: 41,
      ),
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          updateNotifierProvider.overrideWith(() => _TestUpdateNotifier(state)),
        ],
        child: Consumer(
          builder: (context, ref, _) => ElevatedButton(
            onPressed: () => showUpdateDialog(context, ref),
            child: const Text('show'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('show'));
    await tester.pump();

    expect(find.textContaining(_marker), findsNothing);
    expect(find.text(l10n.updateFailed(l10n.unknownError)), findsOneWidget);
    expect(
      logLines.where(
        (line) => line.contains('event=settings.update_dialog.failed'),
      ),
      hasLength(1),
    );
  });

  testWidgets('subscription load hides raw error behind localized copy', (
    tester,
  ) async {
    await pumpScreen(
      tester,
      child: const SubscriptionScreen(),
      overrides: [
        subscriptionStatusProvider.overrideWith(
          (_) => Stream<SubscriptionStatus>.error(
            StateError(_marker),
            StackTrace.current,
          ),
        ),
      ],
    );

    expect(find.textContaining(_marker), findsNothing);
    expect(find.text(l10n.failedToLoadSubscription), findsOneWidget);
    expect(
      logLines.where(
        (line) => line.contains('event=subscription.status_load.failed'),
      ),
      hasLength(1),
    );
    await drainAnimations(tester);
  });

  testWidgets('subscription restore hides RevenueCat failure detail', (
    tester,
  ) async {
    await pumpScreen(
      tester,
      child: const SubscriptionScreen(),
      overrides: [
        subscriptionStatusProvider.overrideWith(
          (_) => Stream.value(
            SubscriptionStatus.free(
              verification: EntitlementVerification.serverBilling,
            ),
          ),
        ),
        monthlyPackageProvider.overrideWith((_) async => null),
        yearlyPackageProvider.overrideWith((_) async => null),
        subscriptionNotifierProvider.overrideWith(
          () => _RestoreNotifier(const PurchaseFailure(_marker)),
        ),
      ],
    );
    await tester.pump(const Duration(seconds: 1));

    await tester.scrollUntilVisible(
      find.text(l10n.restorePurchases),
      400,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text(l10n.restorePurchases));
    await tester.pump();

    expect(find.textContaining(_marker), findsNothing);
    expect(find.text(l10n.purchaseFailed), findsOneWidget);
    expect(
      logLines.where(
        (line) => line.contains('event=subscription.restore_purchases.failed'),
      ),
      hasLength(1),
    );
    await drainAnimations(tester);
  });

  testWidgets('upgrade purchase and restore hide result messages', (
    tester,
  ) async {
    final controller = _MockSharedSubscriptionController();
    when(() => controller.isSignedIn).thenReturn(true);
    when(() => controller.purchase(_yearlyPackage)).thenAnswer(
      (_) async => SharedSubscriptionActionResult.fromService(
        const PurchaseFailure(_marker),
      ),
    );
    when(() => controller.restorePurchases()).thenAnswer(
      (_) async => SharedSubscriptionActionResult.fromService(
        const PurchaseFailure(_marker),
      ),
    );

    await pumpScreen(
      tester,
      child: const Scaffold(body: UpgradePromptSheet()),
      overrides: _upgradeOverrides(controller),
    );

    await tester.tap(
      find.text(l10n.subscribeYearly(_yearlyPackage.storeProduct.priceString)),
    );
    await tester.pump();
    expect(find.textContaining(_marker), findsNothing);
    expect(find.text(l10n.purchaseFailed), findsOneWidget);

    await tester.tap(find.text(l10n.restorePurchases));
    await tester.pump();
    expect(find.textContaining(_marker), findsNothing);
    expect(find.text(l10n.failedToLoadSubscription), findsOneWidget);
    await drainAnimations(tester);
  });

  testWidgets('tip load and purchase failures never render raw markers', (
    tester,
  ) async {
    final repository = _MockTipJarRepository();
    when(repository.loadProducts).thenThrow(StateError(_marker));

    await pumpScreen(
      tester,
      child: const Scaffold(body: TipJarSheet()),
      overrides: [tipJarRepositoryProvider.overrideWithValue(repository)],
    );
    expect(find.textContaining(_marker), findsNothing);
    expect(find.text(l10n.tipJarLoadFailed), findsOneWidget);

    when(repository.loadProducts).thenAnswer((_) async => [_tipProduct]);
    when(() => repository.purchase(_tipProduct)).thenThrow(StateError(_marker));
    final container = ProviderScope.containerOf(
      tester.element(find.byType(TipJarSheet)),
    );
    container.invalidate(tipProductsProvider);
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text(l10n.tipJarTierSmall));
    await tester.pump();

    expect(find.textContaining(_marker), findsNothing);
    expect(find.text(l10n.tipJarPurchaseFailed), findsOneWidget);
    expect(
      logLines.where(
        (line) => line.contains('event=subscription.tip_purchase.failed'),
      ),
      hasLength(1),
    );
    await drainAnimations(tester);
  });

  testWidgets('cancelled tip shows no failure and emits no error event', (
    tester,
  ) async {
    final repository = _MockTipJarRepository();
    when(repository.loadProducts).thenAnswer((_) async => [_tipProduct]);
    when(
      () => repository.purchase(_tipProduct),
    ).thenAnswer((_) async => TipPurchaseResult.cancelled);

    await pumpScreen(
      tester,
      child: const Scaffold(body: TipJarSheet()),
      overrides: [tipJarRepositoryProvider.overrideWithValue(repository)],
    );
    await tester.tap(find.text(l10n.tipJarTierSmall));
    await tester.pump();

    expect(find.text(l10n.tipJarPurchaseFailed), findsNothing);
    expect(
      logLines.any(
        (line) => line.contains('event=subscription.tip_purchase.failed'),
      ),
      isFalse,
    );
    await drainAnimations(tester);
  });
}

List<Override> _upgradeOverrides(SharedSubscriptionController controller) {
  return [
    hasAnyApiKeyProvider.overrideWith((_) async => true),
    sharedSubscriptionControllerProvider.overrideWithValue(controller),
    sharedMonthlyPackageProvider.overrideWith((_) async => null),
    sharedYearlyPackageProvider.overrideWith((_) async => _yearlyPackage),
    sharedTrialAvailableProvider.overrideWithValue(false),
    sharedSubscriptionHasUsedTrialProvider.overrideWithValue(true),
    sharedSubscriptionLinkedProvider.overrideWithValue(true),
  ];
}
