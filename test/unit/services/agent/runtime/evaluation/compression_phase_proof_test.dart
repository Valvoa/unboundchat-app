// SPDX-License-Identifier: MIT
// Controlled native compression, persistent rows and exact own seam metadata.
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import '../../../../../helpers/test_database.dart';
import '../../../../../helpers/research_evaluation/evaluation_context_compressor.dart';
import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';

void main() {
  test(
    'unknown public zone keys cannot manufacture compression provenance',
    () {
      expect(
        runZoned(
          () => evaluationModelRequestKind,
          zoneValues: {'request_kind': 'compression', 'compression': true},
        ),
        'main',
      );
    },
  );
  test(
    'real compressor creates summary rows and tags actual summary transport',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Controlled compression proof',
            ),
          );
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(chat);
      final active = await store.append(session.id, [
        for (var i = 0; i < 50; i++)
          SessionMessageDraft(
            role: i.isEven ? SessionRole.user : SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('Synthetic history $i')],
          ),
      ]);
      final service = EvaluationModelService(
        runId: 'compression-proof',
        maxCalls: 2,
        reasoner: (_) async => {
          'content': 'Controlled native summary.',
          'complete': true,
          'tool_calls': [],
          'usage': {
            'input_tokens': 10,
            'output_tokens': 5,
            'cached_input_tokens': 0,
          },
        },
      );
      final compressor = EvaluationContextCompressor(
        texts: const HermesPromptTextsAdapter(),
      );
      int? nativeSummaryBudget;
      final result = await compressor.compress(
        store: store,
        session: session,
        active: active,
        contextLength: 258400,
        maxOutputTokens: 4096,
        force: true,
        summarizer:
            ({
              required instructions,
              required transcript,
              required maxOutputTokens,
            }) async {
              nativeSummaryBudget = maxOutputTokens;
              await Future<void>.delayed(Duration.zero);
              final stream = service.streamMessage(
                modelId: 'controlled',
                messages: [
                  ChatMessage(role: 'system', content: instructions),
                  ChatMessage(role: 'user', content: transcript),
                ],
                maxTokens: maxOutputTokens,
              );
              // Public zone labels cannot override captured native provenance.
              final chunks = await runZoned(
                () => stream.toList(),
                zoneValues: {'request_kind': 'main'},
              );
              return chunks.map((chunk) => chunk.content ?? '').join();
            },
      );
      expect(result.applied, true);
      expect((await store.getSession(session.id))!.compressionCount, 1);
      expect(
        (await store.activeMessages(
          session.id,
        )).any((row) => row.kind == SessionMessageKind.compactionSummary),
        true,
      );
      final payload = service.requests.single['payload'] as Map;
      expect(payload['request_kind'], 'compression');
      expect(payload['max_tokens'], nativeSummaryBudget);
      expect(nativeSummaryBudget, isPositive);
      await service
          .streamMessage(
            modelId: 'controlled',
            messages: const [
              ChatMessage(
                role: 'user',
                content: 'Controlled main continuation',
              ),
            ],
            maxTokens: 4096,
          )
          .toList();
      expect((service.requests.last['payload'] as Map)['request_kind'], 'main');
      expect((service.requests.last['payload'] as Map)['max_tokens'], 4096);
      expect(service.requests.length, 2);
    },
  );
}
