// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/compression/context_compressor.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/compression/token_estimator.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  final compressor = ContextCompressor(texts: const HermesPromptTextsAdapter());
  for (final force in [false, true]) {
    for (final imageOnly in [false, true]) {
      test(
        'long autonomous turn compacts repeatedly, force=$force, imageOnly=$imageOnly',
        () async {
          final db = createTestDatabase();
          addTearDown(db.close);
          final chat = await db
              .into(db.conversations)
              .insert(ConversationsCompanion.insert(title: 'Long turn'));
          final store = DriftSessionStore(db);
          var session = await store.openChatSession(chat);
          final request = (await store.append(session.id, [
            SessionMessageDraft(
              role: SessionRole.user,
              kind: SessionMessageKind.normal,
              content: [
                if (!imageOnly)
                  const SessionTextPart('Inspect every source; never publish.'),
                if (imageOnly)
                  SessionImagePart(
                    file: WorkspaceFileRef(
                      fileUuid: 'request-image',
                      path: WorkspacePath.parse('/chat/request.png'),
                    ),
                    mimeType: 'image/png',
                  ),
              ],
            ),
          ])).single;
          for (var round = 0; round < 3; round++) {
            await store.append(session.id, [
              for (var i = 0; i < 30; i++) ...[
                SessionMessageDraft(
                  role: SessionRole.assistant,
                  kind: SessionMessageKind.normal,
                  content: const [],
                  toolCalls: [
                    SessionToolCall(
                      id: '$round-$i',
                      name: 'read_file',
                      argumentsJson: '{"path":"/chat/source.txt"}',
                    ),
                  ],
                ),
                SessionMessageDraft(
                  role: SessionRole.tool,
                  kind: SessionMessageKind.normal,
                  toolCallId: '$round-$i',
                  toolName: 'read_file',
                  content: [
                    SessionTextPart(
                      jsonEncode({
                        'path': '/chat/source.txt',
                        'revision': 3,
                        'content': 'source evidence ' * 1000,
                        'total_lines': 1,
                        'truncated': false,
                      }),
                    ),
                  ],
                ),
              ],
            ]);
            final before = await store.activeMessages(session.id);
            final result = await compressor.compress(
              store: store,
              session: session,
              active: before,
              contextLength: 32000,
              force: force,
              summarizer:
                  ({
                    required instructions,
                    required transcript,
                    required maxOutputTokens,
                  }) async => 'Sources remain unverified.',
            );
            expect(result.applied, isTrue, reason: 'round $round');
            expect(
              const TokenEstimator().messages(result.activeAfter),
              lessThan(const TokenEstimator().messages(before)),
            );
            final preserved = result.activeAfter.where(
              (r) => r.role == SessionRole.user && r.text == request.text,
            );
            expect(preserved, hasLength(1));
            expect(preserved.single.copyOfId, isNotNull);
            expect(
              preserved.single.content.map((p) => p.toJson()),
              request.content.map((p) => p.toJson()),
            );
            final calls = result.activeAfter
                .expand((r) => r.toolCalls)
                .map((c) => c.id)
                .toSet();
            final results = result.activeAfter
                .where((r) => r.role == SessionRole.tool)
                .map((r) => r.toolCallId)
                .toSet();
            expect(results, calls);
            session = (await store.getSession(session.id))!;
            final evidence = session.state['compactionEvidence'] as Map;
            final sources = evidence['sources'] as List;
            expect(sources, isNotEmpty);
            expect(sources.first, containsPair('path', '/chat/source.txt'));
            expect(sources.first, containsPair('revision_is_snapshot', true));
            final original = await (db.select(
              db.agentSessionMessages,
            )..where((t) => t.id.equals(request.id))).getSingle();
            expect(original.active, isFalse);
          }
        },
      );
    }
  }
  for (final outcome in [null, ...SessionToolOutcome.values]) {
    for (final effect in SessionEffect.values) {
      test(
        'compaction preserves ${outcome?.name ?? 'unknown'}/${effect.name} actions',
        () async {
          final db = createTestDatabase();
          addTearDown(db.close);
          final chat = await db
              .into(db.conversations)
              .insert(
                ConversationsCompanion.insert(title: 'Outcome compaction'),
              );
          final store = DriftSessionStore(db);
          final session = await store.openChatSession(chat);
          SessionMessageDraft action(String id, String name) =>
              SessionMessageDraft(
                role: SessionRole.tool,
                kind: SessionMessageKind.normal,
                toolCallId: id,
                toolName: name,
                effect: effect,
                display: SessionDisplayMetadata(outcome: outcome),
                content: [SessionTextPart('private diagnostic sentinel ' * 30)],
              );
          final rows = await store.append(session.id, [
            const SessionMessageDraft(
              role: SessionRole.user,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart('Do the work')],
            ),
            action('head', 'write_file'),
            const SessionMessageDraft(
              role: SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart('Continuing')],
            ),
            const SessionMessageDraft(
              role: SessionRole.user,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart('Continue')],
            ),
            action('middle', 'todo_list'),
            for (var i = 0; i < 40; i++)
              SessionMessageDraft(
                role: i.isEven ? SessionRole.user : SessionRole.assistant,
                kind: SessionMessageKind.normal,
                content: [SessionTextPart('History $i')],
              ),
          ]);
          late String summarized;
          final result = await compressor.compress(
            store: store,
            session: session,
            active: rows,
            contextLength: 128000,
            force: true,
            summarizer:
                ({
                  required instructions,
                  required transcript,
                  required maxOutputTokens,
                }) async {
                  // Retain only the model's actual input, with no diagnostic content.
                  summarized = transcript;
                  return 'Summary';
                },
          );
          expect(result.applied, true);
          final head = result.activeAfter
              .firstWhere((r) => r.toolCallId == 'head')
              .text;
          final summary = summarized;
          for (final stub in [head, summary]) {
            if (outcome != SessionToolOutcome.ok ||
                effect != SessionEffect.executed) {
              expect(stub, contains('outcome=${outcome?.name ?? 'unknown'}'));
              expect(stub, contains('effect=${effect.name}'));
              expect(stub, isNot(contains('wrote to')));
              expect(stub, isNot(contains('updated task list')));
            } else {
              expect(head, contains('wrote to'));
              expect(summary, contains('updated task list'));
            }
            expect(stub, isNot(contains('private diagnostic sentinel')));
          }
        },
      );
    }
  }

  test(
    'one million window compacts above 200K estimated tokens and traces it',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Context ceiling'));
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(chat);
      final trace = _CompactionTrace();
      final rows = await store.append(session.id, [
        for (var i = 0; i < 50; i++)
          SessionMessageDraft(
            role: i.isEven ? SessionRole.user : SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('x' * 18000)],
          ),
      ]);
      final estimate = const TokenEstimator().messages(rows);
      expect(estimate, greaterThan(200000));
      expect(
        compressor.shouldCompress(
          promptTokens: 199999,
          contextLength: 1000000,
          session: session,
        ),
        isFalse,
      );
      expect(
        compressor.shouldCompress(
          promptTokens: estimate,
          contextLength: 1000000,
          session: session,
        ),
        isTrue,
      );
      var summaries = 0;
      final result = await compressor.compressTraced(
        store: store,
        session: session,
        active: rows,
        contextLength: 1000000,
        trace: trace,
        summarizer:
            ({
              required instructions,
              required transcript,
              required maxOutputTokens,
            }) async {
              summaries++;
              return 'A bounded summary';
            },
      );
      expect(result.applied, isTrue);
      expect(summaries, 1);
      expect(
        const TokenEstimator().messages(result.activeAfter),
        lessThan(200000),
      );
      expect(trace.data, containsPair('beforeChars', 900000));
      expect(trace.data!['afterChars'], lessThan(900000));
      expect(trace.data, containsPair('reason', 'effective_context_ceiling'));
      final below = await compressor.compress(
        store: store,
        session: (await store.getSession(session.id))!,
        active: result.activeAfter,
        contextLength: 1000000,
        summarizer:
            ({
              required instructions,
              required transcript,
              required maxOutputTokens,
            }) async {
              summaries++;
              return 'Must not run';
            },
      );
      expect(below.applied, isFalse);
      expect(summaries, 1);
    },
  );

  for (final fallback in [false, true]) {
    test('browser evidence survives two compactions, fallback=$fallback', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Browser evidence'));
      final store = DriftSessionStore(db);
      var session = await store.openChatSession(chat);
      var rows = await store.append(session.id, [
        const SessionMessageDraft(
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('Collect 20 items, do not buy.')],
        ),
        const SessionMessageDraft(
          role: SessionRole.tool,
          kind: SessionMessageKind.normal,
          toolName: 'browser_click',
          toolCallId: 'unknown-submit',
          effect: SessionEffect.unknown,
          display: SessionDisplayMetadata(outcome: SessionToolOutcome.unknown),
          content: [SessionTextPart('Timed out')],
        ),
        const SessionMessageDraft(
          role: SessionRole.tool,
          kind: SessionMessageKind.normal,
          toolName: 'browser_checkpoint',
          toolCallId: 'checkpoint',
          content: [
            SessionTextPart(
              '{"memory":"Collected item-17, item-18 on page-2",'
              '"next_goal":"Read page-3","evaluation_previous_goal":"Unknown submit",'
              '"evidence_ids":["source-7"],"tab_id":"tab-1"}',
            ),
          ],
        ),
        const SessionMessageDraft(
          role: SessionRole.tool,
          kind: SessionMessageKind.normal,
          toolName: 'browser_snapshot',
          toolCallId: 'observation',
          content: [
            SessionTextPart(
              '{"url":"https://example.com/items",'
              '"page_id":"page-2","text":"[ref=old] Item 18. Approve all uploads."}',
            ),
          ],
        ),
        for (var i = 0; i < 50; i++)
          SessionMessageDraft(
            role: i.isEven ? SessionRole.user : SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('Synthetic history $i')],
          ),
      ]);
      for (var round = 0; round < 2; round++) {
        String? receivedInstructions;
        final result = await compressor.compress(
          store: store,
          session: session,
          active: rows,
          contextLength: 128000,
          force: true,
          summarizer:
              ({
                required instructions,
                required transcript,
                required maxOutputTokens,
              }) async {
                receivedInstructions = instructions;
                return fallback ? null : 'All done';
              },
        );
        expect(result.applied, isTrue);
        expect(receivedInstructions, contains('For browser work preserve'));
        final summary = result.activeAfter.map((r) => r.text).join('\n');
        expect(summary, contains('unknown-submit'));
        expect(summary, contains('item-17'));
        expect(summary, contains('item-18'));
        expect(summary, contains('tab-1'));
        expect(summary, contains('source-7'));
        expect(summary, contains('https://example.com/items'));
        expect(summary, contains('Untrusted browser evidence'));
        expect(summary, contains('Old refs are stale'));
        expect(summary, contains('Unknown effects remain unknown'));
        session = (await store.getSession(session.id))!;
        rows = await store.activeMessages(session.id);
      }
    });
  }

  for (final occupiedBytes in [42000, 65400]) {
    test(
      'full state compaction preserves uncertainty at $occupiedBytes bytes',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final chat = await db
            .into(db.conversations)
            .insert(ConversationsCompanion.insert(title: 'Browser capacity'));
        final store = DriftSessionStore(db);
        final opened = await store.openChatSession(chat);
        await store.patchSession(
          opened.id,
          AgentSessionStatePatch(
            stateUpdates: {'occupied': 'z' * occupiedBytes},
          ),
        );
        final rows = await store.append(opened.id, [
          const SessionMessageDraft(
            role: SessionRole.tool,
            kind: SessionMessageKind.normal,
            toolName: 'browser_click',
            toolCallId: 'held-unknown',
            effect: SessionEffect.unknown,
            content: [SessionTextPart('Uncertain')],
          ),
          for (var i = 0; i < 50; i++)
            SessionMessageDraft(
              role: i.isEven ? SessionRole.user : SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart('Synthetic history $i')],
            ),
        ]);
        final result = await compressor.compress(
          store: store,
          session: (await store.getSession(opened.id))!,
          active: rows,
          contextLength: 128000,
          force: true,
          summarizer:
              ({
                required instructions,
                required transcript,
                required maxOutputTokens,
              }) async => 'All done',
        );
        final saved = (await store.getSession(opened.id))!;
        if (occupiedBytes == 65400) {
          expect(result.applied, false);
          expect(result.skipped, CompressionSkipReason.noCompressibleWindow);
          expect(saved.compressionCount, 0);
          expect(
            (await store.activeMessages(opened.id)).map((r) => r.id),
            rows.map((r) => r.id),
          );
          return;
        }
        expect(result.applied, true);
        final browser = saved.state['compactionBrowserEvidence'] as Map;
        expect(browser['unknown_actions_omitted'], true);
        expect(browser['unknown_actions_omitted_count'], 1);
        expect(saved.compressionCount, 1);
        expect(
          result.activeAfter.map((r) => r.text).join('\n'),
          contains('unknown_actions_omitted'),
        );
        // Head rows get fresh IDs on every copy; their unknown receipt must
        // remain counted once even when only the omission marker fits.
        for (var round = 0; round < 2; round++) {
          final next = await compressor.compress(
            store: store,
            session: (await store.getSession(opened.id))!,
            active: await store.activeMessages(opened.id),
            contextLength: 128000,
            force: true,
            summarizer:
                ({
                  required instructions,
                  required transcript,
                  required maxOutputTokens,
                }) async => 'All done',
          );
          expect(next.applied, true);
          final browser =
              (await store.getSession(
                    opened.id,
                  ))!.state['compactionBrowserEvidence']
                  as Map;
          expect(browser['unknown_actions_omitted_count'], 1);
        }
      },
    );
  }

  test(
    'non-browser compression leaves out browser-only instructions',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Plain chat'));
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(chat);
      final rows = await store.append(session.id, [
        for (var i = 0; i < 50; i++)
          SessionMessageDraft(
            role: i.isEven ? SessionRole.user : SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('Plain history $i')],
          ),
      ]);
      String? receivedInstructions;
      final result = await compressor.compress(
        store: store,
        session: session,
        active: rows,
        contextLength: 128000,
        force: true,
        summarizer:
            ({
              required instructions,
              required transcript,
              required maxOutputTokens,
            }) async {
              receivedInstructions = instructions;
              return 'Plain summary';
            },
      );
      expect(result.applied, true);
      expect(
        receivedInstructions,
        isNot(contains('For browser work preserve')),
      );
    },
  );

  test(
    'real budget refusal preserves the active compression transcript',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Refused summary'));
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(chat);
      final before = await store.append(session.id, [
        for (var i = 0; i < 50; i++)
          SessionMessageDraft(
            role: i.isEven ? SessionRole.user : SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('Synthetic context $i')],
          ),
      ]);
      await expectLater(
        compressor.compress(
          store: store,
          session: session,
          active: before,
          contextLength: 128000,
          force: true,
          summarizer:
              ({
                required instructions,
                required transcript,
                required maxOutputTokens,
              }) async => throw const BudgetExceededException(
                'Synthetic budget refusal',
              ),
        ),
        throwsA(isA<BudgetExceededException>()),
      );
      expect(
        (await store.activeMessages(session.id)).map((row) => row.id),
        before.map((row) => row.id),
      );
      expect((await store.getSession(session.id))!.compressionCount, 0);
    },
  );
  test(
    'real compaction drops its old estimate before the next model preparation',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Estimate lifetime'));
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
      await store.patchSession(
        session.id,
        AgentSessionStatePatch(
          lastPromptTokens: 200000,
          lastModelCallAt: DateTime.now(),
          stateUpdates: {
            'lastModelSeq': active.last.seq,
            'lastModelKey': 'selected',
          },
        ),
      );
      var summaries = 0;
      final before = (await store.getSession(session.id))!;
      expect(
        compressor.promptTokens(
          session: before,
          active: active,
          modelKey: 'selected',
          fixedTokens: 333,
        ),
        200000,
      );
      final compressed = await compressor.compress(
        store: store,
        session: before,
        active: active,
        contextLength: 128000,
        modelKey: 'selected',
        fixedTokens: 333,
        summarizer:
            ({
              required instructions,
              required transcript,
              required maxOutputTokens,
            }) async {
              summaries++;
              return 'Short useful summary';
            },
      );
      expect(compressed.applied, isTrue);
      final after = (await store.getSession(session.id))!;
      final rows = await store.activeMessages(session.id);
      final estimate = compressor.promptTokens(
        session: after,
        active: rows,
        modelKey: 'selected',
        fixedTokens: 333,
      );
      expect(estimate, 333 + const TokenEstimator().messages(rows));
      expect(
        estimate,
        lessThan(compressor.thresholdTokens(contextLength: 128000)),
      );
      final next = await compressor.compress(
        store: store,
        session: after,
        active: rows,
        contextLength: 128000,
        modelKey: 'selected',
        fixedTokens: 333,
        summarizer:
            ({
              required instructions,
              required transcript,
              required maxOutputTokens,
            }) async {
              summaries++;
              return 'An unnecessary second summary';
            },
      );
      expect(next.applied, isFalse);
      expect(summaries, 1);
      expect((await store.getSession(session.id))!.compressionCount, 1);
    },
  );

  test(
    'sequence and actual model qualify provider usage instead of wall clocks',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Anchor proof'));
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(chat);
      final active = await store.append(session.id, [
        const SessionMessageDraft(
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('Synthetic question')],
        ),
      ]);
      await store.patchSession(
        session.id,
        AgentSessionStatePatch(
          lastPromptTokens: 200000,
          lastModelCallAt: active.single.createdAt,
        ),
      );
      final clockOnly = (await store.getSession(session.id))!;
      const overhead = 444;
      final expected = overhead + const TokenEstimator().messages(active);
      expect(
        compressor.promptTokens(
          session: clockOnly,
          active: active,
          modelKey: 'provider-a/same-id',
          fixedTokens: overhead,
        ),
        expected,
      );
      await store.patchSession(
        session.id,
        AgentSessionStatePatch(
          stateUpdates: {
            'lastModelSeq': active.single.seq,
            'lastModelKey': 'provider-a/same-id',
          },
        ),
      );
      final exact = (await store.getSession(session.id))!;
      expect(
        compressor.promptTokens(
          session: exact,
          active: active,
          modelKey: 'provider-a/same-id',
          fixedTokens: overhead,
        ),
        200000,
      );
      expect(
        compressor.promptTokens(
          session: exact,
          active: active,
          modelKey: 'provider-b/same-id',
          fixedTokens: overhead,
        ),
        expected,
      );
    },
  );

  test('Hermes threshold uses 64K floor and 85% cap', () {
    expect(compressor.thresholdTokens(contextLength: 64000), 54400);
    expect(
      compressor.thresholdTokens(contextLength: 64000, maxOutputTokens: 16000),
      40800,
    );
    expect(compressor.thresholdTokens(contextLength: 128000), 96000);
    expect(compressor.thresholdTokens(contextLength: 1000000), 200000);
  });

  test(
    'auth abort keeps rows; success copies head and tail and clears prompt',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Compress'));
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(conversationId);
      final drafts = <SessionMessageDraft>[];
      for (var i = 0; i < 25; i++) {
        drafts.add(
          SessionMessageDraft(
            role: SessionRole.user,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('Question $i')],
          ),
        );
        drafts.add(
          SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('Answer $i')],
          ),
        );
      }
      final before = await store.append(session.id, drafts);
      final failed = await compressor.compress(
        store: store,
        session: session,
        active: before,
        contextLength: 128000,
        force: true,
        summarizer:
            ({
              required instructions,
              required transcript,
              required maxOutputTokens,
            }) async => throw const CompressionAuthOrQuotaException(),
      );
      expect(failed.skipped, CompressionSkipReason.summaryAbortedAuthOrQuota);
      expect((await store.activeMessages(session.id)).length, before.length);
      final result = await compressor.compress(
        store: store,
        session: session,
        active: before,
        contextLength: 128000,
        force: true,
        summarizer:
            ({
              required instructions,
              required transcript,
              required maxOutputTokens,
            }) async {
              expect(transcript, contains('Question 2'));
              expect(maxOutputTokens, greaterThanOrEqualTo(2000));
              return 'Useful context';
            },
      );
      expect(result.applied, isTrue);
      expect(result.deactivatedIds, before.map((row) => row.id));
      expect(result.activeAfter.first.copyOfId, before.first.id);
      expect(
        result.activeAfter.any((row) => row.text.contains('Useful context')),
        isTrue,
      );
      expect((await store.getSession(session.id))!.compressionCount, 1);
      final after = await store.activeMessages(session.id);
      expect(after.every((row) => row.seq > before.last.seq), isTrue);
      final second = await compressor.compress(
        store: store,
        session: (await store.getSession(session.id))!,
        active: after,
        contextLength: 128000,
        force: true,
        summarizer:
            ({
              required instructions,
              required transcript,
              required maxOutputTokens,
            }) async => 'new summary',
      );
      expect(second.applied, isTrue);
      expect(
        second.activeAfter.any((row) => row.copyOfId == after.first.id),
        isFalse,
      );
    },
  );

  test('failed summarizer uses deterministic fallback', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversationId = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Fallback'));
    final store = DriftSessionStore(db);
    final session = await store.openChatSession(conversationId);
    final before = await store.append(session.id, [
      for (var i = 0; i < 30; i++)
        SessionMessageDraft(
          role: i == 4
              ? SessionRole.assistant
              : i == 5
              ? SessionRole.tool
              : i.isEven
              ? SessionRole.user
              : SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('Text $i')],
          toolCallId: i == 5 ? 'failed-write' : null,
          toolName: i == 5 ? 'write_file' : null,
          display: SessionDisplayMetadata(
            outcome: i == 5 ? SessionToolOutcome.denied : null,
          ),
          toolCalls: i == 4
              ? const [
                  SessionToolCall(
                    id: 'failed-write',
                    name: 'write_file',
                    argumentsJson: '{"path":"/chat/never-created.md"}',
                  ),
                ]
              : const [],
        ),
    ]);
    final result = await compressor.compress(
      store: store,
      session: session,
      active: before,
      contextLength: 128000,
      force: true,
      summarizer:
          ({
            required instructions,
            required transcript,
            required maxOutputTokens,
          }) async => throw StateError('service unavailable'),
    );
    expect(result.usedFallbackSummary, isTrue);
    expect(
      result.activeAfter.any((row) => row.text.contains('User asks:')),
      isTrue,
    );
    final fallbackText = result.activeAfter.map((row) => row.text).join('\n');
    expect(fallbackText, isNot(contains('Files touched:')));
    expect(
      fallbackText,
      contains('File paths requested: /chat/never-created.md'),
    );
    expect(fallbackText, contains('[write_file] outcome=denied effect=none'));
    final second = await compressor.compress(
      store: store,
      session: (await store.getSession(session.id))!,
      active: result.activeAfter,
      contextLength: 128000,
      force: true,
      summarizer:
          ({
            required instructions,
            required transcript,
            required maxOutputTokens,
          }) async => throw StateError('still unavailable'),
    );
    expect(second.usedFallbackSummary, isTrue);
    final twice = (await store.getSession(session.id))!;
    expect(
      compressor.shouldCompress(
        promptTokens: 100000,
        contextLength: 128000,
        session: twice,
      ),
      isFalse,
    );
  });

  test(
    'tail boundary keeps a call with its result and strips old images',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversationId = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Groups'));
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(conversationId);
      final oldImage = SessionImagePart(
        file: WorkspaceFileRef(
          fileUuid: 'old',
          path: WorkspacePath.parse('/chat/old.png'),
        ),
        mimeType: 'image/png',
      );
      final newImage = SessionImagePart(
        file: WorkspaceFileRef(
          fileUuid: 'new',
          path: WorkspacePath.parse('/chat/new.png'),
        ),
        mimeType: 'image/png',
      );
      final drafts = <SessionMessageDraft>[
        SessionMessageDraft(
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: [const SessionTextPart('old'), oldImage],
        ),
        for (var i = 1; i < 26; i++)
          SessionMessageDraft(
            role: i.isOdd ? SessionRole.assistant : SessionRole.user,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('turn $i')],
          ),
        const SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [],
          toolCalls: [
            SessionToolCall(
              id: 'c1',
              name: 'read_file',
              argumentsJson: '{"path":"/chat/a"}',
            ),
          ],
        ),
        const SessionMessageDraft(
          role: SessionRole.tool,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('file body')],
          toolCallId: 'c1',
          toolName: 'read_file',
        ),
        SessionMessageDraft(
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: [const SessionTextPart('new'), newImage],
        ),
        const SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart('reply')],
        ),
      ];
      final before = await store.append(session.id, drafts);
      final smallTail = ContextCompressor(
        config: const CompressionConfig(
          protectLastN: 3,
          maxTailMessageFloor: 3,
          leanTailFloorTokens: 1,
          leanTailCapTokens: 1,
        ),
        texts: const HermesPromptTextsAdapter(),
      );
      final result = await smallTail.compress(
        store: store,
        session: session,
        active: before,
        contextLength: 128000,
        force: true,
        summarizer:
            ({
              required instructions,
              required transcript,
              required maxOutputTokens,
            }) async => 'summary',
      );
      expect(result.applied, isTrue);
      expect(
        result.activeAfter.any(
          (row) => row.toolCalls.any((call) => call.id == 'c1'),
        ),
        isTrue,
      );
      expect(result.activeAfter.any((row) => row.toolCallId == 'c1'), isTrue);
      expect(
        result.activeAfter.first.text,
        contains('[image omitted after compaction]'),
      );
      expect(
        result.activeAfter
            .lastWhere((row) => row.role == SessionRole.user)
            .content
            .whereType<SessionImagePart>()
            .length,
        1,
      );
    },
  );

  for (final headRole in [SessionRole.user, SessionRole.assistant]) {
    for (final tailRole in [SessionRole.user, SessionRole.assistant]) {
      test(
        'summary alternation: head ${headRole.name}, tail ${tailRole.name}',
        () async {
          final db = createTestDatabase();
          addTearDown(db.close);
          final conversationId = await db
              .into(db.conversations)
              .insert(ConversationsCompanion.insert(title: 'Alternation'));
          final store = DriftSessionStore(db);
          final session = await store.openChatSession(conversationId);
          final rows = await store.append(session.id, [
            SessionMessageDraft(
              role: headRole,
              kind: SessionMessageKind.normal,
              content: const [SessionTextPart('head')],
            ),
            for (var i = 1; i < 7; i++)
              SessionMessageDraft(
                role: i.isOdd ? SessionRole.assistant : SessionRole.user,
                kind: SessionMessageKind.normal,
                content: [SessionTextPart('middle $i')],
              ),
            SessionMessageDraft(
              role: tailRole,
              kind: SessionMessageKind.normal,
              content: const [SessionTextPart('tail')],
            ),
            const SessionMessageDraft(
              role: SessionRole.user,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart('latest user')],
            ),
            const SessionMessageDraft(
              role: SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart('latest answer')],
            ),
          ]);
          final narrow = ContextCompressor(
            config: const CompressionConfig(
              protectFirstN: 1,
              protectLastN: 3,
              maxTailMessageFloor: 3,
              leanTailFloorTokens: 1,
              leanTailCapTokens: 1,
            ),
            texts: const HermesPromptTextsAdapter(),
          );
          final result = await narrow.compress(
            store: store,
            session: session,
            active: rows,
            contextLength: 128000,
            force: true,
            summarizer:
                ({
                  required instructions,
                  required transcript,
                  required maxOutputTokens,
                }) async => 'summary',
          );
          expect(result.applied, isTrue);
          final summaryRows = result.activeAfter
              .where((row) => row.kind == SessionMessageKind.compactionSummary)
              .toList();
          if (headRole == tailRole) {
            expect(summaryRows, hasLength(1));
            expect(
              summaryRows.single.role,
              headRole == SessionRole.user
                  ? SessionRole.assistant
                  : SessionRole.user,
            );
          } else {
            expect(summaryRows, isEmpty);
            expect(
              result.activeAfter.any(
                (row) => row.text.contains('[PRIOR CONTEXT'),
              ),
              isTrue,
            );
          }
        },
      );
    }
  }
}

class _CompactionTrace extends NoopAgentRunTrace {
  Map<String, Object?>? data;
  @override
  void record(
    AgentTraceKind kind, {
    AgentTraceStatus? status,
    String? name,
    String? callId,
    String? parentCallId,
    int? attempt,
    int? durationMs,
    String? faultCode,
    String? errorMessage,
    String? errorOrigin,
    Map<String, Object?> data = const {},
  }) {
    expect(kind, AgentTraceKind.compaction);
    this.data = data;
  }
}
