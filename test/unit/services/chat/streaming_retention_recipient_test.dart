// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/chat/streaming/streaming_orchestrator.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final provider in ApiProviderType.values) {
    for (final initial in [true, false]) {
      for (final savedRetention in [true, false]) {
        test('recipient qualification $provider initial=$initial '
            'savedRetention=$savedRetention', () async {
          var serviceLookups = 0;
          var dispatches = 0;
          final factory = Provider<StreamingOrchestrator>(
            (ref) => StreamingOrchestrator(
              ref: ref,
              cleanupSession: (_) {},
              fetchAndStoreCost:
                  ({
                    required generationId,
                    required messageId,
                    required conversationId,
                    required apiKeyHash,
                    required originIdentity,
                    required persistMessageCost,
                    knownGenerationInfo,
                    modelId,
                    streamedUsage,
                  }) async => null,
            ),
          );
          final container = ProviderContainer(
            overrides: [
              asyncOpenRouterServiceProvider.overrideWith((ref) async {
                serviceLookups++;
                return null;
              }),
              asyncOpenAIServiceProvider.overrideWith((ref) async {
                serviceLookups++;
                return null;
              }),
              asyncGeminiServiceProvider.overrideWith((ref) async {
                serviceLookups++;
                return null;
              }),
              asyncCodexServiceProvider.overrideWith((ref) async {
                serviceLookups++;
                return null;
              }),
              selfHostedServiceProvider('endpoint').overrideWith((ref) async {
                serviceLookups++;
                return null;
              }),
            ],
          );
          addTearDown(container.dispose);
          final model = UnifiedModel(
            id: provider == ApiProviderType.selfHosted
                ? 'endpoint/model'
                : 'model',
            name: 'Unqualified recipient',
            provider: provider,
            supportsZdr: false,
          );
          final session = StreamingSession(
            conversationId: 1,
            assistantMessageId: 2,
            model: model,
            zdrEnabled: savedRetention,
          );
          addTearDown(session.dispose);
          final orchestrator = container.read(factory);
          final request = initial
              ? orchestrator.createInitialStream(
                  session: session,
                  model: model,
                  messages: const [],
                  modelSettings: ModelSettings.defaults(),
                  webSearchEnabled: false,
                  tools: null,
                )
              : orchestrator.createReStream(
                  model: model,
                  messages: const [],
                  modelSettings: ModelSettings.defaults(),
                  tools: null,
                  webSearchEnabled: false,
                  zdrEnabled: savedRetention,
                  beforeDispatch: () async {
                    dispatches++;
                    return true;
                  },
                );
          if (savedRetention) {
            await expectLater(
              request,
              throwsA(
                isA<AiTransferAdmissionException>().having(
                  (error) => error.reason,
                  'actual recipient refusal',
                  AiTransferAdmissionFailure.retentionUnavailable,
                ),
              ),
            );
            expect(serviceLookups, 0);
          } else {
            expect(await request, isNull);
            expect(serviceLookups, 1);
          }
          expect(dispatches, 0);
        });
      }
    }
  }
}
