// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_sender.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/runtime_composer_intent.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

import '../../../helpers/fake_agent_runtime_facade.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_models.dart';
import '../../../helpers/test_provider_overrides.dart';

class _Scroll extends Mock implements ChatScrollController {}

class _Lifecycle extends Mock implements AppLifecycleService {}

class _Files extends Mock implements FilePickerService {}

class _Budget extends BudgetNotifier {
  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  Future<bool> shouldBlockSending() async => false;
}

void main() {
  late AppDatabase db;
  late FakeAgentRuntimeFacade facade;
  late ProviderContainer container;
  late ChatSender sender;
  int? conversationId;

  Future<void> pumpSender(WidgetTester tester) async {
    await initTestPreferences();
    final setup = createTestOverrides();
    db = setup.db;
    addTearDown(db.close);
    facade = FakeAgentRuntimeFacade();
    addTearDown(facade.dispose);
    await tester.pumpWidget(
      ProviderScope(
        retry: (retryCount, error) => null,
        overrides: [
          ...setup.overrides.where(
            (override) => override.origin != selectedModelProvider,
          ),
          selectedModelProvider.overrideWithValue(testModelGpt4o),
          budgetProvider.overrideWith(_Budget.new),
          agentRuntimeFacadeProvider.overrideWithValue(facade),
          runtimeComposerSkillsProvider.overrideWith(
            (ref) => Stream.value(const <RuntimeComposerSkill>[]),
          ),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            container = ProviderScope.containerOf(context, listen: false);
            sender = ChatSender(
              ref: ref,
              container: container,
              scroll: _Scroll(),
              lifecycle: _Lifecycle(),
              filePicker: _Files(),
              getConversationId: () => conversationId,
              setConversationId: (id) => conversationId = id,
              notifyConversationCreated: (_) {},
              attachStreamingObservers: () {},
              isMounted: () => true,
              showSnackBar:
                  ({
                    required String message,
                    SnackBarKind kind = SnackBarKind.neutral,
                    String? actionLabel,
                    VoidCallback? onAction,
                  }) {},
            );
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pump();
  }

  Future<bool?> send(WidgetTester tester) async {
    final result = await tester.runAsync(
      () => sender.sendText(AppLocalizationsEn(), 'plan a trip', const []),
    );
    await tester.pump();
    return result;
  }

  setUp(() => conversationId = null);

  testWidgets('first turn sees the pending autonomy saved on its chat', (
    tester,
  ) async {
    await pumpSender(tester);
    container.read(pendingAgentAutonomyProvider.notifier).state =
        AgentAutonomyMode.askEveryTime;
    String? settingsAtSend;
    facade.sendResult = (request) async {
      final row = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(request.conversationId))).getSingle();
      settingsAtSend = row.agentSettings;
      return const RuntimeSendResult(status: RuntimeSendStatus.started);
    };

    expect(await send(tester), isTrue);
    expect(
      AgentChatSettingsOverride.decode(settingsAtSend).autonomy,
      AgentAutonomyMode.askEveryTime,
    );
    expect(jsonDecode(settingsAtSend!)['autonomy'], 'ask_every_time');
    expect(container.read(pendingAgentAutonomyProvider), isNull);
  });

  testWidgets('first turn without a pick keeps default autonomy', (
    tester,
  ) async {
    await pumpSender(tester);
    expect(await send(tester), isTrue);
    final row = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(conversationId!))).getSingle();
    expect(row.agentSettings, isNull);
  });

  testWidgets('existing chat drops stale pending autonomy', (tester) async {
    await pumpSender(tester);
    final existing = await insertTestConversation(db);
    conversationId = existing.id;
    container.read(pendingAgentAutonomyProvider.notifier).state =
        AgentAutonomyMode.fullyAutonomous;

    expect(await send(tester), isTrue);
    final row = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(existing.id))).getSingle();
    expect(row.agentSettings, isNull);
    expect(container.read(pendingAgentAutonomyProvider), isNull);
  });
}
