// SPDX-License-Identifier: MIT
import '../../helpers/free_tier_test_defaults.dart';
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

final _pickerOnlineProvider = StateProvider<bool>((_) => true);

class _StatusService extends Mock implements FreeTierService {}

class _CatalogService extends Mock implements OpenRouterService {}

class _UnknownModels extends ModelsNotifier {
  int manualRetries = 0;
  int fetches = 0;

  @override
  ModelsState build() {
    super.build();
    return const ModelsState(
      error: 'provider_free_tier_unavailable',
      failure: ModelCatalogFailure.freeTierUnknown,
    );
  }

  @override
  Future<void> fetchModels({
    bool forceRefresh = false,
    bool isAppStart = false,
  }) async {
    fetches++;
    if (forceRefresh) manualRetries++;
  }
}

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
    AppConfig.debugApplePureByokOverride = false;
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppConfig.debugApplePureByokOverride = null;
  });

  testWidgets('loading with stale availability does not fetch models', (
    tester,
  ) async {
    final fixture = createTestOverrides(models: const [], hasApiKey: false);
    addTearDown(fixture.db.close);
    final notifier = _UnknownModels();
    final pending =
        Completer<
          ({OpenRouterService? service, FreeTierAvailability availability})
        >();
    var reads = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...fixture.overrides.where(
            (override) => override.origin != modelsNotifierProvider,
          ),
          modelsNotifierProvider.overrideWith(() => notifier),
          freeTierOpenRouterServiceProvider.overrideWith((_) {
            if (++reads > 1) return pending.future;
            return Future.value((
              service: null,
              availability: FreeTierAvailability.available,
            ));
          }),
        ],
        child: const ModelSelectionScreen(),
      ),
    );
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(ModelSelectionScreen));
    final container = ProviderScope.containerOf(context);
    final fetches = notifier.fetches;
    container.invalidate(freeTierOpenRouterServiceProvider);
    await tester.pump();
    final reloading = container.read(freeTierOpenRouterServiceProvider);
    expect(reloading.isLoading, isTrue);
    expect(reloading.value?.availability, FreeTierAvailability.available);
    expect(notifier.fetches, fetches);
    pending.complete((
      service: null,
      availability: FreeTierAvailability.unknown,
    ));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final brightness in Brightness.values) {
    for (final desktop in [false, true]) {
      testWidgets(
        'unknown has honest copy and Retry: $brightness desktop=$desktop',
        (tester) async {
          PlatformUI.debugIsDesktopOverride = desktop;
          tester.view.physicalSize = desktop
              ? const Size(1000, 800)
              : const Size(400, 700);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final fixture = createTestOverrides(
            models: const [],
            hasApiKey: false,
          );
          addTearDown(fixture.db.close);
          final notifier = _UnknownModels();
          final l10n = AppLocalizationsEn();
          await tester.pumpWidget(
            createTestApp(
              theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
              overrides: [
                ...fixture.overrides.where(
                  (override) => override.origin != modelsNotifierProvider,
                ),
                modelsNotifierProvider.overrideWith(() => notifier),
                freeTierOpenRouterServiceProvider.overrideWith(
                  (_) async => (
                    service: null,
                    availability: FreeTierAvailability.unknown,
                  ),
                ),
              ],
              child: const MediaQuery(
                data: MediaQueryData(
                  textScaler: TextScaler.linear(1.5),
                  disableAnimations: true,
                ),
                child: ModelSelectionScreen(),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text(l10n.freeTierModelsUnavailable), findsOneWidget);
          expect(find.text(l10n.couldNotLoadThisSection), findsNothing);
          expect(find.widgetWithText(FilledButton, l10n.retry), findsOneWidget);
          expect(
            find.widgetWithText(TextButton, l10n.setUpApiKey),
            findsOneWidget,
          );
          final semantics = tester.ensureSemantics();
          expect(find.bySemanticsLabel(l10n.retry), findsOneWidget);
          semantics.dispose();
          await tester.tap(find.text(l10n.retry));
          await tester.pump();
          expect(notifier.manualRetries, 1);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
  for (final refused in [true, false]) {
    testWidgets('admission refused=$refused picks the free-tier copy', (
      tester,
    ) async {
      FlutterSecureStorage.setMockInitialValues({});
      final fixture = createTestOverrides(models: const [], hasApiKey: false);
      addTearDown(fixture.db.close);
      final status = _StatusService();
      when(
        () => status.getStatus(),
      ).thenAnswer((_) async => FreeTierStatus.zero());
      final l10n = AppLocalizationsEn();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...fixture.overrides.where(
              (override) =>
                  override.origin != modelsNotifierProvider &&
                  override.origin != modelsProvider &&
                  override.origin != allModelsProvider &&
                  override.origin != freeTierStatusProvider,
            ),
            ...noSavedFreeTierAgentOverrides(),
            freeTierServiceProvider.overrideWith((_) async => status),
            freeTierDeviceIdProvider.overrideWith(
              (_) async => 'synthetic-device',
            ),
            freeTierAdmissionIssuerProvider.overrideWithValue(({
              required deviceId,
              required nonce,
            }) async {
              final request = RequestOptions(path: '/admission');
              if (!refused) {
                throw DioException.connectionError(
                  requestOptions: request,
                  reason: 'synthetic network failure',
                );
              }
              throw DioException.badResponse(
                statusCode: 429,
                requestOptions: request,
                response: Response<void>(
                  requestOptions: request,
                  statusCode: 429,
                ),
              );
            }),
            asyncOpenRouterServiceProvider.overrideWith((ref) async {
              final result = await ref.watch(
                freeTierOpenRouterServiceProvider.future,
              );
              return result.service;
            }),
            asyncOpenAIServiceProvider.overrideWith((_) async => null),
            asyncGeminiServiceProvider.overrideWith((_) async => null),
            asyncCodexServiceProvider.overrideWith((_) async => null),
            enabledSelfHostedEndpointsProvider.overrideWithValue(const []),
          ],
          child: const ModelSelectionScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(l10n.freeTierClientLimitError),
        refused ? findsOneWidget : findsNothing,
      );
      expect(
        find.text(l10n.freeTierModelsUnavailable),
        refused ? findsNothing : findsOneWidget,
      );
      expect(find.widgetWithText(FilledButton, l10n.retry), findsOneWidget);
      expect(find.widgetWithText(TextButton, l10n.setUpApiKey), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  }
  for (final action in ['automatic', 'retry', 'top bar', 'reconnect']) {
    testWidgets('$action recovers the real free-tier catalog chain', (
      tester,
    ) async {
      final fixture = createTestOverrides(models: const [], hasApiKey: false);
      addTearDown(fixture.db.close);
      final status = _StatusService();
      final catalog = _CatalogService();
      var calls = 0;
      when(() => status.getStatus()).thenAnswer((_) async {
        if (++calls == 1) throw StateError('synthetic status failure');
        return FreeTierStatus.zero();
      });
      when(() => catalog.getModelsWithZdrInfo()).thenAnswer(
        (_) async => [
          OpenRouterModel.fromJson({
            'id': 'synthetic/free-model',
            'name': 'Recovered free model',
            'context_length': 8192,
            'pricing': {'prompt': '0', 'completion': '0'},
          }),
        ],
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...fixture.overrides.where(
              (override) =>
                  override.origin != modelsNotifierProvider &&
                  override.origin != modelsProvider &&
                  override.origin != allModelsProvider &&
                  override.origin != freeTierStatusProvider &&
                  override.origin != isOnlineProvider,
            ),
            isOnlineProvider.overrideWith(
              (ref) => ref.watch(_pickerOnlineProvider),
            ),
            ...noSavedFreeTierAgentOverrides(),
            freeTierServiceProvider.overrideWith((_) async => status),
            freeTierDeviceIdProvider.overrideWith(
              (_) async => 'synthetic-device',
            ),
            freeTierAdmissionProvider.overrideWith(
              (_) async => 'synthetic-admission',
            ),
            asyncOpenRouterServiceProvider.overrideWith((ref) async {
              final result = await ref.watch(
                freeTierOpenRouterServiceProvider.future,
              );
              return result.service == null ? null : catalog;
            }),
            asyncOpenAIServiceProvider.overrideWith((_) async => null),
            asyncGeminiServiceProvider.overrideWith((_) async => null),
            asyncCodexServiceProvider.overrideWith((_) async => null),
            enabledSelfHostedEndpointsProvider.overrideWithValue(const []),
          ],
          child: const ModelSelectionScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(
        find.text(AppLocalizationsEn().freeTierModelsUnavailable),
        findsOneWidget,
      );
      final context = tester.element(find.byType(ModelSelectionScreen));
      final container = ProviderScope.containerOf(context);
      if (action == 'reconnect') {
        container.read(_pickerOnlineProvider.notifier).state = false;
        await tester.pump();
        container.read(_pickerOnlineProvider.notifier).state = true;
      } else if (action == 'automatic') {
        await tester.pump(const Duration(seconds: 5));
      } else if (action == 'retry') {
        await tester.tap(find.text(AppLocalizationsEn().retry));
      } else {
        await tester.tap(find.byIcon(AppIcons.refresh).first);
      }
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.text('Recovered free model'), findsOneWidget);
      expect(
        find.text(AppLocalizationsEn().freeTierModelsUnavailable),
        findsNothing,
      );
      expect(container.read(modelsNotifierProvider).failure, isNull);
      // Pull-to-refresh must re-read even a now-known cached status.
      await tester
          .widget<RefreshIndicator>(find.byType(RefreshIndicator))
          .onRefresh();
      await tester.pumpAndSettle();
      expect(calls, 3);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  }
}
