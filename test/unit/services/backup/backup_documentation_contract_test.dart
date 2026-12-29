// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';

void main() {
  test(
    'backup encryption documentation matches the archive contract',
    () async {
      final documentation = await File(
        'docs/backup_encryption.md',
      ).readAsString();

      expect(BackupFileService.databaseFileName, 'database.sqlite');
      expect(documentation, contains('`database.sqlite`'));
      expect(documentation, isNot(contains('`database.db`')));
      expect(documentation, contains('separate archive entries under'));
      expect(documentation, contains('cannot distinguish those causes'));
    },
  );
}
