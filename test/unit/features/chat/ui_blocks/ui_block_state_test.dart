// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/ui_block_state_provider.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_state.dart';
import 'package:unboundchat/services/chat/chat_message_history_builder.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../../helpers/test_database.dart';
import '../../../../helpers/test_data_builders.dart';
import '../../../../helpers/test_models.dart';
import '../../../../widget/chat/ui_blocks_fixtures.dart';

void main() {
  test('keys use exact source SHA256 and ordinal', () {
    expect(UiBlockState.key(3, 'abc'), '3:ba7816bf8f01cfea');
    expect(UiBlockState.key(3, 'abc\n'), isNot(UiBlockState.key(3, 'abc')));
    expect(UiBlockState.key(4, 'abc'), isNot(UiBlockState.key(3, 'abc')));
  });

  test(
    'form restoration distinguishes a cleared select from an absent key',
    () {
      final form = fixtureBlock('form');
      expect(UiBlockState.validate(form, {'fields': {}})['fields'], isEmpty);
      final saved = UiBlockState.merge(null, 'form', {
        'fields': {'route': null, 'name': null, 'days': null},
      });
      expect(
        UiBlockState.validate(
          form,
          UiBlockState.decode(saved)['form'],
        )['fields'],
        {'route': null},
      );
    },
  );

  test('version, field, type and range validation; partial text survives', () {
    expect(UiBlockState.decode('{"v":2,"blocks":{"a":{}}}'), isEmpty);
    expect(UiBlockState.decode('broken'), isEmpty);
    expect(
      UiBlockState.validate(fixtureBlock('form'), {
        'fields': {'people': 3, 'name': true, 'days': double.nan},
      })['fields'],
      {'people': 3},
    );
    expect(
      UiBlockState.validate(fixtureBlock('calc'), {
        'text': {'people': '99'},
      })['text'],
      isEmpty,
    );
    expect(
      UiBlockState.validate(fixtureBlock('calc'), {
        'inputs': {'people': 9, 'unknown': 2},
      })['inputs'],
      isEmpty,
    );
    expect(
      UiBlockState.validate(fixtureBlock('calc'), {
        'inputs': {'people': '2'},
      })['inputs'],
      isEmpty,
    );
    expect(
      UiBlockState.validate(fixtureBlock('steps'), {
        'checked': [0, 0, 1, -1, 2, '0'],
      })['checked'],
      [0, 1],
    );
    final fields = UiBlockState.validate(fixtureBlock('form'), {
      'fields': {
        'name': 'Unfinished',
        'people': '-',
        'route': 'Unknown',
        'return': 'true',
        'days': 99,
        'foreign': 'secret',
      },
    })['fields'];
    expect(fields, {'name': 'Unfinished', 'people': '-'});
    expect(
      UiBlockState.validate(fixtureBlock('form'), {
        'fields': {'people': '9'},
      })['fields'],
      isEmpty,
    );
  });

  test(
    'UTF8 cap evicts oldest edits and clearing removes the column value',
    () {
      String? saved;
      for (var i = 0; i < 40; i++) {
        saved = UiBlockState.merge(saved, '$i', {
          'fields': {'x': '🙂' * 400},
        });
        expect(
          utf8.encode(saved!).length,
          lessThanOrEqualTo(UiBlockState.maxBytes),
        );
      }
      final blocks = UiBlockState.decode(saved);
      expect(blocks.containsKey('0'), isFalse);
      expect(blocks.containsKey('39'), isTrue);
      expect(
        UiBlockState.merge(null, 'a', {
          'fields': {'x': 'x' * 40000},
        }),
        isNull,
      );
      expect(
        UiBlockState.merge(
          UiBlockState.merge(null, 'a', {
            'checked': [0],
          }),
          'a',
          null,
        ),
        isNull,
      );
    },
  );

  test(
    'column-only merges neither revise nor queue; deleted rows cannot regain drafts',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        syncId: 'saved-row',
      );
      final repo = MessageRepositoryImpl(db, SyncQueueManager(db));
      final before = message.toJson()..remove('uiBlockState');
      await Future.wait([
        repo.updateUiBlockState(message.id, 'a', {
          'checked': [0],
        }),
        repo.updateUiBlockState(message.id, 'b', {
          'fields': {'x': '-'},
        }),
      ]);
      final after = (await repo.getMessage(message.id))!;
      expect(after.toJson()..remove('uiBlockState'), before);
      expect(UiBlockState.decode(after.uiBlockState).keys, ['a', 'b']);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      await repo.deleteMessage(message.id);
      expect(
        (await (db.select(
          db.messages,
        )..where((t) => t.id.equals(message.id))).getSingle()).uiBlockState,
        isNull,
      );
      await repo.updateUiBlockState(message.id, 'a', {
        'checked': [1],
      });
      expect(
        (await (db.select(
          db.messages,
        )..where((t) => t.id.equals(message.id))).getSingle()).uiBlockState,
        isNull,
      );
    },
  );

  test(
    'writer drops pending account work and orders save, clear and reload',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conv = await insertTestConversation(db);
      final msg = await insertTestMessage(db, conversationId: conv.id);
      final repo = MessageRepositoryImpl(db);
      var current = true;
      final writer = UiBlockStateWriter(
        repo,
        isCurrent: () => current,
        admit: (action) => action(),
      );
      addTearDown(writer.dispose);
      writer.save(msg.id, 'a', {
        'checked': [0],
      });
      current = false;
      await writer.flush();
      expect((await repo.getMessage(msg.id))!.uiBlockState, isNull);
      current = true;
      writer.save(msg.id, 'a', {
        'checked': [1],
      });
      expect(
        UiBlockState.decode((await writer.load(msg.id))!.uiBlockState)['a'],
        {
          'checked': [1],
        },
      );
      writer.save(msg.id, 'a', null);
      expect((await writer.load(msg.id))!.uiBlockState, isNull);
      writer.save(msg.id, 'a', {
        'checked': [0],
      });
      writer.dispose();
      await writer.flush();
      expect((await repo.getMessage(msg.id))!.uiBlockState, isNull);
    },
  );

  test(
    'writer orders an in-flight edit before a successful-send clear',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conv = await insertTestConversation(db);
      final msg = await insertTestMessage(db, conversationId: conv.id);
      final entered = Completer<void>();
      final release = Completer<void>();
      var writes = 0;
      final writer = UiBlockStateWriter(
        MessageRepositoryImpl(db),
        isCurrent: () => true,
        admit: (action) async {
          if (++writes == 1) {
            entered.complete();
            await release.future;
          }
          await action();
        },
      );
      addTearDown(writer.dispose);
      writer.save(msg.id, 'a', {
        'fields': {'name': 'Draft'},
      });
      final first = writer.flush();
      await entered.future;
      writer.save(msg.id, 'a', null);
      final second = writer.flush();
      expect(writes, 1);
      release.complete();
      await Future.wait([first, second]);
      expect(writes, 2);
      expect(
        (await MessageRepositoryImpl(db).getMessage(msg.id))!.uiBlockState,
        isNull,
      );
    },
  );

  test(
    'write already waiting for admission rechecks the account before SQL',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conv = await insertTestConversation(db);
      final msg = await insertTestMessage(db, conversationId: conv.id);
      final entered = Completer<void>();
      final release = Completer<void>();
      var current = true;
      final writer = UiBlockStateWriter(
        MessageRepositoryImpl(db),
        isCurrent: () => current,
        admit: (action) async {
          entered.complete();
          await release.future;
          await action();
        },
      );
      addTearDown(writer.dispose);
      writer.save(msg.id, 'a', {
        'checked': [0],
      });
      final saving = writer.flush();
      await entered.future;
      current = false;
      release.complete();
      await saving;
      expect(
        (await MessageRepositoryImpl(db).getMessage(msg.id))!.uiBlockState,
        isNull,
      );
    },
  );

  test('model history excludes private drafts', () async {
    const identity = LocalDataIdentity.guest();
    final msg = buildTestMessage(
      content: 'Visible',
    ).copyWith(uiBlockState: const Value('PRIVATE-DRAFT'));
    final history = await ChatMessageHistoryBuilder(
      loadAttachments: (_) async => [],
      currentIdentity: () => identity,
      isPartitionReady: () => true,
    ).build(messages: [msg], model: testModelGpt4o, expectedIdentity: identity);
    expect(
      jsonEncode(history.map((m) => m.toJson()).toList()),
      isNot(contains('PRIVATE-DRAFT')),
    );
  });

  test(
    'v63 upgrade adds null column; database snapshot retains saved drafts',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'ui-block-state-migration-',
      );
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/old.sqlite');
      final before = AppDatabase.forTesting(NativeDatabase(file));
      final conv = await insertTestConversation(before);
      final msg = await insertTestMessage(before, conversationId: conv.id);
      await before.customStatement(
        'ALTER TABLE messages DROP COLUMN ui_block_state',
      );
      await before.customStatement('PRAGMA user_version = 63');
      await before.close();
      final after = AppDatabase.forTesting(NativeDatabase(file));
      try {
        expect(
          (await after.select(after.messages).get()).single.uiBlockState,
          isNull,
        );
        expect(
          (await after.customSelect('PRAGMA user_version').getSingle())
              .read<int>('user_version'),
          after.schemaVersion,
        );
        await MessageRepositoryImpl(after).updateUiBlockState(msg.id, 'a', {
          'fields': {'name': 'restored'},
        });
        await after.createConsistentSnapshot(
          File('${root.path}/snapshot.sqlite'),
        );
        final restored = AppDatabase.forTesting(
          NativeDatabase(File('${root.path}/snapshot.sqlite')),
        );
        try {
          expect(
            (await restored.select(restored.messages).get())
                .single
                .uiBlockState,
            contains('restored'),
          );
        } finally {
          await restored.close();
        }
      } finally {
        await after.close();
      }
    },
  );
}
