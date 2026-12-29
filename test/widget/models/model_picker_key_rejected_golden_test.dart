// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/network/http_client_factory.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_row.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/l10n/app_localizations_ru.dart';
import 'package:unboundchat/services/free_tier/agent_free_tier_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../helpers/catalog_key_rejection_fixtures.dart';
import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/test_app.dart';

import 'model_picker_fixtures.dart';

const _openRouterCatalog = (
  status: 200,
  contentType: 'application/json',
  body: '''
{"data":[
  {"id":"openai/gpt-4.1-mini","name":"GPT-4.1 mini","context_length":1048000,
   "pricing":{"prompt":"0.0000004","completion":"0.0000016"},"top_provider":{},
   "architecture":{"input_modalities":["text","image"]},
   "supported_parameters":["tools"]},
  {"id":"anthropic/claude-sonnet-4","name":"Claude Sonnet 4","context_length":200000,
   "pricing":{"prompt":"0.000003","completion":"0.000015"},"top_provider":{},
   "architecture":{"input_modalities":["text","image"]},
   "supported_parameters":["tools","reasoning"]},
  {"id":"meta-llama/llama-3.3-70b-instruct","name":"Llama 3.3 70B",
   "context_length":131072,"pricing":{"prompt":"0.0000001","completion":"0.0000003"},
   "top_provider":{},"supported_parameters":["tools"]}
]}
''',
);

CatalogReply _mixedCatalogReply(CatalogRoute route) => switch (route) {
  CatalogRoute.openRouter => _openRouterCatalog,
  CatalogRoute.openAi => keyRejected401,
  _ => null,
};

