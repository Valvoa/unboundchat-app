// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'P122 legacy wrapper screens and local desktop routers stay deleted',
    () {
      const deletedPaths = [
        'lib/features/settings/presentation/screens/system_prompts_screen.dart',
        'lib/features/agent/presentation/screens/agent_recipes_screen.dart',
        'lib/features/agent/presentation/screens/agent_memories_screen.dart',
        'lib/features/chat/presentation/desktop/chat_main_pane.dart',
        'lib/features/chat/presentation/desktop/desktop_search_dialog.dart',
      ];
      for (final path in deletedPaths) {
        expect(File(path).existsSync(), isFalse, reason: '$path was restored');
      }

      const bannedIdentifiers = [
        'SystemPromptsScreen',
        'AgentRecipesScreen',
        'AgentMemoriesScreen',
        'DesktopSearchDialog',
        'ChatMainPane',
      ];
      final violations = <String>[];
      final dartFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'));
      for (final file in dartFiles) {
        final source = file.readAsStringSync();
        for (final identifier in bannedIdentifiers) {
          if (source.contains(identifier)) {
            violations.add('${file.path}: $identifier');
          }
        }
      }
      expect(violations, isEmpty, reason: violations.join('\n'));
    },
  );

  test('P122 router and notification ownership remains explicit', () {
    final router = File(
      'lib/core/navigation/app_router.dart',
    ).readAsStringSync();
    final notificationService = File(
      'lib/services/agent/agent_run_notification_service.dart',
    ).readAsStringSync();
    final tapRouter = File('lib/home_shell_gate.dart').readAsStringSync();

    expect(router, contains('HomeShellGate('));
    expect(router, contains('AdaptiveWorkspaceShell('));
    expect(notificationService, contains('WindowsInitializationSettings'));
    expect(notificationService, contains('macOS:'));
    expect(notificationService, contains('WindowStateService.isFocused'));
    expect(tapRouter, contains('.runAndRestore('));
    expect(
      tapRouter,
      contains(RegExp(r'systemTrayServiceProvider\)\s*\.showWindow\(\)')),
    );
  });
}
