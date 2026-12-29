// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/presentation/providers/picker_agent_prefs.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_picker_agents.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'model_picker_fixtures.dart';

class _Catalog extends ModelsNotifier {
  _Catalog(this.initial);
  final ModelsState initial;
  @override
  ModelsState build() {
    super.build();
    return initial;
  }

  @override
  Future<void> fetchModels({
    bool forceRefresh = false,
    bool isAppStart = false,
  }) async {}
}

void main() {
  for (final state in [
    const ModelsState(isLoading: true),
    const ModelsState(
      error: 'failed',
      failure: ModelCatalogFailure.providerErrors,
    ),
    const ModelsState(
      error: 'missing',
      failure: ModelCatalogFailure.missingApiKey,
    ),
  ]) {
    for (final favorites in [false, true]) {
      testWidgets(
        'agents survive catalog ${state.failure ?? 'loading'} favorites=$favorites',
        (tester) async {
          await initTestPreferences();
          final setup = createTestOverrides(models: []);
          addTearDown(setup.db.close);
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...setup.overrides.where(
                  (o) => o.origin != modelsNotifierProvider,
                ),
                modelsNotifierProvider.overrideWith(() => _Catalog(state)),
                chatEngineCatalogProvider.overrideWith(
                  (_) => Stream.value(pickerAgents),
                ),
                pickerFavoriteAgentsProvider.overrideWith(_Favorites.new),
              ],
              child: const ModelSelectionScreen(includeAgents: true),
            ),
          );
          await tester.pump(const Duration(seconds: 1));
          await tester.pump();
          if (favorites) {
            await tester.tap(find.text('Favorites').first);
            await tester.pump();
          }
          expect(find.byType(ModelPickerAgentRow), findsWidgets);
          final rows = tester
              .widgetList<ModelPickerAgentRow>(find.byType(ModelPickerAgentRow))
              .toList();
          expect(
            rows.any((r) => r.agent.engine.gatewayId == 'home' && r.enabled),
            isTrue,
          );
          if (!favorites) {
            expect(
              rows
                  .singleWhere((r) => r.agent.engine.gatewayId == 'garden')
                  .enabled,
              isFalse,
            );
          }
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
}

class _Favorites extends PickerFavoriteAgents {
  @override
  Set<String> build() => {'home'};
}
