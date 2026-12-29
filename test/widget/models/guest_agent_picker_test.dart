// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_picker_agents.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import '../../helpers/test_app.dart';

void main() {
  for (final authenticated in [false, true]) {
    for (final paired in [false, true]) {
      testWidgets('catalog Guest=${!authenticated} paired=$paired', (
        tester,
      ) async {
        await initTestPreferences();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              localDataIdentityProvider.overrideWith(
                () => _Identity(
                  authenticated
                      ? LocalDataIdentity.authenticated('legacy')
                      : const LocalDataIdentity.guest(),
                ),
              ),
              localDataPartitionAccessProvider.overrideWith(_Ready.new),
              e2eUsableGatewayIdsProvider.overrideWithValue(
                paired ? {'agent'} : {},
              ),
              cachedAgentProfilesProvider.overrideWithValue({}),
              hermesConversationThreadsNegotiatedProvider.overrideWithValue(
                true,
              ),
              availableConversationEnginesProvider.overrideWith(
                (_) => Stream.value([
                  if (paired || authenticated)
                    // A paired agent is encrypted; an unpaired signed-in one
                    // is a Simple-mode (legacy) agent.
                    AvailableConversationEngine(
                      engine: const HermesEngine(gatewayId: 'agent'),
                      label: 'My agent',
                      available: true,
                      usesE2e: paired,
                    ),
                ]),
              ),
            ],
            child: Scaffold(
              body: ModelPickerAgents(searchQuery: '', onSelected: (_) {}),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(ModelPickerAgents)),
        );
        expect(
          scope.read(boundChatEngineCatalogProvider).requireValue.state,
          ChatEngineCatalogState.ready,
        );
        expect(find.text('Signed out'), findsNothing);
        if (paired || authenticated) {
          expect(
            tester
                .widget<Interactive>(
                  find.byKey(const ValueKey('engine-agent-agent')),
                )
                .enabled,
            isTrue,
          );
        }
        expect(
          find.text('My agent'),
          paired || authenticated ? findsOneWidget : findsNothing,
        );
        expect(
          find.text('Connect a server'),
          paired || authenticated ? findsNothing : findsOneWidget,
        );
        // The load provider is overridden here. Presentation must not invent
        // another load lifecycle for this already-projected catalog.
        expect(
          logs.where(
            (line) => line.contains('event=model.engine_catalog_load.'),
          ),
          isEmpty,
        );
        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.identity);
  final LocalDataIdentity identity;
  @override
  LocalDataIdentity build() => identity;
}

class _Ready extends LocalDataPartitionAccessNotifier {
  @override
  LocalDataPartitionAccess build() => LocalDataPartitionAccess.ready;
}
