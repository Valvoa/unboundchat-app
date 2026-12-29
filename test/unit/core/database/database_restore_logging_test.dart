// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _TestPathProvider extends PathProviderPlatform {
  _TestPathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

Future<void> _createDatabase(File file) async {
  await file.parent.create(recursive: true);
  final database = AppDatabase.forTesting(NativeDatabase(file));
  await database.customSelect('SELECT 1').get();
  await database.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late PathProviderPlatform previousPathProvider;

  setUp(() async {
    root = await Directory.systemTemp.createTemp(
      'unbound-restore-logging-test-',
    );
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPathProvider(root.path);
    AppDirectories.clearCache();
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previousPathProvider;
    if (await root.exists()) {
      await root.delete(recursive: true);
    }
  });

  test(
    'restore shape failure logs root cause without changing user message',
    () async {
      final liveFile = await AppDatabase.getDatabaseFile();
      await _createDatabase(liveFile);
      final liveDatabase = AppDatabase.forTesting(NativeDatabase(liveFile));
      addTearDown(liveDatabase.close);

      final candidate = File(p.join(root.path, 'incomplete.sqlite'));
      await _createDatabase(candidate);
      final incompleteDatabase = AppDatabase.forTesting(
        NativeDatabase(candidate, enableMigrations: false),
      );
      await incompleteDatabase.customStatement(
        'ALTER TABLE conversations DROP COLUMN emoji',
      );
      await incompleteDatabase.close();

      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);

      await expectLater(
        liveDatabase.closeAndReplace(candidate),
        throwsA(
          isA<DatabaseRestoreException>().having(
            (error) => error.message,
            'message',
            equals('The backup database could not be upgraded safely'),
          ),
        ),
      );

      expect(
        logLines,
        contains(
          allOf(
            contains('event=storage.restore_candidate_validation.failed'),
            contains('check=table_shape_mismatch'),
            contains('expectedVersion=${AppDatabase.currentSchemaVersion}'),
            contains('actualVersion=${AppDatabase.currentSchemaVersion}'),
            contains('tableName=conversations'),
          ),
        ),
      );
    },
  );
}
