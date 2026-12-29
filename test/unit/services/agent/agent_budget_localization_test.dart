// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';

import '../../../helpers/test_database.dart';
import '../../../helpers/test_models.dart';

final _localizedOrchestratorProvider =
    Provider.family<AgentOrchestratorService, AgentRunRepository>((ref, repo) {
      return AgentOrchestratorService(
        runRepository: repo,
        budgetAdmissionReader: ({required model, required identity}) async =>
            null,
        ref: ref,
      );
    });

class _ExceededBudgetNotifier extends BudgetNotifier {
  static final warning = BudgetLimitsWarning(
    periods: const [
      BudgetPeriodWarning(
        period: BudgetPeriod.daily,
        spent: 2,
        limit: 1,
        percent: 200,
        level: BudgetWarningLevel.exceeded,
      ),
    ],
    source: BudgetSource.openRouter,
  );

  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  BudgetWarning? getBudgetWarning() => warning;
}

void main() {
  test('v2 paid admission throws the localized budget warning', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [
        budgetProvider.overrideWith(_ExceededBudgetNotifier.new),
        appLocalizationsProvider.overrideWithValue(
          lookupAppLocalizations(const Locale('en')),
        ),
      ],
    );
    addTearDown(container.dispose);
    final service = container.read(
      _localizedOrchestratorProvider(AgentRunRepository(db)),
    );
    final token = AgentRunCancellationToken(
      runId: 1,
      syncId: 'run-1',
      localDataIdentity: LocalDataIdentity.authenticated('account-a'),
    );
    addTearDown(token.dispose);

    await expectLater(
      service.runtimeV2AdmitPaidCall(model: testModelGpt4o, token: token),
      throwsA(
        isA<BudgetExceededException>().having(
          (error) => error.message,
          'message',
          'Daily: \$2.00 of \$1.00 — limit exceeded\n'
              'Figures from OpenRouter',
        ),
      ),
    );
  });
}
