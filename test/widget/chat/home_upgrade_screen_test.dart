// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/upgraded_conversation_database.dart';

void main() {
  testWidgets('upgraded Home shows the saved unified list', (tester) async {
    SharedPreferences.setMockInitialValues({'onboarding_completed': true});
    final db = (await tester.runAsync(createUpgradedConversationDatabase))!;
    addTearDown(db.close);
    final setup = createTestOverrides();
    addTearDown(setup.db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          for (final override in setup.overrides)
            if (override.origin != databaseProvider) override,
          databaseProvider.overrideWithValue(db),
          hermesRelaySessionProvider.overrideWith((_) async => null),
        ],
        child: const ConversationsListScreen(),
      ),
    );
    final scope = ProviderScope.containerOf(
      tester.element(find.byType(ConversationsListScreen)),
    );
    scope
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('upgrade-owner'));
    Future<void> settleDatabase() async {
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await settleDatabase();
    expect(
      scope.read(conversationListPortProvider),
      isA<BoundConversationListPort>(),
    );
    expect(find.text('Error loading conversations'), findsNothing);
    expect(
      scope.read(visibleConversationListViewProvider).requireValue,
      hasLength(33),
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
    await tester.runAsync(db.close);
    await tester.pump(const Duration(milliseconds: 1));
  });
}
