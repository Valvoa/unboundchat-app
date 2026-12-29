// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/privacy/ai_transfer_operation.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_engine.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';

import '../../../helpers/mock_services.dart';

final class _Persistence implements AiTransferConsentPersistence {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

final class _InvalidAuthority implements AiTransferOperation {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AiTransferConsentService consent;
  late MockOpenRouterService client;
  late List<AiTransferConsentOperation?> dispatched;
  final scope =
      directAiTransferRoute(
        id: 'openrouter',
        name: 'OpenRouter',
        baseUrl: 'https://openrouter.ai/api/v1',
      ).scope(AiTransferPurpose.ocr, {
        AiTransferData.text,
        AiTransferData.instructions,
        AiTransferData.image,
      });

  setUp(() async {
    consent = AiTransferConsentService(
      identity: LocalDataIdentity.authenticated('synthetic'),
      store: AiTransferConsentStore(_Persistence()),
      identityIsCurrent: () => true,
    )..configure('apple-ai-sharing-v2');
    await consent.approve(consent.beginReview(scope));
    client = MockOpenRouterService();
    dispatched = [];
    when(() => client.consentAdmission).thenReturn(
      AiTransferClientAdmission(
        service: consent,
        authorityIsCurrent: () async => true,
      ),
    );
    when(
      () => client.streamMessage(
        transferPurpose: any(named: 'transferPurpose'),
        transferOperation: any(named: 'transferOperation'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
      ),
    ).thenAnswer((invocation) {
      dispatched.add(
        invocation.namedArguments[#transferOperation]
            as AiTransferConsentOperation?,
      );
      return Stream.value(
        const StreamingChunk(
          content: '{"text":"synthetic","tables":[],"elements":[],"issues":[]}',
          finishReason: 'stop',
        ),
      );
    });
  });
  tearDown(() => consent.close());

  for (final kind in ['ocr', 'annotation']) {
    test(
      '$kind rejects missing, forged and revoked parent, accepts unchanged parent',
      () async {
        final engine = OpenRouterAgentOcrEngine(client);
        Future<void> invoke(AiTransferOperation? operation) async {
          const source = AgentOcrSource(
            bytes: [1, 2, 3],
            mimeType: 'image/png',
            fileName: 'synthetic.png',
            kind: AgentOcrSourceKind.image,
          );
          if (kind == 'ocr') {
            await engine.extractText(
              modelId: 'fixture',
              source: source,
              transferOperation: operation,
              maxTextChars: 100,
              maxTables: 1,
              maxTableRows: 1,
              maxCharts: 1,
              maxChartSeries: 1,
              maxChartPoints: 1,
            );
          } else {
            await engine.annotateUiScreenshot(
              modelId: 'fixture',
              source: source,
              transferOperation: operation,
              maxElements: 2,
              maxIssues: 2,
            );
          }
        }

        final old = consent.beginOperation();
        await consent.revoke();
        await consent.approve(consent.beginReview(scope));
        for (final authority in <AiTransferOperation?>[
          null,
          _InvalidAuthority(),
          old,
        ]) {
          await expectLater(
            invoke(authority),
            throwsA(isA<AgentOcrException>()),
          );
          expect(dispatched, isEmpty);
        }
        final fresh = consent.beginOperation();
        await invoke(fresh);
        expect(dispatched, [same(fresh)]);
      },
    );
  }
}