void main() {
  setUp(() => AppConfig.debugApplePureByokOverride = false);
  tearDown(() => AppConfig.debugApplePureByokOverride = null);

  for (final form in [OpenRailFormFactor.phone, OpenRailFormFactor.desktop]) {
    for (final brightness in Brightness.values) {
      final name = '${form.name}_${brightness.name}';
      testWidgets('rejected OpenRouter key, $name', (tester) async {
        await initTestPreferences();
        final setup = keyRejectedOverrides(
          transport: CatalogTransport((_) => keyRejected401),
          keys: {ApiProvider.openRouter},
        );
        await pumpOpenRailGolden(
          tester,
          home: const PickerLaunch(),
          brightness: brightness,
          formFactor: form,
          overrides: setup.overrides,
        );
        await tester.tap(find.text('Open picker'));
        await tester.pumpAndSettle();
        expect(
          find.text(
            AppLocalizationsEn().apiKeyRejectedByProvider('OpenRouter'),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/picker_key_rejected_$name.png'),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await setup.db.close();
      });
    }
  }

  for (final l10n in [AppLocalizationsEn(), AppLocalizationsRu()]) {
    final language = l10n.localeName;
    testWidgets('rejected OpenAI key below OpenRouter models, $language', (
      tester,
    ) async {
      await initTestPreferences();
      final pendingGoogle = Completer<Null>();
      final pendingRetry = Completer<void>();
      var holdRetry = false;
      var retryRequested = false;
      final transport = CatalogTransport(_mixedCatalogReply);
      final setup = keyRejectedOverrides(
        transport: transport,
        keys: {ApiProvider.openRouter, ApiProvider.openAi},
        extra: [
          asyncGeminiServiceProvider.overrideWith((_) => pendingGoogle.future),
        ],
      );
      addTearDown(setup.db.close);
      await pumpOpenRailGolden(
        tester,
        home: const PickerLaunch(),
        brightness: Brightness.light,
        locale: Locale(language),
        overrides: [
          for (final override in setup.overrides)
            if (override.origin != httpClientFactoryProvider) override,
          httpClientFactoryProvider.overrideWithValue(
            ([options]) => transport.factory(options)
              ..interceptors.add(
                InterceptorsWrapper(
                  onRequest: (request, handler) async {
                    if (request.uri.path.endsWith('/endpoints/zdr')) {
                      handler.resolve(
                        Response(
                          requestOptions: request,
                          statusCode: 200,
                          data: {'data': []},
                        ),
                      );
                      return;
                    }
                    if (holdRetry && request.uri.host == 'api.openai.com') {
                      retryRequested = true;
                      await pendingRetry.future;
                    }
                    handler.next(request);
                  },
                ),
              ),
          ),
        ],
      );
      final message = find.text(l10n.apiKeyRejectedByProvider('OpenAI'));
      final setupButton = find.widgetWithText(FilledButton, l10n.setUpApiKey);
      final retryButton = find.widgetWithText(TextButton, l10n.retry);
      final rows = find.byType(ModelRow);
      await tester.tap(find.text('Open picker'));
      await tester.pumpAndSettle();
      final incrementalRows = rows.evaluate().length;
      final incrementalFooter = message.evaluate().length;
      pendingGoogle.complete(null);
      await tester.pumpAndSettle();

      expect(rows.evaluate().length, 3);
      for (final name in ['Claude Sonnet 4', 'GPT-4.1 mini', 'Llama 3.3 70B']) {
        expect(find.text(name).evaluate().length, 1);
      }
      expect(find.text(l10n.modelTagZdr).evaluate().length, 0);
      expect(message.evaluate().length, 1, reason: 'settled rejection footer');
      expect(incrementalRows, 3);
      expect(incrementalFooter, 1, reason: 'incremental rejection footer');
      expect(setupButton.evaluate().length, 1);
      expect(retryButton.evaluate().length, 1);
      expect(
        tester.getTopLeft(message).dy > tester.getBottomLeft(rows.last).dy,
        isTrue,
      );
      if (language == 'en') {
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/picker_key_rejected_with_models_phone_light_en.png',
          ),
        );
      }

      final search = find.byType(TextField);
      const query = 'no matching model';
      await tester.enterText(search, query);
      await tester.pumpAndSettle();
      expect(find.text(l10n.noModelsMatching(query)).evaluate().length, 1);
      expect(message.evaluate().length, 0);
      expect(setupButton.evaluate().length, 0);
      expect(retryButton.evaluate().length, 0);
      await tester.enterText(search, '');
      await tester.pumpAndSettle();

      await tester.tap(setupButton);
      await tester.pumpAndSettle();
      final setupScreen = find.byType(ApiKeySetupScreen);
      expect(setupScreen.evaluate().length, 1);
      expect(
        tester.widget<ApiKeySetupScreen>(setupScreen).provider,
        ApiProvider.openAi,
      );
      Navigator.of(tester.element(setupScreen)).pop();
      await tester.pumpAndSettle();

      transport.reply = (route) => route == CatalogRoute.openAi
          ? (status: 200, body: '{"data":[]}', contentType: 'application/json')
          : _mixedCatalogReply(route);
      holdRetry = true;
      await tester.tap(retryButton);
      await tester.pump();
      final clearedWhilePending = message.evaluate().isEmpty;
      final rowsWhilePending = rows.evaluate().length;
      pendingRetry.complete();
      await tester.pumpAndSettle();
      expect(retryRequested, isTrue);
      expect(rowsWhilePending, 3);
      expect(clearedWhilePending, isTrue);
      expect(rows.evaluate().length, 3);
      expect(message.evaluate().length, 0);
    });
  }

  testWidgets('rejected OpenAI key below a Recent-only OpenRouter model', (
    tester,
  ) async {
    await initTestPreferences();
    final pendingGoogle = Completer<Null>();
    var freeRouteDisabled = false;
    final setup = keyRejectedOverrides(
      transport: CatalogTransport(
        (route) => switch (route) {
          CatalogRoute.freeTier => catalogWithOneModel,
          CatalogRoute.openAi => keyRejected401,
          _ => null,
        },
      ),
      keys: {ApiProvider.openAi},
      freeTier: true,
      extra: [
        asyncGeminiServiceProvider.overrideWith((_) => pendingGoogle.future),
        freeTierOffWithAgentProvider.overrideWith(
          (_) async => freeRouteDisabled,
        ),
      ],
    );
    addTearDown(setup.db.close);
    await pumpOpenRailGolden(
      tester,
      home: const PickerLaunch(),
      brightness: Brightness.light,
      overrides: setup.overrides,
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(PickerLaunch)),
    );
    await container
        .read(recentModelsProvider.notifier)
        .addRecentModel('openRouter:synthetic/model');
    final l10n = AppLocalizationsEn();
    final message = find.text(l10n.apiKeyRejectedByProvider('OpenAI'));
    final search = find.byType(TextField);

    await tester.tap(find.text('Open picker'));
    await tester.pumpAndSettle();
    String? searchHint() =>
        tester.widget<TextField>(search).decoration?.hintText;
    final startedWithMainCatalog = searchHint() == l10n.searchModelsCount(1);
    var loadCompleted = false;
    unawaited(
      container.read(modelsNotifierProvider.notifier).fetchModels().then((_) {
        loadCompleted = true;
      }),
    );

    freeRouteDisabled = true;
    container.invalidate(freeTierOffWithAgentProvider);
    await tester.pump();
    await tester.pump();
    final loading = !loadCompleted;
    final mainCatalogEmpty = searchHint() == l10n.searchModels;
    final recentHeader = find.text(l10n.modelSectionRecent.toUpperCase());
    final recentHeaderCount = recentHeader.evaluate().length;
    final rowCount = find.byType(ModelRow).evaluate().length;
    final footerCount = message.evaluate().length;
    pendingGoogle.complete(null);
    await tester.pumpAndSettle();

    expect(startedWithMainCatalog, isTrue);
    expect(loading, isTrue);
    expect(loadCompleted, isTrue);
    expect(mainCatalogEmpty, isTrue);
    expect(recentHeaderCount, 1);
    expect(rowCount, 1);
    expect(footerCount, 1, reason: 'Recent-only rejection footer during load');
    expect(message.evaluate().length, 1, reason: 'settled Recent-only footer');
    expect(
      tester.getTopLeft(message).dy >
          tester.getBottomLeft(find.byType(ModelRow)).dy,
      isTrue,
    );
  });
}
