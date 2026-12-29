// SPDX-License-Identifier: MIT
// Proposed product regression; deliberately unexecuted during paired-run freeze.
// Uses synthetic public-source data, real Drift history and native compressor.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/compression/context_compressor.dart';
import 'package:unboundchat/services/agent/runtime/compression/compaction_source_evidence.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../helpers/test_database.dart';

List<SessionMessageDraft> _reads(List<Map<String, Object?>> results) => [
  SessionMessageDraft(
    role: SessionRole.assistant,
    kind: SessionMessageKind.normal,
    content: const [],
    toolCalls: [
      for (var i = 0; i < results.length; i++)
        SessionToolCall(
          id: 'read-$i',
          name: 'read_file',
          argumentsJson: jsonEncode({
            'path': results[i]['path'],
            'offset': 1,
            'limit': 2000,
          }),
        ),
    ],
  ),
  for (var i = 0; i < results.length; i++)
    SessionMessageDraft(
      role: SessionRole.tool,
      kind: SessionMessageKind.normal,
      content: [SessionTextPart(jsonEncode(results[i]))],
      toolCallId: 'read-$i',
      toolName: 'read_file',
    ),
];

Map<String, SessionToolCall> _calls(List<SessionMessage> rows) => {
  for (final row in rows)
    for (final call in row.toolCalls) call.id: call,
};

class _BeforeCompactionStateStore extends DriftSessionStore {
  _BeforeCompactionStateStore(super.db);
  @override
  Future<List<SessionMessage>> compact(
    int sessionId, {
    required List<int> deactivateIds,
    required List<SessionMessageDraft> replacement,
    void Function()? requireCurrent,
    AgentSessionStatePatch Function(List<SessionMessage> inserted)? statePatch,
  }) async {
    // A genuine competing state update after the compressor's budget read.
    await patchSession(
      sessionId,
      AgentSessionStatePatch(stateUpdates: {'unrelated': 'x' * 65400}),
    );
    return super.compact(
      sessionId,
      deactivateIds: deactivateIds,
      replacement: replacement,
      requireCurrent: requireCurrent,
      statePatch: statePatch,
    );
  }
}

