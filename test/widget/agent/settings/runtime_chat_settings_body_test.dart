// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show Consumer;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_agent_settings_screen.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_chat_settings_body.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_chat_settings_sheet.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_autonomy_sheet.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_autonomy_selector.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import '../../../helpers/service_failure_logs.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/repositories/conversation_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/ssh/presentation/ssh_grant_section.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_provider_overrides.dart';
import '../agent_browser_test_fakes.dart';
import 'runtime_settings_test_support.dart';

void main() {
  setUp(() async => initTestPreferences());

  Future<(AppDatabase, int)> pumpSheet(
    WidgetTester tester, {
    String? agentSettings,
    bool scaledPhone = false,
  }) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    if (agentSettings != null) {
      await (db.update(db.conversations)
            ..where((t) => t.id.equals(conversation.id)))
          .write(ConversationsCompanion(agentSettings: Value(agentSettings)));
    }
    await tester.pumpWidget(
      createTestApp(
        overrides: <Override>[
          ...overrides,
          ...FakeAgentBrowserControls().overrides,
          soulStore(FakeRuntimeSoulStore()),
        ],
        child: scaledPhone
            ? MediaQuery(
                data: const MediaQueryData(
                  size: Size(390, 844),
                  textScaler: TextScaler.linear(1.3),
                ),
                child: SizedBox(
                  width: 390,
                  child: Scaffold(
                    body: AgentChatSettingsSheet(
                      conversationId: conversation.id,
                      asPane: true,
                    ),
                  ),
                ),
              )
            : Scaffold(
                body: AgentChatSettingsSheet(
                  conversationId: conversation.id,
                  asPane: true,
                ),
              ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    return (db, conversation.id);
  }

  Future<Map<String, dynamic>?> stored(AppDatabase db, int id) async {
    final row = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(id))).getSingle();
    final raw = row.agentSettings;
    return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  }

  Finder scrollable() => find
      .descendant(
        of: find.byType(RuntimeChatSettingsBody),
        matching: find.byType(Scrollable),
      )
      .first;

  for (final autonomySheet in [false, true]) {
    for (final stalled in [false, true]) {
      testWidgets(
        'bounded chat settings load retries only failed data autonomy=$autonomySheet stalled=$stalled',
        (tester) async {
          final logs = captureServiceFailureLogs();
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);
          final chat = await insertTestConversation(db);
          await ConversationRepositoryImpl(db).updateAgentSettings(
            chat.id,
            '{"autonomy":"ask_every_time","privateChat":true}',
          );
          final repository = _GatedConversationRepository(
            ConversationRepositoryImpl(db),
          );
          final pending = Completer<Conversation?>();
          repository.nextRead = stalled ? pending.future : null;
          repository.failNextRead = !stalled;
          var unrelatedLoads = 0;
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...overrides,
                conversationRepositoryProvider.overrideWithValue(repository),
                conversationProvider(chat.id).overrideWith((ref) async {
                  unrelatedLoads++;
                  return chat;
                }),
              ],
              child: Scaffold(
                body: Column(
                  children: [
                    Consumer(
                      builder: (context, ref, _) {
                        ref.watch(conversationProvider(chat.id));
                        return const SizedBox.shrink();
                      },
                    ),
                    Expanded(
                      child: autonomySheet
                          ? AgentAutonomySheet(conversationId: chat.id)
                          : RuntimeChatSettingsBody(conversationId: chat.id),
                    ),
                  ],
                ),
              ),
            ),
          );
          await tester.pump();
          if (stalled) {
            expect(
              find.byKey(const ValueKey('agent.autonomy.ask_every_time')),
              findsNothing,
            );
            await tester.pump(const Duration(seconds: 7));
          }
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.text('Retry'), findsOneWidget);
          expect(
            find.byKey(RuntimeChatSettingsBody.privateChatKey),
            findsNothing,
          );
          expect(
            find.byKey(const ValueKey('agent.autonomy.ask_every_time')),
            findsNothing,
          );
          expect(
            logs,
            contains(
              allOf(contains('errorCode='), contains('errorRuntimeType=')),
            ),
          );
          expect(
            logs,
            contains(
              allOf(
                contains(
                  'event=agent.runtime_settings_chat_load.${stalled ? 'timed_out' : 'degraded'}',
                ),
                contains('errorCode='),
                contains('errorRuntimeType='),
              ),
            ),
          );
          expect(logs.join(), isNot(contains('private-failure-content')));
          final originalUnrelatedLoads = unrelatedLoads;
          await tester.tap(find.text('Retry'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.text('Retry'), findsNothing);
          expect(
            find.byKey(const ValueKey('agent.autonomy.ask_every_time')),
            findsOneWidget,
          );
          expect(unrelatedLoads, originalUnrelatedLoads);
          if (stalled) {
            pending.complete(chat);
            await tester.pump(const Duration(milliseconds: 100));
            expect(find.text('Retry'), findsNothing);
            expect(
              tester
                  .widget<AgentAutonomySelector>(
                    find.byType(AgentAutonomySelector),
                  )
                  .value,
              AgentAutonomyMode.askEveryTime,
            );
          }
        },
      );
    }
  }

  testWidgets('flag on: a chat offers Private chat, permission mode and SSH', (
    tester,
  ) async {
    await pumpSheet(tester);

    expect(find.byType(RuntimeChatSettingsBody), findsOneWidget);
    expect(find.text('Private chat'), findsOneWidget);
    expect(find.text('Save'), findsNothing);
    expect(find.text('No memory is used or saved'), findsOneWidget);
    expect(find.text('PERMISSION MODE'), findsOneWidget);
    expect(
      find.text('Follows your defaults in Settings → Agent.'),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('agent.autonomy.default')),
      findsOneWidget,
    );

    // None of the retired per-chat overrides.
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentRunBudgetControl)),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('agent.chatSettings.memoryHydration')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('agent.chatSettings.chatSkills')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('agent.chatSettings.persona')),
      findsNothing,
    );
    await tester.scrollUntilVisible(
      find.byType(SshGrantSection),
      300,
      scrollable: scrollable(),
    );
    expect(find.text('Clear overrides'), findsNothing);
  });

  for (final pane in [false, true]) {
    testWidgets('${pane ? 'pane' : 'chat sheet'} fits 360 px at 1.3x', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      await tester.pumpWidget(
        createTestApp(
          overrides: <Override>[
            ...overrides,
            ...FakeAgentBrowserControls().overrides,
            soulStore(FakeRuntimeSoulStore()),
          ],
          child: MediaQuery(
            data: const MediaQueryData(
              size: Size(360, 780),
              textScaler: TextScaler.linear(1.3),
            ),
            child: Scaffold(
              body: pane
                  ? const AgentChatSettingsScreen()
                  : AgentChatSettingsSheet(conversationId: conversation.id),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.byType(
          pane ? RuntimeAgentSettingsScreen : RuntimeChatSettingsBody,
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Private chat round-trips and keeps keys it does not show', (
    tester,
  ) async {
    final (db, id) = await pumpSheet(
      tester,
      agentSettings: jsonEncode({
        'version': 1,
        'sshTrustedTargetIds': ['target-a'],
        'sshActiveTargetId': 'target-a',
      }),
    );

    await tester.tap(find.byKey(RuntimeChatSettingsBody.privateChatKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    var json = await stored(db, id);
    expect(json!['privateChat'], isTrue);
    expect(json['sshTrustedTargetIds'], ['target-a']);
    expect(json['sshActiveTargetId'], 'target-a');

    await tester.tap(find.byKey(RuntimeChatSettingsBody.privateChatKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    json = await stored(db, id);
    expect(json!.containsKey('privateChat'), isFalse);
    expect(json['sshTrustedTargetIds'], ['target-a']);
  });

  testWidgets('permission mode writes the chat override and keeps privacy', (
    tester,
  ) async {
    // The mode cards are tall; give them a phone-sized portrait viewport.
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (db, id) = await pumpSheet(
      tester,
      agentSettings: jsonEncode({'version': 1, 'privateChat': true}),
    );

    final fully = find.byKey(const ValueKey('agent.autonomy.fully_autonomous'));
    await tester.scrollUntilVisible(fully, 200, scrollable: scrollable());
    await tester.tap(fully);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    var json = await stored(db, id);
    expect(json!['autonomy'], 'fully_autonomous');
    expect(json['privateChat'], isTrue);

    // Rapid changes land in order: the last tap wins.
    final useDefault = find.byKey(const ValueKey('agent.autonomy.default'));
    await tester.scrollUntilVisible(useDefault, -200, scrollable: scrollable());
    await tester.tap(useDefault);
    await tester.scrollUntilVisible(
      find.byKey(RuntimeChatSettingsBody.privateChatKey),
      -200,
      scrollable: scrollable(),
    );
    await tester.tap(find.byKey(RuntimeChatSettingsBody.privateChatKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    json = await stored(db, id);
    expect(json, isNull);
  });

  testWidgets('a slow write never loses a change made meanwhile', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    late _GatedConversationRepository gated;
    await tester.pumpWidget(
      createTestApp(
        overrides: <Override>[
          ...overrides,
          conversationRepositoryProvider.overrideWith((ref) {
            return gated = _GatedConversationRepository(
              ConversationRepositoryImpl(db),
            );
          }),
        ],
        child: Scaffold(
          body: AgentChatSettingsSheet(
            conversationId: conversation.id,
            asPane: true,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // The first write stalls after reading the stored override.
    gated.holdNextWrite();
    await tester.tap(find.byKey(RuntimeChatSettingsBody.privateChatKey));
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('agent.autonomy.fully_autonomous')),
    );
    await tester.pump();
    gated.release();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final json = await stored(db, conversation.id);
    expect(json!['privateChat'], isTrue);
    expect(json['autonomy'], 'fully_autonomous');
  });

  testWidgets(
    'failed chat setting save shows one error and restores stored value',
    (tester) async {
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      final repository = _GatedConversationRepository(
        ConversationRepositoryImpl(db),
      );
      repository.failNextWrite = true;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            conversationRepositoryProvider.overrideWithValue(repository),
          ],
          child: Scaffold(
            body: AgentChatSettingsSheet(
              conversationId: conversation.id,
              asPane: true,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(RuntimeChatSettingsBody.privateChatKey));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('Failed to save: Unknown error'), findsOneWidget);
      expect(find.text('Private chat'), findsOneWidget);
      expect(await stored(db, conversation.id), isNull);
    },
  );

  testWidgets('only the final queued chat write refreshes the conversation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final repository = _SequencedConversationRepository(
      ConversationRepositoryImpl(db),
    );
    var refreshes = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          conversationRepositoryProvider.overrideWithValue(repository),
          conversationProvider(conversation.id).overrideWith((ref) async {
            refreshes++;
            return conversation;
          }),
        ],
        child: Scaffold(
          body: Column(
            children: [
              Consumer(
                builder: (context, ref, _) {
                  ref.watch(conversationProvider(conversation.id));
                  return const SizedBox.shrink();
                },
              ),
              Expanded(
                child: AgentChatSettingsSheet(
                  conversationId: conversation.id,
                  asPane: true,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    final initialRefreshes = refreshes;
    await tester.tap(find.byKey(RuntimeChatSettingsBody.privateChatKey));
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('agent.autonomy.fully_autonomous')),
    );
    await tester.pump();
    expect(repository.pendingWrites, hasLength(1));

    repository.releaseNext();
    await tester.pump(const Duration(milliseconds: 100));
    expect(repository.pendingWrites, hasLength(1));
    expect(refreshes, initialRefreshes);

    repository.releaseNext();
    await tester.pump(const Duration(milliseconds: 100));
    expect(refreshes, initialRefreshes + 1);
    final json = await stored(db, conversation.id);
    expect(json!['privateChat'], isTrue);
    expect(json['autonomy'], 'fully_autonomous');
  });

  for (final theme in [AppTheme.light, AppTheme.dark]) {
    testWidgets('fits a phone at 2x text in ${theme.brightness.name}', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      await tester.pumpWidget(
        createTestApp(
          overrides: <Override>[...overrides],
          theme: theme,
          child: MediaQuery(
            data: const MediaQueryData(
              size: Size(390, 844),
              textScaler: TextScaler.linear(2),
            ),
            child: Scaffold(
              body: AgentChatSettingsSheet(conversationId: conversation.id),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final privateRow = tester.getSize(
        find.byKey(RuntimeChatSettingsBody.privateChatKey),
      );
      expect(privateRow.height, greaterThanOrEqualTo(44));
      await tester.scrollUntilVisible(
        find.byType(SshGrantSection),
        400,
        scrollable: scrollable(),
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('before a chat exists the sheet shows Settings → Agent', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: <Override>[
          ...overrides,
          ...FakeAgentBrowserControls().overrides,
          soulStore(FakeRuntimeSoulStore()),
        ],
        child: const Scaffold(body: AgentChatSettingsSheet()),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(RuntimeAgentSettingsBody), findsOneWidget);
    // The sheet header names the destination and can close.
    expect(find.text('Agent'), findsOneWidget);
    expect(find.byIcon(AppIcons.close), findsOneWidget);
  });
}

/// Delegates to a real repository but can hold one agent-settings write.
class _GatedConversationRepository extends Fake
    implements ConversationRepository {
  _GatedConversationRepository(this._inner);

  final ConversationRepository _inner;
  Completer<void>? _gate;
  bool _armed = false;
  bool failNextWrite = false;
  Future<Conversation?>? nextRead;
  bool failNextRead = false;

  void holdNextWrite() => _armed = true;

  void release() => _gate?.complete();

  @override
  Future<Conversation?> getConversation(int id) {
    if (failNextRead) {
      failNextRead = false;
      return Future.error(StateError('private-failure-content'));
    }
    final selected = nextRead;
    nextRead = null;
    return selected ?? _inner.getConversation(id);
  }

  @override
  Future<void> updateAgentSettings(int id, String? agentSettings) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('settings_write_failed');
    }
    if (_armed) {
      _armed = false;
      _gate = Completer<void>();
      await _gate!.future;
    }
    await _inner.updateAgentSettings(id, agentSettings);
  }
}

class _SequencedConversationRepository extends Fake
    implements ConversationRepository {
  _SequencedConversationRepository(this._inner);

  final ConversationRepository _inner;
  final pendingWrites = <Completer<void>>[];

  @override
  Future<Conversation?> getConversation(int id) => _inner.getConversation(id);

  @override
  Future<void> updateAgentSettings(int id, String? agentSettings) async {
    final gate = Completer<void>();
    pendingWrites.add(gate);
    await gate.future;
    await _inner.updateAgentSettings(id, agentSettings);
  }

  void releaseNext() => pendingWrites.removeAt(0).complete();
}
