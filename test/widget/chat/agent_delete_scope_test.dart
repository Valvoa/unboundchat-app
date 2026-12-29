// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_actions.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  for (final canCreate in [false, true]) {
    for (final count in [1, 2]) {
      testWidgets(
        'delete scope names its agent and warns only for a last legacy chat ready=$canCreate count=$count',
        (tester) async {
          await initTestPreferences();
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);
          final repo = DriftHermesMessengerRepository(
            db,
            iconOwnerIsCurrent: () => false,
          );
          final ids = <int>[];
          for (var i = 0; i < count; i++) {
            final bound = await repo.bindChannel(
              gatewayId: 'scope-agent',
              localDeviceId: 'scope-device',
              channelId: 'root-$i',
              displayName: 'Root $i',
            );
            ids.add(bound.conversationId);
            await db
                .into(db.messages)
                .insert(
                  MessagesCompanion.insert(
                    conversationId: bound.conversationId,
                    role: MessageRole.assistant,
                    content: 'Saved reply',
                    status: MessageStatus.sent,
                  ),
                );
          }
          late BuildContext host;
          late WidgetRef hostRef;
          const name = 'Hermes — Research assistant';
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...overrides,
                chatEngineCatalogProvider.overrideWith(
                  (_) => Stream.value(
                    ChatEngineCatalog(
                      agents: [
                        ChatAgentEngine(
                          engine: const HermesEngine(gatewayId: 'scope-agent'),
                          label: name,
                          availability:
                              ConversationListAvailability.unavailable,
                          canCreateDraft: canCreate,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              child: Consumer(
                builder: (context, ref, _) {
                  ref.watch(chatEngineCatalogProvider);
                  host = context;
                  hostRef = ref;
                  return const Scaffold();
                },
              ),
            ),
          );
          await tester.pumpAndSettle();
          final details = await tester.runAsync(
            () => agentDeleteDetails(
              host,
              hostRef,
              ids.first,
              AppLocalizations.of(host)!,
            ),
          );
          expect(details?.agent, name);
          expect(details?.lastWithoutNew, !canCreate && count == 1);
          final l = AppLocalizations.of(host)!;
          final confirmation = confirmDeleteConversation(
            host,
            l,
            kind: ConversationKind.hermesRelay,
            agentName: details!.agent,
            lastWithoutNew: details.lastWithoutNew,
          );
          await tester.pumpAndSettle();
          expect(find.text(l.agentDeleteChatKeepsAgent(name)), findsOneWidget);
          final warning = find.text(l.agentDeleteLastChatNoNew(name));
          expect(
            warning,
            !canCreate && count == 1 ? findsOneWidget : findsNothing,
          );
          if (!canCreate && count == 1) {
            expect(
              tester.widget<Text>(warning).style?.color,
              host.chroma.warning,
            );
          }
          await tester.tap(find.text(l.delete));
          await tester.pumpAndSettle();
          expect(await confirmation, isTrue);
          // Local deletion cannot alter the saved enrollment or its catalog row.
          await tester.runAsync(() async {
            await (db.update(db.conversations)
                  ..where((t) => t.id.equals(ids.first)))
                .write(const ConversationsCompanion(isDeleted: Value(true)));
          });
          expect(
            hostRef
                .read(chatEngineCatalogProvider)
                .requireValue
                .agents
                .single
                .label,
            name,
          );
          expect(
            await tester.runAsync(
              () => db.select(db.hermesGatewayAccounts).get(),
            ),
            hasLength(1),
          );
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(milliseconds: 1));
        },
      );
    }
  }
  testWidgets(
    'failed saved-route lookup refuses confirmation and emits its diagnostic',
    (tester) async {
      await initTestPreferences();
      final (:overrides, :db) = createTestOverrides();
      late BuildContext host;
      late WidgetRef hostRef;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Consumer(
            builder: (context, ref, _) {
              host = context;
              hostRef = ref;
              return const Scaffold();
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      addTearDown(db.close);
      await tester.runAsync(
        () => db.customStatement('DROP TABLE hermes_gateway_accounts'),
      );
      final result = await tester.runAsync(
        () => agentDeleteDetails(host, hostRef, 1, AppLocalizations.of(host)!),
      );
      await tester.pumpAndSettle();
      expect(result, isNull);
      expect(
        logs.join('\n'),
        contains('event=chat.conversation_delete_confirmation.failed'),
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );
}
