// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/mock_services.dart' show MockOpenRouterService;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('refusal and failed refresh reach the real remote boundary', () async {
    SharedPreferences.setMockInitialValues({});
    AppConfig.debugApplePureByokOverride = false;
    addTearDown(() => AppConfig.debugApplePureByokOverride = null);
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (_, params) async {
        calls.add(params);
        return 'recorded';
      },
    );
    await analytics.setEnabled(true);
    await analytics.initialize();
    await analytics.flushForTesting();
    calls.clear();
    AppLogger.instance.installRemoteSink(analytics);
    addTearDown(() async {
      AppLogger.instance.clearRemoteSink();
      await analytics.setEnabled(false);
    });
    const model = 'vendor/retired:free';
    AppLogger.instance.event(
      LogEvents.apiProviderFailed,
      fields: modelRefusalFields(
        modelId: model,
        freeTier: true,
        reasonDetail: 'upstream_not_found',
      ),
    );
    final service = MockOpenRouterService();
    when(() => service.isFreeTier).thenReturn(true);
    var reads = 0;
    when(() => service.getModelsWithZdrInfo()).thenAnswer((_) async {
      if (++reads > 1) {
        throw OpenRouterException(
          'synthetic unavailable',
          code: ApiErrorCode.serviceUnavailable,
          statusCode: 503,
        );
      }
      return [];
    });
    final container = ProviderContainer(
      overrides: [
        isOnlineProvider.overrideWithValue(false),
        zdrEnabledProvider.overrideWithValue(false),
        enabledSelfHostedEndpointsProvider.overrideWithValue(const []),
        asyncOpenRouterServiceProvider.overrideWith((_) async => service),
        asyncOpenAIServiceProvider.overrideWith((_) async => null),
        asyncGeminiServiceProvider.overrideWith((_) async => null),
        asyncCodexServiceProvider.overrideWith((_) async => null),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(modelsNotifierProvider.notifier);
    await notifier.fetchModels();
    await notifier.refreshRefusedModel(service, model);
    // AppLogger forwards asynchronously to the production AnalyticsService.
    await Future<void>.delayed(Duration.zero);
    await analytics.flushForTesting();
    for (final event in [
      'api.provider.failed',
      'model.refusal_refresh.failed',
    ]) {
      final rows = calls.where((row) => row['p_event'] == event);
      expect(rows, hasLength(1), reason: '$event must pass remote validation');
      expect(rows.single['p_fields'], containsPair('model', model));
      expect(rows.single['p_fields'], isNot(contains('modelId')));
    }
  });
}
