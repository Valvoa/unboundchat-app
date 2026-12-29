// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/presentation/hermes_transport_indicator.dart';
import 'package:unboundchat/features/e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:unboundchat/features/hermes/agent_display_name_provider.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_simple_mode_sheet.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_database.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUp(initTestPreferences);

  testWidgets(
    'retained OpenClaw snapshot supplies labels avatar and commands',
    (tester) async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final id = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Saved chat',
              kind: const Value(ConversationKind.hermesRelay),
              agentSettings: Value(
                jsonEncode({
                  'verifiedEngine': {
                    'engineKind': 'openclaw',
                    'verifiedAt': '2026-10-28T00:00:00.000Z',
                  },
                }),
              ),
            ),
          );
      final history = HermesMessageHistoryController();
      addTearDown(history.dispose);
      final message = buildTestMessage(
        id: 10,
        conversationId: id,
        role: MessageRole.assistant,
        content: 'Retained reply',
      );
      Widget subject(String gatewayId) => createTestApp(
        overrides: [
          databaseProvider.overrideWithValue(db),
          cachedAgentProfilesProvider.overrideWithValue(const {}),
        ],
        child: Scaffold(
          body: AgentIdentityHost(
            gatewayId: gatewayId,
            conversationId: id,
            child: Builder(
              builder: (context) => Column(
                children: [
                  const HermesChatHeader(title: 'Saved chat'),
                  Expanded(
                    child: HermesMessageHistory(
                      messages: [message],
                      controller: history,
                    ),
                  ),
                  Text(
                    AppLocalizations.of(context)!.agentUnavailableMessage(
                      AgentIdentityScope.nameOf(context),
                    ),
                  ),
                  HermesChatInput(onSend: (_) async {}),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpWidget(subject('removed'));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      expect(find.text('OpenClaw'), findsOneWidget);
      expect(find.text('O'), findsNWidgets(2));
      expect(find.textContaining('This OpenClaw chat'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('hermes-command-help-button')),
        findsNothing,
      );
      await tester.enterText(find.byType(TextField), '/');
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hermes-command-autocomplete')),
        findsNothing,
      );
      await tester.enterText(find.byType(TextField), '/saved draft');
      final container = ProviderScope.containerOf(
        tester.element(find.byType(AgentIdentityHost)),
      );
      container.invalidate(conversationAgentProfileProvider((id, 'removed')));
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      expect(find.text('/saved draft'), findsOneWidget);
      await tester.pumpWidget(subject('resolved'));
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      expect(find.text('/saved draft'), findsOneWidget);
      expect(find.text('OpenClaw'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('historical chat without a snapshot diagnoses its fallback', (
    tester,
  ) async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final id = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Historical chat',
            kind: const Value(ConversationKind.hermesRelay),
          ),
        );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          databaseProvider.overrideWithValue(db),
          cachedAgentProfilesProvider.overrideWithValue(const {}),
        ],
        child: Scaffold(
          body: AgentIdentityHost(
            gatewayId: 'removed',
            conversationId: id,
            child: const HermesChatHeader(title: 'Historical chat'),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(find.text('H'), findsOneWidget);
    expect(logs.join(), contains('reason=missing_snapshot'));
    expect(logs.join(), contains('errorCode=agent_engine_snapshot_missing'));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'saved identity read failure logs and offers retry before showing chat',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final firstRead = StreamController<AgentProfile>.broadcast();
      final retryRead = StreamController<AgentProfile>.broadcast();
      addTearDown(firstRead.close);
      addTearDown(retryRead.close);
      var reads = 0;
      const profile = AgentProfile(
        engine: AgentEngineKind.openclaw,
        state: AgentProfileState.ready,
        capabilities: AgentCapabilities.openclaw,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            conversationAgentProfileProvider((3, 'removed')).overrideWith(
              (ref) => ++reads == 1 ? firstRead.stream : retryRead.stream,
            ),
            agentDisplayNamesProvider.overrideWithValue(const {}),
          ],
          child: Scaffold(
            body: AgentIdentityHost(
              gatewayId: 'removed',
              conversationId: 3,
              child: Builder(
                builder: (context) {
                  expect(AgentIdentityScope.profileOf(context), same(profile));
                  return const TextField();
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(AgentIdentityHost)),
      )!;
      expect(find.byType(TextField), findsNothing);
      expect(find.text(l10n.retry), findsNothing);
      firstRead.addError(StateError('private-read-failure-sentinel'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(find.text(l10n.couldNotLoadThisSection), findsOneWidget);
      expect(
        tester.getSemantics(find.widgetWithText(TextButton, l10n.retry)),
        matchesSemantics(
          label: l10n.retry,
          isButton: true,
          isEnabled: true,
          hasEnabledState: true,
          isFocusable: true,
          hasTapAction: true,
          hasFocusAction: true,
        ),
      );
      semantics.dispose();
      final failures = logs.where(
        (line) => line.contains('event=api.agent_profile.failed'),
      );
      expect(failures, hasLength(1));
      expect(failures.single, contains('reason=presentation_read_failed'));
      expect(failures.single, contains('errorCode=async_read_failed'));
      expect(failures.single, contains('errorType=StateError'));
      expect(logs.join(), isNot(contains('private-read-failure-sentinel')));

      await tester.tap(find.text(l10n.retry));
      await tester.pumpAndSettle();
      expect(reads, 2);
      expect(find.byType(TextField), findsNothing);
      expect(find.text(l10n.couldNotLoadThisSection), findsNothing);
      expect(find.text(l10n.retry), findsNothing);
      retryRead.add(profile);
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      expect(logs.join(), contains('event=api.agent_profile.started'));
      expect(logs.join(), contains('event=api.agent_profile.ok'));

      await tester.enterText(find.byType(TextField), 'unsent private draft');
      final composer = tester.element(find.byType(TextField));
      retryRead.addError(StateError('private-refresh-failure-sentinel'));
      await tester.pumpAndSettle();
      expect(tester.element(find.byType(TextField)), same(composer));
      expect(find.text('unsent private draft'), findsOneWidget);
      expect(find.text(l10n.retry), findsNothing);
      expect(failures, hasLength(2));
      expect(failures.last, contains('errorRuntimeType=StateError'));
      expect(failures.last, contains('errorCode=async_read_failed'));
      expect(logs.join(), isNot(contains('private-refresh-failure-sentinel')));
      expect(logs.join(), isNot(contains('unsent private draft')));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('unreadable protected state cannot offer Simple mode', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({
      'unboundchat.guest.e2e_v1.unreadable.state': 'private-protected-sentinel',
    });
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      createTestApp(
        overrides: [hermesE2eGatewaysProvider.overrideWith((ref) async => {})],
        child: const Scaffold(
          body: HermesTransportIndicator(
            gatewayId: 'unreadable',
            showNoticeAutomatically: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(HermesSimpleModeSheet), findsNothing);
    expect(logs.join(), contains('reason=protected_state_unavailable'));
    expect(logs.join(), isNot(contains('private-protected-sentinel')));
  });

  testWidgets('removed encrypted Hermes never offers Simple mode', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({
      'unboundchat.guest.e2e_v1.removed.state': '{"v":1,"retired":true}',
    });
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      createTestApp(
        overrides: [hermesE2eGatewaysProvider.overrideWith((ref) async => {})],
        child: const Scaffold(
          body: HermesTransportIndicator(
            gatewayId: 'removed',
            showNoticeAutomatically: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(HermesSimpleModeSheet), findsNothing);
    expect(logs.join(), contains('reason=downgrade_refused'));
  });
}
