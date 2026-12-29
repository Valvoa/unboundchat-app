// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/e2e/data/history_import_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_history_import_controller.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/hermes/hermes_history_import_diagnostics.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  late AppDatabase db;
  late List<String> logs;
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    await db.close();
  });
  test(
    'observing the settings progress reads local data without starting runtime',
    () async {
      var network = 0;
      final repo = DriftHermesMessengerRepository(
        db,
        historyDiagnostics: recordHermesHistoryDiagnostic,
      );
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          databaseProvider.overrideWithValue(db),
          hermesE2eRepositoryProvider.overrideWithValue(repo),
          hermesHistoryImportProvider.overrideWith((ref) async {
            network++;
            throw StateError('private-network');
          }),
        ],
      );
      addTearDown(container.dispose);
      final provider = hermesHistoryImportControllerProvider('gateway');
      container.listen(provider, (_, _) {});
      await container.pump();
      expect(network, 0);
      await container.read(provider.notifier).open();
      expect(network, 1);
      expect(logs.join(), contains('operation=list'));
      expect(logs.join(), contains('errorCode=async_read_failed'));
      expect(logs.join(), isNot(contains('private-network')));
    },
  );
  for (final readOnly in [true, false]) {
    test('composer provenance requires readOnly=$readOnly', () async {
      final id = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'private-title',
              agentSettings: Value(
                jsonEncode({
                  'historyImport': {
                    'readOnly': readOnly,
                    'importedFrom': 'telegram',
                  },
                }),
              ),
            ),
          );
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      container.listen(hermesImportedSourceProvider(id), (_, _) {});
      expect(
        await container.read(hermesImportedSourceProvider(id).future),
        readOnly ? 'telegram' : null,
      );
    });
  }
  test(
    'bad provenance logs a safe error and reports it to the caller',
    () async {
      final id = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'private-title',
              agentSettings: const Value('private-invalid-json'),
            ),
          );
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      container.listen(hermesImportedSourceProvider(id), (_, _) {});
      await expectLater(
        container.read(hermesImportedSourceProvider(id).future),
        throwsFormatException,
      );
      expect(logs.join(), contains('operation=composer_source'));
      expect(logs.join(), contains('errorCode=async_read_failed'));
      expect(logs.join(), isNot(contains('private-invalid-json')));
      expect(logs.join(), isNot(contains('private-title')));
    },
  );
}
