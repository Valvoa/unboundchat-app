// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';

import '../../../../../helpers/fake_agent_runtime_facade.dart';
import '../../../../../helpers/test_app.dart';
import '../../../../../helpers/test_data_builders.dart';
import '../../../../../helpers/test_models.dart';
import '../../../../../helpers/test_provider_overrides.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('continuing a historical hub run starts through runtime v2', () async {
    await initTestPreferences();
    final setup = createTestOverrides(models: [testModelGpt4o]);
    final facade = FakeAgentRuntimeFacade();
    final container = ProviderContainer(
      overrides: [
        ...setup.overrides,
        selectedModelProvider.overrideWithValue(testModelGpt4o),
        agentRuntimeFacadeProvider.overrideWithValue(facade),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await facade.dispose();
      await setup.db.close();
    });

    final runs = container.read(agentRunRepositoryProvider);
    final run = await runs.createRun(
      query: 'Original task',
      title: 'Historical run',
      runType: 'research',
    );
    await runs.updateRun(
      id: run.id,
      status: AgentRunStatus.completed,
      resultMarkdown: 'Prior result',
    );

    final result = await container
        .read(agentRunLifecycleActionsProvider)
        .continueAsNewRun(
          parentRun: await runs.getRun(run.id),
          userQuery: 'Continue the task',
        );

    expect(result.started, isTrue);
    expect(facade.sends, hasLength(1));
    expect(facade.sends.single.isNewConversation, isTrue);
    expect(facade.sends.single.text, contains('Original task'));
    expect(facade.sends.single.text, contains('Prior result'));
    expect(facade.sends.single.text, contains('Continue the task'));
  });

  test('continuing a historical chat run carries its saved answer', () async {
    await initTestPreferences();
    final setup = createTestOverrides(models: [testModelGpt4o]);
    final facade = FakeAgentRuntimeFacade();
    final l10n = lookupAppLocalizations(const Locale('de'));
    final container = ProviderContainer(
      overrides: [
        ...setup.overrides,
        appLocalizationsProvider.overrideWithValue(l10n),
        selectedModelProvider.overrideWithValue(testModelGpt4o),
        agentRuntimeFacadeProvider.overrideWithValue(facade),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await facade.dispose();
      await setup.db.close();
    });

    final conversation = await insertTestConversation(setup.db);
    final runs = container.read(agentRunRepositoryProvider);
    final run = await runs.createRun(
      query: 'Original chat request',
      title: 'Historical chat run',
      runType: 'chat',
      conversationId: conversation.id,
    );
    await runs.updateRun(
      id: run.id,
      status: AgentRunStatus.completed,
      resultMarkdown: 'The saved answer from the old agent',
    );

    final result = await container
        .read(agentRunLifecycleActionsProvider)
        .continueAsNewRun(
          parentRun: await runs.getRun(run.id),
          userQuery: 'Add one detail',
        );

    expect(result.started, isTrue);
    expect(facade.sends.single.isNewConversation, isFalse);
    expect(facade.sends.single.text, contains('Original chat request'));
    expect(
      facade.sends.single.text,
      contains('The saved answer from the old agent'),
    );
    expect(facade.sends.single.text, contains('Add one detail'));
    expect(facade.sends.single.text, contains(l10n.agentRunFinalResult));
    expect(facade.sends.single.text, isNot(contains('Previous result:')));
  });
}
