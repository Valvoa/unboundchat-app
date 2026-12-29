// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final beforeCall in [false, true]) {
    test(
      'loaded settings resolver refuses a retired owner, beforeCall=$beforeCall',
      () async {
        SharedPreferences.setMockInitialValues({});
        final database = createTestDatabase();
        addTearDown(database.close);
        final container = ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(database)],
        );
        var disposed = false;
        addTearDown(() {
          if (!disposed) container.dispose();
        });
        final notifier = container.read(agentChatSettingsProvider.notifier);
        await notifier.waitForLoad();
        expect(notifier.isResolved, isTrue);
        final resolver = container.read(agentChatSettingsResolverProvider);
        if (beforeCall) {
          container.dispose();
          disposed = true;
        }
        final pending = resolver.resolve(null);
        if (!beforeCall) {
          container.dispose();
          disposed = true;
        }
        await expectLater(
          pending,
          throwsA(isA<AgentChatSettingsUnavailableException>()),
        );
      },
    );
  }
}
