// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/conversation_preferences_store.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/hermes/hermes_history_import_wire.dart';
import 'package:unboundchat/services/hermes/hermes_history_import_diagnostics.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const gateway = 'gw-fixture';
const root = '11111111-1111-4111-8111-111111111111';
Map<String, dynamic> clone(dynamic v) =>
    jsonDecode(jsonEncode(v)) as Map<String, dynamic>;
void main() {
  final vectors =
      jsonDecode(
            File('protocol/vectors/history-import-v1.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  for (final name in ['requests', 'results']) {
    final validate = name == 'requests'
        ? validateHistoryImportRequest
        : validateHistoryImportResult;
    for (final entry in (vectors[name]['positive'] as List).indexed) {
      test(
        'shared history $name valid ${entry.$1}',
        () => validate(clone(entry.$2)),
      );
    }
    for (final entry in (vectors[name]['negative'] as List).indexed) {
      test(
        'shared history $name invalid ${entry.$1}',
        () =>
            expect(() => validate(clone(entry.$2)), throwsA(isA<Exception>())),
      );
    }
  }
  late AppDatabase db;
  late DriftHermesMessengerRepository repo;
  late List<String> logs;
  setUp(() async {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = DriftHermesMessengerRepository(
      db,
      historyDiagnostics: recordHermesHistoryDiagnostic,
    );
    await repo.bindChannel(
      gatewayId: gateway,
      localDeviceId: root,
      channelId: root,
      displayName: 'Fixture',
    );
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    await db.close();
  });
  Map<String, dynamic> begin() => clone(vectors['results']['positive'][1]);
  Map<String, dynamic> page() => clone(vectors['results']['positive'][2]);

  test(
    'a preference received before history import applies on arrival',
    () async {
      final result = begin();
      final identity = jsonEncode([
        'hermes',
        gateway,
        (result['session'] as Map)['conversation'],
      ]);
      await db
          .into(db.conversationPreferences)
          .insert(
            ConversationPreferencesCompanion.insert(
              identity: identity,
              syncId: ConversationPreferencesStore.syncIdFor(identity),
              isBookmarked: true,
              editedAtMicros: 1,
              pendingSync: const Value(false),
            ),
          );
      final id = await repo.applyHistoryImport(gateway, result);
      final conversation = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(id))).getSingle();
      expect(conversation.isBookmarked, true);
      expect(conversation.pendingSync, false);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      expect(logs.join('\n'), contains('event=sync.preference_apply.ok'));
    },
  );

  void expectFailed() {
    expect(logs.join('\n'), contains('event=api.history_import.failed'));
    expect(logs.join('\n'), contains('errorCode=agent_session_persist_failed'));
    expect(logs.join('\n'), isNot(contains('private-canary')));
  }

  test(
    'checkpoint inventory skips malformed rows without changing settings',
    () async {
      final valid = await repo.applyHistoryImport(gateway, begin());
      final malformed = [
        'private-canary{',
        '[]',
        'null',
        '{"historyImport":7}',
      ];
      final ids = <int>[];
      for (final (index, settings) in malformed.indexed) {
        final row = await repo.bindChannel(
          gatewayId: gateway,
          localDeviceId: root,
          channelId: 'invalid-$index',
          displayName: 'Fixture',
        );
        ids.add(row.conversationId);
        await (db.update(
          db.hermesChannelBindings,
        )..where((t) => t.conversationId.equals(row.conversationId))).write(
          const HermesChannelBindingsCompanion(origin: Value('history_import')),
        );
        await (db.update(db.conversations)
              ..where((t) => t.id.equals(row.conversationId)))
            .write(ConversationsCompanion(agentSettings: Value(settings)));
      }
      logs.clear();
      final checkpoints = await repo.historyImportCheckpoints(gateway);
      expect(checkpoints, hasLength(1));
      expect(checkpoints.single['conversationId'], valid);
      for (final (index, id) in ids.indexed) {
        final row = await (db.select(
          db.conversations,
        )..where((t) => t.id.equals(id))).getSingle();
        expect(row.agentSettings, malformed[index]);
      }
      final degraded = logs.where(
        (line) => line.contains('event=api.history_import.degraded'),
      );
      expect(degraded, hasLength(1));
      expect(degraded.single, contains('count=4'));
      expect(
        degraded.single,
        contains('errorCode=hermes_history_settings_invalid'),
      );
      expect(degraded.single, contains('errorRuntimeType=FormatException'));
      expect(logs.join(), isNot(contains('private-canary')));
      expect(logs.join(), isNot(contains('event=api.history_import.failed')));
    },
  );

  test(
    'run metadata commits with checkpoints and survives control replies',
    () async {
      final id = await repo.applyHistoryImport(
        gateway,
        begin(),
        run: 'run-fixture',
        runTotal: 2,
      );
      expect(
        await repo.historyImportCheckpoint(id),
        containsPair('run', 'run-fixture'),
      );
      expect(
        await repo.historyImportCheckpoint(id),
        containsPair('runTotal', 2),
      );
      final cancel = begin()
        ..['command'] = 'cancel'
        ..['state'] = 'cancelled';
      await repo.applyHistoryImport(gateway, cancel);
      final resume = begin()..['command'] = 'resume';
      await repo.applyHistoryImport(gateway, resume);
      await repo.applyHistoryImport(gateway, page());
      final restored = await repo.historyImportCheckpoints(gateway);
      expect(restored.single['conversationId'], id);
      expect(restored.single['run'], 'run-fixture');
      expect(restored.single['runTotal'], 2);
      expect(restored.single['state'], 'complete');
      expect(await repo.historyImportCheckpoints('another-gateway'), isEmpty);
    },
  );

  test(
    'imports roles, time, source and unavailable media; retries never duplicate',
    () async {
      final id = await repo.applyHistoryImport(gateway, begin());
      final p = page();
      p['events'][0]['text'] = 'private-canary';
      await repo.applyHistoryImport(gateway, p);
      await repo.applyHistoryImport(gateway, p);
      final rows = await (db.select(
        db.messages,
      )..where((t) => t.conversationId.equals(id))).get();
      expect(rows, hasLength(1));
      expect(rows.single.content, 'private-canary');
      expect(rows.single.role, MessageRole.user);
      expect(rows.single.createdAt.millisecondsSinceEpoch, 101000);
      expect(
        jsonDecode(
          rows.single.requestMetadata!,
        )['historyImport']['unavailableMedia'],
        1,
      );
      expect(
        await repo.historyImportCheckpoint(id),
        containsPair('importedFrom', 'telegram'),
      );
      expect(
        await repo.historyImportCheckpoint(id),
        containsPair('readOnly', true),
      );
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).receiveCursor,
        0,
      );
      expect(logs.join(), isNot(contains('private-canary')));
    },
  );
  test('new job re-import retains one conversation and one message', () async {
    final id = await repo.applyHistoryImport(gateway, begin());
    await repo.applyHistoryImport(gateway, page());
    final b = begin()..['job'] = 'e' * 32;
    final p = page()..['job'] = 'e' * 32;
    expect(await repo.applyHistoryImport(gateway, b), id);
    await repo.applyHistoryImport(gateway, p);
    expect(await db.select(db.messages).get(), hasLength(1));
  });
  for (final change in ['changed', 'appended', 'shortened', 'exact']) {
    test('finished message re-import: $change', () async {
      final original = '🦀' * 6000;
      await repo.applyHistoryImport(gateway, begin());
      final first = page();
      first['events'][0]['text'] = original;
      await repo.applyHistoryImport(gateway, first);
      final saved = await db.select(db.messages).getSingle();

      // Recreate the reader so no in-memory state can protect the old text.
      repo = DriftHermesMessengerRepository(
        db,
        historyDiagnostics: recordHermesHistoryDiagnostic,
      );
      await repo.applyHistoryImport(gateway, begin()..['job'] = 'e' * 32);
      final again = clone(first)..['job'] = 'e' * 32;
      logs.clear();
      if (change == 'changed') {
        again['events'][0]['text'] = 'private-canary${'🦀' * 5986}';
      } else if (change == 'shortened') {
        again['events'][0]['text'] = '🦀' * 5999;
      } else if (change == 'appended') {
        again['state'] = 'active';
        again['events'][0]['final'] = false;
        again['next'] = {'after': 0, 'offset': 6000};
        await repo.applyHistoryImport(gateway, again);
        final stillFinished = await db.select(db.messages).getSingle();
        expect(
          jsonDecode(stillFinished.requestMetadata!)['historyImport'],
          jsonDecode(saved.requestMetadata!)['historyImport'],
        );
        again['cursor'] = again['next'];
        again['next'] = first['next'];
        again['state'] = 'complete';
        again['events'][0]['offset'] = 6000;
        again['events'][0]['text'] = 'private-canary';
        again['events'][0]['final'] = true;
      }
      if (change == 'exact') {
        await repo.applyHistoryImport(gateway, again);
        expect(logs.join(), contains('event=api.history_import.ok'));
      } else {
        await expectLater(
          repo.applyHistoryImport(gateway, again),
          throwsStateError,
        );
        expectFailed();
        expect(
          logs.join(),
          contains(
            change == 'changed'
                ? 'reason=finished_text'
                : 'reason=finished_length',
          ),
        );
      }
      final retained = await db.select(db.messages).getSingle();
      expect(retained.content, original);
      expect(retained.requestMetadata, saved.requestMetadata);
      final metadata = jsonDecode(retained.requestMetadata!)['historyImport'];
      expect(metadata['complete'], true);
      expect(metadata['finishedLength'], 6000);
      expect(metadata['textHash'], matches(RegExp(r'^[a-f0-9]{64}$')));
    });
  }
  test(
    'shorter final fragment cannot finish a longer partial message',
    () async {
      await repo.applyHistoryImport(gateway, begin());
      final first = page()
        ..['state'] = 'active'
        ..['next'] = {'after': 0, 'offset': 5};
      first['events'][0]['text'] = 'hello';
      first['events'][0]['final'] = false;
      await repo.applyHistoryImport(gateway, first);
      await repo.applyHistoryImport(gateway, begin()..['job'] = 'e' * 32);
      final shorter = page()..['job'] = 'e' * 32;
      shorter['events'][0]['text'] = 'hell';
      await expectLater(
        repo.applyHistoryImport(gateway, shorter),
        throwsStateError,
      );
      expect((await db.select(db.messages).getSingle()).content, 'hello');
      expectFailed();
    },
  );
  test('finished hello cannot become hell on a new job', () async {
    await repo.applyHistoryImport(gateway, begin());
    final first = page();
    first['events'][0]['text'] = 'hello';
    await repo.applyHistoryImport(gateway, first);
    await repo.applyHistoryImport(gateway, begin()..['job'] = 'e' * 32);
    final shorter = page()..['job'] = 'e' * 32;
    shorter['events'][0]['text'] = 'hell';
    await expectLater(
      repo.applyHistoryImport(gateway, shorter),
      throwsStateError,
    );
    expect((await db.select(db.messages).getSingle()).content, 'hello');
    expectFailed();
    expect(logs.join(), contains('reason=finished_length'));
  });
  test(
    'empty final fragment seals a previously saved partial message',
    () async {
      await repo.applyHistoryImport(gateway, begin());
      final first = page()
        ..['state'] = 'active'
        ..['next'] = {'after': 0, 'offset': 5};
      first['events'][0]['text'] = 'hello';
      first['events'][0]['final'] = false;
      await repo.applyHistoryImport(gateway, first);
      final last = page()..['cursor'] = first['next'];
      last['events'][0]['text'] = '';
      last['events'][0]['offset'] = 5;
      await repo.applyHistoryImport(gateway, last);
      final row = await db.select(db.messages).getSingle();
      final metadata = jsonDecode(row.requestMetadata!)['historyImport'];
      expect(metadata['complete'], true);
      expect(metadata['finishedLength'], 5);
      expect(
        metadata['textHash'],
        '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824',
      );
    },
  );
  test(
    'saved text hash detects changed local text and logs a safe reason',
    () async {
      await repo.applyHistoryImport(gateway, begin());
      await repo.applyHistoryImport(gateway, page());
      final row = await db.select(db.messages).getSingle();
      await (db.update(db.messages)..where((t) => t.id.equals(row.id))).write(
        const MessagesCompanion(content: Value('private-canary')),
      );
      await repo.applyHistoryImport(gateway, begin()..['job'] = 'e' * 32);
      logs.clear();
      await expectLater(
        repo.applyHistoryImport(gateway, page()..['job'] = 'e' * 32),
        throwsStateError,
      );
      expectFailed();
      expect(logs.join(), contains('reason=finished_integrity'));
    },
  );
  test(
    'old completed metadata is protected and gains a length and hash',
    () async {
      await repo.applyHistoryImport(gateway, begin());
      await repo.applyHistoryImport(gateway, page());
      final row = await db.select(db.messages).getSingle();
      final oldMetadata =
          jsonDecode(row.requestMetadata!) as Map<String, dynamic>;
      (oldMetadata['historyImport'] as Map)
        ..remove('finishedLength')
        ..remove('textHash');
      await (db.update(db.messages)..where((t) => t.id.equals(row.id))).write(
        MessagesCompanion(requestMetadata: Value(jsonEncode(oldMetadata))),
      );
      await repo.applyHistoryImport(gateway, begin()..['job'] = 'e' * 32);
      final longer = page()..['job'] = 'e' * 32;
      longer['events'][0]['text'] = '${row.content}private-canary';
      await expectLater(
        repo.applyHistoryImport(gateway, longer),
        throwsStateError,
      );
      expectFailed();
      expect(logs.join(), contains('reason=finished_length'));
      await repo.applyHistoryImport(gateway, page()..['job'] = 'e' * 32);
      final retained = await db.select(db.messages).getSingle();
      final metadata = jsonDecode(retained.requestMetadata!)['historyImport'];
      expect(retained.content, row.content);
      expect(metadata['complete'], true);
      expect(metadata['finishedLength'], row.content.runes.length);
      expect(metadata['textHash'], matches(RegExp(r'^[a-f0-9]{64}$')));
    },
  );
  test('fragment cursor, cancel and resume survive a new repository', () async {
    final id = await repo.applyHistoryImport(gateway, begin());
    final first = page();
    first['state'] = 'active';
    first['events'][0]['text'] = '🦀';
    first['events'][0]['final'] = false;
    first['next'] = {'after': 0, 'offset': 1};
    await repo.applyHistoryImport(gateway, first);
    final cancel = begin()
      ..['command'] = 'cancel'
      ..['state'] = 'cancelled'
      ..['cursor'] = first['next'];
    await repo.applyHistoryImport(gateway, cancel);
    repo = DriftHermesMessengerRepository(
      db,
      historyDiagnostics: recordHermesHistoryDiagnostic,
    );
    expect((await repo.historyImportCheckpoint(id))!['state'], 'cancelled');
    await repo.applyHistoryImport(
      gateway,
      clone(cancel)
        ..['command'] = 'resume'
        ..['state'] = 'active',
    );
    final last = page()..['cursor'] = first['next'];
    last['events'][0]['offset'] = 1;
    last['events'][0]['text'] = 'done';
    await repo.applyHistoryImport(gateway, last);
    expect((await db.select(db.messages).getSingle()).content, '🦀done');
    expect((await repo.historyImportCheckpoint(id))!['state'], 'complete');
  });
  test(
    'resume progress never marks an uncommitted final page imported',
    () async {
      final id = await repo.applyHistoryImport(gateway, begin());
      final resume = begin()
        ..['command'] = 'resume'
        ..['state'] = 'complete'
        ..['cursor'] = {'after': 999, 'offset': 0};
      await repo.applyHistoryImport(gateway, resume);
      final checkpoint = (await repo.historyImportCheckpoint(id))!;
      expect(checkpoint['cursor'], {'after': 0, 'offset': 0});
      expect(checkpoint['state'], 'active');
      await repo.applyHistoryImport(gateway, page());
      expect((await repo.historyImportCheckpoint(id))!['state'], 'complete');
    },
  );
  test('send and rename fail closed; no outbox work is created', () async {
    final id = await repo.applyHistoryImport(gateway, begin());
    await expectLater(
      repo.queueText(conversationId: id, text: 'private-canary'),
      throwsA(isA<Exception>()),
    );
    final rename = await repo.renameConversation(id, title: 'private-canary');
    expect(rename.value, isNull);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    expect(logs.join(), contains('event=api.history_import.blocked'));
  });
  test('bad page rolls back text and cursor and logs failure', () async {
    final id = await repo.applyHistoryImport(gateway, begin());
    final p = page();
    p['events'][0]['offset'] = 5;
    await expectLater(repo.applyHistoryImport(gateway, p), throwsStateError);
    expect(await db.select(db.messages).get(), isEmpty);
    expect((await repo.historyImportCheckpoint(id))!['cursor'], {
      'after': 0,
      'offset': 0,
    });
    expectFailed();
  });
  test('invalid wire, missing gateway and bad cursor are logged', () async {
    await expectLater(
      repo.applyHistoryImport(gateway, {'command': 'bad'}),
      throwsA(isA<Exception>()),
    );
    expectFailed();
    logs.clear();
    await expectLater(
      repo.applyHistoryImport('missing', begin()),
      throwsStateError,
    );
    expectFailed();
    logs.clear();
    await repo.applyHistoryImport(gateway, begin());
    final p = page()..['cursor'] = {'after': 5, 'offset': 0};
    await expectLater(repo.applyHistoryImport(gateway, p), throwsStateError);
    expectFailed();
  });
  test(
    'source milliseconds and unknown roles stay in local metadata',
    () async {
      await repo.applyHistoryImport(gateway, begin());
      final p = page();
      p['events'][0]['role'] = 'developer';
      p['events'][0]['at'] = 101234;
      await repo.applyHistoryImport(gateway, p);
      final b = begin()..['job'] = 'e' * 32;
      final again = clone(p)..['job'] = 'e' * 32;
      await repo.applyHistoryImport(gateway, b);
      await repo.applyHistoryImport(gateway, again);
      final message = await db.select(db.messages).getSingle();
      expect(
        jsonDecode(message.requestMetadata!)['historyImport']['role'],
        'developer',
      );
      expect(
        jsonDecode(message.requestMetadata!)['historyImport']['at'],
        101234,
      );
      expect(
        (await db.select(db.hermesMessageBindings).getSingle())
            .relayCreatedAtMs,
        101234,
      );
      expect(logs.join(), contains('event=api.history_import.degraded'));
    },
  );
  test('changed replay is rejected and original text remains', () async {
    await repo.applyHistoryImport(gateway, begin());
    await repo.applyHistoryImport(gateway, page());
    final changed = page();
    changed['events'][0]['text'] = 'private-canary';
    await expectLater(
      repo.applyHistoryImport(gateway, changed),
      throwsStateError,
    );
    expect((await db.select(db.messages).getSingle()).content, 'Fixture 🦀');
    expectFailed();
  });
  test(
    'deleted and mismatched source conversations cannot be revived',
    () async {
      final id = await repo.applyHistoryImport(gateway, begin());
      final changed = begin();
      changed['session']['importedFrom'] = 'discord';
      await expectLater(
        repo.applyHistoryImport(gateway, changed),
        throwsStateError,
      );
      expectFailed();
      logs.clear();
      await (db.update(db.conversations)..where((t) => t.id.equals(id))).write(
        const ConversationsCompanion(isDeleted: Value(true)),
      );
      await expectLater(
        repo.applyHistoryImport(gateway, begin()),
        throwsStateError,
      );
      expectFailed();
    },
  );
  test('control without a local checkpoint fails and logs', () async {
    final cancel = begin()
      ..['command'] = 'cancel'
      ..['state'] = 'cancelled';
    await expectLater(
      repo.applyHistoryImport(gateway, cancel),
      throwsStateError,
    );
    expect(await db.select(db.messages).get(), isEmpty);
    expectFailed();
  });
  for (final change in ['text', 'role']) {
    test(
      're-import with changed $change fails without a second message',
      () async {
        await repo.applyHistoryImport(gateway, begin());
        await repo.applyHistoryImport(gateway, page());
        final b = begin()..['job'] = 'e' * 32;
        final p = page()..['job'] = 'e' * 32;
        p['events'][0][change] = change == 'role'
            ? 'assistant'
            : 'private-canary';
        await repo.applyHistoryImport(gateway, b);
        await expectLater(
          repo.applyHistoryImport(gateway, p),
          throwsStateError,
        );
        expect(await db.select(db.messages).get(), hasLength(1));
        expectFailed();
      },
    );
  }
  test('empty historical session can complete at the zero cursor', () async {
    final id = await repo.applyHistoryImport(gateway, begin());
    final p = page()
      ..['events'] = <Object?>[]
      ..['next'] = {'after': 0, 'offset': 0};
    await repo.applyHistoryImport(gateway, p);
    await repo.applyHistoryImport(gateway, p);
    expect((await repo.historyImportCheckpoint(id))!['state'], 'complete');
    expect(await db.select(db.messages).get(), isEmpty);
  });
  test('extension payload accepts only connector-authenticated results', () {
    final payload = {
      'kind': 'app_v3',
      'operation': 'history_import_v1_result',
      'request_id': 'a' * 32,
      'scope': null,
      'body': page(),
      'preview': null,
    };
    validateHermesE2ePayload(
      payload,
      sender: 'connector',
      endpoint: 'phone',
      connector: 'connector',
      binding: gateway,
    );
    expect(
      () => validateHermesE2ePayload(
        payload,
        sender: 'stranger',
        endpoint: 'phone',
        connector: 'connector',
        binding: gateway,
      ),
      throwsA(isA<Exception>()),
    );
  });
}
