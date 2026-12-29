// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_previews.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';

void main() {
  late AppDatabase db;
  late ProviderContainer container;
  late List<String> logs;
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        databaseProvider.overrideWithValue(db),
        appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
      ],
    );
  });
  tearDown(() async {
    container.dispose();
    await db.close();
    AppLogger.instance.clearSessionSink();
    expect(logs.join(), isNot(contains('private-')));
  });
  Future<int> insert(String? settings, {bool deleted = false}) => db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          title: 'private-title',
          kind: const Value(ConversationKind.hermesRelay),
          agentSettings: Value(settings),
          isDeleted: Value(deleted),
        ),
      );
  String settings(String platform, {bool readOnly = true}) => jsonEncode({
    'historyImport': {'readOnly': readOnly, 'importedFrom': platform},
  });
  test(
    'shared preview query includes empty imports and filters live/deleted chats',
    () async {
      final telegram = await insert(settings('telegram'));
      final terminal = await insert(settings('cli'));
      await insert(settings('discord', readOnly: false));
      await insert(settings('slack'), deleted: true);
      await insert(null);
      container.listen(hermesConversationPreviewsProvider, (_, _) {});
      final data = await container.read(
        hermesConversationPreviewsProvider.future,
      );
      expect(data[telegram], isNull);
      expect(data, isA<HermesConversationPreviews>());
      expect((data as HermesConversationPreviews).importedSources, {
        telegram: 'telegram',
        terminal: 'cli',
      });
      expect(container.read(hermesConversationImportedSourcesProvider).value, {
        telegram: 'telegram',
        terminal: 'cli',
      });
    },
  );
  test('saved provenance changes update the same shared projection', () async {
    final id = await insert(null);
    container.listen(hermesConversationPreviewsProvider, (_, _) {});
    await container.read(hermesConversationPreviewsProvider.future);
    final changed = Completer<void>();
    container.listen(hermesConversationImportedSourcesProvider, (_, next) {
      if (next.value?[id] == 'telegram' && !changed.isCompleted) {
        changed.complete();
      }
    });
    await (db.update(db.conversations)..where((t) => t.id.equals(id))).write(
      ConversationsCompanion(agentSettings: Value(settings('telegram'))),
    );
    await changed.future;
  });
  test('query failure is logged once and remains an error', () async {
    await db.customStatement('DROP TABLE conversations');
    container.listen(hermesConversationPreviewsProvider, (_, _) {});
    await expectLater(
      container.read(hermesConversationPreviewsProvider.future),
      throwsA(isA<Exception>()),
    );
    expect(
      logs.where((l) => l.contains('operation=list_provenance ')),
      hasLength(1),
    );
    expect(logs.join(), contains('errorCode=async_read_failed'));
  });
  test(
    'malformed provenance logs once per list, retains other rows and never logs content',
    () async {
      await insert('private-invalid-json');
      await insert(
        jsonEncode({
          'historyImport': {'readOnly': true, 'importedFrom': 42},
        }),
      );
      final good = await insert(settings('telegram'));
      container.listen(hermesConversationPreviewsProvider, (_, _) {});
      final first = await container.read(
        hermesConversationPreviewsProvider.future,
      );
      expect((first as HermesConversationPreviews).importedSources, {
        good: 'telegram',
      });
      expect(
        logs.where((l) => l.contains('operation=list_provenance ')),
        hasLength(1),
      );
      expect(logs.join(), contains('event=api.history_import.failed'));
      expect(logs.join(), contains('errorRuntimeType='));
      expect(logs.join(), contains('errorCode=async_read_failed'));
    },
  );
}
