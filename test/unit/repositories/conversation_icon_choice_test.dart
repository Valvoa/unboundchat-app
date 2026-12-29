// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/conversation_icon_choice.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_icon.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late ConversationRepositoryImpl repo;

  setUp(() {
    db = createTestDatabase();
    repo = ConversationRepositoryImpl(db, SyncQueueManager(db));
  });
  tearDown(() => db.close());

  for (final pickFirst in [true, false]) {
    test('pick and AI result arrive together, pickFirst=$pickFirst', () async {
      final chat = await repo.createConversation(title: 'New chat');
      await Future.wait([
        if (pickFirst) repo.updateIcon(chat.id, 'phosphor:heart@cyan'),
        repo.updateTitleAndEmoji(chat.id, 'Coding', 'phosphor:code@cyan'),
        if (!pickFirst) repo.updateIcon(chat.id, 'phosphor:heart@cyan'),
      ]);
      final saved = (await repo.getConversation(chat.id))!;
      expect(saved.title, 'Coding');
      expect(
        ConversationIconChoice.displayIcon(saved.emoji),
        'phosphor:heart@cyan',
      );
      expect(
        ConversationIconChoice.automaticIcon(saved.emoji),
        'phosphor:code@cyan',
      );
      expect(saved.localRevision, chat.localRevision + 2);
    });
  }

  test('shipped parser still reads every manual glyph', () {
    for (final name in phosphorIconNames()) {
      for (final hue in HueToken.values) {
        for (final fallback in [null, '💼', 'phosphor:code@cyan']) {
          final raw = ConversationIconChoice.chooseManual(
            ConversationIconSpec.encode(name, hue),
            fallback,
          );
          final legacySpec = raw.substring('phosphor:'.length);
          final at = legacySpec.indexOf('@');
          final legacyName = at >= 0 ? legacySpec.substring(0, at) : legacySpec;
          expect(legacyName, name);
          expect(phosphorIconByName(legacyName), phosphorIconByName(name));
          expect(HueToken.parse(legacySpec.substring(at + 1)), HueToken.navy);
        }
      }
    }
  });

  test('icon changes keep the chat in its place in Recent', () async {
    final old = await repo.createConversation(title: 'Old chat');
    final recent = await repo.createConversation(title: 'Recent chat');
    final oldDate = DateTime(2020);
    await (db.update(db.conversations)..where((row) => row.id.equals(old.id)))
        .write(ConversationsCompanion(updatedAt: Value(oldDate)));
    await repo.updateIcon(old.id, 'phosphor:heart@rose');
    expect((await repo.getConversation(old.id))!.updatedAt, oldDate);
    expect((await repo.getAllConversations()).map((row) => row.id), [
      recent.id,
      old.id,
    ]);
    await repo.updateIcon(old.id, null);
    expect((await repo.getConversation(old.id))!.updatedAt, oldDate);
  });

  for (final icon in [null, 'phosphor:heart@rose']) {
    test('unchanged choice skips the save, icon=$icon', () async {
      final chat = await repo.createConversation(title: 'Chat');
      await repo.updateIcon(chat.id, icon);
      await (db.update(db.conversations)
            ..where((row) => row.id.equals(chat.id)))
          .write(const ConversationsCompanion(pendingSync: Value(false)));
      await db.delete(db.syncQueue).go();
      final before = (await repo.getConversation(chat.id))!;
      await repo.updateIcon(chat.id, icon);
      expect((await repo.getConversation(chat.id))!.toJson(), before.toJson());
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });
  }

  test('a removed conversation cannot report a successful icon save', () async {
    await expectLater(
      repo.updateIcon(9999, 'phosphor:heart@rose'),
      throwsStateError,
    );
  });

  test(
    'late AI title keeps the manual glyph and updates the fallback',
    () async {
      final chat = await repo.createConversation(title: 'New chat');
      await repo.updateTitleAndEmoji(chat.id, 'Coding', 'phosphor:code@cyan');
      await repo.updateIcon(chat.id, 'phosphor:heart@cyan');
      await repo.updateTitleAndEmoji(
        chat.id,
        'Research',
        'phosphor:flask@green',
      );

      final saved = (await repo.getConversation(chat.id))!;
      expect(saved.title, 'Research');
      expect(
        ConversationIconChoice.displayIcon(saved.emoji),
        'phosphor:heart@cyan',
      );
      expect(ConversationIconSpec.fromRaw(saved.emoji).hue, HueToken.cyan);
      expect(
        ConversationIconSpec.fromRaw(saved.emoji).icon,
        phosphorIconByName('heart'),
      );
      expect(saved.pendingSync, isTrue);
      expect(saved.localRevision, chat.localRevision + 3);
      expect(await db.select(db.syncQueue).get(), hasLength(1));

      await repo.updateIcon(chat.id, null);
      expect(
        (await repo.getConversation(chat.id))!.emoji,
        'phosphor:flask@green',
      );
      await repo.updateTitleAndEmoji(
        chat.id,
        'Travel',
        'phosphor:compass@amber',
      );
      expect(
        (await repo.getConversation(chat.id))!.emoji,
        'phosphor:compass@amber',
      );
    },
  );

  test('manual pick survives fallback naming with no generated icon', () async {
    final chat = await repo.createConversation(title: 'New chat');
    await repo.updateIcon(chat.id, 'phosphor:code@navy');
    await repo.updateTitleAndEmoji(chat.id, 'Fallback title', null);
    expect(
      ConversationIconChoice.displayIcon(
        (await repo.getConversation(chat.id))!.emoji,
      ),
      'phosphor:code@navy',
    );
    await repo.updateIcon(chat.id, null);
    expect((await repo.getConversation(chat.id))!.emoji, isNull);
  });

  test('title without an icon retains the last automatic choice', () async {
    final chat = await repo.createConversation(title: 'New chat');
    await repo.updateTitleAndEmoji(chat.id, 'Coding', 'phosphor:code@cyan');
    await repo.updateIcon(chat.id, 'phosphor:heart@rose');
    await repo.updateTitleAndEmoji(chat.id, 'Title only', null);
    await repo.updateIcon(chat.id, null);
    expect((await repo.getConversation(chat.id))!.emoji, 'phosphor:code@cyan');
  });

  test(
    'repeat picks retain the automatic emoji and row JSON roundtrips',
    () async {
      final chat = await repo.createConversation(title: 'Legacy');
      await repo.updateTitleAndEmoji(chat.id, 'Legacy', '💼');
      await repo.updateIcon(chat.id, 'phosphor:heart@rose');
      await repo.updateIcon(chat.id, 'phosphor:code@cyan');
      final stored = (await repo.getConversation(chat.id))!;
      final restored = Conversation.fromJson(stored.toJson());
      expect(restored.emoji, stored.emoji);
      expect(ConversationIconChoice.automaticIcon(restored.emoji), '💼');
      await repo.updateIcon(chat.id, null);
      expect((await repo.getConversation(chat.id))!.emoji, '💼');
    },
  );

  test('a choice received on a second device also blocks AI updates', () async {
    final chat = await repo.createConversation(title: 'Synced');
    final remote = ConversationIconChoice.chooseManual(
      'phosphor:heart@rose',
      'phosphor:code@cyan',
    );
    await (db.update(db.conversations)..where((row) => row.id.equals(chat.id)))
        .write(ConversationsCompanion(emoji: Value(remote)));
    await repo.updateTitleAndEmoji(chat.id, 'Late AI', 'phosphor:flask@green');
    expect(
      ConversationIconChoice.displayIcon(
        (await repo.getConversation(chat.id))!.emoji,
      ),
      'phosphor:heart@rose',
    );
  });
}