void main() {
  test(
    '32 large sources have bounded fair excerpts and unresolved provenance',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(title: 'Bounded synthetic sources'),
          );
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(chat);
      final results = [
        for (var i = 0; i < 32; i++)
          {
            'path': '/chat/source-$i.txt',
            'revision': 3,
            'content':
                'Source $i beginning; method=measured.\n'
                '${List.filled(600, 'Synthetic padding ${'x' * 60}').join('\n')}\n'
                'Source $i middle; method=modelled, disagreement unresolved.\n'
                '${List.filled(600, 'Synthetic padding ${'x' * 60}').join('\n')}\n'
                'Source $i end; missing scope must be reread.',
            'total_lines': 1203,
            'truncated': false,
          },
      ];
      final rows = await store.append(session.id, _reads(results));
      final prepared = prepareCompactionSourceEvidence(
        historical: rows,
        calls: _calls(rows),
        ordinaryTranscript: 'Later ordinary history',
        maxChars: 40000,
      );
      expect(prepared.transcript.length, lessThanOrEqualTo(40000));
      expect(prepared.transcript, contains('reread required'));
      expect(prepared.provenance, contains('not current'));
      expect((prepared.ledger['sources'] as List).length, 32);
      for (final result in results) {
        final digest = sha256
            .convert(utf8.encode(result['content'] as String))
            .toString();
        expect(prepared.transcript, contains(result['path']));
        expect(prepared.provenance, contains(digest));
        expect(prepared.transcript, isNot(contains(result['content'])));
      }
      // Every excerpt is independently parseable quoted data, including flags.
      final excerpts = prepared.transcript
          .split('QUOTED SOURCE EXCERPTS:\n')
          .last;
      final frames = excerpts
          .split('\n')
          .where((line) => line.startsWith('{'))
          .map((line) => jsonDecode(line) as Map)
          .toList();
      expect(frames.length, 32);
      expect(frames.every((frame) => frame['reread_required'] == true), true);
      expect(
        frames.every((frame) => (frame['omitted_chars'] as int) > 0),
        true,
      );
      expect(await store.activeMessages(session.id), hasLength(rows.length));
    },
  );

  test(
    'tight bounds Unicode huge paths and duplicate references fail honest',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(title: 'Unicode synthetic sources'),
          );
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(chat);
      final rows = await store.append(
        session.id,
        _reads([
          for (var i = 0; i < 160; i++)
            {
              'path': '/chat/${'path' * 2000}.txt',
              'revision': 3,
              'content': '🚀"\n' * 1900,
              'total_lines': 1901,
              'truncated': false,
            },
        ]),
      );
      for (final bound in [64, 1024, 40000]) {
        final prepared = prepareCompactionSourceEvidence(
          historical: rows,
          calls: _calls(rows),
          ordinaryTranscript: '🚀ordinary\n' * 10000,
          maxChars: bound,
        );
        expect(prepared.transcript.length, lessThanOrEqualTo(bound));
        expect(prepared.provenance.length, lessThanOrEqualTo(bound));
        expect(
          utf8.decode(utf8.encode(prepared.transcript)),
          prepared.transcript,
        );
        expect(prepared.transcript, contains('reread'));
        for (final line in prepared.transcript.split('\n')) {
          if (line.startsWith('{')) expect(jsonDecode(line), isA<Map>());
        }
      }
    },
  );

  test('Unicode excerpt omission counts actual retained code units', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final chat = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(title: 'Astral excerpt boundary'),
        );
    final store = DriftSessionStore(db);
    final session = await store.openChatSession(chat);
    final content = '🚀' * 10000;
    final rows = await store.append(
      session.id,
      _reads([
        {
          'path': '/chat/astral.txt',
          'revision': 1,
          'content': content,
          'total_lines': 1,
          'truncated': false,
        },
      ]),
    );
    final prepared = prepareCompactionSourceEvidence(
      historical: rows,
      calls: _calls(rows),
      ordinaryTranscript: '',
      maxChars: 4096,
    );
    final frames = prepared.transcript
        .split('\n')
        .where((line) => line.startsWith('{'))
        .map((line) => jsonDecode(line) as Map)
        .where((frame) => frame['excerpts'] is List)
        .toList();
    expect(frames, hasLength(1));
    final excerpts = frames.single['excerpts'] as List;
    final retained = excerpts.fold<int>(0, (sum, item) {
      final text = (item as Map)['text'] as String;
      expect(utf8.decode(utf8.encode(text)), text);
      return sum + text.length;
    });
    expect(frames.single['omitted_chars'], content.length - retained);
    expect(prepared.transcript.length, lessThanOrEqualTo(4096));
  });

  test(
    'native snapshots dedup exact slices and keep conflicting revisions',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Snapshot revisions'));
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(chat);
      final rows = await store.append(
        session.id,
        _reads([
          for (final revision in [3, 3, 4])
            {
              'path': '/chat/source.txt',
              'revision': revision,
              'content': 'Synthetic coefficient=42.75; method=measured.',
              'total_lines': 1,
              'truncated': false,
            },
        ]),
      );
      final prepared = prepareCompactionSourceEvidence(
        historical: rows,
        calls: _calls(rows),
        ordinaryTranscript: '',
        maxChars: 40000,
      );
      final sources = (prepared.ledger['sources'] as List).cast<Map>();
      expect(sources, hasLength(2));
      expect(sources.first['row_ids'], hasLength(2));
      expect(sources.map((source) => source['revision']), [3, 4]);
      expect(
        sources.every((source) => source['revision_is_snapshot'] == true),
        true,
      );
      final resumed = prepareCompactionSourceEvidence(
        historical: const [],
        calls: const {},
        ordinaryTranscript: '',
        maxChars: 40000,
        previousEvidence: jsonDecode(jsonEncode(prepared.ledger)),
      );
      expect((resumed.ledger['sources'] as List), hasLength(2));
      expect(resumed.provenance, contains('reread required'));
      expect(resumed.transcript, isNot(contains('coefficient=42.75')));
      final invalid = prepareCompactionSourceEvidence(
        historical: const [],
        calls: const {},
        ordinaryTranscript: 'Ordinary history',
        maxChars: 1024,
        previousEvidence: {'version': 99, 'sources': 'model invented metadata'},
      );
      expect(invalid.transcript, isNot(contains('model invented')));
      expect(invalid.provenance, contains('reread required'));
    },
  );

  for (final inProtectedPrefix in [true, false]) {
    test('compaction preserves source evidence before stubbing '
        '${inProtectedPrefix ? 'initial' : 'middle'} tool cohort', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final chat = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Synthetic evidence retention',
            ),
          );
      final store = DriftSessionStore(db);
      final session = await store.openChatSession(chat);
      const instructions =
          'Compare the two sources. Preserve disagreement and cite source paths.';
      const evidence = {
        '/chat/source-a.txt': [
          'Reported coefficient=42.75; method=measured.',
          'Observation period=20 years; uncertainty=instrument calibration.',
          'Allocation=cut-off; downstream losses=included.',
        ],
        '/chat/source-b.txt': [
          'Reported coefficient=39.50; method=modelled.',
          'Observation period=25 years; uncertainty=scenario sensitivity.',
          'Allocation=avoided burden; downstream losses=excluded.',
        ],
      };
      final sourceContents = {
        for (final entry in evidence.entries)
          entry.key: [
            entry.value.first,
            ...List.filled(200, 'Synthetic table row'),
            entry.value[1],
            ...List.filled(200, 'Synthetic table row'),
            entry.value.last,
          ].join('\n'),
      };
      final sourceHashes = {
        for (final entry in sourceContents.entries)
          entry.key: sha256.convert(utf8.encode(entry.value)).toString(),
      };
      final bodies = <String, String>{
        for (final entry in evidence.entries)
          entry.key: jsonEncode({
            'path': entry.key,
            'content': sourceContents[entry.key],
            'revision': 3,
            'total_lines': 403,
            'truncated': false,
          }),
      };
      final before = await store.append(session.id, [
        const SessionMessageDraft(
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: [SessionTextPart(instructions)],
        ),
        if (!inProtectedPrefix) ...[
          const SessionMessageDraft(
            role: SessionRole.assistant,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('I will compare the primary evidence.')],
          ),
          const SessionMessageDraft(
            role: SessionRole.user,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart('Keep the two methods distinct.')],
          ),
        ],
        SessionMessageDraft(
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: const [],
          toolCalls: [
            for (var i = 0; i < evidence.length; i++)
              SessionToolCall(
                id: 'source-$i',
                name: 'read_file',
                argumentsJson: jsonEncode({
                  'path': evidence.keys.elementAt(i),
                  'offset': 1,
                  'limit': 403,
                }),
              ),
          ],
        ),
        for (var i = 0; i < evidence.length; i++)
          SessionMessageDraft(
            role: SessionRole.tool,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart(bodies[evidence.keys.elementAt(i)]!)],
            toolCallId: 'source-$i',
            toolName: 'read_file',
          ),
        for (var i = 0; i < 24; i++)
          SessionMessageDraft(
            role: i.isEven ? SessionRole.assistant : SessionRole.user,
            kind: SessionMessageKind.normal,
            content: [
              SessionTextPart('Later unrelated synthetic discussion $i'),
            ],
          ),
      ]);
      String? observedTranscript;
      final result =
          await ContextCompressor(
            texts: const HermesPromptTextsAdapter(),
          ).compress(
            store: store,
            session: session,
            active: before,
            contextLength: 258400,
            maxOutputTokens: 4096,
            force: true,
            summarizer:
                ({
                  required instructions,
                  required transcript,
                  required maxOutputTokens,
                }) async {
                  observedTranscript = transcript;
                  // The test summarizer never invents facts missing from its input.
                  return evidence.entries
                      .where(
                        (entry) =>
                            entry.value.every(transcript.contains) &&
                            transcript.contains(entry.key) &&
                            RegExp(
                              r'revision[\s"\x27:=]+3\b',
                            ).hasMatch(transcript) &&
                            transcript.contains(sourceHashes[entry.key]!),
                      )
                      .map(
                        (entry) =>
                            '${entry.key}: ${entry.value.join(' ')} revision=3 '
                            'returned_text_sha256=${sourceHashes[entry.key]}',
                      )
                      .join('\n');
                },
          );
      expect(result.applied, true);
      final after = await store.activeMessages(session.id);
      expect(after.any((row) => row.text.contains(instructions)), true);
      // Durable history must retain actual original IDs/text after compaction.
      final persisted = await store.page(session.id, limit: 200);
      for (final original in before) {
        final saved = persisted.singleWhere((row) => row.id == original.id);
        expect(saved.text, original.text);
        if (original.role == SessionRole.tool) {
          final read = jsonDecode(saved.text) as Map;
          expect(
            sha256.convert(utf8.encode(read['content'] as String)).toString(),
            sourceHashes[read['path']],
          );
        }
      }
      final calls = {
        for (final row in after)
          for (final call in row.toolCalls) call.id: call,
      };
      final resultIds = after
          .where((row) => row.role == SessionRole.tool)
          .map((row) => row.toolCallId)
          .toList();
      expect(resultIds.toSet().length, resultIds.length);
      expect(calls.keys.toSet(), resultIds.toSet());
      for (final entry in evidence.entries) {
        for (final fact in entry.value) {
          expect(
            observedTranscript,
            contains(fact),
            reason:
                'Beginning, middle and end evidence must reach the '
                'summarizer for these small bounded sources',
          );
          expect(after.map((row) => row.text).join('\n'), contains(fact));
        }
        expect(after.map((row) => row.text).join('\n'), contains(entry.key));
        expect(observedTranscript, contains(sourceHashes[entry.key]!));
        expect(
          after.map((row) => row.text).join('\n'),
          contains(sourceHashes[entry.key]!),
        );
      }
      expect(
        RegExp(r'revision[\s"\x27:=]+3\b').hasMatch(observedTranscript!),
        true,
      );
      expect(after.map((row) => row.text).join('\n'), contains('revision=3'));
      expect(
        after.any((row) => bodies.values.contains(row.text)),
        false,
        reason:
            'Compaction should not repeatedly replay the complete raw table',
      );
      final savedSession = (await store.getSession(session.id))!;
      final firstLedger = savedSession.state['compactionEvidence'] as Map;
      expect(firstLedger['version'], 1);
      expect(firstLedger['sources'], hasLength(2));
      await ContextCompressor(texts: const HermesPromptTextsAdapter()).compress(
        store: store,
        session: savedSession,
        active: after,
        contextLength: 258400,
        maxOutputTokens: 4096,
        force: true,
        summarizer:
            ({
              required instructions,
              required transcript,
              required maxOutputTokens,
            }) async =>
                'Past source facts unresolved; reread the recorded snapshots.',
      );
      final secondSession = (await store.getSession(session.id))!;
      final secondLedger = secondSession.state['compactionEvidence'] as Map;
      expect(secondLedger['sources'], hasLength(2));
      expect(
        jsonEncode(secondLedger).length,
        lessThanOrEqualTo(jsonEncode(firstLedger).length + 150),
      );
      final secondText = (await store.activeMessages(
        session.id,
      )).map((row) => row.text).join('\n');
      for (final digest in sourceHashes.values) {
        expect(secondText, contains(digest));
      }
      expect(secondText, contains('reread required'));
    });
  }

  for (final race in [false, true]) {
    test(
      'state UTF8 bound ${race ? 'race rolls back history' : 'preserves other keys'}',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final chat = await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(title: 'State budget boundary'),
            );
        final DriftSessionStore store = race
            ? _BeforeCompactionStateStore(db)
            : DriftSessionStore(db);
        final session = await store.openChatSession(chat);
        if (!race) {
          await store.patchSession(
            session.id,
            AgentSessionStatePatch(stateUpdates: {'unrelated': 'é' * 32500}),
          );
        }
        final before = await store.append(session.id, [
          ..._reads([
            {
              'path': '/chat/source.txt',
              'revision': 3,
              'content': 'Synthetic evidence.' * 100,
              'total_lines': 1,
              'truncated': false,
            },
          ]),
          for (var i = 0; i < 24; i++)
            SessionMessageDraft(
              role: i.isEven ? SessionRole.user : SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart('Synthetic discussion $i')],
            ),
        ]);
        final work = ContextCompressor(texts: const HermesPromptTextsAdapter())
            .compress(
              store: store,
              session: (await store.getSession(session.id))!,
              active: before,
              contextLength: 258400,
              force: true,
              summarizer:
                  ({
                    required instructions,
                    required transcript,
                    required maxOutputTokens,
                  }) async => 'No unsupported claims.',
            );
        if (race) {
          await expectLater(work, throwsA(isA<SessionPersistenceException>()));
          expect(
            (await store.activeMessages(session.id)).map((row) => row.id),
            before.map((row) => row.id),
          );
        } else {
          expect((await work).applied, true);
          final saved = (await store.getSession(session.id))!;
          expect(saved.state['unrelated'], 'é' * 32500);
          expect(
            utf8.encode(jsonEncode(saved.state)).length,
            lessThanOrEqualTo(65536),
          );
        }
      },
    );
  }

  for (final retireAt in [6, 8]) {
    test(
      'retired currentness rolls back actual history and native ledger at $retireAt',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final chat = await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(title: 'Compaction retirement'),
            );
        final store = DriftSessionStore(db);
        final session = await store.openChatSession(chat);
        final before = await store.append(session.id, [
          ..._reads([
            {
              'path': '/chat/source.txt',
              'revision': 3,
              'content': 'Synthetic evidence.' * 100,
              'total_lines': 1,
              'truncated': false,
            },
          ]),
          for (var i = 0; i < 24; i++)
            SessionMessageDraft(
              role: i.isEven ? SessionRole.user : SessionRole.assistant,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart('Synthetic discussion $i')],
            ),
        ]);
        var guards = 0;
        await expectLater(
          ContextCompressor(texts: const HermesPromptTextsAdapter()).compress(
            store: store,
            session: session,
            active: before,
            contextLength: 258400,
            force: true,
            requireCurrent: () {
              if (++guards == retireAt) {
                throw StateError('Controlled retirement');
              }
            },
            summarizer:
                ({
                  required instructions,
                  required transcript,
                  required maxOutputTokens,
                }) async => 'No unsupported claims.',
          ),
          throwsStateError,
        );
        expect(
          (await store.activeMessages(session.id)).map((row) => row.id),
          before.map((row) => row.id),
        );
        final saved = (await store.getSession(session.id))!;
        expect(saved.state['compactionEvidence'], isNull);
        expect(saved.compressionCount, 0);
      },
    );
  }

  test('native compaction state callbacks cannot partially commit', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final chat = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(title: 'Pure state callback contract'),
        );
    final store = DriftSessionStore(db);
    final session = await store.openChatSession(chat);
    final before = await store.append(session.id, [
      const SessionMessageDraft(
        role: SessionRole.user,
        kind: SessionMessageKind.normal,
        content: [SessionTextPart('Original immutable instructions')],
      ),
    ]);
    for (final mutateRows in [true, false]) {
      await expectLater(
        store.compact(
          session.id,
          deactivateIds: before.map((row) => row.id).toList(),
          replacement: const [
            SessionMessageDraft(
              role: SessionRole.user,
              kind: SessionMessageKind.compactionSummary,
              content: [SessionTextPart('Synthetic summary')],
            ),
          ],
          statePatch: (inserted) {
            if (mutateRows) inserted.clear();
            throw StateError('Controlled callback failure');
          },
        ),
        throwsA(anyOf(isA<UnsupportedError>(), isA<StateError>())),
      );
      expect(
        (await store.activeMessages(session.id)).map((row) => row.id),
        before.map((row) => row.id),
      );
      expect((await store.getSession(session.id))!.state, session.state);
      expect((await store.getSession(session.id))!.compressionCount, 0);
    }
  });
}
