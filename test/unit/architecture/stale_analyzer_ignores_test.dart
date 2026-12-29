// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('stale analyzer ignores stay removed', () {
    const filesWithoutIgnores = <String, String>{
      'lib/core/database/migrations/migration_v35.dart':
          '// ignore: experimental_member_use',
      'lib/features/chat/presentation/controllers/chat_sender.dart':
          '// ignore_for_file: use_build_context_synchronously',
      'lib/features/chat/presentation/widgets/chat_input/composer_pills.dart':
          '// ignore: unused_element_parameter',
      'lib/features/settings/presentation/widgets/sections/danger_zone_section.dart':
          '// ignore_for_file: use_build_context_synchronously',
      'lib/services/backup/cloud_providers/google_drive_provider.dart':
          '// ignore_for_file: depend_on_referenced_packages',
    };

    for (final entry in filesWithoutIgnores.entries) {
      expect(
        File(entry.key).readAsStringSync(),
        isNot(contains(entry.value)),
        reason: '${entry.key} still has an unused analyzer ignore',
      );
    }

    final turnLoop = File(
      'lib/services/agent/orchestrator/turn_loop.dart',
    ).readAsStringSync();
    expect(
      turnLoop,
      isNot(
        contains(
          '// ignore: library_private_types_in_public_api\n'
          '  Future<void> recordTurnUsage',
        ),
      ),
      reason: 'recordTurnUsage no longer needs a private-type ignore',
    );
  });
}
