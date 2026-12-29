// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/presentation/screens/helper_models_screen.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/helpers/helper_model_settings.dart';

import '../../helpers/test_app.dart';

class _NeverCompletingHelperModelNotifier extends HelperModelNotifier {
  final Completer<void> _pending = Completer<void>();

  @override
  HelperModelSettings build() => const HelperModelSettings();

  @override
  Future<void> waitForLoad() => _pending.future;
}

class _NoopModelsNotifier extends ModelsNotifier {
  @override
  ModelsState build() {
    super.build();
    return const ModelsState();
  }

  @override
  Future<void> fetchModels({
    bool forceRefresh = false,
    bool isAppStart = false,
  }) async {}
}

void main() {
  setUp(initTestPreferences);

  testWidgets('a stalled settings load clears the spinner and warns', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          helperModelSettingsProvider.overrideWith(
            _NeverCompletingHelperModelNotifier.new,
          ),
          modelsNotifierProvider.overrideWith(_NoopModelsNotifier.new),
        ],
        child: const HelperModelsScreen(),
      ),
    );
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.pump(
      InteractionBudgets.storage + const Duration(milliseconds: 1),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text("Couldn't load this section"), findsOneWidget);
  });
}
