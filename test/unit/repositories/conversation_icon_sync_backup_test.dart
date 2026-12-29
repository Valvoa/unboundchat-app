// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/conversation_icon_choice.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/test_database.dart';

void main() {
  test(
    'encrypted sync carries manual ownership and the automatic fallback',
    () async {
      final storage = MockSecureStorageService();
      when(() => storage.write(any(), any())).thenAnswer((_) async {});
      when(() => storage.delete(any())).thenAnswer((_) async {});
      when(() => storage.read(any())).thenAnswer((_) async => null);
      final provider =
          NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
            () => SyncEncryptionService(secureStorage: storage),
          );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final encryption = container.read(provider.notifier);
      await encryption.initializeWithPassphrase(
        'icon-test',
        encryption.generateSalt(),
      );
      final db = createTestDatabase();
      final secondDb = createTestDatabase();
      addTearDown(db.close);
      addTearDown(secondDb.close);
      final repo = ConversationRepositoryImpl(db);
      final chat = await repo.createConversation(title: 'Sync me');
      await repo.updateTitleAndEmoji(chat.id, chat.title, 'phosphor:code@cyan');
      await repo.updateIcon(chat.id, 'phosphor:heart@cyan');
      final stored = (await repo.getConversation(chat.id))!;
      final encrypted = await encryption.encryptConversation(stored);
      final pulled = await encryption.decryptConversation(encrypted);
      expect(pulled['emoji'], stored.emoji);
      final secondChat = await secondDb
          .into(secondDb.conversations)
          .insertReturning(
            ConversationsCompanion.insert(
              title: pulled['title'] as String,
              emoji: Value(pulled['emoji'] as String?),
            ),
          );
      final secondRepo = ConversationRepositoryImpl(secondDb);
      await secondRepo.updateTitleAndEmoji(
        secondChat.id,
        'Late AI',
        'phosphor:flask@green',
      );
      expect(
        ConversationIconChoice.displayIcon(
          (await secondRepo.getConversation(secondChat.id))!.emoji,
        ),
        'phosphor:heart@cyan',
      );
      await secondRepo.updateIcon(secondChat.id, null);
      expect(
        (await secondRepo.getConversation(secondChat.id))!.emoji,
        'phosphor:flask@green',
      );
    },
  );

  test('database backup copy retains icon ownership after reopening', () async {
    // Backups capture a SQLite database copy, rather than parsing icon strings.
    final directory = await Directory('build').createTemp('icon-backup-');
    addTearDown(() => directory.delete(recursive: true));
    final db = createTestDatabase();
    addTearDown(db.close);
    final repo = ConversationRepositoryImpl(db);
    final chat = await repo.createConversation(title: 'Backup me');
    await repo.updateTitleAndEmoji(chat.id, chat.title, '💼');
    await repo.updateIcon(chat.id, 'phosphor:heart@rose');
    final path = '${directory.path}/snapshot.sqlite';
    await db.customStatement("VACUUM INTO '$path'");
    final restoredDb = AppDatabase.forTesting(NativeDatabase(File(path)));
    addTearDown(restoredDb.close);
    final restoredRepo = ConversationRepositoryImpl(restoredDb);
    final restored = (await restoredRepo.getConversation(chat.id))!;
    expect(ConversationIconChoice.isManual(restored.emoji), isTrue);
    expect(
      ConversationIconChoice.displayIcon(restored.emoji),
      'phosphor:heart@rose',
    );
    await restoredRepo.updateIcon(chat.id, null);
    expect((await restoredRepo.getConversation(chat.id))!.emoji, '💼');
  });
}
